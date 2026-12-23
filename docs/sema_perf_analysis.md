# Why odinc's sema is slower than the oracle's — measurement and root causes

Date: 2026-12-21. Tree: odinc `32f5aa3` (branch `analysis/sema-perf`, analysis only,
no source changes). Oracle: `/home/server/code/Odin/odin` (`dev-2026-12:210bf08f5`).
odinc binary used for all numbers below: a **-o:speed** build in the worktree
(`./build.sh speed`, 7.2 MB) — *not* the minimal binary the bst gate measures.
All profiles (`perf record`) are from that same speed binary; the oracle binary is
unstripped, so its symbols resolve too.

Machine note: this box was shared and loaded throughout (load average 5–12 on
8 cores, other agents building/testing concurrently), so absolute wall times vary
run to run by up to 2×. All wall numbers are therefore **best-of-N interleaved A/B**
(odinc/oracle alternating order), and **`perf stat` instruction counts are the
primary metric** — they are load-independent (verified: oracle threaded vs
`-no-threaded-checker` instruction counts agree within 2%, see §2).

## 1. Workloads and headline ratios

Commands (cold odinc: `ODINC_NO_CACHE=1`, `ODIN_ROOT=/home/server/code/Odin`;
oracle has no cache in `check` mode):

| workload | odinc | oracle |
|---|---|---|
| bst | `odinc check tests/src/bst.odin -show-timings` | `odin check tests/src/bst.odin -file -show-timings -show-more-timings` |
| hello+fmt | `odinc check hello.odin -show-timings` (hello imports `core:fmt`, prints) | same with oracle flags |
| slice | `odinc check slice.odin -show-timings` | same with oracle flags |

`slice.odin` is the official `tests/core/slice` suite merged into one file with
`tools/mk_official_test.py` (the harness `tools/ssa_bench.sh` uses), checked as a
plain program by both compilers — not `odin test` mode. Note the semantic
difference this creates: since round 57 odinc's `check` checks the **whole entry
package** but only *reachable* imported bodies, while the oracle additionally runs
its escape analysis over checked bodies (≈15% of its slice time, §3) which odinc's
checker does not do at all in `check` mode. The instruction ratio below therefore
*understates* odinc's per-unit checking overhead; excluding oracle escapes, the
slice work ratio is ≈3.9× rather than 3.28×.

| workload | wall best-of-N odinc | wall best oracle | wall ratio | instructions odinc | instructions oracle | instr. ratio |
|---|---:|---:|---:|---:|---:|---:|
| bst (N=7) | 128.2 ms | 106.8 ms | **1.20×** | 673.8 M | 1121.9 M | **0.60×** |
| hello (N=7) | 123.0 ms | 99.6 ms | **1.24×** | 673.4 M | 1118.9 M | **0.60×** |
| slice (N=3) | 4856 ms | 534.2 ms | **9.09×** | 22 494.9 M | 6857.3 M | **3.28×** |

Wall rounds (ms): bst odinc 129.6/131.1/128.2/133.4/145.7/159.7/133.8 vs oracle
114.5/108.4/111.0/110.9/112.9/106.8/109.0; hello similar spread (one 313 ms odinc
and two ~270 ms oracle outliers under load spikes); slice odinc 4856/9668/10398
vs oracle 534/545/1304.

Warm-cache odinc (interface cache on, the default): bst best ≈108 ms (26 iface
hits, `ast_reach` drops 20→7.6 ms), hello ≈89.5 ms. Cache helps small workloads
~15%; cold numbers are used below per protocol.

**The bst/hello result is the surprise:** odinc executes *40% fewer instructions*
than the oracle on both small workloads (both are dominated by parsing/checking
the same `core:fmt`+runtime import graph, which the oracle does *more* of), yet
still loses on wall clock. §2 shows that deficit is entirely parallelism + fixed
costs, not sema work per se. The real sema gap is slice-scale work (bodies).

## 2. The parallelism control: oracle `-no-threaded-checker`

The oracle checks procedure bodies on its global thread pool
(`check_procedure_bodies`, `/home/server/code/Odin/src/checker.cpp:7366`, worker
`check_procedure_bodies_worker_proc` at `:7295`; `-no-threaded-checker` forces
`thread_count = 1` at `:7370-7372`). Re-running the oracle with that flag:

| workload | oracle wall (threaded checker) | oracle wall (`-no-threaded-checker`) | parallelism gain | oracle instr. (ST) |
|---|---:|---:|---:|---:|
| bst | 106.8 ms | 219.8 ms | 2.06× | 1101.9 M |
| hello | 99.6 ms | 239.7 ms | 2.41× | — |
| slice | 534.2 ms | 2024.7 ms | 3.79× | 6697.1 M |

Consequences:

- bst/hello: odinc (128 ms) is **faster than the single-threaded-checker oracle
  (220 ms)**. Its wall deficit vs the threaded oracle is parallelism, full stop.
- slice: odinc/oracle-ST wall ratio is 4856/2025 = **2.40×**, while the
  instruction (work) ratio is 22495/6697 = **3.36×**. I.e. of the 9.09× wall gap,
  ~3.8× is the oracle's parallel body checking that odinc does not have, and the
  remaining ~3.4× is genuinely more work per checked body (§4, cause 1–2).
  odinc's sema is entirely single-threaded — the body loop is a plain queue drain
  (`src/sema/sema.odin:48254`); only package *parsing* is parallel (7 workers,
  `src/packages/packages.odin:573`).

## 3. Phase breakdown (`-show-timings` / `-show-more-timings`)

### slice — bodies are 96.5% of odinc's time

odinc (one run, total 10 217 ms under load; proportions are stable across runs):

| phase | ms | % |
|---|---:|---:|
| parse (entry file) | 11.9 | 0.1 |
| packages: discover / parse / symbols / rewrite / merge | 120.1 / 64.1 / 3.7 / 15.2 / 2.7 | 2.0 |
| sema names / array_lengths / placeholders | 9.7 / 10.7 / 0.7 | 0.2 |
| sema decls / array_lens / layout / const_eval | 21.3 / 3.3 / 16.8 / 10.8 | 0.5 |
| sema enums / templates | 1.4 / 1.0 | 0.0 |
| sema ast_reach | 32.9 | 0.3 |
| sema signatures / globals / proc_prep | 14.0 / 4.3 / 4.8 | 0.2 |
| **sema bodies** | **9856.7** | **96.5** |

Oracle same workload (run total 1202.9 ms): parse files 72.4 (6.0%), check groups
(build 6.8 + check 41.5), **check procedure bodies 827.6 (68.8%)**, check escapes
185.6 (15.4%), minimum-dependency-set 21.6, everything else <11 ms combined.
Odinc has no escapes phase; excluding it, oracle bodies+groups ≈ 876 ms vs
odinc bodies 9857 ms in the same load window.

### bst / hello — fixed whole-program phases dominate odinc

odinc bst (total 137.6 ms run): parse 0.2; packages discover **28.5**, parse 15.1,
symbols 2.5, rewrite 6.9, merge 1.8; sema names 4.4, array_lengths 4.4, decls 10.8,
layout 7.7, const_eval 5.4, ast_reach **20.5**, signatures 8.7, bodies **1.0**.
Hello is the same shape (discover 32.1 of 116.6 ms). Oracle bst (82.2 ms run):
init (thread pool + universal + proc queues) ≈8.4, parse 26.3, groups 14.5,
bodies 17.8, escapes 6.4. Here odinc's bodies are trivial (reachable-only imports
+ 164-line entry file) — the gap is the fixed phases at the left of the table:
`packages discover` runs on every cold check (and still costs 13–39 ms warm),
`ast_reach` builds three name indexes over *all* flattened procs before any body
is checked, and decl registration is ~10 sequential whole-program passes
(names → array_lengths → placeholders → decls → array_lens → layout → const_eval
→ enums → templates → signatures → globals). The oracle collects declarations
during parsing (`check_collect_package_entities_worker_proc`,
`/home/server/code/Odin/src/main.cpp:4880`) and has no reachability pre-pass;
reachability emerges from its checking queues.

## 4. Profiles (`perf record -g -F 999`)

odinc profiles: speed binary, `perf record` over one slice check (6919 samples)
and 25 bst checks in a loop. Oracle: one slice check (3599 samples), 15 bst checks.
Flat (self) time, `--no-children`. Kernel `[unknown]` samples (~3–12%) are
syscall/context-switch time under load and are excluded from comparisons.

### odinc, slice — two name-scanning helpers are 35% of everything

| % | symbol |
|---:|---|
| 20.92 | `sema::strings_contains` |
| 14.00 | `sema::is_nested_decl_name` |
| 13.92 | `sema::check_expr_impl` |
| 4.78 | `sema::find_global` |
| 1.80 | `arena::arena_proc` |
| 1.62 | `sema::find_proc_or_runtime` |
| 1.31 | `__$hasher$$string` |
| 1.24 | `__$map_get$$map[string]int` |
| 1.08 | `sema::inline_walk_expr` |
| 0.95 | `sema::check_stmt` |
| 0.90 | `sema::force_local_const_entry` |
| 0.82 | `__memmove_avx_unaligned_erms` (libc) |
| 0.79 | `sema::nested_name_matches` |
| 0.74 | `runtime::string_eq` |
| 0.70 | `types::find_by_suffix` |
| 0.63 | `sema::scopes_lookup` |
| 0.62 | `sema::find_proc_group_index` |
| 0.60 | `strtab::get` |

### oracle, slice — diffuse, no hotspot above 5.6%

| % | symbol |
|---:|---|
| 5.57 | `clone_ast` |
| 5.19 | `add_type_and_value` |
| 3.32 | `check_expr_base` |
| 3.11 | `find_or_generate_polymorphic_procedure` |
| 2.94 | `scope_lookup_parent` |
| 2.33 | `arena_alloc` |
| 1.86 | `is_type_polymorphic` |
| 1.73 | `escape_scan` |
| 1.66 | `check_ident` |
| 1.10 | `string_interner_insert` |

### bst (both diffuse; fixed costs spread over lexer/parser/packages)

odinc: `const_env_find_ast_proc` 5.50, `lexer2::lex_tokens` 5.07,
`packages::rewrite_expr` 2.41, `sema::check_impl` 2.16, `__$hasher$$string` 1.57,
`sema::ast_reach_expr` 1.21, `find_global` 0.94.
Oracle: `tokenizer_get_token` 5.38, `string_interner_insert` 2.67,
`add_type_and_value` 2.97, `scope_lookup_parent` 2.10, `arena_alloc` 2.13.

Binary evidence for bounds checks: disassembling `sema::check_expr_impl` in the
speed binary shows **162 call sites** to
`runtime::bounds_check_error_with_context.handle_error` and 22 to
`slice_handle_error_with_context`, plus 419 `runtime::string_eq` sites and 122
`runtime::mem_free_with_size` sites (the `defer delete` in speculative paths).

## 5. Ranked causes

Separation used below: **algorithmic** = extra passes/scans/retries the oracle
does not perform (cost grows superlinearly or with program size); **constant
factor** = same work, slower primitive (hashing, allocation, bounds checks).

### 1. (Algorithmic — dominant on slice) Linear miss-fallback scans over whole-program name tables, classifying every candidate name by substring search

Evidence: `strings_contains` 20.92% + `is_nested_decl_name` 14.00% +
`find_global` 4.78% + `find_proc_or_runtime` 1.62% + `nested_name_matches` 0.79%
≈ **42% of all slice samples**. The flattened slice program contains several
thousand procedures (the *direct* imports alone declare ~2388 procs:
core:os ~947, core:mem ~207, … plus transitive fmt/testing/runtime graph), so
each O(n) scan costs O(10³–10⁴) with a string operation per element:

- `find_proc_or_runtime` (`src/sema/sema.odin:10004`): on a name miss it scans
  **all** `program.procs`, computing `declared_base_name` (a '$'-scan) per proc.
  Called from `proc_value_index` (`:10055`, speculative const-eval probes — most
  idents are *not* procs, so the miss path is the common path), ident checking
  (`:26701`) and global-init handling (`:47182`). The program already has the
  right index — `proc_base_index` (unique base name → idx, `-1` if ambiguous),
  built at `:46425` and used in exactly one place (`:32628`) — this proc doesn't
  use it.
- `find_global` (`:1189`): on miss with a '$'-less name, scans all globals the
  same way.
- `force_local_const_entry` (`:37606`): for every Ident-valued local const
  (round-57 forced resolution), scans **all** `ast_file.procs` calling
  `is_nested_decl_name` on each.
- Template-nested scan (`:30996`): per ident argument, scans all templates
  calling `is_nested_decl_name` + `nested_name_matches`.
- `local_is_nested_proc` (`:16565`), overload scoring loop (`:32808`, iterates
  all procs per suffixed/group call, membership via inner linear scan), and
  `const_env_find_ast_proc` (`:3726`, linear scan until 64 lookups trigger index
  build; 5.50% — the top symbol — on bst).
- The classifier itself is expensive: `is_nested_decl_name` (`:16596`) runs
  `strings_contains(name, "__odinc_nested_")` (`:42208`, a memchr-loop substring
  search) *and* a byte loop hunting `"$nested"`. Mangled names are full of '$'
  separators, so `strings_contains(name, "$nested")` (`find_const_at`, `:1116` —
  executed before *every* const-index map probe) finds a candidate at nearly
  every '$' and byte-compares each time. The oracle never classifies names at
  lookup time: nested-ness is structural (scope parentage), names are interned
  u32 ids (`/home/server/code/Odin/src/string_interner.cpp:8-12`), and scope
  lookup is `scope_map_get` comparing stored u32 hash + u32 id
  (`/home/server/code/Odin/src/checker.hpp:478-504`) — `scope_lookup_parent` is
  2.94% of the oracle profile vs ~42% for the equivalent odinc family.

Fix sketch: (a) make `find_proc_or_runtime`/`find_global` consult a base-name
index (extend `proc_base_index` semantics; add `global_base_index` built beside
`global_index` at `:46799`); (b) record nested/has-dollar flags on AST decls where names are minted
(`__odinc_nested_` names originate in `src/parser2/lower_arena.odin:167`;
package-mangled `$` names in the packages rewrite pass,
`src/packages/packages.odin:3174ff`), and replace
`strings_contains`/`is_nested_decl_name` at lookup sites with the flag;
(c) iterate `group_members` directly in the scoring loop at `:32808`.
Upside: 25–40% of slice check time (≈1.2–2.0 s of the 4.86 s best), ~5% bst.
Risk: low–medium — the indexes already exist with the right ambiguity semantics
(unique-match-or-nothing); flags must be set at every mangling site (packages
rewrite, lazy materialization, session import) or lookups silently change.
Guard with the e2e suite + a slice timing re-check.

### 2. (Algorithmic/wall) No parallel body checking

Evidence: §2 — oracle threaded vs single-threaded checker differs 3.79× on slice
wall with identical instruction counts; odinc's body loop (`:48254`) is
sequential, its only parallelism is 7 parse workers (`packages.odin:573`).
This is 3.79× of the 9.09× slice wall ratio and *all* of the bst/hello wall
deficit (odinc does 0.60× the oracle's work there).

Fix sketch: oracle-style — per-thread `Checker` instances over `reach.queue`,
types table read-mostly during bodies (signatures/layouts already complete),
per-procedure outputs appended under a lock or merged. Upside: up to ~2.5× slice
wall on a quiet 8-core box (bodies are 96.5% of check; ~0× on bst where bodies
are 1 ms). Risk: **high** — checker state is one big mutable structure (global
maps in the type table, `active_ast_file`, cross-check caches at `:44730`);
odinc's own history (heap-corruption bugs from shared tables) says this needs a
careful audit. Strategic, not quick.

### 3. (Algorithmic — dominant on bst/hello) Fixed whole-program pre-passes the oracle doesn't have

Evidence: §3 bst table. `packages discover` (`src/packages/packages.odin:1901`,
reads + `scan_source_meta`s every file in every imported package) costs
28.5 ms cold / 13–39 ms warm on bst — the single biggest fixed cost, paid on
every small check. `compute_ast_reachable` (`src/sema/sema.odin:43006`, phase
timing at `:46419`) builds three strtab indexes over all flattened procs plus a
worklist walk (20.5 ms cold bst; 7–8 ms with iface hits because skipped packages
contribute no procs). Then ~10 sequential decl passes (each O(decls)) precede
bodies; the fixpoint loops inside them (`:45189` placeholders with an inner
`len(consts)+1` alias pass, `:1713` `retry_alias_candidates`, `:19224`
`eval_array_len_consts`, `:45493` array_lens, `:45836` layout) are *not* hot on
slice (decls+layout+const_eval = 0.5%) but the passes themselves are the bst
cost. The oracle folds decl collection into parsing and discovers reachability
through its checking queues — no equivalent phases exist.

Fix sketch: cache discover results (directory listings + scanned import lists)
in the cache dir keyed by directory mtimes; build the ast_reach indexes during
the packages merge pass (one walk, reused by signatures); merge `names` +
`array_lengths` walks. Upside: bst/hello 25–40% of total (≈30–45 ms), slice <2%.
Risk: low for the discover cache; medium for folding ast_reach (lazy-body
materialization ordering is subtle, see `:46390ff`).

### 4. (Constant factor) `check_expr_impl` and friends run with bounds checks on

Evidence: `check_expr_impl` spans `:25976–37231` (~11 255 lines, one proc plus
anonymous inner procs) and carries **no** `#no_bounds_check`; neither do
`check_stmt` (`:39069`) or `const_eval_expr` (`:5256`). The `#no_bounds_check`
on `check_impl` (`:44715`) does not propagate to callees in Odin — only 29 procs
in the file have it, mostly leaf helpers. Disassembly of the speed binary:
162 bounds-check error call sites inside `check_expr_impl` alone. Self time
13.92% (slice) includes this branch+setup overhead on every indexing operation
in the hottest proc in the compiler.

Fix sketch: `#no_bounds_check` blocks (block-level attribute) around the
index-heavy sections, or on the few hot procs wholesale. Upside: est. 3–8% of
slice bodies. Risk: medium — a checker bug becomes a segfault instead of a
panic; given odinc's history of memory-corruption bugs found *by* bounds checks
(AGENTS.md notes several), block-scoped application on proven-hot, simple loops
is preferable to proc-wide.

### 5. (Algorithmic) Speculative re-checking in call resolution

Evidence: in the proc-group/overload path (`:32665ff`) arguments are checked,
then brace-literal arguments are **re-checked per candidate** (`:32690ff`),
a fallback scoring loop re-scores (`:32744`), the main scoring loop scans all
procs (`:32808`, see cause 1) with a per-argument template scan (`:32925ff`)
and re-checks generic-proc arguments against candidate types (`:32960ff`);
`clone_expr` (`:24183`) deep-copies expression trees for speculative coercions.
This is all inside `check_expr_impl`'s 13.92% self time and is not separately
attributed by the flat profile. The oracle resolves calls against the chosen
entity's type directly and materializes poly specializations without
per-candidate rechecks of this form (`find_or_generate_polymorphic_procedure`,
3.11% of its profile, is its equivalent hotspot and is still 7× smaller than
odinc's name-scan family).

Fix sketch: memoize (arg expr ptr, candidate type id) → compat score within one
call resolution; only recheck candidates that survive scoring; iterate
`group_members` (cause 1c). Upside: est. 2–5% on slice. Risk: medium — overload
tie-breaking order is oracle-matched behavior (round 53/54 work); any change
needs the langtest sweep.

### 6. (Constant factor) String-keyed maps without interning — *hypothesis mostly refuted for the current tree*

Evidence: `__$hasher$$string` 1.31% + `__$map_get$$map[string]int` 1.24% +
`string_eq` 0.74% + `strtab::get` 0.60% + `map_set` 0.46% ≈ **4–5% combined** on
slice — real, but an order of magnitude below cause 1. (The "~26% map hashing"
figure in AGENTS.md predates the current tree; on today's code the map-miss
*fallbacks* that hashing leads into — cause 1's linear scans — were the actual
cost, and still are.) Secondary factor: `types.find_named`
(`src/types/types.odin:921`) probes up to three string maps sequentially
(aliases → named_ids → suffix_ids), and `find_by_suffix` (`:856`) is a linear
scan over all types (0.70% slice). The oracle hashes each identifier once at
intern time (`string_interner_insert`, 1.10% of its profile) and thereafter
compares integers.

Fix sketch: intern identifiers in lexer2 (name → small integer id + cached
hash), key strtabs by id; cheap interim step: single-probe `find_named` by
merging alias entries into `named_ids`. Upside: 2–4%. Risk: high (touches every
name string in ast/sema/types). Do only after cause 1.

### 7. (Constant factor) Per-node allocation through the allocator vtable

Evidence: `new_expr`/`new_stmt` (`:21263`, `:21298`) allocate one checked node
per call via `new()` (context-allocator vtable call + zeroing); 221
`defer delete` sites in `sema.odin`; 122 `mem_free` call sites in
`check_expr_impl`. Mitigating factor: the driver wraps the whole check in an
arena (`src/driver/driver.odin:436,976`), so these are bump allocations —
`arena_proc` is 1.80% vs the oracle's `arena_alloc` 2.33%, i.e. parity.
Upside from per-proc block allocation: 1–2%. Risk: low. Not worth doing before
causes 1–4.

## 6. Recommended order of attack

1. **Cause 1** (base-name indexes + nested flags + member-list scoring): removes
   ~35–40% of slice samples; localized, indexes already exist. Re-profile after.
2. **Cause 4** (bounds-check blocks in `check_expr_impl` hot sections): quick,
   measurable with `perf stat` on slice.
3. **Cause 3** (discover cache, ast_reach fold): the bst/hello gate (discover is
   13–39 ms of every small check, cache or not).
4. **Cause 5** (score memoization): small, but do it with cause 1's scoring-loop
   rewrite since they touch the same code.
5. **Cause 2** (parallel bodies): the only remaining big wall factor on slice
   (~3.8×), but high-risk; revisit once 1–4 land and the profile is diffuse.
6. Causes 6–7: constant-factor polish; interning is a project, not a patch.

Expected combined effect of 1+3+4+5 on slice: check wall 4856 ms → roughly
2.6–3.2 s (instruction ratio vs oracle ≈1.9–2.3×), still behind on wall until
cause 2. On bst: ≈128 ms → ≈90–100 ms cold, i.e. at oracle parity *without*
needing threads, and comfortably inside the 150 ms gate on a loaded box.

Note on priorities: AGENTS.md records a user decision (2026-12-18) to stop
perf work on lexer/parser/sema after in-flight rounds. This analysis supplies
the evidence; acting on it is the user's call.


## Outcomes (landed)

Three of the ranked causes were implemented and merged (each with
byte-identical output binaries and a green suite):

- **Cause #4 (bounds checks)** - `f214db2`, `e8533bc`: `#no_bounds_check` on
  `check_expr_impl` and six hot leaf helpers. Slice instructions -0.44%
  (the removed checks were mostly cold branches; smaller than estimated).
- **Cause #3 (fixed pre-passes)** - `3462f49`, `a7877f8`: package file
  read+scan parallelized over the existing parse pool, dual fingerprint in
  one pass, memoized abs-path resolution, `ast_reach` index/seed passes
  fused, single-probe name registration. Discover wall -25-30% on bst;
  instructions neutral.
- **Cause #1 (name-scan fallbacks)** - `bf4c57d`..`061bd29`: declared-base
  proc/global indexes behind `find_global`/`find_proc_or_runtime`, template
  scan indexes (nested/candidate/suffix/runtime), sorted group-member
  snapshot in overload scoring, per-file nested-proc index, shared-state
  index holders across `Checker` copies. Slice check instructions
  20.77B -> 7.01B (-66%); bst -4%.

Final merged-tree measurement (`-o:speed` odinc, oracle binary,
instructions:u via perf stat, `ODINC_NO_CACHE=1`):

| workload | odinc | oracle | ratio |
| --- | --- | --- | --- |
| bst check instructions | 454M | 918M | **0.49x** |
| bst check wall (best of 5) | 116 ms | 103 ms | 1.13x |
| core:slice check instructions | 6.94B | 5.91B | 1.17x (was 3.28x) |

Remaining known gaps: cause #2 (parallel body checking - the oracle's
threaded checker is worth ~3.79x wall on slice; odinc slice wall ~2.1s is
now at parity with the oracle's single-threaded-checker control, 2025ms)
and cause #5 (speculative re-checking in overload scoring, est. 2-5%).

Round three (bst fixed costs) - `25a19678`, `8822a64e`: the const interpreter's
per-file proc index was stored in `Const_Env`, which is copied per declaration,
so its "build after 64 scans" heuristic never fired (517 lookups = 517 full
linear scans of 4502 procedures): the index is now shared across env copies.
The rewrite phase's global symbol mutex is sharded by package index. bst
instructions 462.3M -> 401.5M, wall best 116.8 -> 102.1 ms (oracle 99.5 ms);
decls phase 11.5 -> 2.3 ms, array_lengths 4.0 -> 2.3 ms, rewrite 5.8 -> 4.6 ms.
Output binaries byte-identical.

## Round four: huge pages, dead token hashing, and a suffix memo

Date: 2026-12-22/23. Tree: `perf/sema` from `a5307f6f` plus `7d146018`,
`a090a0cb`, `77a2358f`. Numbers: `-o:speed` compiler unless stated,
`ODINC_NO_CACHE=1`, `ODIN_ROOT=$HOME/code/Odin`, 16-core box.

Environment note: perf call graphs are blocked on this box now
(`perf_event_paranoid=2`, no CAP_PERFMON), so the profiles are flat self time
from `perf record -e cycles:u` plus full callgrind runs
(`valgrind --tool=callgrind`). Callgrind could not name most functions of the
PIE itself; the recorded addresses were mapped back through `nm` and the load
bias, which is exact (totals agree with perf within 2%: bst 544.7M vs 534.4M
instructions at baseline).

### Baseline profile (callgrind self time, top symbols)

| bst % | OLS % | symbol |
|---:|---:|---|
| 19.81 | 14.78 | `packages::fingerprint_add_bytes` |
| 8.61 | 6.43 | `lexer2::lex_tokens` |
| 3.18 | 3.16 | `sema::check_impl` |
| 2.78 | 2.44 | `__$hasher$$string` |
| 2.33 | 1.78 | `packages::scan_source_meta_impl` |
| 2.23 | 2.22 | `__memcpy_avx_unaligned_erms` |
| 2.04 | 1.91 | `__$map_get$$map[string]int` |
| 1.90 | 1.42 | `packages::parse_pending_file` |
| 1.52 | 1.30 | `parser2::parse_ident` |
| 1.48 | 3.19 | `arena::arena_proc` |
| 1.15 | 0.84 | `__memchr_avx2` |
| 1.08 | 0.97 | `packages::rewrite_expr` |
| 1.27 | | `types::find_by_suffix` (OLS only) |
| (544.7M) | (1536.7M) | total instructions |

bst phases at baseline: discover 21.0 ms, parse 19.6, rewrite 5.0, `ast_reach`
18.1, signatures 6.8, names 5.0, all others < 4 (total 102.9 ms).

### Fixes

**`7d146018` packages: skip token code identity when no manifest consumes
it.** The parse workers hashed every file's full token stream (kind byte +
text per token; 20% of the bst check) unconditionally, but `pf.code_id` is
only read to fill `Manifest_Paths.code_ids`, which exists only when the
driver requests a manifest (build caching). Gated on that.
bst 534.4M -> 416.3M instructions (-22.1%), OLS 1516.5M -> 1267.4M (-16.4%).

**`a090a0cb` arena: huge-page backing with geometric block growth.** A
compiler run touches hundreds of MB of fresh arena memory and a 1 MiB block
can never be backed by a huge page, so blocks grow 1, 2, 4, 4 MiB (capped - a
huge page is faulted whole) and 2 MiB+ blocks ask for `MADV_HUGEPAGE` (a
no-op where THP is unavailable). bst check minor faults 45.8k -> 24.0k,
system time 0.11 s -> 0.06 s, RSS 187 -> 218 MB, bst task-clock 236 -> 168 ms.
Same commit: `Type_Info` by reference in `find_runtime_context`, one scope
lookup instead of two in `ast_multi_call_count`, and the per-argument default
fill's `$Source_Code_Location` probe memoized on the type-table length (it
was an O(types) scan per defaulted argument).
OLS 1265.9M -> 1257.9M instructions.

**`77a2358f` types: memoize find_by_suffix on the type-table length.** The
linear name-tail scan is O(types) per query and most queries miss entirely
(`"$Allocator"` when the allocator is an unnamed proc type), so thousands of
cheap memcmps repeated per expression. Hits and misses are both memoized;
ids are append-only, so any added type clears the memo.
OLS 1257.9M -> 1244.8M instructions (-1.0%).

Rejected by measurement (reverted, not in the tree): a cached hash per
`Scope_Entry` (hashing up front costs more than the short scan it filters:
`sema::scopes_lookup` 9.1M -> 14.0M instructions on OLS) and a `suffix_ids`
probe in `find_by_suffix` (that index is "unique or ambiguous" and never hit
on either workload).

### Final

| workload | baseline | final | delta |
|---|---:|---:|---:|
| bst check instructions (perf) | 534.4M | 415.6M | **-22.2%** |
| bst check wall, cold, median of 5 interleaved (speed) | 87 ms | 67 ms | **-23%** |
| bst check wall, minimal binary | - | 97 ms cold / 61 ms warm | gate 150 ms |
| OLS check instructions (perf) | 1516.5M | 1244.8M | **-17.9%** |
| OLS check wall, median of 3 interleaved (speed) | 308 ms | 241 ms | **-22%** |

Output binaries byte-identical to the pre-change compiler: bst
`bbb22109...`, OLS `4945e6ce...` (sha256). `odin test src/sema` 57/57,
`odin test src/types` 22/22, `tests/e2e.sh` green.

## Round five: probe halving, allocator churn, and name-scan micro-work

Date: 2026-12-23. Tree: `perf/sema2` from `0631de02` (main). Numbers:
`-o:speed` compiler, `ODINC_NO_CACHE=1`, `ODIN_ROOT=$HOME/code/Odin`, 16-core
box. Baseline at `0631de02`: **bst 418.7M / OLS 1261.4M instructions**
(`perf stat -e instructions:u`; runs are within 0.02%).

### Baseline profile (callgrind self time, top symbols)

Callgrind totals match perf exactly (`cg_agg` over
`valgrind --tool=callgrind`): bst 428.9M, OLS 1281.5M.

| bst % | OLS % | symbol |
|---:|---:|---|
| 10.94 | 7.71 | `lexer2::lex_tokens` |
| 4.05 | 3.78 | `sema::check_impl` |
| 3.64 | 3.01 | `__$hasher$$string` |
| 2.96 | 2.13 | `packages::scan_source_meta_impl` |
| 2.80 | 2.24 | `__memcpy_avx_unaligned_erms` |
| 2.66 | 2.32 | `__$map_get$$map[string]int` |
| 1.93 | 1.56 | `parser2::parse_ident` |
| 1.80 | 3.80 | `arena::arena_proc` |
| 1.46 | 1.00 | `__memchr_avx2` |
| 1.37 | 1.17 | `packages::rewrite_expr'2` |
| | 3.51 | `sema::check_expr_impl'2` |
| | 1.42 | `runtime::mem_alloc_bytes` |

Ranked sema-owned findings by callgrind inclusive cost on OLS: the
string-keyed map family (`hasher` + `map_get`/`map_set`/`strtab` probes) is
~8.5%, led by `types.find_named`/`find_named_exact` (~2.1%, up to 5 hashes of
the same name per type name resolved), `int_subst_pos` (0.5%) and
`eval_array_len_consts` (0.4%); `arena_proc` is 3.8% with 965k calls
(615k allocs, 71k resizes, 277k no-op frees); the `ast_reach` walk is ~4.4%;
the checked-tree inliner ~2.4%; `check_impl`/`check_expr_impl` self 9%.

### Fixes (one measurement per batch)

**`270d8095` arena: extend the most recent allocation in place on resize.**
A growing resize whose old block ends exactly at the bump pointer is
extended instead of allocating and copying the old buffer. Batch 1 (with the
two sema fixes below): OLS 1261.4M -> 1251.3M (-0.8%), bst unchanged.

**`a8d17955` sema, types, strtab: checker micro-optimizations.**
- `strtab.set_if_absent`: one probe for the get-then-set insert pattern
  (previously two hashes of the key). The per-file AST proc index, the
  when-cycle name index and the ast_reach prefix-name map moved from
  runtime maps to `strtab`, and the proc-index inserts use one probe.
  bst 416.0M -> 409.7M (-1.5%), OLS 1248.5M -> 1237.3M (-0.9%) - the largest
  single batch.
- `inst_key` appends instead of resizing to the exact length per field:
  every field went through the allocator and copied the key built so far.
- `scopes_lookup` compares lengths inline before `string_eq` (the call, not
  the compare, was the cost); `callee_name_is_substed` returns early when no
  substitution is on the stack; `same_pkg_base_name` is one pass per name;
  `reserved_decl_name` rejects names without "context" in one pass;
  `is_plain_core_intrinsic_name` switches on length first. bst 418.7M ->
  416.0M (-0.6%), OLS 1251.3M -> 1248.5M (-0.3%).
- `types`: `find_runtime_context` memoizes a found Context;
  `find_by_suffix` keeps hits forever (ids are append-only and the scan
  returns the first match, so only a miss needs the count check; the old
  memo was cleared on every added type, which is most calls during body
  checking). OLS -0.03%; kept for the worst case, not the average.

### Final

| workload | baseline | final | delta |
|---|---:|---:|---:|
| bst check instructions (perf) | 418.7M | 409.25M | **-2.3%** |
| OLS check instructions (perf) | 1261.4M | 1236.1M | **-2.0%** |
| bst check wall, minimal binary, cold, 5 runs | - | 0.10 s | gate 150 ms |

Output binaries byte-identical to the pre-change compiler: bst
`146ca58bd8f3...`, OLS `74a77a20ca2b...` (sha256). `odin test src/sema`
58/58, `src/types` 22/22, `src/strtab` 2/2; `tests/run.sh`: e2e green and the
native spike ok (the only failing unit test is the LLVM scalar corpus shift
failure already recorded at main, `0631de02`).

Rejected by measurement (not in the tree): nothing this round - every batch
above was kept because it measured neutral or positive.

What is left is the same wall as round four: the remaining sema cost is
diffuse (no owned symbol above 0.5% after the map family), and the next
multi-percent step needs identifier interning (hash once per name) or
parallel body checking, both large and risky.

## Round six: strtab-owned indexes (interning the probe chains)

Date: 2026-12-23. Tree: `perf/sema2` from `a6fa3ec0`. Numbers: `-o:speed`
compiler, `ODINC_NO_CACHE=1`, `ODIN_ROOT=$HOME/code/Odin`, 16-core box.
Baseline on the pinned base commit (`a6fa3ec0`, the commit this branch was
rebased onto): **bst 409.25M / OLS 1236.4M instructions**
(`perf stat -e instructions:u`; runs within 0.02%).

Methodology note: compare against a **pinned** baseline commit, not against
whatever `main` is at measurement time. During this round a first comparison
against a compiler built from a later `main` showed a differing OLS output;
bisecting showed the difference came from a string-concat folding change
merged into main meanwhile, not from this branch. Rebuilt from `a6fa3ec0`
explicitly, the branch's output is byte-identical (below). Compiler build
directories also change the compiler binary (absolute source paths embedded)
but not its output, so directory differences alone are harmless.

### Baseline profile (callgrind self time, top symbols)

Callgrind totals match perf: bst 419.0M, OLS 1255.8M.

| bst % | OLS % | symbol |
|---:|---:|---|
| 11.20 | 7.87 | `lexer2::lex_tokens` |
| 4.14 | 3.87 | `sema::check_impl` |
| 3.13 | 2.59 | `__$hasher$$string` |
| 3.03 | 2.17 | `packages::scan_source_meta_impl` |
| 2.84 | 2.26 | `__memcpy_avx_unaligned_erms` |
| 2.18 | 1.90 | `__$map_get$$map[string]int` |
| 1.98 | 1.59 | `parser2::parse_ident` |
| 1.91 | 4.03 | `arena::arena_proc` |
| | 3.58 | `sema::check_expr_impl'2` |
| | 1.45 | `runtime::mem_alloc_bytes` |

The round-five `Name_Index` already collapsed the `find_named_exact` ->
`find_named` chain to one probe, but its strtab storage was still taken from
the ambient context allocator, and the substitution-stack indexes were still
runtime maps.

### Fixes

**`dbc56a40` strtab: own the table's allocator; strtab-backed substitution
indexes.** `Str_Table` now records the allocator its arrays came from (and
returns them there on destroy). The `Name_Index` lives as long as the type
table, but its storage used to come from whatever allocator was active at the
first lookup - in the daemon path a per-request arena. Pinning
`runtime.default_allocator()` for it fixes that lifetime, and removes the
arena's alloc-and-copy growth from the index: bst 409.25M -> 406.97M
(-0.56%), OLS 1236.4M -> 1221.5M (-1.20%).
Same commit: `int_subst_index`/`subst_index` (the substitution stacks'
name -> position hints) move from runtime maps to strtab tables behind a
shared pointer, preserving the map-header sharing the old fields had: one
hash per probe with the cheaper `str_hash`, and push is one `set` instead of
get+set. bst 406.97M -> 406.5M (-0.11%), OLS 1221.5M -> 1220.4M (-0.09%).

### Final

| workload | baseline | final | delta |
|---|---:|---:|---:|
| bst check instructions (perf) | 409.25M | 406.5M | **-0.67%** |
| OLS check instructions (perf) | 1236.4M | 1220.4M | **-1.30%** |
| bst check wall, minimal binary, cold | - | 0.11-0.13 s (best) | gate 150 ms |

Wall numbers were measured with load average 12-19 on 16 cores (other agents
building), so they are noisy (bst speed binary best-of-5: 0.14 s base vs
0.13 s final; OLS: 0.49 s vs 0.52 s best, within noise). Instruction counts
are the primary metric for this reason.

Output binaries byte-identical to the pinned baseline compiler (`a6fa3ec0`):
bst `ccbdb3bedf24...`, OLS `84c895d196ed...` (sha256). `odin test src/sema`
59/59, `src/types` 22/22, `src/strtab` 2/2; `tests/run.sh`: e2e green, native
spike ok (the only failing unit test is the LLVM scalar corpus shift failure
already recorded at main).

Where this leaves interning: the remaining `map[string]` probes live in
structures that are copied by value during a check (`Checker` is copied by
`scoped_expr_run`, `Table` by the driver), where a strtab's value-typed count
would desync from shared map headers - each would need the pointer-sharing
pattern used here, and the measured candidates are each worth <=0.15%. The
next multi-percent step is parallel body checking (explicitly out of scope
this round: determinism risk) rather than more interning.

## Round seven: OLS cold-build profile and the emitter analysis walks

Date: 2026-12-23. Tree: `perf/ols-build` from `563b7a51`. Workload: full OLS
build, `odinc build ~/code/ols/src -collection:src=~/code/ols/src
-no-bounds-check -o:speed -define:VERSION=dev`, `ODINC_NO_CACHE=1`
(`ODIN_ROOT=$HOME/code/Odin`). Numbers: `-o:speed` compiler unless stated.

### Baseline

2.378B instructions:u (`perf stat`; five interleaved runs within 0.05%), wall
0.79-1.97 s under load. The oracle on the same command spends 161.9B
instructions and 49-130 s - it is LLVM optimizing the 3,599-procedure program,
so it is a reference for the product claim ("odinc builds OLS ~50x cheaper"),
not a comparison target for this profile.

Phases (`-show-timings`, quiet run, total 1133.6 ms): load packages 111.1
(discover 65.2), sema 643.4 (ast_reach 93.8, signatures 47.7, **bodies 432.9**),
**emit 369.4**, link 7.5, write 0.9.

Callgrind self time by subsystem (2.431B Ir under valgrind, +2% vs perf):
x64 backend **31.0%**, sema 26.9, parser2 10.8, runtime+libc+arena 14.0,
lexer2 4.5, types+strtab 4.4, packages 3.5. Within the backend the
per-procedure analysis passes were the stand-out: `collect_reach_expr_backend`
(46M), `expr_contains_alloca` (42M), `collect_map_op_needs_expr` (27M),
`count_local_expr` (12M), plus `relax_and_patch_jumps`/`pos_map_pos` (80M
inclusive). Warm cache (default): first cached run 3.18B (includes cache
writes), then 0.73M per hit.

### Fixes (one commit: `7e84e84c`)

- `alloc_temp` probed `ODINC_DEBUG_FRAME` with `os.get_env` on every temp that
  overflowed the recyclable arena - 72k getenv calls per OLS build, each
  scanning the environment and cloning the value into the temp allocator.
  Cached per process now (the environment cannot change during a build):
  getenv+strncmp+lookup_env family -37M Ir.
- `emit_call` scanned every argument for an `#alloca` although `out_area`
  already means "the up-front scan found none anywhere in this body"; when it
  is true no argument can contain one, so the scan is skipped:
  `expr/stmt_contains_alloca` -43.6M Ir.
- `local_layout_order`'s use-count walk visits every node anyway, so it also
  reports whether the body has an `#alloca`; a second `stmt_contains_alloca`
  pass over the same tree is gone: -3.5M Ir net.
## Round eight: arena fast path, resumable suffix misses, empty-scan skips

Date: 2026-12-23. Tree: `perf/sema2` from `63ad6321` (main). Numbers:
`-o:speed` compiler, `ODINC_NO_CACHE=1`, `ODIN_ROOT=$HOME/code/Odin`, 16-core
box. Baseline: **bst 400.5M / OLS 1212.9M instructions**
(`perf stat -e instructions:u`; runs within 0.02%).

Interning is exhausted at the incremental level (round six): the remaining
`map[string]` probes live in structures copied by value during a check, where
a strtab's value-typed count would desync from shared map headers. This round
moved to the next measured items: arena churn, rescanning memos, and walks
that can never find anything.

### Baseline profile (callgrind self time, top symbols)

Callgrind totals match perf: bst 410.4M, OLS 1233.4M.

| bst % | OLS % | symbol |
|---:|---:|---|
| 11.43 | 8.01 | `lexer2::lex_tokens` |
| 4.22 | 3.93 | `sema::check_impl` |
| 3.09 | 2.21 | `packages::scan_source_meta_impl` |
| 2.92 | 2.30 | `__memcpy_avx_unaligned_erms` |
| 2.65 | 2.04 | `__$hasher$$string` |
| 2.02 | 1.62 | `parser2::parse_ident` |
| 1.93 | 4.05 | `arena::arena_proc` |
| 1.58 | 1.22 | `__$map_get$$map[string]int` |
| | 3.65 | `sema::check_expr_impl'2` |
| | 1.48 | `runtime::mem_alloc_bytes` |

### Fixes

**`034de3b5` types: resume find_by_suffix misses instead of rescanning.**
A memoized hit is permanent (ids are append-only, the scan returns the first
match); a miss now records how far it scanned and resumes there, so repeated
probes of an absent suffix cost only the newly added types. Same batch:
`type_expr_uses_poly` returns immediately when no polymorphic name is in
scope instead of walking the whole type-expression tree.
bst 400.5M -> 400.2M (-0.06%), OLS 1212.9M -> 1208.1M (-0.40%).

**`e712e77f` arena: keep the bump pointer and block end in the block
header.** The allocation fast path recomputed `base+used` (two adds and a
subtract) on every allocation; `cur`/`end` make it two adds.
bst 400.2M -> 399.75M (-0.11%), OLS 1208.1M -> 1205.1M (-0.25%).

**`df2e1827` sema, strtab: skip empty poly scans, one scope lookup, inline
strtab.get.** A call-resolution site probed the scope twice (existence, then
the index); one lookup keeps the index. `strtab.get` is force-inlined - it is
a small probe loop called from every hot name index.
bst 399.75M -> 399.9M (+0.04%), OLS 1205.1M -> 1203.2M (-0.16%); kept as net
positive (the bst delta is inside the run-to-run spread).

### Final

| workload | baseline | final | delta |
|---|---:|---:|---:|
| OLS build instructions:u, speed compiler | 2378.2M | 2294.5M | **-3.52%** |
| OLS build instructions:u, minimal compiler | 6466.6M | 6340.3M | **-1.95%** |

Output binary byte-identical to the baseline compiler's
(`4c905f0b22f7daf1...` sha256, `ols version dev` runs). The minimal compiler's
numbers are the e2e gate binary (no compiler-side optimization: more absolute
instructions, less relative headroom). `tests/run.sh`: e2e 1590 ok / 1 failed
(`check_bst_under_150ms` under load 7.5 - standalone best-of-5 0.10 s vs the
150 ms gate), unit failures only the known LLVM scalar corpus and one ir SSA
flake that passes standalone.

Observation (pre-existing at the baseline commit, not touched here): a build
with the disk cache enabled produces a different OLS binary than
`ODINC_NO_CACHE=1` even with an empty cache directory (text segment 0x4c5000
vs 0x503000); both binaries behave identically. Reproducible on bst too.
| bst check instructions (perf) | 400.5M | 399.9M | **-0.15%** |
| OLS check instructions (perf) | 1212.9M | 1203.2M | **-0.80%** |
| bst check wall, minimal binary, cold | - | 0.12-0.15 s (best 0.12) | gate 150 ms |

Wall under load average 8-14; instruction counts are the primary metric.

Output binaries byte-identical to a compiler built from the rebase base
(`63ad6321`): bst `3280d510fcb2...`, OLS `6c204135426e...` (sha256).
`odin test src/sema` 64/64, `src/types` 23/23, `src/strtab` 2/2. Full
`tests/run.sh`: e2e summary `1593 ok, 0 failed, 0 skipped, 0 quarantined -
PASS`; the suite's only unit failures were the LLVM scalar corpus shift
failure already recorded at main and one `ir.test_pair_values_differential`
build that exited 9 (SIGKILL, OOM under the suite's concurrent load) - that
test passes in isolation on both main and this branch.
