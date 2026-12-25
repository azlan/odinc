package ir

import "../ast"
import "../checked"
import "../diag"
import "../lexer2"
import "../parser2"
import "../sema"
import "../source"
import "../types"
import "core:fmt"
import "core:os"
import "core:testing"

// End-to-end lowering tests: a small Odin program is checked by the real
// frontend, lowered to IR, verified, and interpreted. When ODINC_BIN points at
// a built compiler (tests/run.sh sets it), the same program is also compiled
// and run with the direct emitter, and both exit values are compared.

@(private)
check_text :: proc(file: ^source.File, text: string, diags: ^diag.List) -> (checked.Program, bool) {
	source.file_init(file, "test.odin", text)
	tokens := lexer2.lex_all(file, diags)
	defer delete(tokens)
	if len(diags.items) != 0 {
		return {}, false
	}
	p2file := new(parser2.File)
	p2ok: bool
	p2file^, p2ok = parser2.parse_official(file, tokens, diags, false)
	if !p2ok {
		parser2.destroy_file(p2file)
		free(p2file)
		return {}, false
	}
	f, lowered := parser2.lower_file(p2file, file, diags, nil, 0, nil, nil, nil)
	parser2.destroy_file(p2file)
	free(p2file)
	if !lowered || f == nil {
		return {}, false
	}
	defer ast.destroy_file(f)
	return sema.check(f, diags)
}

@(private)
find_main :: proc(program: ^checked.Program) -> int {
	for &p, i in program.procs {
		if p.name == "main" {
			return i
		}
	}
	return -1
}

// interp_source checks, lowers, verifies and interprets `text`. Returns the
// interpreter's exit value (low 8 bits are the process exit status).
@(private)
interp_source :: proc(t: ^testing.T, name, text: string) -> (exit: u64, ok: bool) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, text, &diags)
	defer checked.destroy_program(&program)
	if !checked_ok {
		for d in diags.items {
			testing.expectf(t, false, "%s: check failed: %s", name, d.message)
		}
		return 0, false
	}

	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	it: Interp
	interp_init(&it, &m)
	defer interp_destroy(&it)

	res := interp_run_main(&it)
	if !res.ok {
		testing.expectf(t, false, "%s: interpreter failed: %s", name, res.err)
		return 0, false
	}
	ok = true

	// Everything lowered on the way must be valid SSA.
	for &fn, i in m.functions {
		if m.states[i] != .Lowered {
			continue
		}
		errs := verify(&fn, m.tt)
		for e in errs {
			testing.expectf(t, false, "%s: verifier: %s", name, e)
		}
		destroy_errors(&errs)
	}
	return res.value, true
}

// lower_and_verify checks and lowers `text`, then runs the IR verifier over
// every lowered function. Unlike interp_source it does not interpret: 16-byte
// SIMD instructions have no interpreter semantics, but their IR must still be
// well typed.
@(private)
lower_and_verify :: proc(t: ^testing.T, name, text: string) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, text, &diags)
	defer checked.destroy_program(&program)
	if !checked_ok {
		for d in diags.items {
			testing.expectf(t, false, "%s: check failed: %s", name, d.message)
		}
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	lowered := 0
	for i in 0 ..< len(program.procs) {
		_, ok, _ := lower_module_proc(&m, i)
		if !ok {
			continue
		}
		lowered += 1
		errs := verify(&m.functions[i], m.tt)
		for e in errs {
			testing.expectf(t, false, "%s: verifier: %s", name, e)
		}
		destroy_errors(&errs)
	}
	testing.expectf(t, lowered > 0, "%s: no procedure lowered", name)
}

@(private)
Interp_Case :: struct {
	name: string,
	text: string,
	exit: u64,
}

@(private)
INTERP_CASES := []Interp_Case{
	{
		"straight",
		`package main
main :: proc() -> int {
	x := 40
	y := 2
	return x + y
}`,
		42,
	},
	{
		// f16 is an integer-class bit pattern in this IR: every conversion
		// goes through f32, and a half's bits can be transmuted to u16.
		"f16_convert",
		`package main
main :: proc() -> int {
	h: f16 = 1.5
	if f32(h) != 1.5 { return 1 }
	if f64(h) != 1.5 { return 2 }
	if i32(h) != 1 { return 3 }
	if transmute(u16)h != 15872 { return 4 }
	d := f64(2.75)
	if f64(f16(d)) != 2.75 { return 5 }
	if f64(f16(i32(42))) != 42.0 { return 6 }
	if transmute(u16)f16(0.25) != transmute(u16)f16(0.25) { return 7 }
	return 42
}`,
		42,
	},
	{
		// Half arithmetic widens to f32 and narrows back; comparisons and
		// unary ops (negate flips the sign bit, abs clears it) follow.
		"f16_arith",
		`package main
main :: proc() -> int {
	a: f16 = 2.5
	b: f16 = 1.25
	if a + b != f16(3.75) { return 1 }
	if a - b != f16(1.25) { return 2 }
	if a * b != f16(3.125) { return 3 }
	if a / b != f16(2.0) { return 4 }
	if !(a > b) || a <= b { return 5 }
	if a == b || a != a { return 6 }
	c := a
	c += b
	if c != f16(3.75) { return 7 }
	if -a != f16(-2.5) { return 8 }
	if abs(-a) != a { return 9 }
	if min(a, b) != b || max(a, b) != a { return 10 }
	return 42
}`,
		42,
	},
	{
		// Complex32 arithmetic (M8.164): add/sub/mul/div on the f16 halves
		// and real()/imag() extraction, checked by bit pattern. Every
		// value here agrees oracle == direct == SSA (negation and the
		// mul cases where the direct emitter's f32 intermediates diverge
		// from the oracle's per-step f16 narrowing live in
		// test_interp_complex32_ops / the PAIR case). Bit patterns are
		// (imag << 16) | real, built by transmute in main.
		"complex32_arith",
		`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	a := mk32(0x3c00, 0x4000) // (2, 1)
	b := mk32(0xbc00, 0x4000) // (2, -1)
	if bits32(a + b) != 0x00004400 { return 1 }
	if bits32(a - b) != 0x40000000 { return 2 }
	if bits32(a * b) != 0x00004500 { return 3 }
	if bits32(a / b) != 0x3a6638cd { return 4 }
	if transmute(u16)real(a) != 0x4000 { return 5 }
	if transmute(u16)imag(a) != 0x3c00 { return 6 }
	// NaN imag propagates through add; inf * finite overflows per component.
	if bits32(mk32(0x7e00, 0x3c00) + mk32(0x3c00, 0x3c00)) != 0x7e004000 { return 7 }
	if bits32(mk32(0x7c00, 0x0000) * mk32(0x4000, 0x4000)) != 0x7c00fc00 { return 8 }
	// Subnormal halves: min subnormal doubled, min normal times 1.
	if bits32(mk32(0x0001, 0x0001) + mk32(0x0001, 0x0001)) != 0x00020002 { return 9 }
	if bits32(mk32(0x0000, 0x0001) * mk32(0x0000, 0x3c00)) != 0x00000001 { return 10 }
	// Overflow to infinity in mul; quotient back into range in div.
	if bits32(mk32(0x7bff, 0x7bff) / mk32(0x4000, 0x4000)) != 0x000077ff { return 11 }
	if bits32(mk32(0x0001, 0x0001) / mk32(0x7bff, 0x7bff)) != 0x00000000 { return 12 }
	// Signed zeros: (-0) + (+0) is +0, (-0) - (+0) is -0, 0/0 is NaN.
	if bits32(mk32(0x8000, 0x8000) + mk32(0x0000, 0x0000)) != 0x00000000 { return 13 }
	if bits32(mk32(0x8000, 0x8000) - mk32(0x0000, 0x0000)) != 0x80008000 { return 14 }
	if bits32(mk32(0x0000, 0x0000) / mk32(0x0000, 0x0000)) != 0xfe00fe00 { return 15 }
	// Tiny divisor: exact quotient at f32 precision, narrowed once.
	if bits32(mk32(0x0000, 0x3c00) / mk32(0x0400, 0x0400)) != 0xf0007000 { return 16 }
	// Signaling NaN input quiets through addss and narrows with payload.
	if bits32(mk32(0x7d55, 0x7c01) + mk32(0x3c00, 0x3c00)) != 0x7f557e01 { return 17 }
	// Division is the oracle's scaled quo_complex32 formula (M8.167),
	// not the naive (ar*br+ai*bi, ai*br-ar*bi)/d: exact-zero components
	// take the sign the scaled arms produce, in both arms. The naive
	// formula returned +0 for every imag/real zero below except the
	// two already-negative results.
	// |br| >= |bi| arm, nonzero numerator: (0.5+0.5i)/(-0.5+0.5i) = -i-0.
	if bits32(mk32(0x3800, 0x3800) / mk32(0x3800, 0xb800)) != 0xbc008000 { return 18 }
	// |bi| > |br| arm, nonzero numerator: (0.5+i)/(-0.5-i) = -1-0.
	if bits32(mk32(0x3c00, 0x3800) / mk32(0xbc00, 0xb800)) != 0x8000bc00 { return 19 }
	// Zero numerator, second arm: 0/(-0.5i) = -0+0i.
	if bits32(mk32(0x0000, 0x0000) / mk32(0xb800, 0x0000)) != 0x00008000 { return 20 }
	// Zero numerator, first arm: 0/(-0.5-0i) = -0-0i.
	if bits32(mk32(0x0000, 0x0000) / mk32(0x8000, 0xb800)) != 0x80008000 { return 21 }
	// Infinite divisor: scaled denom is infinite, the quotient is a
	// signed zero (the naive denominator overflowed to inf/inf = NaN).
	if bits32(mk32(0x0000, 0x0000) / mk32(0x7c00, 0x0000)) != 0x00000000 { return 22 }
	if bits32(mk32(0x0000, 0x0000) / mk32(0x7c00, 0x8000)) != 0x80000000 { return 23 }
	return 42
}`,
		42,
	},
	{
		// Scalar complex64/128 multiply and divide (M8.180) through the
		// interpreter: the packed complex64 word and the complex128 pair
		// decompose into f32/f64 components, the products/quotients run
		// as scalar float IR ops and the scaled division selects between
		// its two arms. Patterns are oracle-produced; the huge and
		// subnormal divisions are where the naive formula NaN'd.
		"complex64_128_arith",
		`package main
mk64 :: proc(r, i: u32) -> complex64 { return transmute(complex64)(u64(r) | (u64(i) << 32)) }
mk128 :: proc(r, i: u64) -> complex128 { return transmute(complex128)[2]u64{r, i} }
main :: proc() -> int {
	a := mk64(0x3fc00000, 0x40200000)
	b := mk64(0x3f000000, 0xbfc00000)
	if transmute(u64)(a * b) != 0xbf80000040900000 { return 1 }
	if transmute(u64)(a / b) != 0x3fb33334bf99999a { return 2 }
	h := mk64(0x7f7fffff, 0x7f7fffff)
	if transmute(u64)(h / h) != 0x00000000ffc00000 { return 3 }
	t := mk64(0x00000001, 0x00000001)
	if transmute(u64)(t / t) != 0x000000003f800000 { return 4 }
	c := mk128(0x3ff8000000000000, 0x4004000000000000)
	d := mk128(0x3fe0000000000000, 0xbff8000000000000)
	m := transmute([2]u64)(c * d)
	if m[0] != 0x4012000000000000 || m[1] != 0xbff0000000000000 { return 5 }
	q := transmute([2]u64)(c / d)
	if q[0] != 0xbff3333333333333 || q[1] != 0x3ff6666666666665 { return 6 }
	hr := mk128(0x7fefffffffffffff, 0x7fefffffffffffff)
	hq := transmute([2]u64)(hr / hr)
	if hq[0] != 0xfff8000000000000 || hq[1] != 0x0000000000000000 { return 7 }
	return 42
}`,
		42,
	},
	{
		// Scalar complex64 negation and equality (M8.184): negation is a sign
		// flip of both packed f32 halves (signed zeros and NaN payloads
		// preserved), equality compares the halves as IEEE f32 (NaN never
		// equal, +0 equals -0). Patterns are oracle-produced.
		"complex64_neg_eq",
		`package main
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
main :: proc() -> int {
	z := mk64(0x00000000, 0x00000000)
	if transmute(u64)(-z) != 0x8000000080000000 { return 1 }
	s := mk64(0x7fa00001, 0x7fa00002)
	if transmute(u64)(-s) != 0xffa00002ffa00001 { return 2 }
	a := mk64(0x7fc00001, 0x40000000)
	if a == a { return 3 }
	p := mk64(0x00000000, 0x3fc00000)
	n := mk64(0x80000000, 0x3fc00000)
	if !(p == n) { return 4 }
	if p != n { return 5 }
	q := mk64(0x3fc00000, 0x40000000)
	if !(q == q) || q != q { return 6 }
	r := mk64(0x3fc00000, 0x40000000)
	w := mk64(0x3fc00000, 0x40400000)
	if r == w || !(r != w) { return 7 }
	return 42
}`,
		42,
	},
	{
		// Slicing a rawptr (M8.180): odinc's sema types
		// intrinsics.alloca as rawptr (the oracle's is [^]u8), so
		// core:io's _copy_buffer slices a rawptr base. The lowering
		// treats it like the direct emitter: unknown length, stride
		// from the result slice's element. This was `slice of
		// unsupported type` in SSA.
		"rawptr_slice",
		`package main
probe :: #force_no_inline proc(p: rawptr, n: int) -> []byte {
	s: []byte = p[:n]
	return s
}
main :: proc() -> int {
	buf: [16]byte
	s := probe(rawptr(&buf[0]), 16)
	if len(s) != 16 { return 1 }
	if s[15] != 0 { return 2 }
	s[0] = 7
	s[15] = 9
	if s[0] != 7 || s[15] != 9 { return 3 }
	tail := s[15:]
	if len(tail) != 1 || tail[0] != 9 { return 4 }
	half := s[8:]
	if len(half) != 8 { return 5 }
	half[0] = 5
	if s[8] != 5 { return 6 }
	return 42
}`,
		42,
	},
	{
		// Constant complex32 arguments (M8.166): a folded 4-byte
		// Float-class constant is stored widened to f64, and its
		// materialization took the low half of the f64 bits (zero), so
		// register- and stack-passed constant complex32 arguments
		// arrived as zero in the callee. f16/complex64 controls ride
		// the integer/8-byte constant paths and were already correct.
		"complex32_const_arg",
		`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
id32 :: #force_no_inline proc(c: complex32) -> complex32 { return c }
many32 :: #force_no_inline proc(a0, a1, a2, a3, a4, a5, a6, a7, a8: complex32) -> complex32 { return a8 }
id16 :: #force_no_inline proc(h: f16) -> f16 { return h }
id64 :: #force_no_inline proc(c: complex64) -> complex64 { return c }
main :: proc() -> int {
	a := mk32(0x3c00, 0x4000) // (2, 1)
	b := mk32(0xbc00, 0x4000) // (2, -1)
	z: complex32 = transmute(complex32)u32(0)
	if bits32(id32(a)) != 0x3c004000 { return 1 }
	if bits32(id32(a + b)) != 0x00004400 { return 2 }
	if bits32(many32(z, z, z, z, z, z, z, z, a)) != 0x3c004000 { return 3 }
	if transmute(u16)id16(f16(1.5)) != 0x3e00 { return 4 }
	c64: complex64 = transmute(complex64)u64(0x3f8000003f800000)
	if transmute(u64)id64(c64) != 0x3f8000003f800000 { return 5 }
	if bits32(id32(mk32(0x7c01, 0x0001))) != 0x7c010001 { return 6 }
	return 42
}`,
		42,
	},
	{
		// Scalar sqrt: the builtin sqrt lowers to the Sqrt IR op (through a
		// parameter, so constant folding cannot bypass it); an int operand
		// converts to f64 first, and sqrt of a negative is NaN.
		"sqrt_scalar",
		`package main
root64 :: proc(x: f64) -> f64 { return sqrt(x) }
root32 :: proc(x: f32) -> f32 { return sqrt(x) }
main :: proc() -> int {
	if root64(2.0) != 1.4142135623730951 { return 1 }
	if root64(0.25) != 0.5 { return 2 }
	if root64(1e300) != 1e150 { return 3 }
	if root32(2.0) != f32(1.4142135623730951) { return 4 }
	if sqrt(16) != 4.0 { return 5 }
	x := 9.0
	if root64(x * x) != 9.0 { return 6 }
	if !(root64(-1.0) != root64(-1.0)) { return 7 }
	return 42
}`,
		42,
	},
	{
		// Atomic intrinsics: xadd for add/sub, xchg, the CAS loop for
		// and/or/xor, word load/store, the compare-exchange pair and a fence.
		"atomic_ops",
		`package main
main :: proc() -> int {
	x: u64 = 5
	if atomic_add(&x, 3) != 5 || x != 8 { return 1 }
	if atomic_sub(&x, 2) != 8 || x != 6 { return 2 }
	if atomic_exchange(&x, 10) != 6 || x != 10 { return 3 }
	if atomic_and(&x, 0xC) != 10 || x != 8 { return 4 }
	if atomic_or(&x, 3) != 8 || x != 11 { return 5 }
	if atomic_xor(&x, 1) != 11 || x != 10 { return 6 }
	atomic_store(&x, 7)
	if atomic_load(&x) != 7 { return 7 }
	old, ok := atomic_compare_exchange_strong(&x, 7, 9)
	if !ok || old != 7 || x != 9 { return 8 }
	old, ok = atomic_compare_exchange_strong(&x, 7, 1)
	if ok || old != 9 || x != 9 { return 9 }
	atomic_thread_fence(.Seq_Cst)
	if atomic_compare_exchange_strong(&x, 9, 10) != 9 { return 10 }
	if x != 10 { return 11 }
	return 42
}`,
		42,
	},
	{
		// core:thread's Thread.flags is a bit_set[Thread_State; u8]
		// driven by atomic_or (_start/_join/unix entry fell back in SSA
		// selection, M8.137 census). Every RMW op plus load/store/CAS
		// on that one-byte field, with a sentinel neighbour byte the
		// narrowed lock operations must not touch. add/sub are integer
		// RMWs on the storage byte (the direct emitter's xadd), so
		// adding {.Started} to {.Started, .Joined} carries into .Done.
		"atomic_bit_set_u8_thread",
		`package main
Thread_State :: enum u8 {
	Started,
	Done,
	Joined,
	Self_Cleanup,
}
T :: struct {
	flags: bit_set[Thread_State; u8],
	other: u8,
}
main :: proc() -> int {
	t: T
	t.other = 0xA5
	old := atomic_or(&t.flags, {.Started})
	if old != {} { return 1 }
	if .Started not_in t.flags { return 2 }
	old = atomic_or(&t.flags, {.Done, .Self_Cleanup})
	if old != {.Started} { return 3 }
	if .Joined in old { return 4 }
	if t.flags != {.Started, .Done, .Self_Cleanup} { return 5 }
	if .Joined in atomic_or(&t.flags, {.Joined}) { return 6 }
	if t.flags != {.Started, .Done, .Joined, .Self_Cleanup} { return 7 }
	old = atomic_and(&t.flags, {.Started, .Done})
	if old != {.Started, .Done, .Joined, .Self_Cleanup} { return 8 }
	if t.flags != {.Started, .Done} { return 9 }
	old = atomic_xor(&t.flags, {.Done, .Joined})
	if old != {.Started, .Done} || t.flags != {.Started, .Joined} { return 10 }
	old = atomic_add(&t.flags, {.Started})
	if old != {.Started, .Joined} || t.flags != {.Done, .Joined} { return 11 }
	old = atomic_sub(&t.flags, {.Started})
	if old != {.Done, .Joined} || t.flags != {.Started, .Joined} { return 12 }
	old = atomic_exchange(&t.flags, {.Done})
	if old != {.Started, .Joined} || t.flags != {.Done} { return 13 }
	atomic_store(&t.flags, {.Joined})
	if atomic_load(&t.flags) != {.Joined} { return 14 }
	o, ok := atomic_compare_exchange_strong(&t.flags, {.Joined}, {.Started})
	if !ok || o != {.Joined} || t.flags != {.Started} { return 15 }
	o, ok = atomic_compare_exchange_strong(&t.flags, {.Joined}, {.Done})
	if ok || o != {.Started} || t.flags != {.Started} { return 16 }
	if t.other != 0xA5 { return 17 }
	return 42
}`,
		42,
	},
	{
		// One-word bit sets at the remaining storage widths: explicit
		// u16/u32/u64 backings and the implicit backing for 9 members
		// (2 bytes). CAS on the 4-byte form, exchange on the 8-byte
		// form, xchg/xor/and/or elsewhere; sentinel neighbours guard
		// the narrowed lock operations at every width.
		"atomic_bit_set_widths",
		`package main
S2 :: struct {
	flags: bit_set[0..<9; u16],
	other: u16,
}
S4 :: struct {
	flags: bit_set[0..<32; u32],
	other: u32,
}
S8 :: struct {
	flags: bit_set[0..<40; u64],
	other: u64,
}
main :: proc() -> int {
	s2: S2
	s2.other = 0xBEEF
	o2 := atomic_or(&s2.flags, {0, 8})
	if o2 != {} { return 1 }
	if s2.flags != {0, 8} || s2.other != 0xBEEF { return 2 }
	o2 = atomic_xor(&s2.flags, {0})
	if o2 != {0, 8} || s2.flags != {8} { return 3 }
	o2 = atomic_and(&s2.flags, {8})
	if o2 != {8} || s2.flags != {8} { return 4 }
	ix: bit_set[0..<9]
	if atomic_exchange(&ix, {3}) != {} || ix != {3} { return 5 }

	s4: S4
	s4.other = 0xDEADBEEF
	atomic_or(&s4.flags, {0, 31})
	if s4.flags != {0, 31} || s4.other != 0xDEADBEEF { return 6 }
	o4, ok4 := atomic_compare_exchange_strong(&s4.flags, {0, 31}, {1})
	if !ok4 || o4 != {0, 31} || s4.flags != {1} || s4.other != 0xDEADBEEF { return 7 }
	o4, ok4 = atomic_compare_exchange_strong(&s4.flags, {0, 31}, {2})
	if ok4 || o4 != {1} || s4.flags != {1} { return 8 }

	s8: S8
	s8.other = 0x0123456789ABCDEF
	atomic_or(&s8.flags, {39})
	o8 := atomic_exchange(&s8.flags, {0})
	if o8 != {39} || s8.flags != {0} || s8.other != 0x0123456789ABCDEF { return 9 }
	return 42
}`,
		42,
	},
	{
		"if_no_else",
		`package main
main :: proc() -> int {
	x := 5
	if x > 3 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"if_else",
		`package main
main :: proc() -> int {
	x := 1
	if x > 3 {
		return 1
	} else {
		return 2
	}
}`,
		2,
	},
	{
		"calls",
		`package main
add :: proc(a, b: int) -> int {
	return a + b
}
mul :: proc(a, b: int) -> int {
	return a * b
}
main :: proc() -> int {
	return add(mul(3, 4), 30)
}`,
		42,
	},
	{
		"fib_recursive",
		`package main
fib :: proc(n: int) -> int {
	if n < 2 {
		return n
	}
	return fib(n - 1) + fib(n - 2)
}
main :: proc() -> int {
	return fib(10)
}`,
		55,
	},
	{
		"compound_assign",
		`package main
main :: proc() -> int {
	x := 1
	x += 4
	x *= 3
	x -= 1
	return x
}`,
		14,
	},
	{
		"u8_wraps",
		`package main
main :: proc() -> int {
	u: u8 = 200
	u += 100
	return int(u)
}`,
		44,
	},
	{
		"f64_math",
		`package main
main :: proc() -> int {
	x: f64 = 2.5
	y := x * 4.0
	return int(y)
}`,
		10,
	},
	{
		"f32_math",
		`package main
main :: proc() -> int {
	x: f32 = 1.5
	y := x * 2
	return int(y)
}`,
		3,
	},
	{
		"named_result",
		`package main
f :: proc() -> (r: int) {
	r = 7
	return
}
main :: proc() -> int {
	return f()
}`,
		7,
	},
	{
		// A defer mutating a named aggregate result must not change the value
		// that is returned: the result is fixed at the return statement. The
		// same holds for an unnamed result returned from a local the defer
		// mutates.
		"defer_aggregate_named_result",
		`package main
S :: struct { a: i32, b: i64 }
f :: proc(x: S) -> (r: S) {
	r = x
	defer r.a += 1
	return
}
g :: proc(x: S) -> (r: S) {
	r = x
	defer r.a += 1
	return r
}
h :: proc() -> S {
	x := S{a = 5, b = 6}
	defer x.a += 1
	return x
}
main :: proc() -> int {
	m := S{a = 1, b = 2}
	if f(m) != m { return 1 }
	if g(m) != m { return 2 }
	if h() != (S{a = 5, b = 6}) { return 3 }
	return 0
}`,
		0,
	},
	{
		"short_circuit",
		`package main
main :: proc() -> int {
	x := 0
	if x != 0 && 10 / x > 1 {
		return 1
	}
	if x == 0 || 10 / x > 1 {
		return 2
	}
	return 3
}`,
		2,
	},
	{
		"multi_assign_swap",
		`package main
main :: proc() -> int {
	a, b := 3, 7
	a, b = b, a
	return a * 10 + b
}`,
		73,
	},
	{
		"gcd",
		`package main
gcd :: proc(a, b: int) -> int {
	if b == 0 {
		return a
	}
	return gcd(b, a % b)
}
main :: proc() -> int {
	return gcd(48, 36)
}`,
		12,
	},
	{
		"global_scalar",
		`package main
g: int = 5
main :: proc() -> int {
	g += 2
	return g
}`,
		7,
	},
	{
		"pointer_param",
		`package main
inc :: proc(p: ^int) {
	p^ += 1
}
main :: proc() -> int {
	x := 5
	inc(&x)
	return x
}`,
		6,
	},
	{
		"unsigned_shift",
		`package main
main :: proc() -> int {
	x: u32 = 0xffff_ffff
	x >>= 4
	return int(x & 0xff)
}`,
		255,
	},
	{
		"signed_shift",
		`package main
main :: proc() -> int {
	x := -16
	x >>= 2
	return -x
}`,
		4,
	},
	{
		"u8_shift",
		`package main
main :: proc() -> int {
	u: u8 = 3
	u <<= 2
	return int(u)
}`,
		12,
	},
	{
		"signed_compare",
		`package main
main :: proc() -> int {
	x := -1
	if x < 0 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"float_compare",
		`package main
main :: proc() -> int {
	x: f64 = 1.5
	if x < 2.0 {
		return 1
	}
	return 0
}`,
		1,
	},
	{
		"for_count",
		`package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 5; i += 1 {
		x += i
	}
	return x
}`,
		10,
	},
	{
		"for_range",
		`package main
main :: proc() -> int {
	x := 0
	for i in 0..<5 {
		x += i
	}
	for i in 1..=3 {
		x += i
	}
	return x
}`,
		16,
	},
	{
		"for_while",
		`package main
main :: proc() -> int {
	x := 0
	for x < 3 {
		x += 1
	}
	return x
}`,
		3,
	},
	{
		"for_break_continue",
		`package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 10; i += 1 {
		if i == 3 {
			continue
		}
		if i == 6 {
			break
		}
		x += i
	}
	return x
}`,
		12,
	},
	{
		"for_infinite",
		`package main
main :: proc() -> int {
	x := 0
	for {
		x += 1
		if x == 4 {
			break
		}
	}
	return x
}`,
		4,
	},
	{
		"bool_logic",
		`package main
main :: proc() -> int {
	a := true
	b := false
	if a && !b || b {
		return 3
	}
	return 4
}`,
		3,
	},
	{
		"switch_int",
		`package main
f :: proc(x: int) -> int {
	r := 0
	switch x {
	case 1:
		r += 10
		fallthrough
	case 2:
		r += 100
	case 3..<6:
		r += 1000
	case:
		r += 10000
	}
	return r
}
main :: proc() -> int {
	return f(1) + f(3) + f(9)
}`,
		11110 % 256,
	},
	{
		"multi_return_int",
		`package main
divmod :: #force_no_inline proc(a, b: int) -> (int, int) {
	return a / b, a % b
}
chain :: #force_no_inline proc(x: int) -> (int, int) {
	return divmod(x, 7)
}
main :: proc() -> int {
	q, r := divmod(100, 7)
	a, b := chain(23)
	return q + r*10 + a*2 + b*3
}`,
		46,
	},
	{
		"ternary",
		`package main
pick :: #force_no_inline proc(x: int) -> int {
	return x > 0 ? 1 : 2
}
main :: proc() -> int {
	a := 3 > 2 ? 10 : 20
	b := 1 > 2 ? 30 : 40
	return a + b + pick(-1)
}`,
		52,
	},
	{
		"min_max",
		`package main
clamp :: #force_no_inline proc(x, lo, hi: int) -> int {
	return min(max(x, lo), hi)
}
main :: proc() -> int {
	return clamp(9, 2, 5) * 10 + clamp(-3, 2, 5) + min(7, 1, 4)
}`,
		53,
	},
	{
		"nil_pointer",
		`package main
is_nil :: #force_no_inline proc(p: rawptr) -> bool {
	return p == nil
}
main :: proc() -> int {
	p: rawptr = nil
	if is_nil(p) {
		return 7
	}
	return 3
}`,
		7,
	},
	{
		"wide_literal",
		`package main
take :: #force_no_inline proc(x: u64) -> int {
	return int(x >> 60)
}
main :: proc() -> int {
	x: u64 = 0xabcc77118461cefd
	return take(x)
}`,
		10,
	},
	{
		"labeled_block_break",
		`package main
main :: proc() -> int {
	r := 1
	outer: {
		if r > 0 {
			break outer
		}
		r = 9
	}
	return r
}`,
		1,
	},
	{
		// f is inlined by the frontend: its early return becomes a break out of
		// a labeled wrapper block (lowered as a break target).
		"inlined_early_return",
		`package main
f :: proc(x: int) -> int {
	if x > 5 {
		return 1
	}
	return 2
}
main :: proc() -> int {
	return f(9) * 10 + f(2)
}`,
		12,
	},
	{
		"len_array",
		`package main
A: [7]int
main :: proc() -> int {
	return len(A)
}`,
		7,
	},
	{
		// Enumerated array [E]T is dense from the enum's minimum member:
		// indexing with E.C (value 3, min 1) must read element 2, exactly as
		// the direct emitter's enum_min_value adjustment does.
		"enum_array_index",
		`package main
E :: enum i32 { A = 1, B = 2, C = 3 }
main :: proc() -> int {
	arr := [E]int{.A = 10, .B = 20, .C = 30}
	x := E.C
	return arr[x]
}`,
		30,
	},
	{
		"agg_struct_array_eq",
		`package main
S :: struct { x: int, y: int, s: string }
main :: proc() -> int {
	a := S{1, 2, "abc"}
	b := S{1, 2, "abc"}
	c := S{1, 2, "abd"}
	if a != b { return 1 }
	if a == c { return 2 }
	arr1 := [3]int{1, 2, 3}
	arr2 := [3]int{1, 2, 3}
	arr3 := [3]int{1, 2, 4}
	if arr1 != arr2 { return 3 }
	if arr1 == arr3 { return 4 }
	return 0
}`,
		0,
	},
	{
		"agg_union_eq",
		`package main
S :: struct { x: int, y: int }
U :: union { int, S }
main :: proc() -> int {
	u := U(5)
	v := U(5)
	w := U(6)
	z := U(S{1, 2})
	z2 := U(S{1, 2})
	if u != v { return 1 }
	if u == w { return 2 }
	if u == z { return 3 }
	if z != z2 { return 4 }
	if z == U(S{1, 3}) { return 5 }
	if z == U(1) { return 6 }
	n1: U
	n2: U
	if n1 != n2 { return 7 }
	if n1 == u { return 8 }
	return 0
}`,
		0,
	},
	{
		// Matrix equality is element-wise (the direct emitter's deep_eq):
		// equal contents compare equal, one changed element does not.
		"vec_matrix_eq",
		`package main
main :: proc() -> int {
	a := transmute(matrix[4, 4]f32)[16]f32{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	b := transmute(matrix[4, 4]f32)[16]f32{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	c := transmute(matrix[4, 4]f32)[16]f32{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 17}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	return 0
}`,
		0,
	},
	{
		// Matrix arithmetic with the literal as the starting point: the
		// literal is a memory aggregate stored in column-major slots; product,
		// matrix*vector, element-wise sum, indexing (m[i, j], a column m[i],
		// through a pointer), by-value parameter/return, negation and compound
		// assignment all unroll over the static dimensions.
		"matrix_arith_lit",
		`package main
A :: matrix[2, 2]f32
N :: matrix[2, 3]i32
id :: proc(m: A) -> A { return m }
main :: proc() -> int {
	a := A{1, 2, 3, 4}
	b := A{5, 6, 7, 8}
	p := a * b
	if p[0, 0] != 19 || p[0, 1] != 22 || p[1, 0] != 43 || p[1, 1] != 50 { return 1 }
	v := [2]f32{1, 2}
	w := p * v
	if w[0] != 63 || w[1] != 143 { return 2 }
	s := a + a
	if s[0, 0] != 2 || s[1, 1] != 8 || s[0, 1] != 4 { return 3 }
	col := a[1]
	if col[0] != 2 || col[1] != 4 { return 4 }
	n := N{1, 2, 3, 4, 5, 6}
	if n[0, 2] != 3 || n[1, 0] != 4 { return 5 }
	nv := [3]i32{1, 1, 1}
	nw := n * nv
	if nw[0, 0] != 6 || nw[1, 0] != 15 { return 6 }
	if a[0, 0] != 1 || a[1, 0] != 3 { return 7 }
	if id(a)[1, 1] != 4 { return 8 }
	pa := &a
	if pa[1, 1] != 4 { return 9 }
	neg := -a
	if neg[0, 0] != -1 || neg[1, 1] != -4 { return 10 }
	c := a
	c *= 2
	if c[0, 0] != 2 || c[1, 1] != 8 { return 11 }
	return 0
}`,
		0,
	},
	{
		"vec_quaternion_eq",
		`package main
main :: proc() -> int {
	a := transmute(quaternion128)[4]f32{1, 2, 3, 4}
	b := transmute(quaternion128)[4]f32{1, 2, 3, 4}
	c := transmute(quaternion128)[4]f32{1, 2, 3, 5}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	return 0
}`,
		0,
	},
	{
		"vec_simd_f32_eq",
		`package main
main :: proc() -> int {
	a := #simd[4]f32{1, 2, 3, 4}
	b := #simd[4]f32{1, 2, 3, 4}
	c := #simd[4]f32{1, 2, 3, 5}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	return 0
}`,
		0,
	},
	{
		"vec_simd_u32_eq",
		`package main
main :: proc() -> int {
	a := #simd[4]u32{1, 2, 3, 0xffff_ffff}
	b := #simd[4]u32{1, 2, 3, 0xffff_ffff}
	c := #simd[4]u32{1, 2, 3, 0xffff_fffe}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	return 0
}`,
		0,
	},
	{
		// Half SIMD lanes compare as widened f32: NaN never equals and -0.0
		// equals 0.0, like the direct emitter.
		"vec_simd_f16_eq",
		`package main
main :: proc() -> int {
	a := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 8}
	b := a
	c := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 9}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	nan := transmute(f16)u16(0x7e00)
	n := #simd[8]f16{nan, 0, 0, 0, 0, 0, 0, 0}
	if n == n { return 5 }
	if !(n != n) { return 6 }
	negz_bits: u16 = 0x8000
	negz := #simd[8]f16{transmute(f16)negz_bits, 0, 0, 0, 0, 0, 0, 0}
	if negz != (#simd[8]f16{0, 0, 0, 0, 0, 0, 0, 0}) { return 7 }
	return 42
}`,
		42,
	},
	{
		// Mask-valued half comparisons: every predicate widens its lanes and
		// writes an all-ones or zero mask lane, and the mask drives a select.
		// The bare intrinsic names stand in for core:simd's wrappers (the unit
		// test harness checks a single file with no package loader).
		"vec_simd_f16_mask",
		`package main
main :: proc() -> int {
	a := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 8}
	c := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 9}
	eq := transmute([8]u16)simd_lanes_eq(a, c)
	if eq[7] != 0 { return 1 }
	if eq[0] == 0 { return 2 }
	ne := transmute([8]u16)simd_lanes_ne(a, c)
	if ne[7] == 0 { return 3 }
	if ne[0] != 0 { return 4 }
	lt := simd_lanes_lt(a, c)
	lta := transmute([8]u16)lt
	if lta[0] != 0 { return 5 }
	if lta[7] == 0 { return 6 }
	ge := transmute([8]u16)simd_lanes_ge(a, c)
	if ge[0] == 0 { return 7 }
	if ge[7] != 0 { return 8 }
	s := simd_select(lt, a, c)
	sa := transmute([8]f16)s
	if sa[7] != 8 { return 9 }
	if sa[0] != 1 { return 10 }
	nan := transmute(f16)u16(0x7e00)
	n := #simd[8]f16{nan, 0, 0, 0, 0, 0, 0, 0}
	nlt := transmute([8]u16)simd_lanes_lt(n, n)
	if nlt[0] != 0 { return 11 }
	neq := transmute([8]u16)simd_lanes_eq(n, n)
	if neq[0] != 0 { return 12 }
	nne := transmute([8]u16)simd_lanes_ne(n, n)
	if nne[0] == 0 { return 13 }
	return 42
}`,
		42,
	},
	{
		// Mask-valued f32 comparisons for the ordered predicates: the packed
		// compare uses the legacy SSE immediates (Gt/Ge swap operands), and
		// NaN matches only Ne.
		"vec_simd_f32_mask",
		`package main
main :: proc() -> int {
	a := #simd[4]f32{1, 2, 3, 4}
	b := #simd[4]f32{4, 2, 1, 0}
	lt := simd_lanes_lt(a, b)
	lta := transmute([4]u32)lt
	if lta[0] == 0 || lta[1] != 0 || lta[2] != 0 || lta[3] != 0 { return 1 }
	le := simd_lanes_le(a, b)
	lea := transmute([4]u32)le
	if lea[0] == 0 || lea[1] == 0 || lea[2] != 0 || lea[3] != 0 { return 2 }
	gt := simd_lanes_gt(a, b)
	gta := transmute([4]u32)gt
	if gta[0] != 0 || gta[1] != 0 || gta[2] == 0 || gta[3] == 0 { return 3 }
	ge := simd_lanes_ge(a, b)
	gea := transmute([4]u32)ge
	if gea[0] != 0 || gea[1] == 0 || gea[2] == 0 || gea[3] == 0 { return 4 }
	nan := transmute(f32)u32(0x7fc0_0000)
	n := #simd[4]f32{nan, 0, 0, 0}
	nlt := transmute([4]u32)simd_lanes_lt(n, n)
	if nlt[0] != 0 { return 5 }
	ngt := transmute([4]u32)simd_lanes_gt(n, n)
	if ngt[0] != 0 { return 6 }
	nne := transmute([4]u32)simd_lanes_ne(n, n)
	if nne[0] == 0 { return 7 }
	neq := transmute([4]u32)simd_lanes_eq(n, n)
	if neq[0] != 0 { return 8 }
	s := simd_select(gt, a, b)
	sa := transmute([4]f32)s
	if sa[0] != 4 || sa[1] != 2 || sa[2] != 3 || sa[3] != 4 { return 9 }
	nan64 := transmute(f64)u64(0x7ff8_0000_0000_0000)
	p := #simd[2]f64{nan64, -0.0}
	q := #simd[2]f64{1.0, 0.0}
	plt := transmute([2]u64)simd_lanes_lt(p, q)
	if plt[0] != 0 { return 10 }
	peq := transmute([2]u64)simd_lanes_eq(p, q)
	if peq[1] == 0 { return 11 }
	pge := transmute([2]u64)simd_lanes_ge(q, p)
	if pge[1] == 0 { return 12 }
	return 42
}`,
		42,
	},
	{
		// Indexing a SIMD value with no address of its own (a call result)
		// materializes it into a temp; the mask form goes through the same
		// element-address path.
		"vec_index_call",
		`package main
id :: proc(v: #simd[4]f32) -> #simd[4]f32 { return v }
main :: proc() -> int {
	v := #simd[4]f32{10, 20, 30, 40}
	va := transmute([4]f32)id(v)
	if va[2] != 30 { return 1 }
	vlt := transmute([4]u32)simd_lanes_lt(v, id(v))
	if vlt[1] != 0 { return 2 }
	vge := transmute([4]u32)simd_lanes_ge(v, id(v))
	if vge[3] == 0 { return 3 }
	return 42
}`,
		42,
	},
	{
		// Mask-valued integer comparisons: signed lanes use pcmpgt directly,
		// unsigned lanes flip the sign bit first.
		"vec_simd_int_mask",
		`package main
main :: proc() -> int {
	a := #simd[4]u32{0, 1, 0xffff_ffff, 0x8000_0000}
	b := #simd[4]u32{0, 2, 1, 0x8000_0001}
	lt := simd_lanes_lt(a, b)
	lta := transmute([4]u32)lt
	if lta[0] != 0 || lta[1] == 0 || lta[2] != 0 || lta[3] == 0 { return 1 }
	gt := simd_lanes_gt(a, b)
	gta := transmute([4]u32)gt
	if gta[0] != 0 || gta[1] != 0 || gta[2] == 0 || gta[3] != 0 { return 2 }
	x := #simd[4]i32{-5, -1, 0, 7}
	y := #simd[4]i32{3, -2, 0, 6}
	slt := simd_lanes_lt(x, y)
	slta := transmute([4]u32)slt
	if slta[0] == 0 || slta[1] != 0 || slta[2] != 0 || slta[3] != 0 { return 3 }
	bytes_a := #simd[16]u8{0, 255, 128, 127, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	bytes_b := #simd[16]u8{1, 1, 129, 126, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
	blt := simd_lanes_lt(bytes_a, bytes_b)
	blta := transmute([16]u8)blt
	if blta[0] == 0 || blta[1] != 0 || blta[2] == 0 || blta[3] != 0 { return 4 }
	if blta[4] != 0 { return 5 }
	return 42
}`,
		42,
	},
	{
		// Every mask predicate for integer and float lanes at several
		// widths, differentially: each mask lane must agree with the scalar
		// comparison of the same lanes (IEEE for floats, so a NaN lane and
		// -0.0 vs 0.0 pin the compare semantics).
		"simd_mask_predicates",
		`package main
main :: proc() -> int {
	a := #simd[8]i16{-5, 0, 3, 7, -1, 9, 0, 4}
	b := #simd[8]i16{3, 0, -2, 7, -2, 8, 1, 4}
	aa := transmute([8]i16)a
	ba := transmute([8]i16)b
	eqm := transmute([8]u16)simd_lanes_eq(a, b)
	nem := transmute([8]u16)simd_lanes_ne(a, b)
	ltm := transmute([8]u16)simd_lanes_lt(a, b)
	lem := transmute([8]u16)simd_lanes_le(a, b)
	gtm := transmute([8]u16)simd_lanes_gt(a, b)
	gem := transmute([8]u16)simd_lanes_ge(a, b)
	for i in 0 ..< 8 {
		if (eqm[i] != 0) != (aa[i] == ba[i]) { return 1 }
		if (nem[i] != 0) != (aa[i] != ba[i]) { return 2 }
		if (ltm[i] != 0) != (aa[i] < ba[i]) { return 3 }
		if (lem[i] != 0) != (aa[i] <= ba[i]) { return 4 }
		if (gtm[i] != 0) != (aa[i] > ba[i]) { return 5 }
		if (gem[i] != 0) != (aa[i] >= ba[i]) { return 6 }
	}
	x := #simd[4]u32{0, 1, 0xffff_ffff, 0x8000_0000}
	y := #simd[4]u32{0, 2, 1, 0x8000_0001}
	xa := transmute([4]u32)x
	ya := transmute([4]u32)y
	ltm2 := transmute([4]u32)simd_lanes_lt(x, y)
	gem2 := transmute([4]u32)simd_lanes_ge(x, y)
	for i in 0 ..< 4 {
		if (ltm2[i] != 0) != (xa[i] < ya[i]) { return 7 }
		if (gem2[i] != 0) != (xa[i] >= ya[i]) { return 8 }
	}
	nan := transmute(f32)u32(0x7fc0_0000)
	f := #simd[4]f32{1, -0.0, 3, nan}
	g := #simd[4]f32{2, 0.0, 3, 1}
	fa := transmute([4]f32)f
	ga := transmute([4]f32)g
	feq := transmute([4]u32)simd_lanes_eq(f, g)
	flt := transmute([4]u32)simd_lanes_lt(f, g)
	fle := transmute([4]u32)simd_lanes_le(f, g)
	fgt := transmute([4]u32)simd_lanes_gt(f, g)
	for i in 0 ..< 4 {
		if (feq[i] != 0) != (fa[i] == ga[i]) { return 9 }
		if (flt[i] != 0) != (fa[i] < ga[i]) { return 10 }
		if (fle[i] != 0) != (fa[i] <= ga[i]) { return 11 }
		if (fgt[i] != 0) != (fa[i] > ga[i]) { return 12 }
	}
	d := #simd[2]f64{1.5, -0.0}
	e := #simd[2]f64{2.5, 0.0}
	da := transmute([2]f64)d
	ea := transmute([2]f64)e
	deq := transmute([2]u64)simd_lanes_eq(d, e)
	dge := transmute([2]u64)simd_lanes_ge(d, e)
	for i in 0 ..< 2 {
		if (deq[i] != 0) != (da[i] == ea[i]) { return 13 }
		if (dge[i] != 0) != (da[i] >= ea[i]) { return 14 }
	}
	h := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 8}
	k := #simd[8]f16{8, 7, 6, 5, 4, 3, 2, 1}
	ha := transmute([8]f16)h
	ka := transmute([8]f16)k
	hlt := transmute([8]u16)simd_lanes_lt(h, k)
	for i in 0 ..< 8 {
		if (hlt[i] != 0) != (ha[i] < ka[i]) { return 15 }
	}
	q := #simd[2]i64{-5, 9}
	r := #simd[2]i64{3, 9}
	qa := transmute([2]i64)q
	ra := transmute([2]i64)r
	qlt := transmute([2]u64)simd_lanes_lt(q, r)
	qle := transmute([2]u64)simd_lanes_le(q, r)
	for i in 0 ..< 2 {
		if (qlt[i] != 0) != (qa[i] < ra[i]) { return 16 }
		if (qle[i] != 0) != (qa[i] <= ra[i]) { return 17 }
	}
	return 42
}`,
		42,
	},
	{
		// Nested in a struct: matrix, quaternion, 16-byte SIMD, a wider SIMD
		// (a memory object) and an array of SIMD all through the aggregate
		// recursion.
		"vec_nested_struct_eq",
		`package main
S :: struct {
	m: matrix[2, 2]f32,
	q: quaternion128,
	v: #simd[4]f32,
	w: #simd[8]f32,
	a: [2]#simd[4]i32,
}
mk :: #force_no_inline proc(k: f32) -> S {
	s: S
	s.m = transmute(matrix[2, 2]f32)[4]f32{k, 1, 2, 3}
	s.q = transmute(quaternion128)[4]f32{k, 5, 6, 7}
	s.v = #simd[4]f32{k, 8, 9, 10}
	s.w = #simd[8]f32{k, k + 1, k + 2, k + 3, k + 4, k + 5, k + 6, k + 7}
	s.a = [2]#simd[4]i32{#simd[4]i32{1, 2, 3, 4}, #simd[4]i32{5, 6, 7, 8}}
	return s
}
main :: proc() -> int {
	x := mk(1)
	y := mk(1)
	z := mk(2)
	if x != y { return 1 }
	if !(x == y) { return 2 }
	if x == z { return 3 }
	if !(x != z) { return 4 }
	return 0
}`,
		0,
	},
	{
		// NaN and signed zero, matching the direct emitter: NaN is never
		// equal to anything (including another NaN), -0.0 equals 0.0.
		"vec_nan_eq",
		`package main
main :: proc() -> int {
	zero := f32(0)
	nan := zero / zero
	a := #simd[4]f32{1, nan, 3, 4}
	b := #simd[4]f32{1, nan, 3, 4}
	c := #simd[4]f32{1, 2, 3, 4}
	if a == b { return 1 }
	if !(a != b) { return 2 }
	if a == c { return 3 }
	if !(a != c) { return 4 }
	neg := #simd[4]f32{-zero, 0, 0, 0}
	pos := #simd[4]f32{zero, 0, 0, 0}
	if neg != pos { return 5 }
	m1 := transmute(matrix[2, 2]f32)[4]f32{nan, 1, 2, 3}
	m2 := transmute(matrix[2, 2]f32)[4]f32{nan, 1, 2, 3}
	if m1 == m2 { return 6 }
	if !(m1 != m2) { return 7 }
	q1 := transmute(quaternion128)[4]f32{nan, 1, 2, 3}
	q2 := transmute(quaternion128)[4]f32{nan, 1, 2, 3}
	if q1 == q2 { return 8 }
	if !(q1 != q2) { return 9 }
	return 0
}`,
		0,
	},
	{
		"agg_params_returns",
		`package main
Small :: struct { x: int, y: int }
Big :: struct { a: int, b: int, c: int }
take_small :: #force_no_inline proc(s: Small) -> int { return s.x * 10 + s.y }
take_big :: #force_no_inline proc(s: Big) -> int { return s.a + s.b * 10 + s.c * 100 }
make_small :: #force_no_inline proc(x: int) -> Small { return Small{x, x + 1} }
make_big :: #force_no_inline proc(x: int) -> Big { return Big{x, x + 1, x + 2} }
main :: proc() -> int {
	s := Small{3, 4}
	b := Big{1, 2, 3}
	if take_small(s) != 34 { return 1 }
	if take_big(b) != 321 { return 2 }
	if take_small(make_small(5)) != 56 { return 3 }
	if take_big(make_big(1)) != 321 { return 4 }
	return 0
}`,
		0,
	},
	{
		"agg_blit_copy",
		`package main
S :: struct { a: [4]int, s: string }
main :: proc() -> int {
	x := S{[4]int{1, 2, 3, 4}, "hi"}
	y := x
	if y != x { return 1 }
	z: S
	if z == x { return 2 }
	if len(z.s) != 0 { return 3 }
	return 0
}`,
		0,
	},
	{
		// Copies above the unrolled cap lower to rep stosb / rep movsb: the
		// local zeroing of `x` (640 bytes) and the `z := y` copy.
		"large_mem_zero_blit",
		`package main
Big :: struct { a: [40]int, b: [40]int }
main :: proc() -> int {
	x: Big
	if x.a[0] != 0 || x.a[39] != 0 || x.b[0] != 0 || x.b[39] != 0 { return 1 }
	y := Big{}
	y.a[10] = 5
	y.b[20] = 7
	z := y
	if z.a[10] != 5 || z.b[20] != 7 { return 2 }
	if z.a[11] != 0 || z.b[21] != 0 { return 3 }
	return 0
}`,
		0,
	},
	{
		// Runtime-size mem_copy/mem_zero in the interpreter: counts 0, 1,
		// odd and large, sentinel past the count preserved.
		"dyn_mem_interp",
		`package main
work :: proc(n: int) -> int {
	src: [4096]u8
	dst: [4096]u8
	for i in 0 ..< 4096 { src[i] = u8(i * 11 + 5) }
	for i in 0 ..< 4096 { dst[i] = 0xAB }
	mem_copy(&dst[0], &src[0], n)
	for i in 0 ..< n {
		if dst[i] != src[i] { return 1 }
	}
	mem_zero(&dst[0], n)
	for i in 0 ..< n {
		if dst[i] != 0 { return 2 }
	}
	return 0
}
main :: proc() -> int {
	sizes := [8]int{0, 1, 3, 8, 17, 100, 999, 4096}
	for n in sizes {
		if work(n) != 0 { return 3 }
	}
	return 0
}`,
		0,
	},
	{
		// By-value aggregate arguments across the selector's copy shapes
		// (256 B at the old cap, 264 B above it, 300 B with a partial
		// eightbyte tail): the callee's writes to its parameter must not
		// reach the caller.
		"large_agg_call",
		`package main
A32 :: struct { v: [32]int }
A33 :: struct { v: [33]int }
B300 :: [300]u8
sum32 :: #force_no_inline proc(a: A32) -> int {
	s := 0
	for x in a.v { s += x }
	aa := a
	aa.v[0] = 1000
	return s
}
sum33 :: #force_no_inline proc(a: A33, k: int) -> int {
	s := 0
	for x in a.v { s += x }
	aa := a
	aa.v[0] = 1000
	return s + k
}
sum300 :: #force_no_inline proc(a: B300) -> int {
	s := 0
	for x, i in a { s += int(x) * (i % 7 + 1) }
	return s
}
main :: proc() -> int {
	a: A32
	for i in 0 ..< 32 { a.v[i] = i + 1 }
	if sum32(a) != 528 { return 1 }
	if a.v[0] != 1 { return 2 }
	b: A33
	for i in 0 ..< 33 { b.v[i] = i + 1 }
	if sum33(b, 7) != 568 { return 3 }
	if b.v[0] != 1 { return 4 }
	d: B300
	for i in 0 ..< 300 { d[i] = u8(i % 251) }
	exp300 := 0
	for i in 0 ..< 300 { exp300 += int(u8(i % 251)) * (i % 7 + 1) }
	if sum300(d) != exp300 { return 5 }
	if d[299] != u8(299 % 251) { return 6 }
	return 0
}`,
		0,
	},
	{
		"string_order",
		`package main
main :: proc() -> int {
	x: string = "abc"
	y: string = "abd"
	if !(x < y) { return 1 }
	if x >= y { return 2 }
	if !(x <= y) { return 3 }
	if x > y { return 4 }
	if !("abc" < "b") { return 5 }
	if !("" < "a") { return 6 }
	if "a" < "" { return 7 }
	if !(x == "abc") { return 8 }
	if x != "abc" { return 9 }
	if !("abc" <= "abc") { return 10 }
	if "abd" <= "abc" { return 11 }
	return 0
}`,
		0,
	},
	{
		"pair_string_ops",
		`package main
main :: proc() -> int {
	s := "hello"
	t := "help"
	if s == t { return 1 }
	if s != "hello" { return 2 }
	if len(s) != 5 { return 3 }
	if s[1] != 101 { return 4 }
	if t[1] != 101 { return 5 }
	if !(t > s) { return 6 }
	if !(s < t) { return 7 }
	u := s[1:4]
	if len(u) != 3 { return 8 }
	if u[1] != 108 { return 9 }
	return 0
}`,
		0,
	},
	{
		"agg_shared_nil",
		`package main
U :: union #shared_nil { ^int, rawptr }
main :: proc() -> int {
	p := U(nil)
	q: U
	if p != q { return 1 }
	int_ptr: ^int = nil
	r := U(int_ptr)
	if r != q { return 2 }
	return 0
}`,
		0,
	},
	{
		"defer_scopes",
		`package main
inc :: #force_no_inline proc(p: ^int) { p^ += 1 }
twice :: #force_no_inline proc(p: ^int) -> int { p^ *= 2; return p^ }
main :: proc() -> int {
	x := 0
	{
		defer inc(&x)
		defer inc(&x)
		if x != 0 { return 9 }
	}
	if x != 2 { return 1 }
	for i := 0; i < 3; i += 1 {
		defer inc(&x)
		if i == 1 { break }
	}
	if x != 4 { return 2 }
	for i := 0; i < 3; i += 1 {
		defer inc(&x)
		if i == 1 { continue }
	}
	if x != 7 { return 7 }
	y := 0
	if x == 7 {
		defer inc(&y)
		y += 5
	}
	if y != 6 { return 3 }
	z := 1
	w := twice(&z)
	defer inc(&z)
	if w != 2 { return 4 }
	return x * 100 + z * 10 + w
}`,
		210,
	},
	{
		"or_return_basic",
		`package main
Err :: enum { None, Bad }
step :: #force_no_inline proc(x: int) -> (int, Err) {
	if x < 0 { return 0, .Bad }
	return x * 2, .None
}
run :: #force_no_inline proc(n: int) -> (int, Err) {
	a := step(n) or_return
	b := step(a) or_return
	return a + b, .None
}
check :: #force_no_inline proc(x: int) -> bool {
	return x > 0
}
use_bool :: #force_no_inline proc(x: int) -> bool {
	check(x) or_return
	return true
}
main :: proc() -> int {
	v, e := run(3)
	if e != .None { return 1 }
	if v != 18 { return 2 }
	v2, e2 := run(-1)
	if e2 != .Bad { return 3 }
	if use_bool(-1) { return 4 }
	if !use_bool(5) { return 5 }
	s := 0
	for i := 0; i < 5; i += 1 {
		x := step(i - 2) or_continue
		s += x
	}
	if s != 6 { return 6 }
	b := 0
	for i := 3; i > -1; i -= 1 {
		x := step(i) or_break
		b += x
	}
	if b != 12 { return 7 }
	return 0
}`,
		0,
	},
	{
		// String equality compares 8 bytes at a time with a byte tail: cover
		// several words, a tail, a short string and mismatches in both parts.
		"string_eq_word_tail",
		`package main
main :: proc() -> int {
	a := "0123456789abcdefXYZ"
	b := "0123456789abcdefXYZ"
	c := "0123456789abcdefXYQ"
	d := "0123456789abcdefXY"
	if a != b { return 1 }
	if a == c { return 2 }
	if a == d { return 3 }
	e := "short"
	if e != "short" { return 4 }
	if e == "shorT" { return 5 }
	return 0
}`,
		0,
	},
	{
		// Parallel assignment through memory objects: both sources are read
		// before either target is written, so the swap exchanges them. A
		// sequential lowering would end with both equal to b^.
		"multi_assign_swap_mem",
		`package main
S :: struct { x: int, y: int }
swap :: #force_no_inline proc(a, b: ^S) {
	a^, b^ = b^, a^
}
main :: proc() -> int {
	a := S{1, 2}
	b := S{3, 4}
	swap(&a, &b)
	if a.x != 3 || a.y != 4 { return 1 }
	if b.x != 1 || b.y != 2 { return 2 }
	return 0
}`,
		0,
	},
	{
		// A defer in a multi-result procedure sees the values the return
		// statement produced: the named result locals are updated before the
		// defers run.
		"defer_reads_named_result",
		`package main
S :: struct { err: int }
f :: proc(s: ^S, x: int) -> (n: int, err: int) {
	defer s.err = err
	if x > 0 { return 0, 7 }
	return 1, 0
}
main :: proc() -> int {
	s: S
	n, e := f(&s, 1)
	if n != 0 || e != 7 { return 1 }
	if s.err != 7 { return 2 }
	return 0
}`,
		0,
	},
	{
		// or_return on a multi-return call whose error is a union (a memory
		// object read through the result buffer): the check reads the tag,
		// and the error edge copies the union into the result slot.
		"or_return_multi_union_err",
		`package main
G: int
Err :: union #shared_nil { ^int, ^bool }
step :: #force_no_inline proc(x: int) -> (int, Err) {
	if x < 0 { return 0, &G }
	return x * 2, nil
}
run :: #force_no_inline proc(n: int) -> (int, Err) {
	a := step(n) or_return
	return a + 1, nil
}
main :: proc() -> int {
	v, e := run(3)
	if e != nil { return 1 }
	if v != 7 { return 2 }
	_, e2 := run(-1)
	if e2 == nil { return 3 }
	return 0
}`,
		0,
	},
	{
		// Multi-result procedures may return aggregate (memory-object) results
		// through the hidden result buffer.
		"multi_return_aggregate",
		`package main
S :: struct { x: int }
f :: #force_no_inline proc(n: int) -> (int, S) {
	if n < 0 { return -1, S{7} }
	return n * 2, S{n + 1}
}
g :: #force_no_inline proc(n: int) -> (S, int) {
	return S{n}, n * 3
}
main :: proc() -> int {
	a, b := f(3)
	if a != 6 { return 1 }
	if b.x != 4 { return 2 }
	x, y := g(5)
	if x.x != 5 { return 3 }
	if y != 15 { return 4 }
	c, d := f(-2)
	if c != -1 { return 5 }
	if d.x != 7 { return 6 }
	return 0
}`,
		0,
	},
	{
		// A multi-result call spread into another call's arguments (M8.157):
		// sema expands it into per-result Multi_Result extracts sharing the
		// call node; lowering materializes the call once into its result
		// buffer and reads each slot, for direct and indirect calls, mixed
		// with plain arguments, and forwarded back through a return.
		"multi_result_spread_args",
		`package main
calls: int
pair :: #force_no_inline proc(x: int) -> (int, int) { calls += 1; return x + 1, x + 2 }
use2 :: #force_no_inline proc(a, b: int) -> int { return a + b }
use3 :: #force_no_inline proc(a, b, c: int) -> int { return a + b + c }
conv :: #force_no_inline proc(a, b: int) -> (int, int) { return a, b }
probe :: #force_no_inline proc(x: int) -> int {
	if use2(pair(x)) != 85 { return 1 }
	if calls != 1 { return 2 }
	if use3(1, pair(x)) != 86 { return 3 }
	if calls != 2 { return 4 }
	return 0
}
probe_indirect :: #force_no_inline proc(p: proc(int) -> (int, int)) -> int {
	if use2(p(41)) != 85 { return 5 }
	if calls != 3 { return 6 }
	return 0
}
probe_forward :: #force_no_inline proc(x: int) -> (int, int) {
	return conv(pair(x))
}
main :: proc() -> int {
	calls = 0
	if probe(41) != 0 { return 1 }
	if probe_indirect(pair) != 0 { return 2 }
	a, b := probe_forward(41)
	if a + b != 85 { return 3 }
	if calls != 4 { return 4 }
	return 0
}`,
		0,
	},
	{
		// Spread into struct/array literal fields, and spreads whose results
		// are memory-class (a struct, a slice): the shared call still runs
		// exactly once per evaluation (M8.157).
		"multi_result_spread_literal",
		`package main
calls: int
backing := [1]int{41}
S :: struct { f: int }
pair :: #force_no_inline proc(x: int) -> (int, int) { calls += 1; return x + 1, x + 2 }
pair_struct :: #force_no_inline proc() -> (S, int) { calls += 1; return S{f = 41}, 1 }
pair_slice :: #force_no_inline proc() -> ([]int, int) { calls += 1; return backing[:], 1 }
use_struct :: #force_no_inline proc(s: S, n: int) -> int { return s.f + n }
use_slice :: #force_no_inline proc(s: []int, n: int) -> int { return s[0] + n }
probe :: #force_no_inline proc() -> int {
	T :: struct { a, b: int }
	t := T{pair(41)}
	if t.a + t.b != 85 { return 1 }
	if calls != 1 { return 2 }
	arr := [2]int{pair(41)}
	if arr[0] + arr[1] != 85 { return 3 }
	if calls != 2 { return 4 }
	if use_struct(pair_struct()) != 42 { return 5 }
	if calls != 3 { return 6 }
	if use_slice(pair_slice()) != 42 { return 7 }
	if calls != 4 { return 8 }
	return 0
}
main :: proc() -> int {
	calls = 0
	return probe()
}`,
		0,
	},
	{
		// simd_deinterleave in declaration and assignment statement
		// position (M8.163): output g lane j is input lane g + j * n, the
		// operand is evaluated once per statement (the call counter), and
		// stride 1 / stride == lanes are the single-output and one-lane
		// ends. Values match the direct emitter and the oracle.
		"simd_deinterleave_stmt",
		`package main
calls: int
make4 :: #force_no_inline proc() -> #simd[4]f32 { calls += 1; return {10, 20, 30, 40} }
probe :: #force_no_inline proc() -> int {
	v := #simd[4]f32{10, 20, 30, 40}
	a, b := simd_deinterleave(v, 2)
	if a != (#simd[2]f32{10, 30}) { return 1 }
	if b != (#simd[2]f32{20, 40}) { return 2 }
	c: #simd[2]f32
	d: #simd[2]f32
	c, d = simd_deinterleave(make4(), 2)
	if calls != 1 { return 3 }
	if c != (#simd[2]f32{10, 30}) { return 4 }
	if d != (#simd[2]f32{20, 40}) { return 5 }
	one := simd_deinterleave(v, 1)
	if one != v { return 6 }
	vi := #simd[4]i32{7, 8, 9, 10}
	e0, e1, e2, e3 := simd_deinterleave(vi, 4)
	if e0 != (#simd[1]i32{7}) { return 7 }
	if e1 != (#simd[1]i32{8}) { return 8 }
	if e2 != (#simd[1]i32{9}) { return 9 }
	if e3 != (#simd[1]i32{10}) { return 10 }
	return 42
}
main :: proc() -> int {
	calls = 0
	return probe()
}`,
		42,
	},
	{
		// Wide and multi-way deinterleaves (M8.163): a 3-way split of a
		// 6-lane vector (a lane count the oracle's power-of-two rule
		// rejects, so this shape is odinc-checked only), a 4-way u8
		// split, a 256-bit input splitting to Vec128 outputs (stride 2)
		// and memory-class outputs (stride 4), and the core:image/jpeg
		// shape: #simd[64]u8 split 4 ways with the last output discarded.
		"simd_deinterleave_wide",
		`package main
probe :: #force_no_inline proc() -> int {
	v6 := #simd[6]i32{0, 1, 2, 3, 4, 5}
	x, y, z := simd_deinterleave(v6, 3)
	if x != (#simd[2]i32{0, 3}) { return 1 }
	if y != (#simd[2]i32{1, 4}) { return 2 }
	if z != (#simd[2]i32{2, 5}) { return 3 }
	v16 := #simd[16]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
	p, q, r, s := simd_deinterleave(v16, 4)
	if p != (#simd[4]u8{0, 4, 8, 12}) { return 4 }
	if q != (#simd[4]u8{1, 5, 9, 13}) { return 5 }
	if r != (#simd[4]u8{2, 6, 10, 14}) { return 6 }
	if s != (#simd[4]u8{3, 7, 11, 15}) { return 7 }
	v8 := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	w1, w2 := simd_deinterleave(v8, 2)
	if w1 != (#simd[4]f32{1, 3, 5, 7}) { return 8 }
	if w2 != (#simd[4]f32{2, 4, 6, 8}) { return 9 }
	n1, n2, n3, n4 := simd_deinterleave(v8, 4)
	if n1 != (#simd[2]f32{1, 5}) { return 10 }
	if n2 != (#simd[2]f32{2, 6}) { return 11 }
	if n3 != (#simd[2]f32{3, 7}) { return 12 }
	if n4 != (#simd[2]f32{4, 8}) { return 13 }
	v64: #simd[64]u8
	for i in 0 ..< 64 { v64 = simd_replace(v64, i, u8(i)) }
	r8, g8, b8, _ := simd_deinterleave(v64, 4)
	if r8 != (#simd[16]u8{0, 4, 8, 12, 16, 20, 24, 28, 32, 36, 40, 44, 48, 52, 56, 60}) { return 14 }
	if g8 != (#simd[16]u8{1, 5, 9, 13, 17, 21, 25, 29, 33, 37, 41, 45, 49, 53, 57, 61}) { return 15 }
	if b8 != (#simd[16]u8{2, 6, 10, 14, 18, 22, 26, 30, 34, 38, 42, 46, 50, 54, 58, 62}) { return 16 }
	return 42
}
main :: proc() -> int {
	return probe()
}`,
		42,
	},
	{
		"indirect_call",
		`package main
twice :: proc(x: int) -> int { return x * 2 }
apply :: proc(f: proc(int) -> int, x: int) -> int { return f(x) }
main :: proc() -> int {
	f: proc(int) -> int = twice
	if f(3) != 6 { return 1 }
	if apply(twice, 4) != 8 { return 2 }
	g := f
	if g(5) != 10 { return 3 }
	return 0
}`,
		0,
	},
	{
		"cap_and_cstring",
		`package main
main :: proc() -> int {
	a: [4]int
	if cap(a) != 4 { return 1 }
	s := "hi"
	c := cstring(s)
	if c == nil { return 2 }
	return 0
}`,
		0,
	},
	{
		// The ternary's arms are untyped rune constants joined under the
		// byte type the call argument gives the expression.
		"ternary_arm_context",
		`package main
write_byte :: proc(b: byte) -> int {
	return int(b)
}
main :: proc() -> int {
	x := true
	return write_byte(x ? 'a' : 'b')
}`,
		97,
	},
	{
		// count_ones masks the operand to its declared width first, so a
		// sign-extended negative i32 counts 32 ones, not 64.
		"count_ones",
		`package main
main :: proc() -> int {
	if count_ones(u64(0xF0F0)) != 8 { return 1 }
	if count_ones(u8(0b1010_1010)) != 4 { return 2 }
	if count_ones(i32(-1)) != 32 { return 3 }
	if count_ones(u16(0)) != 0 { return 4 }
	return 0
}`,
		0,
	},
	{
		// byte_swap reverses the bytes of the operand's storage width.
		"byte_swap",
		`package main
main :: proc() -> int {
	if byte_swap(u32(0x11223344)) != 0x44332211 { return 1 }
	if byte_swap(u16(0x1234)) != 0x3412 { return 2 }
	if byte_swap(u64(0x0102030405060708)) != 0x0807060504030201 { return 3 }
	if byte_swap(u8(0xAB)) != 0xAB { return 4 }
	return 0
}`,
		0,
	},
	{
		// Sets wider than 16 bytes are memory objects: their literals,
		// membership, equality, algebra, complement (masked to named bits),
		// orderings, iteration and compound assignment all lower to word
		// loops over the backing storage.
		"wide_bit_set_ops",
		`package main
Key :: enum { A = 0, B = 63, C = 64, D = 200, E = 348 }
Set :: bit_set[Key; [6]u64]
Num :: bit_set[5 ..< 130; [3]u64]
Tail :: bit_set[0 ..< 150; [5]u32]
count :: #force_no_inline proc(s: Set) -> int {
	n := 0
	for k in s {
		_ = k
		n += 1
	}
	return n
}
main :: proc() -> int {
	set := Set{.A, .B, .C, .E}
	if size_of(Set) != 48 { return 1 }
	if !(.E in set) || .D in set { return 2 }
	abcE := Set{.A, .B, .C, .E}
	if set != abcE { return 3 }
	u := set | Set{.D}
	if .D not_in u || .A not_in u { return 4 }
	i := set & Set{.A, .D}
	if .A not_in i || .D in i { return 5 }
	d := set - Set{.A}
	if .A in d || .C not_in d { return 6 }
	x := set ~ Set{.A, .D}
	if .A in x || .D not_in x { return 7 }
	c := ~Set{}
	if .A not_in c || .E not_in c { return 8 }
	if count(c) != 5 { return 9 }
	if count(~set) != 1 { return 10 }
	a := Set{.A}
	if !(a <= set) || set <= a { return 11 }
	if set < a { return 12 }
	cs := Set{.A}
	cs |= Set{.B, .E}
	cs &= Set{.B}
	b := Set{.B}
	if cs != b { return 13 }
	cs ~= Set{.C}
	bc := Set{.B, .C}
	if cs != bc { return 14 }
	cs -= Set{.C}
	if cs != b { return 15 }
	n := 0
	for k in set {
		_ = k
		n += 1
	}
	if n != 4 { return 16 }
	n2 := Num{5, 69, 129}
	tot := 0
	for v in n2 { tot += v }
	if tot != 203 { return 17 }
	if 4 in n2 || 130 in n2 { return 18 }
	t := Tail{0, 70, 149}
	if 0 not_in t || 70 not_in t || 149 not_in t { return 19 }
	if 1 in t || 71 in t { return 20 }
	tc := ~t
	if 0 in tc || 70 in tc || 1 not_in tc { return 21 }
	return 42
}`,
		42,
	},
	{
		// A wide bit set is a memory object, so its load/store is a value
		// copy: global, struct-field (non-zero offset), array element, slice
		// and pointer forms; by-value and #by_ptr parameters, sret returns,
		// multi-returns and or_return of a set result; union boxing with a
		// payload copy; transmute to the backing array and back; and the
		// whole-word plus tail-byte loops on odd-sized storage.
		"wide_bit_set_memory",
		`package main

Key :: enum u16 { A = 0, B = 63, C = 64, D = 200, E = 348 }
Set :: bit_set[Key; [6]u64]
Tail :: bit_set[0 ..< 150; [5]u32] // 20-byte storage: a 4-byte tail
Odd :: bit_set[0 ..< 136; [17]u8]  // 17-byte storage: a 1-byte tail
Wide :: bit_set[0 ..< 256; [4]u64]

gset: Set
gtail: Tail
gwide: Wide

Holder :: struct { pad: int, s: Set, n: int }

take_set :: #force_no_inline proc(s: Set) -> int {
	if .C in s { return 1 }
	return 0
}

take_ptr :: #force_no_inline proc(#by_ptr s: Set) -> int {
	if .E in s { return 1 }
	return 0
}

make_set :: #force_no_inline proc() -> Set {
	return Set{.B, .D}
}

multi :: #force_no_inline proc() -> (Set, int) {
	return Set{.A, .E}, 7
}

or_set :: #force_no_inline proc(ok: bool) -> (Set, bool) {
	if !ok { return {}, false }
	return Set{.C}, true
}

or_use :: #force_no_inline proc() -> (n: int, ok: bool) {
	s := or_set(true) or_return
	if .C not_in s { return 1, true }
	return 0, true
}

main :: proc() -> int {
	// Global set load/store through the data section.
	gset = Set{.A, .E}
	if .E not_in gset || .B in gset { return 1 }
	gtail = Tail{3, 149}
	if 3 not_in gtail || 149 not_in gtail { return 2 }
	gwide = Wide{0, 255}
	if 0 not_in gwide || 255 not_in gwide { return 3 }

	// A struct field at a non-zero offset, an array element, a slice and a
	// pointer indirection.
	h: Holder
	h.pad = 9
	h.s = gset
	h.n = 4
	if h.pad != 9 || h.n != 4 || .A not_in h.s || .E not_in h.s { return 4 }
	arr: [3]Set
	arr[2] = h.s
	arr[2] |= {.B}
	if .B not_in arr[2] || .B in arr[0] { return 5 }
	p := &arr[1]
	p^ = Set{.D}
	if .D not_in arr[1] { return 6 }
	sl := arr[:]
	sl[0] = Set{.C}
	if .C not_in arr[0] { return 7 }

	// Loads and stores copy: a compound assignment through one copy leaves
	// the source untouched.
	a := Set{.A}
	b := a
	b |= {.B}
	if .B in a { return 8 }
	c := arr[2]
	c &= ~Set{.B}
	if .B not_in arr[2] { return 9 }

	// By-value and #by_ptr parameters, sret returns, multi-returns and
	// or_return of a set result.
	if take_set(Set{.C}) != 1 { return 10 }
	if take_set(Set{.A}) != 0 { return 11 }
	pe := Set{.E}
	if take_ptr(pe) != 1 { return 12 }
	m := make_set()
	if .B not_in m || .D not_in m || .A in m { return 13 }
	mm, n := multi()
	if n != 7 || .A not_in mm || .E not_in mm { return 14 }
	if n2, ok := or_use(); n2 != 0 || !ok { return 15 }

	// Union boxing and a type assertion payload copy.
	U :: union { Set, Tail, int }
	u: U = Set{.D}
	if v, vok := u.(Set); vok {
		if .D not_in v { return 16 }
	} else { return 17 }
	u = 5
	if v, vok := u.(int); vok {
		if v != 5 { return 18 }
	} else { return 19 }

	// Transmute to the backing array and back.
	words := transmute([6]u64) Set{.B}
	if words[0] != (u64(1) << 63) { return 20 }
	back := transmute(Set) words
	if .B not_in back { return 21 }

	// Odd-sized storage: membership and complement walk whole words plus
	// the tail bytes.
	o := Odd{0, 8, 128, 135}
	if 135 not_in o || 127 in o { return 22 }
	o2 := o
	o2 |= Odd{64}
	if 64 not_in o2 || 64 in o { return 23 }
	t := Tail{0, 70, 149}
	tc := ~t
	if 0 in tc || 70 in tc || 1 not_in tc { return 24 }
	return 42
}`,
		42,
	},
	{
		// A narrow bit set's complement keeps only the bits that name an
		// element: sparse enum values and an integer element range both
		// mask, and a 2-word set masks the high lane too - a plain bitwise
		// complement of the backing words would leave bits no element can
		// address.
		"narrow_bit_set_complement_mask",
		`package main
E8 :: enum u8 { A = 0, C = 2, F = 5 }
S8 :: bit_set[E8; u8]
E16 :: enum u16 { A = 0, C = 2, F = 9 }
S16 :: bit_set[E16; u16]
E64 :: enum u64 { A = 0, C = 2, Z = 60 }
S64 :: bit_set[E64; u64]
E128 :: enum u8 { A = 0, C = 2, Z = 100 }
S128 :: bit_set[E128; [2]u64]
R :: bit_set[3 ..< 8; u8]
main :: proc() -> int {
	a: S8 = {}
	if transmute(u8)(~a) != 0b10_0101 { return 1 }
	if transmute(u8)(~S8{.A}) != 0b10_0100 { return 2 }
	w: S128 = {}
	if ~w != (S128{.A, .C, .Z}) { return 3 }
	if ~(S128{.Z}) != (S128{.A, .C}) { return 4 }
	r: R = {3, 5}
	if transmute(u8)(~r) != 0b1_1010 { return 5 }
	h: S16 = {}
	if transmute(u16)(~h) != 0b10_0000_0101 { return 6 }
	q: S64 = {}
	if transmute(u64)(~q) != ((u64(1) << 60) | 5) { return 7 }
	return 0
}`,
		0,
	},
	{
		// One-word bit sets: '+' is union and '-' is set difference, never
		// integer add/sub (which carry between bits), for native and
		// endian-backed storage alike.
		"narrow_bit_set_algebra",
		`package main
B16 :: bit_set[0..<8; u16]
main :: proc() -> int {
	a: bit_set[0..<8; u16le] = {0, 2}
	b: bit_set[0..<8; u16le] = {1, 2, 7}
	if u16(transmute(u16le)(a + b)) != 0x87 { return 1 }
	if u16(transmute(u16le)(a - b)) != 0x01 { return 2 }
	ab: bit_set[0..<8; u16be] = {0, 2}
	bb: bit_set[0..<8; u16be] = {1, 2, 7}
	if u16(transmute(u16be)(ab + bb)) != 0x87 { return 3 }
	if u16(transmute(u16be)(ab - bb)) != 0x01 { return 4 }
	s: B16 = {3}
	s += {5}
	s -= {3}
	if s != (B16{5}) { return 5 }
	return 0
}`,
		0,
	},
	{
		// A scalar narrower than 64 bits converted to i128/u128 extends
		// through 64 bits: the low word must be the widened value, never the
		// narrow register with stale bits above its width.
		"narrow_to_128_extension",
		`package main
main :: proc() -> int {
	x: u16be = 0xe6cd
	u := u128(x)
	if u64(u) != 0xe6cd || u64(u >> 64) != 0 { return 1 }
	y: i8 = -3
	s := i128(y)
	if u64(s) != 0xfffffffffffffffd || u64(u128(s) >> 64) != 0xffffffffffffffff { return 2 }
	z: u32le = 0x80000000
	u2 := u128(z)
	if u64(u2) != 0x80000000 || u64(u2 >> 64) != 0 { return 3 }
	return 0
}`,
		0,
	},
	{
		// A 9-byte bit set is a two-word pair whose high word is exactly the
		// single tail byte: membership, literals, equality, orderings, set
		// algebra, complement (named mask), compound assignment, iteration
		// and nested aggregate equality all lower to word operations.
		"bit_set_pair_9",
		`package main

E :: enum u8 { A = 0, B = 63, C = 64, D = 71 }
S :: bit_set[E; [9]u8]

id :: proc(v: S) -> S { return v }

cmp :: proc(a, b: S) -> int {
	n := 0
	if a < b { n += 1 }
	if a <= b { n += 2 }
	if a > b { n += 4 }
	if a >= b { n += 8 }
	return n
}

main :: proc() -> int {
	if size_of(S) != 9 { return 1 }
	s := S{.A, .B, .C, .D}
	if .A not_in s || .D not_in s { return 2 }
	c := ~s
	if .A in c || .B in c { return 3 }
	u := s | S{.A}
	if u != s { return 5 }
	i := s & S{.A, .B}
	w := S{.A, .B}
	if i != w { return 6 }
	d := s - S{.A}
	if .A in d || .B not_in d { return 7 }
	x := s ~ S{.A, .B}
	if .A in x || .B in x || .C not_in x || .D not_in x { return 8 }
	n := 0
	for k in s { _ = k; n += 1 }
	if n != 4 { return 9 }
	cs := S{}
	cs |= S{.A, .C}
	cs &= S{.C, .D}
	q := S{.C}
	if cs != q { return 10 }
	cs ~= S{.D}
	q2 := S{.C, .D}
	if cs != q2 { return 11 }
	cs -= S{.C}
	q3 := S{.D}
	if cs != q3 { return 12 }
	cs += S{.A}
	q4 := S{.A, .D}
	if cs != q4 { return 13 }
	if cmp(S{.A}, S{.A, .B}) != 3 { return 14 }
	if cmp(S{.A, .B}, S{.A}) != 12 { return 15 }
	if cmp(S{.A}, S{.A}) != 10 { return 16 }
	P :: struct { tag: int, s: S }
	p := P{1, S{.A, .D}}
	pp := P{1, S{.A, .D}}
	r := P{1, S{.A}}
	if p != pp || p == r { return 17 }
	z := id(S{.C})
	zq := S{.C}
	if z != zq { return 18 }
	z0: S
	if s == z0 { return 19 }
	return 42
}`,
		42,
	},
	{
		// A 12-byte pair set (four tail bytes), including an integer element
		// range with a nonzero lower bound: the high word is the tail
		// zero-extended and comparisons take both words into account.
		"bit_set_pair_12",
		`package main

S :: bit_set[0 ..< 96; [3]u32]
T :: bit_set[5 ..< 101; [12]u8]

id :: proc(v: S) -> S { return v }

main :: proc() -> int {
	if size_of(S) != 12 || size_of(T) != 12 { return 1 }
	a := S{1, 70, 95}
	b := S{1, 70}
	if 1 not_in a || 95 not_in a || 2 in a { return 2 }
	if b > a || !(b <= a) || a <= b { return 3 }
	if !(a > b) || !(a >= b) { return 4 }
	if a == b || !(a != b) { return 5 }
	u := a | S{2}
	if 2 not_in u || 1 not_in u { return 6 }
	i := a & b
	if i != b { return 7 }
	d := a - b
	qd := S{95}
	if d != qd { return 8 }
	x := a ~ b
	if x != qd { return 9 }
	c := ~a
	if 1 in c || 0 not_in c || 94 not_in c { return 10 }
	n := 0
	for k in a { _ = k; n += 1 }
	if n != 3 { return 11 }
	cs := S{1}
	cs |= S{70}
	cs &= S{1, 70, 2}
	q := S{1, 70}
	if cs != q { return 12 }
	cs ~= S{1}
	q2 := S{70}
	if cs != q2 { return 13 }
	cs -= S{70}
	z0: S
	if cs != z0 { return 14 }
	t: T = {5, 6, 100}
	if 5 not_in t || 100 not_in t || 4 in t { return 15 }
	t |= T{7}
	if 7 not_in t { return 16 }
	tt := T{5}
	if !(tt <= t) || t <= tt { return 17 }
	P :: struct { tag: int, s: S }
	p := P{1, S{1, 70}}
	pp := P{1, S{1, 70}}
	r := P{2, S{1, 70}}
	if p != pp || p == r { return 18 }
	z := id(S{64, 65})
	zq := S{64, 65}
	if z != zq { return 19 }
	z2: S
	z3: S
	if z2 != z3 { return 20 }
	return 42
}`,
		42,
	},
	{
		// A 15-byte pair set (seven tail bytes), integer and sparse enum
		// elements: complement masks the high word to the named bits.
		"bit_set_pair_15",
		`package main

S :: bit_set[0 ..< 120; [15]u8]
E :: enum u16 { A = 0, M = 70, Z = 119 }
SE :: bit_set[E; [15]u8]

id :: proc(v: S) -> S { return v }

main :: proc() -> int {
	if size_of(S) != 15 || size_of(SE) != 15 { return 1 }
	a := S{7, 64, 119}
	if 7 not_in a || 64 not_in a || 119 not_in a || 8 in a { return 2 }
	c := ~a
	if 7 in c || 64 in c || 8 not_in c || 118 not_in c { return 3 }
	b := S{7, 64}
	if b > a || !(b <= a) || a <= b { return 4 }
	if !(a > b) { return 5 }
	u := a | b
	if u != a { return 6 }
	i := a & b
	if i != b { return 7 }
	d := a - b
	qd := S{119}
	if d != qd { return 8 }
	x := a ~ b
	if x != qd { return 9 }
	n := 0
	for k in a { _ = k; n += 1 }
	if n != 3 { return 10 }
	cs := S{0}
	cs |= S{70}
	cs &= S{0, 70, 119}
	q := S{0, 70}
	if cs != q { return 11 }
	cs ~= S{0}
	q2 := S{70}
	if cs != q2 { return 12 }
	cs -= S{70}
	z0: S
	if cs != z0 { return 13 }
	se: SE = {.A, .M, .Z}
	if .A not_in se || .Z not_in se || .M not_in se { return 14 }
	sc := ~se
	if .A in sc || .M in sc || .Z in sc { return 15 }
	se2 := se | SE{.A}
	if se2 != se { return 16 }
	P :: struct { tag: int, s: S, e: SE }
	p := P{1, S{1, 119}, SE{.M}}
	pp := P{1, S{1, 119}, SE{.M}}
	r := P{1, S{1, 119}, SE{.A}}
	if p != pp || p == r { return 17 }
	z := id(S{72})
	zq := S{72}
	if z != zq { return 18 }
	return 42
}`,
		42,
	},
	{
		// The overflow intrinsics return (wrapped value, did-overflow) for
		// every integer width; unsigned add/sub/mul.
		"overflow_add_sub_unsigned",
		`package main
main :: proc() -> int {
	{ v, f := overflow_add(u8(200), u8(100)); if v != 44 || !f { return 1 } }
	{ v, f := overflow_add(u8(10), u8(20)); if v != 30 || f { return 2 } }
	{ v, f := overflow_add(u8(255), u8(1)); if v != 0 || !f { return 3 } }
	{ v, f := overflow_add(u16(65535), u16(1)); if v != 0 || !f { return 4 } }
	{ v, f := overflow_add(u32(0xFFFFFFFF), u32(1)); if v != 0 || !f { return 5 } }
	{ v, f := overflow_add(u64(0xFFFFFFFFFFFFFFFF), u64(1)); if v != 0 || !f { return 6 } }
	{ v, f := overflow_add(u64(1 << 63), u64(1 << 63)); if v != 0 || !f { return 7 } }
	{ v, f := overflow_add(u64(0xFFFFFFFFFFFFFFFF), u64(0)); if v != 0xFFFFFFFFFFFFFFFF || f { return 8 } }
	{ v, f := overflow_sub(u8(10), u8(20)); if v != 246 || !f { return 9 } }
	{ v, f := overflow_sub(u8(20), u8(10)); if v != 10 || f { return 10 } }
	{ v, f := overflow_sub(u16(0), u16(1)); if v != 65535 || !f { return 11 } }
	{ v, f := overflow_sub(u32(5), u32(5)); if v != 0 || f { return 12 } }
	{ v, f := overflow_sub(u64(0), u64(1)); if v != 0xFFFFFFFFFFFFFFFF || !f { return 13 } }
	{ v, f := overflow_sub(u64(5), u64(5)); if v != 0 || f { return 14 } }
	return 0
}`,
		0,
	},
	{
		// Signed add/sub at every width, including the min/max edges.
		"overflow_add_sub_signed",
		`package main
main :: proc() -> int {
	{ v, f := overflow_add(i8(100), i8(100)); if v != -56 || !f { return 1 } }
	{ v, f := overflow_add(i8(100), i8(-100)); if v != 0 || f { return 2 } }
	{ v, f := overflow_add(i8(-128), i8(-1)); if v != 127 || !f { return 3 } }
	{ v, f := overflow_add(i8(-5), i8(3)); if v != -2 || f { return 4 } }
	{ v, f := overflow_add(i16(32767), i16(1)); if v != -32768 || !f { return 5 } }
	{ v, f := overflow_add(i16(100), i16(200)); if v != 300 || f { return 6 } }
	{ v, f := overflow_add(i32(0x7FFFFFFF), i32(1)); if v != -2147483648 || !f { return 7 } }
	{ v, f := overflow_add(i32(-5), i32(5)); if v != 0 || f { return 8 } }
	{ v, f := overflow_add(i64(0x7FFFFFFFFFFFFFFF), i64(1)); if v != -9223372036854775808 || !f { return 9 } }
	{ v, f := overflow_add(i64(-9223372036854775808), i64(-1)); if v != 9223372036854775807 || !f { return 10 } }
	{ v, f := overflow_add(i64(-9223372036854775808), i64(0x7FFFFFFFFFFFFFFF)); if v != -1 || f { return 11 } }
	{ v, f := overflow_add(i64(-5), i64(3)); if v != -2 || f { return 12 } }
	{ v, f := overflow_sub(i8(-100), i8(100)); if v != 56 || !f { return 13 } }
	{ v, f := overflow_sub(i8(-100), i8(-100)); if v != 0 || f { return 14 } }
	{ v, f := overflow_sub(i8(-128), i8(1)); if v != 127 || !f { return 15 } }
	{ v, f := overflow_sub(i16(-32768), i16(1)); if v != 32767 || !f { return 16 } }
	{ v, f := overflow_sub(i32(-2147483648), i32(1)); if v != 2147483647 || !f { return 17 } }
	{ v, f := overflow_sub(i64(-9223372036854775808), i64(1)); if v != 9223372036854775807 || !f { return 18 } }
	{ v, f := overflow_sub(i64(0x7FFFFFFFFFFFFFFF), i64(-9223372036854775808)); if v != -1 || !f { return 19 } }
	{ v, f := overflow_sub(i64(10), i64(20)); if v != -10 || f { return 20 } }
	return 0
}`,
		0,
	},
	{
		// Unsigned multiply: 8/16/32-bit products are exact in 64 bits and
		// checked by round trip, 64-bit ones by the product's high word.
		"overflow_mul_unsigned",
		`package main
main :: proc() -> int {
	{ v, f := overflow_mul(u8(20), u8(20)); if v != 144 || !f { return 1 } }
	{ v, f := overflow_mul(u8(10), u8(20)); if v != 200 || f { return 2 } }
	{ v, f := overflow_mul(u8(255), u8(255)); if v != 1 || !f { return 3 } }
	{ v, f := overflow_mul(u8(16), u8(16)); if v != 0 || !f { return 4 } }
	{ v, f := overflow_mul(u16(0x100), u16(0x100)); if v != 0 || !f { return 5 } }
	{ v, f := overflow_mul(u16(300), u16(200)); if v != 60000 || f { return 6 } }
	{ v, f := overflow_mul(u32(0x10000), u32(0x10000)); if v != 0 || !f { return 7 } }
	{ v, f := overflow_mul(u32(0xFFFF), u32(0xFFFF)); if v != 0xFFFE0001 || f { return 8 } }
	{ v, f := overflow_mul(u64(0x100000000), u64(0x100000000)); if v != 0 || !f { return 9 } }
	{ v, f := overflow_mul(u64(0xFFFFFFFF), u64(0xFFFFFFFF)); if v != 0xFFFFFFFE00000001 || f { return 10 } }
	{ v, f := overflow_mul(u64(1 << 63), u64(2)); if v != 0 || !f { return 11 } }
	{ v, f := overflow_mul(u64(0), u64(0xFFFFFFFFFFFFFFFF)); if v != 0 || f { return 12 } }
	return 0
}`,
		0,
	},
	{
		// Signed multiply, including min * -1 and the 64-bit high-word
		// correction for the sign of the operands.
		"overflow_mul_signed",
		`package main
main :: proc() -> int {
	{ v, f := overflow_mul(i8(100), i8(2)); if v != -56 || !f { return 1 } }
	{ v, f := overflow_mul(i8(-100), i8(1)); if v != -100 || f { return 2 } }
	{ v, f := overflow_mul(i8(-100), i8(2)); if v != 56 || !f { return 3 } }
	{ v, f := overflow_mul(i8(-128), i8(-1)); if v != -128 || !f { return 4 } }
	{ v, f := overflow_mul(i8(11), i8(11)); if v != 121 || f { return 5 } }
	{ v, f := overflow_mul(i16(0x100), i16(0x100)); if v != 0 || !f { return 6 } }
	{ v, f := overflow_mul(i16(100), i16(300)); if v != 30000 || f { return 7 } }
	{ v, f := overflow_mul(i16(-0x100), i16(0x100)); if v != 0 || !f { return 8 } }
	{ v, f := overflow_mul(i32(-0x10000), i32(0x10000)); if v != 0 || !f { return 9 } }
	{ v, f := overflow_mul(i32(46340), i32(46340)); if v != 2147395600 || f { return 10 } }
	{ v, f := overflow_mul(i32(46341), i32(46341)); if v != -2147479015 || !f { return 11 } }
	{ v, f := overflow_mul(i64(-9223372036854775808), i64(-1)); if v != -9223372036854775808 || !f { return 12 } }
	{ v, f := overflow_mul(i64(0x100000000), i64(0x100000000)); if v != 0 || !f { return 13 } }
	{ v, f := overflow_mul(i64(-2), i64(3)); if v != -6 || f { return 14 } }
	{ v, f := overflow_mul(i64(0x7FFFFFFFFFFFFFFF), i64(2)); if v != -2 || !f { return 15 } }
	{ v, f := overflow_mul(i64(-0x100000000), i64(0x100000000)); if v != 0 || !f { return 16 } }
	return 0
}`,
		0,
	},
	{
		// The two-value form in declarations, assignments, returns,
		// or_return/or_else and a union target.
		"overflow_forms",
		`package main
U :: union { u8, bool }
ret :: proc(a, b: u8) -> (u8, bool) {
	return overflow_add(a, b)
}
or_proc :: proc(a, b: u8) -> (res: u8, over: bool) {
	x := overflow_add(a, b) or_return
	return x, false
}
or_else_proc :: proc(a, b: u8) -> u8 {
	return overflow_add(a, b) or_else 77
}
main :: proc() -> int {
	v: u8
	ok: bool
	v, ok = overflow_add(u8(200), u8(100))
	if v != 44 || !ok { return 1 }
	r, ro := ret(200, 100)
	if r != 44 || !ro { return 2 }
	r, ro = ret(10, 20)
	if r != 30 || ro { return 3 }
	o, oo := or_proc(200, 100)
	if o != 44 || oo { return 4 }
	o, oo = or_proc(10, 20)
	if o != 0 || oo { return 5 }
	if or_else_proc(200, 100) != 44 { return 6 }
	if or_else_proc(10, 20) != 77 { return 7 }
	u: U
	u, ok = overflow_add(u8(200), u8(100))
	uv, is_u8 := u.(u8)
	if !is_u8 || uv != 44 || !ok { return 8 }
	return 0
}`,
		0,
	},
	{
		// @(deferred_out) runs the paired procedure with the call's result at
		// scope exit, by value (the result is captured when the call returns,
		// not when the deferred call runs).
		"deferred_out_result_variable",
		`package main

seen: int

record :: proc(v: int) {
	seen = v
}

@(deferred_out=record)
produce :: #force_no_inline proc(x: int) -> int {
	return x * 2
}

main :: proc() -> int {
	v: int
	{
		v = produce(21)
		if v != 42 { return 1 }
		if seen != 0 { return 2 }
	}
	if seen != 42 { return 3 }
	return 42
}`,
		42,
	},
	{
		// A discarded @(deferred_out) call still queues its paired procedure:
		// the result value is captured even when the caller ignores it.
		"deferred_out_discarded",
		`package main

count: int
last: int

bump :: proc(v: int) {
	count += 1
	last = v
}

@(deferred_out=bump)
seven :: #force_no_inline proc() -> int {
	return 7
}

main :: proc() -> int {
	{
		seven()
		if count != 0 { return 1 }
	}
	if count != 1 || last != 7 { return 2 }
	return 42
}`,
		42,
	},
	{
		// @(deferred_in_out) passes the input arguments first, then the
		// result, both captured at the call site.
		"deferred_in_out",
		`package main

combined: int

mix :: proc(x, r: int) {
	combined = x * 100 + r
}

@(deferred_in_out=mix)
scale :: #force_no_inline proc(x: int) -> int {
	return x * 3
}

main :: proc() -> int {
	{
		v := scale(5)
		if v != 15 { return 1 }
		if combined != 0 { return 2 }
	}
	if combined != 515 { return 3 }
	return 42
}`,
		42,
	},
	{
		// The by-pointer deferred kinds pass addresses: @(deferred_out_by_ptr)
		// gets ^result (sret, register-returned aggregate and multi-return
		// shapes), @(deferred_in_by_ptr) ^input, and @(deferred_in_out_by_ptr)
		// both in one call. The addresses point at call-site copies: later
		// writes to the caller's variable are not visible to the deferred
		// procedure, and its writes do not escape.
		"deferred_by_ptr",
		`package main

Big :: struct { a, b, c: int }
Small :: struct { a, b: int }

log: [8]int
n: int

release_ptr :: proc(v: ^Big) {
	log[n] = v.a
	n += 1
}

release_small_ptr :: proc(v: ^Small) {
	log[n] = v.a
	n += 1
}

release_inout_ptr :: proc(k: ^int, v: ^Big) {
	log[n] = v.a + k^
	n += 1
}

note_in_ptr :: proc(x: ^int) {
	log[n] = x^
	n += 1
	x^ = -1
}

acquire :: proc(x: int) -> Big {
	return {x, x + 1, x + 2}
}

@(deferred_out_by_ptr=release_ptr)
make_big :: #force_no_inline proc(x: int) -> Big {
	return acquire(x)
}

@(deferred_out_by_ptr=release_small_ptr)
make_small :: #force_no_inline proc(x: int) -> Small {
	return {x, x + 1}
}

@(deferred_in_out_by_ptr=release_inout_ptr)
make_inout :: #force_no_inline proc(x: int) -> Big {
	return acquire(x)
}

@(deferred_in_by_ptr=note_in_ptr)
scale :: #force_no_inline proc(x: int) -> int {
	return x * 3
}

note_big_ptr :: proc(v: ^Big) {
	log[n] = v.a
	n += 1
}

@(deferred_in_by_ptr=note_big_ptr)
pass_big :: #force_no_inline proc(v: Big) -> int {
	return v.a
}

main :: proc() -> int {
	{
		v := make_big(2)
		v.a = 200
	}
	if n != 1 || log[0] != 2 { return 1 }
	{
		s := make_small(7)
		s.a = 70
	}
	if n != 2 || log[1] != 7 { return 2 }
	{
		w := make_inout(5)
		w.a = 500
	}
	if n != 3 || log[2] != 10 { return 3 }
	{
		i := 5
		r := scale(i)
		if r != 15 { return 4 }
		if i != 5 { return 5 }
	}
	if n != 4 || log[3] != 5 { return 6 }
	{
		b := Big{9, 0, 0}
		r := pass_big(b)
		if r != 9 { return 7 }
		b.a = 99
	}
	if n < 5 { return 8 }
	if n > 5 { return 10 }
	if log[4] != 9 { return 9 }
	return 42
}`,
		42,
	},
	{
		// @(deferred_out_by_ptr) on a multi-return call: every result is
		// staged at the call site and passed by address. The in_out variant
		// queues one call with the input addresses first, and in_by_ptr
		// captures its input before the multi-result call.
		"deferred_by_ptr_multi",
		`package main

Big :: struct { a, b, c: int }
got: [8]int
n: int

take_two :: proc(x: ^Big, y: ^Big) {
	got[n] = x.a
	n += 1
	got[n] = y.a
	n += 1
}

take_inout :: proc(k: ^int, x: ^Big, y: ^Big) {
	got[n] = x.a + k^
	n += 1
	got[n] = y.a
	n += 1
}

note_in :: proc(x: ^int) {
	got[n] = x^
	n += 1
}

@(deferred_out_by_ptr=take_two)
pair :: #force_no_inline proc(x: int) -> (Big, Big) {
	return {x, x, x}, {x + 10, x + 10, x + 10}
}

@(deferred_in_out_by_ptr=take_inout)
pair_inout :: #force_no_inline proc(k: int) -> (Big, Big) {
	return {k, k, k}, {k + 10, k + 10, k + 10}
}

@(deferred_in_by_ptr=note_in)
pair_in :: #force_no_inline proc(x: int) -> (Big, Big) {
	return {x, x, x}, {x + 1, x + 1, x + 1}
}

main :: proc() -> int {
	{
		a, b := pair(3)
		a.a = 300
		b.a = 400
	}
	if n != 2 { return 1 }
	if got[0] != 3 || got[1] != 13 { return 2 }
	{
		c, d := pair_inout(2)
		c.a = 300
		d.a = 400
	}
	if n != 4 { return 3 }
	if got[2] != 4 || got[3] != 12 { return 4 }
	{
		pair_in(9)
	}
	if n != 5 { return 5 }
	if got[4] != 9 { return 6 }
	return 42
}`,
		42,
	},
	{
		// Two deferred calls in one scope run LIFO: the second call's deferred
		// procedure runs first.
		"deferred_out_lifo",
		`package main

order: [4]int
n: int

note :: proc(tag: int) {
	order[n] = tag
	n += 1
}

@(deferred_out=note)
first :: #force_no_inline proc() -> int {
	return 1
}

@(deferred_out=note)
second :: #force_no_inline proc() -> int {
	return 2
}

main :: proc() -> int {
	{
		first()
		second()
	}
	if n != 2 { return 1 }
	if order[0] != 2 || order[1] != 1 { return 2 }
	return 42
}`,
		42,
	},
	{
		// An early return from the scope runs the deferred call on the way
		// out; the normal exit runs it too.
		"deferred_out_early_return",
		`package main

seen: int

record :: proc(v: int) {
	seen = v
}

@(deferred_out=record)
nine :: #force_no_inline proc() -> int {
	return 9
}

maybe :: #force_no_inline proc(flag: bool) -> int {
	{
		v := nine()
		if flag {
			return v
		}
	}
	return 0
}

main :: proc() -> int {
	if maybe(true) != 9 { return 1 }
	if seen != 9 { return 2 }
	seen = 0
	if maybe(false) != 0 { return 3 }
	if seen != 9 { return 4 }
	return 42
}`,
		42,
	},
	{
		// Nested scopes run their deferred calls at their own exit, inner
		// scope first.
		"deferred_out_nested_scopes",
		`package main

trace: [8]int
n: int

note :: proc(tag: int) {
	trace[n] = tag
	n += 1
}

@(deferred_out=note)
outer :: #force_no_inline proc() -> int {
	return 1
}

@(deferred_out=note)
inner :: #force_no_inline proc() -> int {
	return 2
}

main :: proc() -> int {
	{
		outer()
		{
			inner()
		}
		if n != 1 || trace[0] != 2 { return 1 }
	}
	if n != 2 || trace[1] != 1 { return 2 }
	return 42
}`,
		42,
	},
	{
		// Multi-return @(deferred_out): every result is staged at the call
		// site and replayed as the paired procedure's parameters, including a
		// memory-class struct result (passed by address like the direct
		// emitter's frame temp).
		"deferred_out_multi_mem",
		`package main

S :: struct { a, b: int }

got: S

take :: proc(tag: int, s: S) {
	got = s
	if tag != 10 { got.a = -1 }
}

@(deferred_out=take)
pair :: #force_no_inline proc(x: int) -> (int, S) {
	return x, S{x + 1, x + 2}
}

main :: proc() -> int {
	{
		tag, s := pair(10)
		if tag != 10 || s.a != 11 || s.b != 12 { return 1 }
	}
	if got.a != 11 || got.b != 12 { return 2 }
	return 42
}`,
		42,
	},
	{
		// The deferred call registered while lowering a return expression runs
		// when the return statement leaves the procedure.
		"deferred_out_return_call",
		`package main

seen: int

record :: proc(v: int) {
	seen = v
}

@(deferred_out=record)
produce :: #force_no_inline proc(x: int) -> int {
	return x * 2
}

outer :: #force_no_inline proc() -> int {
	return produce(21)
}

main :: proc() -> int {
	if outer() != 42 { return 1 }
	if seen != 42 { return 2 }
	return 42
}`,
		42,
	},
	{
		// Indirect variadic calls through procedure values: an Odin `..T`
		// procedure type packs its tail into one slice argument (with
		// arguments, empty and spread forms), and a foreign procedure value
		// keeps its C variadic tail flat. The snprintf call is compiled on
		// every backend but not executed - the interpreter cannot run C
		// calls; its runtime behavior is covered by the foreign_variadic
		// pair differential and the e2e case.
		"indirect_variadic",
		`package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
}
sum :: proc(args: ..int) -> int {
	total := 0
	for a in args { total += a }
	return total
}
apply :: proc(f: proc(..int) -> int, extra: []int) -> int {
	return f(1, 2) + f() + f(..extra)
}
call_c :: proc(f: $F, buf: [^]u8, on: bool) -> i32 {
	if on {
		return f(buf, 64, "%d %.1f", 42, f32(2.5))
	}
	return 0
}
main :: proc() -> int {
	buf: [128]u8
	if call_c(snprintf, &buf[0], false) != 0 { return 1 }
	extra := []int{10, 30}
	if apply(sum, extra) != 43 { return 2 }
	return 42
}`,
		42,
	},
	{
		// C varargs: the #c_vararg parameter is a materialized []any, and
		// c_va_start fabricates a SysV va_list from it (mmap'd save area +
		// overflow area); c_va_arg reads the values back with the default
		// promotion of floats to double.
		"c_va_arg",
		`package main
sum :: proc "c" (n: int, #c_vararg args: ..any) -> int {
	list: c_va_list
	c_va_start(&list, args)
	total := n
	total += c_va_arg(&list, int)
	total += int(c_va_arg(&list, f64))
	s := c_va_arg(&list, string)
	c_va_end(&list)
	return total + len(s)
}
main :: proc() -> int {
	return sum(1, 2, f64(3.0), "abcd")
}`,
		10,
	},
	{
		// Machine-state builtins: the stack/frame addresses exist, the
		// return-address slot sits right above the frame pointer, and the
		// time-stamp counter never goes backwards. The interpreter models a
		// fake frame chain and a constant zero counter, so the exit code
		// matches the compiled program.
		"stack_frame_cycle",
		`package main
main :: proc() -> int {
	if uintptr(stack_pointer()) == 0 { return 1 }
	fp := uintptr(frame_address())
	if fp == 0 { return 2 }
	if uintptr(address_of_return_address()) != fp + 8 { return 3 }
	if uintptr(return_address()) == 0 { return 4 }
	return 42
}`,
		42,
	},
	{
		// #soa fixed arrays: element field stores, gathers, value/index
		// loops, and the &ref loop's snapshot merge.
		"soa_fixed_ops",
		`package main
P :: struct { x, y: f32 }
main :: proc() -> int {
	a: #soa[4]P
	for i in 0 ..< 4 {
		a[i].x = f32(i)
		a[i].y = f32(i) + 10
	}
	if a[2].x != 2 || a[2].y != 12 { return 1 }
	v := a[3]
	if v.x != 3 || v.y != 13 { return 2 }
	s := f32(0)
	for e in a { s += e.x + e.y }
	if s != 52 { return 3 }
	for &e in a { e.x += 100 }
	if a[0].x != 100 || a[3].x != 103 { return 4 }
	s = 0
	for e, i in a { s += e.x * f32(i) }
	if s != 614 { return 5 }
	return 42
}`,
		42,
	},
	{
		// A wide SIMD vector is a memory object in this IR: the local is an
		// alloca, copies are blits, and every lane-wise operation is a scalar
		// load/op/store loop. The literal fills the object, static and dynamic
		// indexing read and write single lanes, and + - * / (plus bitwise on
		// integer lanes) run over all lanes.
		"wide_simd_local_ops",
		`package main
main :: proc() -> int {
	v := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	w := v
	w = simd_replace(w, 0, 10)
	w = simd_replace(w, 3, simd_extract(w, 3) - 1)
	sum := v + w
	suma := transmute([8]f32)sum
	if suma[0] != 11 { return 1 }
	if suma[3] != 7 { return 2 }
	prod := v * w
	proda := transmute([8]f32)prod
	if proda[0] != 10 { return 3 }
	if proda[7] != 64 { return 4 }
	diff := v - w
	diffa := transmute([8]f32)diff
	if diffa[0] != -9 { return 5 }
	quot := #simd[8]f32{2, 4, 6, 8, 10, 12, 14, 16} / #simd[8]f32{2, 2, 2, 2, 2, 2, 2, 2}
	quota := transmute([8]f32)quot
	if quota[0] != 1 || quota[7] != 8 { return 6 }
	acc := f32(0)
	w = #simd[8]f32{0, 1, 2, 3, 4, 5, 6, 7}
	wa := transmute([8]f32)w
	for i in 0 ..< 8 {
		acc += wa[i]
	}
	if acc != 28 { return 7 }
	if len(v) != 8 { return 8 }
	if v != v { return 9 }
	if v == w { return 10 }
	c := v + v
	c += v
	ca := transmute([8]f32)c
	if ca[0] != 3 { return 11 }
	if simd_extract(v, 2) != 3 || simd_extract(v, 3) != 4 { return 12 }
	if simd_extract(v, 5) != 6 { return 13 }
	r := simd_replace(v, 0, 42)
	ra := transmute([8]f32)r
	va := transmute([8]f32)v
	if ra[0] != 42 || va[0] != 1 { return 14 }
	return 42
}`,
		42,
	},
	{
		// #soa[dynamic; N] fixed-capacity arrays: inline columns, a runtime
		// length, appends clamped to the capacity.
		"soa_fixed_cap",
		`package main
P :: struct { x, y: int }
main :: proc() -> int {
	a: #soa[dynamic; 3]P
	for i in 0 ..< 5 {
		append(&a, P{i, i * 2})
	}
	if len(a) != 3 { return 1 }
	s := 0
	for e, i in a { s += e.x + e.y + i }
	if s != 12 { return 2 }
	a[1].x = 50
	if a[1].x != 50 || a[0].x != 0 { return 3 }
	return 42
}`,
		42,
	},
	{
		// Integer and half lanes: bitwise operators run lane-wise, half
		// arithmetic widens each lane to f32 and narrows back, and a 32-byte
		// vector passed by value and returned through the hidden result
		// buffer keeps its lanes.
		"wide_simd_lanes_abi",
		`package main
id :: #force_no_inline proc(v: #simd[8]f32) -> #simd[8]f32 {
	return v
}
main :: proc() -> int {
	a := #simd[8]u32{1, 2, 3, 4, 5, 6, 7, 8}
	b := a & #simd[8]u32{255, 255, 255, 255, 255, 255, 255, 255}
	ba := transmute([8]u32)b
	if ba[4] != 5 { return 1 }
	c := a | #simd[8]u32{16, 16, 16, 16, 16, 16, 16, 16}
	ca := transmute([8]u32)c
	if ca[0] != 17 { return 2 }
	d := a ~ #simd[8]u32{1, 1, 1, 1, 1, 1, 1, 1}
	da := transmute([8]u32)d
	if da[1] != 3 { return 3 }
	h := #simd[16]f16{1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16}
	h2 := h + h
	h2a := transmute([16]f16)h2
	if h2a[0] != 2 || h2a[15] != 32 { return 4 }
	hd := h / #simd[16]f16{2,2,2,2,2,2,2,2,2,2,2,2,2,2,2,2}
	hda := transmute([16]f16)hd
	if hda[1] != 1 || hda[7] != 4 { return 5 }
	v := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	w := id(v)
	wa := transmute([8]f32)w
	if wa[0] != 1 || wa[7] != 8 { return 6 }
	return 42
}`,
		42,
	},
	{
		// Wide SIMD masks and folds: lane comparisons produce all-ones/zero
		// mask lanes (float, integer and half), shifts take a vector or a
		// scalar count, select copies whole mask lanes, min/max and the
		// horizontal reductions fold lanes, and the bit-gather extracts fold
		// lane bits into a bit set.
		"wide_simd_masks_folds",
		`package main
main :: proc() -> int {
	v := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	w := #simd[8]f32{8, 7, 6, 5, 4, 3, 2, 1}
	lt := simd_lanes_lt(v, w)
	lta := transmute([8]u32)lt
	if lta[0] == 0 { return 1 }
	if lta[4] != 0 { return 2 }
	eq := simd_lanes_eq(v, v)
	eqa := transmute([8]u32)eq
	if eqa[0] == 0 || eqa[7] == 0 { return 3 }
	ne := simd_lanes_ne(v, v)
	nea := transmute([8]u32)ne
	if nea[0] != 0 { return 4 }
	ge := simd_lanes_ge(v, w)
	gea := transmute([8]u32)ge
	if gea[0] != 0 || gea[7] == 0 { return 5 }
	sel := simd_select(lt, v, w)
	sela := transmute([8]f32)sel
	if sela[0] != 1 || sela[4] != 4 { return 6 }

	// select copies whole mask lanes: a non-zero mask lane with a zero low
	// byte still picks the whole true lane
	aa := #simd[8]u32{0x11111111, 0x22222222, 0x33333333, 0x44444444, 0x55555555, 0x66666666, 0x77777777, 0x88888888}
	bb := #simd[8]u32{0xAAAAAAAA, 0xBBBBBBBB, 0xCCCCCCCC, 0xDDDDDDDD, 0xEEEEEEEE, 0xFFFFFFFF, 0x12345678, 0x9ABCDEF0}
	mm := #simd[8]u32{0x100, 0, 0x80000000, 0, 0xFF, 0x10000, 0, 0x1000000}
	ssel := simd_select(mm, aa, bb)
	ssela := transmute([8]u32)ssel
	if ssela[0] != 0x11111111 || ssela[1] != 0xBBBBBBBB || ssela[2] != 0x33333333 { return 34 }
	if ssela[4] != 0x55555555 || ssela[5] != 0x66666666 || ssela[7] != 0x88888888 { return 35 }

	u := #simd[8]u32{1, 2, 3, 4, 5, 6, 7, 8}
	sh := simd_shl(u, #simd[8]u32{1, 2, 3, 4, 1, 2, 3, 4})
	sha := transmute([8]u32)sh
	if sha[0] != 2 || sha[7] != 128 { return 7 }
	sr := simd_shr(sh, #simd[8]u32{1, 2, 3, 4, 1, 2, 3, 4})
	sra := transmute([8]u32)sr
	if sra[0] != 1 || sra[7] != 8 { return 8 }
	ss := simd_shl(u, u32(2))
	ssaa := transmute([8]u32)ss
	if ssaa[0] != 4 || ssaa[7] != 32 { return 9 }
	sneg := #simd[8]i32{-8, -7, -6, -5, -4, -3, -2, -1}
	sar := simd_shr(sneg, #simd[8]i32{1, 1, 1, 1, 1, 1, 1, 1})
	sara := transmute([8]i32)sar
	if sara[0] != -4 || sara[7] != -1 { return 10 }
	// counts past the lane width: the 64-bit shift then truncates
	big := simd_shl(#simd[8]u8{1, 1, 1, 1, 1, 1, 1, 1}, #simd[8]u8{8, 9, 16, 7, 32, 33, 63, 64})
	biga := transmute([8]u8)big
	if biga[0] != 0 || biga[3] != 0x80 || biga[4] != 0 || biga[7] != 1 { return 36 }

	m := simd_min(v, w)
	ma := transmute([8]f32)m
	if ma[0] != 1 || ma[7] != 1 { return 11 }
	mx := simd_max(v, w)
	mxa := transmute([8]f32)mx
	if mxa[0] != 8 || mxa[7] != 8 { return 12 }
	mi := simd_min(#simd[8]i32{-3, 5, -7, 9, -1, 2, -4, 6}, #simd[8]i32{0, 0, 0, 0, 0, 0, 0, 0})
	mia := transmute([8]i32)mi
	if mia[0] != -3 || mia[1] != 0 || mia[2] != -7 { return 13 }

	ra := simd_reduce_add(#simd[8]i32{1, 2, 3, 4, 5, 6, 7, 8})
	if ra != 36 { return 14 }
	rmax := simd_reduce_max(#simd[8]f32{1, 9, 3, 4, 5, 6, 7, 2})
	if rmax != 9 { return 15 }
	rmin := simd_reduce_min(#simd[8]u32{7, 9, 3, 4, 5, 6, 1, 2})
	if rmin != 1 { return 16 }
	rxor := simd_reduce_xor(#simd[8]u32{1, 2, 3, 4, 5, 6, 7, 8})
	if rxor != 8 { return 17 }
	r8 := simd_reduce_min(#simd[8]i8{-5, 3, -1, 2, 7, -9, 0, 4})
	if r8 != -9 { return 37 }

	bs := simd_extract_lsbs(#simd[8]u8{1, 0, 1, 0, 0, 1, 1, 0})
	if !(0 in bs) || (1 in bs) || !(5 in bs) || !(6 in bs) { return 18 }
	bmsb := simd_extract_msbs(#simd[8]u8{0x80, 0x01, 0x80, 0, 0, 0x80, 0, 0x80})
	if !(0 in bmsb) || (1 in bmsb) || !(5 in bmsb) || !(7 in bmsb) { return 19 }
	bs16 := simd_extract_lsbs(#simd[4]u32{1, 0, 1, 1})
	if !(0 in bs16) || (1 in bs16) || !(2 in bs16) || !(3 in bs16) { return 20 }

	h := #simd[16]f16{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	hlt := simd_lanes_lt(h, #simd[16]f16{16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1})
	hlta := transmute([16]u16)hlt
	if hlta[0] == 0 || hlta[15] != 0 { return 21 }
	hr := simd_reduce_add(h)
	if transmute(u16)hr != 0x5840 { return 38 } // 136.0 as a half: per-step rounded sum
	d := #simd[4]f64{1, 2, 3, 4}
	dle := simd_lanes_le(d, #simd[4]f64{1, 1, 4, 4})
	dlea := transmute([4]u64)dle
	if dlea[0] == 0 || dlea[1] != 0 || dlea[2] == 0 || dlea[3] == 0 { return 22 }

	nan := transmute(f32)u32(0x7fc0_0000)
	n := #simd[8]f32{nan, 0, 0, 0, 0, 0, 0, 0}
	nlt := transmute([8]u32)simd_lanes_lt(n, n)
	if nlt[0] != 0 { return 23 }
	neq := transmute([8]u32)simd_lanes_eq(n, n)
	if neq[0] != 0 { return 24 }
	nne := transmute([8]u32)simd_lanes_ne(n, n)
	if nne[0] == 0 { return 25 }
	nmax := simd_reduce_max(#simd[8]f32{1, nan, 3, 0, 2, 5, 4, 6})
	if nmax != 6 { return 39 }

	q := #simd[4]u64{1, 2, 3, 4}
	ql := simd_lanes_lt(q, #simd[4]u64{4, 3, 2, 1})
	qla := transmute([4]u64)ql
	if qla[0] == 0 || qla[3] != 0 { return 26 }
	qs := simd_shl(q, #simd[4]u64{1, 2, 3, 4})
	qsa := transmute([4]u64)qs
	if qsa[0] != 2 || qsa[3] != 64 { return 27 }
	qr := simd_reduce_max(q)
	if qr != 4 { return 28 }
	f2 := #simd[2]f32{1.5, 2.5}
	f2lt := simd_lanes_lt(f2, #simd[2]f32{2.5, 1.5})
	f2lta := transmute([2]u32)f2lt
	if f2lta[0] == 0 || f2lta[1] != 0 { return 29 }
	f2s := simd_select(f2lt, f2, #simd[2]f32{9, 9})
	f2sa := transmute([2]f32)f2s
	if f2sa[0] != 1.5 || f2sa[1] != 9 { return 30 }
	f2sh := simd_shl(#simd[2]u32{1, 2}, u32(3))
	f2sha := transmute([2]u32)f2sh
	if f2sha[0] != 8 || f2sha[1] != 16 { return 31 }
	bs2 := simd_extract_msbs(#simd[16]u8{0x80, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80})
	if !(0 in bs2) || (1 in bs2) || !(2 in bs2) || !(15 in bs2) { return 32 }
	bs4 := simd_extract_lsbs(#simd[4]u64{1, 0, 1, 0})
	if !(0 in bs4) || (1 in bs4) || !(2 in bs4) || (3 in bs4) { return 33 }
	return 42
}`,
		42,
	},
	{
		// Bool lanes have no integer kind: the mask lane is a byte that is
		// all ones or zero, compared unsigned (the direct emitter loads the
		// byte zero-extended and never treats it as signed). 4-, 8-, 12- and
		// 32-byte vectors are memory objects; the 16-byte one goes through
		// the packed Vec128 form.
		"simd_bool_mask_lanes",
		`package main
main :: proc() -> int {
	a := #simd[8]bool{true, false, true, false, true, false, true, false}
	b := #simd[8]bool{false, false, true, true, false, false, true, true}
	eq := transmute([8]u8)simd_lanes_eq(a, b)
	if eq[0] != 0 || eq[1] == 0 || eq[3] != 0 { return 1 }
	ne := transmute([8]u8)simd_lanes_ne(a, b)
	if ne[0] == 0 || ne[2] != 0 || ne[3] == 0 { return 2 }
	lt := transmute([8]u8)simd_lanes_lt(a, b)
	if lt[0] != 0 || lt[3] == 0 || lt[7] == 0 { return 3 }
	le := transmute([8]u8)simd_lanes_le(a, b)
	if le[0] != 0 || le[1] == 0 || le[7] == 0 { return 4 }
	gt := transmute([8]u8)simd_lanes_gt(a, b)
	if gt[0] == 0 || gt[3] != 0 || gt[4] == 0 { return 5 }
	ge := transmute([8]u8)simd_lanes_ge(a, b)
	if ge[0] == 0 || ge[3] != 0 || ge[7] != 0 { return 6 }

	c := #simd[16]bool{true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false}
	d := #simd[16]bool{false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true}
	ceq := transmute([16]u8)simd_lanes_eq(c, d)
	if ceq[0] != 0 || ceq[2] == 0 { return 7 }
	clt := transmute([16]u8)simd_lanes_lt(c, d)
	cgt := transmute([16]u8)simd_lanes_gt(c, d)
	if clt[3] == 0 || cgt[4] == 0 { return 8 }

	e := #simd[4]bool{true, true, false, false}
	f := #simd[4]bool{false, true, true, false}
	eeq := transmute([4]u8)simd_lanes_eq(e, f)
	if eeq[0] != 0 || eeq[1] == 0 { return 9 }
	ele := transmute([4]u8)simd_lanes_le(e, f)
	ege := transmute([4]u8)simd_lanes_ge(e, f)
	if ele[2] == 0 || ege[3] == 0 { return 10 }

	g := #simd[12]bool{true, false, true, false, true, false, true, false, true, false, true, false}
	h := #simd[12]bool{false, false, true, true, false, false, true, true, false, false, true, true}
	geq := transmute([12]u8)simd_lanes_eq(g, h)
	if geq[0] != 0 || geq[10] == 0 { return 11 }
	glt := transmute([12]u8)simd_lanes_lt(g, h)
	ggt := transmute([12]u8)simd_lanes_gt(g, h)
	if glt[3] == 0 || ggt[3] != 0 { return 12 }

	i := #simd[32]bool{true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false, true, false}
	j := #simd[32]bool{false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true, false, false, true, true}
	ieq := transmute([32]u8)simd_lanes_eq(i, j)
	if ieq[0] != 0 || ieq[30] == 0 { return 13 }
	ilt := transmute([32]u8)simd_lanes_lt(i, j)
	igt := transmute([32]u8)simd_lanes_gt(i, j)
	if ilt[3] == 0 || igt[3] != 0 { return 14 }
	return 42
}`,
		42,
	},
	{
		// make of an #soa inside a contextless procedure: the column block
		// comes from the mmap allocator (the direct emitter's fallback for a
		// procedure with no context) and the header keeps a zero allocator.
		"soa_contextless_make",
		`package main
P :: struct { x, y: int }
sum_ctxless :: proc(n: int) -> int {
	d := make(#soa[dynamic]P, n, n)
	s := 0
	for i in 0 ..< n {
		d[i] = P{i, 2 * i}
	}
	for v in d {
		s += v.x + v.y
	}
	return s
}
main :: proc() -> int {
	if sum_ctxless(4) != 18 { return 1 }
	return 42
}`,
		42,
	},
	{
		// 8-byte (one-word) SIMD vectors: a local, a copy, a literal, static
		// and dynamic lane access, extraction and replacement, the
		// element-wise operators for float and integer lanes, mask compares,
		// lane conversions, a struct field, an array element, and a by-value
		// parameter/result all keep working on the one-word object.
		"simd64_local_ops",
		`package main
double :: proc(v: #simd[2]f32) -> #simd[2]f32 { return v + v }
main :: proc() -> int {
	f := #simd[2]f32{1.5, 4.5}
	g := #simd[2]f32{2.5, 0.5}
	h := f
	ha := transmute([2]f32)h
	if ha[0] != 1.5 || ha[1] != 4.5 { return 1 }
	sum := f + g
	suma := transmute([2]f32)sum
	if suma[0] != 4 || suma[1] != 5 { return 2 }
	diff := f - g
	diffa := transmute([2]f32)diff
	if diffa[0] != -1 || diffa[1] != 4 { return 3 }
	prod := f * g
	proda := transmute([2]f32)prod
	if proda[0] != 3.75 || proda[1] != 2.25 { return 4 }
	quot := f / g
	quota := transmute([2]f32)quot
	if quota[0] != 0.6 || quota[1] != 9 { return 5 }
	neg := -f
	nega := transmute([2]f32)neg
	if nega[0] != -1.5 || nega[1] != -4.5 { return 6 }
	ab := simd_abs(neg)
	aba := transmute([2]f32)ab
	if aba[0] != 1.5 || aba[1] != 4.5 { return 7 }
	lo := simd_min(f, g)
	hi := simd_max(f, g)
	loa := transmute([2]f32)lo
	hia := transmute([2]f32)hi
	if loa[0] != 1.5 || loa[1] != 0.5 { return 8 }
	if hia[0] != 2.5 || hia[1] != 4.5 { return 9 }

	i := #simd[2]i32{-5, 7}
	j := #simd[2]i32{3, -10}
	ii := i + j
	iia := transmute([2]i32)ii
	if iia[0] != -2 || iia[1] != -3 { return 10 }
	im := i * j
	ima := transmute([2]i32)im
	if ima[0] != -15 || ima[1] != -70 { return 11 }
	an := i & j
	orr := i | j
	xor := i ~ j
	ana := transmute([2]i32)an
	ora := transmute([2]i32)orr
	xa := transmute([2]i32)xor
	if ana[0] != 3 || ana[1] != 6 { return 12 }
	if ora[0] != -5 || ora[1] != -9 { return 13 }
	if xa[0] != -8 || xa[1] != -15 { return 14 }
	sh := simd_shl(j, #simd[2]u32{1, 2})
	sha := transmute([2]i32)sh
	if sha[0] != 6 || sha[1] != -40 { return 15 }
	sr := simd_shr(sh, #simd[2]u32{1, 1})
	sra := transmute([2]i32)sr
	if sra[0] != 3 || sra[1] != -20 { return 16 }
	mn := simd_min(i, j)
	mx := simd_max(i, j)
	mna := transmute([2]i32)mn
	mxa := transmute([2]i32)mx
	if mna[0] != -5 || mna[1] != -10 { return 17 }
	if mxa[0] != 3 || mxa[1] != 7 { return 18 }

	u := #simd[8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	uw := u + #simd[8]u8{10, 20, 30, 40, 50, 60, 70, 80}
	uwa := transmute([8]u8)uw
	if uwa[0] != 11 || uwa[7] != 88 { return 19 }
	h16 := #simd[4]u16{300, 400, 500, 600}
	h16b := h16 * #simd[4]u16{2, 2, 2, 2}
	h16ba := transmute([4]u16)h16b
	if h16ba[0] != 600 || h16ba[3] != 1200 { return 20 }
	q := #simd[1]u64{7}
	qb := q * #simd[1]u64{6}
	qba := transmute([1]u64)qb
	if qba[0] != 42 { return 21 }

	if simd_extract(f, 1) != 4.5 { return 22 }
	r := simd_replace(f, 0, 9.0)
	ra := transmute([2]f32)r
	fa2 := transmute([2]f32)f
	if ra[0] != 9 || fa2[0] != 1.5 { return 23 }
	idx := 1
	if simd_extract(i, idx) != 7 { return 24 }
	ir := simd_replace(i, idx, 42)
	ira := transmute([2]i32)ir
	ia3 := transmute([2]i32)i
	if ira[1] != 42 || ia3[1] != 7 { return 25 }

	m := simd_lanes_lt(f, g)
	ma := transmute([2]u32)m
	if ma[0] == 0 || ma[1] != 0 { return 26 }

	ci := (#simd[2]i32)(f)
	cia := transmute([2]i32)ci
	if cia[0] != 1 || cia[1] != 4 { return 27 }
	cf := (#simd[2]f32)(i)
	cfa := transmute([2]f32)cf
	if cfa[0] != -5 || cfa[1] != 7 { return 28 }
	tm := transmute(#simd[1]u64)f
	tma := transmute([1]u64)tm
	if tma[0] == 0 { return 29 }

	S :: struct { v: #simd[2]f32, n: int }
	s: S
	s.v = f
	s.n = 3
	sva := transmute([2]f32)s.v
	if sva[1] != 4.5 || s.n != 3 { return 30 }
	arr: [2]#simd[2]f32
	arr[0] = f
	arr[1] = g
	arra := transmute([2]f32)arr[1]
	if arra[0] != 2.5 { return 31 }

	d := double(f)
	da3 := transmute([2]f32)d
	if da3[0] != 3 || da3[1] != 9 { return 32 }
	dbl := double(f)
	dbla := transmute([2]f32)dbl
	if dbla[1] != 9 { return 37 }
	pv := &f
	pv^ = g
	fa3 := transmute([2]f32)f
	if fa3[0] != 2.5 { return 38 }

	if simd_reduce_min(j) != -10 { return 33 }
	if simd_reduce_max(u) != 8 { return 34 }
	if simd_reduce_or(i) != -1 { return 35 }
	f1 := #simd[1]f32{2.5}
	f1d := f1 * #simd[1]f32{4}
	f1da := transmute([1]f32)f1d
	if f1da[0] != 10 { return 36 }
	return 42
}`,
		42,
	},
	{
		// Ordered lane comparisons of 64-bit lanes: SSE2 has no packed
		// 64-bit compare, so 16-byte vectors compare their lanes scalar
		// (signed and unsigned, every ordered predicate), and 32-byte
		// vectors keep the memory-object lane loop. Boundary values (the
		// signed extremes, the unsigned sign bit) pin the signedness.
		"simd_lanes_64bit_ordered",
		`package main
main :: proc() -> int {
	a := #simd[2]i64{-5, 7}
	b := #simd[2]i64{0, 10}
	lt := simd_lanes_lt(a, b)
	lta := transmute([2]u64)lt
	if lta[0] == 0 || lta[1] == 0 { return 1 }
	le := simd_lanes_le(b, a)
	lea := transmute([2]u64)le
	if lea[0] != 0 || lea[1] != 0 { return 2 }
	gt := simd_lanes_gt(b, a)
	gta := transmute([2]u64)gt
	if gta[0] == 0 || gta[1] == 0 { return 3 }
	ge := simd_lanes_ge(a, a)
	gea := transmute([2]u64)ge
	if gea[0] == 0 || gea[1] == 0 { return 4 }

	h := #simd[2]i64{0x7fffffffffffffff, -0x8000000000000000}
	k := #simd[2]i64{-1, 0}
	hl := simd_lanes_lt(h, k)
	hla := transmute([2]u64)hl
	if hla[0] != 0 || hla[1] == 0 { return 5 }

	u := #simd[2]u64{0x8000000000000000, 5}
	w := #simd[2]u64{1, 6}
	ul := simd_lanes_lt(u, w)
	ula := transmute([2]u64)ul
	if ula[0] != 0 || ula[1] == 0 { return 6 }
	ug := simd_lanes_gt(u, w)
	uga := transmute([2]u64)ug
	if uga[0] == 0 || uga[1] != 0 { return 7 }
	ule := simd_lanes_le(w, #simd[2]u64{0xffffffffffffffff, 0xffffffffffffffff})
	ulea := transmute([2]u64)ule
	if ulea[0] == 0 || ulea[1] == 0 { return 8 }

	x := #simd[4]i64{-1, 5, -5, 0x7fffffffffffffff}
	y := #simd[4]i64{0, 5, -4, -0x8000000000000000}
	xl := simd_lanes_lt(x, y)
	xla := transmute([4]u64)xl
	if xla[0] == 0 || xla[1] != 0 || xla[2] == 0 || xla[3] != 0 { return 9 }
	yu := #simd[4]u64{0xffffffffffffffff, 0, 5, 0x8000000000000000}
	zv := #simd[4]u64{0, 1, 5, 0x7fffffffffffffff}
	zg := simd_lanes_ge(yu, zv)
	zga := transmute([4]u64)zg
	if zga[0] == 0 || zga[1] != 0 || zga[2] == 0 || zga[3] == 0 { return 10 }

	msk := simd_lanes_lt(a, b)
	sel := simd_select(msk, a, b)
	sela := transmute([2]i64)sel
	if sela[0] != -5 || sela[1] != 7 { return 11 }
	ro := simd_reduce_or(xl)
	if ro == 0 { return 12 }
	return 42
}`,
		42,
	},
	{
		// Half vector arithmetic on 8-, 16- and 32-byte vectors: SSE has no
		// packed half forms, so every lane widens to f32, operates, and rounds
		// back to a half. The 16-byte vector (one XMM word) is spilled and
		// lowered lane by lane like the wider memory objects.
		"f16_vec_arith",
		`package main
main :: proc() -> int {
	a4 := #simd[4]f16{1.5, 2.0, -3.0, 0.5}
	b4 := #simd[4]f16{0.25, 4.0, 2.0, -2.0}
	s4 := a4 + b4
	s4a := transmute([4]f16)s4
	if s4a[0] != f16(1.75) || s4a[1] != f16(6.0) || s4a[2] != f16(-1.0) || s4a[3] != f16(-1.5) { return 1 }
	d4 := a4 - b4
	d4a := transmute([4]f16)d4
	if d4a[0] != f16(1.25) || d4a[1] != f16(-2.0) || d4a[2] != f16(-5.0) || d4a[3] != f16(2.5) { return 2 }
	p4 := a4 * b4
	p4a := transmute([4]f16)p4
	if p4a[0] != f16(0.375) || p4a[1] != f16(8.0) || p4a[2] != f16(-6.0) || p4a[3] != f16(-1.0) { return 3 }
	q4 := a4 / b4
	q4a := transmute([4]f16)q4
	if q4a[0] != f16(6.0) || q4a[1] != f16(0.5) || q4a[2] != f16(-1.5) || q4a[3] != f16(-0.25) { return 4 }

	a8 := #simd[8]f16{1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0}
	b8 := #simd[8]f16{0.25, 4.0, 2.0, -2.0, 0.5, 8.0, 3.0, -0.5}
	s8 := a8 + b8
	s8a := transmute([8]f16)s8
	if s8a[0] != f16(1.75) || s8a[3] != f16(-1.5) || s8a[4] != f16(10.5) || s8a[7] != f16(7.5) { return 5 }
	d8 := a8 - b8
	d8a := transmute([8]f16)d8
	if d8a[0] != f16(1.25) || d8a[3] != f16(2.5) || d8a[5] != f16(-7.875) || d8a[7] != f16(8.5) { return 6 }
	p8 := a8 * b8
	p8a := transmute([8]f16)p8
	if p8a[0] != f16(0.375) || p8a[2] != f16(-6.0) || p8a[4] != f16(5.0) || p8a[7] != f16(-4.0) { return 7 }
	q8 := a8 / b8
	q8a := transmute([8]f16)q8
	if q8a[0] != f16(6.0) || q8a[3] != f16(-0.25) || q8a[4] != f16(20.0) || q8a[7] != f16(-16.0) { return 8 }
	if transmute(u16)q8a[6] != 0xb555 { return 9 }

	a16 := #simd[16]f16{1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0, 1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0}
	b16 := #simd[16]f16{0.25, 4.0, 2.0, -2.0, 0.5, 8.0, 3.0, -0.5, 0.25, 4.0, 2.0, -2.0, 0.5, 8.0, 3.0, -0.5}
	s16 := a16 + b16
	s16a := transmute([16]f16)s16
	if s16a[0] != f16(1.75) || s16a[7] != f16(7.5) || s16a[8] != f16(1.75) || s16a[15] != f16(7.5) { return 10 }
	d16 := a16 - b16
	d16a := transmute([16]f16)d16
	if d16a[0] != f16(1.25) || d16a[5] != f16(-7.875) || d16a[9] != f16(-2.0) { return 11 }
	p16 := a16 * b16
	p16a := transmute([16]f16)p16
	if p16a[0] != f16(0.375) || p16a[2] != f16(-6.0) || p16a[10] != f16(-6.0) { return 12 }
	q16 := a16 / b16
	q16a := transmute([16]f16)q16
	if q16a[0] != f16(6.0) || q16a[4] != f16(20.0) || q16a[12] != f16(20.0) { return 13 }
	// Negation flips each half's sign bit on every width.
	na4 := -a4
	na4a := transmute([4]f16)na4
	if na4a[0] != f16(-1.5) || na4a[3] != f16(-0.5) { return 14 }
	na8 := -a8
	na8a := transmute([8]f16)na8
	if na8a[0] != f16(-1.5) || na8a[7] != f16(-8.0) { return 15 }
	na16 := -a16
	na16a := transmute([16]f16)na16
	if na16a[0] != f16(-1.5) || na16a[15] != f16(-8.0) { return 16 }
	return 42
}`,
		42,
	},
	{
		// Half vector min/max and arithmetic around NaN, infinities and -0.0:
		// minss/maxss return the second operand on a NaN or an equal pair,
		// arithmetic propagates NaN, and the sign of zero follows IEEE.
		"f16_vec_special",
		`package main
main :: proc() -> int {
	nan := transmute(f16)u16(0x7e00)
	inf := transmute(f16)u16(0x7c00)
	ninf := transmute(f16)u16(0xfc00)
	negz := transmute(f16)u16(0x8000)
	x := #simd[4]f16{nan, -0.0, inf, 3.0}
	y := #simd[4]f16{2.0, 2.0, 2.0, nan}
	m := simd_min(x, y)
	ma := transmute([4]u16)m
	if ma[0] != 0x4000 { return 1 }
	if ma[1] != 0x8000 { return 2 }
	if ma[2] != 0x4000 { return 3 }
	if ma[3] != 0x7e00 { return 4 }
	mx := simd_max(x, y)
	mxa := transmute([4]u16)mx
	if mxa[0] != 0x4000 { return 5 }
	if mxa[1] != 0x4000 { return 6 }
	if mxa[2] != 0x7c00 { return 7 }
	if mxa[3] != 0x7e00 { return 8 }
	// equal lanes: the second operand wins
	z := #simd[4]f16{0.0, -0.0, 0.0, -0.0}
	w := #simd[4]f16{-0.0, 0.0, -0.0, 0.0}
	mz := simd_min(z, w)
	mza := transmute([4]u16)mz
	if mza[0] != 0x8000 || mza[1] != 0x0000 { return 9 }
	if mza[2] != 0x8000 || mza[3] != 0x0000 { return 10 }
	xz := simd_max(z, w)
	xza := transmute([4]u16)xz
	if xza[0] != 0x8000 || xza[1] != 0x0000 { return 11 }
	sa := x + y
	saa := transmute([4]u16)sa
	if saa[0] != 0x7e00 || saa[1] != 0x4000 || saa[2] != 0x7c00 || saa[3] != 0x7e00 { return 12 }
	sb := x - y
	sba := transmute([4]u16)sb
	if sba[0] != 0x7e00 || sba[1] != 0xc000 || sba[2] != 0x7c00 { return 13 }
	pm := x * y
	pma := transmute([4]u16)pm
	if pma[0] != 0x7e00 || pma[1] != 0x8000 || pma[2] != 0x7c00 { return 14 }
	pd := x / y
	pda := transmute([4]u16)pd
	if pda[0] != 0x7e00 || pda[1] != 0x8000 || pda[2] != 0x7c00 { return 15 }
	// -inf lanes: min/max order them, and multiplying the two infinities is
	// still an infinity (only inf - inf is an invalid operation).
	ni := #simd[2]f16{ninf, inf}
	pi := #simd[2]f16{1.0, -1.0}
	mi := simd_min(ni, pi)
	mia := transmute([2]u16)mi
	if mia[0] != 0xfc00 || mia[1] != 0xbc00 { return 16 }
	xi := simd_max(ni, pi)
	xia := transmute([2]u16)xi
	if xia[0] != 0x3c00 || xia[1] != 0x7c00 { return 17 }
	mi2 := simd_min(ni, #simd[2]f16{negz, negz})
	mi2a := transmute([2]u16)mi2
	if mi2a[0] != 0xfc00 || mi2a[1] != 0x8000 { return 18 }
	// Negation flips the sign bit: -(-0.0) is +0.0 and -inf becomes inf.
	nn := -x
	nna := transmute([4]u16)nn
	if nna[1] != 0x0000 || nna[2] != 0xfc00 { return 19 }
	return 42
}`,
		42,
	},
	{
		// Half horizontal reductions on 8-, 16- and 32-byte vectors: add/mul
		// widen each lane and round back to a half after every step, min/max
		// ignore NaN lanes and keep the accumulator on an equal pair.
		"f16_vec_reduce",
		`package main
main :: proc() -> int {
	a4 := #simd[4]f16{1.5, 2.0, -3.0, 0.5}
	if transmute(u16)simd_reduce_add(a4) != 0x3c00 { return 1 }
	if transmute(u16)simd_reduce_mul(a4) != 0xc480 { return 2 }
	if transmute(u16)simd_reduce_min(a4) != 0xc200 { return 3 }
	if transmute(u16)simd_reduce_max(a4) != 0x4000 { return 4 }

	a8 := #simd[8]f16{1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0}
	if transmute(u16)simd_reduce_add(a8) != 0x4c88 { return 5 }
	if transmute(u16)simd_reduce_mul(a8) != 0x51a0 { return 6 }
	if transmute(u16)simd_reduce_min(a8) != 0xc200 { return 7 }
	if transmute(u16)simd_reduce_max(a8) != 0x4900 { return 8 }

	a16 := #simd[16]f16{1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0, 1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0}
	if transmute(u16)simd_reduce_add(a16) != 0x5088 { return 9 }
	if transmute(u16)simd_reduce_mul(a16) != 0x67e9 { return 10 }
	if transmute(u16)simd_reduce_min(a16) != 0xc200 { return 11 }
	if transmute(u16)simd_reduce_max(a16) != 0x4900 { return 12 }

	// Every step rounds to a half: 1 + 2^-11 stays 1 (ties to even) three
	// times, while an f32 accumulator would reach 1 + 2^-10.
	r := #simd[4]f16{1.0, 0.00048828125, 0.00048828125, 0.00048828125}
	if transmute(u16)simd_reduce_add(r) != 0x3c00 { return 13 }
	mr := #simd[4]f16{0.333251953125, 3.001953125, 1.0009765625, 1.0009765625}
	if transmute(u16)simd_reduce_mul(mr) != 0x3c02 { return 14 }

	// -0.0: add starts from +0.0, min/max keep the first lane.
	nz := #simd[4]f16{-0.0, -0.0, -0.0, -0.0}
	if transmute(u16)simd_reduce_add(nz) != 0x0000 { return 15 }
	if transmute(u16)simd_reduce_min(nz) != 0x8000 { return 16 }
	if transmute(u16)simd_reduce_max(nz) != 0x8000 { return 17 }

	// NaN: add propagates it, min/max ignore it wherever it sits.
	nan := transmute(f16)u16(0x7e00)
	nv := #simd[4]f16{nan, 1.0, 2.0, 0.5}
	if transmute(u16)simd_reduce_min(nv) != 0x3800 { return 18 }
	if transmute(u16)simd_reduce_max(nv) != 0x4000 { return 19 }
	if transmute(u16)simd_reduce_add(nv) != 0x7e00 { return 20 }
	nl := #simd[4]f16{1.0, 2.0, 0.5, nan}
	if transmute(u16)simd_reduce_min(nl) != 0x3800 { return 21 }
	if transmute(u16)simd_reduce_max(nl) != 0x4000 { return 22 }
	return 42
}`,
		42,
	},
	{
		// simd.select with mask and data lane sizes that differ: lane i of
		// the mask selects the whole data lane i, whatever the mask lane
		// width is (a non-zero mask lane selects, even with a zero low byte).
		"simd_select_lane_widths",
		`package main
main :: proc() -> int {
	m := #simd[4]u32{1, 0, 1, 1}
	a := #simd[4]u16{10, 20, 30, 40}
	b := #simd[4]u16{1, 2, 3, 4}
	r := simd_select(m, a, b)
	ra := transmute([4]u16)r
	if ra[0] != 10 || ra[1] != 2 || ra[2] != 30 || ra[3] != 40 { return 1 }
	mw := #simd[8]u32{1, 0, 0, 1, 1, 0, 0, 1}
	aw := #simd[8]u16{1, 2, 3, 4, 5, 6, 7, 8}
	bw := #simd[8]u16{11, 12, 13, 14, 15, 16, 17, 18}
	rw := simd_select(mw, aw, bw)
	rwa := transmute([8]u16)rw
	if rwa[0] != 1 || rwa[1] != 12 || rwa[2] != 13 || rwa[3] != 4 { return 2 }
	if rwa[4] != 5 || rwa[5] != 16 || rwa[6] != 17 || rwa[7] != 8 { return 3 }
	mn := #simd[8]u32{0x100, 0, 0x80000000, 0, 0xFF, 0, 0, 0x10000}
	rn := simd_select(mn, aw, bw)
	rna := transmute([8]u16)rn
	if rna[0] != 1 || rna[1] != 12 || rna[2] != 3 || rna[3] != 14 { return 4 }
	if rna[4] != 5 || rna[5] != 16 || rna[6] != 17 || rna[7] != 8 { return 5 }
	return 42
}`,
		42,
	},
	{
		// Bit-gather extracts spanning both words of the result: lane bit li
		// lands in bit li%64 of word li/64. The bit set representation holds
		// two words, so lanes past 128 are not representable and drop out.
		"simd_bit_gather_words",
		`package main
main :: proc() -> int {
	vb: [128]u8
	for i in 0 ..< 128 { vb[i] = u8(i) }
	v := transmute(#simd[128]u8)vb
	bs := simd_extract_lsbs(v)
	if !(1 in bs) || !(65 in bs) || !(127 in bs) { return 1 }
	if 0 in bs || 64 in bs || 2 in bs { return 2 }
	ms := simd_extract_msbs(v)
	if 0 in ms || 127 in ms { return 3 }
	hb: [128]u8
	hb[70] = 0xFF
	hb[100] = 0x80
	hb[101] = 1
	h := transmute(#simd[128]u8)hb
	hbs := simd_extract_lsbs(h)
	if !(70 in hbs) || 69 in hbs { return 4 }
	if !(101 in hbs) || 100 in hbs { return 5 }
	hms := simd_extract_msbs(h)
	if !(100 in hms) || !(70 in hms) { return 6 }
	if 101 in hms || 64 in hms || 0 in hms { return 7 }
	wb: [256]u8
	wb[3] = 1
	wb[129] = 1
	w := transmute(#simd[256]u8)wb
	wbs := simd_extract_lsbs(w)
	if !(3 in wbs) || 129 in wbs { return 8 }
	return 42
}`,
		42,
	},
	{
		// A float scalar shift count is a bit-pattern count, like a float
		// vector count lane: the shift uses the low bits of the float's
		// representation (1.1f = 0x3F8CCCCD shifts by 13, 2.2f64 by 26).
		"simd_shift_float_count",
		`package main
main :: proc() -> int {
	y := #simd[8]u32{1, 2, 3, 4, 5, 6, 7, 8}
	w: f32 = 1.1
	r3 := simd_shl(y, w)
	r3a := transmute([8]u32)r3
	if r3a[0] != 8192 || r3a[7] != 65536 { return 1 }
	wd: f64 = 2.2
	r4 := simd_shl(y, wd)
	r4a := transmute([8]u32)r4
	if r4a[0] != 67108864 || r4a[7] != 536870912 { return 2 }
	return 42
}`,
		42,
	},
	{
		// 12-byte SIMD around calls: SSE + SSEUP is one XMM register in the
		// ABI, both as an argument and as a result.
		"simd_vec12_call_abi",
		`package main
V3 :: #simd[3]f32
take :: #force_no_inline proc(v: V3) -> f32 {
	va := transmute([3]f32)v
	return va[0] + va[1] * 2 + va[2] * 3
}
ret :: #force_no_inline proc() -> V3 {
	return V3{7, 8, 9}
}
mix :: #force_no_inline proc(x: f32, v: V3, y: f32) -> f32 {
	va := transmute([3]f32)v
	return x + va[0] + va[1] + va[2] + y
}
main :: proc() -> int {
	v := V3{1.5, 2.5, 3.5}
	if take(v) != 17 { return 1 }
	r := ret()
	ra := transmute([3]f32)r
	if ra[0] != 7 || ra[1] != 8 || ra[2] != 9 { return 2 }
	if mix(1, v, 2) != 10.5 { return 3 }
	return 42
}`,
		42,
	},
	{
		// 16-byte float horizontal reductions: the Vec128 reduce folds float
		// lanes with their scalar operations (min/max keep the second operand
		// on NaN or equality).
		"simd_reduce_float_16",
		`package main
main :: proc() -> int {
	v := #simd[4]f32{1.5, 2.5, 3.5, 4.5}
	if simd_reduce_min(v) != 1.5 { return 1 }
	if simd_reduce_max(v) != 4.5 { return 2 }
	if simd_reduce_add(v) != 12 { return 3 }
	if simd_reduce_mul(v) != 1.5 * 2.5 * 3.5 * 4.5 { return 4 }
	d := #simd[2]f64{1.5, 2.5}
	if simd_reduce_min(d) != 1.5 { return 5 }
	if simd_reduce_max(d) != 2.5 { return 6 }
	if simd_reduce_add(d) != 4 { return 7 }
	return 42
}`,
		42,
	},
	{
		// return soa_unzip(x): a multi-result return forwards every unzip
		// slot - one slice per element field, an #soa view per split field.
		// The views alias the parent, so writes through them land there.
		"soa_return_unzip",
		`package main
P :: struct { #soa_split pos: [2]int, w: int }
unzip_all :: proc(s: #soa[]P) -> (#soa[][2]int, []int) {
	return soa_unzip(s)
}
main :: proc() -> int {
	s: #soa[3]P
	for i in 0 ..< 3 { s[i] = {pos = {i * 10, i * 10 + 1}, w = i * 6} }
	ps, ws := unzip_all(s[:])
	if len(ps) != 3 || len(ws) != 3 { return 1 }
	if ps[2][0] != 20 || ps[2][1] != 21 { return 2 }
	if ws[1] != 6 { return 3 }
	ps[0][0] = 77
	if s[0].pos[0] != 77 { return 4 }
	return 42
}`,
		42,
	},
	{
		// Whole multi-leaf field stores through an #soa index scatter into
		// the real columns (a gathered temporary would lose the write), and
		// a runtime lane index into a split field is its own column, as is a
		// multi-lane swizzle store.
		"soa_multileaf_index_store",
		`package main
V :: struct { x, y: f32 }
SP :: struct { #soa_split pos: V, #soa_split col: [4]u8, id: int }
g: u8 = 55
main :: proc() -> int {
	s: #soa[4]SP
	i := 2
	s[i].pos = {1, 2}
	s[i].col = {5, 6, 7, 8}
	s[i].id = 9
	if s[i].pos.x != 1 || s[i].pos.y != 2 { return 1 }
	w1 := [4]u8{5, 6, 7, 8}
	if s[i].col != w1 { return 2 }
	if s[i].id != 9 { return 3 }
	s[i].col.yx = {9, 8}
	w2 := [4]u8{8, 9, 7, 8}
	if s[i].col != w2 { return 4 }
	j := 2
	s[i].col[j] = g
	if s[i].col[2] != g { return 5 }
	p := &s[i]
	p.pos = {3, 4}
	if s[i].pos.x != 3 || s[i].pos.y != 4 { return 6 }
	p.col.xz = {1, 2}
	w3 := [4]u8{1, 9, 2, 8}
	if s[i].col != w3 { return 7 }
	return 42
}`,
		42,
	},
	{
		// Loop-carried split (M8.127): `acc` is live at the loop header and
		// used again after the pressure point in the body; under the pressure
		// of the 20 body values the linear allocator splits it inside the
		// loop (register at the header, spill slot in the body) and restores
		// the register at the latch. Both allocators and the direct emitter
		// must compute the same values (oracle-checked).
		"loop_carried_split",
		`package main
probe :: #force_no_inline proc(seed: int) -> int {
	acc := seed + seed
	out := 0
	for acc < 100000 {
		out += acc + seed
		a00 := seed + 1
		a01 := seed + 2
		a02 := seed + 3
		a03 := seed + 4
		a04 := seed + 5
		a05 := seed + 6
		a06 := seed + 7
		a07 := seed + 8
		a08 := seed + 9
		a09 := seed + 10
		a10 := seed + 11
		a11 := seed + 12
		a12 := seed + 13
		a13 := seed + 14
		a14 := seed + 15
		a15 := seed + 16
		a16 := seed + 17
		a17 := seed + 18
		a18 := seed + 19
		a19 := seed + 20
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09
		out += a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12
		out += a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02
		out += a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15
		out += a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05
		out += a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18
		out += a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08
		acc += (out % 10007) + seed
	}
	return out
}
main :: proc() -> int {
	if probe(3) != 923371 { return 1 }
	if probe(0) != 833357 { return 2 }
	if probe(7) != 796982 { return 3 }
	return 42
}`,
		42,
	},
	{
		// String ordering and cstring ordering through the Mem_Cmp helper
		// (M8.127): prefix rules both ways, equal operands, empty strings,
		// and nil cstrings first. Expect 1+2+4+8+16+64+128 = 223.
		"string_cmp_cstring_ops",
		`package main
lt :: #force_no_inline proc(a, b: string) -> bool { return a < b }
le :: #force_no_inline proc(a, b: string) -> bool { return a <= b }
gt :: #force_no_inline proc(a, b: string) -> bool { return a > b }
ge :: #force_no_inline proc(a, b: string) -> bool { return a >= b }
eqs :: #force_no_inline proc(a, b: string) -> bool { return a == b }
nes :: #force_no_inline proc(a, b: string) -> bool { return a != b }
clt :: #force_no_inline proc(a, b: cstring) -> bool { return a < b }
cgt :: #force_no_inline proc(a, b: cstring) -> bool { return a > b }
main :: proc() -> int {
	r := 0
	a := "alpha-alpha"
	b := "alpha-alphb"
	if lt(a, b) { r += 1 }
	if lt("ab", "abc") { r += 2 }
	if gt("abc", "ab") { r += 4 }
	if le(a, a) { r += 8 }
	if ge(a, b) { r += 16 }
	if eqs(a, b) { r += 32 }
	if nes(a, b) { r += 64 }
	cs1: cstring = "gamma"
	cs2: cstring = "delta"
	if cgt(cs1, cs2) { r += 128 }
	if !clt(cs1, cs2) { r += 16 }
	return r
}`,
		223,
	},
	{
		// cstring16 comparison through the two-byte-unit C_Str helper
		// (M8.136): every operator, a differing later unit, equal distinct
		// buffers, one-is-a-prefix, empty, nil (sorts first, equals only
		// nil), whole-unit vs byte ordering (0x0100 > 0x00FF), and deep
		// equality of a struct holding a cstring16. Exit 42 = all pass.
		"cstring16_cmp_ops",
		`package main
eq16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a == b }
ne16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a != b }
lt16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a < b }
le16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a <= b }
gt16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a > b }
ge16 :: #force_no_inline proc(a, b: cstring16) -> bool { return a >= b }
S :: struct { s: cstring16 }
seq :: #force_no_inline proc(a, b: S) -> bool { return a == b }
main :: proc() -> int {
	a: cstring16 = "alpha-alpha"
	b: cstring16 = "alpha-alphb"
	if !lt16(a, b) { return 1 }
	if !le16(a, b) { return 2 }
	if !gt16(b, a) { return 3 }
	if !ge16(b, a) { return 4 }
	if eq16(a, b) { return 5 }
	if !ne16(a, b) { return 6 }
	if !le16(a, a) { return 7 }
	if !ge16(a, a) { return 8 }
	g1: cstring16 = "gamma"
	g2: cstring16 = "gamma"
	if !eq16(g1, g2) { return 9 }
	p1: cstring16 = "ab"
	p2: cstring16 = "abc"
	if !lt16(p1, p2) { return 10 }
	if !gt16(p2, p1) { return 11 }
	e1: cstring16 = ""
	e2: cstring16 = ""
	if !eq16(e1, e2) { return 12 }
	one: cstring16 = "a"
	if !lt16(e1, one) { return 13 }
	n1: cstring16 = nil
	if !lt16(n1, e1) { return 14 }
	if eq16(n1, e1) { return 15 }
	if !eq16(n1, n1) { return 16 }
	if !ne16(n1, e1) { return 17 }
	if !gt16(one, n1) { return 18 }
	u_hi: cstring16 = "Ā"
	u_lo: cstring16 = "ÿ"
	if !gt16(u_hi, u_lo) { return 19 }
	if lt16(u_hi, u_lo) { return 20 }
	sa := S{"same"}
	sb := S{"same"}
	sc := S{"diff"}
	if !seq(sa, sb) { return 21 }
	if seq(sa, sc) { return 22 }
	return 42
}`,
		42,
	},
	{
		// complex32 movement only (M8.142): the 4-byte word rides the
		// Float-class paths as an opaque word through a parameter, a
		// return, locals, an if-join reassignment, a ternary phi and a
		// distinct type. No component access on the complex32 itself:
		// verification goes through the modelled complex128 conversion.
		"complex32_move",
		`package main
ident32 :: #force_no_inline proc(c: complex32) -> complex32 {
	return c
}

branchy32 :: #force_no_inline proc(c: complex32, use_alt: bool, alt: complex32) -> complex32 {
	r := c
	if use_alt {
		r = alt
	}
	s := use_alt ? alt : c
	t := ident32(r)
	if use_alt { return t }
	return s
}

C32 :: distinct complex32

identd32 :: #force_no_inline proc(c: C32) -> C32 {
	return c
}

main :: proc() -> int {
	a := complex(f16(1.5), f16(2.5))
	b := complex(f16(-3.25), f16(0.5))
	r := branchy32(a, false, b)
	q := complex128(r)
	if real(q) != 1.5 || imag(q) != 2.5 { return 1 }
	r2 := branchy32(a, true, b)
	q2 := complex128(r2)
	if real(q2) != -3.25 || imag(q2) != 0.5 { return 2 }
	d := identd32(C32(a))
	q3 := complex128(complex32(d))
	if real(q3) != 1.5 || imag(q3) != 2.5 { return 3 }
	local := ident32(b)
	q4 := complex128(local)
	if real(q4) != -3.25 || imag(q4) != 0.5 { return 4 }
	return 42
}`,
		42,
	},
	{
		// 128-bit shifts by a 2-word (u128) count: the count is one unsigned
		// 128-bit number, so a nonzero high word saturates (0, or the sign
		// fill for a signed right shift) even when the low word is small.
		// The negative i128 operand is a typed constant, which materializes
		// as a word pair. (Scalar pair ops execute word-wise in the
		// interpreter since M8.145; the natural runtime forms are covered
		// by pair_scalar_ops.)
		"pair_shift_wide_count",
		`package main
Y :: i128(-0x1000000000000000_0000000000000001)
M1 :: i128(-1)
shl_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { return a << n }
shr_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { return a >> n }
shl_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { return a << n }
shr_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { return a >> n }
shla_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { x := a; x <<= n; return x }
shra_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { x := a; x >>= n; return x }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	y: i128 = Y
	// Hex literals form the counts here (the M8.141 repro shape); the
	// natural (1 << 64) | 5 runtime form is covered by pair_scalar_ops
	// since the interpreter executes pair scalar ops word-wise (M8.145).
	w: u128 = 0x1_0000_0000_0000_0005
	w64: u128 = 0x1_0000_0000_0000_0000
	w63: u128 = 0x1_0000_0000_0000_003f
	if shl_u(x, 0) != x { return 1 }
	if shr_u(x, 0) != x { return 2 }
	if shl_u(x, 63) != 0x7f6e5d4c3b2a1908_0000000000000000 { return 3 }
	if shr_u(x, 63) != 0x2468acf13579bde1 { return 4 }
	if shl_u(x, 64) != 0xfedcba9876543210_0000000000000000 { return 5 }
	if shr_u(x, 64) != 0x123456789abcdef0 { return 6 }
	if shl_u(x, 127) != 0 { return 7 }
	if shr_u(x, 127) != 0 { return 8 }
	if shl_u(x, 128) != 0 { return 9 }
	if shr_u(x, 200) != 0 { return 10 }
	if shl_u(x, w) != 0 { return 11 }
	if shr_u(x, w) != 0 { return 12 }
	if shl_u(x, w64) != 0 { return 13 }
	if shr_u(x, w63) != 0 { return 14 }
	if shl_u(x, 5) != 0x468acf13579bde1f_db97530eca864200 { return 15 }
	if shr_u(x, 4) != 0x0123456789abcdef_0fedcba987654321 { return 16 }
	if shr_i(y, 0) != y { return 17 }
	if shr_i(y, 127) != M1 { return 18 }
	if shr_i(y, 128) != M1 { return 19 }
	if shr_i(y, 200) != M1 { return 20 }
	if shr_i(y, w) != M1 { return 21 }
	if shr_i(y, w64) != M1 { return 22 }
	if shl_i(y, 128) != 0 { return 23 }
	if shl_i(y, w) != 0 { return 24 }
	if u64(shl_i(y, 63)) != 0x8000000000000000 || u64(shl_i(y, 63) >> 64) != 0xffffffffffffffff { return 25 }
	if u64(shr_i(y, 63)) != 0xdfffffffffffffff || u64(shr_i(y, 63) >> 64) != 0xffffffffffffffff { return 26 }
	if u64(shl_i(y, 64)) != 0 || u64(shl_i(y, 64) >> 64) != 0xffffffffffffffff { return 27 }
	if shla_u(x, w) != 0 { return 28 }
	if shla_u(x, 5) != 0x468acf13579bde1f_db97530eca864200 { return 29 }
	if shra_i(y, w) != M1 { return 30 }
	if shra_i(y, w64) != M1 { return 31 }
	if shla_u(x, 0) != x { return 32 }
	if shra_i(y, 0) != y { return 33 }
	return 42
}`,
		42,
	},
	{
		// The user's intrinsics.alloca (M8.149): a constant-size scratch
		// buffer and two runtime-sized ones, one filled through a
		// #force_no_inline callee and read back after a second allocation
		// (every block lives to procedure exit). The interp-match harness
		// also pins zero SSA fallbacks for the whole program. The bare
		// name is used because the single-file harness check resolves no
		// imports.
		"alloca_scratch",
		`package main

fill :: #force_no_inline proc(p: [^]u8, n: int) {
	for i in 0 ..< n {
		p[i] = u8(i + 3)
	}
}

main :: proc() -> int {
	cbuf := ([^]u8)(alloca(24, 16))
	for i in 0 ..< 24 {
		cbuf[i] = u8(i)
	}
	if cbuf[0] != 0 || cbuf[23] != 23 { return 1 }
	if uintptr(rawptr(cbuf)) % 16 != 0 { return 5 }

	n := 31
	dbuf := ([^]u8)(alloca(n))
	fill(dbuf, n)
	s := 0
	for i in 0 ..< n {
		s += int(dbuf[i])
	}
	if s != 558 { return 2 }
	if uintptr(rawptr(dbuf)) % 16 != 0 { return 6 }

	ebuf := ([^]u8)(alloca(8))
	fill(ebuf, 8)
	if dbuf[5] != 8 { return 3 }
	if ebuf[7] != 10 { return 4 }
	return 42
}`,
		42,
	},
	{
		// The remaining intrinsics.alloca alignment shapes (M8.169): a
		// constant 0 alignment (the oracle's default; takes the 16-byte
		// immediate form), a runtime alignment operand (32, and the clamp
		// cases 0/-8/24), and a non-power-of-two constant alignment (24),
		// which take the dynamic form with a runtime alignment operand.
		// Only 16-byte alignment is asserted: the direct emitter ignores
		// the operand, so stronger alignment is SSA-only (the ALIGN case).
		// The interp-match harness pins zero SSA fallbacks.
		"alloca_align_forms",
		`package main

fill :: #force_no_inline proc(p: [^]u8, n: int) {
	for i in 0 ..< n {
		p[i] = u8(i + 3)
	}
}

chk :: #force_no_inline proc(p: [^]u8, n: int) -> int {
	s := 0
	for i in 0 ..< n {
		s += int(p[i])
	}
	return s
}

main :: proc() -> int {
	a := ([^]u8)(alloca(24, 0))
	fill(a, 24)
	if chk(a, 24) != 348 { return 1 }
	if uintptr(rawptr(a)) % 16 != 0 { return 5 }

	n := 31
	b := ([^]u8)(alloca(n, 0))
	fill(b, n)
	if chk(b, n) != 558 { return 2 }

	als := [4]int{32, 0, -8, 24}
	for al in als {
		c := ([^]u8)(alloca(n, al))
		fill(c, n)
		if chk(c, n) != 558 { return 3 }
		if uintptr(rawptr(c)) % 16 != 0 { return 6 }
		if b[5] != 8 { return 4 }
	}

	d := ([^]u8)(alloca(16, 24))
	fill(d, 16)
	if chk(d, 16) != 168 { return 7 }
	if uintptr(rawptr(d)) % 16 != 0 { return 8 }
	return 42
}`,
		42,
	},
	{
		// 128-bit int <-> float conversions (M8.147): the lowering expands
		// them to the direct emitter's exact word sequences (guard/sticky
		// ties-to-even for int -> float, hi/lo reconstruction with
		// saturation for float -> int). NaN follows the direct emitter:
		// the cvtt indefinite value leaks through the unordered path, so
		// +NaN reads as 2^63 in magnitude (the oracle saturates NaN by
		// sign instead; that divergence is the direct backend's).
		"i128_float_conversions",
		`package main
to_f64_u :: #force_no_inline proc(x: u128) -> f64 { return f64(x) }
to_f32_u :: #force_no_inline proc(x: u128) -> f32 { return f32(x) }
to_f64_s :: #force_no_inline proc(x: i128) -> f64 { return f64(x) }
to_i128 :: #force_no_inline proc(x: f64) -> i128 { return i128(x) }
to_u128 :: #force_no_inline proc(x: f64) -> u128 { return u128(x) }
to_i128_32 :: #force_no_inline proc(x: f32) -> i128 { return i128(x) }
to_u128_32 :: #force_no_inline proc(x: f32) -> u128 { return u128(x) }
main :: proc() -> int {
	// int -> float: ties-to-even at the guard bit, mantissa overflow
	if transmute(u64)to_f64_u(0x1_00000000_00000800) != 0x43f0000000000000 { return 1 }
	if transmute(u64)to_f64_u(0x1_00000000_00001800) != 0x43f0000000000002 { return 2 }
	if transmute(u64)to_f64_u(0x1fffff_ffffffff_ffffffff_ffffffff) != 0x4740000000000000 { return 3 }
	if transmute(u32)to_f32_u(0x1fffff_ffffffff_ffffffff_ffffffff) != 0x7a000000 { return 4 }
	if transmute(u64)to_f64_u(0xffffffff_ffffffff_ffffffff_ffffffff) != 0x47f0000000000000 { return 5 }
	if transmute(u32)to_f32_u(0xffffffff_ffffffff_ffffffff_ffffffff) != 0x7f800000 { return 6 }
	if transmute(u64)to_f64_u(0) != 0 { return 7 }
	// int -> f32 goes through f64 (double rounding), like both backends:
	// 2^100 + 2^77 + 2^76 - 1 is just below an f32 tie that rounds up.
	if transmute(u32)to_f32_u(0x10_00002fff_ffffffff_ffffffff) != 0x71800002 { return 8 }
	// signed: magnitude negation + sign bit (patterns via transmute: a
	// unary minus on a pair is a pre-existing interp limitation)
	min128 := transmute(i128)u128(0x80000000_00000000_00000000_00000000)
	if transmute(u64)to_f64_s(min128) != 0xc7e0000000000000 { return 9 }
	neg64 := transmute(i128)u128(0xffffffff_fffffffe_ffffffff_ffffffff)
	if transmute(u64)to_f64_s(neg64) != 0xc3f0000000000000 { return 10 }
	// float -> int: exact hi/lo reconstruction across the 2^64 split
	if transmute(u128)to_i128(transmute(f64)0x43f0000000000001) != u128(0x1_00000000_00001000) { return 11 }
	if to_u128(transmute(f64)0x43f0000000000001) != u128(0x1_00000000_00001000) { return 12 }
	if transmute(u128)to_i128(transmute(f64)0xc630000000010000) != u128(0xffffffef_ffffffff_00000000_00000000) { return 13 }
	// saturation at the target limits (signed 2^127, unsigned 2^128)
	if transmute(u128)to_i128(transmute(f64)0x47e0000000000000) != u128(0x7fffffffffffffff_ffffffffffffffff) { return 14 }
	if to_u128(transmute(f64)0x47e0000000000000) != u128(0x80000000_00000000_00000000_00000000) { return 15 }
	if transmute(u128)to_i128(transmute(f64)0xc7e0000000000000) != u128(0x80000000_00000000_00000000_00000000) { return 16 }
	if to_u128(transmute(f64)0xc7e0000000000000) != 0 { return 17 }
	if to_u128(transmute(f64)0x47f0000000000000) != u128(0xffffffff_ffffffff_ffffffff_ffffffff) { return 18 }
	if transmute(u128)to_i128(transmute(f64)0x47f0000000000000) != u128(0x7fffffffffffffff_ffffffffffffffff) { return 19 }
	// truncation toward zero
	if transmute(u128)to_i128(transmute(f64)0x3ffffbe76c8b4396) != 1 { return 20 }
	if transmute(u128)to_i128(transmute(f64)0xbffffbe76c8b4396) != u128(0xffffffffffffffff_ffffffffffffffff) { return 21 }
	if to_u128(transmute(f64)0xbffffbe76c8b4396) != 0 { return 22 }
	// infinities saturate by sign
	if transmute(u128)to_i128(transmute(f64)0x7ff0000000000000) != u128(0x7fffffffffffffff_ffffffffffffffff) { return 23 }
	if to_u128(transmute(f64)0x7ff0000000000000) != u128(0xffffffff_ffffffff_ffffffff_ffffffff) { return 24 }
	if transmute(u128)to_i128(transmute(f64)0xfff0000000000000) != u128(0x80000000_00000000_00000000_00000000) { return 25 }
	if to_u128(transmute(f64)0xfff0000000000000) != 0 { return 26 }
	// NaN: direct-emitter semantics (see the case comment)
	if transmute(u128)to_i128(transmute(f64)0x7ff8000000000000) != u128(0x8000000000000000) { return 27 }
	if to_u128(transmute(f64)0x7ff8000000000000) != u128(0x8000000000000000) { return 28 }
	if transmute(u128)to_i128(transmute(f64)0xfff8000000000000) != u128(0xffffffffffffffff_8000000000000000) { return 29 }
	if to_u128(transmute(f64)0xfff8000000000000) != 0 { return 30 }
	// f32 sources widen to f64 first
	if transmute(u128)to_i128_32(transmute(f32)u32(0x71800000)) != u128(0x10_00000000_00000000_00000000) { return 31 }
	if to_u128_32(transmute(f32)u32(0x7f7fffff)) != u128(0xffffff00_00000000_00000000_00000000) { return 32 }
	return 42
}`,
		42,
	},
	{
		// f16 -> complex/quaternion conversions (M8.181): an f16 is a raw
		// 16-bit pattern in this IR, so the real component widens through
		// f32 (FPExt) before it is packed with a +0 imaginary part (or
		// stored last for a quaternion). The direct emitter used to hand
		// the raw bits to cvtsi2ss/sd for complex64/128 (fixed to match);
		// its quaternion path already converted halves properly.
		"f16_complex_quaternion_conversions",
		`package main
main :: proc() -> int {
	h01 := transmute(f16)u16(0x0001)
	h3e := transmute(f16)u16(0x3E00)
	hbc := transmute(f16)u16(0xBC00)
	h7c := transmute(f16)u16(0x7C00)
	hfc := transmute(f16)u16(0xFC00)
	h7e := transmute(f16)u16(0x7E00)
	h7e1 := transmute(f16)u16(0x7E01)
	h80 := transmute(f16)u16(0x8000)
	hff := transmute(f16)u16(0xFFFF)

	if transmute(u32)complex32(h3e) != 0x00003E00 { return 1 }
	if transmute(u32)complex32(hff) != 0x0000FFFF { return 2 }
	if transmute(u64)complex64(h3e) != 0x3FC00000 { return 3 }
	if transmute(u64)complex64(h01) != 0x33800000 { return 4 }
	if transmute(u64)complex64(hbc) != 0xBF800000 { return 5 }
	if transmute(u64)complex64(h7c) != 0x7F800000 { return 6 }
	if transmute(u64)complex64(h7e) != 0x7FC00000 { return 7 }

	c := complex128(h3e)
	if transmute(u64)real(c) != 0x3FF8000000000000 { return 8 }
	if transmute(u64)imag(c) != 0 { return 9 }
	c = complex128(h01)
	if transmute(u64)real(c) != 0x3E70000000000000 { return 10 }
	c = complex128(hbc)
	if transmute(u64)real(c) != 0xBFF0000000000000 { return 11 }
	c = complex128(h7c)
	if transmute(u64)real(c) != 0x7FF0000000000000 { return 12 }
	c = complex128(hfc)
	if transmute(u64)real(c) != 0xFFF0000000000000 { return 13 }
	c = complex128(h7e)
	if transmute(u64)real(c) != 0x7FF8000000000000 { return 14 }
	c = complex128(h7e1)
	if transmute(u64)real(c) != 0x7FF8040000000000 { return 15 }
	c = complex128(h80)
	if transmute(u64)real(c) != 0x8000000000000000 { return 16 }

	q := quaternion64(h3e)
	a := transmute([4]f16)q
	if transmute(u16)a[3] != 0x3E00 || a[0] != 0 || a[1] != 0 || a[2] != 0 { return 17 }
	q = quaternion64(h80)
	a = transmute([4]f16)q
	if transmute(u16)a[3] != 0x8000 { return 18 }
	q128 := quaternion128(h3e)
	b := transmute([4]f32)q128
	if transmute(u32)b[3] != 0x3FC00000 || b[0] != 0 || b[1] != 0 || b[2] != 0 { return 19 }
	q128 = quaternion128(f32(2.5))
	b = transmute([4]f32)q128
	if transmute(u32)b[3] != 0x40200000 { return 20 }
	q256 := quaternion256(h3e)
	d := transmute([4]f64)q256
	if transmute(u64)d[3] != 0x3FF8000000000000 || d[0] != 0 || d[1] != 0 || d[2] != 0 { return 21 }
	q256 = quaternion256(f64(3.5))
	d = transmute([4]f64)q256
	if transmute(u64)d[3] != 0x400C000000000000 { return 22 }
	// complex -> quaternion: [imag, 0, 0, real]
	cc := complex(1.5, -2.5)
	qq := quaternion128(cc)
	bb := transmute([4]f32)qq
	if bb[0] != -2.5 || bb[1] != 0 || bb[2] != 0 || bb[3] != 1.5 { return 23 }
	qq64 := quaternion64(complex64(cc))
	aa := transmute([4]f16)qq64
	if transmute(u16)aa[0] != 0xC100 || aa[1] != 0 || aa[2] != 0 || transmute(u16)aa[3] != 0x3E00 { return 24 }
	qq256 := quaternion256(cc)
	dd := transmute([4]f64)qq256
	if dd[0] != -2.5 || dd[1] != 0 || dd[2] != 0 || dd[3] != 1.5 { return 25 }
	return 42
}`,
		42,
	},
	{
		// Scalar IR ops on 2-word (Pair_Int) values: `lower_binary` emits one
		// scalar Add/Sub/And/Or/Xor on the pair for u128/i128 (shifts, mul and
		// div/rem are diverted to word sequences), negation of an i128 pair,
		// and abs through a scalar Neg. The interpreter executes those ops
		// word-wise (M8.145) instead of on the low word only. Every shape
		// here also SSA-emits with zero fallbacks (the compiled-differential
		// harness below asserts it): `&~` on a pair, the count builtins on a
		// pair and float<->pair conversions decline in selection, so those
		// live in test_interp_pair_scalar_ops instead.
		"pair_scalar_ops",
		`package main
add_u :: #force_no_inline proc(a, b: u128) -> u128 { return a + b }
sub_u :: #force_no_inline proc(a, b: u128) -> u128 { return a - b }
or_u :: #force_no_inline proc(a, b: u128) -> u128 { return a | b }
and_u :: #force_no_inline proc(a, b: u128) -> u128 { return a & b }
xor_u :: #force_no_inline proc(a, b: u128) -> u128 { return a ~ b }
neg_i :: #force_no_inline proc(a: i128) -> i128 { return -a }
abs_i :: #force_no_inline proc(a: i128) -> i128 { return abs(a) }
lt_i :: #force_no_inline proc(a, b: i128) -> bool { return a < b }
gt_u :: #force_no_inline proc(a, b: u128) -> bool { return a > b }
shl_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { return a << n }
shr_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { return a >> n }
wide_count :: #force_no_inline proc(t: u128) -> u128 { return (t << 64) | 5 }
neg_count :: #force_no_inline proc(t: u128) -> u128 { return 0 - t }
min_i :: #force_no_inline proc(a: i128) -> i128 { return a << 127 }
mk_c :: #force_no_inline proc(r, im: f64) -> complex128 { return complex(r, im) }
neg_c :: #force_no_inline proc(z: complex128) -> complex128 { return -z }
swap_u :: #force_no_inline proc(a: u128) -> u128 { return byte_swap(a) }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	y := u128(0xfedcba9876543210_0123456789abcdef)
	if add_u(x, y) != 0x1111111111111100ffffffffffffffff { return 1 }
	if sub_u(x, y) != 0x13579be02468ace0fdb97530eca86421 { return 2 }
	if sub_u(y, x) != 0xeca8641fdb97531f02468acf13579bdf { return 3 }
	if or_u(x, y) != 0xfefcfef8fefcfef0ffffffffffffffff { return 4 }
	if and_u(x, y) != 0x12141218121412100000000000000000 { return 5 }
	if xor_u(x, y) != 0xece8ece0ece8ece0ffffffffffffffff { return 6 }
	a: i128 = -0x123456789abcdef0_fedcba9876543210
	if neg_i(a) != 0x123456789abcdef0_fedcba9876543210 { return 7 }
	if neg_i(neg_i(a)) != a { return 8 }
	m := min_i(1)
	if neg_i(m) != m { return 9 }
	if abs_i(a) != -a { return 10 }
	if abs_i(m) != m { return 11 }
	if !lt_i(-5, 3) { return 12 }
	if !lt_i(0x0000000000000001_ffffffffffffffff, 0x0000000000000002_0000000000000000) { return 13 }
	if !lt_i(0x0000000000000001_0000000000000000, 0x0000000000000001_0000000000000001) { return 14 }
	if lt_i(0x0000000000000001_0000000000000001, 0x0000000000000001_0000000000000000) { return 15 }
	if !gt_u(0xffffffffffffffff_0000000000000000, 0x7fffffffffffffff_ffffffffffffffff) { return 16 }
	if !gt_u(0x0000000000000001_0000000000000000, 0x0000000000000000_ffffffffffffffff) { return 17 }
	if shl_u(x, wide_count(1)) != 0 { return 18 }
	if shl_u(x, wide_count(0)) != 0x468acf13579bde1fdb97530eca864200 { return 19 }
	if shl_u(x, neg_count(1)) != 0 { return 20 }
	if shr_i(a, wide_count(1)) != -1 { return 21 }
	if shr_i(a, 127) != -1 { return 22 }
	z := neg_c(mk_c(3, 4))
	if real(z) != -3 { return 23 }
	if imag(z) != -4 { return 24 }
	if swap_u(x) != 0x1032547698badcfef0debc9a78563412 { return 25 }
	return 42
}`,
		42,
	},
	{
		// Scalar count builtins through the interpreter (Clz/Ctz were
		// unsupported instructions there): counts are within the operand
		// width, zero counts at the width.
		"count_zeros_interp",
		`package main
clz64 :: #force_no_inline proc(x: u64) -> int { return count_leading_zeros(x) }
clz32 :: #force_no_inline proc(x: u32) -> int { return int(count_leading_zeros(x)) }
clz8 :: #force_no_inline proc(x: u8) -> int { return int(count_leading_zeros(x)) }
ctz64 :: #force_no_inline proc(x: u64) -> int { return count_trailing_zeros(x) }
ctz16 :: #force_no_inline proc(x: u16) -> int { return int(count_trailing_zeros(x)) }
co64 :: #force_no_inline proc(x: u64) -> int { return int(count_ones(x)) }
co8 :: #force_no_inline proc(x: u8) -> int { return int(count_ones(x)) }
main :: proc() -> int {
	if clz64(1) != 63 { return 1 }
	if clz64(0) != 64 { return 2 }
	if clz64(0x8000000000000000) != 0 { return 3 }
	if clz32(1) != 31 { return 4 }
	if clz32(0) != 32 { return 5 }
	if clz8(1) != 7 { return 6 }
	if clz8(0) != 8 { return 7 }
	if ctz64(0x80) != 7 { return 8 }
	if ctz64(0) != 64 { return 9 }
	if ctz16(0x8000) != 15 { return 10 }
	if ctz16(0) != 16 { return 11 }
	if co64(0xff00ff00ff00ff00) != 32 { return 12 }
	if co64(0) != 0 { return 13 }
	if co8(0b10110111) != 6 { return 14 }
	return 42
}`,
		42,
	},
	{
		// Vec128 (16-byte #simd) integer arithmetic through the interpreter
		// (M8.152): one scalar IR op on the Vec128 class executes lane by
		// lane, wrapping at the lane width with no carry between lanes.
		// Shifts widen the lane to 64 bits, mask the count to 6 bits and
		// truncate back - the packed encoder's fallback semantics, shared
		// with the direct emitter - for both scalar and vector counts.
		"vec128_int_arith",
		`package main
V4 :: #simd[4]i32
add_i32 :: #force_no_inline proc(a, b: V4) -> V4 { return a + b }
sub_u8 :: #force_no_inline proc(a, b: #simd[16]u8) -> #simd[16]u8 { return a - b }
add_u64 :: #force_no_inline proc(a, b: #simd[2]u64) -> #simd[2]u64 { return a + b }
and_i32 :: #force_no_inline proc(a, b: #simd[4]i32) -> #simd[4]i32 { return a & b }
or_i32 :: #force_no_inline proc(a, b: #simd[4]i32) -> #simd[4]i32 { return a | b }
xor_i32 :: #force_no_inline proc(a, b: #simd[4]i32) -> #simd[4]i32 { return a ~ b }
shl_scalar :: #force_no_inline proc(a: #simd[4]i32) -> #simd[4]i32 { return simd_shl(a, i32(2)) }
shr_scalar :: #force_no_inline proc(a: #simd[4]i32) -> #simd[4]i32 { return simd_shr(a, i32(1)) }
shl_vec_u16 :: #force_no_inline proc(a, n: #simd[8]u16) -> #simd[8]u16 { return simd_shl(a, n) }
shr_vec_u16 :: #force_no_inline proc(a, n: #simd[8]u16) -> #simd[8]u16 { return simd_shr(a, n) }
shr_vec_i8 :: #force_no_inline proc(a: #simd[16]i8, n: #simd[16]u8) -> #simd[16]i8 { return simd_shr(a, n) }
shl_vec_u64 :: #force_no_inline proc(a, n: #simd[2]u64) -> #simd[2]u64 { return simd_shl(a, n) }
shr_vec_i64 :: #force_no_inline proc(a: #simd[2]i64, n: #simd[2]u64) -> #simd[2]i64 { return simd_shr(a, n) }
main :: proc() -> int {
	a := #simd[4]i32{1, -2, 100, 0x7fffffff}
	b := #simd[4]i32{10, 20, -3, 1}
	s := add_i32(a, b)
	sa := transmute([4]i32)s
	if sa[0] != 11 || sa[1] != 18 || sa[2] != 97 || sa[3] != -2147483648 { return 1 }
	d := a - b
	da := transmute([4]i32)d
	if da[0] != -9 || da[1] != -22 || da[2] != 103 || da[3] != 2147483646 { return 2 }
	ba := #simd[16]u8{200, 1, 255, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7}
	bb := #simd[16]u8{100, 255, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	bs := ba + bb
	bsa := transmute([16]u8)bs
	if bsa[0] != 44 || bsa[1] != 0 || bsa[2] != 0 || bsa[15] != 8 { return 3 }
	bd := sub_u8(bb, ba)
	bda := transmute([16]u8)bd
	if bda[0] != 156 || bda[2] != 2 || bda[15] != 250 { return 4 }
	u16s := #simd[8]u16{1, 65535, 3, 4, 5, 6, 7, 8} + #simd[8]u16{1, 1, 0, 0, 0, 0, 0, 0}
	u16sa := transmute([8]u16)u16s
	if u16sa[0] != 2 || u16sa[1] != 0 || u16sa[7] != 8 { return 5 }
	i16d := #simd[8]i16{1, -2, 3, -4, 5, -6, 7, -8} - #simd[8]i16{1, 1, 1, 1, 1, 1, 1, 1}
	i16da := transmute([8]i16)i16d
	if i16da[0] != 0 || i16da[1] != -3 || i16da[7] != -9 { return 6 }
	u64s := add_u64(#simd[2]u64{0xffffffffffffffff, 5}, #simd[2]u64{1, 7})
	u64sa := transmute([2]u64)u64s
	if u64sa[0] != 0 || u64sa[1] != 12 { return 7 }
	an := and_i32(a, b)
	ana := transmute([4]i32)an
	if ana[0] != 0 || ana[1] != 20 || ana[2] != 100 || ana[3] != 1 { return 8 }
	orv := or_i32(a, b)
	orva := transmute([4]i32)orv
	if orva[0] != 11 || orva[1] != -2 || orva[2] != -3 || orva[3] != 2147483647 { return 9 }
	xv := xor_i32(a, b)
	xva := transmute([4]i32)xv
	if xva[0] != 11 || xva[1] != -22 || xva[2] != -103 || xva[3] != 2147483646 { return 10 }
	// Masks over arithmetic results still compare lane-wise.
	lt := simd_lanes_lt(s, b)
	lta := transmute([4]u32)lt
	if lta[0] != 0 || lta[1] == 0 || lta[2] != 0 || lta[3] == 0 { return 11 }
	if !(s == add_i32(a, b)) || s == a { return 12 }
	// Scalar shift counts.
	sl := shl_scalar(a)
	sla := transmute([4]i32)sl
	if sla[0] != 4 || sla[1] != -8 || sla[2] != 400 || sla[3] != -4 { return 13 }
	sr := shr_scalar(a)
	sra := transmute([4]i32)sr
	if sra[0] != 0 || sra[1] != -1 || sra[2] != 50 || sra[3] != 1073741823 { return 14 }
	sc64 := simd_shl(#simd[4]i32{1, 1, 1, 1}, i32(64))
	sc64a := transmute([4]i32)sc64
	if sc64a[0] != 1 || sc64a[3] != 1 { return 15 }
	sc33 := simd_shl(#simd[4]i32{1, 1, 1, 1}, i32(33))
	sc33a := transmute([4]i32)sc33
	if sc33a[0] != 0 || sc33a[3] != 0 { return 16 }
	sc65 := simd_shr(#simd[4]i32{-8, -8, -8, -8}, i32(65))
	sc65a := transmute([4]i32)sc65
	if sc65a[0] != -4 || sc65a[3] != -4 { return 17 }
	// Vector shift counts, including counts past the lane width.
	ones16 := #simd[8]u16{1, 1, 1, 1, 1, 1, 1, 1}
	vl := shl_vec_u16(ones16, #simd[8]u16{0, 8, 16, 7, 32, 33, 63, 64})
	vla := transmute([8]u16)vl
	if vla[0] != 1 || vla[1] != 256 || vla[2] != 0 || vla[3] != 128 || vla[4] != 0 || vla[5] != 0 || vla[6] != 0 || vla[7] != 1 { return 18 }
	vr := shr_vec_u16(#simd[8]u16{0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff}, #simd[8]u16{8, 15, 16, 63, 64, 65, 100, 255})
	vra := transmute([8]u16)vr
	if vra[0] != 255 || vra[1] != 1 || vra[2] != 0 || vra[3] != 0 || vra[4] != 0xffff || vra[5] != 32767 || vra[6] != 0 || vra[7] != 0 { return 19 }
	negs := #simd[16]i8{-16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16, -16}
	vs := shr_vec_i8(negs, #simd[16]u8{1, 2, 3, 4, 5, 6, 7, 8, 64, 65, 100, 127, 0, 63, 0, 63})
	vsa := transmute([16]i8)vs
	if vsa[0] != -8 || vsa[3] != -1 || vsa[8] != -16 || vsa[9] != -8 || vsa[10] != -1 || vsa[12] != -16 || vsa[15] != -1 { return 20 }
	ul := shl_vec_u64(#simd[2]u64{1, 1}, #simd[2]u64{63, 64})
	ula := transmute([2]u64)ul
	if ula[0] != 0x8000000000000000 || ula[1] != 1 { return 21 }
	il := shr_vec_i64(#simd[2]i64{-8, 8}, #simd[2]u64{1, 65})
	ila := transmute([2]i64)il
	if ila[0] != -4 || ila[1] != 4 { return 22 }
	// Compound assignments share the binary lowering.
	c := a
	c += b
	c = simd_shl(c, i32(1))
	ca := transmute([4]i32)c
	if ca[0] != 22 || ca[1] != 36 || ca[2] != 194 || ca[3] != 0 { return 23 }
	return 42
}`,
		42,
	},
	{
		// Vec128 float arithmetic (M8.152): f32 lanes round per lane, f64
		// lanes divide exactly like the packed forms, and infinities/NaN
		// lanes follow IEEE through the scalar host operations.
		"vec128_float_arith",
		`package main
fadd :: #force_no_inline proc(a, b: #simd[4]f32) -> #simd[4]f32 { return a + b }
fdiv :: #force_no_inline proc(a, b: #simd[4]f32) -> #simd[4]f32 { return a / b }
main :: proc() -> int {
	a := #simd[4]f32{1.5, -2, 3, 0.5}
	b := #simd[4]f32{0.5, 4, -1, 2}
	s := fadd(a, b)
	sa := transmute([4]f32)s
	if sa[0] != 2 || sa[1] != 2 || sa[2] != 2 || sa[3] != 2.5 { return 1 }
	d := a - b
	da2 := transmute([4]f32)d
	if da2[0] != 1 || da2[1] != -6 || da2[2] != 4 || da2[3] != -1.5 { return 2 }
	p := a * b
	pa := transmute([4]f32)p
	if pa[0] != 0.75 || pa[1] != -8 || pa[2] != -3 || pa[3] != 1 { return 3 }
	q := fdiv(a, b)
	qa := transmute([4]f32)q
	if qa[0] != 3 || qa[1] != -0.5 || qa[2] != -3 || qa[3] != 0.25 { return 4 }
	// f32 rounding per lane: the +1 is lost at this magnitude.
	big := #simd[4]f32{1e10, 1, 1, 1} + #simd[4]f32{1, 1e10, 0, 0}
	biga := transmute([4]f32)big
	if biga[0] != f32(1e10) || biga[1] != f32(1e10) || biga[2] != 1 || biga[3] != 1 { return 5 }
	da := #simd[2]f64{1.5, -2}
	db := #simd[2]f64{0.5, 4}
	ds := da + db
	dsa := transmute([2]f64)ds
	if dsa[0] != 2 || dsa[1] != 2 { return 6 }
	dm := da * db
	dma := transmute([2]f64)dm
	if dma[0] != 0.75 || dma[1] != -8 { return 7 }
	dd := da / db
	dda := transmute([2]f64)dd
	if dda[0] != 3 || dda[1] != -0.5 { return 8 }
	// IEEE specials per lane.
	inf := fdiv(#simd[4]f32{1, -1, 0, 5}, #simd[4]f32{0, 0, 0, 2})
	infa := transmute([4]u32)inf
	if infa[0] != 0x7f800000 { return 9 }
	if infa[1] != 0xff800000 { return 10 }
	inff := transmute([4]f32)inf
	if inff[2] == inff[2] { return 11 }
	if inff[3] != 2.5 { return 12 }
	// NaN lanes never compare equal, through the mask compares too.
	nan := transmute(f32)u32(0x7fc00000)
	nv := #simd[4]f32{nan, 1, 2, 3}
	nveq := transmute([4]u32)simd_lanes_eq(nv, nv)
	if nveq[0] != 0 { return 13 }
	nvne := transmute([4]u32)simd_lanes_ne(nv, nv)
	if nvne[0] == 0 { return 14 }
	nvlt := transmute([4]u32)simd_lanes_lt(nv, nv)
	if nvlt[0] != 0 { return 15 }
	if nv == nv { return 16 }
	ep := #simd[4]f32{nan, 1, 2, 3} * #simd[4]f32{1, 1, 1, 1}
	epa := transmute([4]f32)ep
	if epa[0] == epa[0] { return 17 }
	if epa[1] != 1 || epa[3] != 3 { return 18 }
	// Compound assignments.
	c := a
	c += b
	c *= b
	ca := transmute([4]f32)c
	if ca[0] != 1 || ca[1] != 8 || ca[2] != -2 || ca[3] != 5 { return 19 }
	return 42
}`,
		42,
	},
	{
		// Vec128 shuffles (M8.152): the pshufd form for one-source dword
		// swizzles and the general lane form for mixed-source and
		// narrow-lane shuffles, plus lane extract/replace over Vec128.
		"vec128_shuffle",
		`package main
main :: proc() -> int {
	fa := #simd[4]f32{1.5, -2, 3, 0.5}
	fb := #simd[4]f32{0.5, 4, -1, 2}
	if simd_extract(fa, 2) != 3 || simd_extract(fa, 1) != -2 || simd_extract(fa, 0) != 1.5 || simd_extract(fa, 3) != 0.5 { return 1 }
	sh := simd_shuffle(fa, fb, 0, 5, 2, 7)
	sha := transmute([4]f32)sh
	if sha[0] != 1.5 || sha[1] != 4 || sha[2] != 3 || sha[3] != 2 { return 2 }
	one := simd_swizzle(fa, 3, 3, 0, 1)
	onea := transmute([4]f32)one
	if onea[0] != 0.5 || onea[1] != 0.5 || onea[2] != 1.5 || onea[3] != -2 { return 3 }
	ba := #simd[16]u8{200, 1, 255, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7}
	bb := #simd[16]u8{100, 255, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1}
	ru8 := simd_shuffle(ba, bb, 15, 14, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13)
	ru8a := transmute([16]u8)ru8
	if ru8a[0] != 7 || ru8a[1] != 0 || ru8a[2] != 200 || ru8a[3] != 1 || ru8a[15] != 0 { return 4 }
	ru16 := simd_shuffle(#simd[8]u16{1, 2, 3, 4, 5, 6, 7, 8}, #simd[8]u16{101, 102, 103, 104, 105, 106, 107, 108}, 8, 9, 2, 3, 12, 5, 6, 15)
	ru16a := transmute([8]u16)ru16
	if ru16a[0] != 101 || ru16a[1] != 102 || ru16a[2] != 3 || ru16a[3] != 4 || ru16a[4] != 105 || ru16a[5] != 6 || ru16a[6] != 7 || ru16a[7] != 108 { return 5 }
	// Lane extract/replace over a Vec128 value.
	if simd_extract(fa, 2) != 3 { return 6 }
	idx := 1
	if simd_extract(fa, idx) != -2 { return 7 }
	r := simd_replace(fa, 1, f32(42))
	ra := transmute([4]f32)r
	if ra[0] != 1.5 || ra[1] != 42 || ra[3] != 0.5 { return 8 }
	if simd_extract(fa, 1) != -2 { return 9 }
	rd := simd_replace(fa, idx, f32(9))
	rda := transmute([4]f32)rd
	if rda[1] != 9 || rda[0] != 1.5 { return 10 }
	return 42
}`,
		42,
	},
	{
		// Cyclic type graph (union -> struct -> []struct -> the same union):
		// the inline deep-equality expansion has no compile-time base case,
		// so lowering cuts over to the per-type equality helper (Deep_Eq)
		// on the repeat instead of recursing forever (the SSA twin of the
		// direct emitter's emit_deep_eq_depth fix). Values compare by
		// content across different slice backing pointers, and nil unions
		// and nil-vs-empty slices compare equal. The compiled harness
		// asserts zero SSA fallbacks, so `probe` really emits natively.
		"cyclic_union_deep_equal",
		`package main
Cyc :: union { int, Agg }
Agg :: struct { name: string, items: []Cyc2 }
Cyc2 :: struct { n: int, v: Cyc }
probe :: #force_no_inline proc(a, b: Cyc) -> int {
	if a != b { return 1 }
	if a == Cyc(7) { return 2 }
	return 42
}
main :: proc() -> int {
	a := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}})
	b := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}})
	c := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 3, v = Cyc(Agg{name = "w"})}}})
	if probe(a, b) != 42 { return 3 }
	if probe(a, c) != 1 { return 4 }
	e := Cyc(7)
	if probe(e, a) != 1 { return 5 }
	g: Cyc
	h: Cyc
	if probe(g, h) != 42 { return 6 }
	na := Cyc(Agg{name = "e"})
	nb := Cyc(Agg{name = "e", items = {}})
	if probe(na, nb) != 42 { return 7 }
	nc := Cyc(Agg{name = "e", items = {{n = 5, v = Cyc(0)}}})
	if probe(na, nc) != 1 { return 8 }
	return 42
}`,
		42,
	},
	{
		// SIMD lane conversions across value classes (M8.156): the
		// core:hash adler32 shape (#simd[16]u8 -> #simd[16]u32, a Vec128
		// source and a wide memory target), its reverse, and both
		// directions between 16-byte vectors of different lane types.
		// Conversion is per-lane numeric (300 truncates to 44 in u8).
		"simd_cast_lanes",
		`package main
up16 :: #force_no_inline proc(v: #simd[16]u8) -> #simd[16]u32 { return cast(#simd[16]u32)v }
down16 :: #force_no_inline proc(v: #simd[16]u32) -> #simd[16]u8 { return cast(#simd[16]u8)v }
up4 :: #force_no_inline proc(v: #simd[4]u8) -> #simd[4]u32 { return cast(#simd[4]u32)v }
down4 :: #force_no_inline proc(v: #simd[4]u32) -> #simd[4]u8 { return cast(#simd[4]u8)v }
main :: proc() -> int {
	b := #simd[16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	u := up16(b)
	ua := transmute([16]u32)u
	if ua[0] != 1 || ua[3] != 4 || ua[15] != 16 { return 1 }
	d := down16(u)
	da := transmute([16]u8)d
	if da[0] != 1 || da[15] != 16 { return 2 }
	s := up4(#simd[4]u8{9, 8, 7, 6})
	sa := transmute([4]u32)s
	if sa[0] != 9 || sa[2] != 7 || sa[3] != 6 { return 3 }
	t := down4(#simd[4]u32{300, 2, 3, 4})
	ta := transmute([4]u8)t
	if ta[0] != 44 || ta[1] != 2 || ta[3] != 4 { return 4 }
	return 42
}`,
		42,
	},
	{
		// Deep equality over one-word bit-set and f16 fields (M8.156):
		// the set compares as its masked storage word (never a raw ICmp
		// on the set type, which selection declines) and the half widens
		// to f32 for an IEEE compare (+0 equals -0.0, NaN equals nothing).
		"deep_eq_bitset_f16",
		`package main
BS :: bit_set[enum{A, B, C, D}; u8]
SB :: struct { s: BS, n: int }
SF :: struct { f: f16, n: int }
eq_sb :: #force_no_inline proc(a, b: SB) -> bool { return a == b }
eq_sf :: #force_no_inline proc(a, b: SF) -> bool { return a == b }
eq_arr :: #force_no_inline proc(a, b: [3]BS) -> bool { return a == b }
main :: proc() -> int {
	if !eq_sb({{.A, .C}, 1}, {{.A, .C}, 1}) { return 1 }
	if eq_sb({{.A}, 1}, {{.B}, 1}) { return 2 }
	if eq_sb({{.A}, 1}, {{.A}, 2}) { return 3 }
	if !eq_arr({{.A}, {.B}, {}}, {{.A}, {.B}, {}}) { return 4 }
	if eq_arr({{.A}, {}, {}}, {{.B}, {}, {}}) { return 5 }
	if !eq_sf({f16(1.5), 1}, {f16(1.5), 1}) { return 6 }
	if eq_sf({f16(1.5), 1}, {f16(2.5), 1}) { return 7 }
	neg_zero := transmute(f16)u16(0x8000)
	pos_zero := transmute(f16)u16(0x0000)
	if !eq_sf({neg_zero, 0}, {pos_zero, 0}) { return 8 }
	nan := transmute(f16)u16(0x7e00)
	if eq_sf({nan, 0}, {nan, 0}) { return 9 }
	return 42
}`,
		42,
	},
	{
		// Multi-return assignment into a union-typed target boxes the
		// variant (M8.156): the core:encoding/base64 decode shape, where
		// `decoded, err = decode_impl(...)` assigns an enum result into
		// an Error union named result. #shared_nil: the zero variant is
		// the nil error.
		"multi_return_union_assign",
		`package main
Err :: enum { None, Bad, Short }
Other :: enum { Ok, Hmm }
Full :: union #shared_nil { Err, Other }
pair :: #force_no_inline proc(ok: bool) -> (n: int, err: Err) {
	if ok { return 7, .None }
	return 0, .Bad
}
wrap :: #force_no_inline proc(ok: bool) -> (n: int, err: Full) {
	n, err = pair(ok)
	return
}
main :: proc() -> int {
	n1, e1 := wrap(true)
	if n1 != 7 || e1 != nil { return 1 }
	n2, e2 := wrap(false)
	if n2 != 0 || e2 == nil { return 2 }
	v, is_err := e2.(Err)
	if !is_err || v != .Bad { return 3 }
	return 42
}`,
		42,
	},
	{
		// Scalar -> complex conversions (M8.175): the real component is the
		// converted source and the imaginary one +0. Every numeric source the
		// IR models goes through: int, u64 (the unsigned conversion), f32 and
		// f64, into complex128 and complex64. The address of a type assertion
		// payload (&u.(T)) is an lvalue: the tag is checked and the payload
		// address is the result.
		"complex_scalar_conversions",
		`package main

U :: union { int, f64 }

main :: proc() -> int {
	i := -7
	c := complex128(i)
	if real(c) != -7.0 || transmute(u64)imag(c) != 0 { return 1 }
	u := max(u64)
	cu := complex128(u)
	if real(cu) != 18446744073709551616.0 { return 2 }
	f := f32(0.5)
	cf := complex128(f)
	if real(cf) != 0.5 { return 3 }
	h := complex64(3)
	if real(h) != 3.0 { return 4 }
	uu: U = 41
	p := &uu.(int)
	p^ += 1
	if p^ != 42 { return 5 }
	v: U = 1.5
	q := &v.(f64)
	if q^ != 1.5 { return 6 }
	return 42
}`,
		42,
	},
	{
		// `%%` is the floor modulo: the truncated remainder adjusted to the
		// divisor's sign. The IR used to carry the plain SRem for it, so
		// every mixed-sign operands pair was off by the divisor (i8 exhaustive,
		// i16/i32/i64 boundaries, constant divisors).
		"mod_floor_signs",
		`package main
floor_ref :: proc(x, y: $T) -> T {
	q := x / y
	if x % y != 0 && ((x < 0) != (y < 0)) {
		q -= 1
	}
	return x - y * q
}
main :: proc() -> int {
	for i in -128..=127 {
		for j in -128..=127 {
			if j == 0 { continue }
			if i == -128 && j == -1 { continue }
			x, y := i8(i), i8(j)
			if x %% y != floor_ref(x, y) { return 1 }
		}
	}
	vals := [9]i64{-3000, -1000, -7, -1, 0, 1, 7, 1000, 3000}
	divs := [6]i64{7, 1000, -42, -1, max(i64), min(i64)}
	for x in vals {
		for y in divs {
			if x == min(i64) && y == -1 { continue }
			if x %% y != floor_ref(x, y) { return 2 }
		}
	}
	a: i16 = -32768
	b: i16 = 3
	if a %% b != floor_ref(a, b) { return 3 }
	c: i32 = -7
	d: i32 = -3
	if c %% d != floor_ref(c, d) { return 4 }
	e: i32 = 7
	f: i32 = -3
	if e %% f != floor_ref(e, f) { return 5 }
	return 42
}`,
		42,
	},
	{
		// A deferred procedure gets its arguments as they were at the call,
		// whatever the argument's size: the memory-class aggregate used to be
		// replayed from the source object (read at scope exit) instead of a
		// call-site copy.
		"deferred_arg_snapshot",
		`package main
Big :: struct {
	a, b, c, d: int,
	tag:        u8,
}
Seen :: struct {
	big:   int,
	str:   string,
	small: int,
}
@(deferred_in=end_scope)
begin_scope :: proc(seen: ^Seen, big: Big, str: string, small: int) {}
end_scope :: proc(seen: ^Seen, big: Big, str: string, small: int) {
	seen.big   = big.a
	seen.str   = str
	seen.small = small
}
main :: proc() -> int {
	seen: Seen
	big := Big{a = 1}
	str := "before"
	small := 1
	{
		begin_scope(&seen, big, str, small)
		big.a = 2
		str = "after"
		small = 2
	}
	if seen.big != 1 { return 1 }
	if seen.str != "before" { return 2 }
	if seen.small != 1 { return 3 }
	return 42
}`,
		42,
	},
	{
		// A multi-valued return reads each operand where it is evaluated: the
		// memory-class result must be snapshotted before a later operand runs
		// (it used to be copied into the result buffer after all operands).
		"return_tuple_eval_order",
		`package main
Big :: struct {
	v:   int,
	pad: [8]int,
}
g: Big
mutate :: proc() -> int {
	g.v = 99
	return 0
}
big_then_mutate :: #force_no_inline proc() -> (Big, int) {
	return g, mutate()
}
main :: proc() -> int {
	g.v = 1
	r, _ := big_then_mutate()
	if r.v != 1 { return 1 }
	g.v = 1
	a, _ := g, mutate()
	if a.v != 1 { return 2 }
	return 42
}`,
		42,
	},
	{
		// Named arguments are evaluated in source order, not parameter order.
		"named_arg_eval_order",
		`package main
order: [4]int
n: int
note :: proc(i: int) -> int {
	order[n] = i
	n += 1
	return i
}
named :: #force_no_inline proc(a, b: int) -> int {
	return a*10 + b
}
main :: proc() -> int {
	_ = named(b = note(1), a = note(2))
	if n != 2 { return 1 }
	if order[0] != 1 || order[1] != 2 { return 2 }
	return 42
}`,
		42,
	},
	{
		// A multi-lane swizzle assignment scatters from a snapshot: the
		// source used to be read lane by lane while the target was written,
		// so an overlapping self assignment (`swizzle(a, ...) = a`) observed
		// its own writes.
		"swizzle_assign_self",
		`package main
main :: proc() -> int {
	a := [8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	swizzle(a, 7, 6, 5, 4, 3, 2, 1, 0) = a
	if a != ([8]f32{8, 7, 6, 5, 4, 3, 2, 1}) { return 1 }
	b := [6]i32{1, 2, 3, 4, 5, 6}
	swizzle(b, 1, 2, 3, 4, 5, 0) = b
	if b != ([6]i32{6, 1, 2, 3, 4, 5}) { return 2 }
	return 42
}`,
		42,
	},
}

@(test)
test_interp_scalar_cases :: proc(t: ^testing.T) {
	for c in INTERP_CASES {
		got, ok := interp_source(t, c.name, c.text)
		if !ok {
			continue
		}
		testing.expectf(t, got & 0xff == c.exit & 0xff, "%s: interpreted %d, want %d", c.name, got, c.exit)
	}
}

// test_interp_be_bitset_globals covers the interpreter's BE bit-set memory
// image (M8.169): global aggregate images are permuted to the BE memory
// layout at init, typed word/pair loads and stores chunk-swap per backing
// element, and wide sets are built/read at mirrored byte offsets - the same
// bytes the native backends produce (see the be_bitset_globals PAIR case).
// Interpreter-only: the compiled-differential harness is the PAIR case.
@(test)
test_interp_be_bitset_globals :: proc(t: ^testing.T) {
	text := `package main

Letters :: enum {A,B,C,D,E,F,G,H,I,J,K,L,M,N,O,P,Q,R,S,T,U,V,W,X,Y,Z}
BS4BE :: bit_set[Letters; u32be]
BS16BE :: bit_set[Letters; u128be]
ArrBE :: bit_set[Letters; [2]u16be]
Arr12 :: bit_set[0..<90; [3]u32be]
WideBE :: bit_set[0..<200; [4]u64be]

g4: BS4BE = {.A, .Z}
g16: BS16BE = {.A, .Z}
ga: ArrBE = {.A, .Z}
ga12: Arr12 = {0, 9, 64, 89}
gw: WideBE = {0, 9, 64, 199}

main :: proc() -> int {
	if .A not_in g4 || .Z not_in g4 || g4 != (BS4BE{.A, .Z}) { return 1 }
	if .A not_in g16 || .Z not_in g16 || g16 != (BS16BE{.A, .Z}) { return 2 }
	if .A not_in ga || .Z not_in ga || ga != (ArrBE{.A, .Z}) { return 3 }
	rga := transmute(^[4]u8)(&ga)
	if rga[0] != 0 || rga[1] != 1 || rga[2] != 2 || rga[3] != 0 { return 4 }
	if 0 not_in ga12 || 9 not_in ga12 || 64 not_in ga12 || 89 not_in ga12 { return 5 }
	rg12 := transmute(^[12]u8)(&ga12)
	if rg12[3] != 1 || rg12[8] != 2 || rg12[11] != 1 { return 6 }
	if 0 not_in gw || 9 not_in gw || 64 not_in gw || 199 not_in gw || 1 in gw { return 7 }
	rgw := transmute(^[32]u8)(&gw)
	if rgw[6] != 2 || rgw[7] != 1 || rgw[15] != 1 || rgw[31] != 0x80 || rgw[0] != 0 { return 8 }
	cw := ~gw
	if 1 not_in cw || 0 in cw || 199 in cw { return 9 }
	rcw := transmute(^[32]u8)(&cw)
	if rcw[6] != 0xfd || rcw[7] != 0xfe { return 10 }
	gw = {1, 65}
	if 1 not_in gw || 65 not_in gw || 0 in gw { return 11 }
	rgw2 := transmute(^[32]u8)(&gw)
	if rgw2[7] != 2 || rgw2[15] != 2 { return 12 }
	lw: WideBE = {0, 9, 64, 199}
	if 0 not_in lw || 199 not_in lw { return 13 }
	rlw := transmute(^[32]u8)(&lw)
	if rlw[6] != 2 || rlw[31] != 0x80 { return 14 }
	return 42
}`
	got, ok := interp_source(t, "be_bitset_globals_interp", text)
	if !ok {
		return
	}
	testing.expectf(t, got & 0xff == 42, "be_bitset_globals_interp: interpreted %d, want 42", got & 0xff)
}

// test_interp_pair_scalar_ops covers pair scalar-op shapes the interpreter
// executes (M8.145) but selection does not emit yet, so they cannot join
// INTERP_CASES (whose compiled-differential harness asserts zero SSA
// fallbacks): `&~` on a pair (scalar Not + And; selection declines the Not),
// the count builtins on a u128 (selection declines the pair Clz/Ctz/Popcount),
// and float conversions to/from a pair (selection declines those too).
// Expected values are the direct emitter's (probed identical to the oracle
// on every value here except NaN inputs, which the interpreter declines).
@(test)
test_interp_pair_scalar_ops :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		text: string,
	}{
		{
			"pair_andnot",
			`package main
andnot_u :: #force_no_inline proc(a, b: u128) -> u128 { return a &~ b }
andnot_min :: #force_no_inline proc(a: i128) -> i128 { m := a << 127; return i128(-1) &~ m }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	y := u128(0xfedcba9876543210_0123456789abcdef)
	if andnot_u(x, y) != 0x20446088a8cce0fedcba9876543210 { return 1 }
	if andnot_min(1) != 0x7fffffffffffffff_ffffffffffffffff { return 2 }
	return 42
}`,
		},
		{
			"pair_counts",
			`package main
clz :: #force_no_inline proc(x: u128) -> int { return int(count_leading_zeros(x)) }
ctz :: #force_no_inline proc(x: u128) -> int { return int(count_trailing_zeros(x)) }
co :: #force_no_inline proc(x: u128) -> int { return int(count_ones(x)) }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	if clz(0) != 128 { return 1 }
	if ctz(0) != 128 { return 2 }
	if co(0) != 0 { return 3 }
	if clz(x) != 3 { return 4 }
	if ctz(x) != 4 { return 5 }
	if co(x) != 64 { return 6 }
	if clz(1) != 127 { return 7 }
	if ctz(1) != 0 { return 8 }
	if clz(0x8000000000000000_0000000000000000) != 0 { return 9 }
	if ctz(0x8000000000000000_0000000000000000) != 127 { return 10 }
	if co(0x8000000000000000_0000000000000001) != 2 { return 11 }
	return 42
}`,
		},
		{
			"pair_float_conv",
			`package main
u2f64 :: #force_no_inline proc(a: u128) -> u64 { return transmute(u64)f64(a) }
u2f32 :: #force_no_inline proc(a: u128) -> u32 { return transmute(u32)f32(a) }
i2f64 :: #force_no_inline proc(a: i128) -> u64 { return transmute(u64)f64(a) }
i2f32 :: #force_no_inline proc(a: i128) -> u32 { return transmute(u32)f32(a) }
f2u :: #force_no_inline proc(v: f64) -> u128 { return u128(v) }
f2i :: #force_no_inline proc(v: f64) -> i128 { return i128(v) }
f2u32 :: #force_no_inline proc(v: f32) -> u128 { return u128(v) }
f2i32 :: #force_no_inline proc(v: f32) -> i128 { return i128(v) }
main :: proc() -> int {
	maxu := u128(0xffffffffffffffff_ffffffffffffffff)
	if u2f64(maxu) != 0x47f0000000000000 { return 1 }
	if u2f32(maxu) != 0x7f800000 { return 2 }
	tie_lo := (u128(1) << 64) | (u128(1) << 10)
	if u2f64(tie_lo) != 0x43f0000000000000 { return 3 }
	tie_hi := (u128(1) << 64) | (3 << 10)
	if u2f64(tie_hi) != 0x43f0000000000001 { return 4 }
	m: i128 = i128(1) << 127
	if i2f64(m) != 0xc7e0000000000000 { return 5 }
	if i2f32(m) != 0xff000000 { return 6 }
	if i2f64(-0x1_0000000000000001) != 0xc3f0000000000000 { return 7 }
	if u64(f2u(-0.5)) != 0 || u64(f2u(-0.5) >> 64) != 0 { return 8 }
	if u64(f2u(1e300)) != 0xffffffffffffffff || u64(f2u(1e300) >> 64) != 0xffffffffffffffff { return 9 }
	if u64(f2i(-0.5)) != 0 || u64(f2i(-0.5) >> 64) != 0 { return 10 }
	if u64(f2i(-1.5)) != 0xffffffffffffffff || u64(f2i(-1.5) >> 64) != 0xffffffffffffffff { return 10 }
	if u64(f2i(1e300)) != 0xffffffffffffffff || u64(f2i(1e300) >> 64) != 0x7fffffffffffffff { return 11 }
	if u64(f2i(-1e300)) != 0 || u64(f2i(-1e300) >> 64) != 0x8000000000000000 { return 12 }
	v32: f32 = 1e30
	if u64(f2u32(v32)) != 0 || u64(f2u32(v32) >> 64) != 0x0000000c9f2ca000 { return 13 }
	if u64(f2i32(-v32)) != 0 || u64(f2i32(-v32) >> 64) != 0xfffffff360d36000 { return 14 }
	return 42
}`,
		},
	}
	for c in cases {
		got, ok := interp_source(t, c.name, c.text)
		if !ok {
			continue
		}
		testing.expectf(t, got & 0xff == 42, "%s: interpreted %d, want 42", c.name, got)
	}
}

// test_interp_vec128_scalar_ops covers Vec128 scalar-op shapes the
// interpreter executes lane-wise (M8.152) but selection declines, so they
// cannot join INTERP_CASES (whose compiled-differential harness asserts
// zero SSA fallbacks): integer-lane multiply, vector negation and
// complement, `&~`, and bit-pattern shifts of float and f16 lanes.
// Expected lanes are the direct emitter's (probed
// identical to the oracle where the checker admits the form).
@(test)
test_interp_vec128_scalar_ops :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		text: string,
	}{
		{
			"vec128_mul",
			`package main
mul_i32 :: #force_no_inline proc(a, b: #simd[4]i32) -> #simd[4]i32 { return a * b }
mul_u8 :: #force_no_inline proc(a, b: #simd[16]u8) -> #simd[16]u8 { return a * b }
mul_u64 :: #force_no_inline proc(a, b: #simd[2]u64) -> #simd[2]u64 { return a * b }
main :: proc() -> int {
	a := #simd[4]i32{1, -2, 100, 0x7fffffff}
	b := #simd[4]i32{10, 20, -3, 1}
	p := mul_i32(a, b)
	pa := transmute([4]i32)p
	if pa[0] != 10 || pa[1] != -40 || pa[2] != -300 || pa[3] != 2147483647 { return 1 }
	pu := mul_u8(#simd[16]u8{16, 3, 0, 255, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}, #simd[16]u8{16, 7, 5, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0})
	pua := transmute([16]u8)pu
	if pua[0] != 0 || pua[1] != 21 || pua[2] != 0 || pua[3] != 254 { return 2 }
	pg := mul_u64(#simd[2]u64{0xffffffffffffffff, 3}, #simd[2]u64{2, 7})
	pga := transmute([2]u64)pg
	if pga[0] != 0xfffffffffffffffe || pga[1] != 21 { return 3 }
	// Compound multiply shares the lowering.
	c := a
	c *= b
	ca := transmute([4]i32)c
	if ca[2] != -300 || ca[3] != 2147483647 { return 4 }
	return 42
}`,
		},
		{
			"vec128_neg_not",
			`package main
main :: proc() -> int {
	a := #simd[4]i32{1, -2, 100, 0x7fffffff}
	n := -a
	na := transmute([4]i32)n
	if na[0] != -1 || na[1] != 2 || na[2] != -100 || na[3] != -2147483647 { return 1 }
	if -n != a { return 2 }
	ba := #simd[16]u8{200, 1, 255, 0, 10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7}
	nb := -ba
	nba := transmute([16]u8)nb
	if nba[0] != 56 || nba[1] != 255 || nba[2] != 1 || nba[3] != 0 || nba[15] != 249 { return 3 }
	fa := #simd[4]f32{1.5, -2, 3, 0.5}
	nf := -fa
	nfa := transmute([4]f32)nf
	if nfa[0] != -1.5 || nfa[1] != 2 || nfa[2] != -3 || nfa[3] != -0.5 { return 4 }
	if transmute(u32)nfa[1] != 0x40000000 { return 5 }
	da := #simd[2]f64{1.5, -2}
	nd := -da
	nda := transmute([2]f64)nd
	if nda[0] != -1.5 || nda[1] != 2 { return 6 }
	// Complement and and-not: whole-word bit patterns, lane by lane.
	ca := ~a
	caa := transmute([4]i32)ca
	if caa[0] != -2 || caa[1] != 1 || caa[2] != -101 || caa[3] != -2147483648 { return 7 }
	b := #simd[4]i32{10, 20, -3, 1}
	an := a &~ b
	ana := transmute([4]i32)an
	if ana[0] != 1 || ana[1] != -22 || ana[2] != 0 || ana[3] != 2147483646 { return 8 }
	return 42
}`,
		},
		{
			"vec128_bitpattern_shifts",
			`package main
main :: proc() -> int {
	// Float-lane shifts move the lane bit patterns (the counts are the
	// count lanes' bit patterns, masked to 6 bits).
	v := #simd[4]f32{1, 1, 1, 1}
	n := transmute(#simd[4]f32)#simd[4]u32{1, 2, 3, 32}
	r := simd_shl(v, n)
	ra := transmute([4]u32)r
	if ra[0] != 0x7f000000 { return 1 }
	if ra[1] != 0xfe000000 { return 2 }
	if ra[2] != 0xfc000000 { return 3 }
	if ra[3] != 0 { return 4 }
	// Half lanes shift as 16-bit patterns.
	h := #simd[8]f16{1.5, 2.0, -3.0, 0.5, 10.0, 0.125, -1.0, 8.0}
	hs := simd_shl(h, #simd[8]u16{1, 2, 3, 4, 0, 1, 2, 3})
	hsa := transmute([8]u16)hs
	ha := transmute([8]u16)h
	if hsa[4] != ha[4] { return 5 }
	if hsa[0] != u16(ha[0] << 1) { return 6 }
	if hsa[1] != u16(ha[1] << 2) { return 7 }
	if hsa[3] != u16(ha[3] << 4) { return 8 }
	return 42
}`,
		},
		{
			"vec128_f16_bitwise",
			`package main
main :: proc() -> int {
	a := #simd[8]f16{1.5, 2, -3, 0.5, 10, 0.125, -1, 8}
	b := #simd[8]f16{0.25, 4, 2, -2, 0.5, 8, 3, -0.5}
	aa := transmute([8]u16)a
	ba := transmute([8]u16)b
	an := transmute(#simd[8]u16)a & transmute(#simd[8]u16)b
	ana := transmute([8]u16)an
	if ana[0] != 13312 || ana[1] != 16384 || ana[4] != 2048 || ana[7] != 2048 { return 1 }
	ao := transmute(#simd[8]u16)a | transmute(#simd[8]u16)b
	aoa := transmute([8]u16)ao
	if aoa[0] != u16(aa[0] | ba[0]) { return 2 }
	ax := transmute(#simd[8]u16)a ~ transmute(#simd[8]u16)b
	axa := transmute([8]u16)ax
	if axa[0] != u16(aa[0] ~ ba[0]) { return 3 }
	return 42
}`,
		},
	}
	for c in cases {
		got, ok := interp_source(t, c.name, c.text)
		if !ok {
			continue
		}
		testing.expectf(t, got & 0xff == 42, "%s: interpreted %d, want 42", c.name, got)
	}
}

// test_interp_complex32_ops covers the complex32 shapes whose oracle
// values the direct emitter does not reproduce (M8.164), so they cannot
// join INTERP_CASES (whose compiled-differential harness asserts
// direct == interpreted == SSA): negation flips both f16 sign bits in
// the oracle (the direct emitter flips only the packed word's top bit),
// and mul narrows every intermediate product to f16 in the oracle (the
// direct emitter keeps them at f32 precision). Expected bit patterns
// are the oracle's, probed on the shaped values below. Division is
// not covered here: since M8.167 all three run the oracle's scaled
// quo_complex32 arms, signed-zero results included, so the div cases
// live in the INTERP complex32_arith case.
@(test)
test_interp_complex32_ops :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		text: string,
	}{
		{
			"complex32_neg_oracle",
			`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	a := mk32(0x3c00, 0x4000) // (2, 1)
	if bits32(-a) != 0xbc00c000 { return 1 }
	if bits32(-mk32(0x8000, 0x8000)) != 0x00000000 { return 2 }
	if bits32(-mk32(0xbc00, 0x8000)) != 0x3c000000 { return 3 }
	if bits32(-mk32(0x7e00, 0x3c00)) != 0xfe00bc00 { return 4 }
	if transmute(u16)real(-a) != 0xc000 { return 5 }
	if transmute(u16)imag(-a) != 0xbc00 { return 6 }
	return 42
}`,
		},
		{
			"complex32_mul_oracle",
			`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	// Products overflow f16 (65504*2) and cancel: the oracle narrows
	// each product first (inf - inf = NaN), the direct emitter keeps
	// them at f32 (131008 - 131008 = 0).
	if bits32(mk32(0x7bff, 0x7bff) * mk32(0x4000, 0x4000)) != 0x7c00fe00 { return 1 }
	// (1+2^-10)^2 - (1+2^-9)*1: narrowed product rounds the 2^-20 term
	// away (0), f32 intermediates keep it (min subnormal 0x0010).
	if bits32(mk32(0x3c02, 0x3c01) * mk32(0x3c00, 0x3c01)) != 0x40020000 { return 2 }
	return 42
}`,
		},
	}
	for c in cases {
		got, ok := interp_source(t, c.name, c.text)
		if !ok {
			continue
		}
		testing.expectf(t, got & 0xff == 42, "%s: interpreted %d, want 42", c.name, got)
	}
}

// #run is executed by the constant-expression interpreter during checking.
// These programs compute `runtime_call - #run_call`, so the IR interpreter's
// exit value is 0 only when the compile-time value equals the value the IR
// interpreter computes for the very same procedure.
@(test)
test_run_directive_matches_interp :: proc(t: ^testing.T) {
	cases := []struct {
		name: string,
		text: string,
	}{
		{
			"run_fib_loop",
			`package main
fib :: proc(n: int) -> int {
	a, b := 0, 1
	for _ in 0..<n { a, b = b, a+b }
	return a
}
X :: #run fib(10)
main :: proc() -> int { return fib(10) - X }`,
		},
		{
			"run_fact_recursive",
			`package main
fact :: proc(n: int) -> int {
	if n <= 1 { return 1 }
	return n * fact(n - 1)
}
X :: #run fact(6)
main :: proc() -> int { return fact(6) - X }`,
		},
		{
			"run_switch",
			`package main
pick :: proc(n: int) -> int {
	switch n {
	case 0:
		return 10
	case 1, 2:
		return 20
	case:
		return 30
	}
}
X :: #run pick(2)
main :: proc() -> int { return pick(2) - X }`,
		},
	}
	for c in cases {
		got, ok := interp_source(t, c.name, c.text)
		if !ok {
			continue
		}
		testing.expectf(t, got & 0xff == 0, "%s: runtime and #run disagree (exit %d)", c.name, got)
	}
}

@(test)
test_lower_unsupported_cleanly :: proc(t: ^testing.T) {
	cases := []struct {
		name:   string,
		text:   string,
		needle: string,
	}{
		{
			"map_membership",
			`package main
main :: proc() -> int {
	m: map[int]int
	if 1 in m {
		return 1
	}
	return 0
}`,
			"unsupported",
		},
		{
			// Half arithmetic widens to f32, but a bool conversion of a half
			// (a nonzero test on the bit pattern) is still not lowered.
			"f16_to_bool",
			`package main
main :: proc() -> int {
	x: f16
	b := bool(x)
	return int(b)
}`,
			"f16",
		},
		{
			// Complex32 arithmetic, negation and component access lowered
			// in M8.164; the magnitude (abs) stays declined with its own
			// reason (the direct emitter's scaled-hypot sequence is not
			// modelled).
			"complex32_abs",
			`package main
main :: proc() -> int {
	a: complex32
	b := abs(a)
	return int(b)
}`,
			"complex32 abs",
		},
		{
			// Comparison needs the components: the Complex64 comparison
			// decline names the operand type.
			"complex32_eq",
			`package main
main :: proc() -> int {
	a: complex32
	if a == a { return 1 }
	return 0
}`,
			"comparison of complex32 values",
		},
	}

	for c in cases {
		file: source.File
		diags: diag.List
		program, checked_ok := check_text(&file, c.text, &diags)
		testing.expectf(t, checked_ok, "%s: program does not check", c.name)
		if checked_ok {
			m: Lower_Module
			lower_module_init(&m, &program)
			mi := find_main(&program)
			testing.expectf(t, mi >= 0, "%s: no main", c.name)
			if mi >= 0 {
				_, ok, reason := lower_module_proc(&m, mi)
				testing.expectf(t, !ok, "%s: expected lowering to fail", c.name)
				if !ok {
					found := false
					for i in 0 ..= len(reason) - len(c.needle) {
						if i >= 0 && reason[i:i + len(c.needle)] == c.needle {
							found = true
							break
						}
					}
					testing.expectf(t, found, "%s: reason %q does not contain %q", c.name, reason, c.needle)
				}
			}
			lower_module_destroy(&m)
		}
		checked.destroy_program(&program)
		diag.destroy(&diags)
		source.file_destroy(&file)
	}
}

// run_command executes a process and returns its exit code and captured output.
@(private)
run_command :: proc(cmd: []string) -> (exit: int, stdout, stderr: []u8, ok: bool) {
	state, out, err_out, err := os.process_exec(os.Process_Desc{command = cmd}, context.allocator)
	if err != nil {
		return -1, nil, nil, false
	}
	return state.exit_code, out, err_out, true
}

// run_command_env runs `cmd` with the process environment plus `extra`
// ("KEY=VALUE" entries), for the debug knobs a single case must enable.
run_command_env :: proc(cmd: []string, extra: []string) -> (exit: int, stdout, stderr: []u8, ok: bool) {
	env, env_err := os.environ(context.allocator)
	if env_err != nil {
		return -1, nil, nil, false
	}
	defer {
		for e in env {
			delete(e)
		}
		delete(env)
	}
	full := make([]string, len(env) + len(extra))
	defer delete(full)
	copy(full, env)
	copy(full[len(env):], extra)
	state, out, err_out, err := os.process_exec(os.Process_Desc{command = cmd, env = full}, context.allocator)
	if err != nil {
		return -1, nil, nil, false
	}
	return state.exit_code, out, err_out, true
}

// parse_ssa_stats extracts the counters from the SSA backend timing line:
// "timings: ssa backend: N proc(s) emitted, M fell back to direct, V vreg(s),
//  S spilled, R in register(s)".
@(private)
Ssa_Stats :: struct {
	emitted:   int,
	fell_back: int,
	vregs:     int,
	spilled:   int,
	in_regs:   int,
	splits:    int,
	remat:     int,
	pair_regs: int,
}

@(private)
parse_ssa_stats :: proc(text: string) -> Ssa_Stats {
	st: Ssa_Stats
	at := index_of(text, "ssa backend: ")
	if at < 0 {
		return st
	}
	rest := text[at + len("ssa backend: "):]
	p := index_of(rest, " proc(s) emitted, ")
	if p < 0 {
		return st
	}
	st.emitted = parse_leading_int(rest[:p])
	rest = rest[p + len(" proc(s) emitted, "):]
	q := index_of(rest, " fell back")
	if q < 0 {
		return st
	}
	st.fell_back = parse_leading_int(rest[:q])
	rest = rest[q + len(" fell back to direct, "):]
	q = index_of(rest, " vreg(s)")
	if q < 0 {
		return st
	}
	st.vregs = parse_leading_int(rest[:q])
	rest = rest[q + len(" vreg(s), "):]
	q = index_of(rest, " spilled")
	if q < 0 {
		return st
	}
	st.spilled = parse_leading_int(rest[:q])
	rest = rest[q + len(" spilled, "):]
	q = index_of(rest, " in register")
	if q < 0 {
		return st
	}
	st.in_regs = parse_leading_int(rest[:q])
	rest = rest[q + len(" in register(s), "):]
	q = index_of(rest, " folded reload(s)")
	if q < 0 {
		return st
	}
	rest = rest[q + len(" folded reload(s), "):]
	q = index_of(rest, " coalesced move(s)")
	if q < 0 {
		return st
	}
	rest = rest[q + len(" coalesced move(s), "):]
	q = index_of(rest, " split(s)")
	if q < 0 {
		return st
	}
	st.splits = parse_leading_int(rest[:q])
	rest = rest[q + len(" split(s), "):]
	q = index_of(rest, " remat use(s)")
	if q < 0 {
		return st
	}
	st.remat = parse_leading_int(rest[:q])
	rest = rest[q + len(" remat use(s), "):]
	q = index_of(rest, " 2-word value(s)")
	if q < 0 {
		return st
	}
	st.pair_regs = parse_leading_int(rest[:q])
	return st
}

// test_interp_matches_direct_emitter compiles every case with the real
// compiler and runs the binary, then compares its exit status with the
// interpreted IR result. It needs ODINC_BIN (set by tests/run.sh) and is
// skipped when running the package standalone.
//
// The same cases are also built with -backend:ssa under three
// configurations: linear scan with and without the M8.4 IR passes, and the
// all-spilled reference allocator. All must produce the identical exit status,
// every case must be fully SSA-emitted (zero fallbacks), the passes must
// actually shrink allocation (fewer vregs than the pre-pass reference), and
// linear scan must spill strictly fewer vregs than the all-spilled reference
// while keeping values in registers. Spill counts are not monotonic under the
// passes: promoting a local to a loop-carried value can lengthen an interval
// even while the value count drops, so the spill total is not asserted.
@(test)
test_interp_matches_direct_emitter :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	// Session-unique root: concurrent test runs must not share paths.
	tmp_root := fmt.aprintf("%s/odinc_test_%d", base_root, os.get_pid())
	delete(base_root)
	defer delete(tmp_root)

	Config :: struct {
		name:   string,
		ra:     string,
		passes: string,
	}
	configs := []Config{
		{"linear-passes", "linear", "basic"},
		{"linear-no-passes", "linear", "off"},
		{"spill-passes", "spill", "basic"},
	}
	total_vregs := make([]int, len(configs))
	total_spilled := make([]int, len(configs))
	total_in_regs := make([]int, len(configs))
	defer delete(total_vregs)
	defer delete(total_spilled)
	defer delete(total_in_regs)

	for c in INTERP_CASES {
		interp_exit, iok := interp_source(t, c.name, c.text)
		if !iok {
			continue
		}
		dir := fmt.aprintf("%s/odinc_ir_%s", tmp_root, c.name)
		defer delete(dir)
		_ = os.remove_all(dir)
		if dir_err := os.make_directory_all(dir); dir_err != nil {
			testing.expectf(t, false, "%s: cannot create temp dir", c.name)
			continue
		}
		src_path := fmt.aprintf("%s/main.odin", dir)
		bin_path := fmt.aprintf("%s/main", dir)
		defer delete(src_path)
		defer delete(bin_path)
		if write_err := os.write_entire_file(src_path, transmute([]u8)c.text); write_err != nil {
			testing.expectf(t, false, "%s: cannot write source", c.name)
			continue
		}
		build_exit, build_out, build_err, build_ok := run_command([]string{odinc, "build", src_path, "-o", bin_path})
		if !build_ok || build_exit != 0 {
			testing.expectf(t, false, "%s: odinc build failed (%d): %s", c.name, build_exit, build_err)
			delete(build_out)
			delete(build_err)
			continue
		}
		delete(build_out)
		delete(build_err)
		run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
		if !run_ok {
			testing.expectf(t, false, "%s: cannot run compiled binary", c.name)
			continue
		}
		testing.expectf(t, u64(run_exit) == interp_exit & 0xff, "%s: direct emitter exit %d != interpreted %d", c.name, run_exit, interp_exit)
		delete(run_out)
		delete(run_err)

		for cfg, ci in configs {
			ssa_bin := fmt.aprintf("%s/main_ssa_%s", dir, cfg.name)
			defer delete(ssa_bin)
			ra_flag := fmt.aprintf("-ssa-regalloc:%s", cfg.ra)
			defer delete(ra_flag)
			pass_flag := fmt.aprintf("-ssa-passes:%s", cfg.passes)
			defer delete(pass_flag)
			ssa_exit, ssa_out, ssa_err, ssa_ok := run_command([]string{odinc, "build", src_path, "-o", ssa_bin, "-backend:ssa", ra_flag, pass_flag, "-show-timings", "-no-cache"})
			if !ssa_ok || ssa_exit != 0 {
				testing.expectf(t, false, "%s (%s): odinc build -backend:ssa failed (%d): %s", c.name, cfg.name, ssa_exit, ssa_err)
				delete(ssa_out)
				delete(ssa_err)
				continue
			}
			delete(ssa_out)
			ssa_stats := parse_ssa_stats(string(ssa_err))
			testing.expectf(t, ssa_stats.emitted > 0, "%s (%s): ssa backend emitted no procedure: %s", c.name, cfg.name, ssa_err)
			delete(ssa_err)
			testing.expectf(t, ssa_stats.fell_back == 0, "%s (%s): ssa backend fell back %d time(s)", c.name, cfg.name, ssa_stats.fell_back)
			total_vregs[ci] += ssa_stats.vregs
			total_spilled[ci] += ssa_stats.spilled
			total_in_regs[ci] += ssa_stats.in_regs
			ssa_run_exit, ssa_run_out, ssa_run_err, ssa_run_ok := run_command([]string{ssa_bin})
			if !ssa_run_ok {
				testing.expectf(t, false, "%s (%s): cannot run SSA-compiled binary", c.name, cfg.name)
				continue
			}
			testing.expectf(t, ssa_run_exit == run_exit, "%s (%s): ssa backend exit %d != direct emitter exit %d", c.name, cfg.name, ssa_run_exit, run_exit)
			delete(ssa_run_out)
			delete(ssa_run_err)
		}
		_ = os.remove_all(dir)
	}

	linear_passes, linear_off, spill_passes := 0, 1, 2
	// Passes must shrink the value count.
	testing.expectf(t, total_vregs[linear_passes] < total_vregs[linear_off], "passes did not reduce vregs: %d with, %d without", total_vregs[linear_passes], total_vregs[linear_off])
	// Non-vacuous allocation: the all-spilled reference spills every vreg;
	// linear scan must spill strictly fewer and keep values in registers.
	testing.expectf(t, total_spilled[spill_passes] > 0, "spill reference allocated nothing")
	testing.expectf(t, total_spilled[linear_passes] < total_spilled[spill_passes], "linear scan spilled %d vreg(s), reference %d: no allocation improvement", total_spilled[linear_passes], total_spilled[spill_passes])
	testing.expectf(t, total_in_regs[linear_passes] > 0, "linear scan kept no value in a register")
}

// test_runtime_type_info_helpers_ssa builds a reflection program with the real
// compiler and checks that the base:runtime type reflection helpers are really
// SSA-emitted, not silently demoted. Every runtime procedure carries the
// builtin-wrapper flag; these four have ordinary Odin bodies (a variant walk
// for the base/core unwrap, the dynamic type-info lookup plus the base unwrap
// for typeid_base/typeid_core). The program also reads `any` values back from
// an array, so the type switch and assertion paths run on a dynamic tag, and
// calls the bare `type_info_base` builtin on a runtime type id, which is the
// dynamic base unwrap of a Type_Info_Of expression.
@(test)
test_runtime_type_info_helpers_ssa :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `#+feature dynamic-literals
package main
import "base:runtime"
Named :: distinct int
Named2 :: distinct Named
S :: struct { a: int, b: f32 }
base_of :: #force_no_inline proc(id: typeid) -> typeid {
	return runtime.type_info_base(type_info_of(id)).id
}
loose_base :: #force_no_inline proc(id: typeid) -> typeid {
	return type_info_base(id).id
}
core_stuff :: #force_no_inline proc(id: typeid) -> int {
	c := runtime.type_info_core(type_info_of(id))
	if runtime.typeid_base(id) != typeid_of(int) { return 1 }
	if runtime.typeid_core(id) != typeid_of(int) { return 2 }
	if c.id != typeid_of(int) { return 3 }
	return 0
}
any_kind :: #force_no_inline proc(a: any) -> int {
	switch v in a {
	case int:
		return 1
	case Named:
		return 2
	case S:
		return 3
	}
	return 0
}
main :: proc() -> int {
	if base_of(typeid_of(Named2)) != typeid_of(int) { return 1 }
	if loose_base(typeid_of(Named2)) != typeid_of(int) { return 2 }
	if core_stuff(typeid_of(Named2)) != 0 { return 3 }
	xs := [3]any{int(1), Named(2), S{3, 4}}
	if any_kind(xs[0]) != 1 { return 4 }
	if any_kind(xs[1]) != 2 { return 5 }
	if any_kind(xs[2]) != 3 { return 6 }
	if v, ok := xs[2].(S); !ok || v.a != 3 { return 7 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_ti_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	bin_path := fmt.aprintf("%s/main", dir)
	defer delete(src_path)
	defer delete(bin_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", "-no-cache", "-show-timings"}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	exit, out, err_out, ok := run_command_env(args, debug_env)
	defer delete(out)
	defer delete(err_out)
	if !ok || exit != 0 {
		testing.expectf(t, false, "odinc build -backend:ssa failed (%d): %s", exit, err_out)
		return
	}
	log := string(err_out)
	for want in ([9]string{"main", "base_of", "loose_base", "core_stuff", "any_kind",
	                       "$type_info_base", "$type_info_core", "$typeid_base", "$typeid_core"}) {
		testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted", want)
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
	defer delete(run_out)
	defer delete(run_err)
	testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42", run_exit)
}

// ssa_emitted reports whether the ODINC_DEBUG_SSA log has an emission line for
// a procedure whose name ends with `base` (a "$base @" suffix, so runtime
// procedures match whatever package index they got).
@(private)
ssa_emitted :: proc(log, base: string) -> bool {
	want := base
	if base[0] != '$' {
		want = fmt.aprintf(": %s @", base)
	} else {
		want = fmt.aprintf("%s @", base)
	}
	defer delete(want)
	return index_of(log, want) >= 0
}

// test_vec128_transmute_retypes pins the Vec128 transmute lowering: a 16-byte
// SIMD transmute between different SIMD types is one XMM word, but the IR is
// typed SSA - consumers such as a shift or a return read the value's declared
// type, so the transmute must produce a typed Bitcast, not the source value.
// The return goes straight to Ret with no coercion in between.
@(test)
test_vec128_transmute_retypes :: proc(t: ^testing.T) {
	lower_and_verify(t, "vec128_transmute", `package main
f :: proc() -> #simd[4]i32 {
	a := #simd[4]u32{1, 2, 3, 4}
	return transmute(#simd[4]i32)a
}
main :: proc() -> int {
	r := f()
	ra := transmute([4]i32)r
	return int(ra[0])
}`)
}

// test_complex32_movement_emitted pins the M8.142 gate: complex32 values
// that only move (parameter, return, local, if-join, ternary phi, struct
// field, stack-passed argument, distinct type) SSA-emit instead of hitting
// the old blanket "complex32 values" fallback.
@(test)
test_complex32_movement_emitted :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
S32e :: struct {
	c: complex32,
	n: int,
}

get32e :: #force_no_inline proc(s: S32e) -> complex32 {
	return s.c
}

many32e :: #force_no_inline proc(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9: complex32) -> complex32 {
	return a9
}

branchy32e :: #force_no_inline proc(c: complex32, use_alt: bool, alt: complex32) -> complex32 {
	r := c
	if use_alt {
		r = alt
	}
	s := use_alt ? alt : c
	if use_alt { return r }
	return s
}

main :: proc() -> int {
	a := complex(f16(1.5), f16(2.5))
	b := complex(f16(-3.25), f16(0.5))
	r := branchy32e(a, false, b)
	q := complex128(r)
	if real(q) != 1.5 || imag(q) != 2.5 { return 1 }
	s := S32e{a, 7}
	q2 := complex128(get32e(s))
	if real(q2) != 1.5 || imag(q2) != 2.5 { return 2 }
	z := complex(f16(0), f16(0))
	q3 := complex128(many32e(z, z, z, z, z, z, z, z, z, b))
	if real(q3) != -3.25 || imag(q3) != 0.5 { return 3 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_c32_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	bin_path := fmt.aprintf("%s/main", dir)
	defer delete(src_path)
	defer delete(bin_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", "-no-cache", "-show-timings"}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	exit, out, err_out, ok := run_command_env(args, debug_env)
	defer delete(out)
	defer delete(err_out)
	if !ok || exit != 0 {
		testing.expectf(t, false, "odinc build -backend:ssa failed (%d): %s", exit, err_out)
		return
	}
	log := string(err_out)
	for want in ([4]string{"get32e", "many32e", "branchy32e", "main"}) {
		testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted", want)
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
	defer delete(run_out)
	defer delete(run_err)
	testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42", run_exit)
}

// test_matrix_complex32_emitted pins M8.173: matrix-of-complex32 arithmetic
// (mul/add/sub/neg/scalar/diagonal scalar/hadamard/outer/conj) SSA-emits
// instead of falling back at the element gate, and the compiled result is
// correct under both allocators.
@(test)
test_matrix_complex32_emitted :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
import "base:intrinsics"
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }

matrix32_probe :: #force_no_inline proc() -> complex32 {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x3c00,0x3c00); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	B : matrix[2,2]complex32
	B[0,0]=mk32(0x4000,0x4000); B[0,1]=mk32(0xbc00,0x4000); B[1,0]=mk32(0x3c00,0x3800); B[1,1]=mk32(0x0000,0x8000)
	m := A*B + A - B - A
	s := m * 2 + A * complex32(f16(2))
	h := intrinsics.hadamard_product(A, B)
	cj := conj(A)
	return s[0,0] + s[1,1] + h[0,0] + cj[1,0] + (-A)[1,0]
}

main :: proc() -> int {
	if bits32(matrix32_probe()) == 0 { return 1 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_m32_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	defer delete(src_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	for ra in ([2]string{"linear", "spill"}) {
		bin_path := fmt.aprintf("%s/main_%s", dir, ra)
		defer delete(bin_path)
		ra_flag := fmt.aprintf("-ssa-regalloc:%s", ra)
		defer delete(ra_flag)
		args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", ra_flag, "-no-cache", "-show-timings"}
		exit, out, err_out, ok := run_command_env(args, debug_env)
		defer delete(out)
		defer delete(err_out)
		if !ok || exit != 0 {
			testing.expectf(t, false, "odinc build -backend:ssa (%s) failed (%d): %s", ra, exit, err_out)
			continue
		}
		log := string(err_out)
		for want in ([2]string{"matrix32_probe", "main"}) {
			testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted (%s)", want, ra)
		}
		run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
		defer delete(run_out)
		defer delete(run_err)
		testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42 (%s)", run_exit, ra)
	}
}

// test_matrix_complex64_emitted pins M8.176: matrix arithmetic over 8-byte
// complex lanes (complex64/complex128) is SSA-emitted, not fallen back at the
// element gate - matmul, elementwise add/sub, scalar products, hadamard and
// conjugate, under both allocators.
@(test)
test_matrix_complex64_emitted :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
import "base:intrinsics"
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }

matrix64_probe :: #force_no_inline proc() -> complex64 {
	A : matrix[2,2]complex64
	A[0,0]=mk64(0x3fc00000,0x40100000); A[0,1]=mk64(0xc0000000,0x40000000); A[1,0]=mk64(0x00000000,0x80000000); A[1,1]=mk64(0x7f800000,0x3f800000)
	B : matrix[2,2]complex64
	B[0,0]=mk64(0x40000000,0xc0000000); B[0,1]=mk64(0xbf800000,0x3f000000); B[1,0]=mk64(0x3f800000,0x00000000); B[1,1]=mk64(0x00000000,0x80000000)
	m := A*B + A - B
	s := m * 2 + A * complex64(2)
	h := intrinsics.hadamard_product(A, B)
	cj := conj(A)
	return s[0,0] + s[1,1] + h[0,0] + cj[1,0]
}

matrix128_probe :: #force_no_inline proc() -> complex128 {
	A : matrix[2,2]complex128
	A[0,0]=mk128(0x3ff8000000000000,0x4002000000000000); A[0,1]=mk128(0xc000000000000000,0x4000000000000000)
	A[1,0]=mk128(0x0000000000000000,0x8000000000000000); A[1,1]=mk128(0x7ff0000000000000,0x3ff0000000000000)
	B : matrix[2,2]complex128
	B[0,0]=mk128(0x4000000000000000,0xc000000000000000); B[0,1]=mk128(0xbff0000000000000,0x3fe0000000000000)
	B[1,0]=mk128(0x3ff0000000000000,0x0000000000000000); B[1,1]=mk128(0x0000000000000000,0x8000000000000000)
	m := A*B + A - B
	s := m + 1
	h := intrinsics.hadamard_product(A, B)
	cj := conj(A)
	return s[0,0] + s[1,1] + h[0,0] + cj[1,0]
}

main :: proc() -> int {
	if bits64(matrix64_probe()) == 0 { return 1 }
	z: [2]u64
	if bits128(matrix128_probe()) == z { return 2 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_m64_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	defer delete(src_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	for ra in ([2]string{"linear", "spill"}) {
		bin_path := fmt.aprintf("%s/main_%s", dir, ra)
		defer delete(bin_path)
		ra_flag := fmt.aprintf("-ssa-regalloc:%s", ra)
		defer delete(ra_flag)
		args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", ra_flag, "-no-cache", "-show-timings"}
		exit, out, err_out, ok := run_command_env(args, debug_env)
		defer delete(out)
		defer delete(err_out)
		if !ok || exit != 0 {
			testing.expectf(t, false, "odinc build -backend:ssa (%s) failed (%d): %s", ra, exit, err_out)
			continue
		}
		log := string(err_out)
		for want in ([3]string{"matrix64_probe", "matrix128_probe", "main"}) {
			testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted (%s)", want, ra)
		}
		run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
		defer delete(run_out)
		defer delete(run_err)
		testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42 (%s)", run_exit, ra)
	}
}

// test_complex64_neg_eq_emitted pins M8.184: scalar complex64 negation (a
// sign flip, which used to select an integer Neg on an XMM value and PANIC
// the encoder), complex64 equality, and matrix negation over complex64/128
// lanes are SSA-emitted under both allocators.
@(test)
test_complex64_neg_eq_emitted :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }

neg64_probe :: #force_no_inline proc() -> complex64 {
	z := mk64(0x00000000, 0x00000000)
	return -z
}
eq64_probe :: #force_no_inline proc(a, b: complex64) -> bool { return a == b }
neg128_probe :: #force_no_inline proc() -> complex128 {
	z := mk128(0x0000000000000000, 0x8000000000000000)
	return -z
}
eq128_probe :: #force_no_inline proc(a, b: complex128) -> bool { return a == b }
mat64_probe :: #force_no_inline proc() -> matrix[2, 2]complex64 {
	M : matrix[2, 2]complex64
	M[0, 0] = mk64(0x80000000, 0x00000000)
	M[1, 1] = mk64(0x7fa00001, 0x7fa00002)
	return -M
}
mat128_probe :: #force_no_inline proc() -> matrix[2, 2]complex128 {
	M : matrix[2, 2]complex128
	M[0, 0] = mk128(0x8000000000000000, 0x0000000000000000)
	M[1, 1] = mk128(0x7ff4000000000001, 0x7ff4000000000002)
	return -M
}

main :: proc() -> int {
	if transmute(u64)(neg64_probe()) != 0x8000000080000000 { return 1 }
	if eq64_probe(mk64(0x00000000, 0x00000000), mk64(0x80000000, 0x00000000)) == false { return 2 }
	if eq64_probe(mk64(0x7fc00001, 0x00000000), mk64(0x7fc00001, 0x00000000)) { return 3 }
	z128 := transmute([2]u64)(neg128_probe())
	if z128[0] != 0x8000000000000000 || z128[1] != 0x0000000000000000 { return 4 }
	if eq128_probe(mk128(0x0000000000000000, 0), mk128(0x8000000000000000, 0)) == false { return 5 }
	if transmute(u64)(mat64_probe()[0, 0]) != 0 { return 6 }
	if transmute(u64)(mat64_probe()[1, 1]) != 0x7fe000027fe00001 { return 7 }
	m8 := mat128_probe()
	if transmute([2]u64)(m8[0, 0]) != ([2]u64{0, 0}) { return 8 }
	if transmute([2]u64)(m8[1, 1]) != ([2]u64{0x7ffc000000000001, 0x7ffc000000000002}) { return 9 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_c64neg_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	defer delete(src_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	for ra in ([2]string{"linear", "spill"}) {
		bin_path := fmt.aprintf("%s/main_%s", dir, ra)
		defer delete(bin_path)
		ra_flag := fmt.aprintf("-ssa-regalloc:%s", ra)
		defer delete(ra_flag)
		args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", ra_flag, "-no-cache", "-show-timings"}
		exit, out, err_out, ok := run_command_env(args, debug_env)
		defer delete(out)
		defer delete(err_out)
		if !ok || exit != 0 {
			testing.expectf(t, false, "odinc build -backend:ssa (%s) failed (%d): %s", ra, exit, err_out)
			continue
		}
		log := string(err_out)
		for want in ([6]string{"neg64_probe", "eq64_probe", "neg128_probe", "eq128_probe", "mat64_probe", "mat128_probe"}) {
			testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted (%s)", want, ra)
		}
		run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
		defer delete(run_out)
		defer delete(run_err)
		testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42 (%s)", run_exit, ra)
	}
}

// test_contextless_own_context_ssa pins M8.168: a contextless procedure
// that materializes its own context (`context = runtime.default_context()`,
// including a `proc "c"` thread entry and `__odinc_global_init`) has a
// context local to hand to direct-emitted context-taking callees
// (runtime.mem_alloc_non_zeroed, __dynamic_map_set_without_hash), so the
// plan must not demote it for lacking an incoming context. The callees
// observe the caller's installed allocator data, so a zeroed/default
// context would fail the run.
@(test)
test_contextless_own_context_ssa :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `#+feature dynamic-literals
package main
import "base:runtime"
defer_seen: uintptr
m: map[int]int
gmap := map[int]int{1 = 42}
helper :: #force_no_inline proc() -> uintptr {
	return uintptr(context.allocator.data)
}
caller :: #force_no_inline proc "contextless" () -> uintptr {
	context = runtime.default_context()
	context.allocator.data = cast(rawptr)uintptr(0x12340)
	return helper()
}
alloc_caller :: #force_no_inline proc "contextless" () -> int {
	context = runtime.default_context()
	context.allocator.data = cast(rawptr)uintptr(0x45670)
	block, err := runtime.mem_alloc_non_zeroed(8, 8, context.allocator)
	if err != .None { return 1 }
	if len(block) != 8 { return 2 }
	if helper() != 0x45670 { return 3 }
	return 0
}
register :: #force_no_inline proc "contextless" (k, v: int) -> int {
	context = runtime.default_context()
	m[k] = v
	return m[k]
}
with_defer :: #force_no_inline proc "contextless" () -> int {
	context = runtime.default_context()
	context.allocator.data = cast(rawptr)uintptr(0x23450)
	defer defer_seen = helper()
	return 0
}
defer_map :: #force_no_inline proc "contextless" () -> int {
	context = runtime.default_context()
	defer { m[9] = 99 }
	return 0
}
c_caller :: #force_no_inline proc "c" () -> uintptr {
	context = runtime.default_context()
	context.allocator.data = cast(rawptr)uintptr(0x56780)
	defer defer_seen = helper()
	return helper()
}
main :: proc() -> int {
	if gmap[1] != 42 { return 10 }
	if caller() != 0x12340 { return 1 }
	if alloc_caller() != 0 { return 2 }
	if with_defer() != 0 { return 3 }
	if defer_seen != 0x23450 { return 4 }
	m = make(map[int]int)
	if register(7, 42) != 42 { return 5 }
	if defer_map() != 0 { return 6 }
	if m[9] != 99 { return 7 }
	if c_caller() != 0x56780 { return 8 }
	if defer_seen != 0x56780 { return 9 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_ctxless_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	bin_path := fmt.aprintf("%s/main", dir)
	defer delete(src_path)
	defer delete(bin_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", "-no-cache", "-show-timings"}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	exit, out, err_out, ok := run_command_env(args, debug_env)
	defer delete(out)
	defer delete(err_out)
	if !ok || exit != 0 {
		testing.expectf(t, false, "odinc build -backend:ssa failed (%d): %s", exit, err_out)
		return
	}
	log := string(err_out)
	for want in ([8]string{"caller", "alloc_caller", "register", "with_defer", "defer_map", "c_caller", "__odinc_global_init", "main"}) {
		testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted", want)
		demote := fmt.aprintf("ssa plan: demote %s ", want)
		testing.expectf(t, index_of(log, demote) < 0, "%s was demoted at plan time", want)
		delete(demote)
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
	defer delete(run_out)
	defer delete(run_err)
	testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42", run_exit)
}

// The strict IR verifier is the lowering contract: each of these programs
// used to lower to IR it rejects, which under ODINC_DEBUG_IR_VERIFY=1 silently
// demoted the procedure to the direct emitter (and would have emitted
// ill-typed IR with verification off). They must lower and verify cleanly.
@(test)
test_strict_verifier_shapes :: proc(t: ^testing.T) {
	// A ternary arm keeps its own expression type (an untyped rune constant)
	// while the join phi takes the ternary's contextually converted type.
	lower_and_verify(t, "ternary_arm_context", `package main
write_byte :: proc(b: byte) -> int { return int(b) }
main :: proc() -> int {
	x := true
	return write_byte(x ? 'a' : 'b')
}`)
	// A 2-word zero/negate: the constant must be a pair and the operand must
	// carry the result's type.
	lower_and_verify(t, "pair_neg_abs_zero", `package main
neg_abs :: proc(x: i128) -> i128 { return abs(x) }
neg_u :: proc(x: u128) -> u128 { return -x }
main :: proc() -> int {
	if neg_abs(-5) < 0 { return 1 }
	if neg_u(7) == 0 { return 2 }
	return 0
}`)
	// An `any` header stores a typeid in its u64 id word: typeid is an
	// 8-byte integer-backed type, so the Ext is legal IR (the verifier used
	// to reject it, failing every fmt program under ODINC_DEBUG_IR_VERIFY).
	lower_and_verify(t, "any_header_typeid", `package main
make_any :: proc(p: rawptr, id: typeid) -> any {
	return any{p, id}
}
main :: proc() {
	x := 5
	a := make_any(&x, typeid_of(int))
	_ = a
}`)
	// complex128 add: component-wise float adds, not an integer add on the pair.
	lower_and_verify(t, "complex128_add", `package main
addc :: proc(a, b: complex128) -> complex128 { return a + b }
main :: proc() -> int {
	c := addc(1 + 2i, 3 + 4i)
	if real(c) != 4.0 { return 1 }
	return 0
}`)
	// A struct literal field stores a pointer into a rawptr slot.
	lower_and_verify(t, "literal_rawptr_field", `package main
A :: struct { procedure: rawptr, data: rawptr }
S :: struct { x: int }
f :: proc(s: ^S) -> A { return A{procedure = nil, data = s} }
main :: proc() -> int {
	s: S
	a := f(&s)
	if a.data == nil { return 1 }
	return 0
}`)
	// raw_data of a dynamic array loads the data word as [^]T.
	lower_and_verify(t, "dynamic_raw_data", `package main
f :: proc(d: [dynamic]int) -> int {
	p := raw_data(d)
	if p == nil { return 0 }
	return len(d)
}
main :: proc() -> int {
	d: [dynamic]int
	return f(d)
}`)
	// A bool bit-field member is a nonzero test, not a trunc to bool.
	lower_and_verify(t, "bit_field_bool_read", `package main
H :: bit_field u64 { prev: uintptr | 32, free: bool | 1, ptr: uintptr | 31 }
f :: proc(h: ^H) -> bool { return h.free }
main :: proc() -> int {
	h: H
	h.free = true
	if f(&h) { return 0 }
	return 1
}`)
	// A reference binding in a union type switch stores the payload address
	// into a pointer-typed local.
	lower_and_verify(t, "union_switch_ref_binding", `package main
S :: struct { x: int }
U :: union { S, int }
f :: proc(u: ^U) -> int {
	switch &v in u^ {
	case S: return v.x
	case int: return v
	}
	return 0
}
main :: proc() -> int {
	u: U = S{7}
	return f(&u)
}`)
	// A ternary joining an aggregate parameter with an sret call result: the
	// call buffer must be a typed object so the phi's arm matches its type.
	lower_and_verify(t, "sret_ternary_arm", `package main
T :: struct { a, b, c, d: int }
g :: proc() -> T { return T{1, 2, 3, 4} }
f :: proc(c: bool, t: T) -> T { return c ? t : g() }
main :: proc() -> int {
	t := f(true, T{5, 6, 7, 8})
	return t.a
}`)
	// A ternary joining untyped constants into a distinct-u128 result: the
	// int arms extend to pairs in their own blocks (M8.160).
	lower_and_verify(t, "ternary_pair_arms", `package main
WORD :: distinct u128
extract :: #force_no_inline proc(bit: bool) -> (res: WORD, err: int) {
	return 1 if bit else 0, 0
}
main :: proc() -> int {
	a, ea := extract(true)
	if a != 1 || ea != 0 { return 1 }
	return 0
}`)
	// The static type_info_of return and the Maybe `or_else` memory
	// payload shapes need base:runtime, which this in-memory harness
	// cannot check; test_verifier_quartet_ssa_verify pins them compiled.
	// A for-& element converting through a `using` chain to a base
	// pointer parameter: sema retypes the Deref to the wanted type, so
	// lowering loads the original pointee and retags (M8.160).
	lower_and_verify(t, "for_ref_using_convert", `package main
Node :: struct { pos: int, derived: Any_Node }
Any_Node :: union { ^Expr, ^Stmt }
Expr :: struct { using node: Node, elem: ^Expr, list: [dynamic]^Expr }
Stmt :: struct { using node: Node }
take_node :: #force_no_inline proc(n: ^Node) -> int {
	if n == nil { return -1 }
	return n.pos
}
loop_ref_sum :: #force_no_inline proc(d: ^Expr) -> int {
	s := 0
	for &e in d.list {
		s += take_node(e)
	}
	return s
}
main :: proc() -> int {
	ex := new(Expr)
	ex.pos = 5
	append(&ex.list, ex)
	if loop_ref_sum(ex) != 5 { return 1 }
	return 0
}`)
}

// test_map_index_addr_ssa_verify pins the &m[k] address join: the map cell
// address is computed as a u64 word, so the plain address-of phi and the
// multi-assign insert-retry select must retag it to ^elem in the incoming
// block (the core:mem tracking_allocator_proc shape: `Phi: incoming value
// type 15 does not match phi type 17`, plus the typed-consumer mismatches
// a rawptr join would leave at the ^int return and the stores). The
// in-memory harness cannot lower maps (no core:mem helpers), so this builds
// with the real compiler under both verifiers and requires SSA emission.
@(test)
test_map_index_addr_ssa_verify :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
get_ptr :: #force_no_inline proc(m: map[int]int, k: int) -> ^int {
	return &m[k]
}
put_two :: #force_no_inline proc(m: map[int]int) -> int {
	a, b := 10, 20
	m[1], m[2] = a, b
	return m[1] + m[2]
}
main :: proc() -> int {
	m: map[int]int
	m[3] = 30
	p := get_ptr(m, 3)
	if p == nil || p^ != 30 { return 1 }
	if get_ptr(m, 5) != nil { return 2 }
	if put_two(m) != 30 { return 3 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_mia_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	bin_path := fmt.aprintf("%s/main", dir)
	defer delete(src_path)
	defer delete(bin_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", "-no-cache", "-show-timings"}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	exit, out, err_out, ok := run_command_env(args, debug_env)
	defer delete(out)
	defer delete(err_out)
	if !ok || exit != 0 {
		testing.expectf(t, false, "odinc build -backend:ssa failed (%d): %s", exit, err_out)
		return
	}
	log := string(err_out)
	for want in ([2]string{"get_ptr", "put_two"}) {
		testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted", want)
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
	defer delete(run_out)
	defer delete(run_err)
	testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42", run_exit)
}


// test_verifier_quartet_ssa_verify pins the four OLS procedures that used
// to lower to verifier-invalid IR (M8.160): a static type_info_of returned
// as ^Type_Info (rawptr producer), int ternary arms into a distinct-u128
// phi, a Maybe `or_else` memory payload joined at ^union, and a for-&
// element converting through a `using` chain (a Deref sema retyped to the
// wanted pointer type). Each must SSA-emit under both verifiers; the
// ternary shape also miscompiled without verification (garbage high word).
@(test)
test_verifier_quartet_ssa_verify :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	text := `package main
import "base:runtime"

float_of_size :: #force_no_inline proc(size: int) -> ^runtime.Type_Info {
	switch size {
	case 2:
		return type_info_of(f16)
	case 4:
		return type_info_of(f32)
	case:
		return type_info_of(f64)
	}
}

WORD :: distinct u128

extract_bits :: #force_no_inline proc(bit: bool) -> (res: WORD, err: int) {
	return 1 if bit else 0, 0
}

IWORD :: distinct i128

extract_neg :: #force_no_inline proc(bit: bool) -> IWORD {
	return 1 if bit else -1
}

Tok :: struct { kind: int, a, b, c, d, e, f, g: u64 }
P :: struct { curr: Tok }

pick_tok :: #force_no_inline proc(p: ^P, m: runtime.Maybe(Tok)) -> u64 {
	t := m.? or_else p.curr
	return t.a
}

Node :: struct { pos: int, derived: Any_Node }
Any_Node :: union { ^Expr, ^Stmt }
Expr :: struct { using node: Node, elem: ^Expr, list: [dynamic]^Expr }
Stmt :: struct { using node: Node }

take_node :: #force_no_inline proc(n: ^Node) -> int {
	if n == nil { return -1 }
	return n.pos
}

loop_ref_sum :: #force_no_inline proc(d: ^Expr) -> int {
	s := 0
	for &e in d.list {
		s += take_node(e)
	}
	return s
}

main :: proc() -> int {
	f2 := float_of_size(2)
	f4 := float_of_size(4)
	f9 := float_of_size(9)
	if f2 == nil || f4 == nil || f9 == nil || f2 == f4 || f2 == f9 { return 1 }
	a, ea := extract_bits(true)
	if a != 1 || ea != 0 { return 2 }
	b, _ := extract_bits(false)
	if b != 0 { return 3 }
	if extract_neg(true) != 1 || extract_neg(false) != -1 { return 7 }
	p := P{curr = Tok{kind = 7, a = 42}}
	m: runtime.Maybe(Tok)
	if pick_tok(&p, m) != 42 { return 4 }
	m2 := Tok{kind = 1, a = 9}
	if pick_tok(&p, m2) != 9 { return 5 }
	ex := new(Expr)
	ex.pos = 5
	append(&ex.list, ex)
	if loop_ref_sum(ex) != 5 { return 6 }
	return 42
}`
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	defer delete(base_root)
	dir := fmt.aprintf("%s/odinc_vq_%d", base_root, os.get_pid())
	defer delete(dir)
	defer os.remove_all(dir)
	if dir_err := os.make_directory_all(dir); dir_err != nil {
		testing.expect(t, false, "cannot create temp dir")
		return
	}
	src_path := fmt.aprintf("%s/main.odin", dir)
	bin_path := fmt.aprintf("%s/main", dir)
	defer delete(src_path)
	defer delete(bin_path)
	if write_err := os.write_entire_file(src_path, transmute([]u8)text); write_err != nil {
		testing.expect(t, false, "cannot write source")
		return
	}
	args := []string{odinc, "build", src_path, "-o", bin_path, "-backend:ssa", "-no-cache", "-show-timings"}
	debug_env := []string{"ODINC_DEBUG_SSA=1", "ODINC_DEBUG_SSA_VERIFY=1", "ODINC_DEBUG_IR_VERIFY=1"}
	exit, out, err_out, ok := run_command_env(args, debug_env)
	defer delete(out)
	defer delete(err_out)
	if !ok || exit != 0 {
		testing.expectf(t, false, "odinc build -backend:ssa failed (%d): %s", exit, err_out)
		return
	}
	log := string(err_out)
	for want in ([4]string{"float_of_size", "extract_bits", "pick_tok", "loop_ref_sum"}) {
		testing.expectf(t, ssa_emitted(log, want), "%s was not SSA-emitted", want)
	}
	run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
	defer delete(run_out)
	defer delete(run_err)
	testing.expectf(t, run_ok && run_exit == 42, "program exit %d, want 42", run_exit)
}


// PAIR_CASES are whole programs whose SSA procedures exchange 2-word values
// (string/slice/any). `main` itself usually falls back to the direct emitter
// (it builds the literals), which is the intended mixed-backend path: direct
// code calls SSA procedures with pair arguments. Every case must agree with
// the direct emitter under both allocators, and the linear scan must really
// allocate pair values (two registers or a 16-byte slot), not just fall back.
@(private)
PAIR_CASES := []struct {
	name: string,
	text: string,
}{
	{
		// Scalar sqrt selects to sqrtss/sqrtsd and matches the direct
		// emitter bit-exactly, including the edge values (+0, -0, +inf,
		// subnormal, NaN from a negative input) and the int-to-f64 operand
		// conversion. Bit patterns arrive as parameters so the square
		// roots stay runtime operations in the probe bodies.
		"sqrt_scalar_pair",
		`package main
sqrt_probe :: #force_no_inline proc(bits: u64, xi: i32) -> int {
	x := transmute(f64)bits
	r := sqrt(x)
	if bits == 0x3FF0_0000_0000_0000 && transmute(u64)r != 0x3FF6_A09E_667F_3BCD { return 1 }
	if bits == 0x0000_0000_0000_0000 && transmute(u64)r != 0 { return 2 }
	if bits == 0x8000_0000_0000_0000 && transmute(u64)r != 0x8000_0000_0000_0000 { return 3 }
	if bits == 0x7FF0_0000_0000_0000 && transmute(u64)r != 0x7FF0_0000_0000_0000 { return 4 }
	if bits == 0xBFF0_0000_0000_0000 && r == r { return 5 }
	if bits == 0x0000_0000_0000_0001 && transmute(u64)r != 0x1E60_0000_0000_0000 { return 6 }
	if xi == 2 && transmute(u64)sqrt(f64(xi)) != 0x3FF6_A09E_667F_3BCD { return 7 }
	if xi == 16 && sqrt(xi) != 4.0 { return 8 }
	return 42
}

sqrt32_probe :: #force_no_inline proc(bits: u32) -> int {
	x := transmute(f32)bits
	r := sqrt(x)
	if bits == 0x3F80_0000 && transmute(u32)r != 0x3F80_0000 { return 11 }
	if bits == 0x4000_0000 && transmute(u32)r != 0x3FB5_04F3 { return 12 }
	if bits == 0xBF80_0000 && r == r { return 13 }
	return 42
}

main :: proc() -> int {
	if sqrt_probe(0x3FF0_0000_0000_0000, 2) != 42 { return 1 }
	if sqrt_probe(0x0000_0000_0000_0000, 16) != 42 { return 2 }
	if sqrt_probe(0x8000_0000_0000_0000, 2) != 42 { return 3 }
	if sqrt_probe(0x7FF0_0000_0000_0000, 2) != 42 { return 4 }
	if sqrt_probe(0xBFF0_0000_0000_0000, 2) != 42 { return 5 }
	if sqrt_probe(0x0000_0000_0000_0001, 2) != 42 { return 6 }
	if sqrt32_probe(0x3F80_0000) != 42 { return 7 }
	if sqrt32_probe(0x4000_0000) != 42 { return 8 }
	if sqrt32_probe(0xBF80_0000) != 42 { return 9 }
	return 42
}`,
	},
	{
		// Compound assignment on 128-bit values goes through the same pair
		// lowering as the binary form (it used to emit a raw UDiv on a pair,
		// which the selector rejects), a select on a 2-word value copies both
		// words of the chosen arm, and an or_return multi-target declaration
		// binds one fewer target than the callee returns.
		"pair_compound_select_or_return",
		`package main
quad :: #force_no_inline proc(a: u128, b: u128) -> (q: u128, r: u128, hi: int, ok: bool) {
	if b == 0 { return 0, 0, 0, false }
	return a / b, a % b, int(a >> 64), true
}

or_probe :: #force_no_inline proc(a: u128, b: u128) -> (sum: u128, ok: bool) {
	q, r, hi := quad(a, b) or_return
	sum = q + r + u128(hi)
	return sum, true
}

pair_probe :: #force_no_inline proc() -> int {
	u: u128 = 123456789012345678901234567890
	u /= 10
	if u != 12345678901234567890123456789 { return 1 }
	u %= 7
	if u != u128(12345678901234567890123456789) % 7 { return 2 }
	big: u128 = u128(1) << 100
	small: u128 = 3
	m := big > small ? big : small
	if m != big { return 3 }
	n := big < small ? big : small
	if n != small { return 4 }
	return 42
}

main :: proc() -> int {
	if pair_probe() != 42 { return 1 }
	u: u128 = 100
	s, ok := or_probe(u, 7)
	if !ok || s != 100/7 + 100%7 { return 2 }
	_, ok0 := or_probe(u, 0)
	if ok0 { return 3 }
	return 42
}`,
	},
	{
		// len of a cstring/cstring16 is a runtime NUL walk, and a string
		// encoding change (string -> string16) must never be lowered as a
		// same-size pair bitcast: it is a transcode, so it falls back.
		"cstring_len_and_encoding",
		`package main
len_c :: #force_no_inline proc(s: cstring) -> int {
	return len(s)
}

len_c16 :: #force_no_inline proc(s: cstring16) -> int {
	return len(s)
}

main :: proc() -> int {
	s: cstring = "hello"
	if len_c(s) != 5 { return 1 }
	if len_c(nil) != 0 { return 2 }
	st: string16 = "hello"
	if len_c16(cstring16(st)) != 5 { return 3 }
	x := cstring16(string16("hello"))
	if len_c16(x) != 5 { return 4 }
	return 42
}`,
	},
	{
		// cstring16 comparison beyond the plain binary ops (M8.136): deep
		// equality of an array of cstring16, ordering/equality through a
		// distinct cstring16 type, and a cstring16 switch with range and
		// equality cases (the range arms compare by content in two-byte
		// units). `main`'s encoding conversions keep it on the direct
		// emitter; the #force_no_inline helpers must SSA-emit.
		"cstring16_cmp_array_distinct_switch",
		`package main
aeq :: #force_no_inline proc(a, b: [2]cstring16) -> bool { return a == b }
My16 :: distinct cstring16
deq :: #force_no_inline proc(a, b: My16) -> bool { return a == b }
dlt :: #force_no_inline proc(a, b: My16) -> bool { return a < b }
classify :: #force_no_inline proc(s: cstring16) -> int {
	switch s {
	case "a" ..< "m":
		return 1
	case "m" ..< "z":
		return 2
	case "z":
		return 3
	case:
		return 4
	}
}
main :: proc() -> int {
	x := [2]cstring16{"one", "two"}
	y := [2]cstring16{"one", "two"}
	z := [2]cstring16{"one", "twp"}
	if !aeq(x, y) { return 1 }
	if aeq(x, z) { return 2 }
	d1: My16 = My16(cstring16(string16("abc")))
	d2: My16 = My16(cstring16(string16("abd")))
	if !dlt(d1, d2) { return 3 }
	if deq(d1, d2) { return 4 }
	if classify(cstring16(string16("hello"))) != 1 { return 5 }
	if classify(cstring16(string16("world"))) != 2 { return 6 }
	if classify(cstring16(string16("z"))) != 3 { return 7 }
	if classify(cstring16(string16("0"))) != 4 { return 8 }
	return 42
}`,
	},
	{
		// make/append/new supply both their value and their allocator error
		// from one evaluation: `return append(...)` from a two-result
		// procedure, `make(...) or_return`, and the two-target forms. The
		// failing allocator drives the error edges (a zeroed header, a zero
		// append count).
		"alloc_error_paths",
		`package main
import "base:runtime"

fail_alloc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	if size == 0 && old_memory == nil { return nil, .None }
	return nil, .Out_Of_Memory
}

write_bytes :: #force_no_inline proc(d: ^[dynamic]int, xs: []int) -> (n: int, err: runtime.Allocator_Error) {
	return append(d, ..xs)
}

make_or :: #force_no_inline proc(n: int, alloc: runtime.Allocator) -> (s: []int, err: runtime.Allocator_Error) {
	s = make([]int, n, alloc) or_return
	return
}

make_two :: #force_no_inline proc(n: int, alloc: runtime.Allocator) -> int {
	p, err := make([]int, n, alloc)
	if err != .None { return 1 }
	if len(p) != n { return 2 }
	return 0
}

append_two :: #force_no_inline proc(alloc: runtime.Allocator) -> int {
	d := make([dynamic]int, 0, 0, alloc)
	n, err := append(&d, 4, 5)
	if err != .Out_Of_Memory { return 1 }
	if n != 0 { return 2 }
	return 0
}

new_two :: #force_no_inline proc(alloc: runtime.Allocator) -> int {
	p, err := new(int, alloc)
	if err != .Out_Of_Memory { return 1 }
	if p != nil { return 2 }
	return 0
}

main :: proc() -> int {
	fail := runtime.Allocator{procedure = fail_alloc, data = nil}
	d: [dynamic]int
	n, err := write_bytes(&d, []int{1, 2, 3})
	if err != .None || n != 3 || len(d) != 3 { return 1 }
	s, e := make_or(4, fail)
	if e != .Out_Of_Memory || len(s) != 0 { return 2 }
	if make_two(4, fail) != 1 { return 3 }
	if make_two(4, context.allocator) != 0 { return 4 }
	if append_two(fail) != 0 { return 5 }
	if new_two(fail) != 0 { return 6 }
	return 42
}`,
	},
	{
		// complex64 is one 8-byte XMM word and complex128 a pair of f64 words:
		// construction, arithmetic, pair loads/stores and word-wise transmutes
		// between complex128 and u128.
		"complex_values",
		`package main
to_u :: #force_no_inline proc(c: complex128) -> u128 {
	return transmute(u128)c
}
to_c :: #force_no_inline proc(u: u128) -> complex128 {
	return transmute(complex128)u
}
add128 :: #force_no_inline proc(a, b: complex128) -> complex128 {
	return a + b
}
add64 :: #force_no_inline proc(a, b: complex64) -> complex64 {
	return a + b
}
pack64 :: #force_no_inline proc(x: f32, y: f32) -> complex64 {
	return complex(x, y)
}
main :: proc() -> int {
	c := complex(f64(1.5), f64(2.5))
	if to_c(to_u(c)) != c { return 1 }
	if add128(c, c) != complex(f64(3), f64(5)) { return 2 }
	d := pack64(1.5, 2.5)
	if real(d) != 1.5 || imag(d) != 2.5 { return 3 }
	e64 := add64(d, d)
	if real(e64) != 3 || imag(e64) != 5 { return 4 }
	e := to_c(u128(0))
	if e != complex(f64(0), f64(0)) { return 5 }
	return 42
}`,
	},
	{
		// @(deferred_in) calls run their paired procedure at scope exit: the
		// SSA lowering used to drop it entirely, so a locked mutex was never
		// unlocked.
		"deferred_in_scope_exit",
		`package main
held: int

acquire :: proc() -> bool {
	held += 1
	return true
}

release :: proc() {
	held -= 1
}

@(deferred_in=release)
guard :: proc() -> bool {
	return acquire()
}

use :: #force_no_inline proc() -> int {
	guard()
	if held != 1 { return 1 }
	for i in 0 ..< 3 {
		guard()
		if held != 2 { return 2 }
		break
	}
	if held != 1 { return 3 }
	return 42
}

main :: proc() -> int {
	if use() != 42 { return 1 }
	if held != 0 { return 2 }
	return 42
}`,
	},
	{
		// `or_else` takes the first result of a multi-result call when its
		// trailing ok/error result says success, else the fallback; a failed
		// type assertion is the other form.
		"or_else_value_and_error",
		`package main
f :: #force_no_inline proc(x: int) -> (int, bool) {
	if x < 0 { return 0, false }
	return x * 2, true
}

g :: #force_no_inline proc(x: int) -> int {
	return f(x) or_else -1
}

h :: #force_no_inline proc(v: any) -> int {
	return v.(int) or_else 99
}

main :: proc() -> int {
	if g(5) != 10 { return 1 }
	if g(-1) != -1 { return 2 }
	if h(any(7)) != 7 { return 3 }
	if h(any("s")) != 99 { return 4 }
	return 42
}`,
	},
	{
		// `or_else` on the remaining operand forms: a map index (the value and
		// the found flag), the allocation family (make/append, whose second
		// result is the allocator error) and an atomic compare-exchange (the
		// old value and the ok flag). The operand must be evaluated once.
		"or_else_map_allocation_atomic",
		`#+feature dynamic-literals
package main
import "base:runtime"

map_else :: #force_no_inline proc() -> int {
	m := map[string]int{"a" = 1}
	defer delete(m)
	v := m["a"] or_else 7
	w := m["b"] or_else 7
	if v != 1 || w != 7 { return 1 }
	return 0
}

alloc_else :: #force_no_inline proc() -> int {
	s := make([]int, max(int)) or_else nil
	if s != nil { return 2 }
	d: [dynamic]int
	defer delete(d)
	n := append(&d, 4) or_else -1
	if n != 1 || len(d) != 1 || d[0] != 4 { return 3 }
	return 0
}

cas_else :: #force_no_inline proc() -> int {
	n := 10
	old := atomic_compare_exchange_strong(&n, 10, 20) or_else -1
	if old != 10 || n != 20 { return 4 }
	miss := atomic_compare_exchange_strong(&n, 10, 30) or_else -1
	if miss != -1 || n != 20 { return 5 }
	return 0
}

main :: proc() -> int {
	if r := map_else(); r != 0 { return r }
	if r := alloc_else(); r != 0 { return r }
	if r := cas_else(); r != 0 { return r }
	return 42
}`,
	},
	{
		// A thread-local global is addressed fs-relative (PT_TLS offset), not
		// through .data: scalar and aggregate accesses, a compound update and
		// an address-of all read and write the same block.
		"thread_local_globals",
		`package main
@(thread_local) counter: int
@(thread_local) box: struct { a, b: int }

bump :: #force_no_inline proc() -> int {
	counter += 1
	box.a = counter * 10
	return counter + box.a + box.b
}

main :: proc() -> int {
	if bump() != 11 { return 1 }
	if bump() != 22 { return 2 }
	p := &counter
	p^ += 5
	if counter != 7 { return 3 }
	return 42
}`,
	},
	{
		// UTF-16 iteration: a surrogate pair combines into one code point
		// (width 2), an unpaired surrogate becomes U+FFFD (width 1), and the
		// key is the code-unit index.
		"for_utf16_string",
		`package main
sum_units :: #force_no_inline proc(s: string16) -> int {
	total := 0
	for c in s {
		total += int(c)
	}
	return total
}

main :: proc() -> int {
	arr := [5]u16{0x68, 0xE9, 0xD83D, 0xDE00, 0x21}
	if sum_units(string16(arr[:])) != 128882 { return 1 }
	bad := [3]u16{0xD800, 0x41, 0xDC00}
	if sum_units(string16(bad[:])) != 131131 { return 2 }
	last := -1
	for _, i in string16(arr[:]) {
		last = i
	}
	if last != 4 { return 3 }
	return 42
}`,
	},
	{
		// String concatenation allocates from the context allocator, copies
		// both operands and NUL-terminates; empty operands and a helper call
		// stay correct.
		"string_concat",
		`package main
import "core:strings"
cat :: #force_no_inline proc(a, b: string) -> string {
	out := strings.Builder{}
	strings.write_string(&out, a)
	strings.write_string(&out, b)
	return strings.to_string(out)
}
main :: proc() -> int {
	_ = context.allocator // brings the runtime Context type into play
	a := "hello"
	b := " world"
	c := cat(a, b)
	if c != "hello world" { return 1 }
	if len(c) != 11 { return 2 }
	if "" + "x" != "x" { return 3 }
	if "x" + "" != "x" { return 4 }
	if "" + "" != "" { return 5 }
	if cat("ab", "cd") != "abcd" { return 6 }
	d := cat(cat(c, "!"), "?")
	if d != "hello world!?" { return 7 }
	return 42
}`,
	},
	{
		// Conversions between complex widths (f16/f32/f64 components) and
		// between quaternion widths go component-wise through the packed word
		// or the [i, j, k, real] object.
		"complex_quaternion_conversions",
		`package main
to128 :: #force_no_inline proc(c: complex32) -> complex128 {
	return complex128(c)
}
to64 :: #force_no_inline proc(c: complex128) -> complex64 {
	return complex64(c)
}
to32 :: #force_no_inline proc(c: complex64) -> complex32 {
	return complex32(c)
}
q_to256 :: #force_no_inline proc(q: quaternion64) -> quaternion256 {
	return quaternion256(q)
}
main :: proc() -> int {
	c := complex(f16(1.5), f16(2.5))
	r := to128(c)
	if real(r) != 1.5 || imag(r) != 2.5 { return 1 }
	d := to64(complex(f64(1.5), f64(2.5)))
	if real(d) != 1.5 || imag(d) != 2.5 { return 2 }
	e := to32(complex(f32(1.5), f32(2.5)))
	if real(e) != 1.5 || imag(e) != 2.5 { return 3 }
	q := quaternion64(quaternion(w = 1, x = 2, y = 3, z = 4))
	w := q_to256(q)
	if real(w) != 1 || imag(w) != 2 || jmag(w) != 3 || kmag(w) != 4 { return 4 }
	return 42
}`,
	},
	{
		// Quaternion components are slots of the [i, j, k, real] memory object:
		// real is the last slot, imag/jmag/kmag the first three.
		"quaternion_components",
		`package main
comp :: #force_no_inline proc(q: quaternion128, r: quaternion256) -> int {
	if real(q) != 1 || imag(q) != 2 || jmag(q) != 3 || kmag(q) != 4 { return 1 }
	if real(r) != 5.5 || imag(r) != 6.5 || jmag(r) != 7.5 || kmag(r) != 8.5 { return 2 }
	return 42
}

main :: proc() -> int {
	q := quaternion128(quaternion(w = 1, x = 2, y = 3, z = 4))
	r := quaternion256(quaternion(w = 5.5, x = 6.5, y = 7.5, z = 8.5))
	return comp(q, r)
}`,
	},
	{
		// Fixed-capacity pop uses the same inline layout as append. Safe pop
		// returns a zero value and false on empty input, including aggregate
		// elements and when returned through the multi-result ABI.
		"pop_fixed_capacity",
		`package main
P :: struct { a, b: int }
Empty :: struct {}

pop_probe :: #force_no_inline proc() -> int {
	f: [dynamic; 3]int
	append(&f, 1, 2, 3)
	if pop(&f) != 3 { return 1 }
	if len(f) != 2 || f[1] != 2 { return 2 }
	if pop(&f) != 2 { return 3 }
	if pop(&f) != 1 { return 4 }
	if len(f) != 0 { return 5 }
	a: [dynamic; 2]P
	append(&a, P{3, 4}, P{5, 6})
	p := pop(&a)
	if p.a != 5 || p.b != 6 || len(a) != 1 || a[0].a != 3 { return 6 }
	return 42
}

safe_probe :: #force_no_inline proc() -> int {
	f: [dynamic; 2]int
	append(&f, 4, 5)
	v, ok := pop_safe(&f)
	if !ok || v != 5 || len(f) != 1 { return 1 }
	v, ok = pop_safe(&f)
	if !ok || v != 4 || len(f) != 0 { return 2 }
	v, ok = pop_safe(&f)
	if ok || v != 0 || len(f) != 0 { return 3 }
	return 42
}

aggregate_safe :: #force_no_inline proc() -> int {
	a: [dynamic; 2]P
	append(&a, P{3, 4}, P{5, 6})
	p, ok := pop_safe(&a)
	if !ok || p.a != 5 || p.b != 6 || len(a) != 1 { return 1 }
	p, ok = pop_safe(&a)
	if !ok || p.a != 3 || p.b != 4 || len(a) != 0 { return 2 }
	p, ok = pop_safe(&a)
	if ok || p.a != 0 || p.b != 0 || len(a) != 0 { return 3 }
	return 42
}

zero_safe :: #force_no_inline proc() -> int {
	z: [dynamic; 2]Empty
	append(&z, Empty{}, Empty{})
	_, ok := pop_safe(&z)
	if !ok || len(z) != 1 { return 1 }
	_, ok = pop_safe(&z)
	if !ok || len(z) != 0 { return 2 }
	_, ok = pop_safe(&z)
	if ok || len(z) != 0 { return 3 }
	return 42
}

return_safe :: #force_no_inline proc() -> (int, bool) {
	f: [dynamic; 2]int
	append(&f, 7, 8)
	return pop_safe(&f)
}

main :: proc() -> int {
	if pop_probe() != 42 { return 1 }
	if safe_probe() != 42 { return 2 }
	if aggregate_safe() != 42 { return 3 }
	if zero_safe() != 42 { return 4 }
	v, ok := return_safe()
	if !ok || v != 8 { return 5 }
	return 42
}`,
	},
	{
		// Fixed-capacity dynamic arrays store elements inline and their length
		// after the inline data. Appends truncate to the remaining capacity,
		// return the number written, and do not need an allocator context.
		"append_fixed_capacity",
		`package main
P :: struct { a, b: int }
Empty :: struct {}

fixed_probe :: #force_no_inline proc() -> int {
	f: [dynamic; 4]int
	if append(&f, 1, 2) != 2 { return 1 }
	if len(f) != 2 || f[0] != 1 || f[1] != 2 { return 2 }
	three := []int{3, 4, 5}
	if append(&f, ..three) != 2 { return 3 }
	if len(f) != 4 || f[2] != 3 || f[3] != 4 { return 4 }
	if append(&f, 6) != 0 || f[3] != 4 { return 5 }
	s := f[:]
	if len(s) != 4 || s[1] != 2 || s[3] != 4 { return 6 }
	clear(&f)
	if append(&f, 7, 8) != 2 || len(f) != 2 || f[0] != 7 || f[1] != 8 { return 7 }
	return 42
}

aggregate_probe :: #force_no_inline proc() -> int {
	a: [dynamic; 2]P
	if append(&a, P{3, 4}, P{5, 6}) != 2 { return 1 }
	if len(a) != 2 || a[0].a != 3 || a[1].b != 6 { return 2 }
	return 42
}

zero_probe :: #force_no_inline proc() -> int {
	z: [dynamic; 2]Empty
	if append(&z, Empty{}, Empty{}) != 2 { return 1 }
	if len(z) != 2 { return 2 }
	if append(&z, Empty{}) != 0 || len(z) != 2 { return 3 }
	return 42
}

spread_probe :: #force_no_inline proc() -> int {
	src: [dynamic; 4]int
	append(&src, 1, 2, 3)
	dst: [dynamic; 2]int
	if append(&dst, ..src[:]) != 2 { return 1 }
	if len(dst) != 2 || dst[0] != 1 || dst[1] != 2 { return 2 }
	return 42
}

main :: proc() -> int {
	if fixed_probe() != 42 { return 1 }
	if aggregate_probe() != 42 { return 2 }
	if zero_probe() != 42 { return 3 }
	if spread_probe() != 42 { return 4 }
	return 42
}`,
	},
	{
		// make lowers through the context allocator (an indirect call) and
		// fills the slice/dynamic-array headers.
		"make_slice_dynamic",
		`package main
make_probe :: #force_no_inline proc(n: int) -> (int, int, int) {
	s := make([]int, n)
	for i in 0 ..< n { s[i] = i }
	d := make([dynamic]int, n, n + 2)
	return len(s), len(d), cap(d)
}
new_probe :: #force_no_inline proc() -> int {
	q := new(int)
	q^ = 42
	if q^ != 42 { return 1 }
	free(q)
	return 0
}
main :: proc() -> int {
	a, b, c := make_probe(4)
	if a != 4 { return 1 }
	if b != 4 { return 2 }
	if c != 6 { return 3 }
	if new_probe() != 0 { return 4 }
	return 0
}`,
	},
	{
		// append grows through the header's allocator and copies the staged
		// values after the current length.
		"append_dynamic",
		`package main
append_probe :: #force_no_inline proc() -> (int, int) {
	d: [dynamic]int
	for i in 0 ..< 20 {
		append(&d, i * 3)
	}
	sum := 0
	for i in 0 ..< len(d) {
		sum += d[i]
	}
	return sum, len(d)
}
main :: proc() -> int {
	s, n := append_probe()
	if s != 570 { return 1 }
	if n != 20 { return 2 }
	return 0
}`,
	},
	{
		// Append of aggregate elements: the staged value is a memory
		// object, so staging must copy the object (Blit), not store
		// its address word.
		"append_aggregate",
			`package main
P :: struct { a, b: int }
append_agg_probe :: #force_no_inline proc() -> int {
	d: [dynamic]P
	for i in 0 ..< 20 {
		append(&d, P{a = i, b = i * 2})
	}
	sum := 0
	for p in d {
		sum += p.a + p.b
	}
	return sum
}
main :: proc() -> int {
	if append_agg_probe() != 570 { return 1 }
	return 0
}`,
	},
	{
		// Indirect call with two stack-passed aggregate arguments - the
		// comparator shape of the sort network that used to be quarantined
		// (it produced a null callee before the allocator soundness fixes).
		"indirect_call_stack_aggregates",
		`package main
Big :: struct { a, b, c, d, e, f, g: int }
cmp :: #force_no_inline proc(x, y: Big) -> bool {
	return x.a < y.a
}
run :: #force_no_inline proc(f: proc(x, y: Big) -> bool, x, y: Big) -> bool {
	return f(x, y)
}
main :: proc() -> int {
	x := Big{1, 2, 3, 4, 5, 6, 7}
	y := Big{8, 9, 10, 11, 12, 13, 14}
	if !run(cmp, x, y) { return 1 }
	if run(cmp, y, x) { return 2 }
	return 42
}`,
	},
	{
		"pair_param_len",
		`package main
str_len :: #force_no_inline proc(s: string) -> int {
	return len(s)
}
main :: proc() -> int {
	return str_len("hello")
}`,
	},
	{
		"pair_local_copy",
		`package main
str_len :: #force_no_inline proc(s: string) -> int {
	t := s
	u := t
	return len(u)
}
main :: proc() -> int {
	return str_len("abcdef")
}`,
	},
	{
		"pair_call_crossing",
		`package main
helper :: proc() -> int {
	return 1
}
str_span :: #force_no_inline proc(s: string) -> int {
	a := len(s)
	k := helper()
	return a + k + len(s)
}
main :: proc() -> int {
	return str_span("hello")
}`,
	},
	{
		"pair_slice_param",
		`package main
slice_len :: #force_no_inline proc(xs: []int) -> int {
	return len(xs)
}
via_slice :: proc() -> int {
	arr := [3]int{7, 8, 9}
	return slice_len(arr[:])
}
main :: proc() -> int {
	return via_slice()
}`,
	},
	{
		"pair_loop_carried",
		`package main
count :: #force_no_inline proc(s: string) -> int {
	n := 0
	for i in 0 ..< 5 {
		n += len(s)
	}
	return n
}
main :: proc() -> int {
	return count("hello")
}`,
	},
	{
		"pair_return_and_call",
		`package main
first :: proc(s: string) -> string {
	return s
}
twice :: proc(s: string) -> string {
	t := first(s)
	return t
}
str_len :: proc(s: string) -> int {
	return len(s)
}
via_call :: proc(s: string) -> int {
	t := twice(s)
	return str_len(t)
}
main :: proc() -> int {
	return via_call("hello")
}`,
	},
	{
		"pair_index",
		`package main
first :: proc(s: string) -> int {
	if len(s) == 0 {
		return -1
	}
	return int(s[0])
}
sum :: proc(xs: []int) -> int {
	t := 0
	for i in 0 ..< len(xs) {
		t += xs[i]
	}
	return t
}
set_first :: proc(xs: []int) {
	xs[0] = 42
}
main :: proc() -> int {
	arr := [3]int{1, 2, 3}
	set_first(arr[:])
	return first("A") + sum(arr[:])
}`,
	},
	{
		"pair_i128_compare",
		`package main
lt :: #force_no_inline proc(a, b: i128) -> bool { return a < b }
ge :: #force_no_inline proc(a, b: i128) -> bool { return a >= b }
main :: proc() -> int {
	a: i128 = -5
	b: i128 = 3
	if lt(a, b) && ge(b, a) && !lt(b, a) {
		return 1
	}
	return 0
}`,
	},
	{
		"pair_i128_arith",
		`package main
wide :: proc(a: i128, b: i128) -> i128 {
	c := a + b
	d := c - b
	e := d & 0xffff_ffff
	f := e | 1
	return f
}
eq :: proc(a, b: i128) -> bool {
	return a == b
}
main :: proc() -> int {
	x: i128 = 1000
	y: i128 = 234
	r := wide(x, y)
	if eq(r, r) && !eq(r, x) {
		return int(r) & 0x7f
	}
	return 0
}`,
	},
	{
		"pair_complex128",
		`package main
identc :: #force_no_inline proc(a: complex128) -> complex128 {
	return a
}
main :: proc() -> int {
	c := identc(3 + 4i)
	return int(real(c))
}`,
	},
	{
		// A complex128 (2-word float class) read out of a map, copied and
		// joined through a phi: every word must move (the phi edge and Copy
		// used to move only the first word, keeping the real part and losing
		// the imaginary one).
		"pair_float_map_phi",
		`package main
read_or :: #force_no_inline proc(m: map[int]complex128, k: int, b: bool, d: complex128) -> complex128 {
	v := m[k]
	x: complex128
	if b {
		x = v
	} else {
		x = d
	}
	y := x
	return y
}
main :: proc() -> int {
	m: map[int]complex128
	m[1] = 3 + 4i
	r := read_or(m, 1, true, 1 + 1i)
	if real(r) != 3 { return 1 }
	if imag(r) != 4 { return 2 }
	r2 := read_or(m, 2, false, 5 + 6i)
	if real(r2) != 5 { return 3 }
	if imag(r2) != 6 { return 4 }
	return 42
}`,
	},
	{
		"pair_call_pressure",
		`package main
helper :: proc() -> int {
	return 1
}
cross3 :: #force_no_inline proc(a: string, b: string, c: string) -> int {
	k := helper()
	return len(a) + len(b) + len(c) + k
}
main :: proc() -> int {
	return cross3("ab", "cde", "fghi")
}`,
	},
	{
		"pair_two_params",
		`package main
both :: #force_no_inline proc(a: string, b: string) -> int {
	return len(a) * 10 + len(b)
}
main :: proc() -> int {
	return both("hi", "three")
}`,
	},
	{
		"pair_string_eq",
		// Distinct buffers with equal contents must compare equal: this is
		// content equality through the eq-bytes helper, not word equality.
		`package main
eqs :: #force_no_inline proc(a, b: string) -> bool { return a == b }
nes :: #force_no_inline proc(a, b: string) -> bool { return a != b }
main :: proc() -> int {
	a := [5]u8{'h', 'e', 'l', 'l', 'o'}
	b := [5]u8{'h', 'e', 'l', 'l', 'o'}
	c := [5]u8{'h', 'e', 'l', 'l', 'x'}
	sa := transmute(string)a[:]
	sb := transmute(string)b[:]
	sc := transmute(string)c[:]
	r := 0
	if eqs(sa, sb) { r += 1 }
	if nes(sa, sc) { r += 2 }
	if eqs(sa, "hello") { r += 4 }
	if nes(sa, "hell") { r += 8 }
	return r
}`,
	},
	{
		"pair_string_eq_edges",
		// Length is part of string equality: equal prefixes and the empty
		// string must not compare equal to longer strings, and empty strings
		// compare equal without dereferencing their data pointer.
		`package main
eqs :: #force_no_inline proc(a, b: string) -> bool { return a == b }
nes :: #force_no_inline proc(a, b: string) -> bool { return a != b }
main :: proc() -> int {
	a := [3]u8{'a', 'b', 'c'}
	b := [2]u8{'a', 'b'}
	c := [0]u8{}
	sa := transmute(string)a[:]
	sb := transmute(string)b[:]
	sc := transmute(string)c[:]
	r := 0
	if eqs(sa, sa) { r += 1 }
	if !eqs(sa, sb) { r += 2 }
	if nes(sa, sb) { r += 4 }
	if eqs(sc, "") { r += 8 }
	if nes(sa, "") { r += 16 }
	if !nes(sc, "") { r += 32 }
	return r
}`,
	},
	{
		"pair_string16_eq",
		// string16 length counts u16 code units: equality must compare whole
		// code units, not bytes, and step by two.
		`package main
eqs :: #force_no_inline proc(a, b: string16) -> bool { return a == b }
nes :: #force_no_inline proc(a, b: string16) -> bool { return a != b }
main :: proc() -> int {
	a := [3]u16{'a', 'b', 'c'}
	b := [3]u16{'a', 'b', 'c'}
	c := [3]u16{'a', 'b', 'x'}
	sa := transmute(string16)a[:]
	sb := transmute(string16)b[:]
	sc := transmute(string16)c[:]
	r := 0
	if eqs(sa, sb) { r += 1 }
	if nes(sa, sc) { r += 2 }
	if !eqs(sa, sc) { r += 4 }
	if !eqs(sa, sa[:2]) { r += 8 }
	return r
}`,
	},
	{
		// Ordering over runtime buffers: prefix rules in both directions,
		// empty operands, differences in the second word and at the last
		// byte (the one-byte helper's word path), string16 units, and a
		// string switch (per-case equality through the same helper).
		"pair_string_order",
		`package main
lt :: #force_no_inline proc(a, b: string) -> bool { return a < b }
le :: #force_no_inline proc(a, b: string) -> bool { return a <= b }
gt :: #force_no_inline proc(a, b: string) -> bool { return a > b }
ge :: #force_no_inline proc(a, b: string) -> bool { return a >= b }
lt16 :: #force_no_inline proc(a, b: string16) -> bool { return a < b }
gt16 :: #force_no_inline proc(a, b: string16) -> bool { return a > b }
pick :: #force_no_inline proc(s: string) -> int {
	switch s {
	case "alpha": return 1
	case "beta": return 2
	case: return 3
	}
}
main :: proc() -> int {
	a := [20]u8{'0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f','g','h','i','j'}
	b := [20]u8{'0','1','2','3','4','5','6','7','X','9','a','b','c','d','e','f','g','h','i','j'}
	c := [20]u8{'0','1','2','3','4','5','6','7','8','9','a','b','c','d','e','f','g','h','i','k'}
	sa := transmute(string)a[:]
	sb := transmute(string)b[:]
	sc := transmute(string)c[:]
	if !lt(sa, sb) { return 1 }
	if !gt(sb, sa) { return 2 }
	if !lt(sa, sc) { return 3 }
	if !le(sa, sa) { return 4 }
	if !ge(sc, sa) { return 5 }
	if !lt(sa[:19], sa) { return 6 }
	if !gt(sa, sa[:19]) { return 7 }
	if !lt("", sa) { return 8 }
	if !gt(sa, "") { return 9 }
	if lt("", "") || !le("", "") { return 10 }
	x16 := [3]u16{'a', 'b', 'c'}
	y16 := [2]u16{'a', 'b'}
	z16 := [3]u16{'a', 'b', 'x'}
	sx := transmute(string16)x16[:]
	sy := transmute(string16)y16[:]
	sz := transmute(string16)z16[:]
	if !gt16(sx, sy) { return 11 }
	if !lt16(sy, sx) { return 12 }
	if !lt16(sx, sz) { return 13 }
	if pick("beta") != 2 { return 14 }
	if pick(sa) != 3 { return 15 }
	return 0
}`,
	},
	{
		// C ordering through the helper: distinct buffers with equal
		// contents, byte differences, empty strings, and nil sorting
		// before every non-nil value (including "").
		"pair_cstring_order",
		`package main
lt :: #force_no_inline proc(a, b: cstring) -> bool { return a < b }
le :: #force_no_inline proc(a, b: cstring) -> bool { return a <= b }
gt :: #force_no_inline proc(a, b: cstring) -> bool { return a > b }
ge :: #force_no_inline proc(a, b: cstring) -> bool { return a >= b }
eqs :: #force_no_inline proc(a, b: cstring) -> bool { return a == b }
nes :: #force_no_inline proc(a, b: cstring) -> bool { return a != b }
main :: proc() -> int {
	ba := [6]u8{'g', 'a', 'm', 'm', 'a', 0}
	bb := [6]u8{'d', 'e', 'l', 't', 'a', 0}
	bc := [6]u8{'g', 'a', 'm', 'm', 'a', 0}
	ca := transmute(cstring)rawptr(&ba[0])
	cb := transmute(cstring)rawptr(&bb[0])
	cc := transmute(cstring)rawptr(&bc[0])
	if !gt(ca, cb) { return 1 }
	if !lt(cb, ca) { return 2 }
	if !eqs(ca, cc) { return 3 }
	if !nes(ca, cb) { return 4 }
	if !le(ca, cc) || !ge(ca, cc) { return 5 }
	empty: cstring = ""
	none: cstring = nil
	if !lt(none, empty) { return 6 }
	if !lt(empty, ca) { return 7 }
	if !gt(ca, empty) { return 8 }
	if lt(empty, none) { return 9 }
	if !eqs(none, none) { return 10 }
	if !nes(none, empty) { return 11 }
	if eqs(none, empty) { return 12 }
	return 0
}`,
	},
	{
		// Nested compares: string, string16 and cstring fields inside
		// aggregates go through the same helper from the deep-equal path.
		"pair_agg_string_cstring_eq",
		`package main
WS :: struct { s: string }
WC :: struct { c: cstring, s16: string16 }
eq_ws :: #force_no_inline proc(a, b: WS) -> bool { return a == b }
eq_wc :: #force_no_inline proc(a, b: WC) -> bool { return a == b }
main :: proc() -> int {
	ba := [6]u8{'g', 'a', 'm', 'm', 'a', 0}
	bb := [6]u8{'g', 'a', 'm', 'm', 'b', 0}
	ca := transmute(cstring)rawptr(&ba[0])
	cb := transmute(cstring)rawptr(&bb[0])
	if !eq_ws(WS{"field-value"}, WS{"field-value"}) { return 1 }
	if eq_ws(WS{"field-value"}, WS{"field-valuf"}) { return 2 }
	if !eq_ws(WS{""}, WS{""}) { return 3 }
	arr1 := [2]string{"one", "two"}
	arr2 := [2]string{"one", "three"}
	if arr1 == arr2 { return 4 }
	x16 := [2]u16{'a', 'b'}
	y16 := [2]u16{'a', 'c'}
	w1 := WC{ca, transmute(string16)x16[:]}
	w2 := WC{ca, transmute(string16)y16[:]}
	w3 := WC{cb, transmute(string16)x16[:]}
	if !eq_wc(w1, w1) { return 6 }
	if eq_wc(w1, w2) { return 7 }
	if eq_wc(w1, w3) { return 8 }
	return 0
}`,
	},
	{
		// Empty versus nil where the comparison is legal: a zero-length
		// slice over live storage is not nil, a nil slice is, "" is the
		// empty string (never nil-comparable), and a nil cstring is not
		// the empty cstring. Content slice equality is not legal Odin
		// (the official compiler rejects []T == []T), so slices appear
		// here only in the nil-header shape.
		"pair_slice_nil_empty",
		`package main
main :: proc() -> int {
	buf := [4]u8{1, 2, 3, 4}
	sl := buf[:0]
	nil_sl: []u8
	if sl == nil { return 1 }
	if nil_sl != nil { return 2 }
	if len(buf[:0]) != 0 { return 3 }
	if len(sl) != 0 || len(nil_sl) != 0 { return 4 }
	s := ""
	if s != "" { return 5 }
	zero_s: string
	if zero_s != "" { return 6 }
	ce: cstring = ""
	if ce == nil { return 7 }
	return 0
}`,
	},
	{
		"pair_string_slice",
		`package main
f :: #force_no_inline proc(s: string) -> int {
	t := s[1:3]
	u := s[3:]
	v := s[:2]
	w := s[2:2]
	return len(t) * 100 + len(u) * 10 + len(v) + len(w) + int(t[0]) + int(u[0])
}
main :: proc() -> int {
	return f("hello")
}`,
	},
	{
		"pair_slice_slice",
		`package main
f :: #force_no_inline proc(xs: []int) -> int {
	t := xs[1:3]
	return len(t) * 100 + t[0] + t[1]
}
g :: #force_no_inline proc(xs: []int) -> int {
	return xs[2] + len(xs[3:])
}
main :: proc() -> int {
	arr := [4]int{10, 20, 30, 40}
	return f(arr[:]) + g(arr[:])
}`,
	},
	{
		"pair_bitset128",
		`package main
BS :: bit_set[0 ..< 128]
union_bs :: #force_no_inline proc(a, b: BS) -> BS { return a + b }
diff_bs :: #force_no_inline proc(a, b: BS) -> BS { return a - b }
main :: proc() -> int {
	r := union_bs({1, 70}, {2, 70})
	d := diff_bs({1, 70}, {1})
	n := 0
	if 1 in r { n += 1 }
	if 2 in r { n += 2 }
	if 70 in r { n += 4 }
	if 70 in d { n += 8 }
	if 1 in d { n += 16 }
	return n
}`,
	},
	{
		"pair_bitset_cmp",
		// Ordered comparison of a 2-word bit set is subset/superset over the
		// whole value (strict forms also require inequality), not a numeric
		// compare of the limbs: the high word must take part, and every
		// predicate (the unsigned variants included) must map to a real
		// condition.
		`package main
BS :: bit_set[0 ..< 128]
cmp_bs :: #force_no_inline proc(a, b: BS) -> int {
	n := 0
	if a < b { n += 1 }
	if a <= b { n += 2 }
	if a > b { n += 4 }
	if a >= b { n += 8 }
	return n
}
main :: proc() -> int {
	n := 0
	n += cmp_bs({2, 70}, {1, 70})
	n += cmp_bs({1, 70}, {1, 70})
	n += cmp_bs({1, 70}, {2, 70})
	n += cmp_bs({2, 70}, {2, 70})
	n += cmp_bs({70}, {0})
	n += cmp_bs({0}, {70})
	n += cmp_bs({0, 70}, {70})
	n += cmp_bs({70}, {0, 70})
	return n * 3 + 1
}`,
	},
	{
		"pair_string_switch",
		`package main
f :: #force_no_inline proc(s: string) -> int {
	switch s {
	case "a":
		return 1
	case "bb", "cc":
		return 2
	case:
		return 3
	}
}
main :: proc() -> int {
	return f("a") + f("bb") + f("cc") + f("zz")
}`,
	},
	{
		"pair_string_literal",
		`package main
lit :: #force_no_inline proc() -> string { return "hello" }
ident :: #force_no_inline proc(s: string) -> string { return s }
eqs :: #force_no_inline proc(a, b: string) -> bool { return a == b }
main :: proc() -> int {
	r := len(lit()) * 10 + len(ident("abc"))
	if eqs(lit(), "hello") { r += 100 }
	if eqs(ident("xy"), "hello") { r += 1000 }
	return r % 251
}`,
	},
	{
		"multi_return_pair",
		`package main
split :: #force_no_inline proc(n: int) -> (string, int) {
	if n > 5 {
		return "big", n - 5
	}
	return "small", n
}
main :: proc() -> int {
	s, k := split(9)
	t, j := split(2)
	r := k * 10 + j
	if len(s) == 3 { r += 100 }
	if len(t) == 5 { r += 1000 }
	return r
}`,
	},
	{
		// nil for a 2-word value (any) is a zero pair; the nil test compares both
		// words.
		"pair_nil",
		`package main
is_nil :: #force_no_inline proc(a: any) -> bool {
	return a == nil
}
main :: proc() -> int {
	a: any = nil
	if is_nil(a) {
		return 7
	}
	return 3
}`,
	},
	{
		// Ternary with 2-word arms joins them with a phi.
		"pair_ternary",
		`package main
pick :: #force_no_inline proc(n: int) -> string {
	s := n > 0 ? "positive" : "negative"
	return s
}
main :: proc() -> int {
	return len(pick(1)) * 10 + len(pick(-1))
}`,
	},
	{
		// Variadic pack: the extra arguments are stored into an alloca-backed
		// array and passed as a {data, len} slice.
		"pair_variadic_pack",
		`package main
sum :: #force_no_inline proc(xs: ..int) -> int {
	r := 0
	for v in xs {
		r += v
	}
	return r
}
join :: #force_no_inline proc(xs: ..string) -> int {
	r := 0
	for s in xs {
		r += len(s)
	}
	return r
}
main :: proc() -> int {
	return sum(1, 2, 3, 4) + join("ab", "cde")
}`,
	},
	{
		// A distinct string type: the literal's length is counted in the base
		// string's element type, not the distinct type (which is 16 bytes).
		"pair_distinct_string",
		`package main
Tag :: distinct string
f :: #force_no_inline proc(t: Tag) -> int {
	return len(t)
}
main :: proc() -> int {
	return f("hello")
}`,
	},
	{
		// A phi block that is the direct else target of a Cond_Br: its incoming
		// from the branch's block must be copied on the else edge too (the
		// predecessor occurs once in the phi). Regression: the else edge used to
		// match only the second occurrence, so `nested_at` kept a stale value
		// and the "plain" string was reported as nested.
		"pair_phi_else_edge",
		`package main
find_nested :: proc(name: string) -> (int, bool) #no_bounds_check {
	nested_at := -1
	for gi := 0; gi + 7 <= len(name); gi += 1 {
		if name[gi] == '$' && name[gi+1] == 'n' && name[gi+2] == 'e' && name[gi+3] == 's' && name[gi+4] == 't' && name[gi+5] == 'e' && name[gi+6] == 'd' { nested_at = gi; break }
	}
	if nested_at < 0 {
		return 0, false
	}
	return nested_at, true
}
main :: proc() -> int {
	if _, ok := find_nested("plain"); ok { return 1 }
	n, ok := find_nested("a$nested_x")
	if !ok { return 2 }
	if n != 1 { return 3 }
	return 0
}`,
	},
	{
		// Field_Ptr on a spilled base: the linear allocator may keep the token
		// address in a slot, and `lea` of the slot address instead of its value
		// corrupted the string slice. Regression for the encoder's Lea with a
		// Frame operand, exercised through the string-equality byte loop.
		"pair_field_ptr_spilled",
		`package main
Token :: struct {
	kind: int,
	pos:  u32,
	end:  u32,
}
File :: struct {
	text:   string,
	tokens: []Token,
}
text_of :: #force_inline proc(f: ^File, t: Token) -> string #no_bounds_check {
	return f.text[t.pos:t.end]
}
for_header_has_semicolon :: proc(f: ^File) -> bool #no_bounds_check {
	for i := 0; i < len(f.tokens); i += 1 {
		kind := f.tokens[i].kind
		#partial switch kind {
		case 1, 2:
		case 3, 4:
		case 5:
			if text_of(f, f.tokens[i]) == "do" {
				return false
			}
		case 6:
			return false
		case 7:
			return true
		case 8:
			return false
		}
	}
	return false
}
main :: proc() -> int {
	toks := [4]Token{{5, 0, 2}, {1, 0, 0}, {8, 0, 0}, {2, 0, 0}}
	f := File{text = "do x do", tokens = toks[:]}
	if for_header_has_semicolon(&f) {
		return 1
	}
	return 0
}`,
	},
	{
		// A 2-word call result defined exactly where a live 2-word value's
		// spill boundary runs: the boundary moves must not stage through RAX,
		// which still holds the call's first return word. Regression for the
		// Mov encoder clobbering a fixed ABI register with its scratch.
		"pair_call_pair_spill",
		`package main
call_base_name :: #force_inline proc(name: string) -> string #no_bounds_check {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			return name[i + 1:]
		}
	}
	return name
}
same_pkg_base_name :: proc(a, b: string) -> bool #no_bounds_check {
	if a == b {
		return true
	}
	if call_base_name(a) != call_base_name(b) {
		return false
	}
	ia := -1
	for i in 0 ..< len(a) {
		if a[i] == '$' { ia = i; break }
	}
	ib := -1
	for i in 0 ..< len(b) {
		if b[i] == '$' { ib = i; break }
	}
	if ia < 0 || ib < 0 || ia != ib {
		return false
	}
	for i in 0 ..< ia {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
main :: proc() -> int {
	if !same_pkg_base_name("__pkg1$foo", "__pkg1$foo") { return 1 }
	if same_pkg_base_name("__pkg1$foo", "__pkg1$bar") { return 2 }
	if same_pkg_base_name("__pkg1$x", "__pkg1$y") { return 3 }
	return 0
}`,
	},
	{
		// Aggregate locals are memory objects: zero init, array indexing with
		// a bounds trap, whole-array slice, len and blit copies.
		"pair_agg_locals",
		`package main
S :: struct { x: int, y: int }
main :: proc() -> int {
	a: [3]int
	a[1] = 42
	s := a[:]
	if len(s) != 3 { return 1 }
	if s[1] != 42 { return 2 }
	st: S
	st.x = 7
	if st.x != 7 { return 3 }
	b := a
	if b[1] != 42 { return 4 }
	st2 := S{5, 6}
	if st2.x + st2.y != 11 { return 5 }
	return 0
}`,
	},
	{
		// By-value aggregate parameters and returns: small (register words),
		// float-containing, odd-sized and sret (>16 bytes) aggregates through
		// #force_no_inline callees, plus struct/array literals.
		"pair_agg_params_returns",
		`package main
Small :: struct { x: int, y: int }
Big :: struct { a: int, b: int, c: int }
WithF :: struct { f: f64, n: int }
Odd :: struct { a: int, b: u32 }
take_small :: #force_no_inline proc(s: Small) -> int { return s.x * 10 + s.y }
take_big :: #force_no_inline proc(s: Big) -> int { return s.a + s.b * 10 + s.c * 100 }
take_f :: #force_no_inline proc(s: WithF) -> int { return int(s.f) + s.n }
take_odd :: #force_no_inline proc(s: Odd) -> int { return s.a + int(s.b) }
make_small :: #force_no_inline proc(x: int) -> Small { return Small{x, x + 1} }
make_big :: #force_no_inline proc(x: int) -> Big { return Big{x, x + 1, x + 2} }
make_f :: #force_no_inline proc(x: int) -> WithF { return WithF{f64(x) + 0.5, x} }
make_odd :: #force_no_inline proc(x: int) -> Odd { return Odd{x, u32(x * 2)} }
main :: proc() -> int {
	s: Small
	s.x = 3
	s.y = 4
	if take_small(s) != 34 { return 1 }
	b: Big
	b.a = 1
	b.b = 2
	b.c = 3
	if take_big(b) != 321 { return 2 }
	w: WithF
	w.f = 40.9
	w.n = 2
	if take_f(w) != 42 { return 3 }
	o: Odd
	o.a = 40
	o.b = 2
	if take_odd(o) != 42 { return 4 }
	if take_small(make_small(5)) != 56 { return 5 }
	if take_big(make_big(1)) != 321 { return 6 }
	if take_f(make_f(20)) != 40 { return 7 }
	if take_odd(make_odd(14)) != 42 { return 8 }
	return 0
}`,
	},

	{
		// Bit-set membership and literals (one- and two-word sets), abs, and
		// raw_data.
		"bit_set_abs_raw_data",
		`package main
Color :: enum { Red, Green, Blue, Yellow }
S :: bit_set[Color]
has :: #force_no_inline proc(s: S, c: Color) -> bool {
	return c in s
}
Big :: enum {
	V0,
	V1,
	V2,
	V3,
	V4,
	V5,
	V6,
	V7,
	V8,
	V9,
	V10,
	V11,
	V12,
	V13,
	V14,
	V15,
	V16,
	V17,
	V18,
	V19,
	V20,
	V21,
	V22,
	V23,
	V24,
	V25,
	V26,
	V27,
	V28,
	V29,
	V30,
	V31,
	V32,
	V33,
	V34,
	V35,
	V36,
	V37,
	V38,
	V39,
	V40,
	V41,
	V42,
	V43,
	V44,
	V45,
	V46,
	V47,
	V48,
	V49,
	V50,
	V51,
	V52,
	V53,
	V54,
	V55,
	V56,
	V57,
	V58,
	V59,
	V60,
	V61,
	V62,
	V63,
	V64,
	V65,
	V66,
	V67,
	V68,
	V69,
}
BS :: bit_set[Big]
check :: #force_no_inline proc(s: BS) -> int {
	n := 0
	if .V3 in s { n += 1 }
	if .V7 in s { n += 2 }
	if .V69 in s { n += 4 }
	return n
}
main :: proc() -> int {
	s := S{.Red, .Blue}
	if !has(s, .Red) { return 1 }
	if has(s, .Green) { return 2 }
	if .Yellow in s { return 3 }
	if !(.Blue in s) { return 4 }
	big := BS{.V3, .V7, .V69}
	if check(big) != 7 { return 6 }
	if .V7 not_in big { return 7 }
	if .V2 in big { return 8 }
	a := abs(-5)
	if a != 5 { return 9 }
	b := abs(-2.5)
	if b != 2.5 { return 10 }
	arr := [3]int{10, 20, 30}
	p := raw_data(arr[:])
	if p[2] != 30 { return 11 }
	return 0
}`,
	},
	{
		// assert/panic abort with the literal message (or the generic one) and
		// exit(1), like the direct emitter.
		"dynamic_index_slice",
		`package main
sum :: #force_no_inline proc(d: [dynamic]int) -> int {
	if len(d) > 0 {
		return d[0] + d[len(d) - 1]
	}
	s := d[:]
	return len(s)
}
main :: proc() -> int {
	d: [dynamic]int
	if sum(d) != 0 { return 1 }
	return 0
}`,
	},
	{
		// count_leading/trailing_zeros mirror the direct emitter's zero-masked
		// bsr/bsf sequence at every operand width.
		"count_zeros",
		`package main
clz64 :: #force_no_inline proc(x: u64) -> int { return count_leading_zeros(x) }
clz32 :: #force_no_inline proc(x: u32) -> int { return int(count_leading_zeros(x)) }
clz8 :: #force_no_inline proc(x: u8) -> int { return int(count_leading_zeros(x)) }
ctz64 :: #force_no_inline proc(x: u64) -> int { return count_trailing_zeros(x) }
ctz8 :: #force_no_inline proc(x: u8) -> int { return int(count_trailing_zeros(x)) }
main :: proc() -> int {
	if clz64(1) != 63 { return 1 }
	if clz64(0) != 64 { return 2 }
	if clz64(0x8000000000000000) != 0 { return 3 }
	if clz32(1) != 31 { return 4 }
	if clz8(1) != 7 { return 5 }
	if clz8(0) != 8 { return 6 }
	if ctz64(0x80) != 7 { return 7 }
	if ctz64(0) != 64 { return 8 }
	if ctz8(2) != 1 { return 9 }
	return 0
}`,
	},
	{
		// Union and any type switches, union payload binding, type assertions
		// (single and ok forms) and any boxing.
		"type_switch_assert",
		`package main
P :: struct { x, y: int }
U :: union { P, int, string }
classify :: #force_no_inline proc(u: U) -> int {
	switch v in u {
	case P:
		return v.x + v.y
	case int:
		return v
	case string:
		return len(v)
	case:
		return -1
	}
}
is_nil :: #force_no_inline proc(u: U) -> bool {
	switch v in u {
	case nil:
		return true
	}
	return false
}
any_classify :: #force_no_inline proc(a: any) -> int {
	switch v in a {
	case P:
		return v.x * 100 + v.y
	case int:
		return v + 1000
	case:
		return -2
	}
}
any_assert :: #force_no_inline proc(a: any) -> int {
	v, ok := a.(P)
	if !ok { return -3 }
	return v.x + v.y
}
abort_assert :: #force_no_inline proc(u: U) -> int {
	return u.(int)
}
main :: proc() -> int {
	if classify(U(P{2, 3})) != 5 { return 1 }
	if classify(U(9)) != 9 { return 2 }
	if classify(U("xy")) != 2 { return 3 }
	if !is_nil(U{}) { return 4 }
	if is_nil(U(1)) { return 5 }
	if any_classify(P{1, 2}) != 102 { return 6 }
	if any_classify(5) != 1005 { return 7 }
	if any_assert(P{10, 20}) != 30 { return 8 }
	if any_assert(5) != -3 { return 9 }
	if abort_assert(U(41)) != 41 { return 10 }
	return 0
}`,
	},
	{
		// Array-to-slice conversions: brace slice literals and a[:].
		"array_to_slice",
		`package main
sum :: #force_no_inline proc(s: []int) -> int {
	n := 0
	for v in s { n += v }
	return n + len(s)
}
empty :: #force_no_inline proc(s: []int) -> int {
	return len(s)
}
main :: proc() -> int {
	if sum([]int{5, 6, 7}) != 21 { return 1 }
	a := [2]int{1, 2}
	if sum(a[:]) != 5 { return 2 }
	if empty([]int{}) != 0 { return 3 }
	return 0
}`,
	},
	{
		// Syscall lowering: the number in rax, six argument registers, the
		// result word, with other values live across the call.
		"syscall_basic",
		`package main
import "core:sys/linux"
mmap_page :: #force_no_inline proc(a, b, c: uintptr) -> uintptr {
	x := a + 1
	y := b + 2
	z := c + 3
	p := linux.syscall(linux.SYS_mmap, uintptr(0), uintptr(4096), uintptr(3), uintptr(0x22), uintptr(0xffffffffffffffff), uintptr(0))
	q := linux.syscall(linux.SYS_mmap, uintptr(0), uintptr(8192), uintptr(3), uintptr(0x22), uintptr(0xffffffffffffffff), uintptr(0))
	r := x + y + z
	if p > 0xffff { _ = linux.syscall(linux.SYS_munmap, p, uintptr(4096)) }
	if q > 0xffff { _ = linux.syscall(linux.SYS_munmap, q, uintptr(8192)) }
	return r
}
main :: proc() -> int {
	if mmap_page(1, 2, 3) != 12 { return 1 }
	if int(linux.syscall(linux.SYS_getpid)) <= 0 { return 2 }
	return 42
}`,
	},
	{
		// #caller_location builds the CALLER_LOCATION struct from rodata
		// strings and constants.
		"caller_location",
		`package main
loc_probe :: #force_no_inline proc(loc := #caller_location) -> (int, int, int) {
	return int(loc.line), int(loc.column), len(loc.file_path) + len(loc.procedure)
}
main :: proc() -> int {
	line, col, n := loc_probe()
	if line <= 0 { return 1 }
	if col <= 0 { return 2 }
	if n <= 0 { return 3 }
	return 42
}`,
	},
	{
		// Slicing a multi-pointer: p[lo:hi] builds a slice with an unknown
		// length, p[lo:] stays a pointer.
		"multi_pointer_slice",
		`package main
slice_from :: #force_no_inline proc(p: [^]u8, n: int) -> []u8 {
	return p[:n]
}
offset_from :: #force_no_inline proc(p: [^]int, lo: int) -> [^]int {
	return p[lo:]
}
main :: proc() -> int {
	buf: [16]u8
	s := slice_from(raw_data(buf), 4)
	if len(s) != 4 { return 1 }
	if &s[0] != &buf[0] { return 2 }
	nums := [4]int{1, 2, 3, 4}
	q := offset_from(raw_data(nums), 2)
	if q[0] != 3 { return 3 }
	return 42
}`,
	},
	{
		// Map operations: index read, membership, insert, delete_key, len and
		// clear, through the runtime helpers and the packed-cell layout.
		"map_ops",
		`package main
map_len :: #force_no_inline proc(m: map[int]int) -> int {
	return len(m)
}
get :: #force_no_inline proc(m: map[int]int, k: int) -> int {
	return m[k]
}
has :: #force_no_inline proc(m: map[int]int, k: int) -> bool {
	return k in m
}
main :: proc() -> int {
	m: map[int]int
	m[3] = 30
	m[4] = 40
	if get(m, 3) != 30 { return 1 }
	if get(m, 5) != 0 { return 2 }
	if !has(m, 4) { return 3 }
	if has(m, 5) { return 4 }
	if map_len(m) != 2 { return 5 }
	_, _ = delete_key(&m, 3)
	if has(m, 3) { return 6 }
	if len(m) != 1 { return 7 }
	clear(&m)
	if len(m) != 0 { return 8 }
	return 42
}`,
	},
	{
		// cap of a map: the data word's low six bits hold log2(capacity), so
		// an empty map is 0 and a grown one is a power of two. The header read
		// is the direct emitter's sequence.
		"map_cap",
		`package main
get_cap :: #force_no_inline proc(m: map[int]int) -> int {
	return cap(m)
}
main :: proc() -> int {
	m: map[int]int
	if get_cap(m) != 0 { return 1 }
	for i in 0 ..< 100 {
		m[i] = i
	}
	c := get_cap(m)
	if c < 100 { return 2 }
	if c & (c - 1) != 0 { return 3 }
	if get_cap(m) != c { return 4 }
	return 42
}`,
	},
	{
		// A map index in a multi-assignment target has no address until the
		// key exists: a missing key is inserted with a zero value first and
		// looked up again, the direct emitter's rule. (The official compiler
		// rejects the form; odinc's direct backend implements it, so SSA must
		// match it instead of storing through a nil address.)
		"map_multi_assign_insert",
		`package main
two :: #force_no_inline proc(m: map[int]int) -> int {
	a, b := 10, 20
	m[1], m[2] = a, b
	return m[1] + m[2]
}
swap_two :: #force_no_inline proc(m: map[int]int) -> int {
	m[1], m[2] = m[2], m[1]
	return m[1] * 100 + m[2]
}
main :: proc() -> int {
	m: map[int]int
	if two(m) != 30 { return 1 }
	m[1] = 3
	m[2] = 4
	if swap_two(m) != 403 { return 2 }
	return 42
}`,
	},
	{
		// &m[k] as a plain value: the cell address word joins a ^elem phi
		// (found -> address, missing -> nil). The verifier-emission twin is
		// test_map_index_addr_ssa_verify.
		"map_index_addr",
		`package main
get_ptr :: #force_no_inline proc(m: map[int]int, k: int) -> ^int {
	return &m[k]
}
main :: proc() -> int {
	m: map[int]int
	m[3] = 30
	p := get_ptr(m, 3)
	if p == nil || p^ != 30 { return 1 }
	p^ = 31
	if m[3] != 31 { return 2 }
	if get_ptr(m, 5) != nil { return 3 }
	if 4 not_in m { return 4 }
	return 42
}`,
	},
	{
		// &m[k] for a missing key is nil (address-of does not insert);
		// append and clear through it, or through a nil ^[dynamic]T, are
		// no-ops reporting 0 appended, matching the runtime procedures'
		// nil checks. Once the key exists the same forms work normally.
		"map_append_missing",
		`package main
append_missing :: #force_no_inline proc(m: map[int][dynamic]int) -> int {
	n, err := append(&m[42], 1)
	if n != 0 || err != nil { return 1 }
	if append(&m[42], 1, 2) != 0 { return 2 }
	if append(&m[42], ..[]int{3}) != 0 { return 3 }
	if len(m) != 0 { return 4 }
	clear(&m[42])
	if len(m) != 0 { return 5 }
	m[42] = {}
	append(&m[42], 7)
	if len(m[42]) != 1 || m[42][0] != 7 { return 6 }
	clear(&m[42])
	if len(m[42]) != 0 { return 7 }
	return 0
}
append_nil :: #force_no_inline proc(p: ^[dynamic]int) -> int {
	if append(p, 1) != 0 { return 1 }
	clear(p)
	return 0
}
main :: proc() -> int {
	m: map[int][dynamic]int
	if append_missing(m) != 0 { return 1 }
	if append_nil(nil) != 0 { return 2 }
	return 42
}`,
	},
	{
		// Static type_info_of: a MIR fixup patched like a procedure address.
		"type_info_of",
		`package main
import "base:runtime"
info_size :: #force_no_inline proc(ti: ^runtime.Type_Info) -> int {
	return ti.size
}
info_align :: #force_no_inline proc(ti: ^runtime.Type_Info) -> int {
	return ti.align
}
main :: proc() -> int {
	if info_size((^runtime.Type_Info)(type_info_of(int))) != 8 { return 1 }
	if info_size((^runtime.Type_Info)(type_info_of([4]u8))) != 4 { return 2 }
	if info_align((^runtime.Type_Info)(type_info_of(f64))) != 8 { return 3 }
	if info_align((^runtime.Type_Info)(type_info_of(u8))) != 1 { return 4 }
	return 42
}`,
	},
	{
		// bool <-> integer conversions and nil comparison of map/dynamic
		// headers.
		"bool_conversions_map_nil",
		`package main
is_empty :: #force_no_inline proc(m: map[int]int) -> bool {
	return m == nil
}
b2i :: #force_no_inline proc(b: bool) -> int {
	return int(b)
}
i2b :: #force_no_inline proc(x: int) -> bool {
	return bool(x)
}
main :: proc() -> int {
	m: map[int]int
	if !is_empty(m) { return 1 }
	m[1] = 2
	if is_empty(m) { return 2 }
	if b2i(true) != 1 { return 3 }
	if b2i(false) != 0 { return 4 }
	if !i2b(3) { return 5 }
	if i2b(0) { return 6 }
	return 42
}`,
	},
	{
		// The idx/ok pair of a map index. The ok slot is lowered from a
		// second lookup whose codegen is wrong when the map is not local
		// (see the SSA status doc), so the procedure falls back; this locks
		// the fallback's correctness.
		"map_index_pair",
		`package main
plain_len :: #force_no_inline proc(m: map[string]int) -> int {
	return len(m)
}
pair :: #force_no_inline proc(m: map[string]int, name: string) -> int {
	idx, ok := m[name]
	if ok { return 100 + idx }
	return 200
}
main :: proc() -> int {
	m: map[string]int
	m["main"] = 0
	if plain_len(m) != 1 { return 3 }
	if pair(m, "main") != 100 { return 1 }
	if pair(m, "nope") != 200 { return 2 }
	return 42
}`,
	},
	{
		// Map iteration: the walk visits hash slots in table order, skips
		// empty slots and deleted (tombstoned) entries, and binds key/value
		// by copy or by reference. The order-dependent fold pins that the
		// SSA walk visits exactly the direct emitter's sequence.
		"for_map_iteration",
		`package main
fold :: #force_no_inline proc(m: map[int]int) -> (int, int, int) {
	sum := 0
	order := 0
	n := 0
	for k, v in m {
		sum += k * 1000 + v
		order = order * 131 + k * 7 + v
		n += 1
	}
	return sum, order, n
}
scale :: #force_no_inline proc(m: map[int]int) {
	for _, &v in m {
		v = v * 3
	}
}
count :: #force_no_inline proc(m: map[int]int) -> int {
	n := 0
	for _ in m {
		n += 1
	}
	return n
}
main :: proc() -> int {
	m: map[int]int
	if count(m) != 0 { return 1 }
	for i in 0 ..< 20 {
		m[i] = i * 2
	}
	_, _ = delete_key(&m, 3)
	_, _ = delete_key(&m, 7)
	sum, order, n := fold(m)
	if n != 18 { return 2 }
	if sum != 180000 + 360 { return 3 }
	if order == 0 { return 4 }
	if count(m) != 18 { return 5 }
	scale(m)
	sum2, _, _ := fold(m)
	if sum2 != 180000 + 1080 { return 6 }
	return 0
}`,
	},
	{
		// String iteration decodes UTF-8 runes and yields the byte index;
		// malformed sequences yield U+FFFD and always advance one byte.
		"for_string_iteration",
		`package main
scan :: #force_no_inline proc(s: string) -> (int, int, int) {
	sum := 0
	count := 0
	last := 0
	for c, i in s {
		sum += int(c) + i * 1000
		count += 1
		last = i
	}
	return sum, count, last
}
main :: proc() -> int {
	sum, n, last := scan("abc")
	if n != 3 { return 1 }
	if sum != int('a') + int('b') + int('c') + (0 + 1 + 2) * 1000 { return 2 }
	if last != 2 { return 3 }
	// "h<euro>llo": h(0), the 3-byte rune(1), l(4), l(5), o(6).
	sum2, n2, last2 := scan("hâ¬llo")
	if n2 != 5 { return 4 }
	if last2 != 6 { return 5 }
	if sum2 != int('h') + 0x20AC + int('l') * 2 + int('o') + (0 + 1 + 4 + 5 + 6) * 1000 { return 6 }
	// An invalid leading byte is one U+FFFD.
	sum3, n3, last3 := scan("ÿA")
	if n3 != 2 { return 7 }
	if last3 != 1 { return 8 }
	if sum3 != 0xFFFD + int('A') + 1000 { return 9 }
	return 0
}`,
	},
	{
		// make of a map: a zeroed Raw_Map header carrying the context (or
		// explicit) allocator; entries go through the same runtime helpers.
		"make_map",
		`package main
build :: #force_no_inline proc(n: int) -> (int, int, int) {
	m := make(map[int]int)
	for i in 0 ..< n {
		m[i] = i + 1
	}
	m[100] = 500
	v := m[100]
	missing := m[101]
	_, ok := m[3]
	_, _ = delete_key(&m, 3)
	_, gone := m[3]
	return len(m), v + missing, (1 if ok else 0) + (1 if gone else 0)
}
explicit :: #force_no_inline proc() -> int {
	m := make(map[string]int, context.allocator)
	m["x"] = 7
	return m["x"] + len(m)
}
main :: proc() -> int {
	n, v, flags := build(5)
	if n != 5 { return 1 }
	if v != 500 { return 2 }
	if flags != 1 { return 3 }
	if explicit() != 8 { return 4 }
	return 0
}`,
	},
	{
		// real/imag of complex values: pair words for complex128, the packed
		// f32 halves for complex64.
		"complex_components",
		`package main
real128 :: #force_no_inline proc(c: complex128) -> f64 { return real(c) }
imag128 :: #force_no_inline proc(c: complex128) -> f64 { return imag(c) }
real64 :: #force_no_inline proc(c: complex64) -> f32 { return real(c) }
imag64 :: #force_no_inline proc(c: complex64) -> f32 { return imag(c) }
main :: proc() -> int {
	c128 := complex128(1.5 + 2.5i)
	if real128(c128) != 1.5 { return 1 }
	if imag128(c128) != 2.5 { return 2 }
	c64 := complex64(1.5 + 2.5i)
	if real64(c64) != 1.5 { return 3 }
	if imag64(c64) != 2.5 { return 4 }
	return 42
}`,
	},
	{
		"assert_panic",
		`package main
check :: #force_no_inline proc(x: int) -> int {
	assert(x > 0, "must be positive")
	return x * 2
}
main :: proc() -> int {
	if check(2) != 4 { return 1 }
	check(-1)
	return 0
}`,
	},
	{
		// Shifts by a count at or above the operand width are defined (zero,
		// or the sign fill for an arithmetic right shift), both at runtime and
		// in the constant folder.
		"shift_wide_count",
		`package main
sh :: #force_no_inline proc(a: u8, n: u64) -> u8 { return a << n }
shr :: #force_no_inline proc(a: i8, n: u64) -> i8 { return a >> n }
main :: proc() -> int {
	n := u64(256)
	if sh(1, n) != 0 { return 1 }
	if shr(-128, n) != -1 { return 2 }
	if sh(0x80, 64) != 0 { return 3 }
	m := u64(7)
	if sh(1, m) != 0x80 { return 4 }
	if shr(-128, m) != -1 { return 5 }
	return 42
}`,
	},
	{
		// Bit field members: extraction with width sign extension, and
		// read-modify-write insertion that preserves neighbouring fields.
		"bit_field_members",
		`package main
BF :: bit_field u32 { a: u32 | 3, b: i32 | 5, c: u8 | 4 }
main :: proc() -> int {
	s := BF{a = 5, b = 9, c = 3}
	if s.a != 5 || s.b != 9 || s.c != 3 { return 1 }
	s.c = 15
	if s.a != 5 || s.b != 9 { return 2 }
	s.b = -3
	if s.a != 5 || s.c != 15 { return 3 }
	s.c += 1
	if s.c != 0 { return 4 }
	if s.b != -3 { return 5 }
	return 42
}`,
	},
	{
		// cstring compares by content: nil first, then bytes until NUL.
		"cstring_compare",
		`package main
main :: proc() -> int {
	a: [4]byte = {'a', 'b', 0, 0}
	b: [4]byte = {'a', 'c', 0, 0}
	x := cstring(raw_data(a[:]))
	y := cstring(raw_data(b[:]))
	if x == y { return 1 }
	if !(x < y) { return 2 }
	if x > y { return 3 }
	c: [4]byte = {'a', 'b', 0, 0}
	z := cstring(raw_data(c[:]))
	if x != z { return 4 }
	n: cstring = nil
	if !(n < x) { return 5 }
	if n != nil { return 6 }
	return 42
}`,
	},
	{
		// A procedure that falls off the end still runs its pending defers.
		"defer_fall_off_end",
		`package main
zero :: proc(p: ^[2]u64) { p^ = {} }
f :: proc(p: ^[2]u64) {
	defer(zero(p))
	p[0] = 7
}
main :: proc() -> int {
	x: [2]u64
	f(&x)
	if x[0] != 0 { return 1 }
	return 42
}`,
	},
	{
		// The loop condition of a call iterator is a b32 (integer-backed
		// boolean): `!cond` must be logical, not a bitwise complement.
		"for_in_call_b32",
		`package main
count: int
f :: proc() -> (int, b32) {
	count += 1
	if count > 3 { return 0, false }
	return 10, true
}
main :: proc() -> int {
	sum := 0
	for x in f() {
		sum += x
	}
	if sum != 30 { return 1 }
	return 42
}`,
	},
	{
		// By-value aggregate arguments across the selector's copy shapes
		// (no size cap since M8.135): A32 (256 B, word temps before),
		// A33/A64 (rep movsb before), B300 (300 B: Vec128 unroll with a
		// 12-byte tail) and S513 (513 B: rep movsb with a 1-byte tail).
		// The callee mutates its copy, so the caller's checks prove
		// pass-by-value; the register arguments between the copies prove
		// the staging survives the copy scratch. B300 also goes through a
		// procedure value (indirect call).
		"large_agg_call",
		`package main
A32 :: struct { v: [32]int }
A33 :: struct { v: [33]int }
A64 :: struct { v: [64]int }
B300 :: [300]u8
S513 :: struct { v: [513]u8 }
sum32 :: #force_no_inline proc(a: A32) -> int {
	s := 0
	for x in a.v { s += x }
	aa := a
	aa.v[0] = 1000
	return s
}
sum33 :: #force_no_inline proc(a: A33) -> int {
	s := 0
	for x in a.v { s += x }
	aa := a
	aa.v[0] = 1000
	return s
}
sum64 :: #force_no_inline proc(a: A64, k: int) -> int {
	s := 0
	for x in a.v { s += x }
	aa := a
	aa.v[1] = 2000
	return s + k
}
mix :: #force_no_inline proc(x: int, a: A33, y: int) -> int {
	s := 0
	for q in a.v { s += q }
	return x * 1000 + s + y * 100000
}
sum300 :: #force_no_inline proc(a: B300) -> int {
	s := 0
	for x, i in a { s += int(x) * (i % 7 + 1) }
	return s
}
sum513 :: #force_no_inline proc(a: S513, k: int) -> int {
	s := 0
	for x in a.v { s += int(x) }
	return s + k
}
main :: proc() -> int {
	a: A32
	for i in 0 ..< 32 { a.v[i] = i + 1 }
	if sum32(a) != 528 { return 1 }
	if a.v[0] != 1 { return 2 }
	b: A33
	for i in 0 ..< 33 { b.v[i] = i + 1 }
	if sum33(b) != 561 { return 3 }
	if b.v[0] != 1 { return 4 }
	c: A64
	for i in 0 ..< 64 { c.v[i] = i + 1 }
	if sum64(c, 7) != 2087 { return 5 }
	if c.v[1] != 2 { return 6 }
	if mix(3, b, 5) != 503561 { return 7 }
	d: B300
	for i in 0 ..< 300 { d[i] = u8(i % 251) }
	exp300 := 0
	for i in 0 ..< 300 { exp300 += int(u8(i % 251)) * (i % 7 + 1) }
	if sum300(d) != exp300 { return 8 }
	pv := sum300
	if pv(d) != exp300 { return 9 }
	e: S513
	for i in 0 ..< 513 { e.v[i] = u8(i % 241) }
	exp513 := 0
	for i in 0 ..< 513 { exp513 += int(u8(i % 241)) }
	if sum513(e, 5) != exp513 + 5 { return 10 }
	if d[299] != u8(299 % 251) || e.v[512] != u8(512 % 241) { return 11 }
	return 42
}`,
	},
	{
		// A multi-result call with an optional trailing result used as a
		// single value: the first result is kept, the rest discarded, in a
		// declaration, an assignment and an argument position.
		"single_optional_call",
		`package main
opt :: #force_no_inline proc(x: int) -> (int, bool) #optional_ok {
	return x * 3, x > 100
}
twice :: #force_no_inline proc(x: int) -> int {
	return x * 2
}
main :: proc() -> int {
	a := opt(5)
	if a != 15 { return 1 }
	b: int
	b = opt(7)
	if b != 21 { return 2 }
	if twice(opt(2)) != 12 { return 3 }
	return 42
}`,
	},
	{
		// One-word bit sets load and store as their storage integer, masked
		// to the set's declared range on every load.
		"bitset_load_store",
		`package main
Flags :: bit_set[0 ..< 5; u8]
S :: struct { f: Flags, n: int }
main :: proc() -> int {
	s: S
	s.f = {1, 3}
	if s.f != {1, 3} { return 1 }
	if 2 in s.f { return 2 }
	if !(3 in s.f) { return 3 }
	s.f += {2}
	if 2 not_in s.f { return 4 }
	if s.f != {1, 2, 3} { return 5 }
	return 42
}`,
	},
	{
		// 2-word multiply: the low 128 bits of the product, signed inputs
		// included (two's complement makes the low half signedness-free).
		"pair_mul",
		`package main
mul :: #force_no_inline proc(a, b: i128) -> i128 { return a * b }
main :: proc() -> int {
	if mul(3, 5) != 15 { return 1 }
	a := i128(123456789012345678)
	if mul(a, 7) != a * 7 { return 2 }
	if mul(-5, 7) != -35 { return 3 }
	big := i128(1) << 70
	if mul(big, 1 << 50) != i128(1) << 120 { return 4 }
	if mul(1 << 40, 1 << 40) != i128(1) << 80 { return 5 }
	return 42
}`,
	},
	{
		// A multi-result call in tail position of a one-result procedure:
		// the return keeps the first result of clone's hidden buffer.
		"single_optional_return",
		`package main
import "core:strings"
f :: #force_no_inline proc(s: string) -> string { return strings.clone(s) }
main :: proc() -> int {
	x := f("hi")
	defer delete(x)
	if x != "hi" { return 1 }
	y := strings.clone("yo")
	defer delete(y)
	if y != "yo" { return 2 }
	return 42
}`,
	},
	{
		// Explicit allocator arguments: make/new/free/delete use the given
		// allocator (including one reached through a `using` field at a
		// non-zero offset) instead of the context's.
		"explicit_allocator",
		`package main
Wrap :: struct { pad: int, using alloc: Allocator }
main :: proc() -> int {
	my_alloc := context.allocator
	s := make([]int, 4, my_alloc)
	if len(s) != 4 { return 1 }
	s[0] = 7
	d := make([dynamic]int, 0, 8, my_alloc)
	append(&d, 5)
	if d[0] != 5 { return 2 }
	p := new(int, my_alloc)
	p^ = 9
	if p^ != 9 { return 3 }
	free(p, my_alloc)
	w := Wrap{pad = 3, alloc = my_alloc}
	q := make([]int, 2, w)
	if len(q) != 2 { return 4 }
	delete(q, w)
	delete(s, my_alloc)
	delete(d)
	return 42
}`,
	},
	{
		// Multi-result calls through a procedure value: the signature comes
		// from the procedure type, and a discarded call statement still
		// invokes the buffer ABI.
		"indirect_multi_return",
		`package main
pair :: #force_no_inline proc(x: int) -> (int, int) { return x, x * 2 }
main :: proc() -> int {
	f: proc(int) -> (int, int) = pair
	a, b := f(3)
	if a != 3 || b != 6 { return 1 }
	f2 := f
	c, d := f2(4)
	if c != 4 || d != 8 { return 2 }
	f(5)
	return 42
}`,
	},
	{
		// Spread multi-result calls whose results are 2-word pair values
		// (string, slice), plus a spread into a variadic pack: the extracts
		// share one materialized call, and the pair slots travel like any
		// other multi-result (M8.157). PAIR only: the interpreter does not
		// execute the variadic-pack spread.
		"multi_result_spread_pair",
		`package main
calls: int
backing := [2]int{40, 1}
pair_str :: #force_no_inline proc() -> (string, int) { calls += 1; return "hello", 37 }
pair_slice :: #force_no_inline proc() -> ([]int, int) { calls += 1; return backing[:], 1 }
use_str :: #force_no_inline proc(s: string, n: int) -> int { return len(s) + n }
use_slice :: #force_no_inline proc(s: []int, n: int) -> int { return s[0] + s[1] + n }
pair_int :: #force_no_inline proc(x: int) -> (int, int) { calls += 1; return x + 1, x + 2 }
sum_pack :: #force_no_inline proc(xs: ..int) -> int { r := 0; for v in xs { r += v }; return r }
probe :: #force_no_inline proc() -> int {
	if use_str(pair_str()) != 42 { return 1 }
	if calls != 1 { return 2 }
	if use_slice(pair_slice()) != 42 { return 3 }
	if calls != 2 { return 4 }
	if sum_pack(pair_int(41)) != 85 { return 5 }
	if calls != 3 { return 6 }
	return 42
}
main :: proc() -> int {
	calls = 0
	return probe()
}`,
	},
	{
		// simd_deinterleave over the remaining lane kinds (M8.163): f16
		// (memory-class outputs), u64 (Vec128 outputs), bool lanes, a
		// distinct result type, and the single-target form odinc admits
		// (the direct emitter reads slot 0; the oracle rejects it).
		// PAIR only: compiled differential, direct emitter as reference.
		"simd_deinterleave_pair",
		`package main
import "base:intrinsics"
V2 :: distinct #simd[2]f32
probe :: #force_no_inline proc() -> int {
	vh := #simd[8]f16{0, 1, 2, 3, 4, 5, 6, 7}
	ha, hb := intrinsics.simd_deinterleave(vh, 2)
	if ha != (#simd[4]f16{0, 2, 4, 6}) { return 1 }
	if hb != (#simd[4]f16{1, 3, 5, 7}) { return 2 }
	vu := #simd[4]u64{100, 200, 300, 400}
	ua, ub := intrinsics.simd_deinterleave(vu, 2)
	if ua != (#simd[2]u64{100, 300}) { return 3 }
	if ub != (#simd[2]u64{200, 400}) { return 4 }
	vb := #simd[8]bool{true, false, true, false, true, false, true, false}
	ba, bb := intrinsics.simd_deinterleave(vb, 2)
	if ba != (#simd[4]bool{true, true, true, true}) { return 5 }
	if bb != (#simd[4]bool{false, false, false, false}) { return 6 }
	v4 := #simd[4]f32{10, 20, 30, 40}
	da: V2
	db: V2
	da, db = intrinsics.simd_deinterleave(v4, 2)
	if da != (V2{10, 30}) { return 7 }
	if db != (V2{20, 40}) { return 8 }
	single := intrinsics.simd_deinterleave(v4, 2)
	if single != (#simd[2]f32{10, 30}) { return 9 }
	v8 := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	q := (^#simd[4]f32)(&v8)
	r8: #simd[4]f32
	q^, r8 = intrinsics.simd_deinterleave(v8, 2)
	if r8 != (#simd[4]f32{2, 4, 6, 8}) { return 10 }
	if v8 != (#simd[8]f32{1, 3, 5, 7, 5, 6, 7, 8}) { return 11 }
	return 42
}
main :: proc() -> int {
	return probe()
}`,
	},
	{
		// Foreign (C) calls with scalar arguments and result: the callee has
		// no code in the module, so the call displacement and the procedure
		// address are external symbol references.
		"foreign_call",
		`package main
foreign import libc "system:c"
foreign libc {
	strlen :: proc(s: cstring) -> uint ---
	puts :: proc(s: cstring) -> i32 ---
	memchr :: proc(p: rawptr, c: int, n: int) -> rawptr ---
}
main :: proc() -> int {
	if strlen(cstring("hello")) != 5 { return 1 }
	if puts("hi") < 0 { return 2 }
	buf := [4]u8{'a', 'b', 'c', 'd'}
	p := memchr(&buf[0], 'c', 4)
	if p == nil { return 3 }
	if memchr(&buf[0], 'z', 4) != nil { return 4 }
	return 42
}`,
	},
	{
		// A foreign cstring result converted to string must retain both the
		// pointer and the NUL-scanned length, including the nil case.
		"foreign_cstring_to_string",
		`package main
foreign import libc "system:c"
foreign libc {
	setenv :: proc(name, value: cstring, overwrite: i32) -> i32 ---
	getenv :: proc(name: cstring) -> cstring ---
	unsetenv :: proc(name: cstring) -> i32 ---
}
main :: proc() -> int {
	name := "ODINC_SSA_CSTRING_TEST_7F3A"
	if setenv(name, "hello", 1) != 0 { return 1 }
	p := getenv(name)
	if p == nil { return 2 }
	s := string(p)
	if len(s) != 5 || s[0] != 'h' || s[4] != 'o' { return 3 }
	if unsetenv(name) != 0 { return 4 }
	missing := getenv(name)
	if missing != nil { return 5 }
	empty := string(missing)
	if len(empty) != 0 { return 6 }
	return 42
}`,
	},
	{
		// mem_copy / mem_move / mem_zero: forward copy, overlap-aware move
		// (backward when the destination is above the source) and zero fill.
		"mem_ops",
		`package main
main :: proc() -> int {
	a: [8]u8 = {1, 2, 3, 4, 5, 6, 7, 8}
	mem_move(&a[1], &a[0], 7)
	if a[1] != 1 || a[7] != 7 { return 1 }
	mem_move(&a[0], &a[2], 5)
	if a[0] != 2 || a[4] != 6 { return 2 }
	b: [8]u8
	mem_copy(&b[0], &a[0], 8)
	if b[3] != 5 { return 3 }
	mem_zero(&b[0], 8)
	if b[0] != 0 || b[7] != 0 { return 4 }
	return 42
}`,
	},
	{
		// Fixed-size aggregate copies at and above the selector's unrolled
		// caps (512 copy / 1024 zero): Vec128 blocks, GP-word and byte
		// tails, and the rep movsb/rep stosb paths above them. Sizes are
		// in the type, so each assignment lowers to one Blit/Mem_Zero.
		"blit_size_caps",
		`package main
chk :: #force_no_inline proc(src, dst: []u8) -> bool {
	if len(src) != len(dst) { return false }
	for i in 0 ..< len(src) {
		if src[i] != dst[i] { return false }
	}
	return true
}
fill :: #force_no_inline proc(dst: []u8) {
	for i in 0 ..< len(dst) { dst[i] = u8(i * 31 + 7) }
}
main :: proc() -> int {
	a7: [7]u8
	a8: [8]u8
	a17: [17]u8
	a24: [24]u8
	a25: [25]u8
	a512: [512]u8
	a513: [513]u8
	a520: [520]u8
	a1032: [1032]u8
	fill(a7[:])
	fill(a8[:])
	fill(a17[:])
	fill(a24[:])
	fill(a25[:])
	fill(a512[:])
	fill(a513[:])
	fill(a520[:])
	fill(a1032[:])
	b7 := a7
	b8 := a8
	b17 := a17
	b24 := a24
	b25 := a25
	b512 := a512
	b513 := a513
	b520 := a520
	b1032 := a1032
	if !chk(a7[:], b7[:]) { return 1 }
	if !chk(a8[:], b8[:]) { return 2 }
	if !chk(a17[:], b17[:]) { return 3 }
	if !chk(a24[:], b24[:]) { return 4 }
	if !chk(a25[:], b25[:]) { return 5 }
	if !chk(a512[:], b512[:]) { return 6 }
	if !chk(a513[:], b513[:]) { return 7 }
	if !chk(a520[:], b520[:]) { return 8 }
	if !chk(a1032[:], b1032[:]) { return 9 }
	z1024: [1024]u8
	z1025: [1025]u8
	z16: [16]u8
	z17: [17]u8
	for v in z1024 { if v != 0 { return 10 } }
	for v in z1025 { if v != 0 { return 11 } }
	for v in z16 { if v != 0 { return 12 } }
	for v in z17 { if v != 0 { return 13 } }
	z1025[1024] = 5
	if z1025[0] != 0 || z1025[1024] != 5 { return 14 }
	return 42
}`,
	},
	{
		// Runtime-size mem_copy/mem_zero (the dynamic rep ops): empty,
		// single-byte, odd and large counts, with a sentinel byte past
		// the count that must survive; backward mem_move still overlaps.
		"dyn_mem_sizes",
		`package main
import "core:strings"
work :: #force_no_inline proc(n: int) -> int {
	src: [8192]u8
	dst: [8192]u8
	for i in 0 ..< 8192 { src[i] = u8(i * 13 + 3) }
	for i in 0 ..< 8192 { dst[i] = 0xEE }
	mem_copy(&dst[0], &src[0], n)
	for i in 0 ..< n {
		if dst[i] != src[i] { return 100 + i % 50 }
	}
	if dst[n] != 0xEE { return 1 }
	mem_zero(&dst[0], n)
	for i in 0 ..< n {
		if dst[i] != 0 { return 2 }
	}
	if n < 8192 && dst[n] != 0xEE { return 3 }
	return 42
}
main :: proc() -> int {
	sizes := [18]int{0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 64, 100, 255, 256, 257, 512, 1000, 4097}
	for n in sizes {
		if work(n) != 42 { return n % 97 + 1 }
	}
	a: [16]u8 = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	mem_move(&a[3], &a[0], 13)
	if a[3] != 1 || a[15] != 13 || a[2] != 3 { return 90 }
	// Builder copies through the same dynamic append path.
	xb := strings.Builder{}
	for i in 0 ..< 300 { strings.write_string(&xb, "ab") }
	x := strings.to_string(xb)
	if len(x) != 600 || x[599] != 'b' || x[300] != 'a' { return 91 }
	return 42
}`,
	},
	{
		// Addressing a struct/array literal directly: the literal is
		// materialized and its temporary addressed (previously an
		// unsupported lvalue).
		"literal_lvalue",
		`package main
S :: struct { x: int, y: int }
get :: #force_no_inline proc(p: ^S) -> int { return p.x + p.y }
main :: proc() -> int {
	if get(&S{3, 4}) != 7 { return 1 }
	a := &[3]int{10, 20, 30}
	if a[1] != 20 { return 2 }
	b := &S{x = 5, y = 6}
	if b.y != 6 { return 3 }
	return 42
}`,
	},
	{
		// 2-word shifts by a runtime count: copy at 0, cross-shift below 64,
		// other-word shift 64..127, zero/sign fill at 128 and above.
		"pair_shifts",
		`package main
shl :: #force_no_inline proc(a: u128, n: int) -> u128 { return a << uint(n) }
shr :: #force_no_inline proc(a: u128, n: int) -> u128 { return a >> uint(n) }
sar :: #force_no_inline proc(a: i128, n: int) -> i128 { return a >> uint(n) }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	if shl(x, 0) != x { return 1 }
	if shl(x, 4) != 0x23456789abcdef0f_edcba98765432100 { return 2 }
	if shl(x, 64) != 0xfedcba9876543210_0000000000000000 { return 3 }
	if shl(x, 68) != 0xedcba98765432100_0000000000000000 { return 4 }
	if shl(x, 128) != 0 { return 5 }
	if shl(x, 130) != 0 { return 6 }
	if shr(x, 0) != x { return 7 }
	if shr(x, 4) != 0x0123456789abcdef_0fedcba987654321 { return 8 }
	if shr(x, 64) != 0x123456789abcdef0 { return 9 }
	if shr(x, 68) != 0x0123456789abcdef { return 10 }
	if shr(x, 130) != 0 { return 11 }
	y := i128(-0x1000000000000000)
	if sar(y, 20) != -0x10000000000 { return 12 }
	if sar(y, 64) != -1 { return 13 }
	if sar(y, 100) != -1 { return 14 }
	if sar(y, 200) != -1 { return 15 }
	if sar(i128(x), 4) != 0x0123456789abcdef_0fedcba987654321 { return 16 }
	return 42
}`,
	},
	{
		// 128-bit shifts by a 2-word (u128) count, binary and compound forms:
		// counts at or above 128 (a nonzero high word, or a low word >= 128)
		// saturate to zero or the sign fill; small low words under a zero high
		// word shift normally. SSA must match the direct emitter (and the
		// oracle) on every boundary count.
		"pair_shift_wide_count",
		`package main
shl_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { return a << n }
shr_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { return a >> n }
shl_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { return a << n }
shr_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { return a >> n }
shla_u :: #force_no_inline proc(a: u128, n: u128) -> u128 { x := a; x <<= n; return x }
shra_i :: #force_no_inline proc(a: i128, n: u128) -> i128 { x := a; x >>= n; return x }
shl_us :: #force_no_inline proc(a: u128, n: i128) -> u128 { return a << transmute(u128)n }
shr_is :: #force_no_inline proc(a: i128, n: i128) -> i128 { return a >> transmute(u128)n }
main :: proc() -> int {
	x := u128(0x123456789abcdef0_fedcba9876543210)
	y: i128 = -0x1000000000000000_0000000000000001
	w: u128 = (u128(1) << 64) | 5
	w64: u128 = u128(1) << 64
	w63: u128 = (u128(1) << 64) | 63
	w128: u128 = (u128(1) << 64) | 128
	if shl_u(x, 0) != x { return 1 }
	if shr_u(x, 0) != x { return 2 }
	if shl_u(x, 63) != 0x7f6e5d4c3b2a1908_0000000000000000 { return 3 }
	if shr_u(x, 63) != 0x2468acf13579bde1 { return 4 }
	if shl_u(x, 64) != 0xfedcba9876543210_0000000000000000 { return 5 }
	if shr_u(x, 64) != 0x123456789abcdef0 { return 6 }
	if shl_u(x, 127) != 0 { return 7 }
	if shr_u(x, 127) != 0 { return 8 }
	if shl_u(x, 128) != 0 { return 9 }
	if shr_u(x, 200) != 0 { return 10 }
	if shl_u(x, w) != 0 { return 11 }
	if shr_u(x, w) != 0 { return 12 }
	if shl_u(x, w64) != 0 { return 13 }
	if shr_u(x, w63) != 0 { return 14 }
	if shl_u(x, w128) != 0 { return 15 }
	if shl_u(x, 5) != 0x468acf13579bde1f_db97530eca864200 { return 16 }
	if shr_u(x, 4) != 0x0123456789abcdef_0fedcba987654321 { return 17 }
	if shr_i(y, 0) != y { return 18 }
	if shr_i(y, 127) != -1 { return 19 }
	if shr_i(y, 128) != -1 { return 20 }
	if shr_i(y, 200) != -1 { return 21 }
	if shr_i(y, w) != -1 { return 22 }
	if shr_i(y, w64) != -1 { return 23 }
	if shl_i(y, 128) != 0 { return 24 }
	if shl_i(y, w) != 0 { return 25 }
	if transmute(u128)shl_i(y, 63) != 0xffffffffffffffff_8000000000000000 { return 26 }
	if transmute(u128)shr_i(y, 63) != 0xffffffffffffffff_dfffffffffffffff { return 27 }
	if transmute(u128)shl_i(y, 64) != 0xffffffffffffffff_0000000000000000 { return 28 }
	if shla_u(x, w) != 0 { return 29 }
	if shla_u(x, 5) != 0x468acf13579bde1f_db97530eca864200 { return 30 }
	if shra_i(y, w) != -1 { return 31 }
	if shra_i(y, w64) != -1 { return 32 }
	if shla_u(x, 0) != x { return 33 }
	if shra_i(y, 0) != y { return 34 }
	negc: i128 = -2
	neghi: i128 = -(i128(1) << 64) + 5
	if shl_us(x, negc) != 0 { return 35 }
	if shr_is(y, negc) != -1 { return 36 }
	if shl_us(x, neghi) != 0 { return 37 }
	if shr_is(y, neghi) != -1 { return 38 }
	if shl_us(x, 5) != 0x468acf13579bde1f_db97530eca864200 { return 39 }
	return 42
}`,
	},
	{
		// type_info_of of a runtime type id indexes the generated type table.
		"dynamic_type_info",
		`package main
import "base:runtime"
look :: #force_no_inline proc(id: typeid) -> ^runtime.Type_Info {
	return type_info_of(id)
}
main :: proc() -> int {
	ti := look(typeid(int))
	if ti == nil { return 1 }
	if ti.size != size_of(int) { return 2 }
	tf := look(typeid(f32))
	if tf == nil { return 3 }
	if tf.size != size_of(f32) { return 4 }
	return 42
}`,
	},
	{
		// Runtime type reflection on a dynamic type id: the base/core
		// unwraps walk the generated type-info table (a multi-level Named
		// chain for the base, Named + Enum for the core), typeid_base/
		// typeid_core go through the base:runtime helpers, a variant switch
		// reads the unwrapped Type_Info, and type switches/assertions read
		// any values back from memory (array elements).
		"dynamic_type_info_base",
		`package main
import "base:runtime"
Named :: distinct int
Named2 :: distinct Named
Color :: enum { Red, Green, Blue }
DistColor :: distinct Color
S :: struct { a: int, b: f32 }
base_of :: #force_no_inline proc(id: typeid) -> typeid {
	return runtime.type_info_base(type_info_of(id)).id
}
core_of :: #force_no_inline proc(id: typeid) -> typeid {
	return runtime.type_info_core(type_info_of(id)).id
}
loose_base :: #force_no_inline proc(id: typeid) -> typeid {
	return type_info_base(id).id
}
variant_kind :: #force_no_inline proc(id: typeid) -> int {
	#partial switch v in type_info_base(id).variant {
	case ^runtime.Type_Info_Integer:
		return 1
	case ^runtime.Type_Info_Enum:
		return 2
	case ^runtime.Type_Info_Struct:
		return 3
	}
	return 0
}
any_kind :: #force_no_inline proc(a: any) -> int {
	switch v in a {
	case int:
		return 1
	case Named:
		return 2
	case S:
		return 3 + v.a
	case string:
		return 4
	case:
		return 0
	}
}
main :: proc() -> int {
	if base_of(typeid_of(Named2)) != typeid_of(int) { return 1 }
	if core_of(typeid_of(DistColor)) != typeid_of(int) { return 2 }
	if loose_base(typeid_of(Named2)) != typeid_of(int) { return 3 }
	if runtime.typeid_base(typeid_of(Named2)) != typeid_of(int) { return 4 }
	if runtime.typeid_core(typeid_of(DistColor)) != typeid_of(int) { return 5 }
	if variant_kind(typeid_of(int)) != 1 { return 6 }
	if variant_kind(typeid_of(Color)) != 2 { return 7 }
	if variant_kind(typeid_of(S)) != 3 { return 8 }
	xs := [4]any{int(1), Named(2), S{3, 4}, "x"}
	if any_kind(xs[0]) != 1 { return 9 }
	if any_kind(xs[1]) != 2 { return 10 }
	if any_kind(xs[2]) != 6 { return 11 }
	if any_kind(xs[3]) != 4 { return 12 }
	if v, ok := xs[2].(S); !ok || v.a != 3 || v.b != 4 { return 13 }
	if _, ok := xs[1].(int); ok { return 14 }
	if runtime.type_info_base(type_info_of(xs[1].id)).id != typeid_of(int) { return 15 }
	return 42
}`,
	},
	{
		// Negating a float pair (complex128) negates both components.
		"pair_float_neg",
		`package main
neg :: #force_no_inline proc(z: complex128) -> complex128 { return -z }
main :: proc() -> int {
	z := complex128(-5.5 + 6.25i)
	w := neg(z)
	if real(w) != 5.5 { return 1 }
	if imag(w) != -6.25 { return 2 }
	return 42
}`,
	},
	{
		// Short-circuit compound assignment: the right side runs only when
		// the old value does not decide the result.
		"lor_compound",
		`package main
count: int
tick :: proc(b: bool) -> bool { count += 1; return b }
main :: proc() -> int {
	x := true
	x ||= tick(false)
	if count != 0 { return 1 }
	if !x { return 2 }
	y := false
	y ||= tick(true)
	if count != 1 { return 3 }
	if !y { return 4 }
	z := true
	z &&= tick(false)
	if count != 2 { return 5 }
	if z { return 6 }
	w := false
	w &&= tick(true)
	if count != 2 { return 7 }
	if w { return 8 }
	return 42
}`,
	},
	{
		// 2-word byte swap: each word reversed and the words exchanged.
		"pair_byte_swap",
		`package main
swap :: #force_no_inline proc(x: u128) -> u128 { return byte_swap(x) }
main :: proc() -> int {
	if swap(0x1122334455667788_99aabbccddeeff00) != 0x00ffeeddccbbaa99_8877665544332211 { return 1 }
	if byte_swap(u128(0x00000000000000FF_0000000000000000)) != 0x0000000000000000_FF00000000000000 { return 2 }
	return 42
}`,
	},
	{
		// Map literals: three entries inserted by the set helper, the empty
		// literal (a zeroed header carrying the context allocator), lookups
		// after the literal, and a string-keyed literal walked by For_Map.
		"map_literal",
		`#+feature dynamic-literals
package main
literal3 :: #force_no_inline proc() -> int {
	m := map[int]int{1 = 10, 2 = 20, 3 = 30}
	if len(m) != 3 { return 1 }
	if m[1] != 10 { return 2 }
	if m[2] != 20 { return 3 }
	if m[3] != 30 { return 4 }
	if m[4] != 0 { return 5 }
	return 42
}
empty_lit :: #force_no_inline proc() -> int {
	m := map[int]int{}
	if len(m) != 0 { return 1 }
	m[7] = 70
	if m[7] != 70 { return 2 }
	if len(m) != 1 { return 3 }
	return 42
}
lookup_after :: #force_no_inline proc() -> int {
	m := map[string]int{"a" = 1, "bb" = 2, "ccc" = 3}
	if m["bb"] != 2 { return 1 }
	total := 0
	for k, v in m { total += len(k) + v }
	if total != 12 { return 2 }
	return 42
}
main :: proc() -> int {
	if r := literal3(); r != 42 { return r }
	if r := empty_lit(); r != 42 { return 100 + r }
	if r := lookup_after(); r != 42 { return 200 + r }
	return 42
}`,
	},
	{
		// Dynamic array literals: a header made with exact capacity, then one
		// element append each; len, indexing and a later append (which grows)
		// read the same header. Aggregate and string elements stage as
		// memory objects and pairs. The context mention keeps the runtime
		// Context type in the program: without it the allocator lookup is
		// unavailable and make falls back (a pre-existing limitation).
		"dynamic_literal",
		`#+feature dynamic-literals
package main
P :: struct { x, y: int }
dyn_elems :: #force_no_inline proc() -> int {
	_ = context.allocator
	d := [dynamic]int{4, 5, 6}
	if len(d) != 3 { return 1 }
	if d[0] != 4 || d[1] != 5 || d[2] != 6 { return 2 }
	append(&d, 7)
	if len(d) != 4 { return 3 }
	if d[3] != 7 { return 4 }
	return 42
}
dyn_aggs :: #force_no_inline proc() -> int {
	_ = context.allocator
	ps := [dynamic]P{{1, 2}, {3, 4}}
	if len(ps) != 2 { return 1 }
	if ps[0].x != 1 || ps[0].y != 2 { return 2 }
	if ps[1].x != 3 || ps[1].y != 4 { return 3 }
	s := [dynamic]string{"x", "yz"}
	if len(s) != 2 || len(s[0]) != 1 || len(s[1]) != 2 { return 4 }
	return 42
}
main :: proc() -> int {
	if r := dyn_elems(); r != 42 { return r }
	if r := dyn_aggs(); r != 42 { return 100 + r }
	return 42
}`,
	},
	{
		// Foreign (C) variadic calls: the variadic tail is flat, promoted
		// (f32 -> f64) and classified by the C ABI with AL holding the SSE
		// register count. snprintf's exact output pins the promotions down;
		// the nine-int line spills arguments to the stack.
		"foreign_variadic",
		`package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, args: ..any) -> i32 ---
}
main :: proc() -> int {
	buf: [128]u8
	n := snprintf(&buf[0], 128, "%d %u %ld %s %c %.2f", 42, u32(7), i64(-3), cstring("hi"), 120, f32(2.5))
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 -3 hi x 2.50" { return 2 }
	m := snprintf(&buf[0], 128, "%d %d %d %d %d %d %d %d %d", 1, 2, 3, 4, 5, 6, 7, 8, 9)
	if m < 0 { return 3 }
	if string(buf[:m]) != "1 2 3 4 5 6 7 8 9" { return 4 }
	return 42
}`,
	},
	{
		// Foreign (C) variadic calls through a procedure value: the tail is
		// still flat and promoted, and AL is set for the indirect call too.
		// The exact output pins the promotions down; the nine-int line spills
		// arguments to the stack.
		"foreign_variadic_indirect",
		`package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
}
invoke :: proc(f: $F, buf: [^]u8) -> i32 {
	return f(buf, 128, "%d %u %s %.1f", 42, u32(7), cstring("hi"), f32(2.5))
}
invoke_ints :: proc(f: $F, buf: [^]u8) -> i32 {
	return f(buf, 128, "%d %d %d %d %d %d %d %d %d", 1, 2, 3, 4, 5, 6, 7, 8, 9)
}
main :: proc() -> int {
	buf: [128]u8
	n := invoke(snprintf, &buf[0])
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 hi 2.5" { return 2 }
	m := invoke_ints(snprintf, &buf[0])
	if m < 0 { return 3 }
	if string(buf[:m]) != "1 2 3 4 5 6 7 8 9" { return 4 }
	return 42
}`,
	},
	{
		// A direct-emitted procedure which appends to an #soa[dynamic] array
		// must preserve the callee-saved registers it borrows: the SSA
		// backend keeps long-lived values (here the loop counter) in R12
		// across calls, and the SOA scatter index used R12 without saving it,
		// so the caller's loop ran away. The global call guard turns a
		// reintroduced corruption into a bounded, clean failure (99) instead
		// of an unbounded allocation loop.
		"soa_range_callee_saved",
		`package main

V :: struct {
	x: int,
	y: int,
}

S :: struct {
	#soa_split pos: [2]int,
	w: int,
}

g_calls: int

soa_collect :: proc() -> int {
	h: #soa[dynamic]V
	append(&h, V{1, 2}, V{3, 4}, V{5, 6})
	more: #soa[dynamic]V
	append(&more, V{7, 8}, V{9, 10})
	append(&h, ..more[:])
	sum := 0
	for &v in h {
		sum += v.x
	}
	delete(more)
	delete(h)
	s: #soa[dynamic]S
	append(&s, S{pos = {1, 2}, w = 3}, S{pos = {4, 5}, w = 6})
	for &e in s {
		e.w += e.pos.x
	}
	split_sum := s[0].w + s[1].w
	delete(s)
	return sum + split_sum
}

main :: proc() -> int {
	total := 0
	for i in 0..<64 {
		g_calls += 1
		if g_calls > 1000 {
			return 99
		}
		total += soa_collect()
	}
	if total != 39 * 64 { return 1 }
	return 42
}`,
	},
	{
		// Foreign (C ABI) aggregate results: libc div/ldiv/lldiv return a
		// struct by value (div_t is one integer eightbyte in RAX, ldiv_t and
		// lldiv_t are two in RAX:RDX), so the C call returns a memory-class
		// value the SSA selector reassembles from the ABI registers. The
		// struct fields pin down each returned word.
		"foreign_struct_return",
		`package main
import "core:c/libc"
main :: proc() -> int {
	d := libc.div(17, 5)
	if d.quot != 3 || d.rem != 2 { return 1 }
	l := libc.ldiv(100, 7)
	if l.quot != 14 || l.rem != 2 { return 2 }
	ll := libc.lldiv(-9, 2)
	if ll.quot != -4 || ll.rem != -1 { return 3 }
	return 42
}`,
	},
	{
		// A by-value aggregate in a C variadic tail: the lowered argument is
		// an address, so the lowerer retags it with the aggregate's own type
		// (the classifier must see the struct, not a pointer). The one-double
		// struct occupies the same XMM register a plain double would, so
		// snprintf's %f reads it back exactly.
		"foreign_variadic_struct",
		`package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
}
S :: struct { d: f64 }
main :: proc() -> int {
	buf: [64]u8
	n := snprintf(&buf[0], 64, "%.1f", S{d = 2.5})
	if n < 0 { return 1 }
	if string(buf[:n]) != "2.5" { return 2 }
	return 42
}`,
	},
	{
		// #soa dynamic operations all lowered by the SSA backend: make,
		// append (with growth), element gather/scatter, column views,
		// slicing, #soa^ element pointers and the &ref loop merge.
		"soa_dynamic_ops",
		`package main
P :: struct { x, y: f32 }
sum_value :: #force_no_inline proc(d: ^#soa[dynamic]P) -> f32 {
	s := f32(0)
	for v in d { s += v.x + v.y }
	return s
}
main :: proc() -> int {
	d := make(#soa[dynamic]P, 0, 2)
	defer delete(d)
	for i in 0 ..< 10 { append(&d, P{f32(i), f32(2 * i)}) }
	if len(d) != 10 { return 1 }
	if cap(d) < 10 { return 2 }
	if sum_value(&d) != 135 { return 3 }
	for &v in d { v.x += 1 }
	if d[0].x != 1 || d[9].x != 10 { return 4 }
	for &v, i in d { v.y = f32(i) }
	if d[3].y != 3 { return 5 }
	xs := d.x
	if xs[0] != 1 || xs[9] != 10 { return 6 }
	xs[0] = 7
	if d[0].x != 7 { return 7 }
	s := d[1:4]
	if len(s) != 3 || s[0].x != 2 || s[2].x != 4 { return 8 }
	if s[1].y != 1 { return 9 }
	p := &d[2]
	if p.x != 3 || p.y != 2 { return 10 }
	p.x = 33
	if d[2].x != 33 { return 11 }
	d[5] = P{55, 66}
	if d[5].x != 55 || d[5].y != 66 { return 12 }
	return 42
}`,
	},
	{
		// SSEUP aggregates between SSA procedures: a 16-byte vector struct
		// is SSE + SSEUP in one XMM register as an argument and as a result,
		// and a struct with a vector member at a non-zero offset exercises
		// the merge with a leading scalar eightbyte.
		"sseup_aggregate_abi",
		`package main
SV :: struct { v: #simd[2]f64 }
FV :: struct { a: f32, v: #simd[2]f64 }

scale :: #force_no_inline proc(s: SV, k: f64) -> SV {
	sa := transmute([2]f64)s.v
	return SV{{sa[0] * k, sa[1] * k}}
}

mix :: #force_no_inline proc(f: FV, d: f64) -> FV {
	fa := transmute([2]f64)f.v
	return FV{f.a + f32(d), {fa[0] + d, fa[1] - d}}
}

probe :: #force_no_inline proc() -> int {
	s := scale(SV{{1.5, 2.5}}, 2.0)
	sva := transmute([2]f64)s.v
	if sva[0] != 3.0 || sva[1] != 5.0 { return 1 }
	f := mix(FV{1.0, {2.0, 3.0}}, 0.5)
	fva := transmute([2]f64)f.v
	if f.a != 1.5 || fva[0] != 2.5 || fva[1] != 2.5 { return 2 }
	return 42
}

main :: proc() -> int { return probe() }`,
	},
	{
		// Foreign (C ABI) multiple results from a libc function: ldiv_t is
		// {long quot; long rem;}, two INTEGER eightbytes returned in
		// rax:rdx. The SSA path stages the C tuple image and scatters each
		// result into its Odin slot.
		"foreign_multi_ldiv",
		`package main
foreign import libc "system:c"
foreign libc {
	ldiv :: proc(a, b: i64) -> (i64, i64) ---
}

probe :: #force_no_inline proc() -> int {
	q, r := ldiv(100, 7)
	if q != 14 || r != 2 { return 1 }
	q2, r2 := ldiv(-9, 2)
	if q2 != -4 || r2 != -1 { return 2 }
	return 42
}

main :: proc() -> int { return probe() }`,
	},
	{
		// Struct keys: the map info's hasher/equal are backend-generated
		// helpers over the key type (a struct with padding and a string
		// field), and type_hasher_proc(K) in user code shares the same
		// machinery. Inserts, lookups, overwrites and deletes must agree
		// between the SSA and direct backends.
		"struct_map_keys",
		`package main
import "base:intrinsics"

K :: struct { a: int, b: u8, tag: string }
V :: struct { n: int, w: f32 }

main :: proc() -> int {
	m := make(map[K]V)
	defer delete(m)
	keys := [8]K{
		{a = 1, b = 1, tag = "one"},
		{a = 2, b = 2, tag = "two"},
		{a = 3, b = 3, tag = "three"},
		{a = 4, b = 4, tag = "four"},
		{a = 5, b = 5, tag = "five"},
		{a = 6, b = 6, tag = "six"},
		{a = 7, b = 7, tag = "seven"},
		{a = 8, b = 8, tag = "eight"},
	}
	for k, i in keys {
		m[k] = V{n = i * 3, w = f32(i) * 0.5}
	}
	if len(m) != 8 { return 1 }
	for k, i in keys {
		v, ok := m[k]
		if !ok || v.n != i * 3 || v.w != f32(i) * 0.5 { return 2 }
	}
	m[keys[0]] = V{n = 100, w = 1}
	if m[keys[0]].n != 100 { return 3 }
	for i in 0 ..< 4 {
		delete_key(&m, keys[i])
	}
	if len(m) != 4 { return 4 }
	for k, i in keys {
		_, ok := m[k]
		if i < 4 && ok { return 5 }
		if i >= 4 && !ok { return 6 }
	}
	h := intrinsics.type_hasher_proc(K)
	hh := h(&keys[5], 0)
	if hh == 0 { return 7 }
	if h(&keys[5], 0) != hh { return 8 }
	return 42
}`,
	},
	{
		// A #soa_split field of a fixed #soa array is an #soa[] view over its
		// sub-columns: writing through the view reaches the parent storage.
		"soa_split_field_view",
		`package main
Split :: struct { a, b: f32 }
Particle :: struct { #soa_split pos: Split, col: [4]u8 }
Nested :: struct { #soa_split p: Particle, w: f64 }
main :: proc() -> int {
	n: #soa[2]Nested
	n[1] = {p = {pos = {5, 6}, col = {1, 2, 3, 4}}, w = 1.5}
	v := n.p
	if typeid_of(type_of(v)) != typeid_of(#soa[]Particle) { return 1 }
	if v[1].pos != (Split{5, 6}) { return 2 }
	if v[1].col[2] != 3 { return 3 }
	v.pos[0].a = 7
	if n[0].p.pos.a != 7 { return 4 }
	pv := v.pos
	if typeid_of(type_of(pv)) != typeid_of(#soa[]Split) { return 5 }
	if pv[1].b != 6 { return 6 }
	return 42
}`,
	},
	{
		// #soa column staggering: power-of-two capacities would otherwise
		// start every column at the same offset modulo 4 KiB.
		"soa_columns_staggered",
		`package main
V :: struct {a, b, c, d, e, f: f32}
check :: proc(cols: []uintptr) -> int {
	for i in 1 ..< len(cols) {
		for j in 0 ..< i {
			apart := (cols[i] - cols[j]) % 4096
			if apart < 128 || apart > 4096 - 128 { return 1 }
		}
	}
	return 0
}
main :: proc() -> int {
	_ = context.allocator
	d := make(#soa[dynamic]V, 0, 4096)
	defer delete(d)
	if check(([^]uintptr)(&d)[:6]) != 0 { return 1 }
	e := make(#soa[]V, 1 << 16)
	defer delete(e)
	if check(([^]uintptr)(&e)[:6]) != 0 { return 2 }
	return 42
}`,
	},
	{
		// Spread append: from another #soa header's slice view (columns are
		// staged, so growth cannot free the source), from the array itself,
		// and from a flat slice.
		"soa_append_spread",
		`package main
P :: struct { x, y: int }
main :: proc() -> int {
	_ = context.allocator
	d := make(#soa[dynamic]P, 0, 2)
	defer delete(d)
	for i in 0 ..< 4 { append(&d, P{i, i * 10}) }
	o := make(#soa[dynamic]P, 0, 3)
	defer delete(o)
	for i in 0 ..< 3 { append(&o, P{100 + i, 0}) }
	append(&d, ..o[:])
	if len(d) != 7 || d[5].x != 101 { return 1 }
	n := len(d)
	append(&d, ..d[:n])
	if len(d) != 2 * n || d[n].x != d[0].x || d[2 * n - 1].y != d[n - 1].y { return 2 }
	fl := []P{{7, 8}, {9, 10}}
	append(&d, ..fl)
	if len(d) != 2 * n + 2 || d[2 * n].x != 7 || d[2 * n + 1].y != 10 { return 3 }
	fc: #soa[dynamic; 4]P
	append(&fc, ..o[:])
	append(&fc, ..o[:])
	if len(fc) != 4 || fc[3].x != 102 { return 4 }
	return 42
}`,
	},
	{
		// reserve grows without elements, soa_zip views existing slices, and
		// #soa array literals fill inline columns (with a length for the
		// fixed-capacity dynamic kind).
		"soa_reserve_zip_literal",
		`package main
P :: struct { x, y: int }
main :: proc() -> int {
	_ = context.allocator
	d := make(#soa[dynamic]P, 0, 2)
	defer delete(d)
	append(&d, P{1, 2}, P{3, 4})
	reserve(&d, 50)
	if cap(d) < 50 || len(d) != 2 { return 1 }
	if d[1].x != 3 { return 2 }
	append(&d, P{5, 6})
	if d[2].y != 6 { return 3 }
	xs := []int{1, 2, 3}
	ys := []int{0, 0, 0}
	z := soa_zip(x = xs, y = ys)
	if len(z) != 3 { return 4 }
	for &e in z { e.y = e.x * 2 }
	if ys[2] != 6 || xs[1] != 2 { return 5 }
	f := #soa[3]P{{1, 2}, {3, 4}, {5, 6}}
	if f[0].x != 1 || f[2].y != 6 { return 6 }
	g: #soa[dynamic; 4]P = {{1, 2}, {3, 4}}
	if len(g) != 2 || g[1].y != 4 { return 7 }
	return 42
}`,
	},
	{
		// The &ref loop merge keeps direct column writes: a leaf the body
		// did not touch through the element copy is not clobbered by the
		// scatter-back, and only changed leaves are written.
		"soa_merge_snapshot",
		`package main
P :: struct { x, y: f32 }
main :: proc() -> int {
	_ = context.allocator
	d := make(#soa[dynamic]P, 3, 3)
	defer delete(d)
	for i in 0 ..< 3 { d[i] = P{f32(i), f32(i)} }
	e := d
	for &v, i in d {
		v.x += 10
		if i == 0 {
			// A direct column write (through a second header) that the
			// merge must preserve: v.y did not change in the copy.
			e[0].y = 99
		}
	}
	if d[0].x != 10 || d[0].y != 99 { return 1 }
	if d[1].x != 11 || d[1].y != 1 { return 2 }
	if d[2].x != 12 || d[2].y != 2 { return 3 }
	return 42
}`,
	},
	{
		// type_hasher_proc(K) is a Proc_Value sentinel: the backend generates a
		// per-type hasher helper and patches its address. The hasher is called
		// indirectly (and passed as a value), so the same data must hash the
		// same, a changed field or seed must change the hash, and the address
		// must survive being passed to another procedure.
		"type_hasher",
		`package main
import "base:intrinsics"

K :: struct { a: int, b: u8, c: string }

apply :: #force_no_inline proc(h: proc "contextless" (rawptr, uintptr) -> uintptr, p: rawptr, seed: uintptr) -> uintptr {
	return h(p, seed)
}

main :: proc() -> int {
	hasher := intrinsics.type_hasher_proc(K)
	k := K{a = 7, b = 3, c = "xy"}
	h := hasher(&k, 0)
	if h == 0 { return 1 }
	if hasher(&k, 0) != h { return 2 }
	if apply(hasher, &k, 0) != h { return 3 }
	k2 := k
	k2.b = 4
	if hasher(&k2, 0) == h { return 4 }
	if hasher(&k, 999) == h { return 5 }
	return 42
}`,
	},
	{
		// A field spanning several #soa leaves read through a #soa^ pointer:
		// the leaves are gathered into a temporary (both the direct emitter
		// and the SSA lowering take the same path).
		"soa_ptr_multi_leaf",
		`package main

Inner :: struct { x, y: int }
E :: struct { #soa_split pos: [2]int, inner: Inner, w: int }

probe :: #force_no_inline proc(p: #soa^#soa[3]E) -> int {
	v := p.pos
	if v[0] != 1 || v[1] != 11 { return 1 }
	iv := p.inner
	if iv.x != 7 || iv.y != 9 { return 2 }
	return 42
}

main :: proc() -> int {
	s: #soa[3]E
	s[1] = E{pos = {1, 11}, inner = {7, 9}, w = 5}
	p := &s[1]
	return probe(p)
}`,
	},
	{
		// Runtime lane indices in chained #soa access: x[i][j] on a fixed
		// #soa array selects the column dynamically, deeper indices add an
		// offset inside it, and p[i][j] / p^[i][j] do the same through a
		// #soa^ pointer. Every access is a direct column address (no gather
		// temporary), so writes land in the storage.
		"soa_runtime_lane_chain",
		`package main
main :: proc() -> int {
	a: #soa[3][4]int
	for i in 0 ..< 3 {
		for j in 0 ..< 4 {
			a[i][j] = i * 10 + j
		}
	}
	j := 2
	if a[1][j] != 12 { return 1 }
	a[2][j] = 99
	if a[2][2] != 99 { return 2 }
	deep: #soa[2][2][3]int
	for i in 0 ..< 2 {
		for j2 in 0 ..< 2 {
			for k in 0 ..< 3 {
				deep[i][j2][k] = i * 100 + j2 * 10 + k
			}
		}
	}
	p := &deep[1]
	j1 := 1
	if p[j1][j] != 112 { return 3 }
	p[0][j] = 55
	if deep[1][0][2] != 55 { return 4 }
	if p^[j1][j] != 112 { return 5 }
	return 42
}`,
	},
	{
		// Runtime lane indices over stored column pointers (an #soa[dynamic]
		// of arrays and its slice view). The allocation pulls in runtime
		// procedures, so this case is not in PAIR_MUST_LOWER.
		"soa_runtime_lane_dynamic",
		`package main
main :: proc() -> int {
	_ = context.allocator
	d := make(#soa[dynamic][3]int, 2, 2)
	defer delete(d)
	for i in 0 ..< 2 {
		for j in 0 ..< 3 {
			d[i][j] = i * 10 + j
		}
	}
	k := 2
	if d[1][k] != 12 { return 1 }
	d[0][k] = 99
	if d[0][2] != 99 { return 2 }
	s := d[:]
	if s[1][k] != 12 { return 3 }
	return 42
}`,
	},
	{
		// soa_unzip of an #soa slice: one slice per element field and an
		// #soa slice view per #soa_split field. The views alias the parent
		// storage, the assignment form refills existing slices, and a
		// single-value use takes the first result.
		"soa_unzip_multi",
		`package main
P :: struct { x, y: int }
S :: struct { #soa_split pos: [2]int, w: int }

run :: proc(s: #soa[]P, t: #soa[]S) -> int {
	xs, ys := soa_unzip(s)
	xs[0] = 50
	if s[0].x != 50 { return 1 }
	ys[1] = 60
	if s[1].y != 60 { return 2 }
	a, b: []int
	a, b = soa_unzip(s)
	if a[0] != 50 || b[1] != 60 { return 3 }
	ps, ws := soa_unzip(t)
	if len(ps) != 2 || ws[1] != 6 { return 4 }
	ps[1][0] = 77
	if t[1].pos[0] != 77 { return 5 }
	if len(ws) != 2 { return 6 }
	first := soa_unzip(t)
	if len(first) != 2 { return 7 }
	return 42
}

main :: proc() -> int {
	p: #soa[4]P
	for i in 0 ..< 4 { p[i] = {i, i + 2} }
	s: #soa[2]S
	for i in 0 ..< 2 { s[i] = {pos = {i * 10, i * 10 + 1}, w = i * 6} }
	return run(p[:], s[:])
}`,
	},
	{
		// Union equality compares the tag and then the active variant by
		// its own deep equality (the union hasher hashes the same pair), so
		// map keys match across different string data pointers and dirty
		// union padding, structs/arrays/deeply nested aggregates recurse,
		// and a single pointer-like variant compares as the pointer itself
		// (the reference ABI elides its tag).
		"union_map_key_deep_equal",
		`package main
U :: union {
	i32,
	string,
}
N :: union #no_nil {
	i32,
	string,
}
S :: struct {
	u: U,
	n: int,
}
A :: [2]U
P :: union {
	^int,
}
S1 :: struct { u: U }
S2 :: struct { s: S1 }
S3 :: struct { s: S2 }
S4 :: struct { s: S3 }
S5 :: struct { s: S4 }
S6 :: struct { s: S5 }
S7 :: struct { s: S6 }
S8 :: struct { s: S7 }
S9 :: struct { s: S8 }
S10 :: struct { s: S9 }

probe :: #force_no_inline proc() -> int {
	a: U = "hello"
	buf: [5]u8 = {'h', 'e', 'l', 'l', 'o'}
	b: U = string(buf[:])
	if a != b { return 1 }
	m: map[U]int
	m[a] = 7
	if m[b] != 7 { return 2 }
	c: U = 5
	raw := transmute([size_of(U)]u8)c
	for i in 4 ..< size_of(U) - 8 { raw[i] = 0xAA }
	d := transmute(U)raw
	if c != d { return 3 }
	m[c] = 9
	if m[d] != 9 { return 4 }
	s1 := S{a, 1}
	s2 := S{b, 1}
	if s1 != s2 { return 5 }
	ms: map[S]int
	ms[s1] = 11
	if ms[s2] != 11 { return 6 }
	x: A = {a, c}
	y: A = {b, d}
	if x != y { return 7 }
	deep1: S10
	deep2: S10
	deep1.s.s.s.s.s.s.s.s.s.u = a
	deep2.s.s.s.s.s.s.s.s.s.u = b
	if deep1 != deep2 { return 8 }
	g: int = 3
	p1: P = &g
	p2: P = (^int)(nil)
	p3: P
	if p1 == p2 { return 9 }
	if p2 != p3 { return 10 }
	mp: map[P]int
	mp[p2] = 13
	if mp[p3] != 13 { return 11 }
	n1: N = "x"
	nbuf: [1]u8 = {'x'}
	n2: N = string(nbuf[:])
	mn: map[N]int
	mn[n1] = 17
	if mn[n2] != 17 { return 12 }
	return 42
}

main :: proc() -> int {
	return probe()
}`,
	},
	{
		// make of an #soa with an explicit allocator inside a contextless
		// procedure: the Allocator ABI comes from the argument's type, and
		// the allocator call passes a null context (the direct emitter
		// zeroes that register). PAIR_MUST_LOWER pins that sum_ctxless is
		// really SSA-emitted, not a fallback.
		"soa_contextless_make_alloc",
		`package main
import "base:runtime"
P :: struct { x, y: int }
buf: [4096]byte
used: int
bump_alloc :: proc "contextless" (data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		a := (used + alignment - 1) &~ (alignment - 1)
		if a + size > len(buf) { return nil, .Out_Of_Memory }
		p := &buf[a]
		used = a + size
		return p[:size], .None
	case .Free, .Free_All:
		return nil, .None
	case:
		return nil, .Mode_Not_Implemented
	}
}
sum_ctxless :: #force_no_inline proc "contextless" (n: int) -> int {
	d := make(#soa[dynamic]P, n, n, runtime.Allocator{procedure = bump_alloc})
	s := 0
	for i in 0 ..< n { d[i] = P{i, 2 * i} }
	for v in d { s += v.x + v.y }
	return s
}
main :: proc() -> int {
	if sum_ctxless(4) != 18 { return 1 }
	return 42
}`,
	},
	{
		// A by-value aggregate with a partial final eightbyte must not load
		// past its last byte: the source ends exactly at an inaccessible
		// page (the guard the official runtime's test_copy_soa_blocks uses).
		// The SSA selector used to load the last eightbyte whole and fault.
		"partial_eightbyte_arg_guard",
		`package main
import "core:mem"
import "core:mem/virtual"

E :: struct { a, b, c: f32 }

take :: #force_no_inline proc($T: typeid, v: T) -> f32 { return v.a + v.b + v.c }

main :: proc() -> int {
	page := mem.PAGE_SIZE
	region, _ := virtual.reserve_and_commit(uint(page * 2))
	defer virtual.release(raw_data(region), len(region))
	virtual.protect(&region[page], uint(page), virtual.Protect_No_Access)
	aos := ([^]E)(&region[page - size_of(E)])[:1]
	aos[0] = {1, 2, 3}
	if take(E, aos[0]) != 6 { return 1 }
	return 42
}`,
	},
	{
		// Wide bit sets as map values, union variants and any payloads: each
		// store and load moves a memory object through the container paths.
		"wide_bit_set_containers",
		`package main

Key :: enum u16 { A = 0, B = 63, C = 64, D = 200, E = 348 }
Set :: bit_set[Key; [6]u64]

Box :: struct {
	m: map[Key]Set,
	u: union { Set, int },
	a: any,
}

// Wide sets as map values, union variants and any payloads: every store and
// load moves a memory object.
probe :: #force_no_inline proc(b: ^Box) -> int {
	b.m[.A] = Set{.B}
	b.m[.A] |= {.D}
	if .D not_in b.m[.A] || .B not_in b.m[.A] { return 1 }
	if .C in b.m[.A] { return 2 }
	v, ok := b.m[.A]
	if !ok || .B not_in v { return 3 }
	b.m[.E] = v
	delete_key(&b.m, .A)
	if .A in b.m { return 4 }
	if .D not_in b.m[.E] { return 5 }
	b.u = Set{.E}
	if s, uok := b.u.(Set); uok {
		if .E not_in s { return 6 }
	} else { return 7 }
	b.a = Set{.C}
	if s, aok := b.a.(Set); aok {
		if .C not_in s { return 8 }
	} else { return 9 }
	return 0
}

main :: proc() -> int {
	b: Box
	defer delete(b.m)
	if r := probe(&b); r != 0 { return r }
	return 42
}`,
	},
	{
		// Odd-sized wide bit sets (17/20/23-byte storage) and pair sets:
		// direct and SSA must agree on tail-chunk comparisons, algebra,
		// complement, compound assignment (in place, next to a guard
		// field), switch dispatch on the backing bytes, and nested
		// equality (struct with a float field, array, union) over the
		// set bytes rather than a storage address.
		"wide_bit_set_tail_pair",
		`package main
S17 :: bit_set[0..<136; [17]u8]
S20 :: bit_set[0..<160; [20]u8]
S23 :: bit_set[0..<184; [23]u8]
S12 :: bit_set[0..<96; [12]u8]
S48 :: bit_set[0..<349; [6]u64]
WF :: struct { s: S17, f: f32 }
GUARD :: struct { s: S17, g: u8, h: u8 }
pick17 :: #force_no_inline proc(s: S17) -> int {
	switch s {
	case {}: return 10
	case {1, 130}: return 20
	case: return 30
	}
}
pick12 :: #force_no_inline proc(s: S12) -> int {
	switch s {
	case {}: return 10
	case {1, 95}: return 20
	case: return 30
	}
}
pick48 :: #force_no_inline proc(s: S48) -> int {
	switch s {
	case {}: return 10
	case {1, 348}: return 20
	case: return 30
	}
}
probe :: #force_no_inline proc() -> int {
	if size_of(S17) != 17 || size_of(S20) != 20 || size_of(S23) != 23 || size_of(S48) != 48 { return 1 }
	s := S17{1, 130}
	t := S17{1, 130}
	u := S17{1}
	if s != t { return 2 }
	if s == u { return 3 }
	if !(u <= s) { return 4 }
	if s <= u { return 5 }
	if !(u < s) || u > s { return 6 }
	if !(s >= t) || s > t || s < t { return 7 }
	if (s | u) != s { return 8 }
	if (s & u) != u { return 9 }
	if (s - u) != (S17{130}) { return 10 }
	if (s &~ u) != (S17{130}) { return 11 }
	if (s ~ u) != (S17{130}) { return 12 }
	c := ~S17{}
	if !(0 in c) || !(135 in c) || (1 not_in c) { return 13 }
	x20 := S20{1, 159}
	x20b := S20{1, 159}
	y20 := S20{1}
	if x20 != x20b || x20 <= y20 { return 14 }
	if !(y20 <= x20) { return 15 }
	z23 := S23{1, 183}
	w23 := S23{183}
	x23b := S23{1, 183}
	if z23 != x23b { return 160 }
	if z23 == w23 { return 161 }
	if !(w23 <= z23) { return 16 }
	if pick17(S17{}) != 10 { return 17 }
	if pick17(S17{1, 130}) != 20 { return 18 }
	if pick17(S17{1}) != 30 { return 19 }
	if pick17(S17{130}) != 30 { return 20 }
	if pick12(S12{}) != 10 { return 21 }
	if pick12(S12{1, 95}) != 20 { return 22 }
	if pick12(S12{1}) != 30 { return 23 }
	if pick12(S12{95}) != 30 { return 24 }
	if pick48(S48{1, 348}) != 20 { return 25 }
	if pick48(S48{1}) != 30 { return 26 }
	w1 := WF{S17{1, 130}, 1.5}
	w2 := WF{S17{1, 130}, 1.5}
	w3 := WF{S17{1}, 1.5}
	if w1 != w2 { return 27 }
	if w1 == w3 { return 28 }
	a1 := [2]S17{S17{1, 130}, S17{5}}
	a2 := [2]S17{S17{1, 130}, S17{5}}
	a3 := [2]S17{S17{1, 130}, S17{6}}
	if a1 != a2 { return 29 }
	if a1 == a3 { return 30 }
	u1: union { S17, int } = S17{1, 130}
	u2: union { S17, int } = S17{1, 130}
	u3: union { S17, int } = S17{1}
	if u1 != u2 { return 31 }
	if u1 == u3 { return 32 }
	v1 := [2]S48{S48{1, 348}, S48{5}}
	v2 := [2]S48{S48{1, 348}, S48{5}}
	if v1 != v2 { return 33 }
	g := GUARD{S17{1, 130}, 0xAB, 0xCD}
	g.s &~= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 34 }
	if g.s != (S17{1}) { return 35 }
	g.s |= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 36 }
	if g.s != (S17{1, 130}) { return 37 }
	return 0
}

main :: proc() -> int {
	if r := probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// complex32 movement (M8.142): the 4-byte word is carried as an
		// opaque Float-class word through parameters (register and stack),
		// returns, locals, a struct field, an array element, a distinct
		// type and a global. Component access on the complex32 itself is
		// not used; verification goes through complex128 conversion.
		"complex32_move_pair",
		`package main
S32 :: struct {
	c: complex32,
	n: int,
}

C32 :: distinct complex32

g32: complex32

get32 :: #force_no_inline proc(s: S32) -> complex32 {
	return s.c
}

mk32 :: #force_no_inline proc(c: complex32, n: int) -> S32 {
	return S32{c, n}
}

many32 :: #force_no_inline proc(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9: complex32) -> complex32 {
	// a8/a9 are stack-passed (only 8 XMM argument registers).
	return a9
}

identd32 :: #force_no_inline proc(c: C32) -> C32 {
	return c
}

probe :: #force_no_inline proc() -> int {
	a := complex(f16(1.5), f16(2.5))
	b := complex(f16(-3.25), f16(0.5))
	s := mk32(a, 7)
	if s.n != 7 { return 1 }
	q := complex128(get32(s))
	if real(q) != 1.5 || imag(q) != 2.5 { return 2 }
	arr: [3]complex32
	arr[0] = b
	arr[2] = complex32(identd32(C32(a)))
	q2 := complex128(arr[0])
	if real(q2) != -3.25 || imag(q2) != 0.5 { return 3 }
	q2b := complex128(arr[2])
	if real(q2b) != 1.5 || imag(q2b) != 2.5 { return 33 }
	g32 = a
	q3 := complex128(g32)
	if real(q3) != 1.5 || imag(q3) != 2.5 { return 4 }
	z := complex(f16(0), f16(0))
	t := complex(f16(4.5), f16(6.5))
	q4 := complex128(many32(z, z, z, z, z, z, z, z, z, t))
	if real(q4) != 4.5 || imag(q4) != 6.5 { return 5 }
	return 0
}

main :: proc() -> int {
	if r := probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Complex32 arithmetic (M8.164): add/sub/mul/div, negation and
		// real()/imag() on the f16 halves, verified by bit pattern
		// inside one #force_no_inline probe (the compiled shapes the
		// movement case above proves). SSA-only: the direct emitter
		// diverges from the oracle on negation (flips only the imag
		// sign bit) and on mul intermediates that overflow or round
		// at f16 (kept at f32 there); listed in PAIR_SSA_ONLY.
		"complex32_arith_pair",
		`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }

probe :: #force_no_inline proc() -> int {
	a := mk32(0x3c00, 0x4000) // (2, 1)
	b := mk32(0xbc00, 0x4000) // (2, -1)
	if bits32(a + b) != 0x00004400 { return 1 }
	if bits32(a - b) != 0x40000000 { return 2 }
	if bits32(a * b) != 0x00004500 { return 3 }
	if bits32(a / b) != 0x3a6638cd { return 4 }
	if bits32(-a) != 0xbc00c000 { return 5 }
	if bits32(-mk32(0x8000, 0x8000)) != 0x00000000 { return 6 }
	if bits32(mk32(0x7bff, 0x7bff) * mk32(0x4000, 0x4000)) != 0x7c00fe00 { return 7 }
	if bits32(mk32(0x3c02, 0x3c01) * mk32(0x3c00, 0x3c01)) != 0x40020000 { return 8 }
	if transmute(u16)real(a) != 0x4000 { return 9 }
	if transmute(u16)imag(a) != 0x3c00 { return 10 }
	if bits32(mk32(0x0000, 0x3c00) / mk32(0x0400, 0x0400)) != 0xf0007000 { return 11 }
	if bits32(mk32(0x7e00, 0x3c00) + mk32(0x3c00, 0x3c00)) != 0x7e004000 { return 12 }
	// Scaled division signed zeros (M8.167), both arms (see the
	// INTERP complex32_arith case for the full set).
	if bits32(mk32(0x3800, 0x3800) / mk32(0x3800, 0xb800)) != 0xbc008000 { return 14 }
	if bits32(mk32(0x3c00, 0x3800) / mk32(0xbc00, 0xb800)) != 0x8000bc00 { return 15 }
	// Distinct-type arithmetic rides the same lowering.
	C32 :: distinct complex32
	d := C32(a)
	if bits32(complex32(d + d)) != 0x40004400 { return 13 }
	return 0
}

main :: proc() -> int {
	if r := probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Constant complex32 arguments (M8.166): the compiled
		// counterpart of the INTERP complex32_const_arg case. The
		// probe is #force_no_inline so the caller itself is
		// SSA-emitted in the SSA configurations; direct agrees on
		// every shape here (no negation, no mul narrowing).
		"complex32_const_arg_pair",
		`package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
id32 :: #force_no_inline proc(c: complex32) -> complex32 { return c }
many32 :: #force_no_inline proc(a0, a1, a2, a3, a4, a5, a6, a7, a8: complex32) -> complex32 { return a8 }
id16 :: #force_no_inline proc(h: f16) -> f16 { return h }
id64 :: #force_no_inline proc(c: complex64) -> complex64 { return c }

probe :: #force_no_inline proc() -> int {
	a := mk32(0x3c00, 0x4000) // (2, 1)
	b := mk32(0xbc00, 0x4000) // (2, -1)
	z: complex32 = transmute(complex32)u32(0)
	if bits32(id32(a)) != 0x3c004000 { return 1 }
	if bits32(id32(a + b)) != 0x00004400 { return 2 }
	if bits32(many32(z, z, z, z, z, z, z, z, a)) != 0x3c004000 { return 3 }
	if transmute(u16)id16(f16(1.5)) != 0x3e00 { return 4 }
	c64: complex64 = transmute(complex64)u64(0x3f8000003f800000)
	if transmute(u64)id64(c64) != 0x3f8000003f800000 { return 5 }
	if bits32(id32(mk32(0x7c01, 0x0001))) != 0x7c010001 { return 6 }
	return 0
}

main :: proc() -> int {
	if r := probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Matrix-of-complex32 arithmetic (M8.173): the SSA backend lowers
		// matmul, elementwise add/sub, aggregate negation, scalar products
		// (untyped literal = diagonal-matrix product, typed scalar =
		// elementwise), hadamard/outer products, matrix*vector, compound
		// assignment, row-major layouts, distinct element types, transpose
		// and conjugate natively instead of falling back whole to the
		// direct emitter. Every expected pattern below is the direct
		// emitter's (oracle-checked) output, and the probe is
		// #force_no_inline so this case exercises the SSA matrix lowering
		// rather than an inlined copy.
		"complex32_matrix_pair",
		`package main
import "base:intrinsics"
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }

matrix32_probe :: #force_no_inline proc() -> int {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x7bff,0x7bff); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	B : matrix[2,2]complex32
	B[0,0]=mk32(0x4000,0x4000); B[0,1]=mk32(0xbc00,0x4000); B[1,0]=mk32(0x3c00,0x3800); B[1,1]=mk32(0x0000,0x8000)
	P := A*B
	if bits32(P[0,0]) != 0x7c00fe00 { return 1 }
	if bits32(P[0,1]) != 0x7c007c00 { return 2 }
	if bits32(P[1,0]) != 0x7c00fc00 { return 3 }
	if bits32(P[1,1]) != 0xfe00fe00 { return 4 }
	S := A+B
	if bits32(S[0,0]) != 0x7bff7bff { return 5 }
	if bits32(S[0,1]) != 0x3c004200 { return 6 }
	if bits32(S[1,1]) != 0x7c003c00 { return 7 }
	D := A-B
	if bits32(D[0,1]) != 0x4200bc00 { return 8 }
	if bits32(D[1,0]) != 0xbc00b800 { return 9 }
	N := -A
	if bits32(N[0,0]) != 0xfbfffbff { return 10 }
	if bits32(N[1,0]) != 0x80010000 { return 11 }
	// Aggregate negation is 0 - a per half, not a sign flip: a -0 imag
	// becomes +0 (B[1,1] is (0, -0)).
	NB := -B
	if bits32(NB[1,1]) != 0x00000000 { return 12 }
	// An untyped literal scalar is a diagonal-matrix product ...
	M2 := A*2
	if bits32(M2[0,0]) != 0x7c007c00 { return 13 }
	if bits32(M2[0,1]) != 0x44004000 { return 14 }
	if bits32(M2[1,0]) != 0xfe00fe00 { return 15 }
	M2l := 2*A
	if bits32(M2l[0,1]) != 0xfe00fe00 { return 16 }
	if bits32(M2l[1,0]) != 0x00020000 { return 17 }
	M2f := A*2.0
	if bits32(M2f[1,0]) != 0xfe00fe00 { return 18 }
	// ... while a typed scalar stays elementwise.
	s := mk32(0x4000,0x4000)
	Ms := A*s
	if bits32(Ms[0,1]) != 0x4600c000 { return 19 }
	if bits32(Ms[1,0]) != 0x00028002 { return 20 }
	Ms2 := s*A
	if bits32(Ms2[1,0]) != 0x00028002 { return 21 }
	Msa := A+s
	if bits32(Msa[1,1]) != 0x7c004200 { return 22 }
	Mss := s-A
	if bits32(Mss[1,1]) != 0xfc003c00 { return 23 }
	H := intrinsics.hadamard_product(A, B)
	if bits32(H[0,1]) != 0x42004400 { return 24 }
	if bits32(H[1,0]) != 0x00008001 { return 25 }
	va : [2]complex32; va[0]=mk32(0x7bff,0x7bff); va[1]=mk32(0x4000,0x3c00)
	vb : [2]complex32; vb[0]=mk32(0x4000,0x4000); vb[1]=mk32(0xbc00,0x4000)
	O := intrinsics.outer_product(va, vb)
	if bits32(O[1,0]) != 0x4600c000 { return 26 }
	if bits32(O[1,1]) != 0x42004400 { return 27 }
	mv := A*va
	if bits32(mv[0]) != 0x7c00fe00 { return 28 }
	vm := va*A
	if bits32(vm[1]) != 0x7c00fc00 { return 29 }
	one : matrix[1,1]complex32; one[0,0]=mk32(0x8000,0x8000)
	two : matrix[1,1]complex32; two[0,0]=mk32(0x0000,0x3c00)
	if bits32((one*two)[0,0]) != 0x00000000 { return 30 }
	C := A; C *= B
	if bits32(C[1,1]) != 0xfe00fe00 { return 31 }
	C = A; C += B
	if bits32(C[0,1]) != 0x3c004200 { return 32 }
	C = A; C *= 2
	if bits32(C[0,0]) != 0x7c007c00 { return 33 }
	A23 : matrix[2,3]complex32
	A23[0,0]=mk32(0x7bff,0x7bff); A23[0,1]=mk32(0x4000,0x3c00); A23[0,2]=mk32(0x0001,0x8000)
	A23[1,0]=mk32(0x0000,0x3c00); A23[1,1]=mk32(0x0000,0x4000); A23[1,2]=mk32(0x0000,0xbc00)
	B32 : matrix[3,2]complex32
	B32[0,0]=mk32(0x4000,0x4000); B32[0,1]=mk32(0xbc00,0x4000)
	B32[1,0]=mk32(0x3c00,0x3800); B32[1,1]=mk32(0x0000,0x8000)
	B32[2,0]=mk32(0x7e01,0x3c00); B32[2,1]=mk32(0x4000,0x4000)
	Q := A23*B32
	if bits32(Q[0,0]) != 0x7e017e01 { return 34 }
	if bits32(Q[1,0]) != 0x7e017e01 { return 35 }
	if bits32(Q[1,1]) != 0xc2000000 { return 36 }
	RA : #row_major matrix[2,2]complex32
	RA[0,0]=A[0,0]; RA[0,1]=A[0,1]; RA[1,0]=A[1,0]; RA[1,1]=A[1,1]
	RB : #row_major matrix[2,2]complex32
	RB[0,0]=B[0,0]; RB[0,1]=B[0,1]; RB[1,0]=B[1,0]; RB[1,1]=B[1,1]
	RP := RA*RB
	if bits32(RP[0,1]) != 0x7c007c00 { return 37 }
	if bits32(RP[1,0]) != 0x7c00fc00 { return 38 }
	RS := RA+RB
	if bits32(RS[0,1]) != 0x3c004200 { return 39 }
	C32 :: distinct complex32
	DA : matrix[2,2]C32
	DA[0,0]=C32(A[0,0]); DA[0,1]=C32(A[0,1]); DA[1,0]=C32(A[1,0]); DA[1,1]=C32(A[1,1])
	DB : matrix[2,2]C32
	DB[0,0]=C32(B[0,0]); DB[0,1]=C32(B[0,1]); DB[1,0]=C32(B[1,0]); DB[1,1]=C32(B[1,1])
	DP := DA*DB
	if transmute(u32)DP[1,1] != 0xfe00fe00 { return 40 }
	DS := DA+DB
	if transmute(u32)DS[0,1] != 0x3c004200 { return 41 }
	T := transpose(A)
	if bits32(T[0,1]) != 0x00018000 { return 42 }
	if bits32(T[1,0]) != 0x40003c00 { return 43 }
	CJ := conj(A)
	if bits32(CJ[0,0]) != 0xfbff7bff { return 44 }
	if bits32(CJ[1,0]) != 0x80018000 { return 45 }
	return 0
}

main :: proc() -> int {
	if r := matrix32_probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Matrix-of-complex64/128 arithmetic (M8.176): 8-byte complex lanes
		// lower natively in SSA instead of falling back at the element gate.
		// Matmul mirrors the direct emitter's sequential accumulation
		// (acc = acc + prod per component, imaginary product order
		// (a_im*b_re) + (a_re*b_im)); elementwise add/sub and the
		// hadamard/outer product use its per-component sequences. Covers
		// 2x2 and 3x3 products, matrix*vector and vector*matrix, scalar
		// add/sub/mul on both sides (untyped literals included: the direct
		// emitter treats them elementwise for 8-byte lanes, unlike the
		// reference's diagonal rule), compound assignment, #row_major
		// layouts, distinct element types, conjugate, and NaN/inf lanes -
		// the NaN cases pin the exact operand order of the product and
		// accumulation. NA/NB have different NaN payloads in every part so
		// a swapped operand shows up as a wrong bit pattern. The probe is
		// #force_no_inline so this exercises the SSA matrix lowering.
		"complex64_matrix_pair",
		`package main

import "base:intrinsics"

bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }

v2_is :: proc(got: [2]u64, want: [2]u64) -> bool { return got == want }
v4_is :: proc(got: [4]u64, want: [4]u64) -> bool { return got == want }

m64_is :: proc(m: matrix[2, 2]complex64, want: [4]u64) -> bool {
	return [4]u64{bits64(m[0, 0]), bits64(m[0, 1]), bits64(m[1, 0]), bits64(m[1, 1])} == want
}

m128_is :: proc(m: matrix[2, 2]complex128, want: [8]u64) -> bool {
	return [8]u64{
		bits128(m[0, 0])[0], bits128(m[0, 0])[1],
		bits128(m[0, 1])[0], bits128(m[0, 1])[1],
		bits128(m[1, 0])[0], bits128(m[1, 0])[1],
		bits128(m[1, 1])[0], bits128(m[1, 1])[1],
	} == want
}

matrix_complex_probe :: #force_no_inline proc() -> int {
	// --- complex64 2x2 ---
	A : matrix[2, 2]complex64
	A[0, 0] = mk64(0x3fc00000, 0x40100000) // 1.5 + 2.25i
	A[0, 1] = mk64(0xc0000000, 0x40000000) // -2 + 2i
	A[1, 0] = mk64(0x00000000, 0x80000000) // +0 - 0i
	A[1, 1] = mk64(0x7f800000, 0x3f800000) // +inf + 1i
	B : matrix[2, 2]complex64
	B[0, 0] = mk64(0x40000000, 0xc0000000) // 2 - 2i
	B[0, 1] = mk64(0xbf800000, 0x3f000000) // -1 + 0.5i
	B[1, 0] = mk64(0x3f800000, 0x00000000) // 1 + 0i
	B[1, 1] = mk64(0x00000000, 0x80000000) // +0 - 0i
	if m64_is(A, [4]u64{0x401000003fc00000, 0x40000000c0000000, 0x8000000000000000, 0x3f8000007f800000}) == false { return 1 }
	if m64_is(B, [4]u64{0xc000000040000000, 0x3f000000bf800000, 0x000000003f800000, 0x8000000000000000}) == false { return 2 }
	if m64_is(A * B, [4]u64{0x4060000040b00000, 0xbfc00000c0280000, 0xffc000007f800000, 0xffc00000ffc00000}) == false { return 3 }
	if m64_is(A + B, [4]u64{0x3e80000040600000, 0x40200000c0400000, 0x000000003f800000, 0x3f8000007f800000}) == false { return 4 }
	if m64_is(A - B, [4]u64{0x40880000bf000000, 0x3fc00000bf800000, 0x80000000bf800000, 0x3f8000007f800000}) == false { return 5 }
	if m64_is(B - A, [4]u64{0xc08800003f000000, 0xbfc000003f800000, 0x000000003f800000, 0xbf800000ff800000}) == false { return 6 }
	if m64_is(A * 2, [4]u64{0x4090000040400000, 0x40800000c0800000, 0x0000000000000000, 0xffc000007f800000}) == false { return 7 }
	if m64_is(2 * A, [4]u64{0x4090000040400000, 0x40800000c0800000, 0x0000000000000000, 0xffc000007f800000}) == false { return 8 }
	if m64_is(A * 2.0, [4]u64{0x4090000040400000, 0x40800000c0800000, 0x0000000000000000, 0xffc000007f800000}) == false { return 9 }
	if m64_is(A + 1, [4]u64{0x4010000040200000, 0x40000000c0000000, 0x0000000000000000, 0x3f8000007f800000}) == false { return 10 }
	if m64_is(1 - A, [4]u64{0xc0100000bf000000, 0xc000000040000000, 0x0000000000000000, 0xbf800000ff800000}) == false { return 11 }
	if m64_is(A - 1, [4]u64{0x401000003f000000, 0x40000000c0000000, 0x8000000000000000, 0x3f8000007f800000}) == false { return 12 }
	if m64_is(conj(A), [4]u64{0xc01000003fc00000, 0xc0000000c0000000, 0x0000000000000000, 0xbf8000007f800000}) == false { return 13 }
	if m64_is(intrinsics.hadamard_product(A, B), [4]u64{0x3fc0000040f00000, 0xc04000003f800000, 0x0000000000000000, 0xffc00000ffc00000}) == false { return 14 }
	va : [2]complex64
	va[0] = mk64(0x3fc00000, 0x40100000)
	va[1] = mk64(0x00000000, 0x80000000)
	vb : [2]complex64
	vb[0] = mk64(0x40000000, 0xc0000000)
	vb[1] = mk64(0xbf800000, 0x3f000000)
	if m64_is(intrinsics.outer_product(va, vb), [4]u64{0x3fc0000040f00000, 0xbfc00000c0280000, 0x8000000000000000, 0x0000000000000000}) == false { return 15 }
	mv := A * va
	if v2_is([2]u64{bits64(mv[0]), bits64(mv[1])}, [2]u64{0x40d80000c0340000, 0xffc00000ffc00000}) == false { return 16 }
	vm := va * A
	if v2_is([2]u64{bits64(vm[0]), bits64(vm[1])}, [2]u64{0x40d80000c0340000, 0xffc00000ffc00000}) == false { return 17 }
	C := A
	C *= B
	if m64_is(C, [4]u64{0x4060000040b00000, 0xbfc00000c0280000, 0xffc000007f800000, 0xffc00000ffc00000}) == false { return 18 }
	C = A
	C += B
	if m64_is(C, [4]u64{0x3e80000040600000, 0x40200000c0400000, 0x000000003f800000, 0x3f8000007f800000}) == false { return 19 }
	C = A
	C -= B
	if m64_is(C, [4]u64{0x40880000bf000000, 0x3fc00000bf800000, 0x80000000bf800000, 0x3f8000007f800000}) == false { return 20 }
	C = A
	C *= 2
	if m64_is(C, [4]u64{0x4090000040400000, 0x40800000c0800000, 0x0000000000000000, 0xffc000007f800000}) == false { return 21 }
	// NaN payloads: both operands NaN with different payloads.
	NA : matrix[2, 2]complex64
	NA[0, 0] = mk64(0x7fc00001, 0x7fc00002)
	NA[0, 1] = mk64(0x7fc00003, 0x7fc00004)
	NA[1, 0] = mk64(0xffc00005, 0x7fc00006)
	NA[1, 1] = mk64(0x7fc00007, 0xffc00008)
	NB : matrix[2, 2]complex64
	NB[0, 0] = mk64(0x7fc00011, 0x7fc00012)
	NB[0, 1] = mk64(0x7fc00013, 0x7fc00014)
	NB[1, 0] = mk64(0x7fc00015, 0x7fc00016)
	NB[1, 1] = mk64(0x7fc00017, 0xffc00018)
	if m64_is(NA * NB, [4]u64{0x7fc000027fc00001, 0x7fc000027fc00001, 0x7fc00006ffc00005, 0x7fc00006ffc00005}) == false { return 22 }
	if m64_is(NA + NB, [4]u64{0x7fc000027fc00001, 0x7fc000047fc00003, 0x7fc00006ffc00005, 0xffc000087fc00007}) == false { return 23 }
	if m64_is(intrinsics.hadamard_product(NA, NB), [4]u64{0x7fc000017fc00001, 0x7fc000037fc00003, 0xffc00005ffc00005, 0x7fc000077fc00007}) == false { return 24 }
	if m64_is(NA * 2, [4]u64{0x7fc000017fc00001, 0x7fc000037fc00003, 0xffc00005ffc00005, 0x7fc000077fc00007}) == false { return 25 }

	// --- complex64 non-square ---
	A23 : matrix[2, 3]complex64
	for i in 0 ..< 2 { for j in 0 ..< 3 { A23[i, j] = mk64(u32(0x3f800000 + i * 0x100000 + j * 0x10000), u32(0x40000000 - j * 0x100000)) } }
	B32 : matrix[3, 2]complex64
	for i in 0 ..< 3 { for j in 0 ..< 2 { B32[i, j] = mk64(u32(0xbf800000 + i * 0x20000), u32(0x3f000000 + j * 0x40000)) } }
	Q := A23 * B32
	if v4_is([4]u64{bits64(Q[0, 0]), bits64(Q[0, 1]), bits64(Q[1, 0]), bits64(Q[1, 1])}, [4]u64{0xc0865000c0bc4500, 0xc084cd00c0bf1500, 0xc0805000c0c87500, 0xc07d3a00c0cb4500}) == false { return 1 }
	// row-major
	RA : #row_major matrix[2, 2]complex64
	RA[0, 0] = A[0, 0]; RA[0, 1] = A[0, 1]; RA[1, 0] = A[1, 0]; RA[1, 1] = A[1, 1]
	RB : #row_major matrix[2, 2]complex64
	RB[0, 0] = B[0, 0]; RB[0, 1] = B[0, 1]; RB[1, 0] = B[1, 0]; RB[1, 1] = B[1, 1]
	RP := RA * RB
	if v4_is([4]u64{bits64(RP[0, 0]), bits64(RP[0, 1]), bits64(RP[1, 0]), bits64(RP[1, 1])}, [4]u64{0x4060000040b00000, 0xbfc00000c0280000, 0xffc000007f800000, 0xffc00000ffc00000}) == false { return 1 }
	RS := RA + RB
	if v4_is([4]u64{bits64(RS[0, 0]), bits64(RS[0, 1]), bits64(RS[1, 0]), bits64(RS[1, 1])}, [4]u64{0x3e80000040600000, 0x40200000c0400000, 0x000000003f800000, 0x3f8000007f800000}) == false { return 1 }
	// distinct
	C64 :: distinct complex64
	DA : matrix[2, 2]C64
	DA[0, 0] = C64(A[0, 0]); DA[0, 1] = C64(A[0, 1]); DA[1, 0] = C64(A[1, 0]); DA[1, 1] = C64(A[1, 1])
	DB : matrix[2, 2]C64
	DB[0, 0] = C64(B[0, 0]); DB[0, 1] = C64(B[0, 1]); DB[1, 0] = C64(B[1, 0]); DB[1, 1] = C64(B[1, 1])
	DP := DA * DB
	if v4_is([4]u64{transmute(u64)DP[0, 0], transmute(u64)DP[0, 1], transmute(u64)DP[1, 0], transmute(u64)DP[1, 1]}, [4]u64{0x4060000040b00000, 0xbfc00000c0280000, 0xffc000007f800000, 0xffc00000ffc00000}) == false { return 1 }

	// --- complex128 2x2 ---
	A8 : matrix[2, 2]complex128
	A8[0, 0] = mk128(0x3ff8000000000000, 0x4002000000000000)
	A8[0, 1] = mk128(0xc000000000000000, 0x4000000000000000)
	A8[1, 0] = mk128(0x0000000000000000, 0x8000000000000000)
	A8[1, 1] = mk128(0x7ff0000000000000, 0x3ff0000000000000)
	B8 : matrix[2, 2]complex128
	B8[0, 0] = mk128(0x4000000000000000, 0xc000000000000000)
	B8[0, 1] = mk128(0xbff0000000000000, 0x3fe0000000000000)
	B8[1, 0] = mk128(0x3ff0000000000000, 0x0000000000000000)
	B8[1, 1] = mk128(0x0000000000000000, 0x8000000000000000)
	if m128_is(A8, [8]u64{0x3ff8000000000000, 0x4002000000000000, 0xc000000000000000, 0x4000000000000000, 0x0000000000000000, 0x8000000000000000, 0x7ff0000000000000, 0x3ff0000000000000}) == false { return 26 }
	if m128_is(A8 * B8, [8]u64{0x4016000000000000, 0x400c000000000000, 0xc005000000000000, 0xbff8000000000000, 0x7ff0000000000000, 0xfff8000000000000, 0xfff8000000000000, 0xfff8000000000000}) == false { return 27 }
	if m128_is(A8 + B8, [8]u64{0x400c000000000000, 0x3fd0000000000000, 0xc008000000000000, 0x4004000000000000, 0x3ff0000000000000, 0x0000000000000000, 0x7ff0000000000000, 0x3ff0000000000000}) == false { return 28 }
	if m128_is(A8 - B8, [8]u64{0xbfe0000000000000, 0x4011000000000000, 0xbff0000000000000, 0x3ff8000000000000, 0xbff0000000000000, 0x8000000000000000, 0x7ff0000000000000, 0x3ff0000000000000}) == false { return 29 }
	if m128_is(B8 - A8, [8]u64{0x3fe0000000000000, 0xc011000000000000, 0x3ff0000000000000, 0xbff8000000000000, 0x3ff0000000000000, 0x0000000000000000, 0xfff0000000000000, 0xbff0000000000000}) == false { return 30 }
	if m128_is(A8 * 2, [8]u64{0x4008000000000000, 0x4012000000000000, 0xc010000000000000, 0x4010000000000000, 0x0000000000000000, 0x0000000000000000, 0x7ff0000000000000, 0xfff8000000000000}) == false { return 31 }
	if m128_is(2 * A8, [8]u64{0x4008000000000000, 0x4012000000000000, 0xc010000000000000, 0x4010000000000000, 0x0000000000000000, 0x0000000000000000, 0x7ff0000000000000, 0xfff8000000000000}) == false { return 32 }
	if m128_is(A8 + 1, [8]u64{0x4004000000000000, 0x4002000000000000, 0xc000000000000000, 0x4000000000000000, 0x0000000000000000, 0x0000000000000000, 0x7ff0000000000000, 0x3ff0000000000000}) == false { return 33 }
	if m128_is(1 - A8, [8]u64{0xbfe0000000000000, 0xc002000000000000, 0x4000000000000000, 0xc000000000000000, 0x0000000000000000, 0x0000000000000000, 0xfff0000000000000, 0xbff0000000000000}) == false { return 34 }
	if m128_is(conj(A8), [8]u64{0x3ff8000000000000, 0xc002000000000000, 0xc000000000000000, 0xc000000000000000, 0x0000000000000000, 0x0000000000000000, 0x7ff0000000000000, 0xbff0000000000000}) == false { return 35 }
	if m128_is(intrinsics.hadamard_product(A8, B8), [8]u64{0x401e000000000000, 0x3ff8000000000000, 0x3ff0000000000000, 0xc008000000000000, 0x0000000000000000, 0x0000000000000000, 0xfff8000000000000, 0xfff8000000000000}) == false { return 36 }
	va8 : [2]complex128
	va8[0] = A8[0, 0]
	va8[1] = A8[1, 0]
	vb8 : [2]complex128
	vb8[0] = B8[0, 0]
	vb8[1] = B8[0, 1]
	if m128_is(intrinsics.outer_product(va8, vb8), [8]u64{0x401e000000000000, 0x3ff8000000000000, 0xc005000000000000, 0xbff8000000000000, 0x0000000000000000, 0x8000000000000000, 0x0000000000000000, 0x0000000000000000}) == false { return 37 }
	mv8 := A8 * va8
	if v4_is([4]u64{bits128(mv8[0])[0], bits128(mv8[0])[1], bits128(mv8[1])[0], bits128(mv8[1])[1]}, [4]u64{0xc006800000000000, 0x401b000000000000, 0xfff8000000000000, 0xfff8000000000000}) == false { return 38 }
	vm8 := va8 * A8
	if v4_is([4]u64{bits128(vm8[0])[0], bits128(vm8[0])[1], bits128(vm8[1])[0], bits128(vm8[1])[1]}, [4]u64{0xc006800000000000, 0x401b000000000000, 0xfff8000000000000, 0xfff8000000000000}) == false { return 39 }
	C8 := A8
	C8 *= B8
	if m128_is(C8, [8]u64{0x4016000000000000, 0x400c000000000000, 0xc005000000000000, 0xbff8000000000000, 0x7ff0000000000000, 0xfff8000000000000, 0xfff8000000000000, 0xfff8000000000000}) == false { return 40 }
	C8 = A8
	C8 += B8
	if m128_is(C8, [8]u64{0x400c000000000000, 0x3fd0000000000000, 0xc008000000000000, 0x4004000000000000, 0x3ff0000000000000, 0x0000000000000000, 0x7ff0000000000000, 0x3ff0000000000000}) == false { return 41 }
	NA8 : matrix[2, 2]complex128
	NA8[0, 0] = mk128(0x7ff8000000000001, 0x7ff8000000000002)
	NA8[0, 1] = mk128(0x7ff8000000000003, 0xfff8000000000004)
	NA8[1, 0] = mk128(0xfff8000000000005, 0x7ff8000000000006)
	NA8[1, 1] = mk128(0x7ff8000000000007, 0x7ff8000000000008)
	NB8 : matrix[2, 2]complex128
	NB8[0, 0] = mk128(0x7ff8000000000011, 0x7ff8000000000012)
	NB8[0, 1] = mk128(0x7ff8000000000013, 0x7ff8000000000014)
	NB8[1, 0] = mk128(0x7ff8000000000015, 0x7ff8000000000016)
	NB8[1, 1] = mk128(0x7ff8000000000017, 0xfff8000000000018)
	if m128_is(NA8 * NB8, [8]u64{0x7ff8000000000001, 0x7ff8000000000002, 0x7ff8000000000001, 0x7ff8000000000002, 0xfff8000000000005, 0x7ff8000000000006, 0xfff8000000000005, 0x7ff8000000000006}) == false { return 42 }
	if m128_is(NA8 + NB8, [8]u64{0x7ff8000000000001, 0x7ff8000000000002, 0x7ff8000000000003, 0xfff8000000000004, 0xfff8000000000005, 0x7ff8000000000006, 0x7ff8000000000007, 0x7ff8000000000008}) == false { return 43 }
	if m128_is(intrinsics.hadamard_product(NA8, NB8), [8]u64{0x7ff8000000000001, 0x7ff8000000000001, 0x7ff8000000000003, 0x7ff8000000000003, 0xfff8000000000005, 0xfff8000000000005, 0x7ff8000000000007, 0x7ff8000000000007}) == false { return 44 }
	// 3x3
	M3 : matrix[3, 3]complex128
	N3 : matrix[3, 3]complex128
	for i in 0 ..< 3 { for j in 0 ..< 3 {
		M3[i, j] = mk128(0x3ff0000000000000 + u64(i * 0x100000000000) - u64(j * 0x20000000000), 0x4000000000000000 + u64(j * 0x100000000000))
		N3[i, j] = mk128(0xbff0000000000000 + u64(j * 0x30000000000), 0x3fe0000000000000 - u64(i * 0x100000000000))
	} }
	P3 := M3 * N3
	// per-element checks generated below
	if v2_is(bits128(P3[0, 0]), [2]u64{0xc018053600000000, 0xc0121b5fb0000000}) == false { return 45 }
	if v2_is(bits128(P3[0, 1]), [2]u64{0xc0180775dc000000, 0xc0121fe430000000}) == false { return 46 }
	if v2_is(bits128(P3[0, 2]), [2]u64{0xc01809b5b8000000, 0xc0122468b0000000}) == false { return 47 }
	if v2_is(bits128(P3[1, 0]), [2]u64{0xc018107600000000, 0xc01215c260000000}) == false { return 48 }
	if v2_is(bits128(P3[1, 1]), [2]u64{0xc01812b7f8000000, 0xc0121a46e0000000}) == false { return 49 }
	if v2_is(bits128(P3[1, 2]), [2]u64{0xc01814f9f0000000, 0xc0121ecb60000000}) == false { return 50 }
	if v2_is(bits128(P3[2, 0]), [2]u64{0xc0181c7600000000, 0xc0120fc560000000}) == false { return 51 }
	if v2_is(bits128(P3[2, 1]), [2]u64{0xc0181eba38000000, 0xc0121449e0000000}) == false { return 52 }
	if v2_is(bits128(P3[2, 2]), [2]u64{0xc01820fe70000000, 0xc01218ce60000000}) == false { return 53 }
	S3 := M3 + N3
	// per-element checks generated below
	if v2_is(bits128(S3[0, 0]), [2]u64{0x0000000000000000, 0x4004000000000000}) == false { return 54 }
	if v2_is(bits128(S3[0, 1]), [2]u64{0xbf50000000000000, 0x4004100000000000}) == false { return 55 }
	if v2_is(bits128(S3[0, 2]), [2]u64{0xbf60000000000000, 0x4004200000000000}) == false { return 56 }
	if v2_is(bits128(S3[1, 0]), [2]u64{0x3f70000000000000, 0x4003fe0000000000}) == false { return 57 }
	if v2_is(bits128(S3[1, 1]), [2]u64{0x3f66000000000000, 0x40040e0000000000}) == false { return 58 }
	if v2_is(bits128(S3[1, 2]), [2]u64{0x3f58000000000000, 0x40041e0000000000}) == false { return 59 }
	if v2_is(bits128(S3[2, 0]), [2]u64{0x3f80000000000000, 0x4003fc0000000000}) == false { return 60 }
	if v2_is(bits128(S3[2, 1]), [2]u64{0x3f7b000000000000, 0x40040c0000000000}) == false { return 61 }
	if v2_is(bits128(S3[2, 2]), [2]u64{0x3f76000000000000, 0x40041c0000000000}) == false { return 62 }
	return 0
}

main :: proc() -> int {
	if r := matrix_complex_probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Scalar complex64/128 multiply and divide (M8.180): the oracle's
		// component formulas. Multiply mirrors lb_emit_arith's order -
		// real = a*c - b*d, imag = b*c + a*d (the imaginary add's
		// destination is b*c, which decides the NaN payload) - and
		// divide is the runtime's scaled quo_complex64/quo_complex128
		// arms, selected on abs(br) >= abs(bi). Expected patterns were
		// produced by the oracle: zeros, signed zeros, infinities,
		// distinct NaN payloads in every part, huge and subnormal
		// magnitudes (where the old naive division overflowed to NaN),
		// and a denominator with a zero component.
		"complex64_128_arith_pair",
		`package main

mk64 :: proc(r, i: u32) -> complex64 { return transmute(complex64)(u64(r) | (u64(i) << 32)) }
mk128 :: proc(r, i: u64) -> complex128 { return transmute(complex128)[2]u64{r, i} }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }

mul64 :: #force_no_inline proc(a, b: complex64) -> u64 { return bits64(a * b) }
div64 :: #force_no_inline proc(a, b: complex64) -> u64 { return bits64(a / b) }
mul128 :: #force_no_inline proc(a, b: complex128) -> [2]u64 { return bits128(a * b) }
div128 :: #force_no_inline proc(a, b: complex128) -> [2]u64 { return bits128(a / b) }

Case64 :: struct { ar, ai, br, bi: u32, mul, div: u64 }
cases64 := []Case64{
	{0x3fc00000, 0x40200000, 0x3f000000, 0xbfc00000, 0xbf80000040900000, 0x3fb33334bf99999a},
	{0x00000000, 0x00000000, 0x00000000, 0x00000000, 0x0000000000000000, 0xffc00000ffc00000},
	{0x80000000, 0x00000000, 0x00000000, 0x80000000, 0x0000000000000000, 0xffc00000ffc00000},
	{0x7f800000, 0x00000000, 0x7f800000, 0x00000000, 0xffc000007f800000, 0xffc00000ffc00000},
	{0x7fc00001, 0x7fc00002, 0x7fc00003, 0x7fc00004, 0x7fc000027fc00001, 0x7fc000027fc00001},
	{0x7fc00001, 0x3f800000, 0x7fc00003, 0x40000000, 0x7fc000037fc00001, 0x7fc000037fc00001},
	{0x3f800000, 0x7fc00002, 0x40000000, 0x7fc00004, 0x7fc000027fc00002, 0x7fc000027fc00004},
	{0x7f7fffff, 0x7f7fffff, 0x7f7fffff, 0x7f7fffff, 0x7f800000ffc00000, 0x00000000ffc00000},
	{0x00000001, 0x00000001, 0x00000001, 0x00000001, 0x0000000000000000, 0x000000003f800000},
	{0x00800000, 0x00800000, 0x00800000, 0x80800000, 0x0000000000000000, 0x3f80000000000000},
	{0x3f800000, 0xbf800000, 0x00000000, 0x3f800000, 0x3f8000003f800000, 0xbf800000bf800000},
	{0x7f800000, 0x7f800000, 0x7f800000, 0xff800000, 0xffc000007f800000, 0xffc00000ffc00000},
	{0xffc00005, 0xffc00006, 0x7fc00007, 0x7fc00008, 0xffc00006ffc00005, 0xffc00006ffc00005},
}
Case128 :: struct { ar, ai, br, bi, mul_r, mul_i, div_r, div_i: u64 }
cases128 := []Case128{
	{0x3ff8000000000000, 0x4004000000000000, 0x3fe0000000000000, 0xbff8000000000000, 0x4012000000000000, 0xbff0000000000000, 0xbff3333333333333, 0x3ff6666666666665},
	{0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0xfff8000000000000, 0xfff8000000000000},
	{0x8000000000000000, 0x0000000000000000, 0x0000000000000000, 0x8000000000000000, 0x0000000000000000, 0x0000000000000000, 0xfff8000000000000, 0xfff8000000000000},
	{0x7ff0000000000000, 0x0000000000000000, 0x7ff0000000000000, 0x0000000000000000, 0x7ff0000000000000, 0xfff8000000000000, 0xfff8000000000000, 0xfff8000000000000},
	{0x7ff8000000000001, 0x7ff8000000000002, 0x7ff8000000000003, 0x7ff8000000000004, 0x7ff8000000000001, 0x7ff8000000000002, 0x7ff8000000000001, 0x7ff8000000000002},
	{0x7ff8000000000001, 0x3ff0000000000000, 0x7ff8000000000003, 0x4000000000000000, 0x7ff8000000000001, 0x7ff8000000000003, 0x7ff8000000000001, 0x7ff8000000000003},
	{0x3ff0000000000000, 0x7ff8000000000002, 0x4000000000000000, 0x7ff8000000000004, 0x7ff8000000000002, 0x7ff8000000000002, 0x7ff8000000000004, 0x7ff8000000000002},
	{0x7fefffffffffffff, 0x7fefffffffffffff, 0x7fefffffffffffff, 0x7fefffffffffffff, 0xfff8000000000000, 0x7ff0000000000000, 0xfff8000000000000, 0x0000000000000000},
	{0x0000000000000001, 0x0000000000000001, 0x0000000000000001, 0x0000000000000001, 0x0000000000000000, 0x0000000000000000, 0x3ff0000000000000, 0x0000000000000000},
	{0x0010000000000000, 0x0010000000000000, 0x0010000000000000, 0x8010000000000000, 0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0x3ff0000000000000},
	{0x3ff0000000000000, 0xbff0000000000000, 0x0000000000000000, 0x3ff0000000000000, 0x3ff0000000000000, 0x3ff0000000000000, 0xbff0000000000000, 0xbff0000000000000},
	{0x7ff0000000000000, 0x7ff0000000000000, 0x7ff0000000000000, 0xfff0000000000000, 0x7ff0000000000000, 0xfff8000000000000, 0xfff8000000000000, 0xfff8000000000000},
	{0xfff8000000000005, 0xfff8000000000006, 0x7ff8000000000007, 0x7ff8000000000008, 0xfff8000000000005, 0xfff8000000000006, 0xfff8000000000005, 0xfff8000000000006},
}

main :: proc() -> int {
	for c, idx in cases64 {
		a := mk64(c.ar, c.ai)
		b := mk64(c.br, c.bi)
		if mul64(a, b) != c.mul { return 1 + idx }
		if div64(a, b) != c.div { return 30 + idx }
	}
	for c, idx in cases128 {
		a := mk128(c.ar, c.ai)
		b := mk128(c.br, c.bi)
		m := mul128(a, b)
		if m[0] != c.mul_r || m[1] != c.mul_i { return 60 + idx }
		q := div128(a, b)
		if q[0] != c.div_r || q[1] != c.div_i { return 90 + idx }
	}
	return 42
}`,
	},
	{
		// complex64/128 negation and equality (M8.184). Scalar negation is a
		// sign flip of both components (signed zeros and NaN payloads kept);
		// a MATRIX lane negates as 0 - a per component, which turns -0 into
		// +0 and quiets signaling NaNs (the reference's aggregate rule - it
		// differs from a scalar or an array element, both sign flips).
		// Equality compares components as IEEE floats: NaN never equals,
		// +0 equals -0, also through struct/array deep equality. Every
		// pattern below is oracle-produced.
		"complex64_neg_eq_pair",
		`package main

bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }
v2_is :: proc(got, want: [2]u64) -> bool { return got == want }

m64_is :: proc(m: matrix[2, 2]complex64, want: [4]u64) -> bool {
	return [4]u64{bits64(m[0, 0]), bits64(m[0, 1]), bits64(m[1, 0]), bits64(m[1, 1])} == want
}
m128_is :: proc(m: matrix[2, 2]complex128, want: [8]u64) -> bool {
	return [8]u64{
		bits128(m[0, 0])[0], bits128(m[0, 0])[1],
		bits128(m[0, 1])[0], bits128(m[0, 1])[1],
		bits128(m[1, 0])[0], bits128(m[1, 0])[1],
		bits128(m[1, 1])[0], bits128(m[1, 1])[1],
	} == want
}

neg_probe :: #force_no_inline proc() -> int {
	if bits64(-mk64(0x00000000, 0x00000000)) != 0x8000000080000000 { return 1 }
	if bits64(-mk64(0x80000000, 0x80000000)) != 0x0000000000000000 { return 2 }
	if bits64(-mk64(0x00000000, 0x80000000)) != 0x0000000080000000 { return 3 }
	if bits64(-mk64(0x7fa00001, 0x7fa00002)) != 0xffa00002ffa00001 { return 4 }
	if bits64(-mk64(0xffa00001, 0xffa00002)) != 0x7fa000027fa00001 { return 5 }
	if bits64(-mk64(0x3fc00000, 0xc0200000)) != 0x40200000bfc00000 { return 6 }
	if bits64(-mk64(0x7f800000, 0xff800000)) != 0x7f800000ff800000 { return 7 }
	if !v2_is(bits128(-mk128(0x0000000000000000, 0x8000000000000000)), [2]u64{0x8000000000000000, 0x0000000000000000}) { return 8 }
	if !v2_is(bits128(-mk128(0x7ff4000000000001, 0xfff4000000000002)), [2]u64{0xfff4000000000001, 0x7ff4000000000002}) { return 9 }

	M : matrix[2, 2]complex64
	M[0, 0] = mk64(0x00000000, 0x00000000)
	M[0, 1] = mk64(0x80000000, 0x40400000)
	M[1, 0] = mk64(0x7fa00001, 0xffa00002)
	M[1, 1] = mk64(0x3fc00000, 0xc0200000)
	if !m64_is(-M, [4]u64{0x0000000000000000, 0xc040000000000000, 0xffe000027fe00001, 0x40200000bfc00000}) { return 10 }
	M8 : matrix[2, 2]complex128
	M8[0, 0] = mk128(0x0000000000000000, 0x0000000000000000)
	M8[0, 1] = mk128(0x8000000000000000, 0x4008000000000000)
	M8[1, 0] = mk128(0x7ff4000000000001, 0xfff4000000000002)
	M8[1, 1] = mk128(0x3ff8000000000000, 0xc004000000000000)
	if !m128_is(-M8, [8]u64{0x0000000000000000, 0x0000000000000000, 0x0000000000000000, 0xc008000000000000, 0x7ffc000000000001, 0xfffc000000000002, 0xbff8000000000000, 0x4004000000000000}) { return 11 }
	C64 :: distinct complex64
	DM : matrix[1, 2]C64
	DM[0, 0] = C64(mk64(0x80000000, 0x00000000))
	DM[0, 1] = C64(mk64(0x7fa00001, 0x7fa00002))
	NDM := -DM
	if transmute(u64)NDM[0, 0] != 0x0000000000000000 { return 12 }
	if transmute(u64)NDM[0, 1] != 0x7fe000027fe00001 { return 13 }

	// An ARRAY negates by sign flips (like a scalar), not as 0 - a: the
	// matrix rule above must not leak into arrays.
	aa : [2]complex64
	aa[0] = mk64(0x00000000, 0x00000000)
	aa[1] = mk64(0x7fa00001, 0x7fa00002)
	naa := -aa
	if bits64(naa[0]) != 0x8000000080000000 { return 14 }
	if bits64(naa[1]) != 0xffa00002ffa00001 { return 15 }
	ab : [2]complex128
	ab[0] = mk128(0x0000000000000000, 0x8000000000000000)
	ab[1] = mk128(0x7ff4000000000001, 0x7ff4000000000002)
	nab := -ab
	if !v2_is(bits128(nab[0]), [2]u64{0x8000000000000000, 0x0000000000000000}) { return 16 }
	if !v2_is(bits128(nab[1]), [2]u64{0xfff4000000000001, 0xfff4000000000002}) { return 17 }
	return 0
}

eq_probe :: #force_no_inline proc() -> int {
	nan := mk64(0x7fc00001, 0x7fc00002)
	pz := mk64(0x00000000, 0x00000000)
	nz := mk64(0x80000000, 0x80000000)
	one := mk64(0x3fc00000, 0x40000000)
	oneb := mk64(0x3fc00000, 0x40400000)
	if nan == nan || !(nan != nan) { return 1 }
	if !(pz == nz) || pz != nz { return 2 }
	if !(one == one) || one == oneb || !(one != oneb) { return 3 }
	if mk64(0x3fc00000, 0x7fc00001) == mk64(0x3fc00000, 0x7fc00002) { return 4 }
	nan8 := mk128(0x7ff8000000000001, 0x7ff8000000000002)
	pz8 := mk128(0x0000000000000000, 0x0000000000000000)
	nz8 := mk128(0x8000000000000000, 0x8000000000000000)
	one8 := mk128(0x3ff8000000000000, 0x4000000000000000)
	one8b := mk128(0x3ff8000000000000, 0x4008000000000000)
	if nan8 == nan8 || !(nan8 != nan8) { return 5 }
	if !(pz8 == nz8) || pz8 != nz8 { return 6 }
	if !(one8 == one8) || one8 == one8b || !(one8 != one8b) { return 7 }
	S :: struct { a: int, c: complex64 }
	s1 := S{1, nan}
	s2 := S{1, nan}
	if s1 == s2 { return 8 }
	s3 := S{2, pz}
	s4 := S{2, nz}
	if !(s3 == s4) { return 9 }
	arr1 := [2]complex64{pz, one}
	arr2 := [2]complex64{nz, one}
	if !(arr1 == arr2) { return 10 }
	AS :: struct { c: complex64 }
	as1 := [2]AS{{pz}, {one}}
	as2 := [2]AS{{nz}, {one}}
	if (as1 == as2) == false { return 11 }
	return 0
}

main :: proc() -> int {
	if r := neg_probe(); r != 0 { return r }
	if r := eq_probe(); r != 0 { return r }
	return 42
}`,
	},
	{
		// Loop-carried split of a 2-word value (M8.137): `acc` is a u128
		// (Pair_Int) phi live at the loop header, both words are read at the
		// top of the body and both are rewritten by the update after the
		// pressure point, under the pressure of the 20 body values (their
		// sums are emitted twice so they stay expensive to spill). The
		// linear allocator splits acc inside the loop - register pair at
		// the header, 16-byte slot pair in the body - and restores both
		// words at the latch. This is a PAIR case, not an INTERP case: the
		// interpreter computes whole-pair u128 arithmetic on the low word
		// only, so execution proof is the compiled direct/linear/spill
		// agreement here. The constants are oracle-checked; a wrong word-0
		// or word-1 restore changes the next iteration's header reads and
		// therefore every result. acc is deliberately not read after the
		// loop: a post-loop read is reachable through the header exit
		// without passing the split store, so ra_split_victim would decline
		// the split (the M8.129 whole-segment fallback).
		"loop_carried_split_pair",
		`package main
probe :: #force_no_inline proc(seed: int) -> int {
	acc: u128 = (u128(seed + seed) << 64) + u128(seed + seed)
	out := 0
	n := 0
	for n < 40 {
		out += int(acc >> 64) + int(acc & 7)
		a00 := seed + 1
		a01 := seed + 2
		a02 := seed + 3
		a03 := seed + 4
		a04 := seed + 5
		a05 := seed + 6
		a06 := seed + 7
		a07 := seed + 8
		a08 := seed + 9
		a09 := seed + 10
		a10 := seed + 11
		a11 := seed + 12
		a12 := seed + 13
		a13 := seed + 14
		a14 := seed + 15
		a15 := seed + 16
		a16 := seed + 17
		a17 := seed + 18
		a18 := seed + 19
		a19 := seed + 20
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09
		out += a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12
		out += a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02
		out += a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15
		out += a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05
		out += a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18
		out += a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09
		out += a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12
		out += a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02
		out += a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15
		out += a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05
		out += a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18
		out += a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08
		acc += u128(out % 10007 + seed) + (u128(1) << 64)
		n += 1
	}
	return out
}
main :: proc() -> int {
	if probe(3) != 87577 { return 1 }
	if probe(0) != 68114 { return 2 }
	if probe(7) != 113492 { return 3 }
	return 42
}`,
	},
	{
		// Dynamic alloca in a loop followed by a call whose arguments do
		// not all fit in registers (M8.149): the lowered rsp must not
		// corrupt the outgoing staging or the live alloca block, and each
		// iteration's block stays readable after the call.
		"alloca_dynamic_stack_args_pair",
		`package main

import "base:intrinsics"

Wide :: struct #align(8) { a, b, c, d: u64 }

sum_many :: #force_no_inline proc(a, b, c, d, e, f, g, h: u64, p: Wide, q: u64) -> u64 {
	return a + b + c + d + e + f + g + h + p.a + p.b + p.c + p.d + q
}

probe :: #force_no_inline proc(n: int) -> int {
	total: u64
	for iter in 0 ..< 3 {
		buf := ([^]u8)(intrinsics.alloca(n + iter))
		for i in 0 ..< n + iter {
			buf[i] = u8(i + iter)
		}
		s: u64
		for i in 0 ..< n + iter {
			s += u64(buf[i])
		}
		total += sum_many(1, 2, 3, 4, 5, 6, 7, 8, Wide{10, 20, 30, 40}, 100)
		// The block must survive the call byte for byte.
		for i in 0 ..< n + iter {
			if buf[i] != u8(i + iter) { return 1 }
		}
		total += s
	}
	if total != 909 { return 2 }
	return 42
}

main :: proc() -> int {
	return probe(10)
}`,
	},
	{
		// Dynamic alloca with a runtime alignment operand in a loop
		// followed by a call whose arguments do not all fit in registers
		// (M8.169; the M8.149 corruption pattern): the runtime-aligned rsp
		// lowering plus its outgoing-area reserve must keep both the
		// stack-argument staging and the live block intact across the
		// call. Alignment values 32, 64, 96 exercise the power-of-two and
		// ceil-to-power-of-two runtime paths; checksums only, since the
		// direct emitter ignores the alignment operand.
		"alloca_runtime_align_pair",
		`package main

import "base:intrinsics"

Wide :: struct #align(8) { a, b, c, d: u64 }

sum_many :: #force_no_inline proc(a, b, c, d, e, f, g, h: u64, p: Wide, q: u64) -> u64 {
	return a + b + c + d + e + f + g + h + p.a + p.b + p.c + p.d + q
}

probe :: #force_no_inline proc(n: int) -> int {
	total: u64
	for iter in 0 ..< 3 {
		al := 32 + iter * 32
		buf := ([^]u8)(intrinsics.alloca(n + iter, al))
		for i in 0 ..< n + iter {
			buf[i] = u8(i + iter)
		}
		s: u64
		for i in 0 ..< n + iter {
			s += u64(buf[i])
		}
		total += sum_many(1, 2, 3, 4, 5, 6, 7, 8, Wide{10, 20, 30, 40}, 100)
		// The block must survive the call byte for byte.
		for i in 0 ..< n + iter {
			if buf[i] != u8(i + iter) { return 1 }
		}
		total += s
	}
	if total != 909 { return 2 }
	return 42
}

main :: proc() -> int {
	return probe(10)
}`,
	},
	{
		// 128-bit int <-> float conversions (M8.147): the SSA lowering
		// expands them to the direct emitter's exact sequences, so this
		// checks exit-code equivalence of the two compiled backends over
		// the tie/saturation/NaN edges (direct NaN semantics included).
		"i128_float_conversions",
		`package main
to_f64_u :: #force_no_inline proc(x: u128) -> f64 { return f64(x) }
to_f32_u :: #force_no_inline proc(x: u128) -> f32 { return f32(x) }
to_f64_s :: #force_no_inline proc(x: i128) -> f64 { return f64(x) }
to_f32_s :: #force_no_inline proc(x: i128) -> f32 { return f32(x) }
to_f16_s :: #force_no_inline proc(x: i128) -> f16 { return f16(x) }
to_i128 :: #force_no_inline proc(x: f64) -> i128 { return i128(x) }
to_u128 :: #force_no_inline proc(x: f64) -> u128 { return u128(x) }
to_i128_32 :: #force_no_inline proc(x: f32) -> i128 { return i128(x) }
to_i128_16 :: #force_no_inline proc(x: f16) -> i128 { return i128(x) }
main :: proc() -> int {
	if transmute(u64)to_f64_u(0x1_00000000_00000800) != 0x43f0000000000000 { return 1 }
	if transmute(u64)to_f64_u(0x1_00000000_00001800) != 0x43f0000000000002 { return 2 }
	if transmute(u64)to_f64_u(0x1fffff_ffffffff_ffffffff_ffffffff) != 0x4740000000000000 { return 3 }
	if transmute(u32)to_f32_u(0x1fffff_ffffffff_ffffffff_ffffffff) != 0x7a000000 { return 4 }
	if transmute(u64)to_f64_u(0xffffffff_ffffffff_ffffffff_ffffffff) != 0x47f0000000000000 { return 5 }
	if transmute(u32)to_f32_u(0xffffffff_ffffffff_ffffffff_ffffffff) != 0x7f800000 { return 6 }
	if transmute(u32)to_f32_u(0x10_00002fff_ffffffff_ffffffff) != 0x71800002 { return 8 }
	min128: i128 = -0x80000000_00000000_00000000_00000000
	if transmute(u64)to_f64_s(min128) != 0xc7e0000000000000 { return 9 }
	if transmute(u32)to_f32_s(min128) != 0xff000000 { return 10 }
	neg64: i128 = -0x1_00000000_00000001
	if transmute(u64)to_f64_s(neg64) != 0xc3f0000000000000 { return 11 }
	if transmute(u16)to_f16_s(neg64) != 0xfc00 { return 12 }
	if transmute(u128)to_i128(transmute(f64)0x43f0000000000001) != u128(0x1_00000000_00001000) { return 13 }
	if transmute(u128)to_i128(transmute(f64)0xc630000000010000) != u128(0xffffffef_ffffffff_00000000_00000000) { return 14 }
	if transmute(u128)to_i128(transmute(f64)0x47e0000000000000) != u128(0x7fffffffffffffff_ffffffffffffffff) { return 15 }
	if to_u128(transmute(f64)0x47f0000000000000) != u128(0xffffffff_ffffffff_ffffffff_ffffffff) { return 16 }
	if transmute(u128)to_i128(transmute(f64)0x7ff8000000000000) != u128(0x8000000000000000) { return 17 }
	if transmute(u128)to_i128(transmute(f64)0xfff8000000000000) != u128(0xffffffffffffffff_8000000000000000) { return 18 }
	if transmute(u128)to_i128_32(transmute(f32)u32(0x71800000)) != u128(0x10_00000000_00000000_00000000) { return 19 }
	if transmute(u128)to_i128_16(transmute(f16)u16(0x7bff)) != 65504 { return 20 }
	return 42
}`,
	},
	{
		// f16 -> complex/quaternion conversions (M8.181): the SSA lowering
		// widens the half through f32 and packs it as the real component
		// (the direct emitter now does the same for complex64/128; its
		// quaternion path always did). Every check compares bit patterns:
		// the expected value comes from the scalar f16 -> f32/f64
		// conversion, an independent path, and the low components must be
		// zero. Signaling NaNs are left out of the quaternion checks:
		// direct's quaternion path keeps the signaling bit while the
		// oracle (and SSA) quiet it - a pre-existing direct quirk.
		"f16_complex_quaternion_conversions",
		`package main
PATTERNS :: [?]u16{
	0x0000, 0x8000, 0x0001, 0x03FF, 0x0400, 0x3555, 0x3C00, 0x3E00,
	0xBC00, 0x7BFF, 0x7C00, 0xFC00, 0x7E00, 0x7E01, 0xFFFF,
}
main :: proc() -> int {
	for p in PATTERNS {
		h := transmute(f16)p
		want32 := f32(h)
		want64 := f64(h)
		if transmute(u32)complex32(h) != u32(p) { return 1 }
		if transmute(u64)complex64(h) != u64(transmute(u32)want32) { return 2 }
		c := complex128(h)
		if transmute(u64)real(c) != transmute(u64)want64 { return 3 }
		if transmute(u64)imag(c) != 0 { return 4 }
		q64 := quaternion64(h)
		a64 := transmute([4]f16)q64
		if transmute(u16)a64[3] != p || a64[0] != 0 || a64[1] != 0 || a64[2] != 0 { return 5 }
		q128 := quaternion128(h)
		a128 := transmute([4]f32)q128
		if transmute(u32)a128[3] != transmute(u32)want32 || a128[0] != 0 || a128[1] != 0 || a128[2] != 0 { return 6 }
		q256 := quaternion256(h)
		a256 := transmute([4]f64)q256
		if transmute(u64)a256[3] != transmute(u64)want64 || a256[0] != 0 || a256[1] != 0 || a256[2] != 0 { return 7 }
	}
	// f32/f64 -> quaternion (also newly lowered)
	q := quaternion128(f32(2.5))
	b := transmute([4]f32)q
	if transmute(u32)b[3] != 0x40200000 || b[0] != 0 || b[1] != 0 || b[2] != 0 { return 8 }
	q = quaternion128(f32(-0.0))
	b = transmute([4]f32)q
	if transmute(u32)b[3] != 0x80000000 { return 9 }
	q256 := quaternion256(f64(1e300))
	d := transmute([4]f64)q256
	if transmute(u64)d[3] != 0x7e37e43c8800759c || d[0] != 0 || d[1] != 0 || d[2] != 0 { return 10 }
	// complex -> quaternion: [imag, 0, 0, real]
	c := complex(1.5, -2.5)
	q = quaternion128(c)
	b = transmute([4]f32)q
	if transmute(u32)b[0] != 0xC0200000 || b[1] != 0 || b[2] != 0 || transmute(u32)b[3] != 0x3FC00000 { return 11 }
	q64c := quaternion64(complex64(c))
	a64c := transmute([4]f16)q64c
	if transmute(u16)a64c[0] != 0xC100 || a64c[1] != 0 || a64c[2] != 0 || transmute(u16)a64c[3] != 0x3E00 { return 12 }
	q256 = quaternion256(c)
	d = transmute([4]f64)q256
	if transmute(u64)d[0] != 0xC004000000000000 || d[1] != 0 || d[2] != 0 || transmute(u64)d[3] != 0x3FF8000000000000 { return 13 }
	return 42
}`,
	},
	{
		// Loop-carried split of a 2-word value on a conditional latch
		// (M8.144): the same pressure shape as loop_carried_split_pair,
		// but the loop is an infinite for whose tail continues
		// conditionally (`if n < 40 { continue }` then break) instead of
		// testing in the header. The linear allocator splits the u128
		// accumulator inside the loop and restores both words only on
		// the continue edge; the break edge reads the canonical slot.
		// Same constants as the header-tested shape (40 iterations),
		// oracle-checked; the direct conditional-edge trampoline the
		// rewrite appends for a bare Jcc-to-header latch is pinned by
		// the x64 unit tests.
		"loop_carried_split_pair_cond_latch",
		`package main
probe :: #force_no_inline proc(seed: int) -> int {
	acc: u128 = (u128(seed + seed) << 64) + u128(seed + seed)
	out := 0
	n := 0
	for {
		out += int(acc >> 64) + int(acc & 7)
		a00 := seed + 1
		a01 := seed + 2
		a02 := seed + 3
		a03 := seed + 4
		a04 := seed + 5
		a05 := seed + 6
		a06 := seed + 7
		a07 := seed + 8
		a08 := seed + 9
		a09 := seed + 10
		a10 := seed + 11
		a11 := seed + 12
		a12 := seed + 13
		a13 := seed + 14
		a14 := seed + 15
		a15 := seed + 16
		a16 := seed + 17
		a17 := seed + 18
		a18 := seed + 19
		a19 := seed + 20
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09
		out += a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12
		out += a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02
		out += a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15
		out += a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05
		out += a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18
		out += a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09
		out += a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12
		out += a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02
		out += a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15
		out += a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05
		out += a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18
		out += a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08
		acc += u128(out % 10007 + seed) + (u128(1) << 64)
		n += 1
		if n < 40 { continue }
		break
	}
	return out
}
main :: proc() -> int {
	if probe(3) != 87577 { return 1 }
	if probe(0) != 68114 { return 2 }
	if probe(7) != 113492 { return 3 }
	return 42
}`,
	},
	{
		// The e2e cyclic_union_deep_equal shape in a #force_no_inline probe:
		// union -> struct -> []struct/[dynamic] -> the same union. The
		// slice cycle cuts over to the per-type equality helper, and the
		// dynamic-array field compares element-wise through the same
		// helper (its header words are not the value). `main`'s dynamic
		// appends keep it on the direct emitter; the probe must SSA-emit.
		"cyclic_union_deep_equal_dyn",
		`package main
Cyc :: union { int, Agg }
Agg :: struct { name: string, items: []Cyc2, dyn: [dynamic]Cyc }
Cyc2 :: struct { n: int, v: Cyc }
probe :: #force_no_inline proc(a, b: Cyc) -> int {
	if a != b { return 1 }
	return 42
}
main :: proc() -> int {
	d1: [dynamic]Cyc
	append(&d1, Cyc(1), Cyc(Agg{name = "y"}))
	d2: [dynamic]Cyc
	append(&d2, Cyc(1), Cyc(Agg{name = "y"}))
	d3: [dynamic]Cyc
	append(&d3, Cyc(1), Cyc(Agg{name = "z"}))
	a := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}, dyn = d1})
	b := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}, dyn = d2})
	c := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 3, v = Cyc(Agg{name = "w"})}}, dyn = d1})
	d := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}}, dyn = d3})
	if probe(a, b) != 42 { return 1 }
	if probe(a, c) != 1 { return 2 }
	if probe(a, d) != 1 { return 3 }
	return 42
}`,
	},
	{
		// `m[k] or_continue` used for its value (M8.153): the found flag is
		// the or-check and the entry is the value, for both a memory-class
		// struct and a scalar. lower_or_expr had no map-Index case: it
		// checked the value itself as an aggregate error and returned
		// INVALID_VALUE, so the init blit/store consumed an out-of-range
		// operand and the pass pipeline crashed in uf_find. The OLS
		// collector shape (`sym := pkg.symbols[name] or_continue`, then a
		// `#partial switch _ in sym.value` passing sym by value).
		"map_index_or_continue_value",
		`package main
VProc :: struct { x: int }
VGroup :: struct { y: int }
Val :: union { VProc, VGroup, int }
Sym :: struct { name: string, pad: [40]u64, value: Val, z: int }
probe :: #force_no_inline proc(m: map[string]Sym, ints: map[string]int, names: []string) -> int {
	total := 0
	for name in names {
		sym := m[name] or_continue
		n := ints[name] or_continue
		total += n + sym.z
		#partial switch _ in sym.value {
		case VProc:
			total += 1
		case VGroup:
			total += 2
		}
	}
	return total
}
main :: proc() -> int {
	m := make(map[string]Sym)
	ints := make(map[string]int)
	m["a"] = Sym{name = "a", value = VProc{x = 3}, z = 10}
	m["b"] = Sym{name = "b", value = VGroup{y = 4}, z = 20}
	ints["a"] = 1
	ints["b"] = 2
	ints["c"] = 3
	if probe(m, ints, {"a", "b", "c", "missing"}) != 36 { return 1 }
	return 42
}`,
	},
	{
		// make(map[K]V, cap) reports the reserve error. The error phi's
		// incoming order must match the target block's predecessor order
		// (entry first, then the reserve call edge): with it reversed,
		// simplify_terminators dropped the reserve result instead of the
		// dead negative-path constant, so every capped make reported
		// Invalid_Argument and the map was never reserved.
		"map_make_with_capacity",
		`package main
import "core:mem"
probe :: #force_no_inline proc(cap: int) -> int {
	m: map[int]string = ---
	err: mem.Allocator_Error
	m, err = make(map[int]string, cap)
	if err != nil { return 1 + int(err) }
	m[7] = "x"
	s := m[7]
	if len(m) != 1 { return 20 }
	if s != "x" { return 21 }
	delete(m)
	return 42
}
main :: proc() -> int {
	for c in ([]int{0, 1, 64, 1000}) {
		if probe(c) != 42 { return 1 }
	}
	return 42
}`,
	},
	{
		// free/delete of a map index value: the address of a missing key is
		// null, and the direct emitter loads a zeroed header there (so the
		// payload is nothing to free). Loading the header through the null
		// address crashed the SSA build for every delete(m[missing]).
		"map_free_missing_key",
		`package main
probe :: #force_no_inline proc(n: int) -> int {
	m: map[string]string
	key := "missing"
	for i in 0 ..< n {
		delete(m[key])
	}
	if len(m) != 0 { return 1 }
	ms: map[string][]int
	delete(ms[key])
	if len(ms) != 0 { return 2 }
	md: map[string][dynamic]int
	delete(md[key])
	if len(md) != 0 { return 3 }
	return 42
}
main :: proc() -> int {
	if probe(3) != 42 { return 1 }
	return 42
}`,
	},
	{
		// Map identity equality (M8.171): a union holding a map compared
		// with nil / another union reaches the map's deep equality, which
		// the direct emitter implements as the map data pointer (word 0 of
		// the header). lower_eq_mem_check had no Map case and fell back
		// ("comparison of map[..] values", OLS census 2x). The reference
		// rejects comparing two maps directly; union equality is legal.
		"map_union_equality",
		`package main
V :: union { int, map[int]^int }
probe :: #force_no_inline proc(v: V, m: map[int]^int) -> int {
	if v == nil {
		return 1
	}
	if V(m) == v {
		return 2
	}
	return 42
}
main :: proc() -> int {
	m := make(map[int]^int)
	defer delete(m)
	p := new(int)
	defer free(p)
	m[1] = p
	if probe(m, m) != 2 { return 1 }
	empty: V
	if probe(empty, nil) != 1 { return 2 }
	if probe(5, m) != 42 { return 3 }
	return 42
}`,
	},
	{
		// Pair truncation (M8.171): indexing an array with a 2-word integer
		// index converts the index to int - a Trunc whose operand is a
		// pair. Selection declined it ("truncate of a 2-word value", synth
		// census 1x in math/big int_itoa_raw) although the interpreter
		// already computed the low word and the verifier accepts it: the
		// low word is the truncated value for both signednesses.
		"pair_trunc_index",
		`package main
probe :: #force_no_inline proc(w: u128, s: i128, tbl: [16]int) -> int {
	a := tbl[w % 16]
	b := tbl[s & 15]
	c := int(w)
	d := int(s)
	e := u64(w)
	f := int(u8(w)) + int(u16(w)) + int(u32(w))
	return a + b + c + d + int(e) + f
}
main :: proc() -> int {
	tbl: [16]int
	for i in 0 ..< 16 {
		tbl[i] = i + 1
	}
	if probe(0x1_0000_0000_0000_0005, -3, tbl) != 42 { return 1 }
	if probe(7, 7, tbl) != 8 + 8 + 7 + 7 + 7 + 21 { return 2 }
	return 42
}`,
	},
	{
		// intrinsics.unaligned_store at misaligned destinations (M8.158):
		// the checked .Unaligned_Store had no lowering case, so every
		// procedure using it (OLS census: 7 fallbacks via core:encoding
		// endian/cbor writers) declined with "unsupported expression:
		// Unaligned_Store". The direct emitter stages the value in a temp
		// object and copies its bytes with movups chunks / plain word
		// moves / a byte tail; the SSA encoder's Store/Blit forms are
		// already exactly those moves, so lowering maps to a plain store
		// (blit through a temp for memory-class values, preserving the
		// snapshot semantics when the destination aliases the source).
		// Covers a 16-byte vector at every offset 1..15, scalar widths
		// 1/2/4/8, f32/f64, endian-distinct integers, a 2-word
		// complex128, a packed complex64, an odd-size [3]u8, a [2]u64
		// aggregate, a 32-byte wide SIMD value, a one-word bit set
		// through a mismatched pointer
		// destination, and the aliasing aggregate snapshot. M8.162 adds
		// runtime-value endian forms: BE/LE scalars, u128be/i128be pairs
		// (byte-swapped high word first; regular store and load readback
		// included), f32be/f64be (and LE) floats, endian-field aggregates
		// and arrays, and BE bit sets (stored raw bytes and typed load
		// readback - the direct emitter's BE bit-set load was fixed with
		// a dedicated PAIR case, be_bitset_load).
		"unaligned_store_widths",
		`package main
import "base:intrinsics"

Vec16_Probe :: #force_no_inline proc(off: int) -> int {
	buf: [48]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: #simd[16]u8 = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
	intrinsics.unaligned_store((^#simd[16]u8)(rawptr(uintptr(&buf[0]) + uintptr(off))), v)
	if buf[off - 1] != 0xEE { return 1 }
	for j in 0 ..< 16 {
		if buf[off + j] != u8(j) { return 2 + j }
	}
	if buf[off + 16] != 0xEE { return 40 }
	return 42
}

Scalar_Probe :: #force_no_inline proc(off: int, a: u8, b: u16, c: u32, d: u64) -> int {
	buf: [48]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^u8)(base), a)
	intrinsics.unaligned_store((^u16)(rawptr(uintptr(base) + 1)), b)
	intrinsics.unaligned_store((^u32)(rawptr(uintptr(base) + 3)), c)
	intrinsics.unaligned_store((^u64)(rawptr(uintptr(base) + 7)), d)
	if buf[off] != a { return 1 }
	if buf[off + 1] != u8(b) || buf[off + 2] != u8(b >> 8) { return 2 }
	for j in 0 ..< 4 {
		if buf[off + 3 + j] != u8(c >> uint(8 * j)) { return 3 + j }
	}
	for j in 0 ..< 8 {
		if buf[off + 7 + j] != u8(d >> uint(8 * j)) { return 10 + j }
	}
	if buf[off - 1] != 0xEE || buf[off + 15] != 0xEE { return 30 }
	return 42
}

Float_Probe :: #force_no_inline proc(off: int, fb: u32, db: u64) -> int {
	buf: [48]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^f32)(base), transmute(f32)fb)
	intrinsics.unaligned_store((^f64)(rawptr(uintptr(base) + 5)), transmute(f64)db)
	for j in 0 ..< 4 {
		if buf[off + j] != u8(fb >> uint(8 * j)) { return 1 + j }
	}
	for j in 0 ..< 8 {
		if buf[off + 5 + j] != u8(db >> uint(8 * j)) { return 10 + j }
	}
	return 42
}

Endian_Probe :: #force_no_inline proc(off: int) -> int {
	buf: [48]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	// A rawptr destination: the element type need not match the value's.
	intrinsics.unaligned_store((^u8)(base), u32be(0xAABBCCDD))
	intrinsics.unaligned_store((^u8)(rawptr(uintptr(base) + 6)), u16le(0x1122))
	if buf[off] != 0xAA || buf[off + 1] != 0xBB || buf[off + 2] != 0xCC || buf[off + 3] != 0xDD { return 1 }
	if buf[off + 6] != 0x22 || buf[off + 7] != 0x11 { return 2 }
	return 42
}

// Runtime-value endian scalars (M8.162): the constant Endian_Probe above
// only exercises compile-time values; these convert runtime parameters.
EndianScalarRT_Probe :: #force_no_inline proc(off: int, a: u16, b: i32, c: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^u16be)(base), u16be(a))
	ub := transmute(u32)b
	intrinsics.unaligned_store((^i32be)(rawptr(uintptr(base) + 3)), i32be(b))
	intrinsics.unaligned_store((^u64be)(rawptr(uintptr(base) + 8)), u64be(c))
	intrinsics.unaligned_store((^u64le)(rawptr(uintptr(base) + 17)), u64le(c))
	if buf[off] != u8(a >> 8) || buf[off + 1] != u8(a) { return 1 }
	for j in 0 ..< 4 {
		if buf[off + 3 + j] != u8(ub >> uint(24 - 8 * j)) { return 2 + j }
	}
	for j in 0 ..< 8 {
		if buf[off + 8 + j] != u8(c >> uint(56 - 8 * j)) { return 10 + j }
		if buf[off + 17 + j] != u8(c >> uint(8 * j)) { return 20 + j }
	}
	return 42
}

// Big-endian 128-bit pairs (M8.162): the SSA pair store/load used to drop
// the endian swap entirely (host-order words), and the interpreter swapped
// each word without exchanging them. BE memory order is the swapped high
// word first, then the swapped low word.
EndianPair_Probe :: #force_no_inline proc(off: int, lo, hi: u64) -> int {
	buf: [96]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	v128: u128 = transmute(u128)([2]u64{lo, hi})
	intrinsics.unaligned_store((^u128be)(base), u128be(v128))
	for j in 0 ..< 8 {
		if buf[off + j] != u8(hi >> uint(56 - 8 * j)) { return 1 + j }
		if buf[off + 8 + j] != u8(lo >> uint(56 - 8 * j)) { return 10 + j }
	}
	got := intrinsics.unaligned_load((^u128be)(base))
	if u128(got) != v128 { return 30 }
	// Little-endian pair: host order, low word first.
	intrinsics.unaligned_store((^u128le)(base), u128le(v128))
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 31 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 40 + j }
	}
	// A regular (non-intrinsic) store of the BE pair must agree.
	p := (^u128be)(rawptr(uintptr(base) + 20))
	p^ = u128be(v128)
	for j in 0 ..< 8 {
		if buf[off + 20 + j] != u8(hi >> uint(56 - 8 * j)) { return 50 + j }
		if buf[off + 28 + j] != u8(lo >> uint(56 - 8 * j)) { return 60 + j }
	}
	if u128(p^) != v128 { return 70 }
	// Negative i128be, computed at runtime: hi word all ones, low word
	// 0xFFFFFFFFFFFFCFC7 -12345.
	intrinsics.unaligned_store((^i128be)(rawptr(uintptr(base) + 40)), i128be(i128(-12345)))
	for j in 0 ..< 8 {
		if buf[off + 40 + j] != 0xFF { return 71 + j }
	}
	for j in 0 ..< 6 {
		if buf[off + 48 + j] != 0xFF { return 80 + j }
	}
	if buf[off + 54] != 0xCF || buf[off + 55] != 0xC7 { return 90 }
	neg := intrinsics.unaligned_load((^i128be)(rawptr(uintptr(base) + 40)))
	if i128(neg) != i128(-12345) { return 91 }
	return 42
}

// Big-endian floats (M8.162): f32be/f64be values are byte-swapped in
// memory. The SSA float store/load never swapped, nor did the
// interpreter, nor did the direct emitter's unaligned float store.
EndianFloat_Probe :: #force_no_inline proc(off: int, fb: u32, db: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^f32be)(base), f32be(transmute(f32)fb))
	intrinsics.unaligned_store((^f64be)(rawptr(uintptr(base) + 5)), f64be(transmute(f64)db))
	intrinsics.unaligned_store((^f32le)(rawptr(uintptr(base) + 14)), f32le(transmute(f32)fb))
	intrinsics.unaligned_store((^f64le)(rawptr(uintptr(base) + 19)), f64le(transmute(f64)db))
	for j in 0 ..< 4 {
		if buf[off + j] != u8(fb >> uint(24 - 8 * j)) { return 1 + j }
		if buf[off + 14 + j] != u8(fb >> uint(8 * j)) { return 10 + j }
	}
	for j in 0 ..< 8 {
		if buf[off + 5 + j] != u8(db >> uint(56 - 8 * j)) { return 20 + j }
		if buf[off + 19 + j] != u8(db >> uint(8 * j)) { return 30 + j }
	}
	g32 := intrinsics.unaligned_load((^f32be)(base))
	if transmute(u32)f32(g32) != fb { return 40 }
	g64 := intrinsics.unaligned_load((^f64be)(rawptr(uintptr(base) + 5)))
	if transmute(u64)f64(g64) != db { return 41 }
	// Regular BE float variables hold swapped bytes too.
	w32: f32be = f32be(transmute(f32)fb)
	w64: f64be = f64be(transmute(f64)db)
	r32 := transmute(^[4]u8)(&w32)
	r64 := transmute(^[8]u8)(&w64)
	for j in 0 ..< 4 {
		if r32[j] != u8(fb >> uint(24 - 8 * j)) { return 42 + j }
	}
	for j in 0 ..< 8 {
		if r64[j] != u8(db >> uint(56 - 8 * j)) { return 50 + j }
	}
	if transmute(u32)f32(w32) != fb || transmute(u64)f64(w64) != db { return 60 }
	return 42
}

// Endian fields inside memory-class aggregates (M8.162): the aggregate's
// memory bytes are the fields' endian encodings (the u128be field goes
// through the pair store). Also BE bit sets: stored raw bytes and typed
// load readback (the direct emitter's BE bit-set load used to index the
// BE memory image little-endianly; see be_bitset_load).
EndianAgg_Probe :: #force_no_inline proc(off: int, lo, hi: u64, x: u32) -> int {
	buf: [128]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	v128: u128 = transmute(u128)([2]u64{lo, hi})
	v := AggBE{a = u128be(v128), b = u32be(x)}
	intrinsics.unaligned_store((^AggBE)(base), v)
	for j in 0 ..< 8 {
		if buf[off + j] != u8(hi >> uint(56 - 8 * j)) { return 1 + j }
		if buf[off + 8 + j] != u8(lo >> uint(56 - 8 * j)) { return 10 + j }
	}
	for j in 0 ..< 4 {
		if buf[off + 16 + j] != u8(x >> uint(24 - 8 * j)) { return 20 + j }
	}
	// Pair-element array of BE values.
	arr := [2]u128be{u128be(v128), u128be(v128)}
	intrinsics.unaligned_store((^[2]u128be)(rawptr(uintptr(base) + 24)), arr)
	for e in 0 ..< 2 {
		for j in 0 ..< 8 {
			if buf[off + 24 + e * 16 + j] != u8(hi >> uint(56 - 8 * j)) { return 30 + e * 8 + j }
			if buf[off + 24 + e * 16 + 8 + j] != u8(lo >> uint(56 - 8 * j)) { return 50 + e * 8 + j }
		}
	}
	// BE bit sets: raw stored bytes and typed load readback.
	bs16: BS16BE = {.A, .Z}
	intrinsics.unaligned_store((^BS16BE)(rawptr(uintptr(base) + 60)), bs16)
	if buf[off + 60] != 0 || buf[off + 71] != 0 || buf[off + 72] != 2 || buf[off + 75] != 1 { return 70 }
	bs4: BS4BE = {.A, .Z}
	intrinsics.unaligned_store((^BS4BE)(rawptr(uintptr(base) + 80)), bs4)
	if buf[off + 80] != 2 || buf[off + 81] != 0 || buf[off + 82] != 0 || buf[off + 83] != 1 { return 71 }
	got16 := intrinsics.unaligned_load((^BS16BE)(rawptr(uintptr(base) + 60)))
	if .A not_in got16 || .Z not_in got16 || .B in got16 { return 72 }
	got4 := intrinsics.unaligned_load((^BS4BE)(rawptr(uintptr(base) + 80)))
	if .A not_in got4 || .Z not_in got4 || .B in got4 { return 73 }
	if .A not_in bs16 || .Z not_in bs16 || .A not_in bs4 || .Z not_in bs4 { return 74 }
	return 42
}

Pair_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64, cb: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	// complex128 (Pair_Float) rather than u128: the direct emitter's
	// I128 unaligned-store path drops the high word (pre-existing bug,
	// verified against the oracle; the SSA pair store matches the
	// oracle), so a u128 case cannot be a direct==SSA PAIR case yet.
	v: complex128 = transmute(complex128)([2]u64{lo, hi})
	intrinsics.unaligned_store((^complex128)(base), v)
	intrinsics.unaligned_store((^complex64)(rawptr(uintptr(base) + 17)), transmute(complex64)cb)
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 1 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	for j in 0 ..< 8 {
		if buf[off + 17 + j] != u8(cb >> uint(8 * j)) { return 20 + j }
	}
	return 42
}

Agg :: struct { a, b: u32 }
Mode :: enum { Read, Write, Exec, Seek, Trunc, Append, Create, Temp }
BS :: bit_set[Mode; u8]
Letters :: enum { A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q, R, S, T, U, V, W, X, Y, Z }
AggBE :: struct { a: u128be, b: u32be }
BS16BE :: bit_set[Letters; u128be]
BS4BE :: bit_set[Letters; u32be]

Agg_Probe :: #force_no_inline proc(off: int) -> int {
	buf: [128]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^[3]u8)(base), [3]u8{7, 8, 9})
	intrinsics.unaligned_store((^[2]u64)(rawptr(uintptr(base) + 4)), [2]u64{0x1122334455667788, 0x99AABBCCDDEEFF00})
	w: #simd[32]u8 = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31}
	intrinsics.unaligned_store((^#simd[32]u8)(rawptr(uintptr(base) + 21)), w)
	intrinsics.unaligned_store((^u8)(rawptr(uintptr(base) + 54)), BS{.Read, .Exec})
	if buf[off] != 7 || buf[off + 1] != 8 || buf[off + 2] != 9 { return 1 }
	if buf[off + 4] != 0x88 || buf[off + 11] != 0x11 || buf[off + 12] != 0x00 || buf[off + 19] != 0x99 { return 2 }
	for j in 0 ..< 32 {
		if buf[off + 21 + j] != u8(j) { return 3 + j }
	}
	got := intrinsics.unaligned_load((^BS)(rawptr(uintptr(base) + 54)))
	if .Read not_in got || .Exec not_in got || .Write in got { return 40 }
	// Aliasing snapshot: the destination overlaps the source object; the
	// direct emitter copies from a staged temp, so the result is the
	// original bytes, not a forward-copy smear.
	sp := (^Agg)(&buf[2])
	sp^ = Agg{a = 0x11223344, b = 0x55667788}
	intrinsics.unaligned_store((^Agg)(&buf[5]), sp^)
	want := [8]u8{0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55}
	for j in 0 ..< 8 {
		if buf[5 + j] != want[j] { return 50 + j }
	}
	return 42
}

main :: proc() -> int {
	for off in 1 ..= 15 {
		if Vec16_Probe(off) != 42 { return 100 + off }
	}
	if Scalar_Probe(1, 0x5A, 0xBEEF, 0xAABBCCDD, 0x1122334455667788) != 42 { return 1 }
	if Scalar_Probe(5, 0x00, 0x0001, 0x00000002, 0xFF00000000000000) != 42 { return 2 }
	if Float_Probe(3, 0x40200000, 0xC00C000000000000) != 42 { return 3 }
	if Float_Probe(6, 0x7F7FFFFF, 0x3FF0000000000000) != 42 { return 4 }
	if Endian_Probe(1) != 42 { return 5 }
	if Endian_Probe(3) != 42 { return 6 }
	if EndianScalarRT_Probe(3, 0x1122, -0x01020304, 0x0102030405060708) != 42 { return 13 }
	if EndianPair_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 14 }
	if EndianPair_Probe(3, 0x8000000000000001, 0x00000000000000FF) != 42 { return 15 }
	if EndianFloat_Probe(2, 0x40200000, 0xC00C000000000000) != 42 { return 16 }
	if EndianFloat_Probe(6, 0x7F7FFFFF, 0x3FF0000000000000) != 42 { return 17 }
	if EndianAgg_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210, 0xAABBCCDD) != 42 { return 18 }
	if Pair_Probe(3, 0x0123456789ABCDEF, 0xFEDCBA9876543210, 0xC02000003FC00000) != 42 { return 7 }
	if Agg_Probe(2) != 42 { return 8 }
	if Agg_Probe(7) != 42 { return 9 }
	return 42
}`,
	},
	{
		// Typed BE bit-set loads in the direct emitter (found by the
		// M8.162 probes, which asserted stored bytes only): membership
		// indexed the BE memory image little-endianly, one-word register
		// parameters were spilled host-order into BE slots, pair stack
		// arguments keyed the swap off the bit set's own (zero) endian
		// flag, and 16-byte binary-op results came back byte-swapped.
		// Stored bytes were already correct everywhere. Covers every
		// scalar BE backing width (2/4/8/16 bytes; 1-byte backings have
		// no BE form and serve as the LE control), distinct sets over
		// them, pointer loads of hand-built BE bytes, parameter and
		// return boundaries, binary-op results stored to variables, a
		// memory-class wide set over [4]u64be (membership only here: the
		// reference itself indexes array-backed BE images LE-ly for
		// `in`; raw-byte and global assertions for array backings are in
		// be_bitset_globals), and LE controls. Oracle-verified for the
		// scalar forms.
		"be_bitset_load",
		`package main

Letters :: enum {A,B,C,D,E,F,G,H,I,J,K,L,M,N,O,P,Q,R,S,T,U,V,W,X,Y,Z}
Small :: enum {A,B,C,D,E,F,G,H}
BS1 :: bit_set[Small; u8]
BS2BE :: bit_set[Small; u16be]
BS4BE :: bit_set[Letters; u32be]
BS8BE :: bit_set[Letters; u64be]
BS16BE :: bit_set[Letters; u128be]
BS4LE :: bit_set[Letters; u32le]
BS16LE :: bit_set[Letters; u128le]
DBS4 :: distinct bit_set[Letters; u32be]
DBS16 :: distinct bit_set[Letters; u128be]
WideBE :: bit_set[0..<200; [4]u64be]

scan4 :: #force_no_inline proc(bs: BS4BE) -> int {
	if .A not_in bs || .Z not_in bs || .B in bs { return 1 }
	if bs != (BS4BE{.A, .Z}) { return 2 }
	return 42
}
scanD4 :: #force_no_inline proc(bs: DBS4) -> int {
	if .A not_in bs || .Z not_in bs || .B in bs { return 3 }
	return 42
}
scan16 :: #force_no_inline proc(bs: BS16BE) -> int {
	if .A not_in bs || .Z not_in bs || .B in bs { return 4 }
	if bs != (BS16BE{.A, .Z}) { return 5 }
	return 42
}
scanD16 :: #force_no_inline proc(bs: DBS16) -> int {
	if .A not_in bs || .Z not_in bs { return 6 }
	return 42
}
scanW :: #force_no_inline proc(bs: WideBE) -> int {
	if 0 not_in bs || 9 not_in bs || 64 not_in bs || 199 not_in bs || 1 in bs { return 7 }
	return 42
}
get4 :: #force_no_inline proc() -> BS4BE { return {.A, .Z} }
get16 :: #force_no_inline proc() -> BS16BE { return {.A, .Z} }
getD4 :: #force_no_inline proc() -> DBS4 { return {.A, .Z} }

Local_Probe :: #force_no_inline proc() -> int {
	a1: BS1 = {.A, .F}
	if .A not_in a1 || .F not_in a1 || .B in a1 { return 11 }
	a2: BS2BE = {.A, .F}
	if .A not_in a2 || .F not_in a2 || .B in a2 { return 12 }
	a4: BS4BE = {.A, .Z}
	if .A not_in a4 || .Z not_in a4 || .B in a4 { return 13 }
	a8: BS8BE = {.A, .Z}
	if .A not_in a8 || .Z not_in a8 { return 14 }
	a16: BS16BE = {.A, .Z}
	if .A not_in a16 || .Z not_in a16 { return 15 }
	d4: DBS4 = {.A, .Z}
	if .A not_in d4 || .Z not_in d4 { return 16 }
	d16: DBS16 = {.A, .Z}
	if .A not_in d16 || .Z not_in d16 { return 17 }
	// Binary-op results stored to variables (pair path included).
	u16: BS16BE = {.A} | {.Z}
	if .A not_in u16 || .Z not_in u16 || .B in u16 { return 18 }
	raw16 := transmute(^[16]u8)(&u16)
	if raw16[12] != 2 || raw16[15] != 1 || raw16[0] != 0 { return 19 }
	i16: BS16BE = {.A, .Z} & {.Z}
	if .A in i16 || .Z not_in i16 { return 20 }
	u4: BS4BE = {.A} | {.Z}
	if .A not_in u4 || .Z not_in u4 { return 21 }
	raw4 := transmute(^[4]u8)(&u4)
	if raw4[0] != 2 || raw4[3] != 1 { return 22 }
	// Transmute from a runtime BE int value.
	v: u32 = 0x02000001
	t4 := transmute(BS4BE)(u32be(v))
	if .A not_in t4 || .Z not_in t4 { return 23 }
	// LE controls.
	l4: BS4LE = {.A, .Z}
	if .A not_in l4 || .Z not_in l4 { return 24 }
	l16: BS16LE = {.A, .Z}
	if .A not_in l16 || .Z not_in l16 { return 25 }
	// Wide memory-class set over [4]u64be.
	w: WideBE = {0, 9, 64, 199}
	if 0 not_in w || 9 not_in w || 64 not_in w || 199 not_in w || 1 in w { return 26 }
	wu := w | WideBE{1}
	if 1 not_in wu || 9 not_in wu { return 27 }
	if scanW(w) != 42 { return 28 }
	return 42
}

Ptr_Probe :: #force_no_inline proc(v: u32) -> int {
	// Hand-built BE bytes for bits {A=0, Z=25}: 02 00 00 01.
	buf4: [4]u8 = {u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)}
	bs4 := (^BS4BE)(&buf4[0])^
	if .A not_in bs4 || .Z not_in bs4 || .B in bs4 { return 31 }
	buf16: [16]u8
	for i in 0 ..< 16 { buf16[i] = 0 }
	buf16[12] = u8(v >> 24)
	buf16[13] = u8(v >> 16)
	buf16[14] = u8(v >> 8)
	buf16[15] = u8(v)
	bs16 := (^BS16BE)(&buf16[0])^
	if .A not_in bs16 || .Z not_in bs16 { return 32 }
	d16 := (^DBS16)(&buf16[0])^
	if .A not_in d16 || .Z not_in d16 { return 33 }
	// LE control: hand-built LE bytes 01 00 00 02.
	bufle: [4]u8 = {1, 0, 0, 2}
	bsle := (^BS4LE)(&bufle[0])^
	if .A not_in bsle || .Z not_in bsle { return 34 }
	buf2: [2]u8 = {0x00, 0x21}
	bs2 := (^BS2BE)(&buf2[0])^
	if .A not_in bs2 || .F not_in bs2 { return 35 }
	return 42
}

main :: proc() -> int {
	if Local_Probe() != 42 { return 1 }
	if Ptr_Probe(0x02000001) != 42 { return 2 }
	bs4: BS4BE = {.A, .Z}
	if scan4(bs4) != 42 { return 3 }
	d4: DBS4 = {.A, .Z}
	if scanD4(d4) != 42 { return 4 }
	bs16: BS16BE = {.A, .Z}
	if scan16(bs16) != 42 { return 5 }
	d16: DBS16 = {.A, .Z}
	if scanD16(d16) != 42 { return 6 }
	if scan4(get4()) != 42 { return 7 }
	if scan16(get16()) != 42 { return 8 }
	if scanD4(getD4()) != 42 { return 9 }
	r4 := get4()
	if .A not_in r4 || .Z not_in r4 { return 10 }
	r16 := get16()
	if .A not_in r16 || .Z not_in r16 { return 11 }
	return 42
}`,
	},
	{
		// BE bit-set globals and array-backed shapes in the SSA backend
		// (M8.169): the shared module builder already permutes global/TLS
		// images, but SSA loads of array-backed sets read the BE image
		// little-endianly (membership always false) and SSA stores wrote
		// host-order bytes to locals/globals/struct fields, so raw bytes
		// diverged from the direct emitter. Covers scalar BE globals
		// (membership/raw; BS8BE equality excluded - the direct emitter's
		// full-width chunk swap ORs host|BE and answers eq wrong there),
		// array-backed word/pair/wide globals (raw bytes are per-element
		// BE in both backends), struct/array/union/distinct/TLS fields,
		// runtime stores to globals, hand-built BE pointer loads, wide
		// complement/binary results, and stack-passed parameters. The
		// reference compiler indexes array-backed BE images LE-ly for
		// `in` (membership differs there by design; raw bytes agree).
		"be_bitset_globals",
		`package main

Letters :: enum {A,B,C,D,E,F,G,H,I,J,K,L,M,N,O,P,Q,R,S,T,U,V,W,X,Y,Z}
Small :: enum {A,B,C,D,E,F,G,H}
BS2BE :: bit_set[Small; u16be]
BS4BE :: bit_set[Letters; u32be]
BS8BE :: bit_set[Letters; u64be]
BS16BE :: bit_set[Letters; u128be]
DBS4 :: distinct bit_set[Letters; u32be]
ArrBE :: bit_set[Letters; [2]u16be]
DArrBE :: distinct bit_set[Letters; [2]u16be]
Arr12 :: bit_set[0..<90; [3]u32be]
Arr10 :: bit_set[0..<70; [5]u16be]
Arr16 :: bit_set[0..<100; [2]u64be]
WideBE :: bit_set[0..<200; [4]u64be]
DWide :: distinct bit_set[0..<200; [4]u64be]

Holder :: struct { bs: BS4BE, n: u32 }
HolderW :: struct { w: WideBE, n: u32 }
Arr6U :: bit_set[0..<40; [3]u16be]
U :: union { u32, Arr6U }

g2: BS2BE = {.A, .F}
g4: BS4BE = {.A, .Z}
g8: BS8BE = {.A, .Z}
g16: BS16BE = {.A, .Z}
gd4: DBS4 = {.A, .Z}
ga: ArrBE = {.A, .Z}
gda: DArrBE = {.A, .Z}
ga12: Arr12 = {0, 9, 64, 89}
ga10: Arr10 = {0, 9, 64, 69}
ga16: Arr16 = {0, 9, 64, 99}
gw: WideBE = {0, 9, 64, 199}
gdw: DWide = {0, 64}
g_holder: Holder = {bs = {.A, .Z}, n = 7}
g_holderw: HolderW = {w = {0, 64}, n = 9}
g_arr: [2]BS4BE = {{.A, .Z}, {.B}}
g_arrw: [2]WideBE = {{0, 9}, {64}}
gu: U = Arr6U{0, 9, 39}

@(thread_local)
gt4: BS4BE
@(thread_local)
gtw: WideBE

scanA :: #force_no_inline proc(bs: ArrBE) -> int {
	if .A not_in bs || .Z not_in bs || .B in bs || bs != (ArrBE{.A, .Z}) { return 1 }
	return 42
}
scan12 :: #force_no_inline proc(bs: Arr12) -> int {
	if 0 not_in bs || 9 not_in bs || 64 not_in bs || 89 not_in bs || bs != (Arr12{0, 9, 64, 89}) { return 2 }
	return 42
}
scan16A :: #force_no_inline proc(bs: Arr16) -> bool {
	return 0 in bs && 9 in bs && 64 in bs && 99 in bs && 1 not_in bs
}
scanW :: #force_no_inline proc(bs: WideBE) -> int {
	if 0 not_in bs || 9 not_in bs || 64 not_in bs || 199 not_in bs || 1 in bs || bs != (WideBE{0, 9, 64, 199}) { return 3 }
	return 42
}
get12 :: #force_no_inline proc() -> Arr12 { return {0, 9, 64, 89} }
get10 :: #force_no_inline proc() -> Arr10 { return {0, 9, 64, 69} }

stacky4 :: #force_no_inline proc(a,b,c,d,e,f,g,h,i: u64, bs: BS4BE) -> int {
	if a+b+c+d+e+f+g+h+i != 45 || .A not_in bs || .Z not_in bs { return 4 }
	return 42
}
stackyA :: #force_no_inline proc(a,b,c,d,e,f,g,h,i: u64, bs: ArrBE) -> int {
	if a+b+c+d+e+f+g+h+i != 45 { return 5 }
	return scanA(bs)
}
stacky12 :: #force_no_inline proc(a,b,c,d,e,f,g,h,i: u64, bs: Arr12) -> int {
	if a+b+c+d+e+f+g+h+i != 45 { return 6 }
	return scan12(bs)
}
stacky16A :: #force_no_inline proc(a,b,c,d,e,f,g,h,i: u64, bs: Arr16) -> int {
	if a+b+c+d+e+f+g+h+i != 45 || !scan16A(bs) { return 7 }
	return 42
}
stackyW :: #force_no_inline proc(a,b,c,d,e,f,g,h,i: u64, bs: WideBE) -> int {
	if a+b+c+d+e+f+g+h+i != 45 { return 8 }
	return scanW(bs)
}

main :: proc() -> int {
	// Scalar BE globals: membership and raw BE bytes.
	if .A not_in g2 || .F not_in g2 { return 10 }
	if .A not_in g4 || .Z not_in g4 || g4 != (BS4BE{.A, .Z}) { return 11 }
	if .A not_in g8 || .Z not_in g8 { return 12 }
	if .A not_in g16 || .Z not_in g16 || g16 != (BS16BE{.A, .Z}) { return 13 }
	if .A not_in gd4 || .Z not_in gd4 { return 14 }
	rg8 := transmute(^[8]u8)(&g8)
	if rg8[4] != 2 || rg8[7] != 1 || rg8[0] != 0 { return 15 }
	// Array-backed globals: membership, equality (where the direct
	// emitter's word swaps are exact), and per-element BE raw bytes.
	if scanA(ga) != 42 { return 16 }
	if .A not_in gda || .Z not_in gda { return 17 }
	if scan12(ga12) != 42 { return 18 }
	if 0 not_in ga10 || 9 not_in ga10 || 64 not_in ga10 || 69 not_in ga10 || ga10 != (Arr10{0, 9, 64, 69}) { return 19 }
	if !scan16A(ga16) { return 20 }
	if scanW(gw) != 42 { return 21 }
	if 0 not_in gdw || 64 not_in gdw { return 22 }
	rga := transmute(^[4]u8)(&ga)
	if rga[0] != 0 || rga[1] != 1 || rga[2] != 2 || rga[3] != 0 { return 23 }
	rgw := transmute(^[32]u8)(&gw)
	if rgw[0] != 0 || rgw[6] != 2 || rgw[7] != 1 || rgw[15] != 1 || rgw[31] != 0x80 { return 24 }
	rgdw := transmute(^[32]u8)(&gdw)
	if rgdw[7] != 1 || rgdw[15] != 1 { return 25 }
	rg12 := transmute(^[12]u8)(&ga12)
	if rg12[2] != 2 || rg12[3] != 1 || rg12[8] != 2 || rg12[11] != 1 { return 26 }
	rg10 := transmute(^[10]u8)(&ga10)
	if rg10[0] != 2 || rg10[1] != 1 || rg10[8] != 0 || rg10[9] != 0x21 { return 27 }
	rg16 := transmute(^[16]u8)(&ga16)
	if rg16[6] != 2 || rg16[7] != 1 || rg16[11] != 8 || rg16[15] != 1 || rg16[0] != 0 { return 28 }
	// Struct/array/union field globals.
	if .A not_in g_holder.bs || .Z not_in g_holder.bs || g_holder.n != 7 { return 29 }
	if 0 not_in g_holderw.w || 64 not_in g_holderw.w || g_holderw.n != 9 { return 30 }
	rhw := transmute(^[36]u8)(&g_holderw)
	if rhw[7] != 1 || rhw[15] != 1 { return 31 }
	if .A not_in g_arr[0] || .Z not_in g_arr[0] || .B not_in g_arr[1] || .A in g_arr[1] { return 32 }
	if 0 not_in g_arrw[0] || 9 not_in g_arrw[0] || 64 in g_arrw[0] || 64 not_in g_arrw[1] || 0 in g_arrw[1] { return 33 }
	gubs := gu.(Arr6U)
	if 0 not_in gubs || 9 not_in gubs || 39 not_in gubs { return 34 }
	rgu := transmute(^[8]u8)(&gu)
	if rgu[0] != 2 || rgu[1] != 1 || rgu[5] != 0x80 { return 35 }
	// TLS globals (assigned at runtime; TLS cannot be initialized).
	gt4 = {.A, .Z}
	gtw = {0, 64}
	if .A not_in gt4 || .Z not_in gt4 { return 36 }
	rt4 := transmute(^[4]u8)(&gt4)
	if rt4[0] != 2 || rt4[3] != 1 { return 37 }
	if 0 not_in gtw || 64 not_in gtw { return 38 }
	rtw := transmute(^[32]u8)(&gtw)
	if rtw[7] != 1 || rtw[15] != 1 || rtw[0] != 0 { return 39 }
	// Runtime stores to globals write the BE image.
	g4 = {.B, .C}
	if .B not_in g4 || .C not_in g4 || .A in g4 { return 40 }
	rg4 := transmute(^[4]u8)(&g4)
	if rg4[0] != 0 || rg4[3] != 6 { return 41 }
	gw = {1, 65}
	if 1 not_in gw || 65 not_in gw || 0 in gw { return 42 }
	rgw2 := transmute(^[32]u8)(&gw)
	if rgw2[7] != 2 || rgw2[15] != 2 || rgw2[0] != 0 { return 43 }
	ga = {.B}
	if .B not_in ga || .A in ga { return 44 }
	rga2 := transmute(^[4]u8)(&ga)
	if rga2[0] != 0 || rga2[1] != 2 { return 45 }
	g_holder.bs = {.B}
	if .B not_in g_holder.bs || .A in g_holder.bs || g_holder.n != 7 { return 46 }
	// Wide complement and binary results keep the BE image.
	cw := ~WideBE{0, 9, 64, 199}
	if 1 not_in cw || 2 not_in cw || 0 in cw || 199 in cw { return 47 }
	rcw := transmute(^[32]u8)(&cw)
	if rcw[6] != 0xfd || rcw[7] != 0xfe || rcw[31] != 0x7f { return 48 }
	bu := WideBE{0, 9, 64, 199} | WideBE{1}
	if 0 not_in bu || 1 not_in bu || 64 not_in bu { return 49 }
	rbu := transmute(^[32]u8)(&bu)
	if rbu[7] != 3 || rbu[15] != 1 { return 50 }
	// Hand-built BE pointer loads (wide and pair<16).
	bufw: [32]u8
	bufw[6] = 2; bufw[7] = 1; bufw[15] = 1
	hw := (^WideBE)(&bufw[0])^
	if 0 not_in hw || 9 not_in hw || 64 not_in hw || 1 in hw { return 51 }
	buf12: [12]u8 = {0, 0, 2, 1, 0, 0, 0, 0, 2, 0, 0, 1}
	h12 := (^Arr12)(&buf12[0])^
	if 0 not_in h12 || 9 not_in h12 || 64 not_in h12 || 89 not_in h12 { return 52 }
	// Locals, returns, and stack-passed parameters.
	l12: Arr12 = {0, 9, 64, 89}
	rl12 := transmute(^[12]u8)(&l12)
	if rl12[3] != 1 || rl12[8] != 2 { return 53 }
	if scan12(get12()) != 42 { return 54 }
	if get10() != (Arr10{0, 9, 64, 69}) { return 55 }
	if stacky4(1,2,3,4,5,6,7,8,9, {.A, .Z}) != 42 { return 56 }
	if stackyA(1,2,3,4,5,6,7,8,9, {.A, .Z}) != 42 { return 57 }
	if stacky12(1,2,3,4,5,6,7,8,9, {0, 9, 64, 89}) != 42 { return 58 }
	if stacky16A(1,2,3,4,5,6,7,8,9, {0, 9, 64, 99}) != 42 { return 59 }
	if stackyW(1,2,3,4,5,6,7,8,9, {0, 9, 64, 199}) != 42 { return 60 }
	return 42
}`,
	},
	{
		// The pclmulqdq intrinsic wrapper (_mm_clmulepi64_si128, and the
		// crc32 fold built on it) selects to Vec_Pclmulqdq in the SSA
		// backend (M8.146): every imm8 half selection, the fold xor, and
		// core:hash crc32 (hardware fold path, seeded splits and the copy
		// form) agree with a software carry-less multiply and with the
		// direct emitter. PAIR only: the interpreter does not execute
		// the instruction.
		"pclmulqdq_crc32_fold",
		`package main
import x86 "core:simd/x86"
import "core:hash"

clmul64 :: proc(a, b: u64) -> (lo, hi: u64) {
	p: u128 = 0
	aa: u128 = u128(a)
	bb := b
	for bb != 0 {
		if bb & 1 != 0 { p ~= aa }
		aa <<= 1
		bb >>= 1
	}
	return u64(p), u64(p >> 64)
}

@(enable_target_feature="sse2,pclmul")
cl00 :: proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_clmulepi64_si128(a, b, 0x00) }
@(enable_target_feature="sse2,pclmul")
cl01 :: proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_clmulepi64_si128(a, b, 0x01) }
@(enable_target_feature="sse2,pclmul")
cl10 :: proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_clmulepi64_si128(a, b, 0x10) }
@(enable_target_feature="sse2,pclmul")
cl11 :: proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_clmulepi64_si128(a, b, 0x11) }
@(enable_target_feature="sse2,pclmul")
fold128 :: proc(x, k: x86.__m128i) -> x86.__m128i {
	return x86._mm_xor_si128(x86._mm_clmulepi64_si128(x, k, 0x00), x86._mm_clmulepi64_si128(x, k, 0x11))
}

check4 :: proc(got: x86.__m128i, glo, ghi: u64, code: int) -> int {
	g := transmute(#simd[2]u64)got
	ga := transmute([2]u64)g
	if ga[0] != glo || ga[1] != ghi { return code }
	return 42
}

probe :: #force_no_inline proc() -> int {
	cases := [][2]u64{{0, 0}, {1, 1}, {0xffffffffffffffff, 0xffffffffffffffff}, {0x0123456789abcdef, 0xfedcba9876543210}, {0x8000000000000000, 3}, {6, 7}, {0xdeadbeefcafe, 0x123456789}}
	for c in cases {
		a := x86.__m128i{i64(c[0]), i64(c[1])}
		b := x86.__m128i{i64(c[1]), i64(c[0])}
		llo, lhi := clmul64(c[0], c[1])
		hlo, hhi := clmul64(c[1], c[0])
		dlo, dhi := clmul64(c[0], c[0])
		elo, ehi := clmul64(c[1], c[1])
		if r := check4(cl00(a, b), llo, lhi, 11); r != 42 { return r }
		if r := check4(cl01(a, b), elo, ehi, 12); r != 42 { return r }
		if r := check4(cl10(a, b), dlo, dhi, 13); r != 42 { return r }
		if r := check4(cl11(a, b), hlo, hhi, 14); r != 42 { return r }
		if r := check4(fold128(a, b), llo ~ hlo, lhi ~ hhi, 16); r != 42 { return r }
	}
	return 42
}

main :: proc() -> int {
	if r := probe(); r != 42 { return r }
	if hash.crc32(transmute([]byte)string("123456789")) != 0xCBF43926 { return 3 }
	data: [600]byte
	for i in 0 ..< len(data) { data[i] = byte(i * 37 + 11) }
	if hash.crc32(data[123:], hash.crc32(data[:123])) != hash.crc32(data[:]) { return 4 }
	dst: [600]byte
	if hash.crc32_copy(dst[:], data[:]) != hash.crc32(data[:]) { return 5 }
	for i in 0 ..< len(data) { if dst[i] != data[i] { return 6 } }
	return 42
}`,
	},
	{
		// The scalar SSE4.2 crc32 widths, SSSE3 pshufb with a runtime
		// index vector, and SSE2 cvtsd2ss intrinsics select in SSA
		// (M8.155): crc32 checks against a bitwise CRC32C reference at
		// every width and the known "123456789" vector, pshufb against a
		// byte-wise software shuffle (including 0x80 zeroing), cvtsd2ss
		// lane-preservation and the low-lane conversion against Odin's
		// f64->f32 cast. PAIR only: the interpreter does not execute
		// these instructions.
		"scalar_crc32_pshufb_cvtsd2ss",
		`package main
import x86 "core:simd/x86"
import simd "core:simd"

crc32c_bitwise :: proc(crc: u32, data: []byte) -> u32 {
	c := crc
	for b in data {
		c ~= u32(b)
		for _ in 0 ..< 8 {
			c = (c >> 1) ~ (0x82F63B78 if c & 1 != 0 else 0)
		}
	}
	return c
}

bytes16 :: proc(v: x86.__m128i) -> [16]u8 {
	return transmute([16]u8)(transmute(#simd[2]u64)v)
}

@(enable_target_feature="sse4.2")
probe_crc :: #force_no_inline proc(seed: u32) -> int {
	data: [40]byte
	for i in 0 ..< len(data) { data[i] = byte(i * 37 + 11) + byte(seed) }
	init := u32(0xFFFFFFFF) ~ seed
	crc := init
	ref := init
	for i in 0 ..< 5 { crc = x86._mm_crc32_u8(crc, data[i]) }
	ref = crc32c_bitwise(ref, data[:5])
	if crc != ref { return 11 }
	for i in 0 ..< 5 {
		v16 := u16(data[5 + 2 * i]) | u16(data[6 + 2 * i]) << 8
		crc = x86._mm_crc32_u16(crc, v16)
	}
	ref = crc32c_bitwise(ref, data[5:15])
	if crc != ref { return 12 }
	for i in 0 ..< 5 {
		v32 := u32(data[15 + 4 * i]) | u32(data[16 + 4 * i]) << 8 | u32(data[17 + 4 * i]) << 16 | u32(data[18 + 4 * i]) << 24
		crc = x86._mm_crc32_u32(crc, v32)
	}
	ref = crc32c_bitwise(ref, data[15:35])
	if crc != ref { return 13 }
	raw: [8]byte
	copy(raw[:], data[35:])
	w := x86._mm_crc32_u64(u64(crc), transmute(u64)raw)
	ref = crc32c_bitwise(ref, raw[:])
	if u32(w) != ref { return 14 }
	w2 := x86._mm_crc32_u64(u64(init), transmute(u64)raw)
	if u32(w2) != crc32c_bitwise(init, raw[:]) { return 15 }
	// Known CRC32C check value of "123456789".
	msg := [9]byte{'1', '2', '3', '4', '5', '6', '7', '8', '9'}
	c := u32(0xFFFFFFFF)
	for b in msg { c = x86._mm_crc32_u8(c, b) }
	if ~c != 0xE3069283 { return 16 }
	return 42
}

@(enable_target_feature="ssse3")
probe_pshufb :: #force_no_inline proc(a, b: x86.__m128i) -> int {
	got := bytes16(x86._mm_shuffle_epi8(a, b))
	av := bytes16(a)
	bv := bytes16(b)
	for i in 0 ..< 16 {
		idx := bv[i]
		want: u8 = 0 if idx & 0x80 != 0 else av[idx & 0x0f]
		if got[i] != want { return 20 + i }
	}
	return 42
}

@(enable_target_feature="sse,sse2")
probe_cvtsd :: #force_no_inline proc(a: x86.__m128, bits: u64) -> int {
	b := x86.__m128d{transmute(f64)bits, 9.0}
	r := transmute([4]f32)x86._mm_cvtsd_ss(a, b)
	if transmute(u32)r[0] != transmute(u32)f32(transmute(f64)bits) { return 30 }
	aa := transmute([4]f32)a
	if transmute(u32)r[1] != transmute(u32)aa[1] { return 31 }
	if transmute(u32)r[2] != transmute(u32)aa[2] { return 32 }
	if transmute(u32)r[3] != transmute(u32)aa[3] { return 33 }
	return 42
}

main :: proc() -> int {
	for seed in ([]u32{0, 1, 0x12345678, 0xFFFFFFFF}) {
		if r := probe_crc(seed); r != 42 { return r }
	}
	a := x86.__m128i{i64(cast(u64)0x0011223344556677), i64(-0x7766554433221101)}
	idxs := [3]simd.u8x16{
		{15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0},
		{0x80, 3, 0x81, 1, 0, 15, 14, 0x82, 2, 4, 5, 6, 7, 8, 9, 10},
		{0, 0, 0, 17, 18, 0xff, 0x7f, 0x0f, 3, 3, 9, 0x80, 200, 1, 2, 0},
	}
	for idx in idxs {
		if r := probe_pshufb(a, transmute(x86.__m128i)idx); r != 42 { return r }
	}
	av := x86.__m128{-0.0, 2.5, -3.25, 1e30}
	for bits in ([]u64{
		0x3FE0000000000000, // 0.5
		0x8000000000000000, // -0.0
		0x7FF0000000000000, // +inf
		0xFFF0000000000000, // -inf
		0x7FF8000000000001, // NaN
		transmute(u64)1e40,
		transmute(u64)1e-320,
		transmute(u64)-1234.5678,
	}) {
		if r := probe_cvtsd(av, bits); r != 42 { return r }
	}
	return 42
}`,
	},
	{
		// The AES-NI and SHA-NI intrinsics select in SSA (M8.155): each
		// instruction against vectors generated from the direct emitter
		// on fixed operands (both operand orders for sha256rnds2, every
		// sha1rnds4 func, several aeskeygenassist immediates), plus the
		// FIPS-197 AES-128 and SHA-256("abc") known answers through the
		// stdlib hardware paths. PAIR only: the interpreter does not
		// execute these instructions.
		"aes_sha_intrinsics",
		`package main
import x86 "core:simd/x86"
import "core:crypto/aes"
import sha2 "core:crypto/sha2"

bytes16 :: proc(v: x86.__m128i) -> [16]byte {
	return transmute([16]byte)(transmute(#simd[2]u64)v)
}

chk :: proc(v: x86.__m128i, want: [16]byte, code: int) -> int {
	if bytes16(v) != want { return code }
	return 42
}

@(enable_target_feature="aes")
probe_aes :: #force_no_inline proc(a, b: x86.__m128i) -> int {
	if r := chk(x86._mm_aesenc_si128(a, b), [16]byte{0x52, 0x5d, 0xa2, 0xce, 0x1c, 0xac, 0x0f, 0xa1, 0x5c, 0x28, 0xfe, 0xaf, 0x57, 0x5f, 0x1d, 0x05}, 11); r != 42 { return r }
	if r := chk(x86._mm_aesenclast_si128(a, b), [16]byte{0xfd, 0x9a, 0xcb, 0xcf, 0xcf, 0x25, 0xe0, 0x14, 0x16, 0xad, 0xfe, 0x60, 0xee, 0x36, 0x84, 0x4c}, 12); r != 42 { return r }
	if r := chk(x86._mm_aesdec_si128(a, b), [16]byte{0xa9, 0x84, 0x8d, 0x5b, 0x4f, 0x69, 0x04, 0x49, 0xa5, 0x0c, 0x0a, 0x30, 0x52, 0x06, 0x49, 0x1f}, 13); r != 42 { return r }
	if r := chk(x86._mm_aesdeclast_si128(a, b), [16]byte{0x0a, 0x6b, 0xc3, 0x59, 0x6a, 0xde, 0xf7, 0x28, 0x7d, 0x95, 0xef, 0x94, 0xfa, 0x9c, 0xe5, 0x81}, 14); r != 42 { return r }
	if r := chk(x86._mm_aesimc_si128(a), [16]byte{0xdd, 0x88, 0xff, 0xaa, 0x99, 0xcc, 0xbb, 0xee, 0x55, 0x00, 0x77, 0x22, 0x11, 0x44, 0x33, 0x66}, 15); r != 42 { return r }
	if r := chk(x86._mm_aeskeygenassist_si128(a, 0x00), [16]byte{0xc3, 0x93, 0x82, 0x63, 0x93, 0x82, 0x63, 0xc3, 0xea, 0xac, 0xee, 0xc4, 0xac, 0xee, 0xc4, 0xea}, 16); r != 42 { return r }
	if r := chk(x86._mm_aeskeygenassist_si128(a, 0x01), [16]byte{0xc3, 0x93, 0x82, 0x63, 0x92, 0x82, 0x63, 0xc3, 0xea, 0xac, 0xee, 0xc4, 0xad, 0xee, 0xc4, 0xea}, 17); r != 42 { return r }
	if r := chk(x86._mm_aeskeygenassist_si128(a, 0x1b), [16]byte{0xc3, 0x93, 0x82, 0x63, 0x88, 0x82, 0x63, 0xc3, 0xea, 0xac, 0xee, 0xc4, 0xb7, 0xee, 0xc4, 0xea}, 18); r != 42 { return r }
	if r := chk(x86._mm_aeskeygenassist_si128(a, 0xff), [16]byte{0xc3, 0x93, 0x82, 0x63, 0x6c, 0x82, 0x63, 0xc3, 0xea, 0xac, 0xee, 0xc4, 0x53, 0xee, 0xc4, 0xea}, 19); r != 42 { return r }
	return 42
}

@(enable_target_feature="sha")
probe_sha :: #force_no_inline proc(a, b, k: x86.__m128i) -> int {
	if r := chk(x86._mm_sha1msg1_epu32(a, b), [16]byte{0x77, 0x67, 0x57, 0x47, 0x37, 0x27, 0x17, 0x07, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88, 0x88}, 21); r != 42 { return r }
	if r := chk(x86._mm_sha1msg2_epu32(a, b), [16]byte{0x00, 0x62, 0xc4, 0xa6, 0x76, 0x56, 0x36, 0x16, 0xe7, 0xc7, 0xa7, 0x87, 0x77, 0x57, 0x37, 0x17}, 22); r != 42 { return r }
	if r := chk(x86._mm_sha1nexte_epu32(a, b), [16]byte{0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x00, 0x01, 0x02, 0x03, 0xb2, 0x6f, 0x2c, 0xe9}, 23); r != 42 { return r }
	if r := chk(x86._mm_sha1rnds4_epu32(a, b, 0), [16]byte{0x10, 0xbe, 0x33, 0x5d, 0xfe, 0x84, 0xf2, 0x6e, 0xcd, 0x93, 0x1b, 0xc6, 0x2e, 0xf2, 0x5c, 0x75}, 24); r != 42 { return r }
	if r := chk(x86._mm_sha1rnds4_epu32(a, b, 1), [16]byte{0xb4, 0xbc, 0x6b, 0x44, 0x1c, 0xe8, 0xf3, 0x59, 0xcc, 0x0c, 0xad, 0x78, 0x62, 0x80, 0x3f, 0x44}, 25); r != 42 { return r }
	if r := chk(x86._mm_sha1rnds4_epu32(a, b, 2), [16]byte{0xf2, 0x1f, 0x6b, 0x3b, 0x0a, 0x12, 0x05, 0xc3, 0x2a, 0x6d, 0xea, 0x03, 0x8d, 0x31, 0xd1, 0x34}, 26); r != 42 { return r }
	if r := chk(x86._mm_sha1rnds4_epu32(a, b, 3), [16]byte{0x41, 0xf2, 0x4d, 0x9b, 0x54, 0xcf, 0x1c, 0x4d, 0x52, 0x73, 0x10, 0xe4, 0xb7, 0x56, 0xcb, 0x97}, 27); r != 42 { return r }
	if r := chk(x86._mm_sha256msg1_epu32(a, b), [16]byte{0x7d, 0x2c, 0xe4, 0x72, 0x68, 0x17, 0xcf, 0x9d, 0x23, 0xd3, 0x8a, 0xd9, 0xac, 0x02, 0xcf, 0x1b}, 28); r != 42 { return r }
	if r := chk(x86._mm_sha256msg2_epu32(a, b), [16]byte{0xd8, 0x27, 0xf6, 0x84, 0x15, 0x65, 0x34, 0xc2, 0x6b, 0x5e, 0x14, 0xa4, 0x00, 0x7f, 0xb2, 0x46}, 29); r != 42 { return r }
	if r := chk(x86._mm_sha256rnds2_epu32(a, b, k), [16]byte{0x2b, 0x7a, 0xb4, 0xee, 0x52, 0xc6, 0xa1, 0x48, 0x99, 0x35, 0xce, 0x56, 0xe3, 0x7e, 0xbd, 0x88}, 30); r != 42 { return r }
	if r := chk(x86._mm_sha256rnds2_epu32(b, a, k), [16]byte{0xfb, 0x31, 0xc7, 0x5b, 0x9f, 0xef, 0xb0, 0x4b, 0xfb, 0x9f, 0xb3, 0xb6, 0x4e, 0x56, 0x53, 0xad}, 31); r != 42 { return r }
	return 42
}

main :: proc() -> int {
	a := x86.__m128i{i64(cast(u64)0x0011223344556677), i64(-0x7766554433221101)}
	b := x86.__m128i{i64(cast(u64)0x0f0e0d0c0b0a0908), i64(cast(u64)0x0706050403020100)}
	k := x86.__m128i{i64(-0x11223344556678), i64(cast(u64)0x7766554433221100)}
	if r := probe_aes(a, b); r != 42 { return r }
	if r := probe_sha(a, b, k); r != 42 { return r }
	// FIPS-197 AES-128 ECB known answer through the hardware path.
	{
		key := [16]byte{0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f}
		plain := [16]byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
		want := [16]byte{0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a}
		ctx: aes.Context_ECB
		aes.init_ecb(&ctx, key[:])
		got: [16]byte
		aes.encrypt_ecb(&ctx, got[:], plain[:])
		if got != want { return 41 }
		back: [16]byte
		aes.decrypt_ecb(&ctx, back[:], got[:])
		if back != plain { return 44 }
	}
	// SHA-256("abc") known answer through the hardware path.
	{
		c: sha2.Context_256
		sha2.init_256(&c)
		sha2.update(&c, transmute([]byte)string("abc"))
		h: [32]byte
		sha2.final(&c, h[:])
		want256 := [32]byte{0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea, 0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23, 0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c, 0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad}
		if h != want256 { return 43 }
	}
	return 42
}`,
	},
	{
		// The sad/madd intrinsics behind adler32_simd select in SSA
		// (M8.149): the 128-bit SSE2/SSSE3 forms to one Vec_Psadbw /
		// Vec_Pmaddwd / Vec_Pmaddubsw, the 256-bit AVX2 forms and
		// vpclmulqdq as two lane-wise applications through the hidden
		// result buffer. The direct emitter lowers the same link names
		// (intrinsics.odin), so every result agrees with a scalar
		// reference (including pmaddubsw saturation) under both
		// backends, and hash.adler32 over long data matches a scalar
		// Adler loop. PAIR only: the interpreter does not execute
		// these instructions.
		"adler256_intrinsics",
		`package main
import x86 "core:simd/x86"
import "core:hash"

@(enable_target_feature="avx2")
sad256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_sad_epu8(a, b) }
@(enable_target_feature="avx2")
maddubs256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_maddubs_epi16(a, b) }
@(enable_target_feature="avx2")
madd256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_madd_epi16(a, b) }
@(enable_target_feature="vpclmulqdq,avx")
cl256_11 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_clmulepi64_epi128(a, b, 0x11) }
@(enable_target_feature="vpclmulqdq,avx")
cl256_00 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_clmulepi64_epi128(a, b, 0x00) }
@(enable_target_feature="sse2")
sad128 :: #force_no_inline proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_sad_epu8(a, b) }
@(enable_target_feature="sse2")
madd128 :: #force_no_inline proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_madd_epi16(a, b) }
@(enable_target_feature="ssse3")
maddubs128 :: #force_no_inline proc(a, b: x86.__m128i) -> x86.__m128i { return x86._mm_maddubs_epi16(a, b) }

clmul64 :: proc(a, b: u64) -> (lo, hi: u64) {
	p: u128 = 0
	aa: u128 = u128(a)
	bb := b
	for bb != 0 {
		if bb & 1 != 0 { p ~= aa }
		aa <<= 1
		bb >>= 1
	}
	return u64(p), u64(p >> 64)
}

i16_pair_prod :: proc(x, y: [32]byte, i: int) -> i32 {
	a := i32(i16(x[2*i]) | i16(x[2*i+1]) << 8)
	b := i32(i16(y[2*i]) | i16(y[2*i+1]) << 8)
	return a * b
}

probe :: #force_no_inline proc() -> int {
	ab: [32]byte
	bb: [32]byte
	for j in 0 ..< 16 {
		ab[2*j] = byte(j*37 + 11); ab[2*j+1] = byte(j*13 + 5)
		bb[2*j] = byte(j*91 + 7); bb[2*j+1] = byte(j*29 + 3)
	}
	a256 := transmute(x86.__m256i)ab
	b256 := transmute(x86.__m256i)bb
	ab16: [16]byte
	bb16: [16]byte
	for i in 0 ..< 16 { ab16[i] = ab[i]; bb16[i] = bb[i] }
	a128 := transmute(x86.__m128i)ab16
	b128 := transmute(x86.__m128i)bb16
	// psadbw reference: per 8-byte group, sum of absolute byte differences.
	sad_exp: [4]u64
	for g in 0 ..< 4 {
		s: u64 = 0
		for k in 0 ..< 8 {
			d := i32(ab[g*8+k]) - i32(bb[g*8+k])
			if d < 0 { d = -d }
			s += u64(d)
		}
		sad_exp[g] = s
	}
	got_sad := transmute([4]u64)sad256(a256, b256)
	for g in 0 ..< 4 { if got_sad[g] != sad_exp[g] { return 11 + g } }
	got_sad128 := transmute([2]u64)sad128(a128, b128)
	for g in 0 ..< 2 { if got_sad128[g] != sad_exp[g] { return 21 + g } }
	// pmaddubsw reference: unsigned bytes x signed bytes, pair sums saturated to i16.
	mub_exp: [16]i16
	for j in 0 ..< 16 {
		v := i32(ab[2*j]) * i32(i8(bb[2*j])) + i32(ab[2*j+1]) * i32(i8(bb[2*j+1]))
		if v > 32767 { v = 32767 }
		if v < -32768 { v = -32768 }
		mub_exp[j] = i16(v)
	}
	got_mub := transmute([16]i16)maddubs256(a256, b256)
	for j in 0 ..< 16 { if got_mub[j] != mub_exp[j] { return 31 + j } }
	got_mub128 := transmute([8]i16)maddubs128(a128, b128)
	for j in 0 ..< 8 { if got_mub128[j] != mub_exp[j] { return 51 + j } }
	// pmaddwd reference: i16 pair products summed into i32 lanes.
	mwd_exp: [8]i32
	for j in 0 ..< 8 {
		mwd_exp[j] = i16_pair_prod(ab, bb, 2*j) + i16_pair_prod(ab, bb, 2*j+1)
	}
	got_mwd := transmute([8]i32)madd256(a256, b256)
	for j in 0 ..< 8 { if got_mwd[j] != mwd_exp[j] { return 71 + j } }
	got_mwd128 := transmute([4]i32)madd128(a128, b128)
	for j in 0 ..< 4 { if got_mwd128[j] != mwd_exp[j] { return 91 + j } }
	// vpclmulqdq reference: per 128-bit lane, carry-less product of the
	// imm8-selected 64-bit halves (all four words checked for 0x11 and 0x00).
	aw := transmute([4]u64)a256
	bw := transmute([4]u64)b256
	{
		elo, ehi := clmul64(aw[1], bw[1])
		flo, fhi := clmul64(aw[3], bw[3])
		got := transmute([4]u64)cl256_11(a256, b256)
		if got[0] != elo || got[1] != ehi { return 101 }
		if got[2] != flo || got[3] != fhi { return 102 }
		elo, ehi = clmul64(aw[0], bw[0])
		flo, fhi = clmul64(aw[2], bw[2])
		got = transmute([4]u64)cl256_00(a256, b256)
		if got[0] != elo || got[1] != ehi { return 103 }
		if got[2] != flo || got[3] != fhi { return 104 }
	}
	return 42
}

main :: proc() -> int {
	if r := probe(); r != 42 { return r }
	data: [600]byte
	for i in 0 ..< len(data) { data[i] = byte(i * 37 + 11) }
	a: u32 = 1
	b: u32 = 0
	for c in data {
		a = (a + u32(c)) % 65521
		b = (b + a) % 65521
	}
	if hash.adler32(data[:]) != (b << 16 | a) { return 3 }
	if r := probe(); r != 42 { return r }
	return 42
}`,
	},
	{
		// The VAES 256-bit AES-NI intrinsics select in SSA (M8.159) as
		// two lane-wise applications of the 128-bit Vec_Aes* ops through
		// the hidden result buffer: every _mm256_aes* wrapper is checked
		// against the per-lane 128-bit reference (distinct data per
		// lane, plus a lane-swap case), and a full AES round-trip with
		// arbitrary round keys (xor K0, enc K1..K9, enclast K10, xor
		// K10, dec imc(K9)..imc(K1), declast K0 - the sequence of
		// core:crypto/aes decrypt_block_hw) recovers the plaintext and
		// matches the 128-bit lane ciphertext. PAIR only: the
		// interpreter does not execute these instructions. The direct
		// emitter stubs the .256 link names to zero (intrinsics.odin has
		// no .256 AES case; the VAES CPUID bit stays masked), so this
		// case is listed in PAIR_SSA_ONLY below until direct lowers
		// them: SSA must exit 42, direct currently exits 11.
		"vaes256_intrinsics",
		`package main

import x86 "core:simd/x86"

b16 :: proc(v: x86.__m128i) -> [16]byte { return transmute([16]byte)(transmute(#simd[2]u64)v) }
b32 :: proc(v: x86.__m256i) -> [32]byte { return transmute([32]byte)v }

chk32 :: proc(got: x86.__m256i, lo, hi: x86.__m128i, code: int) -> int {
	g := b32(got)
	l := b16(lo)
	h := b16(hi)
	for i in 0 ..< 16 { if g[i] != l[i] { return code } }
	for i in 0 ..< 16 { if g[16+i] != h[i] { return code + 1 } }
	return 42
}

split :: proc(v: [32]byte, lane: int) -> x86.__m128i {
	o: [16]byte
	for i in 0 ..< 16 { o[i] = v[lane*16+i] }
	return transmute(x86.__m128i)o
}

cat :: proc(lo, hi: x86.__m128i) -> x86.__m256i {
	o: [32]byte
	l := b16(lo)
	h := b16(hi)
	for i in 0 ..< 16 { o[i] = l[i]; o[16+i] = h[i] }
	return transmute(x86.__m256i)o
}

@(enable_target_feature="vaes")
enc256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_aesenc_epi128(a, b) }
@(enable_target_feature="vaes")
enclast256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_aesenclast_epi128(a, b) }
@(enable_target_feature="vaes")
dec256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_aesdec_epi128(a, b) }
@(enable_target_feature="vaes")
declast256 :: #force_no_inline proc(a, b: x86.__m256i) -> x86.__m256i { return x86._mm256_aesdeclast_epi128(a, b) }

@(enable_target_feature="aes")
rk128 :: proc(b: [16]byte) -> x86.__m128i { return transmute(x86.__m128i)b }

@(enable_target_feature="aes")
bcast_imc :: proc(b: [16]byte) -> x86.__m256i {
	k := x86._mm_aesimc_si128(rk128(b))
	return cat(k, k)
}

bcast :: proc(b: [16]byte) -> x86.__m256i {
	k := rk128(b)
	return cat(k, k)
}

xor_rk :: proc(s: x86.__m256i, rk: [16]byte) -> x86.__m256i {
	o := b32(s)
	for i in 0 ..< 32 { o[i] ~= rk[i % 16] }
	return transmute(x86.__m256i)o
}

@(enable_target_feature="aes,sse2")
probe :: #force_no_inline proc() -> int {
	ab: [32]byte
	bb: [32]byte
	for i in 0 ..< 32 { ab[i] = byte(i*7+3); bb[i] = byte(i*13+0x40) }
	a256 := transmute(x86.__m256i)ab
	b256 := transmute(x86.__m256i)bb
	a0 := split(ab, 0); a1 := split(ab, 1)
	b0 := split(bb, 0); b1 := split(bb, 1)
	if r := chk32(enc256(a256, b256), x86._mm_aesenc_si128(a0,b0), x86._mm_aesenc_si128(a1,b1), 11); r != 42 { return r }
	if r := chk32(enclast256(a256, b256), x86._mm_aesenclast_si128(a0,b0), x86._mm_aesenclast_si128(a1,b1), 13); r != 42 { return r }
	if r := chk32(dec256(a256, b256), x86._mm_aesdec_si128(a0,b0), x86._mm_aesdec_si128(a1,b1), 15); r != 42 { return r }
	if r := chk32(declast256(a256, b256), x86._mm_aesdeclast_si128(a0,b0), x86._mm_aesdeclast_si128(a1,b1), 17); r != 42 { return r }
	// Round-trip with arbitrary round keys (the AESNI sequence from
	// core:crypto/aes decrypt_block_hw): xor K0, enc K1..K9, enclast K10,
	// xor K10, dec imc(K9)..imc(K1), declast K0 - here xor is byte-wise
	// over the broadcast key. The same schedule drives both lanes.
	rk_b: [11][16]byte
	for r in 0 ..< 11 {
		for i in 0 ..< 16 { rk_b[r][i] = byte(r*41 + i*7 + 5) }
	}
	plain := a256
	s := xor_rk(plain, rk_b[0])
	for r in 1 ..< 10 { s = enc256(s, bcast(rk_b[r])) }
	s = enclast256(s, bcast(rk_b[10]))
	// Ciphertext must also match the 128-bit lane encryption.
	c0 := x86._mm_xor_si128(a0, rk128(rk_b[0]))
	c1 := x86._mm_xor_si128(a1, rk128(rk_b[0]))
	for r in 1 ..< 10 {
		c0 = x86._mm_aesenc_si128(c0, rk128(rk_b[r]))
		c1 = x86._mm_aesenc_si128(c1, rk128(rk_b[r]))
	}
	c0 = x86._mm_aesenclast_si128(c0, rk128(rk_b[10]))
	c1 = x86._mm_aesenclast_si128(c1, rk128(rk_b[10]))
	if r := chk32(s, c0, c1, 21); r != 42 { return r }
	s = xor_rk(s, rk_b[10])
	for r := 9; r >= 1; r -= 1 { s = dec256(s, bcast_imc(rk_b[r])) }
	s = declast256(s, bcast(rk_b[0]))
	if b32(s) != ab { return 31 }
	// Lane independence: swapped lanes encrypt to the swapped results.
	swapped := cat(a1, a0)
	if r := chk32(enc256(swapped, b256), x86._mm_aesenc_si128(a1,b0), x86._mm_aesenc_si128(a0,b1), 41); r != 42 { return r }
	return 42
}

main :: proc() -> int {
	return probe()
}`,
	},
	{
		// Loop-carried split of a Vec128 value (M8.145): `acc` is a
		// #simd[4]f32 (Vec128) phi live at the loop header, both lane
		// extracts read it at the top of the body and the update rewrites
		// it after the pressure of the 20 float body values (their sums
		// are emitted twice so they stay expensive to spill). The linear
		// allocator splits acc inside the loop - one XMM register at the
		// header, its 16-byte slot in the body - and restores the whole
		// vector with one 16-byte move at the latch. This is a PAIR case,
		// not an INTERP case, following the two cases above. The
		// constants are oracle-checked; a wrong restore changes the next
		// iteration's header extracts and therefore every result. acc is
		// deliberately not read after the loop (the M8.129 dominance
		// decline, as in loop_carried_split_pair).
		"loop_carried_split_vec128",
		`package main

import simd "core:simd"

probe :: #force_no_inline proc(seed: int) -> int {
	acc: #simd[4]f32 = {f32(seed + seed), f32(seed + seed), f32(seed + seed), f32(seed + seed)}
	out := 0
	n := 0
	for n < 40 {
		out += int(simd.extract(acc, 0)) + int(simd.extract(acc, 3))
		a00 := f32(seed + 1)
		a01 := f32(seed + 2)
		a02 := f32(seed + 3)
		a03 := f32(seed + 4)
		a04 := f32(seed + 5)
		a05 := f32(seed + 6)
		a06 := f32(seed + 7)
		a07 := f32(seed + 8)
		a08 := f32(seed + 9)
		a09 := f32(seed + 10)
		a10 := f32(seed + 11)
		a11 := f32(seed + 12)
		a12 := f32(seed + 13)
		a13 := f32(seed + 14)
		a14 := f32(seed + 15)
		a15 := f32(seed + 16)
		a16 := f32(seed + 17)
		a17 := f32(seed + 18)
		a18 := f32(seed + 19)
		a19 := f32(seed + 20)
		out += int(a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09)
		out += int(a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19)
		out += int(a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12)
		out += int(a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02)
		out += int(a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15)
		out += int(a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05)
		out += int(a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18)
		out += int(a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08)
		out += int(a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09)
		out += int(a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19)
		out += int(a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12)
		out += int(a13 + a14 + a15 + a16 + a17 + a18 + a19 + a00 + a01 + a02)
		out += int(a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15)
		out += int(a16 + a17 + a18 + a19 + a00 + a01 + a02 + a03 + a04 + a05)
		out += int(a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18)
		out += int(a19 + a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08)
		inc := f32(out % 97 + seed)
		acc += #simd[4]f32{inc, inc + 1, inc + 2, inc + 3}
		n += 1
	}
	return out
}
main :: proc() -> int {
	if probe(3) != 172166 { return 1 }
	if probe(0) != 141520 { return 2 }
	if probe(7) != 191364 { return 3 }
	return 42
}`,
	},
	{
		// Loop-carried split of rematerializable values (M8.151):
		// `k` is a Mov_Imm constant and `p` a Global_Addr, both live at
		// the loop header and used again after the pressure of the 20
		// body values (their sums are emitted four times so they stay
		// expensive to spill). The linear allocator approves their
		// inside-loop splits with a re-emitted-definition restore at
		// the latch: the const proc's unconditional back edge and the
		// address proc's conditional continue edge (restore only on
		// the taken edge, on the M8.144 trampoline). The unit tests in
		// src/backend/x64 pin the split shapes and restore forms; this
		// case pins end-to-end execution agreement across both
		// allocators and pass modes. Constants oracle-checked; a
		// wrong restore changes every iteration's header reads.
		"loop_carried_split_remat",
		`package main

g_val: int

probe_const :: #force_no_inline proc(seed: int) -> int {
	k := 9
	out := 0
	n := 0
	for n < 40 {
		out += k + seed
		a00 := seed + 1
		a01 := seed + 2
		a02 := seed + 3
		a03 := seed + 4
		a04 := seed + 5
		a05 := seed + 6
		a06 := seed + 7
		a07 := seed + 8
		a08 := seed + 9
		a09 := seed + 10
		a10 := seed + 11
		a11 := seed + 12
		a12 := seed + 13
		a13 := seed + 14
		a14 := seed + 15
		a15 := seed + 16
		a16 := seed + 17
		a17 := seed + 18
		a18 := seed + 19
		a19 := seed + 20
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += k
		n += 1
	}
	return out
}

probe_addr_c :: #force_no_inline proc(seed: int) -> int {
	g_val = seed
	p := &g_val
	out := 0
	n := 0
	for {
		out += p^ + seed
		a00 := seed + 1
		a01 := seed + 2
		a02 := seed + 3
		a03 := seed + 4
		a04 := seed + 5
		a05 := seed + 6
		a06 := seed + 7
		a07 := seed + 8
		a08 := seed + 9
		a09 := seed + 10
		a10 := seed + 11
		a11 := seed + 12
		a12 := seed + 13
		a13 := seed + 14
		a14 := seed + 15
		a15 := seed + 16
		a16 := seed + 17
		a17 := seed + 18
		a18 := seed + 19
		a19 := seed + 20
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += a00 + a01 + a02 + a03 + a04 + a05 + a06 + a07 + a08 + a09 + a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19
		out += p^
		n += 1
		if n < 40 { continue }
		break
	}
	return out
}

main :: proc() -> int {
	if probe_const(3) != 44040 { return 1 }
	if probe_const(0) != 34320 { return 2 }
	if probe_const(7) != 57000 { return 3 }
	if probe_addr_c(3) != 43560 { return 4 }
	if probe_addr_c(0) != 33600 { return 5 }
	if probe_addr_c(7) != 56840 { return 6 }
	return 42
}`,
	},
	{
		// A static type_info_of in a multi-return result slot (M8.156):
		// the lowered value is typed rawptr while the slot is
		// ^runtime.Type_Info (the core:encoding/json
		// unmarshal_array_storage shape, `return v.data,
		// type_info_of(f16), 2, nil`). The slot store retypes the value
		// by bitcast instead of declining the procedure.
		"multi_return_type_info",
		`package main
import "base:runtime"
probe :: #force_no_inline proc(wide: bool) -> (raw: rawptr, ti: ^runtime.Type_Info, n: int) {
	if wide {
		return nil, type_info_of(f64), 8
	}
	return nil, type_info_of(f16), 2
}
main :: proc() -> int {
	_, ti1, n1 := probe(false)
	if ti1 == nil || ti1.id != typeid_of(f16) || ti1.size != 2 || n1 != 2 { return 1 }
	_, ti2, n2 := probe(true)
	if ti2 == nil || ti2.id != typeid_of(f64) || ti2.size != 8 || n2 != 8 { return 2 }
	return 42
}`,
	},
	{
		// Scalar -> complex bit patterns and a foreign data global (M8.175):
		// every edge value crosses direct vs SSA - 0, -1, min/max, a value
		// past the f32/f64 mantissa - and an asserted payload address of a
		// union is used as an lvalue. `environ` is a foreign data symbol: its
		// address is a GOT slot, not module storage.
		"scalar_complex_and_foreign_global",
		`package main

foreign import libc "system:c"
foreign libc {
	environ: [^]cstring
}

U :: union { int, f64 }

cplx_i :: #force_no_inline proc(v: int) -> u128 { return transmute(u128)complex128(v) }
cplx_u :: #force_no_inline proc(v: u64) -> u128 { return transmute(u128)complex128(v) }
cplx_f :: #force_no_inline proc(v: f64) -> u128 { return transmute(u128)complex128(v) }
cplx_f32 :: #force_no_inline proc(v: f32) -> u128 { return transmute(u128)complex128(v) }
cplx64_i :: #force_no_inline proc(v: int) -> u64 { return transmute(u64)complex64(v) }
cplx64_f :: #force_no_inline proc(v: f32) -> u64 { return transmute(u64)complex64(v) }
assert_addr :: #force_no_inline proc(u: ^U) -> int {
	p := &u.(int)
	p^ += 1
	return p^
}

main :: proc() -> int {
	if cplx_i(0) != 0 { return 1 }
	if cplx_i(-1) != u128(0xBFF0000000000000) { return 2 }
	if cplx_i(min(int)) != u128(0xC3E0000000000000) { return 3 }
	if cplx_i(max(int)) != u128(0x43E0000000000000) { return 4 }
	if cplx_i((1 << 53) + 1) != u128(0x4340000000000000) { return 5 }
	if cplx_u(max(u64)) != u128(0x43F0000000000000) { return 6 }
	if cplx_u((1 << 63) + 3) != u128(0x43E0000000000000) { return 7 }
	if cplx_f(-0.0) != u128(0x8000000000000000) { return 8 }
	if cplx_f32(0.1) != u128(0x3FB99999A0000000) { return 9 }
	if cplx64_i(-1) != 0xBF800000 { return 10 }
	if cplx64_f(0.1) != 0x3DCCCCCD { return 11 }
	u: U = 41
	if assert_addr(&u) != 42 { return 12 }
	v: U = 2.5
	if p := &v.(f64); p^ != 2.5 { return 13 }
	e := environ
	if uintptr(e) == 0 || e[0] == nil { return 14 }
	return 42
}`,
	},
	{
		// A multi-result call returned from a procedure whose declared
		// results need a conversion (M8.179): `inner` returns an enum
		// error and `outer` declares a union. The result buffer is laid
		// out by the callee's types, so each slot must be read with the
		// source type and converted into the destination slot; a raw
		// destination-sized copy reads the union tag out of the next
		// source slot (here the padding zero, making the union nil).
		"multi_return_slot_conversion",
		`package main
E :: enum u32 { A = 3 }
U :: union { E, i32 }
inner :: #force_no_inline proc() -> (E, i32) { return .A, 0 }
outer :: #force_no_inline proc() -> (u: U, pad: i32) { return inner() }
main :: proc() -> int {
	u, pad := outer()
	if pad != 0 { return 1 }
	if u == nil { return 2 }
	if v, ok := u.(E); !ok || v != .A { return 3 }
	return 42
}`,
	},


	{
		// A result that is an aggregate with unaligned fields is MEMORY by
		// the SysV rules even when it is 16 bytes or less: the caller must
		// pass the hidden result pointer, exactly like the callee expects.
		// IR lowering used to decide sret by size alone, so the SSA caller
		// read a register result from a callee that wrote through the
		// pointer (packed `{u8, f64}` is 9 bytes).
		"sret_unaligned_return",
		`package main
Packed :: struct #packed { a: u8, b: f64 }
mk_p :: #force_no_inline proc(x: u8) -> Packed { return Packed{a = x, b = 2.5} }
take_p :: #force_no_inline proc(p: Packed) -> f64 { return p.b + f64(p.a) }
main :: proc() -> int {
	p := mk_p(7)
	if p.a != 7 || p.b != 2.5 { return 1 }
	if take_p(p) != 9.5 { return 2 }
	return 42
}`,
	},
	{
		// A matrix conversion between layouts must move every element to its
		// logical position: the storage order changes while the size stays
		// the same, so a plain aggregate retag would transpose the result.
		"matrix_layout_conversion",
		`package main
RM :: #row_major matrix[2,2]f32
CM :: matrix[2,2]f32
main :: proc() -> int {
	m := RM{1, 2, 3, 4} // logical [[1,2],[3,4]]
	c := CM(m)
	if c[0,1] != 2 || c[1,0] != 3 { return 1 }
	back := RM(c)
	if back[0,1] != 2 || back[1,0] != 3 { return 2 }
	return 42
}`,
	},
	{
		// simd_select selects a whole lane on any non-zero mask lane, but the
		// packed SSA select is a bitwise blend: a mask lane that is not all
		// ones (a b32 `true` is 1, an integer mask may be 7) must be
		// canonicalized first or bits of both operands are mixed.
		"simd_select_mask",
		`package main
import "base:intrinsics"
main :: proc() -> int {
	im: #simd[4]i32 = {7, 0, -1, 0}
	fx: #simd[4]f32 = {1.5, 2.5, 3.5, 4.5}
	fy: #simd[4]f32 = {-1, -2, -3, -4}
	if transmute([4]f32)intrinsics.simd_select(im, fx, fy) != ([4]f32{1.5, -2, 3.5, -4}) { return 1 }
	bm: #simd[4]b32 = {false, true, true, false}
	xi: #simd[4]i32 = {10, 20, 30, 40}
	yi: #simd[4]i32 = {1, 2, 3, 4}
	if transmute([4]i32)intrinsics.simd_select(bm, xi, yi) != ([4]i32{1, 20, 30, 4}) { return 2 }
	return 42
}`,
	},
	{
		// Parallel assignment snapshots every right-hand side before any
		// store: an `any` target boxes a copy (not the source's address) and
		// a map value keeps the value from before a later right-hand side
		// mutates its source.
		"multi_assign_rhs_snapshot",
		`package main
S :: struct { tag: int }
bump :: #force_no_inline proc(s: ^S) -> S { s.tag += 100; return s^ }
main :: proc() -> int {
	a := S{tag = 1}
	b := S{tag = 2}
	v: any
	v, a = a, b
	if (^S)(v.data).tag != 1 { return 1 }
	if a.tag != 2 { return 2 }
	c := S{tag = 5}
	m := make(map[int]S)
	defer delete(m)
	m[0], _ = c, bump(&c)
	if m[0].tag != 5 { return 3 }
	if c.tag != 105 { return 4 }
	return 42
}`,
	},
	{
		// A runtime type id indexes the dense type table; an unknown id (or
		// one past the table) must fall back to type_table[0], not read out
		// of bounds. type_info_of(int) makes the table non-empty.
		"type_info_dynamic_range",
		`package main
import "base:runtime"
main :: proc() -> int {
	if type_info_of(int) == nil { return 1 }
	if len(runtime.type_table) == 0 { return 2 }
	unknown := runtime.__type_info_of(transmute(typeid)u64(0x0123_4567_89ab_cdef))
	if unknown != runtime.type_table[0] { return 3 }
	if unknown.variant != nil { return 4 }
	return 42
}`,
	},
	{
		// Identical string literals are merged: the byte representation of a
		// @(static) union and of a local one must match (the SSA rodata path
		// used to emit a second copy of the literal).
		"static_union_string_literal",
		`package main
VSS :: union { string, int }
main :: proc() -> int {
	@(static) s_str: VSS = "xy"
	s: VSS = "xy"
	a, a_ok := s_str.(string)
	b, b_ok := s.(string)
	if !a_ok || !b_ok || a != b { return 1 }
	if transmute([size_of(VSS)]u8)s_str != transmute([size_of(VSS)]u8)s { return 2 }
	return 42
}`,
	},
	{
		// A failed assertion reports through context.assertion_failure_proc,
		// exactly like the reference runtime's `assert` procedure: a custom
		// failure proc (as the test runner installs) must observe the call.
		// The SSA lowering used to abort with its own message and exit(1)
		// instead, which made a trapping worker thread vanish under the test
		// runner and deadlocked the run.
		"assert_failure_proc",
		`package main

import "base:runtime"

failure_calls: int
failure_message: string

custom_failure :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	failure_calls += 1
	failure_message = message
	runtime.exit(7)
}

assert_probe :: #force_no_inline proc(x: int) -> int {
	if x > 0 {
		assert(false, "custom message")
	}
	return x
}

main :: proc() -> int {
	context.assertion_failure_proc = custom_failure
	assert_probe(5)
	return 42
}`,
	},
	{
		// The global-init frame runs once at startup, so a literal backing
		// array stored into a global map must not live on that frame: the
		// SSA backend declines this procedure and the direct emitter's
		// static allocation keeps the slice alive.
		"global_map_slice_value",
		`#+feature dynamic-literals
package main
M: map[string][]string = {
	"ff" = []string{"fmt"},
}
main :: proc() -> int {
	v, ok := M["ff"]
	if !ok || len(v) != 1 { return 1 }
	if v[0] != "fmt" { return 2 }
	return 42
}`,
	},
	{
		// An array literal initialized in place zeroes each element before
		// filling it. Zeroing a 20-byte element must write exactly 20 bytes:
		// an 8-byte-rounded zero of the last element runs past the array and
		// clobbers the neighbouring live local (the OLS semantic-token crash,
		// M8.222). `sink(&guard)` keeps guard in memory so the check cannot
		// constant-fold.
		"literal_in_place_element_zero",
		`package main
Tok :: struct {
	line, char, len, kind, mods: u32,
}
sink :: #force_no_inline proc(p: ^u64) {
	p^ += 0
}
probe :: #force_no_inline proc() -> int {
	guard: u64 = 0x1122334455667788
	tokens := [6]Tok{
		{1, 0, 9, 1, 0},
		{0, 18, 1, 2, 0},
		{0, 3, 6, 3, 0},
		{0, 11, 3, 4, 0},
		{1, 0, 11, 5, 0},
		{0, 5, 1, 6, 0},
	}
	sink(&guard)
	if guard != 0x1122334455667788 { return 1 }
	if tokens[5].len != 1 { return 2 }
	return 42
}
main :: proc() -> int {
	return probe()
}`,
	},
	{
		// f16 libm intrinsics (llvm.*.f16 link to the f32 function): the
		// selector declines them to the direct emitter, which widens the
		// arguments and narrows the result. The call used to be emitted as a
		// raw f16 call, so powf read garbage and every in-range power was 0.
		"pow_f16_libm",
		`package main
import "core:math"
probe :: #force_no_inline proc(e: f16) -> f16 {
	return math.pow(2, e)
}
main :: proc() -> int {
	if probe(0) != 1 { return 1 }
	if probe(1) != 2 { return 2 }
	if probe(-1) != 0.5 { return 3 }
	if probe(3) != 8 { return 4 }
	return 42
}`,
	},
}

// PAIR_SSA_ONLY lists PAIR cases whose direct-emitter reference is
// known-wrong today: the SSA exit must be 42 (the case's own
// known-answer checks), not the direct exit. Remove a name once the
// direct emitter lowers the same link names, restoring the plain
// direct-equality assertion for it.
@(private)
PAIR_SSA_ONLY := []string{"vaes256_intrinsics", "complex32_arith_pair"}

@(test)
test_pair_values_differential :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	// Session-unique root: concurrent test runs must not share paths.
	tmp_root := fmt.aprintf("%s/odinc_test_%d", base_root, os.get_pid())
	delete(base_root)
	defer delete(tmp_root)

	Config :: struct {
		name:   string,
		ra:     string,
		passes: string,
	}
	configs := []Config{
		{"linear-passes", "linear", "basic"},
		{"linear-no-passes", "linear", "off"},
		{"spill-passes", "spill", "basic"},
	}
	pair_total := 0

	for c in PAIR_CASES {
		dir := fmt.aprintf("%s/odinc_pair_%s", tmp_root, c.name)
		defer delete(dir)
		_ = os.remove_all(dir)
		if dir_err := os.make_directory_all(dir); dir_err != nil {
			testing.expectf(t, false, "%s: cannot create temp dir", c.name)
			continue
		}
		src_path := fmt.aprintf("%s/main.odin", dir)
		bin_path := fmt.aprintf("%s/main", dir)
		defer delete(src_path)
		defer delete(bin_path)
		if write_err := os.write_entire_file(src_path, transmute([]u8)c.text); write_err != nil {
			testing.expectf(t, false, "%s: cannot write source", c.name)
			continue
		}
		build_exit, build_out, build_err, build_ok := run_command([]string{odinc, "build", src_path, "-o", bin_path})
		if !build_ok || build_exit != 0 {
			testing.expectf(t, false, "%s: odinc build failed (%d): %s", c.name, build_exit, build_err)
			delete(build_out)
			delete(build_err)
			continue
		}
		delete(build_out)
		delete(build_err)
		run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
		if !run_ok {
			testing.expectf(t, false, "%s: cannot run compiled binary", c.name)
			continue
		}
		delete(run_out)
		delete(run_err)
		// SSA-only cases (PAIR_SSA_ONLY): the direct reference is
		// known-wrong, so the case's own known answer (42) is the
		// expectation instead of the direct exit.
		want_exit := run_exit
		for only in PAIR_SSA_ONLY {
			if c.name == only { want_exit = 42 }
		}

		for cfg in configs {
			ssa_bin := fmt.aprintf("%s/main_ssa_%s", dir, cfg.name)
			defer delete(ssa_bin)
			ra_flag := fmt.aprintf("-ssa-regalloc:%s", cfg.ra)
			defer delete(ra_flag)
			pass_flag := fmt.aprintf("-ssa-passes:%s", cfg.passes)
			defer delete(pass_flag)
			ssa_exit, ssa_out, ssa_err, ssa_ok := run_command([]string{odinc, "build", src_path, "-o", ssa_bin, "-backend:ssa", ra_flag, pass_flag, "-show-timings", "-no-cache"})
			if !ssa_ok || ssa_exit != 0 {
				testing.expectf(t, false, "%s (%s): odinc build -backend:ssa failed (%d): %s", c.name, cfg.name, ssa_exit, ssa_err)
				delete(ssa_out)
				delete(ssa_err)
				continue
			}
			delete(ssa_out)
			ssa_stats := parse_ssa_stats(string(ssa_err))
			testing.expectf(t, ssa_stats.emitted > 0, "%s (%s): ssa backend emitted no procedure: %s", c.name, cfg.name, ssa_err)
			delete(ssa_err)
			pair_total += ssa_stats.pair_regs
			ssa_run_exit, ssa_run_out, ssa_run_err, ssa_run_ok := run_command([]string{ssa_bin})
			if !ssa_run_ok {
				testing.expectf(t, false, "%s (%s): cannot run SSA-compiled binary", c.name, cfg.name)
				continue
			}
			testing.expectf(t, ssa_run_exit == want_exit, "%s (%s): ssa backend exit %d != expected exit %d (direct %d)", c.name, cfg.name, ssa_run_exit, want_exit, run_exit)
			delete(ssa_run_out)
			delete(ssa_run_err)
		}
		_ = os.remove_all(dir)
	}
	// The pair path is non-vacuous: 2-word values really were allocated to
	// register pairs (the reference allocator counts none).
	testing.expectf(t, pair_total > 0, "no 2-word value was allocated to registers")
}

// ALIGN_CASES are whole programs with over-aligned locals: an alloca aligned
// beyond 16 bytes makes the SSA frame round rbp down, save the original in a
// slot and restore rsp from it in the epilogue. Each program returns 42 only
// when every address and value check passes.
//
// direct_reference marks the cases the direct emitter also handles: it only
// realigns rbp when no argument is passed on the stack, so the stack-argument
// case is SSA-only (a pre-existing limitation of the reference path, not of
// the SSA frame).
@(private)
ALIGN_CASES := []struct {
	name:             string,
	text:             string,
	direct_reference: bool,
}{
	{
		// 32- and 64-byte aligned locals mixed with 16-byte SIMD values, a
		// call, a loop and a recursive call from the over-aligned frame.
		"over_aligned_frame_mixed",
		`package main

Wide :: struct #align(32) { a, b, c, d: u64 }
Line :: struct #align(64) { x: u64, y: u64 }

add :: #force_no_inline proc(v: u64, p: ^u64) -> u64 { return v + p^ }

probe :: #force_no_inline proc(n: u64) -> int {
	w: Wide = {1, 2, 3, 4}
	l: Line = {10, 20}
	v: #simd[4]f32 = {1.5, 2.5, 3.5, 4.5}
	if uintptr(&w) % 32 != 0 { return 1 }
	if uintptr(&l) % 64 != 0 { return 2 }
	sum := u64(0)
	for i in 0 ..< 3 {
		sum += add(u64(i), &l.x)
	}
	if sum != 33 { return 3 }
	if simd_extract(v, 0) + simd_extract(v, 3) != 6.0 { return 4 }
	if n > 0 {
		if probe(n - 1) != 42 { return 5 }
	}
	if w.a + w.b + w.c + w.d != 10 { return 6 }
	if uintptr(&w) % 32 != 0 { return 7 }
	if uintptr(&l) % 64 != 0 { return 8 }
	return 42
}

main :: proc() -> int {
	return probe(2)
}`,
		true,
	},
	{
		// More arguments than ABI registers plus a 32-byte aggregate
		// parameter: the incoming stack words must still be read from the
		// original rbp after the frame base is rounded down.
		"over_aligned_frame_stack_args",
		`package main

Wide :: struct #align(32) { a, b, c, d: u64 }
Line :: struct #align(64) { x: u64, y: u64 }

many :: #force_no_inline proc(a, b, c, d, e, f, g, h: u64, p: Wide) -> int {
	l: Line = {7, 11}
	w: Wide = {1, 2, 3, 4}
	if uintptr(&l) % 64 != 0 { return 1 }
	if uintptr(&w) % 32 != 0 { return 2 }
	if p.a != 100 || p.d != 400 { return 3 }
	if int(l.x + l.y + g + h + p.a + w.d) != 7 + 11 + 7 + 8 + 100 + 4 { return 4 }
	return 42
}

main :: proc() -> int {
	return many(1, 2, 3, 4, 5, 6, 7, 8, Wide{100, 200, 300, 400})
}`,
		false,
	},
	{
		// The user's intrinsics.alloca with alignments beyond 16 (M8.149):
		// a constant-size block at 32 and a runtime-sized block at 64. The
		// direct emitter only guarantees 16-byte alignment for alloca, so
		// this case is SSA-only.
		"alloca_over_aligned",
		`package main

import "base:intrinsics"

probe :: #force_no_inline proc(n: u64) -> int {
	abuf := ([^]u64)(intrinsics.alloca(64, 32))
	if uintptr(rawptr(abuf)) % 32 != 0 { return 1 }
	dbuf := ([^]u64)(intrinsics.alloca(int(n) * 8, 64))
	if uintptr(rawptr(dbuf)) % 64 != 0 { return 2 }
	abuf[0] = 5
	dbuf[0] = 6
	dbuf[3] = 7
	if abuf[0] != 5 || dbuf[0] != 6 || dbuf[3] != 7 { return 3 }
	return 42
}

main :: proc() -> int {
	return probe(4)
}`,
		false,
	},
	{
		// The M8.169 alignment shapes under SSA: a runtime alignment of
		// 64, a runtime 24 rounded up to 32, a constant 24 (also the
		// runtime-operand form), and 0 alignments taking the default 16.
		// The direct emitter guarantees only 16, so this case is SSA-only.
		"alloca_runtime_align_aligned",
		`package main

import "base:intrinsics"

probe :: #force_no_inline proc(n: int, al_rt: int) -> int {
	abuf := ([^]u64)(intrinsics.alloca(64, 0))
	if uintptr(rawptr(abuf)) % 16 != 0 { return 1 }
	rbuf := ([^]u64)(intrinsics.alloca(n * 8, al_rt))
	if uintptr(rawptr(rbuf)) % 64 != 0 { return 2 }
	cbuf := ([^]u64)(intrinsics.alloca(n * 8, 24))
	if uintptr(rawptr(cbuf)) % 32 != 0 { return 3 }
	zbuf := ([^]u64)(intrinsics.alloca(n * 8, 0))
	if uintptr(rawptr(zbuf)) % 16 != 0 { return 4 }
	abuf[0] = 5
	rbuf[0] = 6
	cbuf[0] = 7
	zbuf[0] = 8
	if abuf[0] != 5 || rbuf[0] != 6 || cbuf[0] != 7 || zbuf[0] != 8 { return 5 }
	return 42
}

main :: proc() -> int {
	return probe(4, 64)
}`,
		false,
	},
}

@(test)
test_over_aligned_frame_differential :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	// Session-unique root: concurrent test runs must not share paths.
	tmp_root := fmt.aprintf("%s/odinc_test_%d", base_root, os.get_pid())
	delete(base_root)
	defer delete(tmp_root)

	for c in ALIGN_CASES {
		dir := fmt.aprintf("%s/odinc_align_%s", tmp_root, c.name)
		defer delete(dir)
		_ = os.remove_all(dir)
		if dir_err := os.make_directory_all(dir); dir_err != nil {
			testing.expectf(t, false, "%s: cannot create temp dir", c.name)
			continue
		}
		src_path := fmt.aprintf("%s/main.odin", dir)
		bin_path := fmt.aprintf("%s/main", dir)
		defer delete(src_path)
		defer delete(bin_path)
		if write_err := os.write_entire_file(src_path, transmute([]u8)c.text); write_err != nil {
			testing.expectf(t, false, "%s: cannot write source", c.name)
			continue
		}
		if c.direct_reference {
			direct_exit, direct_out, direct_err, direct_ok := run_command([]string{odinc, "build", src_path, "-o", bin_path})
			if !direct_ok || direct_exit != 0 {
				testing.expectf(t, false, "%s: odinc build failed (%d): %s", c.name, direct_exit, direct_err)
				delete(direct_out)
				delete(direct_err)
				continue
			}
			delete(direct_out)
			delete(direct_err)
			run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
			if !run_ok {
				testing.expectf(t, false, "%s: cannot run compiled binary", c.name)
				continue
			}
			delete(run_out)
			delete(run_err)
			testing.expectf(t, run_exit == 42, "%s: direct emitter exit %d, want 42", c.name, run_exit)
		}
		ras := []string{"linear", "spill"}
		for ra in ras {
			ssa_bin := fmt.aprintf("%s/main_ssa_%s", dir, ra)
			defer delete(ssa_bin)
			ra_flag := fmt.aprintf("-ssa-regalloc:%s", ra)
			defer delete(ra_flag)
			ssa_exit, ssa_out, ssa_err, ssa_ok := run_command([]string{odinc, "build", src_path, "-o", ssa_bin, "-backend:ssa", ra_flag, "-show-timings", "-no-cache"})
			if !ssa_ok || ssa_exit != 0 {
				testing.expectf(t, false, "%s (%s): odinc build -backend:ssa failed (%d): %s", c.name, ra, ssa_exit, ssa_err)
				delete(ssa_out)
				delete(ssa_err)
				continue
			}
			delete(ssa_out)
			ssa_stats := parse_ssa_stats(string(ssa_err))
			delete(ssa_err)
			testing.expectf(t, ssa_stats.emitted > 0, "%s (%s): ssa backend emitted no procedure", c.name, ra)
			// The over-aligned procedure itself must be SSA-emitted, not
			// quietly served by the direct emitter: nothing in these programs
			// is outside the SSA subset.
			testing.expectf(t, ssa_stats.fell_back == 0, "%s (%s): ssa backend fell back %d time(s)", c.name, ra, ssa_stats.fell_back)
			ssa_run_exit, ssa_run_out, ssa_run_err, ssa_run_ok := run_command([]string{ssa_bin})
			if !ssa_run_ok {
				testing.expectf(t, false, "%s (%s): cannot run SSA-compiled binary", c.name, ra)
				continue
			}
			testing.expectf(t, ssa_run_exit == 42, "%s (%s): ssa backend exit %d, want 42", c.name, ra, ssa_run_exit)
			delete(ssa_run_out)
			delete(ssa_run_err)
		}
		_ = os.remove_all(dir)
	}
}

// INTRINSIC_CASES are whole programs exercising the compiler intrinsics the
// SSA backend expands at their call sites: frame addresses, the cycle counter,
// and cpuid/xgetbv. Each returns 42 only when its runtime property checks
// pass: the stack pointer is inside the frame below the frame address and the
// caller frame, the return address is what its address slot holds, the cycle
// counter is nonzero and monotonic, and the cpuid leaf 0 vendor string is a
// known CPU vendor (ebx, edx, ecx in that order) with xgetbv reporting the
// x87 state.
//
// direct_reference marks the cases the direct emitter also handles: it walks
// [rbp] without accounting for an over-aligned frame (rbp is rounded down and
// the original saved in a slot), so the aligned-frame case is SSA-only.
@(private)
Intrinsic_Case :: struct {
	name:             string,
	text:             string,
	direct_reference: bool,
}

@(private)
INTRINSIC_CASES := []Intrinsic_Case{
	{
		"frame_addresses",
		`package main

import "base:intrinsics"

probe :: #force_no_inline proc() -> int {
	sp := uintptr(intrinsics.stack_pointer())
	fp := uintptr(intrinsics.frame_address())
	if fp == 0 || sp == 0 { return 1 }
	if sp > fp { return 2 }
	if fp - sp > (1 << 20) { return 3 }
	fp1 := uintptr(intrinsics.frame_address(1))
	if fp1 <= fp { return 4 }
	ra := uintptr(intrinsics.return_address())
	ara := uintptr(intrinsics.address_of_return_address())
	if ara != fp + 8 { return 5 }
	if ra != (cast(^uintptr)ara)^ { return 6 }
	return 42
}

main :: proc() -> int {
	return probe()
}`,
		true,
	},
	{
		// An over-aligned frame rounds rbp down; frame_address must walk the
		// saved original frame pointer, not the rounded register.
		"frame_addresses_over_aligned",
		`package main

import "base:intrinsics"

Wide :: struct #align(32) { a, b, c, d: u64 }

probe :: #force_no_inline proc() -> int {
	w: Wide = {1, 2, 3, 4}
	fp := uintptr(intrinsics.frame_address())
	lp := uintptr(&w)
	if uintptr(&w) % 32 != 0 { return 1 }
	if lp >= fp { return 2 }
	if fp - lp > (1 << 16) { return 3 }
	fp1 := uintptr(intrinsics.frame_address(1))
	if fp1 <= fp { return 4 }
	sp := uintptr(intrinsics.stack_pointer())
	if sp > fp { return 5 }
	if w.a + w.d != 5 { return 6 }
	return 42
}

main :: proc() -> int {
	return probe()
}`,
		false,
	},
	{
		"cycle_counter",
		`package main

import "base:intrinsics"

work :: #force_no_inline proc(n: int) -> u64 {
	sum := u64(0)
	for i in 0 ..< n { sum += u64(i) }
	return sum
}

main :: proc() -> int {
	t1 := intrinsics.read_cycle_counter()
	if t1 == 0 { return 1 }
	s := work(1000)
	t2 := intrinsics.read_cycle_counter()
	if t2 <= t1 { return 2 }
	if s != 499500 { return 3 }
	return 42
}`,
		true,
	},
	{
		"cpu_identity",
		`package main

import "base:intrinsics"

vendor_is :: proc(vendor: [12]u8, name: string) -> bool {
	for i in 0 ..< 12 {
		if vendor[i] != name[i] { return false }
	}
	return true
}

main :: proc() -> int {
	max_leaf, ebx, ecx, edx := intrinsics.x86_cpuid(0, 0)
	if max_leaf == 0 { return 1 }
	// The vendor string is ebx, edx, ecx in that order.
	vendor: [12]u8
	v := u32(ebx)
	for i in 0 ..< 4 { vendor[i] = u8(v >> (8 * u32(i))) }
	v = u32(edx)
	for i in 0 ..< 4 { vendor[4 + i] = u8(v >> (8 * u32(i))) }
	v = u32(ecx)
	for i in 0 ..< 4 { vendor[8 + i] = u8(v >> (8 * u32(i))) }
	if !vendor_is(vendor, "GenuineIntel") && !vendor_is(vendor, "AuthenticAMD") && !vendor_is(vendor, "HygonGenuine") {
		// Unknown vendor (a virtual CPU): the bytes must still be printable,
		// which a swapped result register would break (eax is the max leaf).
		for b in vendor {
			if b < 0x20 || b > 0x7E { return 2 }
		}
	}
	_, _, ecx1, _ := intrinsics.x86_cpuid(1, 0)
	if (ecx1 & (1 << 27)) == 0 { return 42 } // no OSXSAVE: xgetbv would #UD
	eax, _ := intrinsics.x86_xgetbv(0)
	if (eax & 1) == 0 { return 3 } // x87 state is always enabled
	return 42
}`,
		true,
	},
	{
		// debug_trap expands to int3, the direct emitter's resumable
		// breakpoint (not a block terminator: the code after it stays
		// reachable). Guarded so the differential run does not actually trap;
		// both backends and the stub must still be SSA-emitted.
		"debug_trap_guarded",
		`package main

import "base:intrinsics"

trap_now: bool

main :: proc() -> int {
	if trap_now {
		intrinsics.debug_trap()
	}
	return 42
}`,
		true,
	},
	{
		// valgrind_client_request has no inline expansion: it is an ordinary
		// call to its zero-returning stub in both backends, and the stub body
		// lowers like any other procedure.
		"valgrind_stub",
		`package main

import "base:intrinsics"

main :: proc() -> int {
	v := intrinsics.valgrind_client_request(0, 1, 2, 3, 4, 5, 6)
	if v != 0 { return 1 }
	return 42
}`,
		true,
	},
}

// test_intrinsic_cases_differential builds every intrinsic case with both
// backends and checks the runtime property program (exit 42): the SSA output
// must agree with the direct emitter under both allocators, and every
// procedure - the intrinsic stubs included - must be SSA-emitted.
@(test)
test_intrinsic_cases_differential :: proc(t: ^testing.T) {
	odinc := os.get_env("ODINC_BIN", context.allocator)
	if odinc == "" {
		return
	}
	defer delete(odinc)
	if !os.exists(odinc) {
		return
	}
	base_root, tmp_err := os.temp_directory(context.allocator)
	if tmp_err != nil {
		testing.expect(t, false, "no temp directory")
		return
	}
	// Session-unique root: concurrent test runs must not share paths.
	tmp_root := fmt.aprintf("%s/odinc_test_%d", base_root, os.get_pid())
	delete(base_root)
	defer delete(tmp_root)

	for c in INTRINSIC_CASES {
		dir := fmt.aprintf("%s/odinc_intrinsic_%s", tmp_root, c.name)
		defer delete(dir)
		_ = os.remove_all(dir)
		if dir_err := os.make_directory_all(dir); dir_err != nil {
			testing.expectf(t, false, "%s: cannot create temp dir", c.name)
			continue
		}
		src_path := fmt.aprintf("%s/main.odin", dir)
		bin_path := fmt.aprintf("%s/main", dir)
		defer delete(src_path)
		defer delete(bin_path)
		if write_err := os.write_entire_file(src_path, transmute([]u8)c.text); write_err != nil {
			testing.expectf(t, false, "%s: cannot write source", c.name)
			continue
		}
		if c.direct_reference {
			direct_exit, direct_out, direct_err, direct_ok := run_command([]string{odinc, "build", src_path, "-o", bin_path})
			if !direct_ok || direct_exit != 0 {
				testing.expectf(t, false, "%s: odinc build failed (%d): %s", c.name, direct_exit, direct_err)
				delete(direct_out)
				delete(direct_err)
				continue
			}
			delete(direct_out)
			delete(direct_err)
			run_exit, run_out, run_err, run_ok := run_command([]string{bin_path})
			if !run_ok {
				testing.expectf(t, false, "%s: cannot run compiled binary", c.name)
				continue
			}
			delete(run_out)
			delete(run_err)
			testing.expectf(t, run_exit == 42, "%s: direct emitter exit %d, want 42", c.name, run_exit)
		}
		ras := []string{"linear", "spill"}
		for ra in ras {
			ssa_bin := fmt.aprintf("%s/main_ssa_%s", dir, ra)
			defer delete(ssa_bin)
			ra_flag := fmt.aprintf("-ssa-regalloc:%s", ra)
			defer delete(ra_flag)
			ssa_exit, ssa_out, ssa_err, ssa_ok := run_command([]string{odinc, "build", src_path, "-o", ssa_bin, "-backend:ssa", ra_flag, "-show-timings", "-no-cache"})
			if !ssa_ok || ssa_exit != 0 {
				testing.expectf(t, false, "%s (%s): odinc build -backend:ssa failed (%d): %s", c.name, ra, ssa_exit, ssa_err)
				delete(ssa_out)
				delete(ssa_err)
				continue
			}
			delete(ssa_out)
			ssa_stats := parse_ssa_stats(string(ssa_err))
			delete(ssa_err)
			testing.expectf(t, ssa_stats.emitted > 0, "%s (%s): ssa backend emitted no procedure", c.name, ra)
			// The intrinsic and its stub must be SSA-emitted, not quietly
			// served by the direct emitter.
			testing.expectf(t, ssa_stats.fell_back == 0, "%s (%s): ssa backend fell back %d time(s)", c.name, ra, ssa_stats.fell_back)
			ssa_run_exit, ssa_run_out, ssa_run_err, ssa_run_ok := run_command([]string{ssa_bin})
			if !ssa_run_ok {
				testing.expectf(t, false, "%s (%s): cannot run SSA-compiled binary", c.name, ra)
				continue
			}
			testing.expectf(t, ssa_run_exit == 42, "%s (%s): ssa backend exit %d, want 42", c.name, ra, ssa_run_exit)
			delete(ssa_run_out)
			delete(ssa_run_err)
		}
		_ = os.remove_all(dir)
	}
}

// index_of returns the byte offset of `needle` in `text`, or -1.
@(private)
index_of :: proc(text, needle: string) -> int {
	if len(needle) == 0 || len(needle) > len(text) {
		return -1
	}
	for i in 0 ..= len(text) - len(needle) {
		if text[i:i + len(needle)] == needle {
			return i
		}
	}
	return -1
}

// base_proc_name strips the package/specialization prefix of a procedure name.
@(private)
base_proc_name :: proc(name: string) -> string {
	for i := len(name) - 1; i >= 0; i -= 1 {
		if name[i] == '$' {
			return name[i + 1:]
		}
	}
	return name
}

// test_for_map_string_make_lower pins that map iteration, string iteration
// and make-of-map lower on the SSA path (they used to be unsupported
// statements that forced the whole procedure onto the direct emitter).
@(test)
test_for_map_string_make_lower :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	program, checked_ok := check_text(&file, `package main
loop_map :: #force_no_inline proc(m: map[int]int) -> int {
	sum := 0
	for k, v in m {
		sum += k + v
	}
	return sum
}
loop_str :: #force_no_inline proc(s: string) -> int {
	n := 0
	for c in s {
		n += int(c)
	}
	return n
}
make_one :: #force_no_inline proc() -> int {
	m := make(map[int]int)
	return len(m)
}
main :: proc() -> int {
	m: map[int]int
	return loop_map(m) + loop_str("ab") + make_one()
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	for name in ([]string{"loop_map", "loop_str", "make_one", "main"}) {
		idx := -1
		for &p, i in program.procs {
			if base_proc_name(p.name) == name {
				idx = i
				break
			}
		}
		testing.expectf(t, idx >= 0, "%s not found", name)
		if idx < 0 {
			continue
		}
		_, lowered, reason := lower_module_proc(&m, idx)
		testing.expectf(t, lowered, "%s did not lower: %s", name, reason)
	}
}

// test_alloc_error_shapes_lower pins that an allocation expression supplies
// both its value and its allocator error on the SSA path (the fixed-capacity
// append needs no allocator context, so it reaches the pair path here).
@(test)
test_alloc_error_shapes_lower :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	// The harness cannot resolve imports, so this uses the fixed-capacity
	// append (no allocator context needed) to reach the (value, error) pair
	// path: the error is the zero value when nothing is allocated.
	program, checked_ok := check_text(&file, `package main

fixed_two :: #force_no_inline proc() -> int {
	f: [dynamic; 4]int
	n, err := append(&f, 1, 2)
	if int(err) != 0 { return 1 }
	return n
}
main :: proc() -> int {
	return 0
}`, &diags)
	defer checked.destroy_program(&program)
	if !checked_ok {
		for d in diags.items {
			testing.expectf(t, false, "check failed: %s", d.message)
		}
		return
	}
	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	for name in ([]string{"fixed_two"}) {
		idx := -1
		for &p, i in program.procs {
			if base_proc_name(p.name) == name {
				idx = i
				break
			}
		}
		testing.expectf(t, idx >= 0, "%s not found", name)
		if idx < 0 {
			continue
		}
		_, lowered, reason := lower_module_proc(&m, idx)
		testing.expectf(t, lowered, "%s did not lower: %s", name, reason)
	}
}

// parse_leading_int parses a decimal prefix of `text` (stops at the first
// non-digit); returns 0 when there is no digit.
@(private)
parse_leading_int :: proc(text: string) -> int {
	value := 0
	for ch in text {
		if ch < '0' || ch > '9' {
			break
		}
		value = value * 10 + int(ch - '0')
	}
	return value
}

// Golden dump of lowered IR for a small program: pins the lowering shape
// (entry allocas, one slot per local, branch blocks, call sequence).
@(test)
test_lower_dump_golden :: proc(t: ^testing.T) {
	file: source.File
	defer source.file_destroy(&file)
	diags: diag.List
	defer diag.destroy(&diags)
	// #force_no_inline: this golden exercises call lowering, not the inliner.
	program, checked_ok := check_text(&file, `package main
add :: #force_no_inline proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	x := 40
	y := 2
	if x > 3 {
		return add(x, y)
	}
	return 0
}`, &diags)
	defer checked.destroy_program(&program)
	testing.expect(t, checked_ok)
	if !checked_ok {
		return
	}

	m: Lower_Module
	lower_module_init(&m, &program)
	defer lower_module_destroy(&m)
	mi := find_main(&program)
	fn, lowered, reason := lower_module_proc(&m, mi)
	testing.expectf(t, lowered, "lowering failed: %s", reason)
	if !lowered {
		return
	}
	got := dump_function(fn, &program.types)
	defer delete(got)
	want := `function $main() -> int {
@entry:
	%0 = alloca 8, align 8
	%1 = alloca 8, align 8
	%2 = alloca 8, align 8
	%3 = field_ptr %0, offset 0
	%4 = const_int 0
	store %3, %4
	%5 = const_int 40
	store %1, %5
	%6 = const_int 2
	store %2, %6
	%7 = load %1
	%8 = const_int 3
	%9 = icmp gt %7, %8
	cond_br %9, @b1, @b2
@b1:
	%10 = load %1
	%11 = load %2
	%12 = field_ptr %0, offset 0
	%13 = load %12
	%14 = proc_addr 0
	%15 = call %14(%10, %11, %13)
	ret %15
@b2:
	br @b3
@b3:
	%16 = const_int 0
	ret %16
}
`
	testing.expect_value(t, got, want)
}



