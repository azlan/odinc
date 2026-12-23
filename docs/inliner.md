# Checked-tree inliner

`src/sema/inline.odin` runs once at the end of a full semantic check, after
every reachable procedure body exists. It honors `#force_inline`,
`#force_no_inline`, and automatically inlines tiny single-expression
procedures. It is skipped for session (incremental) checks; see below.

## What is inlined

Two shapes, both at the checked-tree level:

1. **Expression inlining** - the call is replaced by the callee's return
   expression when the callee's whole body is a single `return expr`.
   - every argument must be side-effect free (literals, locals, globals,
     fields, indexes, derefs, address-of, unary/binary/conversion/len/cap,
     ternary of pure operands, ...), so substituting it for a parameter is
     observationally identical to evaluating it once at the call: a pure
     expression may be duplicated or dropped;
   - every argument's checked type must already equal the parameter type;
   - `#force_inline` callees are considered up to `INLINE_FORCE_MAX_NODES`
     (200) expression nodes; all other callees only up to
     `INLINE_AUTO_MAX_NODES` (12).

2. **Statement splicing** - only for explicit `#force_inline`. When the call
   is the whole RHS of an `Expr`, `Init_Local`, or `Assign` (`.Set`, lhs local
   or global) statement, the callee body is copied into the caller:
   - every callee local gets a fresh caller local; parameters are initialized
     from the arguments in declaration order (arguments evaluate exactly
     once, preserving side-effect order);
   - `return` becomes an assignment to a result temporary followed by a
     labeled `break` out of a wrapping block (the label contains `$`, which
     cannot appear in a user identifier).
   - a `#force_inline` caller is a template, not a final body: its own
     out-of-line copy (emitted for calls the inliner did not splice and for
     address-taking) does not splice further force-inline callees
     (`Inline_State.no_stmt_splice`). The callees are still spliced where
     the template expands into ordinary code. This keeps e.g. the three
     `_ftoa_fast` copies from each carrying every inlined `strconv` helper:
     hello's `_ftoa_fast` copies dropped from 21236/20758/20747 to
     7680/7662/7654 bytes, its text from 698655 to 665600, and OLS
     (speed build) by 425984 bytes.

## What is never inlined

- `#force_no_inline` callees (always wins), foreign procedures, asm bodies,
  stubs, builtin wrappers, and compiler-intrinsic stubs (`__builtin$...`,
  `c_va_*`): their bodies are placeholders only the backend knows how to
  emit, and C varargs intrinsics depend on the frame owning the `#c_vararg`
  parameter.
- Variadic callees, `#optional_ok` callees, `init`/`fini`/deferred
  procedures, `never`-returning procedures, multi-return callees.
- Named-result procedures for statement splicing (the return local is live
  across the body); a bare `return` of a named result is also rejected by
  expression inlining because it references a local above the parameters.
- Bodies using `defer`, `or_return`/`or_break`/`or_continue`, or-actions,
  labels (or labeled break/continue), reference/static/SOA-view locals,
  context locals, or frame-dependent expressions (`alloca`, frame temps,
  `#reserve_soa`).
- Calls whose callee is the procedure being checked (no recursive
  self-inlining). Replacement trees are never re-walked, so mutual recursion
  expands at most one level.
- Calls whose result is used in a multi-value context, or whose arguments
  are not pure (shape 1) / not a statement RHS (shape 2).

## Incremental checks

Inlining is disabled when a `Session` is passed to the checker. The
incremental daemon rechecks individual procedure bodies and replays cached
emission; a caller that had inlined an edited callee would keep a stale copy.
Enabling it there requires recording per-procedure inline dependencies in the
session and widening the recheck set transitively (and falling back to a full
rebuild when an inliner is a generic instantiation).

This applies to every cache-enabled build, not only to resumed sessions: the
driver always calls `check_with_session` when the disk cache is on
(`cache_on` in `compile_and_link`), so even a cold build with an EMPTY cache
directory skips the pass. A cache-enabled build and an `ODINC_NO_CACHE=1`
build of the same source therefore differ by inlining alone. Each
configuration is deterministic, but they are not byte-identical:

| program | `ODINC_NO_CACHE=1` | cache enabled (empty dir) |
|---|---|---|
| `hello` | `d9ecaaba...` 421776 bytes, text 0x56000 | `51b1b154...` 417680 bytes, text 0x55000 |
| `bst.odin -no-bounds-check` | `1413ac0e...` 438288 bytes, text 0x5a000 | `359bf87a...` 430096 bytes, text 0x58000 |
| OLS (`build src/ -collection:src=src -no-bounds-check`) | `aafed9c0...` 5.3 MB, text 0x503000 | `8a294060...` 5.1 MB, text 0x4c5000 |

(The OLS hashes were taken with `-define:VERSION=audittest`; sizes and text
segment sizes are what matter.) Plain `bst.odin` without `-no-bounds-check`
comes out identical in both configurations, because the inliner then finds
nothing to do - whether the binaries differ depends on the program having
inlinable calls at all.

Ablating the individual `ODINC_CACHE` features changes nothing (all,
all,-iface, all,-build_iface, all,-emit_replay, all,-pkg_emit,
all,-session_persist, all,-link_cache and none all produce the cached
binary); only `ODINC_NO_CACHE=1` (or `-no-cache`) selects the non-session
check. This is a miss-path configuration difference, not a cache bug: the
cache-hit invariant (a hit never changes output) holds - a second build into
the same cache directory reproduces the miss binary exactly, on OLS as well.
Removing the skip on the session path makes the cached build byte-identical
to the no-cache build (verified on hello and OLS), which pins the whole
difference to this pass. `-show-timings` prints `inline pass skipped
(session)` when it happens.

## Measurements

Instruction counts from `perf stat` on this machine (load-independent; wall
times are load-flaky on a shared box):

| workload | before | after | delta |
|---|---|---|---|
| `odinc check tests/src/bst.odin` (odinc built by official Odin) | 1,483.6 M | 1,484.9 M | +0.08% |
| `odinc check` of the official core:slice test (17 s class) | 73.21 G | 74.24 G | +1.4% |
| self-hosted compiler checking bst | 4,876.5 M | 4,741.7 M | -2.8% |
| self-hosted compiler building odinc | 35.22 G | 35.01 G | -0.6% |
| compiled bst binary | 1,409,001 | 1,403,801 | -0.37% |

The pass costs about 1% of a check (the walk over the checked tree plus body
copies); the compiler built with inlining runs measurably faster, which is the
point: odinc's own hot helpers (`peek`, `advance`, slice/math helpers) stop
being real calls in self-hosted builds.

## Hoisting experiment (implemented, measured, reverted)

Hoisting parameter initializers to the enclosing statement was implemented so
calls in conditions, short-circuit left operands and arguments could inline
too: when the call is evaluated unconditionally and everything evaluated
before it in the statement is side-effect free, the inlined body is emitted
before the statement and the call is replaced by its result temporary.
Conditional operands (`&&`/`||` right sides, ternary branches, `or_else`
right), repeated contexts (`for` condition/post, switch case values) and
statements with an init scope were excluded.

Measured with `perf stat -e instructions:u` against main (which already has
the previous inliner):

| workload | before | after | delta |
|---|---|---|---|
| `odinc check bst.odin` | 1,317.95 M | 1,318.14 M | +0.01% |
| core:slice check | 74.41 G | 74.98 G | +0.77% |
| self-hosted compiler checking bst | 4,541.1 M | 4,545.4 M | +0.09% |
| self-hosted compiler checking odinc | 27.623 G | 27.809 G | +0.67% |
| self-hosted compiler building odinc | 35.308 G | 35.316 G | +0.02% |

Check cost goes up and the self-host numbers do not improve, so the slice was
reverted. The reason is that each hoist adds a temporary, a parameter
initializer and an extra copy at the use site, while the replaced call is
cheap; the -2.8% self-host win of the original inliner came from tiny
single-expression helpers, which are already covered. `inline_eval_order` in
`tests/e2e.sh` stays as a semantics regression (it must hold with or without
hoisting).

## What further inlining would need

- A hoisting variant that pays off: hoist only when the inlined body is
  cheaper than the call sequence it replaces (cost model on the copied body
  and the argument setup), or hoist into conditions only. The measured
  version did not clear that bar.
- Labelled-block returns are already backend-supported; extending copy to
  reference/static locals and named results needs those locals to be
  remapped with their semantics (not just their index).
- Automatic statement inlining was prototyped (48-node budget) and reverted:
  it duplicates whole bodies at every call site and exposed a non-idempotence
  in the SSA backend's mem2reg on pointer-copy locals (`src/ir` idempotence
  test). It needs a fixed-point mem2reg (or a cost model that excludes such
  shapes) before it can be enabled.
- Incremental support: inline dependency tracking in the session (see above).
- Proc literals tagged at the directive prefix (`x := #force_inline proc() {}`)
  are not recorded by the production parser; only declarations are.
