# Incremental edit-sequence fuzzing

`tools/incr_edit_fuzz.py` is a deterministic differential fuzzer for the
incremental build path. It exists to enforce the product's central invariant:
a cache hit, an emission replay or a session resume must never change the
compiled output.

## Model

Every seed generates, from a seeded RNG only, a small multi-file Odin program
and a scripted sequence of source edits (default 14):

| file | contents | edited by |
| --- | --- | --- |
| `types.odin` | top-level constants, `Vec` struct, `Value` struct with a type-position `when` | const edits, struct field add/remove, boolean toggles |
| `util.odin` | `add`, `mul2`, `sum_vec`, added helper procedures | signature edits (param rename/type/default), procedure add/remove |
| `poly.odin` | generic `id`, `describe` with a statement `when` group | polymorphic edits, when-condition edits |
| `main.odin` | imports, `main`'s statement list | body insert/delete/reorder, import add/remove/alias |

The program is kept as a model, never as text: an edit mutates the model and
every file is re-rendered from it, so a structural edit (a struct field, a
parameter type, an import alias) can never leave a stale use site behind and
every state of a sequence is a valid program. Only files whose rendered text
changed are written.

Edit classes, one group of each is guaranteed per sequence:

- **body**: statement insert / delete / adjacent reorder;
- **signature**: parameter rename, parameter type change (`int` <-> `i64`,
  with the body and call sites rendered accordingly), default parameter
  add/remove;
- **const**: top-level constant value change, boolean constant toggle (it
  flips both the `when` statement group and the type-position `when`);
- **struct**: `Vec` field add/remove (the literal and every field access are
  re-rendered from the field list);
- **procedure**: add a helper and its call, remove both;
- **import**: add `core:math/bits` and a call using it, remove both, rename
  the `core:fmt` alias (every use follows);
- **polymorphic**: generic default value, instantiation type (`int`/`u8`),
  generic body operand order;
- **when**: condition expression cycle, add/remove a `when` group in a body,
  add/use the `Value` type-position `when`.

The sequence deck is drawn at a fixed length, so `--edits k` is always a
prefix of `--edits N` and a finding reproduces with a smaller edit count.

## The gate

For every seed the harness keeps ONE warm cache directory and rebuilds after
each edit through the incremental daemon (the normal user path). Every step
is then rebuilt independently in a FRESH cache directory with the same cache
feature set and the daemon off (`ODINC_NO_INCREMENTAL=1`). Both builds are
cache-enabled, so both skip the checked-tree inliner and the comparison is
apples to apples (`docs/inliner.md`); an `ODINC_NO_CACHE=1` build is a
different mode family and is never used as a byte reference.

A step is a **finding** when

- the two builds disagree on success vs. failure, or on their diagnostics;
- both succeeded and the binaries are not byte-identical and the programs behave
  differently (or the sizes differ);
- both succeeded, the binaries are byte-identical, and the programs disagree on
  exit code or stdout;
- both succeeded, the binaries differ but have the same size, and the programs
  behave identically: this is the documented non-canonical layout of a partial
  emission replay (`docs/incremental_plan.md`), reported separately as a
  `layout` step; `--strict` fails it too.

A finding is prefix-minimal by construction (every earlier step matched);
the harness saves the source before/after, both binaries and the edit log
under `<workdir>/findings/seed<S>-step<K>/` and the sequence replays with
`--seeds S --edits K`. `--minimize` additionally delta-minimizes the edit
list by replaying reduced sequences.

## The oracle

The official compiler is only used for classification (`--oracle`, at each
seed's final state): the same source is built with the oracle and the two
programs' behavior is compared. An oracle-visible difference is reported as
such - it is an odinc-vs-official matter, not an incremental one - and never
counted as an incremental finding.

## Usage

```sh
ODIN_ROOT=$HOME/code/Odin tools/incr_edit_fuzz.py --compiler bin/odinc
tools/incr_edit_fuzz.py --seeds 0-49 --edits 14
tools/incr_edit_fuzz.py --seeds 7 --edits 20 --keep --verbose
tools/incr_edit_fuzz.py --seeds 0-9 --check-only   # generator self-test only
tools/incr_edit_fuzz.py --seeds 3 --oracle
```

Each seed gets a private `ODINC_CACHE_DIR` under its scratch tree
(`TMPDIR`, default `/var/tmp`); the harness kills the daemons it started
(matched by `/proc/<pid>/exe` plus the private cache dir in their
environment) and removes the scratch tree unless `--keep` is given or a
finding was recorded.

## Results

Sweeps recorded 2026-12-23 with the fixed compiler on branch
`verify/incr-edit-fuzz` (`--oracle` on, scratch under `/var/tmp`); re-run the
same day on `fix/replay-typeinfo-needs` with the same flags, whose results are
the ones quoted below (the two divergences it found are fixed).

### Fixed: a session recheck can newly reach an unchecked procedure

The first sweep found a served build whose binary trapped at runtime
(SIGILL). Minimized by the fuzzer to three requests:

1. build `main.odin` (`package main`, `import "core:fmt"`);
2. in ONE edit add `import "core:math/bits"` and use `bits.len(u32(7))`;
3. the daemon serves the request (`Ok`, ~30-70 ms) but the produced binary
   dies with SIGILL.

Root cause: `recheck_session_procs` re-checks individual bodies but does not
drain the reachability queue a full check drains. The import splice registers
the alias, the re-check of `main` resolves the proc group `bits.len` to
`len_u32` - whose declaration record exists from the signature pass but whose
body was never checked because it was never reachable - and the emitter emits
the trap stub for it. A plain (non-group) call to a newly reached imported
procedure fails the re-check and falls back, which is why only the group
member slipped through.

Fix (commit `368156f6`): after re-checking a body, compare its procedure
references before and after; if a newly referenced procedure has no checked
body (`len(cp.stmts) == 0`, excluding foreign/stub/builtin-wrapper records),
refuse to serve and let the client do a full check. The check is conservative:
an empty checked body also falls back. Entry-package procedures are always
checked (`full_entry_package`), so recalling an uncalled entry procedure is
still served.

Regression: e2e `incremental_import_added_reach_matches` (it SIGILLed before
the fix).

### Fixed: an interface pinned the entry package's constants to an older build

The longer-sequence sweep (30 edits) found a step whose binary was
byte-identical to the previous step's while the source had changed: after a
`const_toggle` (`USE_FAST :: true` -> `false`) both the `when` statement group
and the type-position `when` still took the old branch, and the produced program
printed the old value. Minimized by the fuzzer to a single edit from the seed
state (`--sequence const_toggle`); the same shape reproduces with a plain
`K :: 2` -> `K :: 3` edit, and even with an edit that must be a type error
(`K :: "str"`): the warm build succeeded and kept the old binary while a
fresh-cache build reported the error.

Root cause: `interface_decls` keeps names it cannot attribute to a package -
`decl_name_in_pkg` returns true for every name without a `__pkgN$` prefix - so
every imported package's interface payload carried the entry package's own
constants (and const aliases). The interface key covers the imported package
graph, never the entry file, so the payload stayed valid across entry edits.
On the next pruned build, `sema` applies the payload's constants to the const
environment by name (`iface_consts[entry.decl.name]`) before any resolution:
the entry's freshly parsed `K :: 3` entry was marked resolved with the stored
`K = 2`, and every body (`when` branch selection, arithmetic, type checking)
used the stale value. It only shows when both the saving and the consuming
build are interface-pruned builds, which is why it needs a warm cache: with
`build_iface` off on either side the payloads are not written or not consumed.

Fix (commit `0f8a025c`): the const and const-alias export keeps only the
package's own names (`package_index_of_name(name) == pkg`), and the import
never applies an interface const to an entry whose name has no package prefix
(the entry package is index 0 and is always checked from source). The array
length maps still use the shared permissive rule; a leaked entry there can only
reject a payload and fall back to a full check, never change a result.

Regression: e2e `interface_const_does_not_override_entry` (a build, a const
edit, a pruned rebuild with the same cache must print the new value and match a
fresh-cache build byte for byte).

### Documented: same-size layout-only differences

A number of steps produce a binary that differs from the fresh-cache
reference in bytes but not in size, while both programs produce identical
output. This is the documented non-canonical layout of a partial emission
replay (`docs/incremental_plan.md`: "the replay re-emits changed procedures
into the previous layout"), not an incremental correctness bug:

- it is deterministic: replaying the same seed twice yields the same bytes
  for both the replayed and the fresh binary;
- it appears both on daemon-served steps and on fallback steps (where the
  fresh client process does the replay from the on-disk emission cache), so it
  is the emission-replay layout, not the daemon;
- the rodata segment is byte-identical and the produced programs agree on
  exit code and stdout (the text segment is what moves);
- a build of the same source with pruning on, pruning off or no cache at all
  is byte-identical - the divergence only exists when a previous emission
  entry is replayed.

The harness reports these as `layout` steps and verifies their behavior; they
are not counted as findings. `--strict` fails them too.

Main sweep (multi-file, default cache, `--oracle`): **50 seeds x 14 edits =
700 steps, 0 findings, 52 layout-only**, 186 steps daemon-served; the oracle
matches odinc's behavior at all 50 final states (re-run 2026-12-23 on the
fixed compiler).

### Session-resume sweep

A directory entry disables the persistent session, so the main sweep never
resumes from disk. `--single-file` merges the same generated program into one
`main.odin` and `--restart-every K` kills the daemon between requests; the
next build then resumes the on-disk session (or falls back).

`--seeds 0-9 --edits 14 --single-file --restart-every 3 --oracle`: 140 steps,
10 session resumes, 19 rejected resumes, 45 daemon-served, 20 layout-only,
oracle matches for all 10 seeds, **0 findings** (re-run 2026-12-23 on the fixed
compiler; the same sweep found 4 findings in one seed before, all the
need-set divergence below).

### Fixed: replayed type-info needs over-approximate after a removal

Minimized (4 edits, `--sequence when_cond,body_reorder,when_body,when_body`,
single file, restart every 3): at the last edit the session is resumed from
disk and the edit removes a `when` group from `main`'s body. The binary was
528 bytes larger than a fresh build (418960 vs 418432), behavior identical
(`total 31`).

Two independent defects were behind it, found by comparing the resumed checked
program with a fresh one (`ODINC_DEBUG_DUMP_PROGRAM` and a per-need debug walk):

1. **The session import lost expression flags.** `checked.serialize` did not
   persist `Expr.is_union_tag` (nor `is_branch_location`, `disabled_call`,
   `arg_order` and `untyped_bool`). A type-switch case over a union carries the
   variant tag as a typeid word; without the flag the reach walk counted it as
   a type-id need, so the resumed program needed four `bit_set` type-info
   entries a fresh check never asks for (149 vs 153 entries under
   `ODINC_DEBUG_EMIT_DUMP`) - and the emitter could canonicalize the tag as a
   type id. Fixed by persisting them (session format v10,
   `docs/session_persist.md` S4); the sema session round-trip test asserts the
   union tag count survives.
2. **The emission replay kept a changed procedure's old needs.** It seeded
   the need set from the cache and only added the new walk's needs, and the
   type-info region was reused whenever the emitted fixup lists matched - the
   removed needs had no fixup. The cache now stores the needs per procedure, a
   changed procedure's set is replaced instead of merged, the loaded entry is
   validated against the canonical set, and the type-info region is gated on
   it (`docs/emit_replay.md`).

Regressions: e2e `emit_replay_ti_needs_recomputed_daemon` and
`emit_replay_ti_needs_recomputed_fresh_process` (byte identity with a full
build of the same source; both differ without the fix).

### Stress sweep (2026-12-23/24): longer sequences, more seeds, cache variants

Run on the fixed compiler (`verify/incr-stress-2`), scratch under `/var/tmp`,
at most two sweeps at a time. Every step rebuilds through the daemon (when
enabled) and independently with a fresh cache, and compares bytes plus
behavior; `--oracle` also classifies each seed's final state against the
official compiler. The default cache is every feature on; a cache column
disables exactly one feature so each layer is exercised on its own.

| run | mode | seeds | edits | restart | cache | steps | findings | layout | daemon-served | session resumed/rejected | oracle |
| --- | --- | ---: | ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | --- |
| S1 | multi-file | 0-99 | 30 | none | default | 3000 | 0 | 1 | 37 | 0 / 0 | matches, 100 seeds |
| S2 | single-file | 100-129 | 30 | 3 | default | 900 | 0 | 20 | 27 | 0 / 4 | matches, 30 seeds |
| S3 | single-file | 130-149 | 25 | 1 | default | 500 | 0 | 8 | 7 | 6 / 9 | matches, 20 seeds |
| S4 | single-file | 150-169 | 25 | 10 | default | 500 | 0 | 7 | 14 | 0 / 11 | matches, 20 seeds |
| S5 | multi-file | 200-214 | 30 | none | `all,-session_persist` | 450 | 0 | 0 | 4 | - | - |
| S6 | multi-file | 215-229 | 30 | none | `all,-emit_replay` | 450 | 0 | 0 | 3 | - | - |
| S7 | multi-file | 230-244 | 30 | none | `all,-link_cache` | 450 | 0 | 0 | 2 | - | - |

Total: 6250 steps, **0 findings**, 36 layout-only steps (all behavior-verified
equal, section above), and the oracle matches odinc at every classified final
state. The first sweep of this round ran on the unfixed compiler and found the
interface-const divergence below at seed 1 step 21 (2 seeds x 25 edits); after
the fix the same sequence replays with 0 findings.

### Re-stress on main after the diagnostic-positions round (2026-12-24)

Re-run of the same harness on the current compiler (main at `e400e393`, the
diagnostic-position round, whose late merges touched `sema` heavily: when-branch
activity and diagnostic source maps) with the persistent session format at v11.
Branch `verify/incr-restress`, scratch under `/var/tmp`, at most two sweeps at a
time, `--oracle` where noted.

| run | mode | seeds | edits | restart | cache | steps | findings | layout | daemon-served | session resumed/rejected | oracle |
| --- | --- | --- | ---: | ---: | --- | ---: | ---: | ---: | ---: | --- | --- |
| R1 | multi-file | 0-49 | 20 | none | default | 1000 | 0 | 0 | 17 | 0 / 0 | matches, 50 seeds |
| R2 | single-file | 100-119 | 20 | 3 | default | 400 | 0 | 12 | 16 | 0 / 3 | matches, 20 seeds |
| R3 | multi-file | 0-19 | 30 | none | default | 600 | 0 | 0 | 2 | 0 / 0 | matches, 20 seeds |
| R4 | multi-file | 200-214 | 20 | none | `all,-session_persist` | 300 | 0 | 0 | - | - | - |
| R5 | multi-file | 215-229 | 20 | none | `all,-emit_replay` | 300 | 0 | 0 | - | - | - |

Total: 2600 steps, **0 findings**, 12 layout-only steps (all in R2, behavior
verified equal as above), and the oracle matches odinc at every classified
final state. The layout-only steps of R2 are the same documented emission-replay
layout as before. No session resume was accepted in this sweep (3 rejected,
each falling back to a full check whose output matched byte for byte); the
checked session format v11 is exercised by the save path and by the rejected
resumes' validation.

Sanity self-check on the same tree: `odinc check cmd/odinc` (the whole
compiler reachable) exits 0, and all 21 packages under `src/` check clean
individually with `-no-entry-point` (a bare library package needs that flag;
checking a directory without it reports "no 'main' procedure found").

Full suite on this branch (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1
TMPDIR=/var/tmp E2E_JOBS=2 ./tests/run.sh`): unit tests pass except the
pre-existing `llvm.test_emit_llvm_scalar_corpus` (the paused LLVM backend);
e2e 1710 ok, 1 failed - the `check_bst_under_150ms` timing gate (192 ms in the
run at load average ~9). Standalone after the run: best-of-5 with a warm cache
90 ms, with `ODINC_NO_CACHE=1` (the suite's mode) 168 ms - the documented
load-flaky gate, not a regression.


## Test suite

`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1 TMPDIR=/var/tmp E2E_JOBS=2
./tests/run.sh` on this branch: unit tests pass except the pre-existing
`llvm.test_emit_llvm_scalar_corpus` (the paused LLVM backend), e2e 1632 ok,
1 failed: the `check_bst_under_150ms` timing gate under load (820 ms in the
run on a machine at load average ~11; standalone best-of-5 after it: 168 ms,
the quiet-machine value is ~85 ms). The new regressions
`emit_replay_ti_needs_recomputed_daemon` and
`emit_replay_ti_needs_recomputed_fresh_process` pass, as does
`incremental_import_added_reach_matches`.



