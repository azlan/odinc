# String / rune / UTF-8 / UTF-16 differential sweep (`tools/string_diff_gen.py`)

A deterministic program generator plus differential harness for string
handling: byte content, rune decoding, slicing, iteration, the `strings`
helpers, cstring/`[]u8` conversions, switches, formatting, maps and UTF-16.
Each seed produces exactly one Odin program (a local splitmix64 PRNG,
independent of Python's `random`), prints tagged hex dumps of every result,
and can be rebuilt with either backend; any stdout or exit-code difference
between `-backend:direct`, `-backend:ssa` and the official compiler is a bug.

## Usage

```sh
python3 tools/string_diff_gen.py --seed 205                  # print one program
python3 tools/string_diff_gen.py --seed 205 --out p.odin
python3 tools/string_diff_gen.py --sweep 0 --count 500 --jobs 2 \
    --oracle /home/server/code/Odin/odin                     # three-way sweep
python3 tools/string_diff_gen.py --minimize p.odin           # ddmin a divergence
python3 tools/string_diff_gen.py --minimize p.odin --minimize-vs-oracle --oracle ...
```

The sweep builds every program with both backends (`ODINC_NO_CACHE=1`,
`-no-cache`, one build/run timeout each). With `--oracle` the official
compiler builds every program too, so each seed is classified as:

- `clean`: direct == SSA == oracle (stdout and exit code);
- `DIVERGE`: direct != SSA (with the oracle's answer shown per backend);
- `ORACLE_DIFF`: direct == SSA but both differ from the oracle;
- `ORACLE_REJECTS`: the oracle refuses the program odinc accepts;
- `INVALID` / `TIMEOUT`: both backends failed to build / timed out.

`--keep` keeps the generated sources and each side's stdout; `--minimize`
drops whole `// op` blocks while the chosen comparison still diverges.

## Coverage

Eight string values per program, each drawn from a different flavor:

- random raw bytes (any of 0..255, length 0..24);
- valid UTF-8 built from 1-4 byte runes (ASCII, boundary code points
  U+0080/U+07FF/U+0800/U+FFFF/U+10000/U+10FFFF, CJK, emoji, combining marks);
- malformed sequences: lone continuation bytes, overlong encodings
  (`C0 AF`, `E0 80 AF`, `F0 80 80 AF`), surrogate halves (`ED A0 80`),
  CESU-8 surrogate pairs, truncated sequences (`E2 82`, `F0 9F 92`), values
  past U+10FFFF (`F4 90 80 80`, `F5 80 80 80`), `FE FF`, a UTF-8 BOM,
  embedded NULs;
- valid runes mixed with the malformed ones;
- ASCII text with whitespace and punctuation (including the empty string);
- repeated units (`"ab"` x N, one multi-byte rune x N, `\x80` x N);
- a prefix or extension of an earlier value (so prefix/suffix/split/trim and
  switch cases meet exact, partial and empty matches);
- valid runes with random NULs inserted.

Operations (each a `// op` block, ~48-62 per program, sampled uniformly from
37 shapes):

- `len`, indexing at a random byte, slicing at arbitrary `[a:b]` offsets and
  at rune boundaries discovered by iterating (clamped, never out of bounds);
- `for r, i in s` and `for r in s`, printing every index/rune pair;
- `utf8.rune_count`, `strings.rune_count`, `utf8.valid_string`;
- `utf8.decode_rune` at every possible offset (including the empty tail),
  `utf8.decode_last_rune`, `utf8.encode_rune` on a pool of literal runes
  (including invalid values such as surrogates, -1 and 0x110000),
  `utf8.string_to_runes`;
- `utf16.encode_string` / `decode` / `decode_to_utf8` / `rune_count` /
  `decode_rune_in_string` through `string16`;
- string comparison `== != < <= > >=`;
- `strings.concatenate` and constant `"a" + "b"`;
- `strings.has_prefix/has_suffix/contains/index` with the other value, an
  empty needle, a random slice and fixed needles (including `\xff` and `€`);
- `strings.split` / `split_n` with `""`, `","`, `"\x00"`, `"\xff"`, `"€"`,
  another value and a random slice as separator; `strings.join`;
- `strings.trim/trim_left/trim_right/trim_space`, `trim_prefix/trim_suffix`,
  `to_lower/to_upper`, `fields`;
- cstring conversions: `unsafe_string_to_cstring` (and back through
  `string(cstring)`), `clone_to_cstring`, a `cstring` literal;
- `[]u8` -> string (with and without a trailing zero, all-NUL, empty) and
  `[N]u8` -> string for full and partial slices, plus `cap` of the fixed array;
- string switches on a value, a slice and a concatenation, with an exact
  match, a two-literal case and the default;
- rune literals and escapes (`'\n'`, `'\x00'`, `'\xff'`, `'\u20ac'`,
  `'\U0010FFFF'`, `'\uD800'`, ...) printed as `u32`;
- `fmt` prints with `%v %q %s`, field widths and precision on strings and
  runes;
- `map[string]int` and `map[rune]int` hashing/equality: insert, compound
  assign, comma-ok lookup, a lookup with a same-content string built byte by
  byte (different backing memory), delete-all; never iteration order.

`cap` is only exercised on the fixed array: at the pinned oracle commit
`cap` rejects strings and slices.

## Results

Sweep `0..499` (500 seeds, jobs 2, `--oracle`): **500 clean, 0 diverged**
(direct == SSA == oracle on every seed).

The first 60-seed sweep of the initial generator found two real bugs, both
fixed with e2e twins:

| shape | direct / SSA | oracle | root cause | fix |
|-------|--------------|--------|------------|-----|
| `u32('\uD800')`, `E :: enum {A = '\uD800'}`, `[int('\uD800') - 0xFFFD]int` | `0000d800` | `0000fffd` | parser2 keeps a char literal's raw escape value; the official parser turns an invalid code point (a surrogate) into `Rune_Error`, and every consumer sees `0xFFFD` | `src/sema/sema.odin` `char_literal_value` at every value consumer (const eval, array lengths, cheap enum eval, checked lowering, enum registration fast paths); e2e `rune_literal_invalid_constant` |
| `#reverse for c, i in s` with `s := "a\xed\xe2\x82\xacb"` | `r 5 62 4 ac 3 82 2 e2 1 ed 0 61` (raw bytes) | `r 5 62 2 20ac 1 fffd 0 61` | reverse string ranges fell through to the generic range lowering (bytes / UTF-16 units walked backwards). The official lowering is `end := len(s); for end > 0 { c, w := string_decode_last_rune(s[:end]); end -= w; bind(c, end) }` | sema routes reverse strings to `For_String` with a `reverse` flag; direct emitter and SSA lowering implement decode-last (ASCII fast path, 4-byte lead scan, `start+width != end` -> Rune_Error/width 1, UTF-16 surrogate pairing from the end); e2e `reverse_string` |

`strings.last_index_rune(s, '\uDFFF')` on invalid bytes surfaced the second
bug through the stdlib: `last_index_rune` uses `#reverse for c, i in s` for
`Rune_Error`.

## Documented conformance gaps (fixed 2026-12-25)

These were accepted-by-odinc / rejected-by-oracle (or different-content)
cases the generator surfaced, outside the string-differential fix scope at
the time. All three are now fixed (see the entries below).

- `"\uD800"` inside a **string** literal: parser2 encoded the surrogate as
  CESU-8 (`ED A0 80`), the oracle substitutes `Rune_Error` (`EF BF BD`).
  Fixed in the over-acceptance round (2026-12-25) in
  `src/parser2/shared.odin` (`decode_string_literal`, per-escape
  substitution); the rune-literal form was already fixed in sema (above).
- Runtime string concatenation `s1 + s2`: odinc accepted it, the oracle
  reports `String concatenation is only allowed with constant strings`.
  Fixed in the same round: `+` on strings now requires constant operands.
- `u32(-1)` (a negative constant converted to an unsigned type): odinc
  accepted and truncated, the oracle rejects the constant conversion.
  Fixed in the same round (the whole constant-conversion range family;
  see `docs/langtest_sweep.md`).
