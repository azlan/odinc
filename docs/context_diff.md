# Context-propagation differential sweep (`tools/context_diff_gen.py`)

A deterministic program generator plus differential harness for the
implicit `context` propagation rules: user_index/user_ptr round trips,
defer context capture, block-scope restore, temp/regular allocator
overrides through a counting allocator, contextless procs, proc values
and returned procs, logger/random-generator overrides, saved-context
passes, recursion, threads, and `context = {}` / default-context resets.
Each seed produces exactly one Odin program (a local splitmix64 PRNG,
independent of Python's `random`) whose printed values are only counters,
indices, lengths and booleans - never addresses. The sweep builds every
program with `-backend:direct` and `-backend:ssa` (`ODINC_NO_CACHE=1`)
and, with `--oracle`, with the official compiler; it compares exit code
and stdout and classifies each seed as clean, DIVERGE (the two odinc
backends disagree - a bug candidate), ORACLE-DIFF (both odinc backends
agree but the oracle disagrees), INVALID (no compiler accepts the
program), or TIMEOUT. `--minimize` removes `// op` blocks while a
direct/SSA divergence persists.

## Usage

```sh
python3 tools/context_diff_gen.py --seed 205                 # print one program
python3 tools/context_diff_gen.py --seed 205 --out p.odin
python3 tools/context_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin                    # differential sweep
python3 tools/context_diff_gen.py --minimize p.odin         # ddmin a divergence
```

## Coverage

Per program: 6--9 randomized `// op` blocks in `main` (each in its own
braced scope, so the context is restored between ops), plus package-level
helpers. Kinds:

- round trips: a callee reports the caller's `user_index`/`user_ptr` as
  received, overwrites its own copy, and the caller observes no change;
  nested caller/callee chains and recursion;
- proc values: indirect calls through variables, arrays of proc values,
  callbacks, anonymous proc literals, polymorphic procs (explicit type
  arguments) and a proc returned by another proc - all observe the
  *caller's* current context at the call site, never a definition-time
  context;
- defer capture: a deferred statement observes the context as of the
  defer statement (documented semantics) for the index, the allocator
  (a deferred allocation counts against the allocator installed at the
  defer statement, not the later one), and the logger, in plain blocks,
  loop bodies, if-forms, and early returns;
- block restore: nested blocks, if/else, switch, `when` (no new scope),
  per-iteration loop restore, `#unroll` loops;
- counting allocators: a `Counting` wrapper records alloc/free/free_all
  counts and byte deltas around explicit `make`/`new`/`free`, dynamic
  array growth, and map insertion; installed via `context.allocator`,
  via `context.temp_allocator` (with `free_all` resets between phases),
  inside a callee, and via a saved `Context` copy passed explicitly;
- contextless procs: global side effects, their own defers, callbacks
  typed `proc "contextless"`, and contextless polymorphic procs;
- field overrides: custom logger proc (invocation counts at each
  `lowest_level`), deterministic random-generator proc (printed
  `rand.uint64`/`int31` values), and assertion-failure-proc identity
  comparisons;
- resets: `context = {}` and `context = runtime.default_context()`
  observed field-by-field into locals, then restored;
- threads: a joined thread starts from a fresh default context and its
  own mutations do not reach the creator.

## Results

Sweep `0..399` (400 seeds, jobs 2, `--oracle`, 2026-12-25): **299 clean,
0 diverged, 101 oracle-diff, 0 invalid, 0 timeout**. Every oracle-diff's
first differing line is the same shape (`early-t-block`, a block-scope
defer exited by `return` - see the oracle oddity below), so the two
odinc backends agree with each other on all 400 seeds and with the
oracle on 299 of them outright.

An earlier 40-seed sweep of the first generator revision showed the
second-defer-in-one-scope variant of the same oracle oddity (a
`defer-b` line); the generator now uses one defer per scope for those
shapes, leaving only the return-exit variant.

## Divergences found and fixed

All three were found by counting-allocator probes of the shapes above
(the generator's `alloc`/`temp` ops print the same counters) and are
covered by the `make_zero_allocator_guard` e2e case and its SSA twin:

| shape | root cause | fix |
|-------|------------|-----|
| `make([]T, 0)` / `make([dynamic]T, 0)` under SSA called the allocator with size 0 (also observable inside `fmt.tprintf`) | SSA `make` lowering called the allocator unconditionally, but the reference `mem_alloc_bytes` answers a zero-byte request with `(nil, nil)` without a call | `src/ir/lower.odin`: branch around the allocator call when the byte count is zero |
| `make`/`new` with a nil-procedure allocator called through the nil pointer (both backends crashed) and zero-sized `new` allocated a byte | neither backend checked `allocator.procedure == nil`; the runtime returns `(nil, nil)` and leaves len/cap zero, and `new` of a zero-sized type returns nil | SSA: same branch, with the stored len/cap clamped to zero (`src/ir/lower.odin`); direct: nil-procedure branch to a clamped header write, zero-sized `new` returns nil (`src/backend/x64/module_emit.odin`) |
| `append` to a fresh dynamic array freed a nil old buffer under SSA (visible through `strings.Builder` growth and `fmt.tprintf`) | SSA grow copied the old buffer and freed it unconditionally | `src/ir/lower.odin`: free only when the old data pointer is non-nil (the `#soa` grow already guarded) |

Two related acceptances were left as-is (odinc is more lenient than the
reference, both backends agree, no wrong code): `&context` (the
reference rejects taking the implicit context's address) and non-constant
string concatenation `tag + "-suffix"` (the reference requires constant
strings outside `strings.concat`).

## Oracle oddities (not odinc bugs)

### Defer context capture is inconsistent in the reference compiler

The documented semantics is that a deferred statement runs with the
context as it was at the defer statement. odinc implements this
uniformly in both backends. The reference compiler implements capture
only sometimes: in the 12-line program below it prints the
execution-time value (20) instead of the captured one (10), while adding
an unrelated plain block before the defer block flips it to capture
(prints 10). The same shape with an early `return` out of the block, a
second defer in one scope, or a defer inside a helper proc each flip
the reference result independently. No single rule explains its choices
- its capture slot allocation appears to depend on unrelated earlier
scopes - so seeds whose first differing line is a defer-capture line
are classified ORACLE-DIFF and counted separately from odinc bugs.
Minimized repro pair. Without a preceding plain block the reference
prints the execution-time value (`30`); odinc prints the captured value
(`20`) in both programs:

```odin
// (a) preceding plain block present: reference prints 20 (captured)
package main
import "core:fmt"
show :: proc(tag: string) { fmt.println(tag, context.user_index) }
main :: proc() {
	context.user_index = 1
	{ context.user_index = 10; fmt.println("in", context.user_index) }
	fmt.println("after", context.user_index)
	{
		context.user_index = 20
		defer show("deferblock")
		context.user_index = 30
	}
	fmt.println("done", context.user_index)
}

// (b) identical except the first block is removed: reference prints 30
```

An early `return` out of the defer's block flips the reference result
again (execution-time where the fallthrough path captures), as do a
second defer in one scope and a defer inside a helper proc. The
generator therefore still emits all of these shapes (odinc's uniform
capture is the documented semantics) and the sweep classifies the
resulting ORACLE-DIFF seeds by their first differing line.
