# Direct backend value-cache merge: open soundness bug

Status: OPEN, documented 2026-12-22 during the stdlib re-audit against the
fbea30ba6 oracle. Not fixed here: the merge is a register-allocation dataflow
optimization and a wrong repair would hide worse miscompiles.

## Symptom

The official `text/regex` suite passes 36/36 under the SSA backend and fails
31/36 under the direct emitter: every `regex.match` returns an empty match at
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
not fix it, the entry must already be stale in the recorded per-path cache at
the jump - i.e. some emitted instruction clobbers a register or writes an
aliased frame slot without the matching `peep_kill` / `peep_slot_invalidate`,
and before the merge every such stale entry died at the next label bind. The
merge gives stale entries a live range across branches.

## Suggested next step

Find the missing kill on the regex compile path: build at `e657e909` with the
cache merge kept but with an assertion that every entry still names the value
its slot holds (compare against a forced reload), and run the regex repro.
Alternatively make the merge conditional on a proof that the entry was created
after the last write to its slot on every path (e.g. a per-entry generation
number in `Peep_Entry`, merged by equality like the other fields).
