package x64

import "base:intrinsics"
import "base:runtime"
import "core:fmt"

// Reg values are the hardware register numbers used in ModRM/REX/opcode fields.
Reg :: enum u8 {
	RAX = 0,
	RCX = 1,
	RDX = 2,
	RBX = 3,
	RSP = 4,
	RBP = 5,
	RSI = 6,
	RDI = 7,
	R8  = 8,
	R9  = 9,
	R10 = 10,
	R11 = 11,
	R12 = 12,
	R13 = 13,
	R14 = 14,
	R15 = 15,
}

// Xmm values are the hardware XMM register numbers used in ModRM/REX fields.
Xmm :: enum u8 {
	XMM0  = 0,
	XMM1  = 1,
	XMM2  = 2,
	XMM3  = 3,
	XMM4  = 4,
	XMM5  = 5,
	XMM6  = 6,
	XMM7  = 7,
	XMM8  = 8,
	XMM9  = 9,
	XMM10 = 10,
	XMM11 = 11,
	XMM12 = 12,
	XMM13 = 13,
	XMM14 = 14,
	XMM15 = 15,
}

// Peep_State is the direct emitter's frame-slot move peephole: it remembers
// which register holds the current value of a frame slot ([rbp + disp]) so the
// next access to that slot can be fused with it:
//
//   mov [s], rax ; mov rax, [s]   ->  mov [s], rax          (the load is a no-op)
//   mov [s], rax ; mov rcx, [s]   ->  mov [s], rax ; mov rcx, rax
//   mov rax, [s] ; mov [s], rax   ->  mov rax, [s]          (the store is a no-op)
//
// The chain is anchored on the byte length: `end` is the code length just past
// the recorded instruction, and the record is only trusted when the current
// length still equals it - any instruction emitted through a path that does
// not update the record breaks the chain, which makes the fusion provably
// local (no call, jump or other instruction can sit between the two movs).
// Label binds call peep_invalidate explicitly, since they emit no bytes.
// The peephole is enabled only for the direct backend (SSA emission binds its
// own labels and does not maintain the record).
//
// The single-entry chain is extended by `cache`, a value cache: each entry
// records that a frame slot's value also lives in a register, and the entry
// survives until the register is written, the slot is (re)stored, a store
// through an unknown base may alias it, or a call/jump drops it. Label binds
// merge the cache with the states of the incoming paths (the procedure-scoped
// merge of docs/binary_size.md M8.213). Every helper that writes a
// general-purpose register calls peep_kill, so an untracked write can never
// leave a stale entry behind.
Peep_State :: struct {
	enabled: bool,
	valid:   bool,
	end:     int,
	slot:    i32,
	reg:     Reg,
	// Width of the tracked value: the low `bits` bits of the slot equal the
	// low bits of `reg` (32 after a 32-bit load/store, 64 after a 64-bit one).
	bits:    u8,
	// Address fold: the preceding instruction was `lea addr_reg,
	// [addr_base + addr_disp]` (a separate chain anchored on addr_end), so a
	// memory operand [addr_reg] can use the original base and displacement.
	addr_valid: bool,
	addr_end:   int,
	addr_start: int,
	dbg_folds:  int,
	addr_reg:   Reg,
	addr_base:  Reg,
	addr_disp:  i32,
	// Bool chain: the last emitted instructions were `setcc al` + `movzx eax,
	// al` for `bool_cond` (ending at bool_end). A following `test rax, rax`
	// + jcc can branch on the original flags instead, dropping the
	// materialization (neither setcc nor movzx changes flags).
	bool_valid: bool,
	bool_cond:  Condition,
	bool_start: int,
	bool_end:   int,
	// Value cache (see above): slot -> register holding the slot's low `bits`
	// bits. A call or a jump drops it, and a label bind merges it with the
	// states of the incoming paths (docs/binary_size.md M8.213); a jcc keeps
	// it (the fall-through path sees the same registers).
	cache:     [PEEP_CACHE_N]Peep_Entry,
	cache_used: int,
	cache_next: int,
	dbg_cache_hits: int,
	dbg_cache_restores: int,
	dbg_store_redundant: int,
	// Idempotent canonicalization chain: the last canonicalizing write to
	// `norm_reg` was `norm_class` of `norm_src` (a sign/zero extension or a
	// 32-bit move). Repeating it with neither register rewritten in between is
	// a no-op - the instruction reproduces its own output - so it is dropped.
	// peep_kill drops the record when either register is written, and calls,
	// jumps and label binds drop it whole. Only flag-neutral instructions are
	// tracked, so skipping never changes the flags a consumer sees.
	norm_valid: bool,
	norm_class: Norm_Class,
	norm_reg:   Reg,
	norm_src:   Reg,
	// Dead-write chain: the previous instruction was a flag-neutral write of
	// `dead_reg` only (a 32/64-bit mov, movzx, lea...), spanning
	// [dead_start, dead_end). When the next instruction fully overwrites the
	// same register without reading it, the first is dead and its bytes are
	// removed. The chain is anchored on adjacency, dropped at label binds and
	// wherever the caches are cleared.
	dead_valid: bool,
	dead_start: int,
	dead_end:   int,
	dead_reg:   Reg,
	// Address cache: addr_hold[r] records that register r holds the frame
	// address [rbp + disp] materialized by an earlier lea. Recomputing the
	// same address reuses it - nothing at all when it targets the same
	// register, a register move when another register holds it. Entries die
	// with writes to the register (peep_kill) and at the same control-flow
	// boundaries as the value cache. RSP, RBP and R15 are never tracked:
	// they are not ordinary value registers.
	addr_hold: [16]Addr_Hold,
}

// Addr_Hold is one entry of Peep_State.addr_hold: the register holds
// [rbp + disp]. Only rbp-relative addresses are tracked, so the base is
// implied.
Addr_Hold :: struct {
	valid: bool,
	disp:  i32,
}

// One cached frame slot. `slot` is the rbp-relative displacement the access
// was expressed with (the arena rebase happens later, inside the memory
// operand encoder, so the same slot always has the same key). `bits` is how
// many low bits of the slot equal the low bits of `reg`: 64 after a 64-bit
// store or load, 32 after a 32-bit one.
Peep_Entry :: struct {
	slot: i32,
	reg:  Reg,
	bits: u8,
}

// Norm_Class identifies one idempotent register canonicalization (see
// Peep_State.norm_*): applying it twice to the same registers without an
// intervening write yields the same register value as applying it once.
Norm_Class :: enum u8 {
	Zx8,   // movzx r64, r8
	Sx8,   // movsx r64, r8
	Zx16,  // movzx r64, r16
	Sx16,  // movsx r64, r16
	Sxd32, // movsxd r64, r32
	Mov32, // mov r32, r32 (zero-extends)
}

PEEP_CACHE_N :: 8

// Emitter appends x86-64 machine code to a contiguous byte buffer.
// Label and relocation fixups will live alongside this in the procedure emitter.
// code_u8 appends one byte to a code buffer. append(&[dynamic]u8, b) lowers
// to a chain of generic runtime calls (append_elem -> __dynamic_array_append ->
// mem_copy) that costs ~100 instructions per byte; the emitter appends
// millions of bytes, so the no-growth path - the overwhelmingly common one -
// is written out directly. The length is bumped through the runtime's own
// Raw_Dynamic_Array view of the array (the same cast core:runtime uses in its
// dynamic-array builtins), never by more than the checked capacity.
code_u8 :: #force_inline proc(code: ^[dynamic]u8, b: u8) {
	raw := (^runtime.Raw_Dynamic_Array)(code)
	if raw.len < raw.cap {
		([^]u8)(raw.data)[raw.len] = b
		raw.len += 1
	} else {
		append(code, b)
	}
}

Emitter :: struct {
	code: [dynamic]u8,
	peep: Peep_State,
	// Temp-arena addressing (direct backend, see docs/binary_size.md M8.201).
	// When arena_top is positive, R15 holds rbp - (arena_top + ARENA_BIAS) and
	// a frame access [rbp - off] with arena_top < off <= arena_top + ARENA_BYTES
	// is encoded as [r15 - (off - arena_top - ARENA_BIAS)]: the same address,
	// but a disp8 because the arena window spans the whole signed byte range.
	// This is purely an encoding choice - an untranslated access is still
	// correct - so arena_top is only set while a direct procedure body is
	// being emitted.
	arena_top: i32,
	// When true the output is a shared object (-build-mode:dll) and may be
	// loaded anywhere, so every address reference must stay position
	// independent (full-width rip-relative). A fixed-address executable can
	// use 32-bit rip-relative forms: the address is below 4 GiB and a 32-bit
	// lea zero-extends it.
	pic: bool,
	// Bitmap (one bit per byte of the arena window) of levels whose address
	// was materialized (lea). The arena never recycles a slot containing one
	// (a pointer to it may outlive the statement).
	arena_pins: [5]u64,
	// ODINC_DEBUG_EMIT_SIZES: frame memory operands by region (a local below
	// the arena, a recyclable arena slot, a permanent temp above it) and by
	// displacement width, so the remaining disp32 mass can be ranked. Only
	// while the module asked for the attribution: the counters cost a branch
	// and a few adds per frame operand otherwise.
	dbg_count:      bool,
	// ODINC_DEBUG_PEEP: verify the peephole bookkeeping invariants (see
	// peep_problem) after every record update and truncation. Off is one
	// predictable branch per checked helper.
	dbg_peep:       bool,
	dbg_mem_local:  int,
	dbg_mem_arena:  int,
	dbg_mem_perm:   int,
	dbg_mem_disp8:  int,
	dbg_mem_disp32: int,
	dbg_mem_bytes:  int,
	// Accesses to permanent temps bucketed by distance above the arena window
	// (256-byte buckets; the last bucket is everything further out).
	dbg_perm_buckets: [9]int,
	// Local accesses bucketed by distance below rbp (128-byte buckets).
	dbg_local_buckets: [8]int,
}

// ARENA_BIAS is how far the arena base register sits above the arena's first
// slot: with R15 = rbp - arena_top - ARENA_BIAS, a slot at level k (offset
// arena_top + k) encodes disp = ARENA_BIAS - k, a disp8 for every k in
// (0, ARENA_BYTES].
ARENA_BIAS :: 128
ARENA_BYTES :: 256

@(private)
arena_pin_level :: proc(e: ^Emitter, level: i32) {
	if level <= 0 || level > ARENA_BYTES {
		return
	}
	idx := int(level) / 64
	e.arena_pins[idx] |= u64(1) << uint(int(level) % 64)
}

// peep_invalidate ends the fusion chain (a label was bound here, so the code
// that follows can be entered from elsewhere).
peep_invalidate :: proc(e: ^Emitter) {
	e.peep.valid = false
	e.peep.addr_valid = false
	e.peep.bool_valid = false
	peep_cache_clear(e)
}

// peep_norm_skip reports whether the canonicalizing write `class` of `src`
// into `dst` is already the register's state, so emitting it again would be a
// no-op.
@(private)
peep_norm_skip :: proc(e: ^Emitter, class: Norm_Class, dst, src: Reg) -> bool {
	return e.peep.norm_valid && e.peep.norm_class == class && e.peep.norm_reg == dst && e.peep.norm_src == src
}

@(private)
peep_norm_record :: proc(e: ^Emitter, class: Norm_Class, dst, src: Reg) {
	e.peep.norm_valid = true
	e.peep.norm_class = class
	e.peep.norm_reg = dst
	e.peep.norm_src = src
}

@(private)
peep_chain_ok :: proc(e: ^Emitter, start: int) -> bool {
	return e.peep.enabled && e.peep.valid && e.peep.end == start
}

// --- Offset invariants ------------------------------------------------------
//
// Every record in Peep_State that carries an offset into e.code obeys
//
//   0 <= start <= end <= len(e.code)          (span well-formed and in range)
//
// for as long as it is valid. `end` is an anchor: a record is only trusted
// when its end equals the position it is compared against (the current code
// length, or the start of the instruction about to be emitted), so a record
// that no longer ends at the current position is inert.
//
// The invariant is not automatic: the peephole removes bytes (peep_resize),
// and a record whose span reaches past the new end describes bytes that no
// longer exist. It must be invalidated right there - keeping it would revive
// it as soon as later emission grows the buffer back to its recorded end, and
// the span would then cover unrelated instructions (the dead-write record
// dropped pushes on a regrown buffer once). peep_resize enforces this for
// every removal, and peep_verify checks it under ODINC_DEBUG_PEEP.
//
// A resize never grows: its target is always the start of the instruction
// being removed, so it is <= the current length by construction.

// peep_problem returns a description of the first broken offset invariant, or
// "" when every live record is consistent with the current code buffer.
peep_problem :: proc(e: ^Emitter) -> string {
	n := len(e.code)
	if e.peep.cache_used < 0 || e.peep.cache_used > PEEP_CACHE_N {
		return "value cache length out of range"
	}
	if e.peep.valid && (e.peep.end < 0 || e.peep.end > n) {
		return "fusion-chain end outside the code buffer"
	}
	if e.peep.addr_valid && (e.peep.addr_start < 0 || e.peep.addr_start > e.peep.addr_end || e.peep.addr_end > n) {
		return "address-fold span outside the code buffer"
	}
	if e.peep.bool_valid && (e.peep.bool_start < 0 || e.peep.bool_start > e.peep.bool_end || e.peep.bool_end > n) {
		return "bool-materialization span outside the code buffer"
	}
	if e.peep.dead_valid && (e.peep.dead_start < 0 || e.peep.dead_start > e.peep.dead_end || e.peep.dead_end > n) {
		return "dead-write span outside the code buffer"
	}
	return ""
}

// peep_verify panics on a broken invariant when e.dbg_peep is set. `site`
// names the helper so a report points at the mutation that broke it.
peep_verify :: proc(e: ^Emitter, site: string) {
	if !e.dbg_peep {
		return
	}
	if msg := peep_problem(e); msg != "" {
		panic(fmt.aprintf("peep invariant (%s, code length %d): %s", site, len(e.code), msg))
	}
}

// peep_invalidate_past drops every record whose span ends beyond `n`, the new
// code length after a removal: the bytes it described are gone.
@(private)
peep_invalidate_past :: proc(e: ^Emitter, n: int) {
	if e.peep.end > n {
		e.peep.valid = false
	}
	if e.peep.addr_end > n {
		e.peep.addr_valid = false
	}
	if e.peep.bool_end > n {
		e.peep.bool_valid = false
	}
	if e.peep.dead_end > n {
		e.peep.dead_valid = false
	}
}

// peep_resize removes the bytes after `new_len` and keeps the bookkeeping
// consistent with the new length. Every peephole-driven removal goes through
// it instead of a bare resize: a bare resize leaves records pointing past the
// end, and the next emission that happens to regrow the buffer to a stale
// record's end makes the record fire again over unrelated bytes.
peep_resize :: proc(e: ^Emitter, new_len: int) {
	assert(new_len >= 0 && new_len <= len(e.code), "peep: a peephole removal never grows the code buffer")
	resize(&e.code, new_len)
	peep_invalidate_past(e, new_len)
	peep_verify(e, "peep_resize")
}

// peep_addr_record notes `lea reg, [base + disp]` as the last instruction, so
// the next memory access through `reg` can address [base + disp] directly.
@(private)
peep_addr_record :: proc(e: ^Emitter, reg, base: Reg, disp: i32, start: int) {
	e.peep.addr_valid = true
	e.peep.addr_reg = reg
	e.peep.addr_base = base
	e.peep.addr_disp = disp
	e.peep.addr_start = start
	e.peep.addr_end = len(e.code)
	peep_verify(e, "peep_addr_record")
}

// peep_addr_fold rewrites a load operand [reg] into [base + disp] when the
// immediately preceding instruction was a lea of `reg` from it and the load
// overwrites `reg` itself (so dropping the lea cannot lose the address for a
// later use). The lea is the last instruction emitted, so its bytes are
// removed and the load is re-emitted directly against the original base.
@(private)
peep_addr_fold :: proc(e: ^Emitter, base: Reg, disp: i32, dst: Reg) -> (Reg, i32) {
	if e.peep.enabled && e.peep.addr_valid && e.peep.addr_end == len(e.code) && disp == 0 && base == e.peep.addr_reg && dst == e.peep.addr_reg {
		peep_resize(e, e.peep.addr_start)
		e.peep.dbg_folds += 1
		e.peep.addr_valid = false
		return e.peep.addr_base, e.peep.addr_disp
	}
	return base, disp
}

// peep_load_fuse fuses a load of a frame slot into `dst` with the access to the
// same slot that immediately precedes it. Returns true when it handled the
// load. `start` is the code length before the load.
@(private)
peep_load_fuse :: proc(e: ^Emitter, dst, base: Reg, disp: i32, wide: bool, start: int) -> bool {
	bits := u8(32) if !wide else u8(64)
	if !peep_chain_ok(e, start) || base != .RBP || e.peep.slot != disp || e.peep.bits < bits {
		return false
	}
	if dst == e.peep.reg {
		if e.peep.bits == bits {
			// The register already holds the slot's value: the load is a no-op.
			return true
		}
		// A 32-bit load zero-extends; a self-mov does the same (and the
		// record is dropped: the register no longer holds the full value).
		mov_r32_r32(e, dst, dst)
		return true
	}
	if e.peep.bits == bits {
		mov_r64_r64(e, dst, e.peep.reg)
	} else {
		mov_r32_r32(e, dst, e.peep.reg)
	}
	return true
}

// peep_after_load records a load that was emitted normally.
@(private)
peep_after_load :: proc(e: ^Emitter, dst, base: Reg, disp: i32, wide: bool, start: int) {
	if base == .RBP {
		e.peep.valid = true
		e.peep.slot = disp
		e.peep.reg = dst
		e.peep.bits = u8(32) if !wide else u8(64)
		e.peep.end = len(e.code)
		peep_verify(e, "peep_after_load")
		return
	}
	// A load through another base cannot change a frame slot, but it does
	// not extend the chain either.
	if !peep_chain_ok(e, start) || dst == e.peep.reg {
		e.peep.valid = false
	} else {
		e.peep.end = len(e.code)
	}
	peep_verify(e, "peep_after_load")
}

// peep_store_fuse reports whether a store of `src` into a frame slot writes
// back the value the slot already holds (in which case it can be dropped).
@(private)
peep_store_fuse :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg, wide: bool, start: int) -> bool {
	bits := u8(32) if !wide else u8(64)
	return peep_chain_ok(e, start) && base == .RBP && e.peep.slot == disp &&
		e.peep.reg == src && e.peep.bits == bits
}

// peep_after_store records a store that was emitted.
@(private)
peep_after_store :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg, wide: bool, start: int) {
	if base == .RBP {
		e.peep.valid = true
		e.peep.slot = disp
		e.peep.reg = src
		e.peep.bits = u8(32) if !wide else u8(64)
		e.peep.end = len(e.code)
		peep_verify(e, "peep_after_store")
		return
	}
	// A store through another base may alias any frame slot (a pointer to
	// one can be in the base register): end the chain.
	e.peep.valid = false
	peep_verify(e, "peep_after_store")
}

// peep_after_reg_write updates the record after a mov between registers.
@(private)
peep_after_reg_write :: proc(e: ^Emitter, dst: Reg, start: int) {
	if !peep_chain_ok(e, start) || dst == e.peep.reg {
		e.peep.valid = false
	} else {
		e.peep.end = len(e.code)
	}
	peep_verify(e, "peep_after_reg_write")
}

// --- Block-scoped value cache ----------------------------------------------
//
// Every entry says: the low `bits` bits of frame slot `slot` currently equal
// the low bits of register `reg`. The rules that keep it sound:
//
//  - A cached register's value is only trusted until the register is written:
//    every helper that writes a GPR calls peep_kill.
//  - A slot's entry is updated by a frame store of known width, invalidated by
//    a partial store (byte/word/SSE) and by pop to the slot.
//  - A store through any other base register may alias the frame (a pointer
//    to a slot can live anywhere), so it drops the whole cache; a call does
//    the same (the callee may write escaped slots and clobbers registers).
//  - Label binds, jumps and returns drop it too (control can arrive from
//    elsewhere); a jcc keeps it, because the fall-through sees the same
//    registers and the branch target starts with a label bind.

@(private)
peep_cache_clear :: proc(e: ^Emitter) {
	e.peep.cache_used = 0
	e.peep.cache_next = 0
	e.peep.norm_valid = false
	e.peep.addr_hold = {}
	e.peep.dead_valid = false
}

// peep_dead_trackable: the stack pointer, frame pointer and arena base are
// never eliminated - their writes are structural, not values.
@(private)
peep_dead_trackable :: proc(reg: Reg) -> bool {
	return reg != .RSP && reg != .RBP && reg != .R15
}

// peep_dead_before drops the previous instruction when it was a flag-neutral
// pure write of `reg` that ends exactly at `start` - the caller guarantees the
// current instruction overwrites `reg` completely without reading it.
//
// Returns the start of the current instruction: a drop moves it back to
// `dead_start`, so callers must use the result (not their captured `start`)
// for every position they record afterwards - a record anchored on the old
// position can later resize the code buffer *up*, filling the gap with zero
// bytes that execute as garbage instructions, and a following peep_dead_record
// must span the emitted bytes exactly.
@(private)
peep_dead_before :: proc(e: ^Emitter, reg: Reg, start: int) -> int {
	if !peep_dead_trackable(reg) {
		return start
	}
	if e.peep.dead_valid && e.peep.dead_end == start && e.peep.dead_reg == reg {
		peep_resize(e, e.peep.dead_start)
		e.peep.dead_valid = false
		e.peep.valid = false
		e.peep.addr_valid = false
		return len(e.code)
	}
	return start
}

// peep_dead_record notes a flag-neutral instruction that wrote `reg` and
// nothing else, spanning [start, len(code)).
@(private)
peep_dead_record :: proc(e: ^Emitter, reg: Reg, start: int) {
	if !peep_dead_trackable(reg) {
		return
	}
	e.peep.dead_valid = true
	e.peep.dead_start = start
	e.peep.dead_end = len(e.code)
	e.peep.dead_reg = reg
	peep_verify(e, "peep_dead_record")
}

// peep_find returns the index of `slot`'s entry, or -1.
@(private)
peep_find :: proc(e: ^Emitter, slot: i32) -> int {
	for i in 0 ..< e.peep.cache_used {
		if e.peep.cache[i].slot == slot {
			return i
		}
	}
	return -1
}

// peep_kill drops every entry held by `reg`: it is about to be overwritten.
peep_kill :: proc(e: ^Emitter, reg: Reg) {
	e.peep.addr_hold[int(reg)] = {}
	if e.peep.norm_valid && (e.peep.norm_reg == reg || e.peep.norm_src == reg) {
		e.peep.norm_valid = false
	}
	if e.peep.cache_used == 0 {
		return
	}
	i := 0
	for i < e.peep.cache_used {
		if e.peep.cache[i].reg == reg {
			e.peep.cache_used -= 1
			e.peep.cache[i] = e.peep.cache[e.peep.cache_used]
		} else {
			i += 1
		}
	}
}

// peep_kill_pair kills the two registers of a div/mul/cqo-style clobber.
peep_kill_pair :: proc(e: ^Emitter, a, b: Reg) {
	peep_kill(e, a)
	peep_kill(e, b)
}

// peep_ranges_overlap reports whether a cached value of `bits` bits at `slot`
// shares a byte with the `width`-byte write at `disp`. Frame slots are not
// disjoint: a 16-byte aggregate copy at one offset can overwrite an 8-byte
// field entry at another, so invalidation must be by byte range, not by exact
// displacement.
@(private)
peep_ranges_overlap :: proc(slot: i32, bits: u8, disp: i32, width: int) -> bool {
	ent_lo := i64(slot)
	ent_hi := ent_lo + i64((int(bits) + 7) / 8)
	op_lo := i64(disp)
	op_hi := op_lo + i64(width)
	return ent_lo < op_hi && op_lo < ent_hi
}

// peep_store records a store to memory at [base + disp] of `bits` known bits
// from `src`, or drops what it may invalidate.
peep_store :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg, bits: u8) {
	if base == .RBP {
		width := (int(bits) + 7) / 8
		i := 0
		for i < e.peep.cache_used {
			ent := e.peep.cache[i]
			if ent.slot == disp {
				if ent.reg == src && ent.bits >= bits {
					e.peep.dbg_store_redundant += 1
				}
				// The stored range starts at the entry's own slot: the entry
				// now equals the stored value, at the store's width.
				e.peep.cache[i].reg = src
				e.peep.cache[i].bits = bits
				i += 1
				continue
			}
			if peep_ranges_overlap(ent.slot, ent.bits, disp, width) {
				// A partial overwrite of a different slot: the entry no
				// longer describes memory.
				e.peep.cache_used -= 1
				e.peep.cache[i] = e.peep.cache[e.peep.cache_used]
				continue
			}
			i += 1
		}
		if peep_find(e, disp) >= 0 {
			return
		}
		idx: int
		if e.peep.cache_used < PEEP_CACHE_N {
			idx = e.peep.cache_used
			e.peep.cache_used += 1
		} else {
			idx = e.peep.cache_next
			e.peep.cache_next = (e.peep.cache_next + 1) % PEEP_CACHE_N
		}
		e.peep.cache[idx] = Peep_Entry{slot = disp, reg = src, bits = bits}
		return
	}
	// A store through another base may alias any frame slot. (rsp-based
	// writes address the outgoing argument area below the frame, which no
	// frame slot can occupy.) r15 is not exempt: it addresses the temp
	// arena, whose slots do have entries, so a store through it can alias
	// one.
	if base != .RSP {
		peep_cache_clear(e)
	}
}

// peep_mem_clobber handles a `width`-byte memory write the cache cannot
// describe (a partial store, an XMM store, a pop to memory): every entry the
// write overlaps has an unknown value.
peep_mem_clobber :: proc(e: ^Emitter, base: Reg, disp: i32, width: int) {
	if base == .RBP {
		i := 0
		for i < e.peep.cache_used {
			ent := e.peep.cache[i]
			if peep_ranges_overlap(ent.slot, ent.bits, disp, width) {
				e.peep.cache_used -= 1
				e.peep.cache[i] = e.peep.cache[e.peep.cache_used]
			} else {
				i += 1
			}
		}
	} else if base != .RSP {
		// Through an unknown pointer: it may alias any slot. (rsp-based
		// writes address the outgoing area, never the frame slots; r15
		// addresses the arena, whose slots do have entries.)
		peep_cache_clear(e)
	}
}

// peep_load tries to serve a load of `bits` bits from [base + disp] into
// `dst` from the cache. Returns true when the load was emitted (or was a
// no-op). On a miss it emits nothing and the caller emits the load normally
// and then calls peep_load_record.
peep_load :: proc(e: ^Emitter, dst, base: Reg, disp: i32, bits: u8) -> bool {
	if base != .RBP {
		peep_kill(e, dst)
		return false
	}
	i := peep_find(e, disp)
	if i < 0 {
		return false
	}
	ent := e.peep.cache[i]
	if ent.bits < bits {
		return false
	}
	if ent.reg == dst {
		if ent.bits == bits {
			e.peep.dbg_cache_hits += 1
			return true // dst already holds exactly the slot's value
		}
		// A narrower load zero-extends; a self 32-bit mov does the same and
		// drops the entry (dst no longer holds the full value).
		mov_r32_r32(e, dst, dst)
		e.peep.dbg_cache_hits += 1
		return true
	}
	if bits == 64 {
		mov_r64_r64(e, dst, ent.reg)
	} else {
		mov_r32_r32(e, dst, ent.reg)
	}
	e.peep.dbg_cache_hits += 1
	return true
}

// peep_load_record notes a load that was emitted normally: the slot's value is
// now in `dst` at width `bits`.
peep_load_record :: proc(e: ^Emitter, dst, base: Reg, disp: i32, bits: u8) {
	peep_kill(e, dst)
	if base == .RBP {
		peep_store(e, base, disp, dst, bits)
	}
}

// peep_load_sxd serves `movsxd dst, dword [base + disp]` from the cache: a
// cached 32-bit (or wider) value holds the slot's low 32 bits, which is all a
// sign-extending load reads.
peep_load_sxd :: proc(e: ^Emitter, dst, base: Reg, disp: i32) -> bool {
	if base != .RBP {
		peep_kill(e, dst)
		return false
	}
	i := peep_find(e, disp)
	if i < 0 || e.peep.cache[i].bits < 32 {
		return false
	}
	movsxd_r64_r32(e, dst, e.peep.cache[i].reg)
	e.peep.dbg_cache_hits += 1
	return true
}



emitter_init :: proc(e: ^Emitter, capacity := 256) {
	e.code = make([dynamic]u8, 0, capacity)
}

emitter_destroy :: proc(e: ^Emitter) {
	delete(e.code)
}

@(private)
emit_u32 :: proc(e: ^Emitter, v: u32) {
	code_u8(&e.code, u8(v)); code_u8(&e.code, u8(v >> 8)); code_u8(&e.code, u8(v >> 16)); code_u8(&e.code, u8(v >> 24))
}

@(private)
emit_u64 :: proc(e: ^Emitter, v: u64) {
	code_u8(&e.code, u8(v)); code_u8(&e.code, u8(v >> 8)); code_u8(&e.code, u8(v >> 16)); code_u8(&e.code, u8(v >> 24)); code_u8(&e.code, u8(v >> 32)); code_u8(&e.code, u8(v >> 40)); code_u8(&e.code, u8(v >> 48)); code_u8(&e.code, u8(v >> 56))
}

@(private)
emit_rex_bits :: proc(e: ^Emitter, w, r, x, b: bool) {
	rex := u8(0x40)
	if w { rex |= 0x08 }
	if r { rex |= 0x04 }
	if x { rex |= 0x02 }
	if b { rex |= 0x01 }
	if rex != 0x40 {
		code_u8(&e.code, rex)
	}
}

// REX is only needed when W=1 or a register operand is R8-R15.
@(private)
emit_rex :: proc(e: ^Emitter, wide: bool, reg: Reg, rm: Reg) {
	emit_rex_bits(e, wide, (u8(reg) & 0x08) != 0, false, (u8(rm) & 0x08) != 0)
}

// ALU r/m, r with mod=11 (register direct). Opcode is the r/m <- r direction.
@(private)
emit_alu_rr :: proc(e: ^Emitter, opcode: u8, dst, src: Reg, wide: bool) {
	// Value-cache maintenance: the r/m operand is the destination for the
	// r/m <- r forms, the reg field for the r -> r/m forms; cmp and test only
	// write flags.
	switch opcode {
	case 0x01, 0x29, 0x11, 0x19, 0x21, 0x09, 0x31, 0x89:
		peep_kill(e, dst)
	case 0x03, 0x2B, 0x23, 0x0B, 0x33, 0x8B:
		peep_kill(e, src)
	}
	emit_rex(e, wide, src, dst)
	modrm := u8(0xC0) | ((u8(src) & 0x07) << 3) | (u8(dst) & 0x07)
	code_u8(&e.code, opcode); code_u8(&e.code, modrm)
}

mov_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) {
	if e.peep.enabled {
		start := len(e.code)
		if dst == src {
			return
		}
		start = peep_dead_before(e, dst, start)
		emit_alu_rr(e, 0x89, dst, src, true)
		peep_after_reg_write(e, dst, start)
		peep_dead_record(e, dst, start)
		return
	}
	emit_alu_rr(e, 0x89, dst, src, true)
}

// xchg r64, r64: the RAX short form (90+rd) when one operand is RAX, 87 /r
// otherwise.
xchg_r64_r64 :: proc(e: ^Emitter, a, b: Reg) {
	if a == b {
		return
	}
	peep_kill_pair(e, a, b)
	if a == .RAX || b == .RAX {
		other := b if a == .RAX else a
		emit_rex_bits(e, true, false, false, (u8(other) & 0x08) != 0)
		code_u8(&e.code, 0x90 | (u8(other) & 0x07))
		return
	}
	emit_rex(e, true, b, a)
	code_u8(&e.code, 0x87); code_u8(&e.code, 0xC0 | ((u8(b) & 0x07) << 3) | (u8(a) & 0x07))
}

mov_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) {
	// A 32-bit self-mov is not a no-op: it zero-extends. Only the 64-bit form
	// is dropped.
	if peep_norm_skip(e, .Mov32, dst, src) {
		return
	}
	if e.peep.enabled {
		start := len(e.code)
		if dst != src {
			start = peep_dead_before(e, dst, start)
		}
		emit_alu_rr(e, 0x89, dst, src, false)
		peep_after_reg_write(e, dst, start)
		peep_norm_record(e, .Mov32, dst, src)
		if dst != src {
			peep_dead_record(e, dst, start)
		}
		return
	}
	emit_alu_rr(e, 0x89, dst, src, false)
}

add_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x01, dst, src, true) }
sub_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x29, dst, src, true) }
adc_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x11, dst, src, true) }
sbb_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x19, dst, src, true) }
and_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x21, dst, src, true) }
or_r64_r64  :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x09, dst, src, true) }
xor_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x31, dst, src, true) }
cmp_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x39, dst, src, true) }

// The 32-bit forms zero-extend their result into the full 64-bit register.
xor_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x31, dst, src, false) }
add_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x01, dst, src, false) }
sub_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x29, dst, src, false) }
and_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x21, dst, src, false) }
or_r32_r32  :: proc(e: ^Emitter, dst, src: Reg) { emit_alu_rr(e, 0x09, dst, src, false) }
imul_r32_r32 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	emit_rex(e, false, dst, src)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xAF); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

// imul r32, r32, imm32 (69 /r id)
imul_r32_r32_imm32 :: proc(e: ^Emitter, dst, src: Reg, imm: u32) {
	peep_kill(e, dst)
	emit_rex(e, false, dst, src)
	code_u8(&e.code, 0x69); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	emit_u32(e, imm)
}

// mov r32, imm32: zero-extends the immediate into the 64-bit register.
// Safe for addresses only when the address is below 4 GiB.
mov_r32_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	peep_kill(e, dst)
	// A small non-negative constant is shorter staged through the stack: push
	// imm8 (2 bytes) + pop reg (1-2 bytes) against 5-6 for the mov. The pair is
	// atomic (adjacent, balanced) and touches no flags; push imm8 sign-extends,
	// which matches the zero-extending mov exactly for 0..127. RSP itself is
	// never a destination: the pair would pop over its own write.
	if imm <= 0x7F && dst != .RSP {
		code_u8(&e.code, 0x6A); code_u8(&e.code, u8(imm))
		if (u8(dst) & 0x08) != 0 {
			code_u8(&e.code, 0x41) // REX.B
		}
		code_u8(&e.code, 0x58 + (u8(dst) & 0x07))
		return
	}
	if (u8(dst) & 0x08) != 0 {
		code_u8(&e.code, 0x41) // REX.B
	}
	code_u8(&e.code, 0xB8 + (u8(dst) & 0x07))
	emit_u32(e, imm)
}

// mov r64, imm: the shortest encoding that materializes `imm` exactly.
// A value that fits u32 zero-extends through the 32-bit form (5-6 bytes), one
// that fits i32 sign-extends through the 64-bit imm32 form (7 bytes), and
// anything wider needs movabs (10 bytes).
mov_r64_imm64 :: proc(e: ^Emitter, dst: Reg, imm: u64) {
	peep_kill(e, dst)
	if imm <= 0xFFFF_FFFF {
		mov_r32_imm32(e, dst, u32(imm))
		return
	}
	if i64(imm) >= -0x8000_0000 && i64(imm) <= 0x7FFF_FFFF {
		emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
		code_u8(&e.code, 0xC7); code_u8(&e.code, 0xC0 | (u8(dst) & 0x07))
		emit_u32(e, u32(imm))
		return
	}
	rex := u8(0x48)
	if (u8(dst) & 0x08) != 0 {
		rex |= 0x01
	}
	code_u8(&e.code, rex); code_u8(&e.code, 0xB8 + (u8(dst) & 0x07))
	emit_u64(e, imm)
}

push_r64 :: proc(e: ^Emitter, reg: Reg) {
	if (u8(reg) & 0x08) != 0 {
		code_u8(&e.code, 0x41)
	}
	code_u8(&e.code, 0x50 + (u8(reg) & 0x07))
}

pop_r64 :: proc(e: ^Emitter, reg: Reg) {
	peep_kill(e, reg)
	if (u8(reg) & 0x08) != 0 {
		code_u8(&e.code, 0x41)
	}
	code_u8(&e.code, 0x58 + (u8(reg) & 0x07))
}

// push qword [base + disp] (FF /6): a memory-to-memory scratch with no register
// clobber (the stack itself is the temporary). In long mode the operand size of
// push/pop is 64 by default, so no REX.W is emitted (it would be ignored).
push_m64 :: proc(e: ^Emitter, base: Reg, disp: i32) {
	emit_mem_op(e, 0xFF, Reg(6), base, disp, false)
}

// pop qword [base + disp] (8F /0).
pop_m64 :: proc(e: ^Emitter, base: Reg, disp: i32) {
	emit_mem_op(e, 0x8F, Reg(0), base, disp, false)
}

imul_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xAF); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

@(private)
emit_group3_b64 :: proc(e: ^Emitter, extension: u8, reg: Reg) {
	// mul/div/idiv write rdx:rax; not/neg write their operand.
	switch extension {
	case 4, 6, 7:
		peep_kill_pair(e, .RAX, .RDX)
	case 2, 3:
		peep_kill(e, reg)
	}
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xF7); code_u8(&e.code, 0xC0 | ((extension & 0x07) << 3) | (u8(reg) & 0x07))
}

// mul r64: RDX:RAX = RAX * reg (unsigned)
mul_r64 :: proc(e: ^Emitter, reg: Reg) { emit_group3_b64(e, 4, reg) }

neg_r64  :: proc(e: ^Emitter, reg: Reg) { emit_group3_b64(e, 3, reg) }
idiv_r64 :: proc(e: ^Emitter, reg: Reg) { emit_group3_b64(e, 7, reg) }
div_r64  :: proc(e: ^Emitter, reg: Reg) { emit_group3_b64(e, 6, reg) }

// adc r64, imm32
adc_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 2, dst, imm)
}

// sbb r64, imm32
sbb_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 3, dst, imm)
}

// rcl r64, 1
rcl_r64_1 :: proc(e: ^Emitter, reg: Reg) {
	peep_kill(e, reg)
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xD1); code_u8(&e.code, 0xC0 | (2 << 3) | (u8(reg) & 0x07))
}

// shl r64, imm8
shl_r64_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (4 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// shr r64, imm8
shr_r64_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (5 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// sar r64, imm8
sar_r64_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (7 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// shl r32, imm8: the 32-bit result zero-extends into the full register, which
// is the canonical u32 form.
shl_r32_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, false, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (4 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// shr r32, imm8
shr_r32_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, false, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (5 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// sar r32, imm8
sar_r32_imm8 :: proc(e: ^Emitter, reg: Reg, count: u8) {
	peep_kill(e, reg)
	emit_rex_bits(e, false, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xC1); code_u8(&e.code, 0xC0 | (7 << 3) | (u8(reg) & 0x07)); code_u8(&e.code, count)
}

// movsxd r64, r/m32 (register direct).
movsxd_r64_r32 :: proc(e: ^Emitter, dst, src: Reg) {
	if peep_norm_skip(e, .Sxd32, dst, src) {
		return
	}
	start := len(e.code)
	if dst != src {
		start = peep_dead_before(e, dst, start)
	}
	peep_kill(e, dst)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x63); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	peep_norm_record(e, .Sxd32, dst, src)
	if dst != src {
		peep_dead_record(e, dst, start)
	}
}

// movsx r64, r/m8 (register direct).
movsx_r64_r8 :: proc(e: ^Emitter, dst, src: Reg) {
	if peep_norm_skip(e, .Sx8, dst, src) {
		return
	}
	peep_kill(e, dst)
	emit_rex_bits(e, true, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBE); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	peep_norm_record(e, .Sx8, dst, src)
}

// movsx r64, r/m16 (register direct).
movsx_r64_r16 :: proc(e: ^Emitter, dst, src: Reg) {
	if peep_norm_skip(e, .Sx16, dst, src) {
		return
	}
	peep_kill(e, dst)
	emit_rex_bits(e, true, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBF); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	peep_norm_record(e, .Sx16, dst, src)
}

// movzx r64, r/m8 (register direct).
movzx_r64_r8 :: proc(e: ^Emitter, dst, src: Reg) {
	if peep_norm_skip(e, .Zx8, dst, src) {
		return
	}
	peep_kill(e, dst)
	// The 32-bit destination form already zero-extends into the full register.
	// A REX prefix is only needed for an extended register, or to select
	// spl/bpl/sil/dil (byte regs 4-7) over ah/ch/dh/bh.
	if (u8(dst) & 0x08) != 0 || (u8(src) & 0x08) != 0 || (u8(src) & 0x07) >= 4 {
		rex := u8(0x40)
		if (u8(dst) & 0x08) != 0 {
			rex |= 0x04
		}
		if (u8(src) & 0x08) != 0 {
			rex |= 0x01
		}
		code_u8(&e.code, rex)
	}
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	peep_norm_record(e, .Zx8, dst, src)
}

// movzx r64, r/m16 (register direct).
movzx_r64_r16 :: proc(e: ^Emitter, dst, src: Reg) {
	if peep_norm_skip(e, .Zx16, dst, src) {
		return
	}
	peep_kill(e, dst)
	// The 32-bit destination form already zero-extends into the full register.
	emit_rex_bits(e, false, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB7); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	peep_norm_record(e, .Zx16, dst, src)
}

// cqo: sign-extend rax into rdx:rax for 64-bit idiv.
cqo :: proc(e: ^Emitter) {
	peep_kill(e, .RDX)
	code_u8(&e.code, 0x48); code_u8(&e.code, 0x99)
}

// ALU r64, imm32 with the group /extension opcode (0x83 imm8 when it fits).
@(private)
emit_alu_r64_imm32 :: proc(e: ^Emitter, extension: u8, dst: Reg, imm: u32) {
	if extension != 7 { // cmp only writes flags
		peep_kill(e, dst)
	}
	if extension == 7 && imm == 0 {
		test_r64_r64(e, dst, dst)
		return
	}
	if i32(imm) >= -128 && i32(imm) <= 127 {
		emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
		code_u8(&e.code, 0x83); code_u8(&e.code, 0xC0 | ((extension & 0x07) << 3) | (u8(dst) & 0x07)); code_u8(&e.code, u8(imm))
		return
	}
	if dst == .RAX {
		// Accumulator short form (05/0D/.../3D): one byte shorter than 81 /x.
		code_u8(&e.code, 0x48); code_u8(&e.code, 0x05 + ((extension & 0x07) << 3))
		emit_u32(e, imm)
		return
	}
	emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x81); code_u8(&e.code, 0xC0 | ((extension & 0x07) << 3) | (u8(dst) & 0x07))
	emit_u32(e, imm)
}

// add r64, imm32 (imm is non-negative).
add_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 0, dst, imm)
}

// ALU r32, imm32 (no REX.W: the result is zero-extended into the register).
emit_alu_r32_imm32 :: proc(e: ^Emitter, extension: u8, dst: Reg, imm: u32) {
	if extension != 7 { // cmp only writes flags
		peep_kill(e, dst)
	}
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	rm := u8(dst) & 0x07
	if imm <= 127 {
		code_u8(&e.code, 0x83); code_u8(&e.code, 0xC0 | ((extension & 0x07) << 3) | rm); code_u8(&e.code, u8(imm))
	} else {
		code_u8(&e.code, 0x81); code_u8(&e.code, 0xC0 | ((extension & 0x07) << 3) | rm)
		emit_u32(e, imm)
	}
}

// and r32, imm32 (no REX.W: the upper 32 bits are zeroed).
and_r32_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	peep_kill(e, dst)
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x81); code_u8(&e.code, 0xE0 | (u8(dst) & 0x07))
	emit_u32(e, imm)
}

// cmp r32, imm32 (no REX.W).
cmp_r32_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x81); code_u8(&e.code, 0xF8 | (u8(dst) & 0x07))
	emit_u32(e, imm)
}

// sub r64, imm32 (imm is non-negative).
sub_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 5, dst, imm)
}

// leave: rsp = rbp; pop rbp (the 1-byte form of the epilogue).
leave :: proc(e: ^Emitter) {
	peep_kill_pair(e, .RSP, .RBP)
	code_u8(&e.code, 0xC9)
}

// sub rsp, imm32 using a fixed 7-byte encoding; returns the imm32 offset for patching.
sub_rsp_imm32_fixed :: proc(e: ^Emitter) -> int {
	peep_kill(e, .RSP)
	code_u8(&e.code, 0x48); code_u8(&e.code, 0x81); code_u8(&e.code, 0xEC)
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// Condition codes (low nibble of the 0F 8x / 0F 9x opcodes).
Condition :: enum u8 {
	O  = 0x0,
	NO = 0x1,
	E  = 0x4,
	NE = 0x5,
	L  = 0xC,
	LE = 0xE,
	G  = 0xF,
	GE = 0xD,
	B  = 0x2,
	AE = 0x3,
	BE = 0x6,
	A  = 0x7,
	P  = 0xA,
	NP = 0xB,
	S  = 0x8,
	NS = 0x9,
}

// test r64, r64
test_r64_r64 :: proc(e: ^Emitter, a, b: Reg) {
	emit_rex(e, true, a, b)
	code_u8(&e.code, 0x85); code_u8(&e.code, 0xC0 | ((u8(a) & 0x07) << 3) | (u8(b) & 0x07))
}

// Materialize al = condition flags, then zero-extend al into rax.
// setcc_reg materializes `cond` into the low byte of `reg` (REX only when it
// changes the encoding: extended registers, and rsp/rbp/rsi/rdi whose low
// bytes are only reachable with a REX prefix).
setcc_reg :: proc(e: ^Emitter, cond: Condition, reg: Reg) {
	peep_kill(e, reg) // partial write: the whole entry goes
	if (u8(reg) & 0x08) != 0 || (u8(reg) & 0x07) >= 4 {
		code_u8(&e.code, 0x40 | ((u8(reg) & 0x08) >> 3))
	}
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x90 + u8(cond)); code_u8(&e.code, 0xC0 | (u8(reg) & 0x07))
}

// movzx_r32_r8 zero-extends the low byte of `src` into the 32-bit `dst`.
movzx_r32_r8 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	rex := u8(0x40)
	if (u8(dst) & 0x08) != 0 {
		rex |= 0x04
	}
	if (u8(src) & 0x08) != 0 {
		rex |= 0x01
	}
	code_u8(&e.code, rex); code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

emit_bool_from_flags :: proc(e: ^Emitter, cond: Condition) {
	peep_kill(e, .RAX)
	e.peep.bool_valid = true
	e.peep.bool_cond = cond
	e.peep.bool_start = len(e.code)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x90 + u8(cond)); code_u8(&e.code, 0xC0) // setcc al
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6); code_u8(&e.code, 0xC0)            // movzx eax, al
	e.peep.bool_end = len(e.code)
	peep_verify(e, "emit_bool_from_flags")
}

// Materialize the condition flags into r11, zero-extended to 64 bits. Used
// where rax already holds a result that must survive.
emit_bool_from_flags_r11 :: proc(e: ^Emitter, cond: Condition) {
	peep_kill(e, .R11)
	code_u8(&e.code, 0x41); code_u8(&e.code, 0x0F); code_u8(&e.code, 0x90 + u8(cond)); code_u8(&e.code, 0xC3) // setcc r11b
	code_u8(&e.code, 0x4D); code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6); code_u8(&e.code, 0xDB)            // movzx r11, r11b
}

// call rel32; returns the offset of the 32-bit displacement for patching.
call_rel32 :: proc(e: ^Emitter) -> int {
	peep_cache_clear(e) // the callee clobbers registers and may write escaped slots
	code_u8(&e.code, 0xE8)
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// call r64 (indirect): FF /2.
call_r64 :: proc(e: ^Emitter, reg: Reg) {
	peep_cache_clear(e)
	emit_rex_bits(e, false, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0xFF); code_u8(&e.code, 0xD0 | (u8(reg) & 0x07))
}

// call qword [base + disp] (FF /2): the call target is read straight from
// memory, for a target register that would only be loaded for this call.
call_m64 :: proc(e: ^Emitter, base: Reg, disp: i32) {
	peep_cache_clear(e)
	emit_mem_op(e, 0xFF, Reg(2), base, disp, false)
}

// jmp rel32; returns the offset of the 32-bit displacement for patching.
jmp_rel32 :: proc(e: ^Emitter) -> int {
	peep_cache_clear(e) // control leaves this block for good
	code_u8(&e.code, 0xE9)
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// jcc rel32; returns the offset of the 32-bit displacement for patching.
jcc_rel32 :: proc(e: ^Emitter, cond: Condition) -> int {
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x80 + u8(cond))
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// arena_rebase maps a frame operand [base + disp] onto the temp arena's base
// register when it addresses a slot above the pre-body frame. The effective
// address is unchanged; only the encoding (and therefore its length) differs.
@(private)
arena_rebase :: proc(e: ^Emitter, base: Reg, disp: i32) -> (Reg, i32) {
	// Temp-arena addressing: [rbp - off] with off past the pre-body frame is
	// re-based onto R15 (rbp - arena_top), which turns disp32 into disp8 for
	// the recyclable arena slots.
	if e.arena_top > 0 && base == .RBP && disp < -e.arena_top && disp >= -e.arena_top - ARENA_BYTES {
		return .R15, disp + e.arena_top + ARENA_BIAS
	}
	return base, disp
}

// Memory operands use [base + disp], with no index register. The SIB byte is
// emitted when the base is rsp/r12 (low bits == 4).
@(private)
emit_mem_modrm :: proc(e: ^Emitter, reg: Reg, base: Reg, disp: i32) {
	if e.dbg_count && base == .RBP {
		off := -disp
		if off <= e.arena_top {
			e.dbg_mem_local += 1
			b := int(off) / 128
			if b < 0 {
				b = 0
			}
			if b >= len(e.dbg_local_buckets) {
				b = len(e.dbg_local_buckets) - 1
			}
			e.dbg_local_buckets[b] += 1
		} else if off <= e.arena_top + ARENA_BYTES {
			e.dbg_mem_arena += 1
		} else {
			e.dbg_mem_perm += 1
			b := int(off - e.arena_top - ARENA_BYTES) / 256
			if b < 0 {
				b = 0
			}
			if b >= len(e.dbg_perm_buckets) {
				b = len(e.dbg_perm_buckets) - 1
			}
			e.dbg_perm_buckets[b] += 1
		}
	}
	b, d := arena_rebase(e, base, disp)
	base_low := u8(b) & 0x07
	mod := u8(0x00)
	if d == 0 && base_low != 5 {
		mod = 0x00
	} else if d >= -128 && d <= 127 {
		mod = 0x40
	} else {
		mod = 0x80
	}
	if e.dbg_count && (b == .RBP || b == .R15) {
		if mod == 0x40 {
			e.dbg_mem_disp8 += 1
		} else if mod == 0x80 {
			e.dbg_mem_disp32 += 1
		}
		e.dbg_mem_bytes += 1 + (base_low == 4 ? 1 : 0) + (mod == 0x40 ? 1 : mod == 0x80 ? 4 : 0)
	}
	code_u8(&e.code, mod | ((u8(reg) & 0x07) << 3) | base_low)
	if base_low == 4 {
		code_u8(&e.code, 0x24) // scale=0, index=none (4), base=rsp/r12 (4)
	}
	if mod == 0x40 {
		code_u8(&e.code, u8(i8(d)))
	} else if mod == 0x80 {
		emit_u32(e, u32(d))
	}
}

@(private)
emit_mem_op :: proc(e: ^Emitter, opcode: u8, reg: Reg, base: Reg, disp: i32, wide: bool) {
	// Value-cache maintenance (see Peep_State): register destinations are
	// killed, memory stores are recorded or invalidated.
	switch opcode {
	case 0x8B, 0x8D, 0x03, 0x2B, 0x23, 0x0B, 0x33, 0x63:
		peep_kill(e, reg)
	case 0x89:
		peep_store(e, base, disp, reg, 64 if wide else 32)
	case 0x8F:
		peep_mem_clobber(e, base, disp, 8)
	case 0xFF:
		if reg == Reg(2) {
			peep_cache_clear(e) // indirect call
		}
	}
	// lea of an arena slot: its address is now in a register and may outlive
	// the statement, so the slot must not be recycled. Only arena-range
	// levels matter; permanent slots are never recycled.
	if opcode == 0x8D && e.arena_top > 0 {
		if base == .RBP && disp < -e.arena_top {
			arena_pin_level(e, -disp - e.arena_top)
		} else if base == .R15 {
			// Same slot addressed through the arena base: [r15 + d] is
			// distance arena_top + ARENA_BIAS - d.
			lvl := i32(ARENA_BIAS) - disp
			if lvl > 0 && lvl <= ARENA_BYTES {
				arena_pin_level(e, lvl)
			}
		}
	}
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, wide, reg, b)
	code_u8(&e.code, opcode)
	emit_mem_modrm(e, reg, base, disp)
}

// lea reg, [rip + disp32]; returns the offset of the 32-bit displacement.
lea_reg_rip :: proc(e: ^Emitter, dst: Reg) -> int {
	peep_kill(e, dst)
	if e.pic {
		emit_rex(e, true, dst, .RAX)
	} else {
		// Fixed-address image: the address fits 32 bits, and the 32-bit lea
		// zero-extends it into the destination (REX.W would only widen the
		// computation).
		emit_rex_bits(e, false, (u8(dst) & 0x08) != 0, false, false)
	}
	append(&e.code, 0x8D, ((u8(dst) & 0x07) << 3) | 0x05)
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// lea rax, [rip + disp32]; returns the offset of the 32-bit displacement.
lea_rax_rip :: proc(e: ^Emitter) -> int {
	return lea_reg_rip(e, .RAX)
}

// mov dst, [rip + disp32]; returns the offset of the 32-bit displacement.
mov_r64_rip_m64 :: proc(e: ^Emitter, dst: Reg) -> int {
	peep_kill(e, dst)
	emit_rex_bits(e, true, (u8(dst) & 0x08) != 0, false, false)
	code_u8(&e.code, 0x8B); code_u8(&e.code, 0x05 | ((u8(dst) & 0x07) << 3))
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// mov [rip + disp32], src; returns the offset of the 32-bit displacement.
mov_rip_m64_r64 :: proc(e: ^Emitter, src: Reg) -> int {
	emit_rex_bits(e, true, (u8(src) & 0x08) != 0, false, false)
	code_u8(&e.code, 0x89); code_u8(&e.code, 0x05 | ((u8(src) & 0x07) << 3))
	off := len(e.code)
	emit_u32(e, 0)
	return off
}

// lea r64, [base + disp]
lea_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	// Frame-address reuse: a register that already holds [rbp + disp] makes
	// the lea a no-op (same register) or a register move (another one holds
	// it). The slot needs no new pin either way: a register holding an arena
	// slot's address means an earlier lea already leaked that slot.
	track := e.peep.enabled && base == .RBP && e.arena_top > 0 && dst != .RSP && dst != .RBP && dst != .R15
	if track {
		holder := -1
		for i in 0 ..< 16 {
			h := e.peep.addr_hold[i]
			if h.valid && h.disp == disp {
				holder = i
				break
			}
		}
		if holder == int(dst) {
			e.peep.addr_valid = false
			return
		}
		if holder >= 0 {
			mov_r64_r64(e, dst, Reg(holder))
			e.peep.addr_valid = false
			e.peep.addr_hold[int(dst)] = Addr_Hold{valid = true, disp = disp}
			return
		}
	}
	if e.peep.enabled && base != dst && dst != .R15 {
		start = peep_dead_before(e, dst, start)
	}
	emit_mem_op(e, 0x8D, dst, base, disp, true)
	if e.peep.enabled {
		if base != dst && dst != .R15 {
			peep_dead_record(e, dst, start)
		}
		peep_addr_record(e, dst, base, disp, start)
		if track {
			e.peep.addr_hold[int(dst)] = Addr_Hold{valid = true, disp = disp}
		}
	}
}

// reload_arena_base re-establishes R15 = rbp - (arena_top + ARENA_BIAS) after
// code that may clobber it (an asm template, an indirect call). Emitted raw:
// going through lea_r64_m64 would let the arena rebase rewrite this very
// access onto R15 itself, turning the reload into a no-op.
reload_arena_base :: proc(e: ^Emitter) {
	if e.arena_top <= 0 {
		return
	}
	peep_kill(e, .R15)
	emit_rex_bits(e, true, true, false, false) // REX.W R=1 (dst r15)
	code_u8(&e.code, 0x8D); code_u8(&e.code, 0xBD)               // lea r15, [rbp + disp32]
	emit_u32(e, u32(-e.arena_top - i32(ARENA_BIAS)))
}

// lea r64, [base + index*scale + disp] (SIB form). `index` must not be RSP.
lea_r64_m64_indexed :: proc(e: ^Emitter, dst, base, index: Reg, scale: u8, disp: i32) {
	peep_kill(e, dst)
	emit_rex_bits(e, true, (u8(dst) & 0x08) != 0, (u8(index) & 0x08) != 0, (u8(base) & 0x08) != 0)
	code_u8(&e.code, 0x8D)
	base_low := u8(base) & 0x07
	mod := u8(0x00)
	if disp == 0 && base_low != 5 {
		mod = 0x00
	} else if disp >= -128 && disp <= 127 {
		mod = 0x40
	} else {
		mod = 0x80
	}
	code_u8(&e.code, mod | ((u8(dst) & 0x07) << 3) | 0x04) // rm = 100: SIB follows
	sc: u8
	switch scale {
	case 1:
		sc = 0
	case 2:
		sc = 1
	case 4:
		sc = 2
	case 8:
		sc = 3
	}
	code_u8(&e.code, (sc << 6) | ((u8(index) & 0x07) << 3) | base_low)
	if mod == 0x40 {
		code_u8(&e.code, u8(i8(disp)))
	} else if mod == 0x80 {
		emit_u32(e, u32(disp))
	}
}

// mov r64, [base + disp]
mov_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	if e.peep.enabled {
		b, d := peep_addr_fold(e, base, disp, dst)
		start := len(e.code)
		if peep_load_fuse(e, dst, b, d, true, start) {
			return
		}
		if peep_load(e, dst, b, d, 64) {
			return
		}
		// A pure overwrite of dst (the address does not read it) makes a
		// preceding dead write of dst removable. Stack-based slots cannot
		// fault, so only those are recorded.
		pure := b != dst && dst != .R15 && dst != .RSP
		if pure {
			start = peep_dead_before(e, dst, start)
		}
		emit_mem_op(e, 0x8B, dst, b, d, true)
		peep_after_load(e, dst, b, d, true, start)
		peep_load_record(e, dst, b, d, 64)
		if pure {
			peep_dead_record(e, dst, start)
		}
		return
	}
	emit_mem_op(e, 0x8B, dst, base, disp, true)
}

// mov [base + disp], r64
mov_m64_r64 :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg) {
	if e.peep.enabled {
		start := len(e.code)
		if peep_store_fuse(e, base, disp, src, true, start) {
			return
		}
		emit_mem_op(e, 0x89, src, base, disp, true)
		peep_after_store(e, base, disp, src, true, start)
		return
	}
	emit_mem_op(e, 0x89, src, base, disp, true)
}

// cmp [base + disp], r64 (39 /r)
cmp_r64_m64 :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg) {
	emit_mem_op(e, 0x39, src, base, disp, true)
}

// cmp r64, [base + disp] (3B /r): computes reg - memory, matching cmp reg, reg.
cmp_reg_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	emit_mem_op(e, 0x3B, dst, base, disp, true)
}

// ALU r64, [base + disp] forms (reg is the accumulator / destination).
add_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) { emit_mem_op(e, 0x03, dst, base, disp, true) }
sub_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) { emit_mem_op(e, 0x2B, dst, base, disp, true) }
and_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) { emit_mem_op(e, 0x23, dst, base, disp, true) }
or_r64_m64  :: proc(e: ^Emitter, dst, base: Reg, disp: i32) { emit_mem_op(e, 0x0B, dst, base, disp, true) }
xor_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) { emit_mem_op(e, 0x33, dst, base, disp, true) }

// imul r64, [base + disp] (0F AF /r).
imul_r64_m64 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, true, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xAF)
	emit_mem_modrm(e, dst, base, disp)
}

// movzx r32, byte [base + disp]
movzx_r32_m8 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	pure := e.peep.enabled && base != dst
	if pure { start = peep_dead_before(e, dst, start) }
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, false, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6)
	emit_mem_modrm(e, dst, base, disp)
	if pure { peep_dead_record(e, dst, start) }
}

// movzx r64, byte [base + disp]. The 32-bit destination form already
// zero-extends into the full 64-bit register, so it needs no REX.W.
movzx_r64_m8 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	pure := e.peep.enabled && base != dst
	if pure { start = peep_dead_before(e, dst, start) }
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, false, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB6)
	emit_mem_modrm(e, dst, base, disp)
	if pure { peep_dead_record(e, dst, start) }
}

// movsx r64, byte [base + disp]
movsx_r64_m8 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	pure := e.peep.enabled && base != dst
	if pure { start = peep_dead_before(e, dst, start) }
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, true, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBE)
	emit_mem_modrm(e, dst, base, disp)
	if pure { peep_dead_record(e, dst, start) }
}

// movzx r64, word [base + disp]. As above: the 32-bit destination form
// zero-extends, no REX.W needed.
movzx_r64_m16 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	pure := e.peep.enabled && base != dst
	if pure { start = peep_dead_before(e, dst, start) }
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, false, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB7)
	emit_mem_modrm(e, dst, base, disp)
	if pure { peep_dead_record(e, dst, start) }
}

// movsx r64, word [base + disp]
movsx_r64_m16 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	start := len(e.code)
	pure := e.peep.enabled && base != dst
	if pure { start = peep_dead_before(e, dst, start) }
	peep_kill(e, dst)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, true, dst, b)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBF)
	emit_mem_modrm(e, dst, base, disp)
	if pure { peep_dead_record(e, dst, start) }
}

// mov r32, dword [base + disp] (zero-extends into r64)
mov_r32_m32 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	if e.peep.enabled {
		b, d := peep_addr_fold(e, base, disp, dst)
		start := len(e.code)
		if peep_load_fuse(e, dst, b, d, false, start) {
			return
		}
		if peep_load(e, dst, b, d, 32) {
			return
		}
		pure := b != dst && dst != .R15 && dst != .RSP
		if pure {
			start = peep_dead_before(e, dst, start)
		}
		emit_mem_op(e, 0x8B, dst, b, d, false)
		peep_after_load(e, dst, b, d, false, start)
		peep_load_record(e, dst, b, d, 32)
		if pure {
			peep_dead_record(e, dst, start)
		}
		return
	}
	emit_mem_op(e, 0x8B, dst, base, disp, false)
}

// movzx r64, dword [base + disp]
movzx_r64_m32 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	mov_r32_m32(e, dst, base, disp)
}

// movsxd r64, dword [base + disp]
movsxd_r64_m32 :: proc(e: ^Emitter, dst, base: Reg, disp: i32) {
	if e.peep.enabled && peep_load_sxd(e, dst, base, disp) {
		return
	}
	emit_mem_op(e, 0x63, dst, base, disp, true)
}

// mov-family load from [base + index*scale] into dst, no displacement.
// `opcode`/`opcode2` carry the load form (opcode2 != 0 for the 0F xx forms,
// e.g. 0x0F 0xB6 is movzx m8) and `wide` sets REX.W (sign-extending forms).
// scale must be 1, 2, 4 or 8; the index must not be rsp/r12 (SIB encodes
// "no index" for them).
emit_load_sib :: proc(e: ^Emitter, dst, base, index: Reg, scale: u8, opcode: u8, opcode2: u8, wide: bool) {
	peep_kill(e, dst)
	rex := u8(0x40)
	if wide {
		rex |= 0x08
	}
	if (u8(dst) & 0x08) != 0 {
		rex |= 0x04
	}
	if (u8(index) & 0x08) != 0 {
		rex |= 0x02
	}
	if (u8(base) & 0x08) != 0 {
		rex |= 0x01
	}
	if rex != 0x40 {
		code_u8(&e.code, rex)
	}
	code_u8(&e.code, opcode)
	if opcode2 != 0 {
		code_u8(&e.code, opcode2)
	}
	base_low := u8(base) & 0x07
	mod := u8(0x00)
	if base_low == 5 {
		mod = 0x40 // rbp/r13 as a base need a displacement
	}
	code_u8(&e.code, mod | ((u8(dst) & 0x07) << 3) | 0x04) // rm = 100: SIB follows
	sc: u8
	switch scale {
	case 2:
		sc = 1
	case 4:
		sc = 2
	case 8:
		sc = 3
	}
	code_u8(&e.code, (sc << 6) | ((u8(index) & 0x07) << 3) | base_low)
	if mod == 0x40 {
		code_u8(&e.code, 0)
	}
}

// mov word [base + disp], src16
mov_m16_r64 :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg) {
	peep_mem_clobber(e, base, disp, 2)
	code_u8(&e.code, 0x66)
	b, _ := arena_rebase(e, base, disp)
	emit_rex(e, false, src, b)
	code_u8(&e.code, 0x89)
	emit_mem_modrm(e, src, base, disp)
}

// mov dword [base + disp], src32
mov_m32_r64 :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg) {
	if e.peep.enabled {
		start := len(e.code)
		if peep_store_fuse(e, base, disp, src, false, start) {
			return
		}
		emit_mem_op(e, 0x89, src, base, disp, false)
		peep_after_store(e, base, disp, src, false, start)
		return
	}
	emit_mem_op(e, 0x89, src, base, disp, false)
}

// mov byte [base + disp], src8. REX is emitted only when it changes the
// encoding: it is required for rsp/rbp/rsi/rdi (so they select their low byte
// registers instead of ah/ch/dh/bh) and for the extended registers, but a
// plain al/cl/dl/bl store needs none.
mov_m8_r64 :: proc(e: ^Emitter, base: Reg, disp: i32, src: Reg) {
	peep_mem_clobber(e, base, disp, 1)
	b, _ := arena_rebase(e, base, disp)
	need_rex := (u8(src) & 0x08) != 0 || (u8(b) & 0x08) != 0 || (u8(src) & 0x07) >= 4
	if need_rex {
		rex := u8(0x40)
		if (u8(src) & 0x08) != 0 {
			rex |= 0x04
		}
		if (u8(b) & 0x08) != 0 {
			rex |= 0x01
		}
		code_u8(&e.code, rex)
	}
	code_u8(&e.code, 0x88)
	emit_mem_modrm(e, src, base, disp)
}

// SSE register-register form. The mandatory legacy prefix (66/F2/F3), if any,
// precedes REX. `reg` is the ModRM.reg field (REX.R) and `rm` is the r/m field
// (REX.B); either may be an Xmm or general-purpose register number.
@(private)
emit_sse_rr :: proc(e: ^Emitter, prefix: u8, opcode: u8, reg, rm: u8, wide: bool) {
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}
	emit_rex_bits(e, wide, (reg & 0x08) != 0, false, (rm & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, opcode); code_u8(&e.code, 0xC0 | ((reg & 0x07) << 3) | (rm & 0x07))
}

// SSE load/store with a memory operand [base + disp]. `reg` is the XMM operand
// in ModRM.reg (REX.R); `base` is the GPR in r/m (REX.B).
@(private)
emit_sse_mem :: proc(e: ^Emitter, prefix: u8, opcode: u8, reg: u8, base: Reg, disp: i32, wide: bool) {
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}
	b, _ := arena_rebase(e, base, disp)
	emit_rex_bits(e, wide, (reg & 0x08) != 0, false, (u8(b) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, opcode)
	emit_mem_modrm(e, Reg(reg), base, disp)
}

// movsd xmm, m64
movsd_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) {
	emit_sse_mem(e, 0xF2, 0x10, u8(dst), base, disp, false)
}

// movsd m64, xmm
movsd_m64_xmm :: proc(e: ^Emitter, base: Reg, disp: i32, src: Xmm) {
	peep_mem_clobber(e, base, disp, 8)
	emit_sse_mem(e, 0xF2, 0x11, u8(src), base, disp, false)
}

// movss xmm, m32
movss_xmm_m32 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) {
	emit_sse_mem(e, 0xF3, 0x10, u8(dst), base, disp, false)
}

// movss m32, xmm
movss_m32_xmm :: proc(e: ^Emitter, base: Reg, disp: i32, src: Xmm) {
	peep_mem_clobber(e, base, disp, 4)
	emit_sse_mem(e, 0xF3, 0x11, u8(src), base, disp, false)
}

// movq r64, xmm: r/m is the GPR, reg is the XMM.
movq_r64_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0x66, 0x7E, u8(src), u8(dst), true)
}

// movq xmm, r64: r/m is the GPR, reg is the XMM.
movq_xmm_r64 :: proc(e: ^Emitter, dst: Xmm, src: Reg) {
	emit_sse_rr(e, 0x66, 0x6E, u8(dst), u8(src), true)
}

// movd r32, xmm: r/m is the GPR, reg is the XMM.
movd_r32_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0x66, 0x7E, u8(src), u8(dst), false)
}

// movd xmm, r32: r/m is the GPR, reg is the XMM.
movd_xmm_r32 :: proc(e: ^Emitter, dst: Xmm, src: Reg) {
	emit_sse_rr(e, 0x66, 0x6E, u8(dst), u8(src), false)
}

addsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x58, u8(dst), u8(src), false) }
subsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x5C, u8(dst), u8(src), false) }
mulsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x59, u8(dst), u8(src), false) }
divsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x5E, u8(dst), u8(src), false) }

addss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x58, u8(dst), u8(src), false) }
subss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x5C, u8(dst), u8(src), false) }
mulss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x59, u8(dst), u8(src), false) }
divss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x5E, u8(dst), u8(src), false) }

// movss/movsd register-to-register (the 0F 10 load form with mod=11).
movss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x10, u8(dst), u8(src), false) }
movsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x10, u8(dst), u8(src), false) }

// movhps xmm, m64: load 8 bytes into the upper half of the XMM register.
movhps_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) {
	emit_sse_mem(e, 0, 0x16, u8(dst), base, disp, false)
}

// movhps m64, xmm: store the upper half of the XMM register.
movhps_m64_xmm :: proc(e: ^Emitter, base: Reg, disp: i32, src: Xmm) {
	peep_mem_clobber(e, base, disp, 8)
	emit_sse_mem(e, 0, 0x17, u8(src), base, disp, false)
}

// SSE arithmetic with a memory source [base + disp] (second operand).
addsd_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF2, 0x58, u8(dst), base, disp, false) }
subsd_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF2, 0x5C, u8(dst), base, disp, false) }
mulsd_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF2, 0x59, u8(dst), base, disp, false) }
divsd_xmm_m64 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF2, 0x5E, u8(dst), base, disp, false) }
addss_xmm_m32 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF3, 0x58, u8(dst), base, disp, false) }
subss_xmm_m32 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF3, 0x5C, u8(dst), base, disp, false) }
mulss_xmm_m32 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF3, 0x59, u8(dst), base, disp, false) }
divss_xmm_m32 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) { emit_sse_mem(e, 0xF3, 0x5E, u8(dst), base, disp, false) }
sqrtsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x51, u8(dst), u8(src), false) }
sqrtss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x51, u8(dst), u8(src), false) }

// cpuid: leaf in eax, subleaf in ecx; results in eax, ebx, ecx, edx.
// Clobbers ebx, which is callee-saved in the SysV ABI: callers that hold a
// live value there must save it themselves.
cpuid :: proc(e: ^Emitter) {
	peep_kill(e, .RAX); peep_kill(e, .RBX); peep_kill(e, .RCX); peep_kill(e, .RDX)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xA2)
}

// xgetbv: state component selector in ecx; results in eax and edx.
xgetbv :: proc(e: ^Emitter) {
	peep_kill_pair(e, .RAX, .RDX)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x01); code_u8(&e.code, 0xD0)
}

// rdtsc: the time-stamp counter in edx:eax.
rdtsc :: proc(e: ^Emitter) {
	peep_kill_pair(e, .RAX, .RDX)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x31)
}

// pclmulqdq xmm, xmm, imm8: carry-less product of selected 64-bit halves.
pclmulqdq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) {
	code_u8(&e.code, 0x66)
	emit_rex_bits(e, false, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x3A); code_u8(&e.code, 0x44); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07)); code_u8(&e.code, imm)
}

// movhlps xmm1, xmm2: xmm1[63:0] = xmm2[127:64].
movhlps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) {
	emit_sse_rr(e, 0, 0x12, u8(dst), u8(src), false)
}

// punpcklqdq xmm1, xmm2: xmm1 = {xmm1[63:0], xmm2[63:0]} (interleave the low
// quadwords: the low half is kept and the high half becomes xmm2's low half).
punpcklqdq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) {
	emit_sse_rr(e, 0x66, 0x6C, u8(dst), u8(src), false)
}

// movdqa xmm1, xmm2.
movdqa_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) {
	emit_sse_rr(e, 0x66, 0x6F, u8(dst), u8(src), false)
}

// SSE instruction with an explicit two-byte opcode map (0F 38 / 0F 3A).
@(private)
emit_sse_map_rr :: proc(e: ^Emitter, prefix: u8, op_map: u8, opcode: u8, reg, rm: u8) {
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}
	emit_rex_bits(e, false, (reg & 0x08) != 0, false, (rm & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, op_map); code_u8(&e.code, opcode); code_u8(&e.code, 0xC0 | ((reg & 0x07) << 3) | (rm & 0x07))
}

// SSE instruction with an explicit opcode map and an imm8 operand.
@(private)
emit_sse_map_rr_imm :: proc(e: ^Emitter, prefix: u8, op_map: u8, opcode: u8, reg, rm: u8, imm: u8) {
	if prefix != 0 {
		code_u8(&e.code, prefix)
	}
	emit_rex_bits(e, false, (reg & 0x08) != 0, false, (rm & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, op_map); code_u8(&e.code, opcode); code_u8(&e.code, 0xC0 | ((reg & 0x07) << 3) | (rm & 0x07)); code_u8(&e.code, imm)
}

// AES-NI: the round transform and its last-round variant, inverse forms, and
// the key schedule helpers.
aesenc_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0xDC, u8(dst), u8(src)) }
aesenclast_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0xDD, u8(dst), u8(src)) }
aesdec_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0xDE, u8(dst), u8(src)) }
aesdeclast_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0xDF, u8(dst), u8(src)) }
aesimc_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0xDB, u8(dst), u8(src)) }
aeskeygenassist_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) { emit_sse_map_rr_imm(e, 0x66, 0x3A, 0xDF, u8(dst), u8(src), imm) }

// SSSE3 byte shuffle (PSHUFB).
pshufb_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0x00, u8(dst), u8(src)) }

// SSE2 sum of absolute byte differences (PSADBW): per 64-bit lane, the sum
// of the eight unsigned byte-pair absolute differences in the low word.
psadbw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF6, u8(dst), u8(src), false) }

// SSE2 multiply-add of packed i16 pairs (PMADDWD): adjacent pair products
// summed into packed i32 lanes.
pmaddwd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF5, u8(dst), u8(src), false) }

// SSSE3 multiply-add of unsigned bytes by signed bytes (PMADDUBSW):
// adjacent pair products summed and saturated into packed i16 lanes.
pmaddubsw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0x66, 0x38, 0x04, u8(dst), u8(src)) }

// SHA-NI: one message-schedule or two-round SHA-1/SHA-256 step. SHA256RNDS2
// takes its message/constant operand implicitly in XMM0.
sha1nexte_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xC8, u8(dst), u8(src)) }
sha1msg1_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xC9, u8(dst), u8(src)) }
sha1msg2_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xCA, u8(dst), u8(src)) }
sha1rnds4_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) { emit_sse_map_rr_imm(e, 0, 0x3A, 0xCC, u8(dst), u8(src), imm) }
sha256rnds2_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xCB, u8(dst), u8(src)) }
sha256msg1_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xCC, u8(dst), u8(src)) }
sha256msg2_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_map_rr(e, 0, 0x38, 0xCD, u8(dst), u8(src)) }

// crc32 r32/r64, r/m8|16|32|64 (SSE4.2, CRC32C polynomial). The operand size
// of `src` selects the instruction form; `dst` is always the accumulator.
crc32_reg_reg :: proc(e: ^Emitter, dst, src: Reg, src_size: int) {
	peep_kill(e, dst)
	wide := src_size == 8
	if src_size == 2 {
		code_u8(&e.code, 0x66)
	}
	code_u8(&e.code, 0xF2)
	emit_rex_bits(e, wide, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	if src_size == 1 {
		code_u8(&e.code, 0x0F); code_u8(&e.code, 0x38); code_u8(&e.code, 0xF0); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	} else {
		code_u8(&e.code, 0x0F); code_u8(&e.code, 0x38); code_u8(&e.code, 0xF1); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	}
}

// bswap r64
bswap_r64 :: proc(e: ^Emitter, reg: Reg) {
	peep_kill(e, reg)
	emit_rex_bits(e, true, false, false, (u8(reg) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xC8 | (u8(reg) & 0x07))
}

// popcnt r64, r/m64
popcnt_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	// Legacy F3 prefix must precede REX, otherwise REX.W is ignored
	// and POPCNT operates on a 32-bit operand.
	code_u8(&e.code, 0xF3)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xB8); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

// sub rsp, rax
sub_rsp_rax :: proc(e: ^Emitter) {
	peep_kill(e, .RSP)
	// sub rsp, rax (REX.W 29 /r: r/m64=rsp, r64=rax)
	code_u8(&e.code, 0x48); code_u8(&e.code, 0x29); code_u8(&e.code, 0xC4)
}

// mov r64, rsp (register direct via 89 /r with rsp as source)
mov_r64_rsp :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x89); code_u8(&e.code, 0xC0 | ((u8(Reg.RSP) & 0x07) << 3) | (u8(dst) & 0x07))
}

// bsr r64, r/m64 (bit scan reverse)
bsr_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBD); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

// bsf r64, r/m64 (bit scan forward)
bsf_r64_r64 :: proc(e: ^Emitter, dst, src: Reg) {
	peep_kill(e, dst)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xBC); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}
minsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x5D, u8(dst), u8(src), false) }
maxsd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF2, 0x5F, u8(dst), u8(src), false) }
minss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x5D, u8(dst), u8(src), false) }
maxss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0xF3, 0x5F, u8(dst), u8(src), false) }

// ucomisd xmm1, xmm2: reg field is a, r/m is b.
ucomisd_xmm_xmm :: proc(e: ^Emitter, a, b: Xmm) { emit_sse_rr(e, 0x66, 0x2E, u8(a), u8(b), false) }

// ucomiss xmm1, xmm2: reg field is a, r/m is b.
ucomiss_xmm_xmm :: proc(e: ^Emitter, a, b: Xmm) { emit_sse_rr(e, 0x00, 0x2E, u8(a), u8(b), false) }

// cvtsi2sd xmm, r64: reg field is the XMM dst, r/m is the GPR src.
cvtsi2sd_xmm_r64 :: proc(e: ^Emitter, dst: Xmm, src: Reg) {
	emit_sse_rr(e, 0xF2, 0x2A, u8(dst), u8(src), true)
}

// cvtsi2ss xmm, r64: reg field is the XMM dst, r/m is the GPR src.
cvtsi2ss_xmm_r64 :: proc(e: ^Emitter, dst: Xmm, src: Reg) {
	emit_sse_rr(e, 0xF3, 0x2A, u8(dst), u8(src), true)
}

// cvtss2sd xmm, xmm: convert scalar single-precision to double-precision.
cvtss2sd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) {
	emit_sse_rr(e, 0xF3, 0x5A, u8(dst), u8(src), false)
}

// cvtsd2ss xmm, xmm: convert scalar double-precision to single-precision.
cvtsd2ss_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) {
	emit_sse_rr(e, 0xF2, 0x5A, u8(dst), u8(src), false)
}

// cvttsd2si r64, xmm: reg field is the GPR dst, r/m is the XMM src.
cvttsd2si_r64_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0xF2, 0x2C, u8(dst), u8(src), true)
}

// cvttss2si r64, xmm: reg field is the GPR dst, r/m is the XMM src.
cvttss2si_r64_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0xF3, 0x2C, u8(dst), u8(src), true)
}

// cvtsd2si r64, xmm: round-to-nearest-even float->int conversion.
cvtsd2si_r64_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0xF2, 0x2D, u8(dst), u8(src), true)
}

// cvtss2si r64, xmm: round-to-nearest-even float->int conversion.
cvtss2si_r64_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	emit_sse_rr(e, 0xF3, 0x2D, u8(dst), u8(src), true)
}

// VEX-encoded FMA (213 form, 0F38 map): dst = src1 * dst + src2.
// 3-byte VEX: pp=01 always for these opcodes; L=0 (scalar/128-bit).
emit_vex_fma213 :: proc(e: ^Emitter, dst, src1, src2: Xmm, opcode: u8, w1: bool) {
	r_inv: u8 = 0x80 if u8(dst) < 8 else 0
	b_inv: u8 = 0x20 if u8(src2) < 8 else 0
	byte2 := r_inv | 0x40 | b_inv | 0x02
	byte3 := (u8(0x80) if w1 else u8(0)) | (((~(u8(src1) & 0x0F)) & 0x0F) << 3) | 0x01
	code_u8(&e.code, 0xC4); code_u8(&e.code, byte2); code_u8(&e.code, byte3); code_u8(&e.code, opcode); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src2) & 0x07))
}

vfmadd213sd_xmm :: proc(e: ^Emitter, dst, src1, src2: Xmm) {
	emit_vex_fma213(e, dst, src1, src2, 0xA9, true)
}

vfmadd213ss_xmm :: proc(e: ^Emitter, dst, src1, src2: Xmm) {
	emit_vex_fma213(e, dst, src1, src2, 0xA9, false)
}

xorpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x57, u8(dst), u8(src), false) }
xorps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x00, 0x57, u8(dst), u8(src), false) }

// shl r64, cl
shl_r64_cl :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0xD3); code_u8(&e.code, 0xE0 | (u8(dst) & 0x07))
}

// sar r64, cl (arithmetic)
sar_r64_cl :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0xD3); code_u8(&e.code, 0xF8 | (u8(dst) & 0x07))
}

// shr r64, cl (logical)
shr_r64_cl :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, true, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0xD3); code_u8(&e.code, 0xE8 | (u8(dst) & 0x07))
}

// shl r32, cl
shl_r32_cl :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0xD3); code_u8(&e.code, 0xE0 | (u8(dst) & 0x07))
}

// shr r32, cl (logical)
shr_r32_cl :: proc(e: ^Emitter, dst: Reg) {
	peep_kill(e, dst)
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0xD3); code_u8(&e.code, 0xE8 | (u8(dst) & 0x07))
}

not_r64 :: proc(e: ^Emitter, reg: Reg) { emit_group3_b64(e, 2, reg) }

// and r64, imm32 (sign-extended by the 0x83/0x81 encoding via emit_alu_r64_imm32)
and_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 4, dst, imm)
}

// or r64, imm32
or_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 1, dst, imm)
}

// xor r64, imm32
xor_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 6, dst, imm)
}

// imul r64, r64, imm32 (69 /r id)
imul_r64_r64_imm32 :: proc(e: ^Emitter, dst, src: Reg, imm: u32) {
	peep_kill(e, dst)
	emit_rex(e, true, dst, src)
	code_u8(&e.code, 0x69); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
	emit_u32(e, imm)
}

// imul r64, [base + disp], imm32 (69 /r id with a memory source): the load of
// the multiplicand folds into the multiply.
imul_r64_m64_imm32 :: proc(e: ^Emitter, dst: Reg, base: Reg, disp: i32, imm: u32) {
	peep_kill(e, dst)
	emit_rex(e, true, dst, base)
	code_u8(&e.code, 0x69)
	emit_mem_modrm(e, dst, base, disp)
	emit_u32(e, imm)
}

@(private)
cmp_r64_imm32 :: proc(e: ^Emitter, dst: Reg, imm: u32) {
	emit_alu_r64_imm32(e, 7, dst, imm)
}

// cmp qword [base + disp], imm32 (opcode 81 /7).
cmp_m64_imm32 :: proc(e: ^Emitter, base: Reg, disp: i32, imm: u32) {
	emit_rex(e, true, .RDI, base) // reg field 7 (cmp)
	code_u8(&e.code, 0x81)
	emit_mem_modrm(e, .RDI, base, disp)
	emit_u32(e, imm)
}

// Group-1 ALU op with a memory destination: op [base + disp], imm at the width
// of `size` bytes (1, 2, 4 or 8; the 8-byte form uses the sign-extended imm32).
// `extension` is the group-1 opcode extension: 0 add, 1 or, 4 and, 5 sub,
// 6 xor. The read-modify-write changes the addressed slot, so the value cache
// entry for it is invalidated.
emit_alu_mem_imm :: proc(e: ^Emitter, extension: u8, base: Reg, disp: i32, imm: u32, size: int) {
	peep_mem_clobber(e, base, disp, size)
	b, _ := arena_rebase(e, base, disp)
	ext := Reg(extension)
	switch size {
	case 1:
		if (u8(b) & 0x08) != 0 {
			code_u8(&e.code, 0x41)
		}
		code_u8(&e.code, 0x80)
		emit_mem_modrm(e, ext, base, disp)
		code_u8(&e.code, u8(imm))
	case 2:
		code_u8(&e.code, 0x66)
		if (u8(b) & 0x08) != 0 {
			code_u8(&e.code, 0x41)
		}
		code_u8(&e.code, 0x81)
		emit_mem_modrm(e, ext, base, disp)
		code_u8(&e.code, u8(imm)); code_u8(&e.code, u8(imm >> 8))
	case 4:
		if (u8(b) & 0x08) != 0 {
			code_u8(&e.code, 0x41)
		}
		code_u8(&e.code, 0x81)
		emit_mem_modrm(e, ext, base, disp)
		emit_u32(e, imm)
	case 8:
		rex := u8(0x48)
		if (u8(b) & 0x08) != 0 {
			rex |= 0x01
		}
		code_u8(&e.code, rex)
		code_u8(&e.code, 0x81)
		emit_mem_modrm(e, ext, base, disp)
		emit_u32(e, imm)
	}
}

// Group-1 ALU op with a memory destination and a register source:
// op [base + disp], src at the width of `size` bytes. `extension` is the
// group-1 opcode extension: 0 add, 1 or, 4 and, 5 sub, 6 xor. The
// read-modify-write changes the addressed slot, so the value cache entry for
// it is invalidated.
emit_alu_mem_reg :: proc(e: ^Emitter, extension: u8, base: Reg, disp: i32, src: Reg, size: int) {
	peep_mem_clobber(e, base, disp, size)
	b, _ := arena_rebase(e, base, disp)
	ext := extension << 3
	switch size {
	case 1:
		// 8-bit r/m form: a REX prefix is needed for an extended register, or
		// to select spl/bpl/sil/dil over ah/ch/dh/bh.
		if (u8(b) & 0x08) != 0 || (u8(src) & 0x08) != 0 || (u8(src) & 0x07) >= 4 {
			rex := u8(0x40)
			if (u8(src) & 0x08) != 0 {
				rex |= 0x04
			}
			if (u8(b) & 0x08) != 0 {
				rex |= 0x01
			}
			append(&e.code, rex)
		}
		append(&e.code, 0x00 | ext)
		emit_mem_modrm(e, src, base, disp)
	case 2:
		append(&e.code, 0x66)
		emit_rex_bits(e, false, (u8(src) & 0x08) != 0, false, (u8(b) & 0x08) != 0)
		append(&e.code, 0x01 | ext)
		emit_mem_modrm(e, src, base, disp)
	case 4:
		emit_rex_bits(e, false, (u8(src) & 0x08) != 0, false, (u8(b) & 0x08) != 0)
		append(&e.code, 0x01 | ext)
		emit_mem_modrm(e, src, base, disp)
	case 8:
		rex := u8(0x48)
		if (u8(src) & 0x08) != 0 {
			rex |= 0x04
		}
		if (u8(b) & 0x08) != 0 {
			rex |= 0x01
		}
		append(&e.code, rex)
		append(&e.code, 0x01 | ext)
		emit_mem_modrm(e, src, base, disp)
	}
}

movups_xmm_m128 :: proc(e: ^Emitter, dst: Xmm, base: Reg, disp: i32) {
	emit_sse_mem(e, 0, 0x10, u8(dst), base, disp, false)
}

movups_m128_xmm :: proc(e: ^Emitter, base: Reg, disp: i32, src: Xmm) {
	peep_mem_clobber(e, base, disp, 16)
	emit_sse_mem(e, 0, 0x11, u8(src), base, disp, false)
}

// movups xmm, xmm (register form): a full 16-byte copy between XMM registers.
movups_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x10, u8(dst), u8(src), false) }

// movaps xmm, xmm: 16-byte copy (the register form has no alignment concern).
movaps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x28, u8(dst), u8(src), false) }

// psrldq xmm, imm8: shift the whole register right by imm bytes, in place.
psrldq_xmm_imm :: proc(e: ^Emitter, dst: Xmm, imm: u8) {
	code_u8(&e.code, 0x66)
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x73); code_u8(&e.code, 0xC0 | (3 << 3) | (u8(dst) & 0x07)); code_u8(&e.code, imm)
}

// pslldq xmm, imm8: shift the whole register left by imm bytes, in place.
pslldq_xmm_imm :: proc(e: ^Emitter, dst: Xmm, imm: u8) {
	code_u8(&e.code, 0x66)
	emit_rex_bits(e, false, false, false, (u8(dst) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x73); code_u8(&e.code, 0xC0 | (7 << 3) | (u8(dst) & 0x07)); code_u8(&e.code, imm)
}

addps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x58, u8(dst), u8(src), false) }

// Packed integer arithmetic (SSE2): the same operation on every lane.
paddb_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xFC, u8(dst), u8(src), false) }
paddw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xFD, u8(dst), u8(src), false) }
paddd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xFE, u8(dst), u8(src), false) }
paddq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xD4, u8(dst), u8(src), false) }
psubb_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF8, u8(dst), u8(src), false) }
psubw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF9, u8(dst), u8(src), false) }
psubd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xFA, u8(dst), u8(src), false) }
psubq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xFB, u8(dst), u8(src), false) }
pand_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xDB, u8(dst), u8(src), false) }

pcmpeqb_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x74, u8(dst), u8(src), false) }
pcmpeqw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x75, u8(dst), u8(src), false) }
pcmpeqd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x76, u8(dst), u8(src), false) }
pcmpgtb_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x64, u8(dst), u8(src), false) }
pcmpgtw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x65, u8(dst), u8(src), false) }
pcmpgtd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x66, u8(dst), u8(src), false) }
pandn_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xDF, u8(dst), u8(src), false) }
cmpps_xmm_xmm_imm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) {
	emit_sse_rr(e, 0, 0xC2, u8(dst), u8(src), false)
	code_u8(&e.code, imm)
}
cmppd_xmm_xmm_imm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) {
	emit_sse_rr(e, 0x66, 0xC2, u8(dst), u8(src), false)
	code_u8(&e.code, imm)
}
psllw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF1, u8(dst), u8(src), false) }
pslld_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF2, u8(dst), u8(src), false) }
psllq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xF3, u8(dst), u8(src), false) }
psrlw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xD1, u8(dst), u8(src), false) }
psrld_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xD2, u8(dst), u8(src), false) }
psrlq_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xD3, u8(dst), u8(src), false) }
psraw_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xE1, u8(dst), u8(src), false) }
psrad_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xE2, u8(dst), u8(src), false) }

// pmovmskb r32, xmm (SSE2): one bit per byte of the source's sign bits.
pmovmskb_r32_xmm :: proc(e: ^Emitter, dst: Reg, src: Xmm) {
	peep_kill(e, dst)
	code_u8(&e.code, 0x66)
	emit_rex_bits(e, false, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0xD7); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07))
}

// pshufd xmm, xmm/m128, imm8 (SSE2): dst[i] = src[(imm >> 2*i) & 3].
pshufd_xmm_xmm_imm :: proc(e: ^Emitter, dst, src: Xmm, imm: u8) {
	code_u8(&e.code, 0x66)
	emit_rex_bits(e, false, (u8(dst) & 0x08) != 0, false, (u8(src) & 0x08) != 0)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x70); code_u8(&e.code, 0xC0 | ((u8(dst) & 0x07) << 3) | (u8(src) & 0x07)); code_u8(&e.code, imm)
}
por_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xEB, u8(dst), u8(src), false) }
pxor_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0xEF, u8(dst), u8(src), false) }
subps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x5C, u8(dst), u8(src), false) }
mulps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x59, u8(dst), u8(src), false) }
divps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0, 0x5E, u8(dst), u8(src), false) }
addpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x58, u8(dst), u8(src), false) }
minpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x5D, u8(dst), u8(src), false) }
maxpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x5F, u8(dst), u8(src), false) }
minps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x00, 0x5D, u8(dst), u8(src), false) }
maxps_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x00, 0x5F, u8(dst), u8(src), false) }
subpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x5C, u8(dst), u8(src), false) }
mulpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x59, u8(dst), u8(src), false) }
divpd_xmm_xmm :: proc(e: ^Emitter, dst, src: Xmm) { emit_sse_rr(e, 0x66, 0x5E, u8(dst), u8(src), false) }

syscall :: proc(e: ^Emitter) {
	// The kernel returns in rax and may write any escaped memory (a read
	// into a buffer), so nothing may be assumed afterwards.
	peep_cache_clear(e)
	code_u8(&e.code, 0x0F); code_u8(&e.code, 0x05)
}
ret     :: proc(e: ^Emitter) {
	peep_cache_clear(e)
	code_u8(&e.code, 0xC3)
}
nop     :: proc(e: ^Emitter) { code_u8(&e.code, 0x90) }
ud2     :: proc(e: ^Emitter) { code_u8(&e.code, 0x0F); code_u8(&e.code, 0x0B) }

patch_u32 :: proc(e: ^Emitter, offset: int, value: u32) {
	assert(offset >= 0 && offset + 4 <= len(e.code))
	e.code[offset + 0] = u8(value)
	e.code[offset + 1] = u8(value >> 8)
	e.code[offset + 2] = u8(value >> 16)
	e.code[offset + 3] = u8(value >> 24)
}

patch_u64 :: proc(e: ^Emitter, offset: int, value: u64) {
	assert(offset >= 0 && offset + 8 <= len(e.code))
	for i in 0 ..< 8 {
		e.code[offset + i] = u8(value >> (8 * u32(i)))
	}
}
