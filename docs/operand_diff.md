# Operand-handling differential sweep (`tools/operand_diff_gen.py`)

A deterministic program generator plus differential harness for the operand
width, endianness and slot-handling family of backend bugs. Each seed produces
exactly one Odin program (a local splitmix64 PRNG, independent of Python's
`random`), prints one hex line per expression, and can be rebuilt with either
backend; any stdout difference between `-backend:direct` and `-backend:ssa` is
a bug.

## Usage

```sh
python3 tools/operand_diff_gen.py --seed 205                 # print one program
python3 tools/operand_diff_gen.py --seed 205 --out p.odin
python3 tools/operand_diff_gen.py --sweep 200 --count 300 --jobs 2 \
    --oracle /home/server/code/Odin/odin                      # differential sweep
python3 tools/operand_diff_gen.py --minimize p.odin           # ddmin a divergence
```

The sweep builds every program twice (`ODINC_NO_CACHE=1`, `-no-cache`, one
build/run timeout each), compares exit code and stdout, and keeps the diverging
programs under `--keep` (default: a fresh directory under `$TMPDIR`). With
`--oracle` the official compiler also builds the program, so a finding can be
classified as "odinc wrong" or "oracle quirk" immediately. `--minimize` removes
`// op` blocks while the direct/SSA divergence persists and writes the smallest
reproducing program.

## Coverage

Per program: two locals of five randomly chosen integer types (8/16/32/64/128
bits, signed and unsigned, endian-distinct variants `u16le/be`, `i32le/be`,
`u64le/be`, ...), a fixed array and a slice over it, a map with an integer key,
a map with an endian key, a dynamic array, a pointer into an array, a fixed
`#soa` array, a dynamic `#soa` array, a plain struct, and `bit_set` locals of
`{0..<8; u16le}`, `{0..<8; u16be}`, `{0..<16; u16be}`, `{0..<8}` (u8) and
`{0..<8; u32be}` plus bit-set fields in the `#soa`/plain structs, an array of
bit sets and a map of bit sets.

Operations mix, on every kind of location: arithmetic with immediates and with
other values (`+ - * / % & | ~ << >>`, division by nonzero constants, shift
counts below the width), comparisons against immediate edge values (`0`, `1`,
all ones, the sign bit, ...) and against other values, compound assignments,
conversions between any two types (both directions printed), stores of computed
expressions, if/else on a comparison, calls to same-typed helper procedures (so
operands are staged across the ABI), pointer-helper calls, and bit-set algebra
(`|`, `&`, `&~`, `-`, complement, membership, cardinality).

Every value is printed as `%016x` of both `u<width>(v)` and `u64(v)` (the latter
shows sign/zero extension), 128-bit values as high/low halves, bit sets as the
transmuted backing word plus `card`.

## Results

After the fixes below, sweep `200..999` (800 seeds, jobs 2) is **800 clean, 0
diverged**. The three divergences were found by intermediate sweeps of the
first 60 seeds; seed numbers refer to the generator revision that found them
(the mapping is deterministic per revision and the tool was extended during
the sweep).

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 200 | `bs: bit_set[0..<8; u16le]`; `bs - {4, 7}` | SSA lowered one-word bit-set `+`/`-` as integer add/sub instead of union/difference (two-word and memory sets were already correct) | `src/ir/lower.odin` `lower_binary` bit-set case; e2e `bit_set_one_word_algebra` |
| 228, 238 | `t: u16be = 0xe6cd; u := u128(t)` | scalar-to-pair conversion used the narrow value as the low word and shifted the high fill by 63 in the narrow type, leaving stale register bits | `extend_scalar_to_pair`; e2e `pair_extension_narrow` |
| 205 | `m := map[int]u128{1 = 1 << 127}; m[1] -= C` | sema's hand-built binary for map compound assignment left an untyped constant at its default one-word type, so the 128-bit pair forms lost its high half (direct: stale RDX; SSA: high word dropped) | `src/sema/sema.odin` map compound path; e2e `map_128_compound` |

Follow-up from seed 205: with a *typed* one-word right operand (`m[1] += y`,
`y: u64`) the frontend is just as lax, and the direct emitter stored a stale
RDX as the pair's high word. `emit_pair_operand` now widens one-word operands
of a 128-bit binary (e2e `pair_narrow_operand`). The reference rejects those
programs ("Mismatched types in binary expression"); odinc accepting them is a
separate conformance gap, but an accepted program must never compute silently
wrong code.

## Oracle quirk (not an odinc bug)

`card()` on a bit set whose backing type is big-endian returns the byte-swapped
count in the reference compiler: `card({0, 1, 4})` of a
`bit_set[0..<8; u16be]` is 3 under odinc but 0x300 = 768 under the oracle
(the popcount keeps its per-byte lanes), and a u32be backing multiplies it by
2^24. odinc's count is the plain number of set elements, which is what the
language specifies; the differential harness therefore ignores the `card`
column when classifying against the oracle.
