# Go compiler lessons for odinc

Research note. No compiler pipeline code was changed; this document is the deliverable.

- Go reference: go1.23.2 sources at `/usr/local/go` (GOROOT) for the original study;
  re-checked against go1.27.5 on 2026-12-18 (section 6).
- odinc reference: `main` at `89f3f0a` (worktree `/tmp/opencode/wt_go`).

Where this document says "GOROOT", paths are relative to `/usr/local/go/src`. Where it says
"odinc", paths are relative to the repository root.

**Summary.** Go's compile speed comes from structure, not from a faster checker: each
package is compiled once, independently, from its dependencies' serialized checked
interfaces (export data); build artifacts are keyed by content-addressed action IDs, so
any subset of the graph is reusable; generic bodies are compiled per *shape* with runtime
dictionaries rather than per type argument; and every optimization phase has a fixed
budget. odinc already has the direct emitter, demand-driven reachability, a whole-program
cache and an incremental daemon with per-proc replay. Its main gaps are package-granular
checked artifacts, package-granular cache keys, and parallel checking/emission. The
highest-value improvement is a per-package checked interface cache ("Odin export data");
the cheapest concrete win is hash-keying the generic instantiation cache.

---

## 0. Method and inputs

I read the Go toolchain source directly:

- `cmd/go/internal/work` (action graph, cache keys, parallelism),
- `cmd/go/internal/cache` (content-addressed cache),
- `cmd/compile/internal/noder` (unified IR, export data, generics),
- `cmd/compile/internal/{gc,inline,escape,ssa,syntax}` (checker/backend structure),
- `cmd/link/internal/ld` (link-time parallelism).

I then audited our own tree for the same capabilities (`src/driver`, `src/packages`,
`src/sema`, `src/backend/x64`, `src/ir`).

Our measured costs used in this document:

| Measurement | Value |
| --- | --- |
| `odinc check tests/src/bst.odin` | ~126-140 ms |
| - discover | ~25-30 ms |
| - parse | ~22-26 ms wall, ~340 ms CPU across 7 workers |
| - sema | ~48-55 ms |
| - rewrite/symbols/merge | ~14 ms |
| parser2 vs production parser | 100% accept, ~1.8-2x slower |
| core:slice combined test check | ~5 min at ~5.5k checked statements/s |

Spot checks on 2026-12-17 reproduced the shape: with the stdlib validation stamp warm,
`sema bodies` was 5-9 ms and the total was 174-334 ms depending on machine load; the
first run (no validation stamp) spent 4713 ms in `sema bodies` alone. Absolute
milliseconds vary with load and page cache; the ratios are what matter.

---

## 1. How the Go toolchain achieves speed

Go is fast for structural reasons, not because its checker is a particularly clever
type checker. The important properties are: small compilation units, strict
independence between them, content-addressed reuse, and a serialized checked form that
is the *only* thing downstream work consumes.

### 1.1 One package per compilation, and no cross-package re-checking

`go build` plans an action graph in which every Go package is one `compile` action,
executed as one process (`cmd/go/internal/work/exec.go:72`, `Builder.Do`). Each compile
is handed an `importcfg` listing only its direct dependencies' built files
(`cmd/go/internal/work/exec.go:831-845`):

```
packagefile fmt=/cache/.../fmt.a
packagefile mem=/cache/.../mem.a
```

The compiler type-checks exactly one package
(`cmd/compile/internal/noder/irgen.go:95`, a single `conf.Check`). Everything it knows
about imported packages comes from their export data
(`cmd/compile/internal/noder/import.go:173`, `readImportFile`). It never parses a
dependency's source and never re-checks a dependency's bodies.

Within that one package:

- source files are parsed **concurrently** (`cmd/compile/internal/noder/noder.go:27-76`;
  one goroutine per file, bounded by `GOMAXPROCS+10`),
- the package is type-checked **serially** (one `conf.Check`),
- functions are compiled to machine code **concurrently** afterwards
  (`cmd/compile/internal/gc/compile.go:121`, `compileFunctions`).

So Go parallelizes across packages (processes) and across functions (backend), but not
inside the type checker.

### 1.2 Package-level parallelism

`-p` defaults to `GOMAXPROCS` (`cmd/go/internal/cfg/cfg.go:82`). `Builder.Do` runs a
ready queue: an action becomes runnable when all its dependencies finish, and the
queue is drained by `-p` worker goroutines (`cmd/go/internal/work/exec.go:72-234`).
Actions get DFS post-order priorities so higher-level work is not starved by leaves
(`exec.go:99`).

The compiler backend has a second level of parallelism, `-c`: when `-p > 1`, the go
command asks for `min(4, GOMAXPROCS)` concurrent backend compilations, and when
`-p == 1` it allows `GOMAXPROCS` (`cmd/go/internal/work/gc.go:184-240`). Inside the
compiler, `compileFunctions` sorts the queue longest-function-first to avoid
stragglers and fans out to `-c` workers (`cmd/compile/internal/gc/compile.go:121-204`).

The point is that the unit of parallelism is the package (cheap to isolate: separate
process, separate address space), and within a package only the backend is
parallelized.

### 1.3 Action IDs and the content-addressed build cache

Every action gets an **action ID**: a SHA-256 over the complete description of the
computation (`cmd/go/internal/work/exec.go:237`, `buildActionID`):

- tool IDs (content-derived, see below), compiler flags, GOOS/GOARCH, GOEXPERIMENT,
  environment variables that change output,
- the **content hash of every input source file**,
- for each dependency, the **content ID** of its output (`import %s %s`,
  `exec.go:401`).

The output is stored under its own **output ID** (content hash), so identical outputs
are deduplicated (`cmd/go/internal/cache/cache.go:26-33`). A build ID is
`actionID/contentID`, and `useCache` can declare an action up to date purely by looking
at the build ID already embedded in the target file
(`cmd/go/internal/work/buildid.go:429-500`; composition at `buildid.go:80-124`).

Tool IDs are obtained by asking each tool for `-V=full`, so a compiler change
invalidates everything it produced (`cmd/go/internal/work/buildid.go:145-200`).

Consequences:

- any subset of the action graph can be reused: unchanged packages are never
  recompiled, even in a different program or a different module;
- the stdlib is compiled once per machine and shared by every project;
- cache entries are trimmed by mtime after 5 days of no use
  (`cmd/go/internal/cache/cache.go:320-378`).

### 1.4 Unified IR export data: the checked interface is the artifact

Go 1.18+ uses **unified IR**: one serialization format for both the compiler's own
package and imported packages (`cmd/compile/internal/noder/unified.go:187-204`). The
pipeline writes the local package to IR, reads it back, and continues from the read
form, so there is exactly one representation between type-checking and the backend.

Export data contains declarations **and function bodies** (needed for inlining). The
"unified IR linker" combines the local package's stub data with referenced elements
from imported packages, so each export file is self-contained and shared data is
deduplicated (`cmd/compile/internal/noder/linker.go:20-60`).

Reading is **lazy**:

- `pkgReader` instantiates objects (names, types) only when referenced
  (`cmd/compile/internal/noder/reader.go:30-60`);
- export data is memory-mapped, not copied (`cmd/compile/internal/noder/import.go:226-230`);
- inline bodies are decoded on demand when the inliner asks for them.

The same format feeds `go/types` importers, so tooling and compiler share one checked
representation instead of each having its own.

### 1.5 Lazy dependency loading

The go command does not load the world:

- module loading uses **module graph pruning** (lazy module loading): only modules
  needed by the main module's import graph are read
  (`cmd/go/internal/modload/buildlist.go:320-345`, `cmd/go/internal/modload/load.go:40-55`;
  design: `golang.org/design/36460-lazy-module-loading`);
- package loading follows only the import graph reachable from the requested
  packages;
- in the compiler, imported objects and bodies are instantiated on demand (1.4).

### 1.6 Generics: one body per *shape*, dictionaries at call sites

Go does not compile a generic function once per type argument. It compiles a generic
body once per **shape** instantiation and passes a runtime **dictionary**:

- shape types live in a synthetic `go.shape` package
  (`cmd/compile/internal/types/type.go:2021-2022`);
- a `readerDict` distinguishes "shaped" compile-time dictionaries (used to build
  shaped type definitions and function bodies) from non-shaped runtime dictionaries
  that carry rtypes, itabs, sub-dictionaries and method expressions
  (`cmd/compile/internal/noder/reader.go:157-210`);
- `shapify` collapses type arguments to their underlying representation; for example,
  all pointer types used with a basic-interface constraint collapse to `*byte`
  (`cmd/compile/internal/noder/reader.go:885-930`; the comment lists further
  aggressive shaping as future work);
- fully instantiated wrappers are stenciled only where the concrete type is needed
  (e.g. method expressions, `reader.go:2860-2880`).

The compile-time consequence: the number of generic bodies checked and compiled grows
with the number of distinct **shapes**, not the number of distinct type arguments.

### 1.7 Inlining and escape analysis are explicitly budgeted

Inlining uses a hard node budget (`cmd/compile/internal/inline/inl.go:48-56`):

- `inlineMaxBudget = 80` nodes,
- an extra call costs 57,
- functions with more than 5000 nodes are "big" and inlinees are capped at cost 20.

PGO only re-weights hot call sites; it does not remove the budget.

Escape analysis runs **once per package**, before SSA
(`cmd/compile/internal/gc/main.go:259`, `escape.Funcs`). It is an intraprocedural
data-flow graph over the AST, with per-function parameter tags summarized for call
sites (`cmd/compile/internal/escape/escape.go:16-45`). It is not iterated to a
whole-program fixpoint.

Both are examples of a rule odinc should keep: an optimization gets a fixed budget
and a single bounded pass, never an unbounded chase.

### 1.8 Bounded SSA and a simple register allocator

The SSA backend is a fixed list of about 50 passes
(`cmd/compile/internal/ssa/compile.go:457-510`), each marked required or optional,
with ordering constraints documented separately (`compile.go:512-585`). Passes are
applied function-at-a-time; there is no iterative fixpoint across passes, only the
rewrite rules inside individual passes.

Register allocation is a greedy linear scan over the whole function treated as one
long basic block, with spills chosen by farthest next use, and merge edges fixed up
afterwards (`cmd/compile/internal/ssa/regalloc.go:1-30`). It is not graph-coloring.

### 1.9 What Go deliberately does not do

- It does **not** type-check a package in parallel; the checker runs once, serially
  (`cmd/compile/internal/noder/irgen.go:95`).
- It does **not** build a whole-program IR or run whole-program optimization; the unit
  is the package action, and the linker only dead-codes and lays out.
- It does **not** iterate optimization passes to a fixpoint.

Go buys speed with *independence and reuse*, not with a faster single-threaded checker.

---

## 2. Where odinc stands

### 2.1 Already aligned with Go

| Capability | odinc evidence |
| --- | --- |
| Demand-driven reachability (check only reachable procs) | `src/sema/sema.odin:28763-28995` (reach queue), `:27922` (`compute_ast_reachable`) |
| Whole-program content cache with manifest validation | `src/driver/cache.odin:9` (`odinc-cache-v3`), `:266` (`manifest_validate`), `:378` (`cache_store`) |
| Stat-based manifest instead of full content re-hash | `src/driver/cache.odin:266-350` (`fast_stat`, ctime/mtime/inode) |
| Incremental daemon with per-proc re-check | `src/driver/incremental.odin:1327` (`sema.recheck_session_procs`) |
| Per-proc emission replay | `src/driver/incremental.odin:1370-1395` (`emit_module_cached`, replay stats) |
| Dependency-unchanged validation between requests | `incremental_deps_unchanged` in `src/driver/incremental.odin` |
| Skipping already-validated stdlib bodies | `src/driver/driver.odin:128-194` (validation stamp, `skip_stdlib_bodies`) |
| Parallel parsing | `src/packages/packages.odin:320` (7 worker threads + caller) |
| Parallel rewrite | `src/packages/packages.odin:2746-2800` (8 workers) |
| Direct emitter, no IR pass manager by default | `src/backend/x64` |
| SSA backend skeleton behind a flag | `src/ir` |
| Built-in linker, no external `ld` | `src/linker` |
| Specialization dedup within a session | `src/sema/sema.odin:7502-7545` (`instantiate_generic`) |

### 2.2 Gaps relative to Go

| Go mechanism | odinc today |
| --- | --- |
| Per-package checked interface (export data) | None. All packages are flattened into one program and checked together (`src/packages/packages.odin`, `load_program`; `src/sema/sema.odin:26805`, `check_impl`). The stdlib validation stamp is all-or-nothing per import-graph fingerprint. |
| No cross-package re-checking | Partial: stdlib bodies are skipped once validated (`driver.odin:160-166`), but local imported packages are always checked, and any change to the import graph re-validates everything. |
| Package-level parallel checking | None: one sema worklist (`sema.odin:28849`), no threads in `src/sema`. |
| Package-granular cache keys | Whole-program key only: `context_key` = compiler fingerprint + main path + flags (`cache.odin:177-215`), combined with the import-graph fingerprint. One changed file invalidates the whole program (the daemon mitigates this only for one session). |
| Shape-based generics | Per-specialization: `instantiate_generic` creates a checked proc per unique `(template, bounds, int/string bounds)` and dedups by linear scan (`sema.odin:7502-7545`). |
| Function-level parallel backend | Serial emission: `emit_module_full` iterates procs in `src/backend/x64/emit_cache.odin:480-540`; only parse/rewrite are parallel. |
| Cross-process per-proc replay | Daemon-session only; the whole-program binary cache covers exact repeats only. |
| Content-hash tool ID | Compiler fingerprint is stat-based (`cache.odin:156-176`: size, mtime, inode of `/proc/self/exe`). |

---

## 3. Ranked improvements

Ranking is by expected value: impact on measured latency times confidence, divided by
effort. Impact estimates are ranges with their reasoning; they are not promises.

### Rank 1 - Per-package checked interface cache (Odin "export data")

**What.** Serialize each package's checked surface (types, proc signatures, globals,
const values, generic templates, and whatever body form is needed for specialization)
keyed by a content hash of the package's file closure. Consumers load it instead of
re-parsing and re-checking that package's bodies.

**Go reference.** `cmd/compile/internal/noder/writer.go`, `reader.go:30-60`,
`linker.go:20-60`; consumed via `importcfg` (`cmd/go/internal/work/exec.go:831-845`).

**Impact.**
- Cold-cache checking: a bst check spent 4713 ms in `sema bodies` on the first run;
  core:slice takes ~5 min. With package interfaces, a package is checked once ever, not
  once per program, so both collapse to the cost of the local package plus new
  specializations.
- Warm path: discover+parse is ~50 ms of the 126-140 ms bst profile. Importers would
  no longer open or parse stdlib sources at all (Go importers never do), so a large
  part of that is recoverable in principle; the exact split is experiment 1.
- Invalidation becomes package + dependents instead of whole-program.

**Effort.** XL. Odin makes this harder than Go: packages are flattened, generic
specialization needs template bodies, `when`-conditions and private helper procs are
part of a package's internals. A cheaper first slice is a per-package
parse/rewrite cache; the full checked interface is the end state.

**Risk.** High (semantics), mitigated by doing it for stdlib first, behind the existing
validation-stamp call sites.

**Caveat.** `tests/run.sh` exports `ODINC_NO_CACHE=1` (`tests/run.sh:8`), so the test
harness would need a read-only package-interface cache or prebuilt interfaces to
benefit; otherwise core:slice stays slow in the suite.

### Rank 2 - Persistent per-procedure incremental state

**What.** Extend the daemon's per-proc checked state and emitted bytes across
processes/sessions, keyed by proc content plus dependency hashes, and finish the
const-edit path (currently falls back to a full rebuild).

**Go reference.** Action-ID granularity (`cmd/go/internal/work/exec.go:237`), per-package
archive reuse (`cmd/go/internal/cache/cache.go:26-33`).

**Impact.** The daemon already achieves ~15 ms edits (400 replayed / 1 emitted). This
attacks the remaining gaps: const edits and cold sessions. On the 126-140 ms bst
profile, a warm edit path is already near the floor; the value is on larger programs
and on not losing the session state.

**Effort.** L. **Risk.** Medium (serialized checked state must stay byte-faithful to a
fresh check, which the daemon already guards with table-size checks).

### Rank 3 - Hash-keyed instantiation cache

**What.** Replace the linear scan in `instantiate_generic` (`src/sema/sema.odin:7502-7545`)
with a hash map keyed by a stable digest of `(template, bounds, int bounds, string bounds)`.

**Go reference.** Shape/dictionary reuse (`noder/reader.go:157-210`, `885-930`): the
same principle of never redoing an instantiation, with O(1) lookup.

**Impact.** The scan is O(n^2) in the number of instantiations, and core:slice's test
is instantiation-heavy. The magnitude is unmeasured; the work strictly decreases on
the 5-min path. Low confidence on milliseconds, high confidence on no regression.

**Effort.** S. **Risk.** Low (pure dedup; verify identical checked output).

### Rank 4 - Parser2 hot-path performance

**What.** Close the 1.8-2x gap to the production parser before adopting parser2:
profile node allocation and token handling, arena-allocate nodes, remove interface
boxing on the hot path.

**Go reference.** `cmd/compile/internal/syntax/parser.go` (hand-written recursive
descent, one-token lookahead) and concurrent per-file parsing
(`noder/noder.go:27-76`).

**Impact.** Parse is 22-26 ms wall of 126-140 ms. A straight swap at 1.8-2x adds
~20-25 ms (~15-20%). Since parser2 is 100% correct on the official corpus, speed is
the remaining blocker.

**Effort.** M. **Risk.** Low (parser2 is not wired into the pipeline).

### Rank 5 - Parallel checking of independent procedures

**What.** After declaration collection, check reachable procs in parallel where they
do not mutate shared tables (`program.types`, `program.procs`, `instantiations`), and
merge results deterministically.

**Go reference.** Go parallelizes *across packages* (`cmd/go/internal/work/exec.go:72`),
not within the checker (`noder/irgen.go:95`). Odin's flattened model would require
going beyond Go here.

**Impact.** Sema is ~48-55 ms of 126-140 ms; with 7 cores the ceiling is roughly
10-15 ms. core:slice's 5 min could in principle drop to ~1 min. But the checker's
worklist continuously appends types, procs and instantiations, so the isolatable
fraction may be small.

**Effort.** XL. **Risk.** High. Measure headroom first (experiment 3); do not start
with the implementation.

### Rank 6 - Function-level parallel emission

**What.** Fan out `emit_procedure` across workers with deterministic offset
assignment, then merge text/rodata/data and relocations.

**Go reference.** `cmd/compile/internal/gc/compile.go:121-204` (longest-first,
`-c` workers), `cmd/go/internal/work/gc.go:184-240`.

**Impact.** Cold build/link latency, not `check`. The daemon already replays most
emission on edits. No measured emit number exists in the bst check profile, so this is
lower priority than the checking work.

**Effort.** M-L. **Risk.** Medium (deterministic output must be preserved).

### Rank 7 - Cache the package discovery graph

**What.** Persist import resolution keyed by directory stat metadata (the manifest
already does this for files).

**Go reference.** Package loading + module graph pruning
(`cmd/go/internal/modload/buildlist.go:320-345`).

**Impact.** Discover is ~25-30 ms of 126-140 ms on repeated non-daemon runs; between
daemon edits it is already cached. Modest but cheap.

**Effort.** S-M. **Risk.** Low.

### Not applicable yet (keep in mind when adding phases)

- **Inlining budgets**: odinc has no inlining phase today. If one is added, copy Go's
  bounded budget (`inline/inl.go:48-56`) rather than a whole-program heuristic.
- **Escape analysis**: if added, one intraprocedural pass with parameter tags
  (`escape/escape.go:16-45`), never an iterative whole-program analysis.
- **SSA pass discipline**: see section 5.

### What not to copy

- The unified IR *write-then-read round trip* (`noder/unified.go:187-204`) buys one
  code path, not speed; it is a maintainability trade.
- Process-per-package if the goal is a fast single-program check; copy the isolation
  idea, not the process overhead.

---

## 4. Recommended experiments

### Experiment 1 - Attribute core:slice check cost by package and instantiation

**Why.** Ranks 1, 3 and 5 all rest on the assumption that stdlib generic
specializations dominate core:slice's ~5 min. If instead the test file itself
dominates, export data will not help and sema throughput is the target.

**How.** In a scratch worktree, instrument the reach loop
(`src/sema/sema.odin:28849-28995`) to accumulate checked statements and wall time per
`is_stdlib` package and per instantiation template; print the top 20. Do not merge the
instrumentation.

**Success criterion.** If stdlib specializations are >70% of time, prioritize ranks 1
and 3. If the local test package dominates, prioritize checker micro-throughput
(profiling `check_expr`/`check_stmt` hot paths).

### Experiment 2 - Hash-keyed instantiation cache

**Why.** Smallest-effort change with a direct shot at the 5-min path.

**How.** Replace the linear scan in `instantiate_generic` (`src/sema/sema.odin:7502`)
with a map keyed by a digest of template + bounds + int/string bounds. Verify the
checked program is byte-identical on bst and the core:slice combined test; count scan
comparisons before/after and record wall time.

**Success criterion.** Identical output, zero hash collisions in the corpus, measurable
wall-time drop on generic-heavy inputs.

### Experiment 3 - Measure parallel-sema headroom

**Why.** Rank 5 is the biggest ceiling and the biggest risk. Decide with data, not
intuition.

**How.** Instrument per-proc check time and classify each proc as isolatable (does not
append to `program.types`, `program.procs` or `instantiations`) or not. Report the
fraction of time in isolatable procs.

**Success criterion.** If isolatable time is >60-70%, prototype a two-worker check for
those procs. Otherwise drop rank 5 and put the effort into rank 1.

Optional fourth, whenever parser2 work resumes: profile parser2 vs parser on the same
file set and attribute the 1.8-2x gap to allocation vs scanning (rank 4).

---

## 5. Design guidance for the SSA backend (`src/ir`)

If the SSA backend becomes the long-term path (`docs/qbe_backend_design.md`), keep
Go's latency discipline:

1. A fixed, short pass list with required/optional flags; no fixpoint across passes
   (`ssa/compile.go:457-510`).
2. Function-at-a-time compilation; parallelize across functions, never within one
   (`gc/compile.go:121`).
3. Document pass-ordering constraints separately from the list
   (`ssa/compile.go:512-585`).
4. Use a linear-scan register allocator with farthest-next-use spilling
   (`ssa/regalloc.go:1-30`) unless measurements prove a more expensive allocator pays
   for itself.
5. Keep the direct emitter as the default until differential tests prove equivalence;
   this matches the backend policy in `AGENTS.md`.

---

## 6. Go 1.27.5 re-check (2026-12-18)

The installed toolchain moved from go1.23.2 to go1.27.5 (`/usr/local/go/VERSION`,
built 2026-12-04). I re-read the same areas. The overall story is unchanged -
independence, export data, content-addressed caching, bounded optimization - so the
analysis above stands. This section is only the delta. Line numbers in the body and
Appendix A refer to the 1.23.2 tree; 1.27.5 locations are given here.

### 6.1 Export data / unified IR

- The bitstream carries an explicit version with per-field feature flags:
  `internal/pkgbits.Version` V0-V5 (`internal/pkgbits/version.go`); the compiler
  currently writes `pkgbits.V5` (`noder/unified.go:27-29`). The header is
  `version [flags] sectionEnds elementEnds` (`internal/pkgbits/doc.go:12-15`).
- What the versions added: V1 the flags word; V2 removal of legacy fields plus type
  parameter names for aliases; V3 compact composite-literal encoding; V4 generic
  methods as standalone function objects; V5 method-order preservation
  (`internal/pkgbits/version.go:13-50`).
- Lazy reading is unchanged (`noder/reader.go:38-44`), export data is still mmapped
  (`noder/import.go`, `readExportData`), and the unified IR linker still produces
  self-contained export files (`noder/linker.go:35-45`).
- For odinc: this is a design requirement for rank 1, not a reason to reorder. A
  checked-interface cache must be versioned with feature flags from day one, exactly
  like pkgbits, so the format can evolve without wholesale invalidation.

### 6.2 Generics

- Still shape-based: shaped vs non-shaped dictionaries (`noder/reader.go:163-190`),
  `Shapify` now exported (`noder/reader.go:959`) and used by `walk`
  (`walk/expr.go:777-778`), plus an `exprReshape` unified-IR code that reshapes
  expressions between shaped and concrete types (`noder/codes.go:64`,
  `reader.go:2556`, `writer.go:1941`).
- The shaping strategy itself is unchanged (same TODO on more aggressive shaping,
  `noder/reader.go:992-997`).
- For odinc: rank 3 (hash-keyed instantiation dedup) stands. Go keeps investing in
  sharing generic work; odinc still specializes per instantiation.

### 6.3 Optimization pipeline

- SSA passes grew from 51 to 60 (`ssa/compile.go:457-520`). New in the default list:
  `divisible`, `divmod` (`ssa/opt.go:12,16`), `middle opt`, `known bits`
  (`ssa/known_bits.go:157`), `pair` (arm64 only, `ssa/pair.go:16`), `loop invariant`
  (`ssa/licm.go`). SIMD-gated: `cpufeatures`, `rewrite tern`. The structure is
  unchanged: fixed ordered list, required/optional flags, no cross-pass fixpoint.
- Four optimization packages did not exist in 1.23.2: `bloop` (range-over-func
  keep-alive, 2025), `slice` (stack allocation for slice backing stores, 2025),
  `deadlocals` (2024), `midway` (SIMD dependency analysis, 2026). Pipeline order in
  `gc/main.go:254-296`: bloop, interleaved devirtualize+inline, wrappers, deadlocals,
  escape (once), slice. Under the SIMD experiment, `midway` can force a second
  type-check when it rewrites (`noder/irgen.go:184-200`).
- Inlining budgets are unchanged (80 nodes, call cost 57, 5000-node big function / 20)
  with one addition, closure-called-once cost (`inline/inl.go:50-60`). Escape analysis
  and regalloc are unchanged in design (`gc/main.go:294`, `escape/escape.go:24-45`,
  `ssa/regalloc.go:1-30`).
- For odinc: the `src/ir` guidance is unchanged but stronger. Go now runs 60 bounded
  whole-function passes; the discipline is fixed order and bounded work, not a small
  number of passes.

### 6.4 Build parallelism and caching

- Backend concurrency changed from a static per-process `min(4, GOMAXPROCS)` to a
  global token pool shared by all `-p` compile actions (`work/gc.go:184-255`,
  `work/init.go:63`). With `-p == 1` one compile gets up to `GOMAXPROCS`; with many
  packages the total is capped near the old worst case
  (`2*GOMAXPROCS + min(4,GOMAXPROCS)*BuildP` tokens).
- `compileFunctions` drains a mutex-protected queue and appends closures as they are
  discovered (`gc/compile.go:135-192`); still longest-first, still function-level.
- The action-ID/build-cache core is unchanged (`work/exec.go:264`,
  `work/buildid.go:436`, salted SHA256 in `cache/hash.go:25-55`, 5-day mtime trim in
  `cache/cache.go:341-353`). New: an external cache-helper protocol, `GOCACHEPROG`
  (`cache/prog.go`, `cacheprog/cacheprog.go`, `cache/default.go:57-58`). Executable
  caching is now explicit and opt-in (`cache.PutExecutable`,
  `work/buildid.go:756-770`, used by `go run`/`go tool`).
- Package parallelism is unchanged (`work/exec.go:76-261`, `cfg/cfg.go:87`).
- For odinc: rank 6 is strengthened - if emission is parallelized, use a global
  concurrency budget rather than a per-compile cap. `GOCACHEPROG` is a possible future
  front end for our whole-program cache; executable caching is something our cache
  already does.

### 6.5 Linker

- Still parallel section writing (`link/internal/ld/asmb.go:45-67`, `writeParallel` at
  `link/internal/ld/data.go:1171`) and dead-code flooding. No structural change that
  affects our notes.

### 6.6 Re-validated recommendations

Rank 1 - per-package checked interface cache - still stands, and the re-check
strengthens it: export data remains the package boundary, and its format has evolved
through five versions, so a versioned checked-interface cache is the right long-term
design. Ranks 2-5 and 7 are unchanged. Rank 6 is strengthened by the token-pool design.

| Item | go1.23.2 (body above) | go1.27.5 |
| --- | --- | --- |
| `Builder.Do` | `work/exec.go:72` | `work/exec.go:76` |
| `buildActionID` | `work/exec.go:237` | `work/exec.go:264` |
| compile `importcfg` | `work/exec.go:831-845` | `work/exec.go:867-890` |
| `useCache` | `work/buildid.go:429` | `work/buildid.go:436` |
| `-p` default | `cfg/cfg.go:82` | `cfg/cfg.go:87` |
| single `conf.Check` | `noder/irgen.go:95` | `noder/irgen.go:100` |
| concurrent file parse | `noder/noder.go:27-76` | `noder/noder.go:27-60` |
| SSA pass list | `ssa/compile.go:457-510` | `ssa/compile.go:457-520` |
| inline constants | `inline/inl.go:48-56` | `inline/inl.go:50-60` |
| escape call site | `gc/main.go:259` | `gc/main.go:294` |
| `writeParallel` | `link/internal/ld/data.go:1119` | `link/internal/ld/data.go:1171` |

---

## Appendix A - Go source map

| Topic | Path |
| --- | --- |
| Parallel action execution | `cmd/go/internal/work/exec.go:72-234` |
| Action graph / Action struct | `cmd/go/internal/work/action.go:80-117` |
| Action ID content | `cmd/go/internal/work/exec.go:237` |
| Build ID composition | `cmd/go/internal/work/buildid.go:80-124` |
| Cache reuse by build ID | `cmd/go/internal/work/buildid.go:429-500` |
| Tool ID via `-V=full` | `cmd/go/internal/work/buildid.go:145-200` |
| Content-addressed cache | `cmd/go/internal/cache/cache.go:26-40` |
| Cache trimming | `cmd/go/internal/cache/cache.go:320-378` |
| `-p` default | `cmd/go/internal/cfg/cfg.go:82` |
| Import config per package | `cmd/go/internal/work/exec.go:831-845` |
| Backend `-c` policy | `cmd/go/internal/work/gc.go:184-240` |
| Concurrent file parsing | `cmd/compile/internal/noder/noder.go:27-76` |
| Single type-check per package | `cmd/compile/internal/noder/irgen.go:95` |
| Unified IR pipeline | `cmd/compile/internal/noder/unified.go:187-204` |
| Export data format | `cmd/compile/internal/noder/writer.go` |
| Export data linking/dedup | `cmd/compile/internal/noder/linker.go:20-60` |
| Lazy export reader | `cmd/compile/internal/noder/reader.go:30-60` |
| Export data mmap | `cmd/compile/internal/noder/import.go:226-230` |
| Shapes and dictionaries | `cmd/compile/internal/noder/reader.go:157-210`, `885-930` |
| Shape package | `cmd/compile/internal/types/type.go:2021-2022` |
| Inlining budgets | `cmd/compile/internal/inline/inl.go:48-56` |
| Escape analysis design | `cmd/compile/internal/escape/escape.go:16-45`; call site `cmd/compile/internal/gc/main.go:259` |
| SSA pass list | `cmd/compile/internal/ssa/compile.go:457-510` |
| SSA pass ordering constraints | `cmd/compile/internal/ssa/compile.go:512-585` |
| Linear-scan regalloc | `cmd/compile/internal/ssa/regalloc.go:1-30` |
| Backend worker fan-out | `cmd/compile/internal/gc/compile.go:121-204` |
| Lazy module loading | `cmd/go/internal/modload/buildlist.go:320-345`, `cmd/go/internal/modload/load.go:40-55` |
| Link-time parallelism | `cmd/link/internal/ld/data.go:1119` (`writeParallel`), `cmd/link/internal/ld/deadcode.go` |

## Appendix B - odinc source map

| Topic | Path |
| --- | --- |
| Whole-program cache format | `src/driver/cache.odin:9-30` |
| Manifest validation | `src/driver/cache.odin:266-350` |
| Cache load/store | `src/driver/cache.odin:224-420` |
| Check pipeline / validation stamp | `src/driver/driver.odin:76-194` |
| Build pipeline / cache flow | `src/driver/driver.odin:325-525` |
| Incremental daemon | `src/driver/incremental.odin:1073-1421` |
| Per-proc recheck | `src/driver/incremental.odin:1327` |
| Per-proc emit replay | `src/driver/incremental.odin:1370-1395`; `src/backend/x64/emit_cache.odin:480-540` |
| Parallel parse pool | `src/packages/packages.odin:300-410` |
| Parallel rewrite | `src/packages/packages.odin:2740-2800` |
| Sema entry / session | `src/sema/sema.odin:26783-26805` |
| Reach loop | `src/sema/sema.odin:28763-28995` |
| Instantiation dedup | `src/sema/sema.odin:7502-7545` |
| Serial emission | `src/backend/x64/emit_cache.odin:480-540`, `module_emit.odin:17886` |
| SSA skeleton | `src/ir` |

## Appendix C - Measurement notes

- The bst profile and core:slice figures are the project's recorded measurements, as
  given. Timings on this machine on 2026-12-17 were noisier (bst warm total
  174-334 ms), and the cold first check spent 4713 ms in `sema bodies`.
- `tests/run.sh` sets `ODINC_NO_CACHE=1` (`tests/run.sh:8`), so differential stdlib
  suites pay full stdlib body checking every run. Any package-interface cache
  recommendation must account for that harness setting.
- Percentages in section 3 are derived from the 126-140 ms bst total; they are
  estimates of recoverable time, not measured wins.
