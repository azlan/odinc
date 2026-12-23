# Encoder peephole invariants

The direct x64 emitter's peephole optimizer (`src/backend/x64/encoder.odin`)
removes instructions it has already emitted, so its bookkeeping records are
offsets into a buffer that can shrink. Two wild-write miscompiles came from
stale offsets in this code (docs/abi_round.md, docs/binary_size.md M8.241);
this note states the invariants that rule the class out, how they are
enforced, and what the audit that produced them found.

## Records

Every peephole record that carries an offset, and its span:

| record                         | fields                    | span means                                    |
|--------------------------------|---------------------------|-----------------------------------------------|
| fusion chain                   | `end`                     | end of the last tracked load/store/reg move    |
| address fold                   | `addr_start`, `addr_end`  | the `lea` the next load may fold away          |
| bool materialization           | `bool_start`, `bool_end`  | the `setcc` + `movzx` a branch may drop        |
| dead-write chain               | `dead_start`, `dead_end`  | the flag-neutral write the next one may kill   |

Each record is *anchored on its end*: it is only trusted when the end equals
the current code length (or the start of the instruction being emitted), so a
record that no longer ends at the current position is inert. The value cache
(`cache`) and the address-hold cache (`addr_hold`) carry no offsets.

## Invariants

- **I1 - well-formed span**: for every valid record, `0 <= start <= end`.
- **I2 - in range**: for every valid record, `end <= len(e.code)`.
- **I3 - anchored**: a record is consumed only when `end` equals the position
  it is compared against (`peep_chain_ok`, `addr_end == len`, `bool_end ==
  len`, `dead_end == start`).
- **I4 - removals never grow**: a peephole removal resizes to the start of an
  instruction it just emitted, so its target is `<= len(e.code)`; a resize
  that grows zero-extends and splices zero bytes into the instruction stream.
- **I5 - removals invalidate what they cut**: after a removal to `n`, every
  record with `end > n` is invalid. Keeping one lets a later emission that
  regrows the buffer to `end` revive it over unrelated bytes.
- **I6 - joins forget straight-line register facts**: at a label bind, facts
  that hold only because of the fall-through path (fusion chain, address fold,
  bool, dead, address holds, canonicalization record) are dropped or merged
  with the incoming states. The value cache is intersected; the others are
  cleared.
- **I7 - returned offsets are used**: a helper that returns an offset into
  the buffer (a start after a removal, a displacement to patch) must be
  consumed by its caller.

## Enforcement

- `peep_resize` is the only way the peephole removes bytes. It asserts I4,
  invalidates records per I5 and (under `ODINC_DEBUG_PEEP`) runs
  `peep_verify`.
- `peep_problem` checks I1/I2 for every live record (and the cache length);
  `peep_verify` panics with the helper name when it reports a violation. It is
  called after every record update and every removal when `e.dbg_peep` is set
  (`ODINC_DEBUG_PEEP=1`).
- All assignments to the offset fields go through the four record helpers, so
  the checks cover every mutation (verified by grep: no other `peep.<field> =`
  writes exist outside the helpers and the label/consumption sites).
- `peep_invariants_test.odin` fuzzes random instruction sequences over the
  peephole-relevant emitters (4 seeds x 4000 instructions, deterministic LCG)
  and checks `peep_problem` after every instruction with `dbg_peep` on; it
  also pins each finding below as a regression.
- `tools/codegen_fuzz.py` compares direct vs SSA vs the oracle on generated
  programs; the campaign below ran with `ODINC_DEBUG_PEEP=1` so every direct
  compilation also exercised the invariant checks.

## Findings

1. **Dead-write record revived after an address fold** (fixed). The address
   fold truncates the `lea` away but only invalidated the address record; the
   dead-write record for the same `lea` stayed valid with `dead_end > len`.
   Four 1-byte instructions later the buffer was back at `dead_end`, and the
   next pure write removed those four instructions instead of the dead `lea`
   (in the regression: four pushes, which corrupt rsp). Regression
   `test_peep_dead_record_not_revived_after_fold`.
2. **Address-hold cache kept across a label join** (fixed). `addr_hold[r]`
   says `r` holds `[rbp + disp]`, a straight-line fact, but `bind_label`'s
   merge path kept the fall-through entries for the code after the label. A
   branch into the label that never ran the `lea` then got a register move
   from a register it never set. Regression
   `test_addr_hold_not_kept_across_label`; `bind_label` now clears the holds.
3. **Canonicalization record kept across a label join** (fixed). Same shape:
   `norm_valid` says the register already holds the canonicalized value, and
   the merge path kept it from the fall-through, so a repeated `movzx` was
   skipped on a path that never ran the first one. Regression
   `test_norm_not_kept_across_label`; `bind_label` now clears it.

The two already-fixed call-site bugs (all 11 `peep_dead_before` callers use
the returned start) were re-audited: no remaining caller discards it, and no
other helper's returned offset is discarded.

## Validation

- `odin test src/backend/x64`: 156 tests, all pass (the random-sequence test
  and the three regressions above are part of it). `src/sema` 64/64 and
  `src/ir` 54/54 pass.
- `ODINC_DEBUG_PEEP=1` over a full self-build of the compiler (the whole
  source compiled with the checks on) reported no invariant violation.
- Differential campaign: `tools/codegen_fuzz.py --seeds 1,2,3,4 --count 550`
  with peephole-heavy block kinds (int, bool, struct, ptr, control, array,
  structslice, nested, multiret, conv, inline), 2200 programs each compiled
  direct, SSA and by the oracle, with `ODINC_DEBUG_PEEP=1` exported for the
  odinc compilations. No miscompile: six programs hit the fuzzer's 180 s
  compile timeout while the machine was loaded by concurrent suites, and
  every one of them builds and matches the oracle when rerun on an idle
  machine (the slowest takes 1.3 s).
- Full `tests/e2e.sh`: 1594 ok, 0 failed except the load-flaky
  `check_bst_under_150ms` timing gate (353 ms during the campaign; best of 5
  on the same box: 118 ms). That gate measures `odinc check`, a
  frontend-only path that never runs the peephole, so it cannot be affected
  by this change.
- OLS test suite under the direct backend: 1113/1115. The two hover
  failures (`ast_hover_proc_{no_,}type_assert_directive`) are identical with
  the pre-change compiler: the checkout's OLS source has a non-exhaustive
  switch over the newer `ast.Proc_Tag` (`Type_Assert`, `No_Type_Assert`)
  that the official compiler rejects outright, so it predates this work.

