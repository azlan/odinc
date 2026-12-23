package x64

import "core:testing"

// The address-hold cache (addr_hold[r]: register r holds [rbp + disp]) is only
// sound while r still holds that address. These tests pin its invalidation -
// a lea overwriting a cached value, a lea folded away - plus a shadow-model
// check over random instruction sequences.

// A lea writes its destination: any cached value it held is gone. If the value
// cache still claimed rax held [rbp-8]'s value after `lea rax, [rbp-8]`, the
// following load would be served from the cache as a no-op and leave rax
// holding the address instead of the loaded value.
@(test)
test_peep_lea_kills_cached_value :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true
	e.arena_top = 64

	mov_m64_r64(&e, .RBP, -8, .RAX) // value cache: [rbp-8] == rax
	lea_r64_m64(&e, .RAX, .RBP, -8) // rax = rbp-8: it no longer holds the value
	nop(&e)                        // keep the lea in place (no address fold)
	start := len(e.code)
	mov_r64_m64(&e, .RAX, .RBP, -8) // must be a real load
	expect_code(t, e.code[start:], []u8{0x48, 0x8B, 0x45, 0xF8})
}

// Regression (stale address hold after an address fold): the fold removes the
// lea and the load that follows can be served from the value cache without
// writing the register, so nothing invalidated the hold. A later lea of the
// same address was then elided as already in the register - which held the
// loaded value, not the address - and `any = local.field` boxed a nil data
// pointer (the `any_uninit_named_struct_field` e2e case).
@(test)
test_peep_addr_hold_cleared_by_fold :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true
	e.arena_top = 64

	mov_m64_r64(&e, .RBP, -8, .RAX)  // value cache: [rbp-8] == rax
	lea_r64_m64(&e, .RAX, .RBP, -8)  // rax = rbp-8
	mov_r64_m64(&e, .RAX, .RAX, 0)   // folds the lea to [rbp-8]; served from cache: no write
	start := len(e.code)
	lea_r64_m64(&e, .RAX, .RBP, -8)  // rax does not hold it: must emit
	expect_code(t, e.code[start:], []u8{0x48, 0x8D, 0x45, 0xF8})
}

// Shadow model of the address-hold cache, updated from instruction semantics
// only. It is deliberately conservative (a write always drops the hold), so a
// hold the peephole keeps that the model does not have is a stale record.
Peep_Addr_Model :: struct {
	regs: [16]Addr_Hold,
}

pam_wrote :: proc(m: ^Peep_Addr_Model, reg: Reg) {
	m.regs[int(reg)] = {}
}

pam_lea :: proc(m: ^Peep_Addr_Model, dst, base: Reg, disp: i32) {
	if base == .RBP {
		m.regs[int(dst)] = Addr_Hold{valid = true, disp = disp}
	} else {
		m.regs[int(dst)] = {}
	}
}

pam_mov :: proc(m: ^Peep_Addr_Model, dst, src: Reg) {
	if dst == src {
		return
	}
	m.regs[int(dst)] = m.regs[int(src)]
}

// pam_check verifies every hold the peephole kept against the model.
pam_check :: proc(t: ^testing.T, e: ^Emitter, m: ^Peep_Addr_Model, seed: u64, step: int) -> bool {
	for i in 0 ..< 16 {
		h := e.peep.addr_hold[i]
		if !h.valid {
			continue
		}
		mh := m.regs[i]
		if !mh.valid || mh.disp != h.disp {
			testing.expectf(t, false, "seed %d step %d: addr_hold[%v] = %d is stale", seed, step, Reg(i), h.disp)
			return false
		}
	}
	return true
}

// Random sequences over the peephole-relevant emitters, checking after every
// instruction that no address hold outlives the instruction that established
// it. arena_top is set so the address-hold optimization is active.
@(test)
test_peep_addr_hold_random_sequences :: proc(t: ^testing.T) {
	regs := [?]Reg{.RAX, .RBX, .RCX, .RDX, .RSI, .RDI, .R8, .R9, .R10, .R11, .R12, .R13, .R14}
	disps := [?]i32{-8, -16, -24, -32, -64, -128, -256, 0, 8}
	seeds := [?]u64{7, 0xC0FFEE, 0x1234_5678_9ABC_DEF0, 0x5EED5EED}

	for seed, si in seeds {
		e: Emitter
		emitter_init(&e, 4096)
		defer emitter_destroy(&e)
		e.peep.enabled = true
		e.dbg_peep = true
		e.arena_top = 512
		model: Peep_Addr_Model
		rng := Peep_Fuzz_Rng{state = seed ~ (u64(si) << 32)}

		for step in 0 ..< 4000 {
			op := peep_fuzz_next(&rng) % 26
			r0 := regs[peep_fuzz_next(&rng) % len(regs)]
			r1 := regs[peep_fuzz_next(&rng) % len(regs)]
			d0 := disps[peep_fuzz_next(&rng) % len(disps)]
			switch op {
			case 0:
				mov_r64_r64(&e, r0, r1)
				pam_mov(&model, r0, r1)
			case 1:
				mov_r32_r32(&e, r0, r1)
				pam_wrote(&model, r0)
			case 2:
				movsxd_r64_r32(&e, r0, r1)
				pam_wrote(&model, r0)
			case 3:
				lea_r64_m64(&e, r0, .RBP, d0)
				pam_lea(&model, r0, .RBP, d0)
			case 4:
				lea_r64_m64(&e, r0, r0, d0)
				pam_wrote(&model, r0)
			case 5:
				mov_r64_m64(&e, r0, .RBP, d0)
				pam_wrote(&model, r0)
			case 6:
				mov_r32_m32(&e, r0, .RBP, d0)
				pam_wrote(&model, r0)
			case 7:
				mov_m64_r64(&e, .RBP, d0, r0)
			case 8:
				mov_m32_r64(&e, .RBP, d0, r0)
			case 9:
				movzx_r32_m8(&e, r0, .RBP, d0)
				pam_wrote(&model, r0)
			case 10:
				movsx_r64_m8(&e, r0, .RBP, d0)
				pam_wrote(&model, r0)
			case 11:
				movzx_r64_m16(&e, r0, .RBP, d0)
				pam_wrote(&model, r0)
			case 12:
				push_r64(&e, r0)
			case 13:
				pop_r64(&e, r0)
				pam_wrote(&model, r0)
			case 14:
				add_r64_r64(&e, r0, r1)
				pam_wrote(&model, r0)
			case 15:
				cmp_r64_r64(&e, r0, r1)
			case 16:
				xchg_r64_r64(&e, r0, r1)
				if r0 != r1 { // xchg of a register with itself is a no-op
					pam_wrote(&model, r0)
					pam_wrote(&model, r1)
				}
			case 17:
				mov_r64_imm64(&e, r0, peep_fuzz_next(&rng))
				pam_wrote(&model, r0)
			case 18:
				nop(&e)
			case 19:
				emit_bool_from_flags(&e, .E)
				pam_wrote(&model, .RAX)
			case 20:
				movzx_r64_r8(&e, r0, r1)
				pam_wrote(&model, r0)
			case 21:
				movsx_r64_r16(&e, r0, r1)
				pam_wrote(&model, r0)
			case 22:
				shl_r64_imm8(&e, r0, u8(peep_fuzz_next(&rng) % 64))
				pam_wrote(&model, r0)
			case 23:
				lea_r64_m64(&e, r0, .RBP, -8) // repeated address: exercises addr_hold
				pam_lea(&model, r0, .RBP, -8)
			case 24:
				mov_r64_m64(&e, r0, r0, 0) // repeated address: exercises the fold
				pam_wrote(&model, r0)
			case 25:
				peep_invalidate(&e)
				model.regs = {}
			}
			if !pam_check(t, &e, &model, seed, step) {
				return
			}
			if msg := peep_problem(&e); msg != "" {
				testing.expectf(t, false, "seed %d step %d: %s", seed, step, msg)
				return
			}
		}
	}
}
