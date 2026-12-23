# Statement / control-flow differential sweep (`tools/stmt_diff_gen.py`)

A deterministic program generator plus differential harness for the
control-flow family of backend and frontend bugs: nested statements, branches,
loops, switches, defers, labeled transfers and early returns. Each seed
produces exactly one Odin program (a local splitmix64 PRNG, independent of
Python's `random`), mutates a small integer state struct and prints one hex
line per mutation plus a final state line, so the direct and SSA backends (and
the official compiler) can be compared by stdout and exit code.

## Usage

```sh
python3 tools/stmt_diff_gen.py --seed 800                 # print one program
python3 tools/stmt_diff_gen.py --seed 800 --out p.odin
python3 tools/stmt_diff_gen.py --sweep 800 --count 800 --jobs 2 \
    --oracle /home/server/code/Odin/odin --oracle-all     # differential sweep
python3 tools/stmt_diff_gen.py --minimize p.odin          # ddmin a divergence
```

The sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`, `-no-cache`, one build/run timeout each), compares exit
code and stdout, and keeps the generated programs under `--keep` (default: a
fresh directory under `$TMPDIR`). With `--oracle` a diverging program is also
built by the official compiler and the report says per backend whether it
matches the oracle; with `--oracle-all` the oracle is consulted for *every*
seed, so a bug shared by both backends (a frontend/sema bug, where direct ==
SSA but both differ from the reference) is caught too. A program that fails to
build under both backends is reported as INVALID, never counted clean.
`--minimize` removes `// op` statement blocks while the direct/SSA divergence
persists and writes the smallest reproducing program.

## Coverage

The state is a struct `S` with `a: u64`, `b: i32`, `c: u8`, `d: i64`,
`e: E` (`enum u8`, 5 members), `e16: E16` (`enum u16` with sparse values
`0, 7, 100, 1000, 65535`), `bs: bit_set[0..<8]`, `q: u128` and
`arr: [4]u64`; every mutation prints all of it, so a wrong branch or a wrong
loop trip count shows up immediately.

Statements are generated recursively (depth and budget bounded), each one a
complete, brace-balanced unit marked by `// op`:

- **branches**: if / else-if chains (1-3 links + optional else), if with an
  init statement (`if v := ...; v == 0`), conditions over every state field
  and combined with `&&`/`||`;
- **loops**: `for i in 0..<b` and `0..=b` (bounded by a private local, plus a
  variant whose bound is read from mutable state), C-style ascending and
  descending, while-style `for w < b` with its own monotonic counter, array
  iteration by value, by reference (`for &v, i in s.arr`) and `#reverse`, and
  bit-set iteration `for v in s.bs` / `#reverse` (set mutations suppressed
  inside, so iteration is always over a bounded set);
- **switches**: on `int` (with `%`-derived tags, negative tags, multi-value
  cases and a default), with an init statement, on the u8 enum (exhaustive,
  grouped cases), on `u64`/`i64` with wide constants (full 64-bit values,
  `i64.min`), on the sparse u16 enum, and `#partial switch` (enum, with and
  without an init statement);
- **transfers**: `break`/`continue` (plain and labeled, conditional and
  unconditional-when-last), `break` out of a switch, nested labeled loops with
  `break outer` / `continue outer` from an inner loop;
- **returns**: from helpers with named results `(r: u64, ok: bool)`:
  `return`, `return r, false`, `return r + k, true`, conditional returns from
  nested blocks inside loops;
- **defers**: 0-2 `defer` blocks per helper, executed at proc exit, mutating
  the state, the named result and printing, plus defers inside loop bodies;
- **calls**: helpers called from main and from later helpers, results folded
  into the state, in `if r, ok := ...; ok` form, and `or_return` error
  propagation.

Every program terminates by construction: loop bounds are captured in
private locals that generated statements never touch, and while-style loops
carry their own counter.

## Results

The generator revision in this tree (all shapes above), sweep `800..1599`
(800 seeds, jobs 2, `--oracle-all`): **800 clean, 0 diverged** - direct == SSA
on every seed, and every seed matches the official compiler. Earlier
revisions: `0..799` (800 seeds) clean direct-vs-SSA, and the first enriched
revision (sparse enum, wide switch tags, bit-set iteration) `800..1599`
(800 seeds, `--oracle-all`) clean as well. The final revision added `or_else`,
deferred call expressions, boolean switches and larger nested programs;
oracle-validating seeds `1600..1629` then exposed 3 mismatches, all one bug:

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 1601, 1610, 1621 | `s.a += h(&s, ...)` where `h` updates `s.a` | compound assignment read the old value of the target *before* evaluating the right side. The reference evaluates the right side first (Go/C#-style assignment semantics: the target address is fixed first, then the right side, then the value is read and the operation applied), so the callee's update to the target is part of the value read; odinc overwrote it with `old + rhs` | `src/backend/x64/module_emit.odin` (scalar, local, 128-bit, float, f16, two-word bit-set, bit-field paths) and `src/ir/lower.odin` (scalar and bit-field paths): evaluate the right side first, keep the address computed before it, then load/combine/store. e2e twin `compound_assign_rhs_order` (direct and SSA) |

After the fix, seeds `1600..1629` all match the oracle and the 800-seed
`--oracle-all` sweep is clean. The operand generator (`operand_diff_gen.py`)
sweep `0..299` is also clean with the reordered emitters.

## Oracle inconsistency (documented, not copied)

For a map element, the reference re-evaluates the map key *after* the right
side: `m[k] += f(&k)` where `f` sets `k = 2` updates `m[2]` (its map get and
set each do their own lookup), while for array and pointer targets it fixes
the address before the call (`arr[i] += f(&i)` updates `arr[old i]`). odinc
evaluates the map key once, before the right side - consistent with its array
and pointer handling - so only a right side that mutates the key itself can
observe the difference; direct and SSA agree with each other on both.
