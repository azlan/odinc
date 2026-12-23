# `when`-configuration differential sweep (`tools/when_diff_gen.py`)

A deterministic multi-file program generator plus differential harness for the
`when` statement / conditional-declaration family of frontend bugs. Each seed
produces exactly one small Odin package (3-5 files, one directory per seed)
whose `when` blocks, when-else chains, nested whens and type-position `when`
expressions are all decided at compile time; every branch declares a hex
marker that the program prints, so stdout pins the exact active set of every
when group. A local splitmix64 PRNG makes the package for a seed exactly
reproducible (independent of Python's `random`).

## Usage

```sh
python3 tools/when_diff_gen.py --seed 7                    # print the package
python3 tools/when_diff_gen.py --seed 7 --out pkg/         # write the files
python3 tools/when_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin                   # differential sweep
python3 tools/when_diff_gen.py --minimize pkg/ --oracle /home/server/code/Odin/odin
```

The sweep builds every package with `-backend:direct`, `-backend:ssa`
(`ODINC_NO_CACHE=1`) and with the official compiler, then compares exit code and
stdout of all three. The generator evaluates every condition in Python while it
emits it, so the package also carries the expected stdout (`.expected`) - an
oracle that disagrees with it is a generator bug, never counted clean.
Divergences are classified as `REJECT` (odinc refuses a program the oracle
accepts), `BACKEND` (direct and SSA disagree), `VALUE` (odinc output differs
from the oracle), `TIMEOUT`, or `INVALID`/`GENERATOR` (the oracle refuses the
program, or disagrees with the generator's own expectation).

`--minimize` runs two ddmin phases: unit removal (a declaration unit and the
main print lines that use it share one unit id, so they move together), then
line-level ddmin. A divergence must keep the same class - and, for a
rejection, the same first error message - for a reduction to be accepted, so
minimization cannot drift to an unrelated failure.

## Coverage

Per package:

- constants spread over the files and referenced before their declaration
  (Odin is order-independent), including arithmetic over other constants
  (`+ - * / %`, guarded against negative or zero divisors so Python and Odin
  agree exactly), boolean constants derived from conditions, and a nested
  when-group member as a constant dependency;
- file-scope `when` / `else when` / `else` chains (1-3 conditions) with
  conditions built from: constant comparisons, inline constant arithmetic
  (`((K2 * 3 + 4) % 7 == 2)`), boolean constants, `&&`/`||`/`!` combinations,
  builtin conditions (`ODIN_OS == .Linux`, `ODIN_OS == .Windows`,
  `ODIN_ARCH == .amd64`, `ODIN_ENDIAN == .Little`) and members of *earlier*
  when groups (`(MG3 & 0xff) == 0x04`, `(WG3 == 5)`), so groups feed each other
  acyclically;
- declarations of constants, types, procedures and globals in every branch of
  a group (the same names in all branches, different values per branch), a
  struct type, a proc type and an array length taken from a branch constant;
- nested whens inside branches, one level deep, with copies in every branch of
  the outer chain whose inner conditions may reference outer-branch-local
  constants - only the copy in the active outer branch can survive;
- poisoned inactive branches (undeclared names, invalid field types) that must
  never be semantically checked: file scope, proc scope and nested;
- `when` in procedure scope: nested chains inside probe procedures with local
  constants, local structs and local procs declared per branch, calls to
  file-scope when-branch procs, and poison in the inactive branches;
- type-position `when`: the ternary `X when COND else Y` form as a type alias,
  an enum member value, a constant value and an array length, plus
  when-selected aliases used inside struct, union and proc types;
- cross-branch calls: a branch of group *g* declares a wrapper calling the procs
  of earlier groups, and probe procedures call them too;
- whens without an `else`, printed from a matching `when` in `main`.

## Results

Sweep `0..499` (500 seeds, jobs 2, `--oracle`, current `main` plus the
first-match pruning mitigation) against the official compiler:

```
500 seeds run from 0: 443 REJECT, 51 VALUE, 6 clean
```

- **443 REJECT** - every one is an inactive branch that was semantically
  checked anyway: 359 `unsupported field type 'no_such_type_N_N'` and 84
  `undeclared identifier 'missing_N_N'` (the poison declarations the generator
  puts in branches the oracle prunes).
- **51 VALUE** - every one is a when-selection marker on the first differing
  line: 35 differ first on a `T` line (`size_of` of a branch-selected type) and
  16 on a `G` line (the group's branch marker). The first differing line was
  never a `Q` (procedure result) line, so no backend/codegen divergence was
  seen.
- **0 INVALID, 0 BACKEND, 0 GENERATOR** - the oracle accepts every generated
  package and agrees with the generator's expected stdout.

Both classes have the same two frontend root causes (see "Known frontend
limitations" below): a plain `else` tag that stays active after an earlier
branch was taken, and constants inside inactive outer branches shadowing the
active copy. An intermediate sweep also found the nested-procedure name
collision documented below.

### Fixed

`when_else_chain_first_match`: multiple branches of one chain active at once
registered the same top-level name twice (`duplicate top-level name`). Sema now
keeps the first active declaration per name after pruning
(`src/sema/sema.odin`), with e2e twins for the direct and SSA backends.

### Documented (parser2 representation, out of scope here)

- `else when` chain exclusivity (`when K == 1 { S :: struct{u8} } else when
  false { S :: struct{u16} } else { S :: struct{u32} }` - the oracle picks the
  first branch, odinc keeps the else branch too);
- nested when groups lose the enclosing branch context (`when C { L :: 1;
  when L == 5 { X :: 1 } else { X :: 2 } } else { L :: 4; when L != 9 { X :: 3
  } else { X :: 4 } }` with `C :: false` prints `4 2` instead of `4 3`);
- nested procedure names collide across files (not when-specific):
  `__odinc_nested_1_f` ambiguous when two files each have a local proc `f`.

## Known frontend limitations (documented, not fixed)

Both remaining divergence classes are in parser2's flattened representation of
file-scope whens, not in sema. The task's constraint for this work is "no
lexer/parser changes", so they are documented here with minimal reproductions
and the fix that each would need.

### 1. `else when` chain exclusivity

`parser2/lower.odin` (`walk_file_deferred_else`) tags the plain `else` branch
with the negation of the *previous branch's* condition instead of the negation
of the whole chain. For `when A { } else when B { } else { }` the tags are
`A`, `!A && B`, `!(!A && B)`: when `A` is true the else tag is
`!(false && B) = true`, so the else branch stays active too. The oracle takes
the first matching branch only.

```odin
package main

import "core:fmt"

K :: 1

when K == 1 {
	S :: struct { a: u8 }
} else when false {
	S :: struct { a: u16 }
} else {
	S :: struct { a: u32 }
}

main :: proc() {
	fmt.printf("%d\n", size_of(S))  // oracle: 1
}
```

odinc reports `duplicate top-level name 'S'` (or checks the else branch's
poisoned declarations) because more than one branch is active. The fix is to
keep the chain's accumulated exclusion (`!A && !B && ...`) in the lowering.

Sema-side mitigation that landed here: after pruning, only the first active
declaration of a name survives per declaration list (`first_active_per_name`
in `src/sema/sema.odin`), matching the reference's first-match rule for the
common case where the first active branch is the correct one. It cannot
recover the poison/branch-value cases: an else branch is still evaluated as
active, and unique names in it (poison, globals, markers) are kept.

### 2. Nested when groups lose the enclosing branch context

`parser2/lower.odin` records only the innermost `when` condition on constants
(`when_cond`, mirroring the official parser's `cur_when_cond`), while the
oracle's checker walks the when tree structurally and never reaches constants
in inactive branches at all. odinc flattens the tree, so a constant inside an
inactive outer branch is still a candidate and can shadow the constant of the
active copy (the first active entry wins, and the position-aware fallback only
disambiguates within one source file).

```odin
// a.odin
package main

C :: false

when C {
	L :: 1
	when L == 5 {
		X :: 1
	} else {
		X :: 2
	}
} else {
	L :: 4
	when L != 9 {
		X :: 3
	} else {
		X :: 4
	}
}

// b.odin
package main

import "core:fmt"

main :: proc() {
	fmt.printf("%d %d\n", L, X)  // oracle: 4 3
}
```

odinc prints `4 2`: `L` resolves to 4 but `X` comes from the inactive outer
branch. A fix needs the enclosing when context on the constant's condition (or
a sema-side reconstruction of the chain), which is a frontend representation
change.

### 3. Nested procedure names collide across files (not when-specific)

Two procedures in different files, each declaring a local procedure with the
same name, can get the same hoisted name (`__odinc_nested_N_f`) because the
per-file nested counter seed is not unique enough; the lookup then reports
`ambiguous procedure group '__odinc_nested_1_f' used as a value`. The oracle
accepts the program. This is independent of `when` (the sweep found it through
when-branch-local procs, but it reproduces without any when); fixing it means
scoping nested-proc lookup by the enclosing procedure (`parent_proc_name`
already exists on the declaration), which touches several name-table paths.
