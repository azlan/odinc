# Enum / bit_set differential sweep (`tools/bitset_diff_gen.py`)

A deterministic program generator plus differential harness for the enum and
bit-set family of bugs (type-table identity and sizing, constant evaluation,
and the operand handling of both backends). Each seed produces exactly one
Odin program (the local splitmix64 PRNG shared with
`tools/operand_diff_gen.py`, independent of Python's `random`), prints exact
values, and can be rebuilt with either backend; any stdout difference between
`-backend:direct` and `-backend:ssa` is a bug, and with `--oracle` the official
compiler arbitrates.

## Usage

```sh
python3 tools/bitset_diff_gen.py --seed 7                  # print one program
python3 tools/bitset_diff_gen.py --seed 7 --out p.odin
python3 tools/bitset_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin --oracle-always   # three-way sweep
python3 tools/bitset_diff_gen.py --minimize p.odin         # ddmin a divergence
```

The sweep builds every program with both backends (`ODINC_NO_CACHE=1`,
`-no-cache`, one build/run timeout each), compares exit code and stdout, and
keeps the programs under `--keep` (default: a fresh directory under
`$TMPDIR`). With `--oracle` the official compiler builds diverging programs
(`--oracle-always`: every program), so a finding is classified immediately.
`--minimize` removes `// op` blocks while the direct/SSA divergence persists.

## Coverage

Per program: four enums (a dense one with an explicit backing from
`u8/u16/i8/i16/u32`, a sparse one with a backing from `i8..u64` and negative
members, a wide one whose largest member forces a 128-bit set, and a
default-backed sparse one), plus bit-set types over:

- integer ranges at the edge widths: `0..<1`, `0..<8`, `0..<9`, `0..<16`,
  `0..<17`, `0..<32`, `0..<33`, `0..<63`, `0..<64`, `0..<65`, `0..<127`,
  `0..<128`, non-zero-based `5..<13` and `1..=8`;
- explicit backings: `u16be`, `u16le`, `u32be`, `i8`, `u64`, `u128` (wider than
  the range where allowed), and the array backing `[3]u64` (a 130-bit set);
- enum index types: default backing (bit index = member value - smallest
  member), `u16be` and `i16` explicit backings (bit index = member value; the
  reference forces the lower bound to 0 there), including enums with negative
  members (only non-negative members are used as elements).

Operations, on runtime values and (for four types) as constant expressions:
`| & &~ + - ~` and the compound forms `|= &= &~= += -= ~=` (the reference has
no `incl`/`excl` procedures in this revision, so element insertion/removal is
exercised through `+= {e}` / `-= {e}` / `&~= {e}`), membership `in`/`not_in`,
subset comparisons `== != <= < >= >`, `card`, literals, transmute round trips
between a set and its backing then through `u8/u16/u32/u64/u128` and back,
bit-set fields in a plain struct and a `#soa` struct (including by-value
helper calls and field pointers), bit-set map keys (wide and enum-backed),
slices of bit sets, enum-keyed arrays (`[E]bit_set[...]` and `#sparse[E]int`),
`for in` iteration, `any` boxing with assertion and type switch, a distinct
bit-set type and a union with two bit-set members.

Every value is printed exactly: `card`, the raw backing bytes, and `%v` of the
set. Cardinality lines of endian-backed sets carry an `LC` label and are
dropped when classifying against the oracle (see the quirk below).

## Findings

Each was minimized by hand from the sweep and fixed; every fix has a direct
and an SSA e2e twin (`tests/e2e.sh`).

| shape | root cause | fix | e2e |
|-------|------------|-----|-----|
| `card(v)` on `bit_set[0..<65]` / `bit_set[0..<128]` fails to build: `'transmute' requires source and destination types of the same size, got bit_set and u64` | `intrinsics.type_bit_set_underlying_type` maps a default-backed set's storage size to `u8/u16/u32` only and fell back to `u64`; a 16-byte set is `u128`. The runtime's `card` then transmutes to `u64`. | `src/sema/sema.odin` (both the const-eval and the expression path): size 8 -> `u64`, 16 -> `u128` | `bit_set_card_wide` |
| `K2 :: bit_set[0..<65]{32, 51, 64}; K5 :: transmute(u128)K2` loses bit 64 (and the inverse transmute loses it too) | the constant representation of a 128-bit image is a `(lo, hi)` pair, but the constant `transmute` copied only `int_value` (the low word) | `src/sema/sema.odin` transmute const path: carry `int_hi` when the target is 16 bytes | `bit_set_const_transmute_wide` |
| `x := ~K32; x == ~K32` is false for `K32: bit_set[0..<32]` (direct backend only) | the complement's named mask 0xffff_ffff was encoded as `and r64, imm32`, which sign-extends to 0xffff_ffff_ffff_ffff - a no-op - so the complement kept ones above the range; the stored copy truncates, the compared value does not | `src/backend/x64/module_emit.odin`: only use an imm32 for masks below 1<<31 (complement, `emit_mask_bits`) | `bit_set_complement_mask` |
| `bit_set[E]` where `E` starts above zero (e.g. `E :: enum {X = 2, Y = 5}`) | not a bug: the reference sizes the set by `max - min + 1` and indexes `value - min`; explicit backings index by `value`. Locked in as a regression test. | - | `bit_set_enum_offset` |

## Oracle quirks (not odinc bugs)

- `card` on an endian-backed set counts per byte lane: `card({0, 1})` of a
  `bit_set[0..<8; u16be]` is 512 in the reference (256 for `u32be`-style wider
  layouts). odinc returns the number of set elements, which is what the
  language specifies. The harness drops `LC` lines (and the `c=` field) when
  comparing with the oracle. Same quirk as `docs/operand_diff.md`.
- `for e in s` over a big-endian-backed set loops forever in the reference
  runtime (it yields the byte-swapped element without advancing). The
  generator therefore only iterates non-BE-backed sets.
- The reference rejects `len(s)`, `min(s)`, `max(s)` and casts between a set
  and an integer (`u8(s)`); only `transmute` converts. `len` is exercised on
  arrays/slices of sets, `min`/`max` are not applicable to bit sets.
- Range literals inside set literals (`bit_set[0..<8]{0..=3}`) are rejected.

## Known gap (documented, not fixed)

`card` (and other procedures that live in `base:runtime`) cannot be used in a
file with no imports at all: odinc loads the runtime package only when the main
file's text mentions a construct that needs it (`map[`, `context.`,
foreign-library imports), while the official compiler always preloads it. The
e2e tests therefore import `core:fmt`. Everything else in `base:runtime` that
sema implements as a builtin (`assert`, `panic`, `len`, `min`, ...) works
without imports.

## Results

Seed numbers refer to the generator revision that found them (the mapping is
deterministic per revision; the tool grew while sweeping).

- First 100-seed sweep of the initial revision: 10 divergences, all the
  complement-mask bug (direct wrong, SSA and oracle right), plus the two
  constant/`card` build failures found while validating the generator.
- After the fixes, on the final revision: **500 seeds (0..499), 500 clean,
  0 diverged, 0 invalid** with the oracle consulted for every program, and a
  separate 30-seed window at 1000 (1000..1029) also clean. Earlier revisions
  swept 0..99 and 0..499 clean as well (0 diverged).

```sh
ODIN_ROOT=/home/server/code/Odin ODINC_NO_CACHE=1 TMPDIR=/var/tmp \
  python3 tools/bitset_diff_gen.py --sweep 0 --count 500 --jobs 2 \
  --oracle /home/server/code/Odin/odin --oracle-always
```

The 500-seed final sweep ran on a loaded machine (~9-11 load average) in
about 20 minutes, three compiler invocations per seed (direct, SSA, oracle).
