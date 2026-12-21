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
