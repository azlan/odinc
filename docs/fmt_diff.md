# fmt formatting differential sweep (`tools/fmt_diff_gen.py`)

A deterministic program generator plus differential harness for `core:fmt`:
the formatting engine is big runtime generic code (reflection over type info,
integer/float formatting, precision/padding/width/flags) dispatched through
`..any` variadics, so it is an excellent stress test for specialization, type
info and the variadic/`any` ABI. Each seed produces exactly one Odin program
(a local splitmix64 PRNG, independent of Python's `random`), prints one tagged
line per expression (`L%03d ...`), and is rebuilt with `-backend:direct`,
`-backend:ssa` and (optionally) the official compiler; all of them must agree
on stdout bytes and exit code.

## Usage

```sh
python3 tools/fmt_diff_gen.py --seed 7                  # print one program
python3 tools/fmt_diff_gen.py --sweep 0 --count 100 --jobs 2 \
    --oracle /home/server/code/Odin/odin --odin-root /home/server/code/Odin
python3 tools/fmt_diff_gen.py --minimize prog.odin      # ddmin a divergence
```

Without `--oracle` the sweep compares the two odinc backends. With
`--oracle` the official compiler also builds and runs *every* seed (not only
the diverging ones), so a bug where both backends agree with each other but
not with the reference is caught too. Diverging programs are kept under
`--keep` (default: a fresh directory under `$TMPDIR`) together with the
stdout of each compiler. `--minimize` removes whole `// op` blocks while the
direct/SSA divergence persists.

Seed numbers refer to a generator revision: the generated header records the
revision (`rev 1` today), and extending the generator can change what a seed
produces.

## Coverage

Per program (all locals declared with randomized edge values):

- integers of every width and sign: `i8..i128`, `u8..u128`, `int`, `uint`,
  `uintptr` plus endian types `u16be`, `i32le`, `u64be`, `i16le`, with edge
  patterns (0, 1, all ones, sign bit, max/min, random) written as signed
  decimals, hex or `transmute(T)(uN(...))` so the sign bit survives the
  constant range check;
- floats: `f16`, `f32`, `f64`, `f16be`, `f32be`, `f64le` including NaN,
  +Inf/-Inf, -0.0, subnormals, max finite and ordinary values (specials via
  `transmute(T)(uN(0x...))` so the exact bit pattern is fixed);
- `complex32/64/128`, `quaternion64/128/256`, `bool`, `rune`, `string`
  (ASCII, UTF-8, empty, embedded NUL, escapes, quote), `cstring` (set and
  nil), enums (u8, i16, u16be-backed), bit sets (`bit_set[0..<8]`,
  `bit_set[0..<16]`, `bit_set[0..<8; u16be]`), `typeid`, nil pointers
  (`^i32`, `^Outer`, `rawptr`), `[4]i32` array, slice, `[dynamic]i32`,
  `map[int]i32`, `map[string]u64`, nested and `using` structs, a union of
  `i32/f64/string/Inner/bool/u128`, `any` boxes, and a `matrix[2,3]f32`.

Verbs per family come from a per-family pool and include the deliberately
wrong ones: fmt prints deterministic `%!verb(type=value)` markers for them,
which exercises fmt's bad-verb path as well. Excluded by construction:
`%p` on anything but a nil pointer (it prints the data address of a slice),
map values (iteration order is random), and any value holding an address.
Maps are printed as `len`, per-key lookups (including missing keys and
comma-ok) and iteration over a sorted key array.

The format strings themselves are varied as well: literal specs with every
flag (`- 0 + space #`), width and precision; `%v`, `%#v`, `%w`, `%T`, `%%`,
`{{`/`}}`, `{:v}`; concrete verbs `%d %i %u %x %X %o %b %c %r %s %q %f %e %E
%F %g %G %z %U %h %H %m %M %t %p`; constant format strings (`FMT_k ::
"..."`); runtime-assembled format strings (constant pieces concatenated into a
variable, then `fmt.tprintf`-built full formats); and every entry point:
`printf`, `println`, `print`, `tprintf`, `aprintf`, `bprintf` (into a fixed
buffer), `sbprintf` (into a `strings.Builder`), plus variadic spreads
(`fmt.printf(f, ..args)` with `args: []any` and `fmt.println(..args)`).

## Results

`rev 1`, sweeps `0..499` and `500..999` (1000 seeds, `--jobs 2`,
`--oracle`): **1000 clean, 0 diverged** - direct, SSA and the official
compiler agree on stdout bytes and exit code for every seed (2026-12-24).

The sweep's first run (12 seeds) found one real divergence, fixed before the
500-seed run:

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| 10 | `x := transmute(u16be)(u16(0x55))`; print `x`, `u16(x)`, `transmute(u16)(x)` | SSA lowered a register-to-register transmute as a plain Bitcast. A big-endian scalar's register value is not its raw memory image (stores/loads byte-swap it), so the swap was skipped: `transmute(u16)(x)` printed `0x55` instead of `0x5500` and the value read back from memory disagreed with the reference. The direct backend and the oracle go through memory. | `src/ir/lower.odin` Transmute case: if either side has big-endian storage (BE scalar or bit set with BE backing), fall through to the typed temp object whose store/load apply the endian conversion; e2e twin `transmute_endian_memory_roundtrip` |

No oracle oddities were needed to explain any program: every seed is
byte-identical across all three compilers.
