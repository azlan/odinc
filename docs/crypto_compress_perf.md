# crypto / compress runtime performance plan

Status note: both suites are *correct* under odinc (differential-tested
against the oracle); they are slow. This document records the plan to close
the runtime gap. It does not change any defaults.

## Baseline facts

| suite | odinc | oracle | ratio |
| --- | --- | --- | --- |
| core:crypto (official tests, chunked) | ~330 s | ~42 s | ~8x |
| core:compress (official tests) | ~3.6x slower per test | 1048 s total (harness timeout) | ~3.6x |

Both binaries run the same Odin source; the difference is generated-code
quality. The oracle compiles with LLVM at an optimized level. odinc's default
backend is the direct x64 emitter: a non-optimizing stack machine where every
local lives in a stack slot and is spilled after each operation.

## Where the time goes (hypotheses, to be confirmed by profiling)

The hot paths are bit readers/writers, Huffman code construction, CRC table
lookups, memcpy-style loops, block-cipher rounds, hash mixers and big-integer
helpers. All are tight loops built from:

- tiny procedures (`#force_inline` helpers) that are real calls in
  `-o:minimal` builds;
- repeated slice-header loads (`s.len`, pointers) that are never kept in
  registers;
- bounds checks on every indexed access;
- shifts/masks/multiplies with no strength reduction or CSE;
- byte/word swaps and table lookups with no addressing-mode folding.

## Measurement harness (phase 0 - do this first)

The machine is shared, so wall time is not an arbiter. Use:

```sh
# build the suite binary both ways
ODIN_ROOT=/home/server/code/Odin ./bin/odinc build <suite> -o /tmp/crypto_direct
ODIN_ROOT=/home/server/code/Odin ./bin/odinc build <suite> -o /tmp/crypto_ssa -backend:ssa
perf stat -e instructions:u -r 5 /tmp/crypto_direct
perf record -g -- /tmp/crypto_direct
```

Record for each suite: retired instructions, top-20 self-cost procedures,
and the per-procedure direct-vs-SSA instruction delta for the hot set.
Also confirm the oracle harness's build mode (`-o:speed` vs debug): if the
official suite is built at `-o:speed` and odinc is measured at `-o:minimal`,
part of the ratio is a build-mode handicap and the comparison must be
like-for-like.

## Workstreams, ranked by expected payoff

### 1. SSA backend for the hot procedures (cheapest experiment)

Linear-scan regalloc already beats the direct emitter on some workloads
(fib30 19 vs 26 ms; call-heavy loop 77 vs 90 ms). The SSA backend falls back
per procedure, so even partial coverage helps. Measure the two suites with
`-backend:ssa`; if they win, the backend policy already allows enabling SSA
per program when benchmarks justify it.

### 2. Inlining of small procedures

Inline `#force_inline` (and small non-recursive) procedures in the direct
path and in SSA. Bit readers and hash mixers are exactly this shape and are
called millions of times. This is likely the single largest direct-path win.

### 3. Bounds-check elimination

Prove `i < len(a)` from loop structure (`for i in 0..<len(a)`, `i+1 < len`)
and drop the check. Implement in the SSA backend first (it has the CFG), then
any simple direct-path cases. Must never remove a check that can fire.

### 4. SSA optimization passes

Copy propagation, CSE, strength reduction (shifts/multiplies by constants),
load hoisting for slice headers, then the existing mem2reg/GVN. Each pass is
measured on the hot set from phase 0.

### 5. Peepholes in the direct emitter

Fold `load` after `store` of the same slot, keep the address computation in
the addressing mode, avoid redundant flag-setting. These are local,
low-risk, and help every program.

## Acceptance criteria

- No behavioral change: the 53-suite corpus differential and the full e2e
  suite stay green; crypto/compress outputs stay oracle-identical.
- Instruction counts (not wall time) decide each change; a win is kept only
  if it is repeatable beyond noise.
- Target order: first halve the gap on the hot procedures, then reassess.

## Non-goals

- No changes to core:crypto or core:compress sources.
- No architecture-specific tricks that only help these two suites.
- No default flip of `-backend:ssa` until its differential evidence is total.
