# Parallel procedure-body checking: audit, design, and remaining blockers

Date: 2026-12-21. Branch `perf/parallel-bodies` (rebased onto main `47c8eb3`).
Implementation: `src/sema/parallel.odin` + hooks in `check_impl`
(`src/sema/sema.odin`), per-thread checker globals, extracted
`check_apd_body`. Escape hatch: `ODINC_NO_PARALLEL_CHECK=1` reproduces
serial behavior bit-for-bit. Debug: `ODINC_DEBUG_PAR_CHECK=1`,
`ODINC_DEBUG_PAR_MIN_JOBS=N` (forces engagement in tests),
`ODINC_PAR_CHECK_WORKERS=0..7`.

## Audit: where body-check time actually is

A snapshot probe around every serial body (table-length census before/after
each queued body) on three workloads:

| workload | queued bodies | pure (no shared-table growth) | pure time | impure time |
|---|---:|---:|---:|---:|
| bst check | 11 | 10 | 0.3 ms | 0.2 ms |
| core:slice merged check | 32 | 13 | 0.6 ms | ~1950 ms |
| odinc self-check | 3549 | 3211 | 337 ms | 434 ms |

The slice suite's time is concentrated in a handful of test bodies that
trigger thousands of generic instantiations inline (one body creates 6572
procedures). Instantiation bodies are checked *recursively inside the
caller's* `check_stmt` (`instantiate_generic`, `src/sema/sema.odin:14277`,
body loop at `:14768`), not from the reach queue (`:49727`). Queue-body
parallelism therefore cannot move slice/bst wall time; it targets large
non-generic programs (self-host-scale checks).

Shared mutable state a body check can touch (classified during the audit):

- **Must stay serial or cloned:** `types.Table` interning (append-only
  arrays + ~25 maps), substitution stacks (`src/types/types.odin:226-232`,
  push/pop is per-check-context but stored in the shared table),
  `scoped_expr_values` (`src/types/types.odin:293`, written by scoped type
  resolution), `program.procs`/`globals` appends, `instantiations` appends,
  constant-entry resolution (`resolve_const`, `src/sema/sema.odin:9785` —
  first-touch order defines diagnostics), nested-type alias registration by
  plain name (`tt.aliases[...]`, `src/sema/sema.odin:14658/14685/14701`),
  `@static` locals (`register_static_local`, `:22155`, writes the global
  `parent_statics_registry` at `:23755`), lazy index builds
  (`template_scan`, `ast_nested`, template index, `nested_pkgs`),
  `Checker.iter_counter` (synthetic for-iter local names reach session
  hashes).
- **Read-only during bodies (after pre-builds):** proc signatures/locals
  prefixes, `proc_groups`, group name indexes, `when_group_index`,
  nested-type decl lists, `ast_of_proc`, AST bodies of the checked proc.
- **Made per-thread:** `active_const_env`, `check_const_env`,
  `active_ast_file`, `const_memo`, `const_eval_depth`, enum-info caches,
  `when_trial_state` (`@thread_local`), plus a new `const_state_epoch`
  counter bumped at every `Const_Entry.state` write site.

## Design (implemented)

Speculative parallel check of provably independent queued bodies:

1. Static AST scan rejects order-sensitive bodies: nested type/proc
   declarations, references to nested-declared names (collected from all
   bodies), `@static`/`thread_local`/`rodata` locals, `#load`, `#run`
   (`Hash_Directive`), for-iter loops, nested procs (parent statics are
   registered in shared state during the parent's serial check), generic
   template calls and generic type arguments, unresolved constant entries,
   asm and lazy bodies.
2. Each worker clones the full checker state (types table with deep-copied
   struct/proc/union payloads, program with deep-copied global inits/bytes,
   constant environment, enums, templates, instantiations, deferred sigs)
   and checks bodies against the clone with the exact serial per-body
   sequence (`check_apd_body` plus override/int-subst save-resize and the
   missing-return diagnostic).
3. A result is accepted only if the clone census (all table lengths +
   `const_state_epoch`) is unchanged afterwards and the body emitted no
   diagnostics. Workers hand off the checked procedure, diagnostics and
   reach discoveries; the serial loop merges them at the body's exact
   queue position. Anything else is re-checked serially at its position.
   Worker arenas are spliced into a deferred-free list reclaimed at the
   next parallel phase (session-mode checks stay serial: session programs
   outlive the check).

Determinism evidence (forced engagement via `ODINC_DEBUG_PAR_MIN_JOBS=48`):
10/10 bst builds, 3/3 slice-merged builds, a large stdlib-heavy build, and
a self-built odinc (30 MB) are byte-identical to the serial baseline;
`ODINC_NO_PARALLEL_CHECK=1` output is likewise identical.

### Economics and gates

Pure bodies are small (self-host: 811 accepted bodies ≈ 50 ms serial
total). Fixed costs (classification walks, per-worker clones, pool sync)
only pay off at very large scale, so engagement is gated: an
`ast_needed` pre-gate (≥ 8192 bodies, zero-cost below it — all measured
workloads stay serial with baseline instruction counts) and a
≥ 2048-candidate post-gate. Forced-engagement measurements (self-host
check, speed builds): +2.3% instructions at 1 worker / +3.3% at 7 after
fixing two per-task index rebuild traps (persistent per-worker
`template_scan`/`ast_nested` states and normalized `template_index`/
`nested_pkg_ready` watermarks in the copied template Checker), wall
parity (≈ +5% under load) — the serial pure-body work is simply too
small there. A build-mode stdlib program measured worse (+29%
instructions) because `ast_needed` over-approximates popped bodies
(510 accepted, 170 popped), wasting speculative checks.

## Remaining blocker: parallel instantiation checking

This is where the time is (slice: ~1950 ms of ~2100 ms), and it is **not**
implemented. Precise blockers:

- `instantiate_generic` (`src/sema/sema.odin:14277`) appends the new
  procedure (`:14600`) and instantiation record (`:14608`) and checks the
  body inline (`:14768`), depth-first. Proc indices, type ids interned
  during the body, constant first-touch order and diagnostic order are all
  defined by this DFS encounter order; speculatively checking
  instantiation bodies in parallel assigns them in scheduling order.
- The types table is one shared mutable interning table; substitution
  stacks (`src/types/types.odin:226-232`) and `scoped_expr_values`
  (`src/types/types.odin:293`) are per-check-context state stored in it,
  so even locking interning would corrupt substitution contexts.
- Nested type declarations encountered during instantiation register by
  plain name in `tt.aliases` (`src/sema/sema.odin:14658/14685/14701`) —
  visibility depends on serial check order.

What would have to change: defer instantiation bodies into the reach
queue (oracle-style) *and* make creation order deterministic — either
per-thread registries with a structural merge that assigns proc indices
and type ids in serial DFS order (requires remapping type ids and callee
indices in every checked tree, global, and const value on merge), or move
the substitution stacks and scoped-expression values into `Checker` and
lock interning while accepting a type-id permutation that is normalized
back before returning (requires a complete type-id occurrence audit
including `src/types` internals and session serialization). Both are
multi-week refactors with miscompile risk; the pure-body subset above is
the largest provably-safe separable piece in the current architecture.

## Second pass: parallel instantiation checking audit (negative result)

Date: 2026-12-21. Tree: main `12726df`, branch `perf/parallel-instantiations`.
No compiler source changes were kept; this pass measures the blocker list above
and the "safe subset" (pure instantiation bodies) and concludes that neither a
full instantiation-body parallelization nor the safe subset is economical in
the current architecture.

Baseline (unmodified `-o:speed` binary from main, `ODINC_NO_CACHE=1`,
`ODIN_ROOT=/home/server/code/Odin`, load ~0.6-1.1 on 8 cores, `perf stat
instructions:u`):

| workload | wall | instructions |
|---|---:|---:|
| core:slice merged `check` | 1923 ms (bodies 1802 ms) | 6.739 B |
| bst `check` | 104.5 ms (bodies 0.5 ms) | 455.3 M |
| odinc self-check (`cmd/odinc/main.odin`) | 989 ms (bodies 601 ms) | 3.360 B |

### Instantiation census (temporary probe, removed)

A temporary probe around `instantiate_generic` recorded call/miss counts,
timestamps per frame with child-time subtraction, and a `Par_Snap`-style table
census at header completion and after body checking restored its own state.

core:slice merged check:

- **56,749 cache hits, 12,623 created instantiations.** The DFS reaches depth
  15 (depth-0 roots: 81; depth 1: 85; ... depth 10: 1561; depth 13: 1466;
  depth 15: 91). Almost every internal node has children: 6,095 leaves and
  6,528 internal nodes (child-count histogram: 0→477 ms exclusive, 1→525 ms,
  2→295 ms, 3→96 ms, 4→153 ms, 5→69 ms, 6-7→20 ms).
- **Inclusive time in `instantiate_generic` ≈ 1.59-1.65 s of the 1.81 s body
  phase** (~86% of check wall). Signature/pre-body work is ~0.36 s; body
  checking itself is ~1.19 s exclusive of child instantiations.
- The 81 depth-0 roots come from 44 distinct templates/procs and are very
  unbalanced: `check_sorts` ×10 = 964.5 ms inclusive, `__odinc_nested_28_check`
  ×11 = 391.5 ms, `sort_items` = 80.7 ms, `..._floats` = 73.8 ms, the rest
  ≤28 ms each. The work is a single deep DFS cascade rooted in test-helper
  generic procedures, not many independent queue bodies.
- Tables during the body phase: `types.infos` 1833→3561 (+1728 type IDs),
  `structs` 441→498, `proc_types` 44→1157, `program.procs` 1932→14555
  (+12,623), `instantiations` 0→12623, `const_state_epoch` 248→15311 (+15,063
  const-state writes), `nested_overrides` pushed in 1,852 bodies.
- **Safe subset measurement (pure instantiation bodies: no table growth, no
  diagnostics, restored state): 6,010 / 12,623 bodies (47.6%) but only
  ~318-324 ms of body-check time ≈ 20% of instantiation time (17.6% of the
  body phase, 16.5% of check wall).** Subtracting child deltas and reversible
  restores, 9,997 nodes have zero own-body census growth (633 ms own-body
  time), but 4,072 of those are internal nodes whose own work merely sequences
  new child instantiations (423 ms); the 2,621 nonzero nodes own 570 ms of body
  work (923 intern types, 1,629 resolve/replay consts, 1,852 push
  `nested_overrides`). Only 5,925 leaves are net-zero without children.
- Self-check: 5,660 hits / 1,346 misses, 162 ms inclusive instantiation time of
  692 ms bodies (~23%); 988 net-zero bodies (56 ms) / 353 nonzero (63 ms); top
  root `sort_by_runtime` ×12 = 123 ms. bst creates zero instantiations.

### Determinism constraints verified experimentally

- **Procedure order matters to emitted bytes.** Swapping the declaration order
  of two `@(no_inline)` procedures in a small program changes the binary
  (sha256 differs); `program.procs` indices drive text emission order.
- **Type IDs matter to emitted bytes.** Pre-interning one unused pointer type
  before checking changes bytes of a small program's binary; pre-interning an
  unused distinct type changes its size. Type-ID assignment order cannot be
  permuted without remapping.
- **Reach-queue order matters.** Draining `reach.queue` FIFO instead of LIFO
  changes the core:slice build sha256 (`a8a3d0de…` vs `9602459a…`); the
  unmodified build of the same instrumented binary matches the baseline sha256,
  so the difference is the reach order alone.
- Instantiation mangled-name serial suffixes are *not* emitted: adding 100,000
  to the `$serial` suffix leaves a small program's binary identical. The
  blocker is proc/type slot and const/reach ordering, not the spelling.

### Economics of the safe subset

- Even perfect parallel checking of all pure instantiation bodies saves at most
  ~320 ms of wall (floor ~1.6 s, far from the <1 s target), because the
  remaining 80% is in internal nodes that create child instantiations/types/const
  state in serial DFS order and the ~0.36 s header/signature work must stay
  synchronous.
- The existing clone machinery is already too expensive in instructions for the
  +2% budget: forced engagement on self-check (5,977-proc state) gives serial
  988.6 ms / 3.360 B instr, 1 worker 1101 ms / 3.436 B (+2.26%), 7 workers
  1054 ms / 3.470 B (+3.27%, clone+classify ~5.7 M instr per extra worker,
  pool 40.5 ms) with worse wall than serial. Forcing it on core:slice queues
  only 7 candidates: 6 accepted pure, 1 huge impure body fell back after clone
  checking, pool 390 ms, total 2.314 s and 8.16 B instructions (+21%), because
  speculative clone work on an impure body is thrown away and re-checked
  serially.
- The static candidate scan cannot recover the pure bodies: pure leaf templates
  call other generic templates that are cache hits in serial (e.g.
  `hodgepodge_parity_swap_seven` calls `hodgepodge_order_pair`,
  `hodgepodge_greater`, `hodgepodge_swap_if`); `par_scan_expr` rejects any call
  matching a template name. Only clone-census admission can distinguish hits,
  which requires the clone snapshot to already contain types/procs created
  earlier in the body phase (e.g. `[]E` interned by header resolution), so a
  pre-body frozen clone rejects them and refreshing snapshots per batch
  re-pays the clone cost measured above.
- Deferring pure bodies asynchronously also reorders their `reach_collect_stmts`
  additions and `const_state_epoch` interactions, both of which are observable
  (reach order changes the binary, above).

### Conclusion

The full design still requires a deterministic per-thread registry merge and a
complete type-ID/proc-index/global-index remap of checked trees, type table
entries, const values and program tables (the multi-week refactor noted above).
The provably-safe subset covers only ~20% of slice instantiation time and its
clone admission exceeds the instruction budget and cannot preserve the existing
non-generic parallel-body cost model. Recorded as a documented negative result;
the branch carries only this audit note.
