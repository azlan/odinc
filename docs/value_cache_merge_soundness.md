# Direct backend value-cache merge: soundness bug (FIXED)

Status: FIXED 2026-12-22 on `fix/value-cache-merge`. Documented during the
stdlib re-audit against the fbea30ba6 oracle; the root cause was not the merge
itself but an aliasing hole in the block-scoped value cache that the merge made
long-lived.

## Symptom

The official `text/regex` suite passed 36/36 under the SSA backend and failed
31/36 under the direct emitter: every `regex.match` returned an empty match at
0,0. Minimal program:

```odin
import "core:text/regex"
main :: proc() {
	re, _ := regex.create("a")
	m, _ := regex.match(re, "a")
	// direct: groups=[""] pos=[[0,0]]; expected groups=["a"] pos=[[0,1]]
}
```

## Bisect

First bad commit: `e657e909` "x64 direct: merge the value cache across forward
branches" (2026-12-22). The parent commit is good. The regression is in
`src/backend/x64/module_emit.odin` (`Label.cache`, `record_label_cache`,
`bind_label`, `restore_label_cache`, `emit_jmp`, `emit_jcc`).

## Experiments (all with the text/regex repro)

1. Restore the pre-commit behavior at `bind_label` (always clear the cache):
   regex passes.
2. Keep the merge, disable `restore_label_cache` (the backward-jump repair):
   still fails -> the repair is not the cause.
3. Keep the merge, clear instead of installing the incoming-jump intersection
   when the fall-through is unreachable (`flow_unreachable`): regex passes.

So the unsound state is the one installed at a label reached only by jumps:
`l.cache` (the intersection over recorded predecessor states) contains an
entry that is not valid on some predecessor. Since disabling the repair does
not fix it, the entry was already stale in the recorded per-path cache at the
jump: before the merge every such stale entry died at the next label bind, and
the merge gave it a live range across branches.

## Root cause

The value cache is keyed by the exact rbp-relative displacement of an access,
but frame slots are not disjoint: a 16-byte aggregate copy at `rbp-288` covers
the bytes of an 8-byte field entry at `rbp-280`. `peep_store` and
`peep_mem_clobber` only updated/invalidated the entry whose slot was exactly
the written displacement, so a wider (or partially overlapping) store left an
overlapping entry behind that no longer described memory.

Found by building the compiler with a runtime verification (emit
`cmp reg, [rbp+slot]` before every cache hit, report the site index and trap on
mismatch): the first trap was in `text/regex` `map_all_classes`, a 16-byte
union copy (`movups [rbp-288], xmm15`) over a cached 8-byte entry at `rbp-280`.
The stale entry was then installed at a jump-only label by the merge and used.

The merge itself only intersects the states of the incoming paths (entries
must agree exactly on slot, register and width), and a backward jump reloads
missing entries from their slots, so it is sound as long as every per-path
state is sound.

## Invariant

> A cache entry `(slot, reg, bits)` is valid only while no write has touched
> any byte of `[slot, slot + bits/8)`: a write to an overlapping range (not
> just the exact slot) must invalidate it, and an entry may only be updated
> when the write starts at its own slot.

## Fix

`src/backend/x64/encoder.odin`: `peep_ranges_overlap` compares byte ranges;
`peep_store` updates an exact-slot entry and invalidates every other
overlapping entry; `peep_mem_clobber` takes the write's width and invalidates
every overlapping entry (call sites pass 1/2/4/8/16 bytes or the ALU
operand's size). `pop_m64` goes through it with width 8.

The conservative direction is preserved: overlap with a different slot always
drops the entry (the stored value's bits are a shifted part of the entry's
claim, so it cannot be re-expressed), while the common exact-slot case keeps
its optimization.

A follow-up commit closes two independent maintenance holes found in the same
audit: `xchg_r64_r64` killed neither operand, and `syscall` neither killed
`rax` nor dropped memory entries (the kernel may write any escaped slot).

Regression coverage: `test_value_cache_overlapping_store` in
`src/backend/x64/encoder_test.odin` (the invariant as exact-bytes/ hit-count
assertions) and the e2e case `value_cache_overlapping_aggregate_store` (the
minimal regex program above, self-checking).
