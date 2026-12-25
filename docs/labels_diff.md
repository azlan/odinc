# Label / branch differential sweep (`tools/labels_diff_gen.py`)

A deterministic program generator plus differential harness for labeled
`break`/`continue` control flow: the transfers that jump out of nested
loops, switches, blocks and ifs, and the defers that must run (in LIFO
order, exactly once) on the way out. Each seed produces exactly one Odin
program (a local splitmix64 PRNG), mutates digit-building counters
(`mark`: `c = c*10+k`, so the exact set and order of defers run on every
path is visible) and prints one line per operation, so the direct and SSA
backends (and the official compiler) can be compared by stdout and exit
code.

## Usage

```sh
python3 tools/labels_diff_gen.py --seed 7
python3 tools/labels_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --oracle /home/server/code/Odin/odin
python3 tools/labels_diff_gen.py --reject-battery --oracle /home/server/code/Odin/odin
python3 tools/labels_diff_gen.py --minimize p.odin
```

The sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`, `-no-cache`), builds it with the oracle, and compares
exit code and stdout across all three. A program that fails to build is
reported INVALID, never clean. `--minimize` removes `// op` blocks while
a direct/SSA divergence persists. `--reject-battery` compares
accept/reject only (see below).

## There is no `goto` in Odin

Probed against the oracle before generation: `goto` is not a keyword, a
bare label name is not a statement form, and labels can only annotate a
block, if, switch/type-switch or for/range statement
(`L: for ...`, `L: switch ...`, `L: { ... }`, `L: if ...`). The goto-like
transfers are labeled `break` and `continue`:

- a block/if/switch/type-switch label is a **break-only** target
  (`continue L` on one is rejected);
- a for/range label accepts both `break L` and `continue L`;
- an unlabeled `break` leaves the innermost loop **or switch** (never a
  labeled block/if), an unlabeled `continue` skips switches and labeled
  blocks/ifs to the innermost loop;
- labels are scoped to their statement (a forward reference is rejected)
  and must be unique per procedure in the oracle (see below).

All `goto` shapes therefore live in the reject battery, not the value
sweep. The value sweep generates only oracle-accepted forms, and never
puts a statement after an unconditional branch in the same block (the
oracle rejects those as never-executed; odinc accepts — battery entry).

## Coverage (value sweep, 37 op families)

Each operation runs in its own block in `main` and mutates a per-op digit
counter plus aggregates, printing `o<i> ...`:

- **nested labeled loops**: `break OUTER` / `continue OUTER` from the
  inner loop (range, C-style and while forms), inner-vs-outer `break`
  selection by iteration, three-deep nesting through nested ifs;
- **C-style continue runs the post statement**: labeled `continue` in
  ascending and descending `for init; cond; post` loops, with the loop
  variable summed so a skipped post shows up as a wrong trip count;
- **infinite loops**: `for {}` with a counter-guarded labeled break;
- **switches in loops**: unlabeled `break` (leaves the switch) and
  unlabeled `continue` (leaves to the loop) from cases; labeled switch
  `break SW`; `break OUTER` / `continue OUTER` from a case of a switch
  in an inner loop; a labeled **outer switch** broken from an inner
  switch case; labeled type-switch `break`, and `break LOOP` from a
  type-switch case; `#partial switch` with a label; fallthrough into a
  case that then takes a labeled break;
- **labeled blocks and ifs**: `break L` to a block/if (then and else
  arms), a block label inside a loop, `break BLOCK`/`break IF` from a
  loop inside the block/if, a labeled loop inside a labeled block
  (the block label must not hide the loop's own label), labeled
  block/if inside a switch case;
- **unlabeled branches inside labeled ifs/blocks** leave the enclosing
  loop, not the if/block (with loop-body defers counting each run);
- **defers on jumps out**: loop-body, inner-loop-body, block, if-nested
  and switch-case defers run exactly once, innermost-first, when a
  labeled or unlabeled break/continue crosses them; defers registered
  *before* the target run only at their own scope exit; the same for
  `for c in "string"` loops (the historical double-run corner) and for
  `continue OUTER` from a switch case;
- **`or_break` / `or_continue` with labels**, including from switch
  cases to an outer loop or the switch's own label;
- **map iteration**: labeled `continue OUTER` from a nested loop inside
  `for k, v in map` (order-independent count/sum only);
- **`when` bodies**: labeled break/continue inside `when true` in a
  labeled loop, and a dead `when false` break;
- **`#unroll` and `#reverse` labeled range loops** (over named arrays);
- **sequential labeled loops** with distinct labels in one procedure,
  a loop label sharing its name with a variable declared *before* the
  loop (referenced only after it), and a recursive helper
  (`lab_rec`) whose body loops with labeled breaks.

## Results

Sweep `0..399` (400 seeds, jobs 2, direct vs SSA vs oracle):
**400 clean, 0 diverged, 0 oracle-diff, 0 invalid, 0 timeout.**
Reject battery: 50 entries, 0 mismatches (direct == SSA == oracle on
every verdict, with the documented odinc extensions below).

One real divergence was found by probing and is fixed:

| shape | root cause | fix |
|-------|------------|-----|
| `defer { break }`, `defer { break L }`, `defer { continue }`, `defer { continue L }` inside a loop (plain or labeled) | odinc accepted and executed branches in defers that jump out of the defer; the reference rejects labeled branches in any defer, and unlabeled branches whose target loop/switch was entered outside the defer (a loop declared *inside* the defer is fine) | `src/sema/sema.odin`: track `(loop_depth, switch_depth)` at each defer entry (`defer_bases`, saved/restored across procedure instantiation like `in_defer`); reject labeled branches whenever `in_defer > 0` and unlabeled branches that do not cross a loop/switch entered inside the innermost defer. e2e: `break_in_defer_labeled`, `continue_in_defer_labeled`, `break_in_defer_plain`, `break_in_nested_defer` (rejects), `break_in_defer_inner_loop` (+SSA twin, accepts) |

No direct-vs-SSA value divergence was found: both backends resolve
labeled targets innermost-first, skip break-only targets for unlabeled
`continue`, and run defers above the target's mark on every jump path.
The e2e twins pin the highest-risk shapes (`labeled_break_defers_order`,
`break_outer_from_switch`, `continue_outer_switch_defers`, each with an
SSA twin).

## Documented odinc extensions (oracle rejects, both backends accept)

These are accept/reject divergences only — where odinc accepts, direct
and SSA agree on the executed behavior, and the reject battery pins the
classification (`expect=odinc-accepts`):

1. **Duplicate labels per procedure.** The oracle keeps a per-procedure
   label table and rejects any repeated label name (`Duplicate label
   with the name 'L'`), including nested and sibling-block reuse. odinc
   resolves labels dynamically against the enclosing constructs
   (innermost match wins), so sequential loops, nested loops, sibling
   blocks and loop+block pairs sharing a name all check and run.
   This is the long-documented case from the iterator round; it is not
   chased here because fixing it means giving sema a per-procedure
   label registry with the oracle's exact scoping (a proc literal is a
   separate registry — that form is accepted by both and is in the
   battery as `accept`).
2. **Dead code after an unconditional branch.** `break L; stmt`,
   `break; stmt` in a loop, `continue; stmt`, and the same inside an
   `if` in a loop: the oracle reports "Statements after this 'break'
   are never executed"; odinc accepts and simply never reaches the
   statements.
3. **Label/variable namespace collisions.** In the oracle a label is an
   entity in the same namespace as variables: a same-named local inside
   the labeled body shadows the label (`'L' is not a label` at the
   branch), and naming the loop variable after the label is a
   redeclaration. odinc keeps labels in a side stack, so
   `L: for i ... { L := 5; ...; break L }` and
   `L: for L in ... { break L }` both run (the branch still finds the
   loop). The accepted-by-both form — variable declared before the
   loop, referenced only after it — is in the value sweep and battery
   (`label_same_name_var_before`).
4. **`#reverse` over an integer range.** The oracle rejects
   `#reverse for v in 0..<n` ("not supported with ranges"); odinc
   accepts and iterates downward. (#reverse over a named array with a
   label is accepted by both.)

## Reject battery

50 entries comparing accept/reject across direct, SSA and the oracle:
every `goto` form (forward, backward, in a switch case, undefined);
labels on plain/defer/when/return statements and a blank label;
undefined and forward-referenced break/continue labels; branches
outside any loop/switch; `continue` to block/if/switch/type-switch
labels; `fallthrough` with a label; branches in defers (fixed above;
`break` in a loop inside the defer is the accepted control);
dead-code-after-branch and duplicate-label extensions (above);
label/variable collisions (above); and accepted controls
(`label_same_name_var_before`, `reverse_slice_label_var`,
`dup_label_in_proc_lit`, `break_in_when_in_loop`,
`break_in_defer_inner_loop`).
