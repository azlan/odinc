# Slot/offset-keyed structures in the x64 backends: audit

Status: audited 2026-12-23 on `audit/slot-keying`. One new unsoundness was
found and fixed in the direct backend (the locked atomics left the value cache
stale); every other structure is either byte-range based or guarded by a
verifier, as detailed below.

Motivation: `docs/value_cache_merge_soundness.md` fixed the direct backend's
value cache after a 16-byte aggregate copy at `rbp-288` invalidated only the
entry at `rbp-288`, leaving an 8-byte entry at `rbp-280` stale. The question
here is whether the same "exact slot/offset" assumption hides in another
structure that maps frame slots, stack offsets or code offsets.

## Method

1. Every structure in `src/backend/x64` keyed by a frame displacement, stack
   offset, code offset or span was listed and its *invalidation sites* read
   (not just its key type): what removes or updates an entry when memory,
   a register or the underlying bytes change.
2. The direct backend's value cache was additionally verified at runtime: a
   temporary instrumentation emitted `pushfq; cmp [rbp+slot], reg; jne
   trap; popfq` before every cache hit (load, load-fuse, store-fuse, movsxd),
   with the trapping site id in `r11`. The instrumentation was validated by
   re-introducing the historical exact-slot bug: the `text/regex` repro
   trapped as expected. It was then run over the full e2e suite (1543
   passing cases) and over the merged official suites for `text/regex` (72),
   `strings` (28), `slice` (18), `sort` (6) and `bytes` (16) with no trap
   (`core:mem` crashes identically under the reference compiler - a harness
   stack issue, not a backend one). The instrumentation was removed after the
   audit.
3. The SSA-side reuse structures were checked against their coloring rules
   and their verifiers, and the differential programs below were compared
   direct vs SSA vs the reference.

## Direct backend

| Structure | Key | Verdict | Evidence |
| --- | --- | --- | --- |
| Value cache `Peep_State.cache` / `Peep_Entry` | exact rbp disp | **UNSOUND, FIXED**: locked read-modify-write atomics (`lock xadd/xchg/cmpxchg [rcx]`) wrote memory through an unknown pointer and wrote a register, without touching the cache | `peep_ranges_overlap` invalidates by byte range and `peep_store` only updates an entry whose slot is the write's start; every store helper passes its width (`mov_m8/16/32/64`, `movsd/movss/movhps/movups`, `emit_alu_mem_imm`, `pop_m64`); `rep movs/stos` and `syscall`/`call`/`jmp`/`ret` clear it; the runtime verifier found no other stale hit in the e2e suite and the suites above |
| Locked atomics `emit_lock_xadd_rcx`, `emit_lock_xchg_mem_rcx`, `emit_lock_cmpxchg_mem_rcx` | - | **FIXED**: now call `peep_cache_clear` | e2e `value_cache_atomic_invalidates` (fails before the fix: `n` reads the old `x`, 10) + SSA twin; unit `test_value_cache_atomic_ops` |
| Norm chain `Peep_State.norm_*` | exact register pair | sound: every GPR writer kills it; the atomics above were the one gap and now clear it | `peep_norm_skip`/`peep_norm_record`, `peep_kill` |
| Single-entry mov chain `Peep_State.slot/reg/bits` | exact rbp disp | sound: fusion requires the *immediately preceding* instruction (`end == len(code)` anchor), so an overlapping write cannot sit between the two movs; a self-mov that drops the 64-bit claim drops the chain via `peep_after_reg_write` | `peep_chain_ok`, `peep_load_fuse`, `peep_store_fuse`, `peep_after_load`/`_store` |
| Label merge `Label.cache` / `Label.installed` | exact (slot, reg, bits) | sound: intersection requires exact equality on every incoming path; backward jumps reload missing entries from memory, which is authoritative while the per-path invariant holds | `record_label_cache`, `bind_label`, `restore_label_cache`, `label_cache_missing`; `docs/value_cache_merge_soundness.md` |
| Temp arena `arena_granules`, `arena_allocs`, `arena_pins` | 8-byte granule bitmap + byte ranges + byte levels | sound: first-fit is range based, release walks the allocation records, and a pinned level keeps the whole slot forever; the pin scan is `(start, end]` so a neighbour slot's pin is not consumed | `arena_alloc`, `arena_release_stmt`, `pin_temp`, `arena_pin_level` |
| Bounds temps `bounds_temps`, shared stubs `bounds_stubs` | fixed slots / labels | sound: the temps are pinned, rewritten before every failure branch, and each branch is a `jmp` (cache cleared) to out-of-line code | `ensure_bounds_temps`, `zero_bounds_location`, `emit_bounds_fail_*` |
| `multi_results` | `^checked.Expr` | sound: the buffer is pinned for the procedure's life and solely owned by that expression | `get_multi_call_buffer` |
| `simd_dst_hint` / `_size` / `_used` | frame offset | sound: statement-scoped and only used when the hint size equals the value size exactly; reset after the expression | `emit_simd_*`, `emit_assign_stmt` |
| `return_offsets` / multi-return buffer | slot layout | sound: `ir.multi_return_slot_offset` advances the cursor by the aligned, rounded size, so slots are disjoint by construction and shared with SSA | `return_slot_offset` |
| `local_offsets` | local index | sound: each local gets one unique slot, never reused | `emit_procedure` layout loop |
| `defer_ctx_offs` | defer index | sound: one pinned temp per defer, written at registration | `register_defer` |
| `memcmp_offsets` | class key -> code offset | sound: the key is the full class (`mode*256 + unit`); the helper is emitted once per key at a unique code offset (not a frame/slot map) | `ensure_memcmp_helper` |
| `ti_offsets`, `ti_base_offsets`, `map_info_offsets`, `map_cell_offsets`, `hasher_offsets`, `equal_offsets` | type ID -> data offset | sound: one data object per type, offsets are distinct object starts, never partially rewritten | `ti_alloc`, call sites |
| `rodata_strings` | string -> offset | sound: content-keyed interning of whole NUL-terminated blobs | module builder |
| Emit replay `Proc_Emit_Range`, fixup `Span`s, `rodata_by_off` | exact code/data spans | not a slot map: spans are `[start, end)` per procedure, re-validated by procedure content hashes and rebased by a per-procedure delta on replay; spans of folded procedures alias the representative wholesale | `emit_range`, `emit_module_replay`, `seed_helpers_in_range`, `span_bytes_equal`; store differential 53/53 suites |

## SSA backend

| Structure | Key | Verdict | Evidence |
| --- | --- | --- | --- |
| Spill slots `Ra_Slot` / `ra_color_slots` | slot request -> colored slot | sound: one heap per size class (8 or 16 bytes), reuse only when `colored.end <= request.start` (spans widened to whole blocks and loop-extended), and segments of one value never share a slot | `ra_slot_span`, `ra_color_slots`; `test_prov_accepts_disjoint_slot_reuse` / `test_prov_rejects_overlapping_slot_reuse` |
| Alloca sharing `Ra_Alloca_Item` / `ra_alloca_place` | alloca object -> color | sound: only confined address classes are offered for reuse, spans are extended to whole liveness blocks, a shared slot takes the max size and alignment, and every occupant uses the same base offset | `ra_alloca_plan`, `ra_alloca_place` |
| Unified frame pool `ra_frame_pack` | byte ranges | sound: a region is returned to the free list only when shareable and its span ended; `ra_frame_pack_verify` panics if two time-overlapping requests overlap in memory or an unshareable region is reused | `ra_frame_pack`, `ra_frame_pack_verify` |
| Saved registers `saved_disp`, `scratch_off` | fixed slots | sound: unique per function, never reused | `ra_layout_frame` |
| `Ext_Fact` peephole facts | physical register | sound: any instruction with a destination invalidates that register's fact, labels clear all, calls and atomics clear all | `ra_peephole_normalize`, `set_fact` |

## #soa

Column offsets come from the type table's static struct layout, not from a
backend cache: the direct backend computes a column address per access
(`emit_soa_column_view`, `emit_soa_col_addr`) and the Field shortcuts
explicitly reject `is_soa_column` chains (`local_field_disp`,
`local_ptr_field_disp`, `field_store_direct`), so a #soa column can never be
mistaken for a flat field offset. The `#soa` element size/column table is
keyed by type ID in sema, so two structs with the same name cannot share one
(the runtime `__soa_field_sizes` bug fixed earlier).

## Differential programs

`/var/tmp/slot` programs are scratch; the shapes are covered by the committed
e2e cases and the existing suite. The two audit programs:

- aggregate copies of 1/2/4/8/16-byte structs over cached 8-byte fields, a
  16-byte union member over an 8-byte cached scalar, and a struct field
  cached then overwritten by a 16-byte union copy: direct == SSA ==
  reference;
- partial-view writes (union members of 8/4/1 bytes over a cached 8-byte
  view, bit-field read-modify-write, constant-index byte writes inside a
  cached word, slice-header replacement, map mutation, `#soa` column reads
  around a whole-element copy): direct == SSA == reference.

## Findings

1. **Locked atomics left the value cache (and the norm chain) stale.**
   `emit_lock_xadd_rcx`, `emit_lock_xchg_mem_rcx` and
   `emit_lock_cmpxchg_mem_rcx` appended `lock ...` bytes by hand. The store
   goes through `[rcx]`, an unknown pointer that may target any escaped frame
   slot, and `src` (or `rax` for cmpxchg) receives the old memory value - so
   a cached `(slot, reg, bits)` entry claiming that register still held the
   slot's value became wrong. Repro: `n := i64(7); x := i64(10);
   sync.atomic_add(&x, n); n2 := n` printed `n2 == 10` under the direct
   backend (SSA and the reference print 7): at the lock, the cache had
   `{n, RAX}` from loading `n`, and xadd left the old `x` in RAX. Fixed by
   clearing the cache in the three helpers; covered by e2e
   `value_cache_atomic_invalidates` (direct + SSA) and the unit test
   `test_value_cache_atomic_ops`.
2. **The R15 exemption in `peep_store`/`peep_mem_clobber` was latent-unsound.**
   It assumed writes through the arena base cannot touch anything cached, but
   arena slots are exactly the ones cached under their rbp displacement. No
   R15-based store exists in the direct backend today, so nothing was
   miscompiled; the exemption is removed (RSP stays exempt: the outgoing
   argument area lies below the whole frame, which no frame slot occupies)
   and the unit test `test_value_cache_r15_store` checks it.
