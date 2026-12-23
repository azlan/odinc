package x64

import "core:testing"

// Tests for the encoder's offset bookkeeping invariants (see peep_problem in
// encoder.odin): every live record satisfies 0 <= start <= end <= len(code),
// and a peephole removal never leaves a record pointing past the new end.

@(test)
test_peep_problem_detects_stale_records :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	mov_r64_r64(&e, .RAX, .RCX)
	testing.expect_value(t, peep_problem(&e), "")

	// A chain record past the end is reported.
	e.peep.valid = true
	e.peep.end = len(e.code) + 1
	testing.expect(t, peep_problem(&e) != "", "chain end past the buffer must be a problem")
	e.peep.valid = false

	// An inverted dead-write span is reported.
	e.peep.dead_valid = true
	e.peep.dead_start = 4
	e.peep.dead_end = 2
	testing.expect(t, peep_problem(&e) != "", "inverted dead span must be a problem")
	e.peep.dead_valid = false

	// A well-formed span inside the buffer is not.
	e.peep.dead_valid = true
	e.peep.dead_start = 0
	e.peep.dead_end = len(e.code)
	testing.expect_value(t, peep_problem(&e), "")
	e.peep.dead_valid = false

	testing.expect_value(t, peep_problem(&e), "")
}

// Regression (dead-write record revived after a truncation): the address fold
// removes the lea but used to leave the dead-write record for it pointing past
// the new end. Once four 1-byte instructions had grown the buffer back to the
// stale end, the next pure write saw dead_end == start and removed the four
// instructions - here pushes, which corrupt rsp - instead of the dead lea.
@(test)
test_peep_dead_record_not_revived_after_fold :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 64)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	mov_m64_r64(&e, .RBP, -8, .RCX) // chain: slot -8 -> rcx
	base := len(e.code)
	lea_r64_m64(&e, .RCX, .RBP, -8) // addr + dead record over [base, base+4)
	mov_r64_m64(&e, .RCX, .RCX, 0)  // folds [rcx] to [rbp-8]; the load is a no-op
	testing.expect_value(t, len(e.code), base)

	// Regrow the buffer to exactly the stale end with instructions that do
	// not maintain the dead-write record.
	push_r64(&e, .RAX)
	push_r64(&e, .RCX)
	push_r64(&e, .RDX)
	push_r64(&e, .RBX)
	testing.expect_value(t, len(e.code), base + 4)

	mov_r32_r32(&e, .RCX, .RSI) // must not remove the pushes
	testing.expect_value(t, len(e.code), base + 4 + 2)
	expect_code(t, e.code[base:base + 4], []u8{0x50, 0x51, 0x52, 0x53})
}

// The bool chain is anchored the same way: a truncation that removes the
// materialization must not leave a record that a later regrowth revives.
@(test)
test_peep_bool_chain_invalidated_by_truncation :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	emit_bool_from_flags(&e, .E)
	testing.expect_value(t, peep_problem(&e), "")
	start := e.peep.bool_start
	peep_resize(&e, start)
	testing.expect(t, !e.peep.bool_valid, "a truncation below bool_end must drop the bool record")
	nop(&e)
	nop(&e)
	nop(&e)
	testing.expect(t, !e.peep.bool_valid, "the bool record must not come back when the buffer regrows")
}

// peep_resize keeps records that end at or before the new length: a record
// describing an instruction still in the buffer stays usable.
@(test)
test_peep_resize_keeps_records_before_cut :: proc(t: ^testing.T) {
	e: Emitter
	emitter_init(&e, 32)
	defer emitter_destroy(&e)
	e.peep.enabled = true

	mov_r64_r64(&e, .RAX, .RCX) // dead [0, 3)
	nop(&e)
	peep_resize(&e, 3) // cut exactly at the end of the mov
	testing.expect(t, e.peep.dead_valid, "a record ending at the cut survives")
	testing.expect_value(t, e.peep.dead_start, 0)
	testing.expect_value(t, e.peep.dead_end, 3)
}

// Deterministic random sequences over the peephole-relevant emitters. After
// every instruction the offset invariants must hold; with dbg_peep on,
// peep_resize itself also checks them after every removal. A failure prints
// the seed and step, so the LCG stream is reproducible.
Peep_Fuzz_Rng :: struct {
	state: u64,
}

peep_fuzz_next :: proc(r: ^Peep_Fuzz_Rng) -> u64 {
	r.state = r.state * 6364136223846793005 + 1442695040888963407
	return r.state >> 33
}

@(test)
test_peep_random_sequences_keep_invariants :: proc(t: ^testing.T) {
	regs := [?]Reg{.RAX, .RBX, .RCX, .RDX, .RSI, .RDI, .R8, .R9, .R10, .R11, .R12, .R13, .R14}
	disps := [?]i32{-8, -16, -24, -32, -64, -128, -256, 0, 8}
	seeds := [?]u64{1, 0xDEADBEEF, 0x1234_5678_9ABC_DEF0, 0x5EED5EED}

	for seed, si in seeds {
		e: Emitter
		emitter_init(&e, 4096)
		defer emitter_destroy(&e)
		e.peep.enabled = true
		e.dbg_peep = true
		rng := Peep_Fuzz_Rng{state = seed ~ (u64(si) << 32)}

		for step in 0 ..< 4000 {
			op := peep_fuzz_next(&rng) % 26
			r0 := regs[peep_fuzz_next(&rng) % len(regs)]
			r1 := regs[peep_fuzz_next(&rng) % len(regs)]
			d0 := disps[peep_fuzz_next(&rng) % len(disps)]
			switch op {
			case 0:
				mov_r64_r64(&e, r0, r1)
			case 1:
				mov_r32_r32(&e, r0, r1)
			case 2:
				movsxd_r64_r32(&e, r0, r1)
			case 3:
				lea_r64_m64(&e, r0, .RBP, d0)
			case 4:
				lea_r64_m64(&e, r0, r0, d0)
			case 5:
				mov_r64_m64(&e, r0, .RBP, d0)
			case 6:
				mov_r32_m32(&e, r0, .RBP, d0)
			case 7:
				mov_m64_r64(&e, .RBP, d0, r0)
			case 8:
				mov_m32_r64(&e, .RBP, d0, r0)
			case 9:
				movzx_r32_m8(&e, r0, .RBP, d0)
			case 10:
				movsx_r64_m8(&e, r0, .RBP, d0)
			case 11:
				movzx_r64_m16(&e, r0, .RBP, d0)
			case 12:
				push_r64(&e, r0)
			case 13:
				pop_r64(&e, r0)
			case 14:
				add_r64_r64(&e, r0, r1)
			case 15:
				cmp_r64_r64(&e, r0, r1)
			case 16:
				xchg_r64_r64(&e, r0, r1)
			case 17:
				mov_r64_imm64(&e, r0, peep_fuzz_next(&rng))
			case 18:
				nop(&e)
			case 19:
				emit_bool_from_flags(&e, .E)
			case 20:
				movzx_r64_r8(&e, r0, r1)
			case 21:
				movsx_r64_r16(&e, r0, r1)
			case 22:
				shl_r64_imm8(&e, r0, u8(peep_fuzz_next(&rng) % 64))
			case 23:
				lea_r64_m64(&e, r0, .RBP, -8) // repeated address: exercises addr_hold
			case 24:
				mov_r64_m64(&e, r0, r0, 0) // repeated address: exercises the fold
			case 25:
				peep_invalidate(&e)
			}
			if msg := peep_problem(&e); msg != "" {
				testing.expectf(t, false, "seed %d step %d (op %d): %s", seed, step, op, msg)
				return
			}
		}
	}
}
