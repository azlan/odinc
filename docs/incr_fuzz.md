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

(filled in by the sweep recorded below)
