# Binary size

## M8.189 (tentative) - binary size: attribution dump and first wins

The executable is text + rodata + data plus ELF headers and page padding.
The built executable carries no section headers (the image is written from
program headers only), so section sizes cannot be attributed from the outside:
the attribution has to come from the compiler itself.

### ODINC_DEBUG_EMIT_SIZES

`ODINC_DEBUG_EMIT_SIZES=1` makes `finish_module` print a report to stderr
(debug only, no output by default):

- section totals (text/rodata/data);
- text by category: entry stub, procedures (total and count), shared helpers,
  bounds helper, type-info region;
- the largest 40 procedures with their text offsets (a range can be sliced out
  of the executable for an objdump census) and a per-package aggregate;
- rodata by category: interned string blobs, `@(rodata)` globals, other;
- data by category: globals, TLS template, lazy data (type info, map info,
  static aggregate-literal temps) and how many data bytes are zero;
- type info: type-table count, needed count, bytes spent on table blobs and on
  `type_info_of` fixup blobs;
- byte-identical duplicate procedure bodies (ICF potential).

### Attribution

hello (`fmt.println("hi")`, 405 procedures), odinc at the start of this work:

| category | bytes |
|---|---|
| text | 734,390 |
| rodata | 27,473 |
| data | 457,472 |
| executable | 1,225,056 |

data was 5,176 globals, a 1,208-byte TLS template and 451,088 lazy type-info
bytes (the dense type table for all 1,773 types); 83% of the data image was
zero bytes.

OLS (`build src -collection:src=src -no-bounds-check`, 3,541 procedures):

| category | bytes |
|---|---|
| text | 12,534,502 |
| rodata | 100,947 |
| data | 874,208 |
| executable | 13,516,592 |
| oracle executable | 4,285,440 |

text was 12,378,031 bytes of procedures, 136,280 of type-info helpers, 11,743
of entry stub and 8,448 of shared helpers; data was 24,664 globals, a 1,512-byte
TLS template and 848,000 lazy type-info bytes, with 746,543 zero bytes. The type
table holds 3,388 types but only 661 are referenced. 553 procedure bodies are
byte-identical duplicates (356,241 bytes).

Instruction census of the text segment (objdump over the raw image):

| hello | share of text bytes |
|---|---|
| `mov` | 59.3% |
| `lea` | 9.1% |
| `movabs` | 1.7% |
| branches (je/jmp/jne/jge/jle/jl/...) | ~7% |

72.9% of the `mov` bytes are `[rbp +/- disp]` loads/stores: the direct emitter
materializes every intermediate value in a frame temp. In OLS, `movups` was
19.4% of the text (fully unrolled aggregate copies).

Final breakdown from the report after the fixes: hello text 723,401 (405
procedures, 688,171 bytes; type-info region 31,866) and data 457,472; OLS text
10,165,697 (3,541 procedures, 10,015,456 bytes; type-info region 132,232;
entry stub 9,888; shared helpers 8,121) and data 874,208.

### Fixes

1. **Shortest encoding for `mov r64, imm`** (`src/backend/x64/encoder.odin`).
   The encoder always emitted the 10-byte movabs form. It now picks the
   shortest exact encoding: `mov r32, imm32` when the value fits u32 (5-6
   bytes, zero-extends), `mov r/m64, imm32` when it fits i32 (7 bytes,
   sign-extends) and movabs only otherwise. Encoder tests cover all three.
   Measured: OLS text 12,534,502 -> 12,303,625 (-230,877); hello text
   734,390 -> 723,401 (-10,989).

2. **`rep movsb` for large aggregate copies** (`emit_copy_bytes`). Copies were
   fully unrolled (a 16-byte block per load/store pair), so a 160-byte struct
   copy was ~20 instructions; 48 bytes and up now use `rep movsb` (fixed
   setup, RSI/RDI/RCX saved so the clobber set does not change). Measured: OLS
   executable 12,656,688 -> 10,453,040 (-2,203,648, -17.4%) in that build; the
   largest single procedure (`is_symbol_same_typed`) went from 204,983 to
   136,185 bytes. hello did not change (its aggregates are below the
   threshold).

Final sizes in this worktree:

| program | before | after | |
|---|---|---|---|
| empty main | 4 KB | 4,137 | - |
| fmt.println hello | 1,225,056 | 1,212,768 | -1.0% |
| OLS, -no-bounds-check | 13,516,592 | 11,149,104 | -17.5% |

(OLS oracle for the same command: 4,285,440.) Both binaries run and print
their expected output (`hi`, `ols version dev`).

### Investigated and rejected: type-info pruning

Only emitting type-info blobs for the needed closure (661 of 3,388 types in
OLS) saved 630,528 bytes of data in OLS and 411,616 in hello, and halved the
type-info helper text. It is unsound as implemented and was reverted: with it,
`fmt.println(42)` / `fmt.println("hi")` print empty values (the formatted
string is empty; `strconv`-free exits still work). A bisection build with
independent switches showed that restoring the full type table fixes it and
toggling the other two fixes does not change it. The type set that reaches
`__type_info_of` at runtime is therefore not the checked-AST needed closure:
the seeding likely misses implicit boxing at call boundaries (only explicit
`.Conversion` to `any`, `typeid` literals, `type_info_of` and TYPEID globals
are marked today). This remains the largest single data-size lead.

### Remaining leads

- Procedure text is the whole game in OLS (12.5 MB of a 13.5 MB image before
  the fixes, 10.1 MB after). The dominant term is frame-temp traffic
  (`mov [rbp-d], reg` / `mov reg, [rbp-d]`), which needs register allocation
  (the SSA backend's job) or a real peephole pass over instruction boundaries.
- Jump shortening: every branch is rel32; 2.5% of OLS text would shrink with
  rel8 forms, but that needs a compaction pass that re-bases fixups.
- Identical code folding: 356 KB of duplicate bodies in OLS, again needing a
  text compaction pass.
- bss: ~85% of the data image is zero bytes including initialized type info, so
  page-granular zero runs would need split PT_LOAD segments to pay off.

### Suites

- `odin test src/backend/x64` (with `ODINC_BIN`): 116 tests, all pass.
- `odin test src/ir`: pass.
- `tests/e2e.sh` (full): pass.
- hello and OLS binaries run and print their expected output (`hi`,
  `ols version dev`).
