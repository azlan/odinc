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

Sweep `0..499` (500 seeds, jobs 2, `--oracle`, the fixed tree) against the
official compiler:

```
500 seeds run from 0: 500 clean
```

For comparison, the same sweep before this round's fixes (`main` plus the
first-match pruning mitigation) was `443 REJECT, 51 VALUE, 6 clean`:

- **443 REJECT** - an inactive branch that was semantically checked anyway:
  poison declarations (`no_such_type_N_N`, `missing_N_N`) in branches the
  oracle prunes.
- **51 VALUE** - a when-selection marker on the first differing line, always a
  `T` line (`size_of` of a branch-selected type) or a `G` line (the group's
  branch marker); never a `Q` (procedure result) line, so no backend/codegen
  divergence was seen.
- **0 INVALID, 0 BACKEND, 0 GENERATOR** - the oracle accepts every generated
  package and agrees with the generator's expected stdout.

The divergences came from parser2's flattened `when` representation, where a
declaration carries one condition instead of the oracle's structural when
tree, plus one when-group alias selection bug in sema and one per-file name
seed gap in the entry package. All four are fixed:

### 1. `else when` chain exclusivity (`src/parser2/lower.odin`)

`walk_file_deferred_else` used to tag the plain `else` branch with the negation
of the *previous branch's* condition: for `when A { } else when B { } else { }`
the tags were `A`, `!A && B`, `!(!A && B)` - with `A` true the else stayed
active as well. It now tracks the chain's accumulated exclusion: the else-when
branch is `!A && B`, the next exclusion is `!A && !B`, and the plain else is
`!A && !B`. A skipped chain (an earlier branch was already decided true) gets
the exclusion `false` instead of a possibly-true condition. Tags and constant
`when_cond` carry the same expression, so exactly one branch of a chain can be
active.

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

### 2. Nested when groups lose the enclosing branch context (`src/parser2/lower.odin`, `src/parser2/lower_stmt.odin`)

A nested branch used to *replace* `when_cond` with its own condition, so a
constant inside an inactive outer branch was still a candidate with only the
inner condition, and could shadow the active copy. Every nested branch (file
scope and procedure scope, then and else) now conjoins its enclosing condition
(`when_combine`), and else chains carry the accumulated exclusion, so a copy in
an inactive outer branch can never evaluate true.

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

### 3. when-group type aliases selected by declaration order (`src/sema/sema.odin`)

With the chain and nesting tags faithful, the remaining VALUE divergences were
`T` lines: `X :: u16be`-style type aliases declared per branch were registered
by the *first* candidate that resolved, regardless of whether its branch was
active (`when K == 2 { X :: i16 } else { X :: i32 }` gave `i16` for `K == 1`).
The alias registration loops (initial, array-length fixpoint, and the
`retry_alias_candidates` layout retry) now skip candidates whose branch is not
active (`const_decl_branch_active`). The sema first-active-per-name mitigation
from `b25485ce` is removed with this: the tags are exclusive now, and the
mitigation also hid legitimate `Redeclaration of 'X'` errors that the oracle
reports for two separate whens declaring one name.

### 4. Nested procedure names collide across files (`src/driver/driver.odin`, `src/driver/incremental.odin`)

Not when-specific. Every file of the entry package is lowered as a "main
file" with lowering seed 0, so two files each declaring a local proc `f` both
produced `__odinc_nested_1_f` and one became
`ambiguous procedure group '__odinc_nested_1_f' used as a value`. Entry files
now get the per-file seed `entry_file_nested_seed(index) = index * 1000` (the
same 1000-step convention the package loader uses for imported files), and the
daemon's per-file reparse passes the same seed. Index 0 keeps seed 0, so
single-file entries are unchanged.

```odin
// a.odin
package main

f_a :: proc() -> int {
	f :: proc() -> int { return 1 }
	return f()
}

// b.odin
package main

import "core:fmt"

f_b :: proc() -> int {
	f :: proc() -> int { return 2 }
	return f()
}

main :: proc() {
	fmt.printf("%d %d\n", f_a(), f_b())  // oracle: 1 2
}
```

Every class has e2e twins for the direct and SSA backends
(`when_else_chain_exclusive{,_ssa}`, `when_else_chain_inactive_name`,
`when_nested_branch_const_ctx{,_ssa}`, `nested_proc_name_cross_file`), plus the
existing `when_else_chain_first_match{,_ssa}`.
