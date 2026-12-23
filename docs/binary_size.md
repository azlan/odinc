## M8.241 (tentative) - direct backend: a dead-write drop must update the recorded start (correctness)

The dead-write drop (M8.238 change 2) removes the previous instruction's
bytes when the next one fully overwrites its register. The emitting helpers
capture `start := len(e.code)` before the drop and reuse it afterwards for the
dead-write and address-fold records. When the dropped instruction is longer
than its replacement, that start is stale: it points past the end of the
code. A following address fold (`lea rax, [rbp-disp]` + a load of `[rax]`
into RAX) then resizes the code back to the stale start - and `resize` on a
`[dynamic]u8` zero-*extends* when the target is larger, splicing zero bytes
into the instruction stream. OLS hit it in `core:odin/parser`'s
`is_token_field_prefix`: after `advance_token(p)` the fall-through ran into
three zero bytes and a garbage instruction (SIGSEGV/SIGILL).

`peep_dead_before` now returns the post-drop start and every call site uses
it for the records it makes afterwards. Minimal repro: parsing
`foo :: proc(#const scale: uint) ---` with `core:odin/parser`. Unit
regression `test_dead_drop_keeps_recorded_starts_current`, e2e
`hash_field_prefix_parse`. The OLS test suite now passes 1115/1115 under the
direct backend. hello is byte-identical; bst 471,056 -> 462,864 B (the stale
extensions and the jump-relaxation cascade they caused are gone) with
identical output.

## M8.238 (tentative) - direct backend: shared type-info zero arrays, dead-write drops, 32-bit rip leas

Round 7 on OLS. The round is based on b2dfb74c rather than main's tip: the
Name_Index commit 2bbd191e breaks OLS builds (see "Base" below). Three rules
survived measurement; the census's biggest items were re-measured and stay
structural.

Baseline in this worktree at b2dfb74c, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) 423,216 direct / 421,360 SSA; OLS (`/var/tmp/ols_size5`,
`build src -collection:src=src -no-bounds-check`) **exe 5,508,192**, text
5,161,326 / rodata 101,721 / data 238,608. Frame operands: local 182,501,
arena 128,384, permanent 164,336; 236,418 disp8 against 235,409 disp32;
memory-operand bytes 1,653,275.

### Attribution

Census of the round's tree (disassembly of the dumped text image, 1,352,449
instructions, 5,138,705 bytes): `mov` 2,271,289 / 478,485, `lea` 664,788 /
116,602, `movups` 444,662 / 93,020, `push` 215,066 / 136,725, `add` 198,539 /
50,238, `movzx` 160,595 / 32,942, `pop` 145,465 / 130,728, `sub` 143,553 /
33,077, `cmp` 124,444 / 31,149, `call` 104,216 / 20,548, `je` 104,180 /
27,706, `test` 93,000 / 31,000, `jmp` 92,921 / 27,661, `xor` 69,067 / 33,481,
`rep` 41,589 / 17,750.

Memory operands by base and displacement: rbp disp32 243,627, rbp disp8
120,284, r15 disp8 110,290, rsp disp8 22,732, rip 8,190. The disp32 mass is
structural: the 128-byte disp8 window is filled with the hottest locals (a
second arena window was re-checked against the permanent-temp buckets and
still covers too little of a long tail to pay for its base register), and the
permanent-temp region is addressed from the far side of the arena by
construction.

Aggregate copy volume (temporary counters, not committed): `copy-to` 26,194
calls moving 2,488,540 bytes, `copy-rbp-to-rbp` 8,323 / 380,102, `copy-rax-rcx`
6,259 / 681,540. Aggregate `Init_Local` copies: 392 struct-literal calls
(128,776 bytes) and 2,987 other calls (355,347 bytes), so literal construction
is not where the copies are - they move semantic values.

Type-info: 273 structs, 1,088 fields, 12 tagged fields; the tags arrays alone
were 17,408 bytes, almost all zero.

### Changes

1. **One shared zero region for type-info field tags and flags.**
   `Type_Info_Struct` carries a tags array (16 bytes per field) and a flags
   array (1 byte per field) for every struct, but almost no field has a tag
   and almost none is using/subtype/#soa-split. Arrays that are entirely zero
   now point into one shared zero region, reserved once and wide enough for
   the widest struct in the table; the runtime only reads them, and a zeroed
   header is the empty string it read before. OLS data 238,608 -> 220,760
   (type-info table data 209,256 -> 191,408).
2. **A flag-neutral write the next instruction fully overwrites is dropped.**
   The encoder remembers a mov/movzx/movsx/movsxd/lea that wrote one register
   and nothing else; when the next instruction fully overwrites that register
   without reading it, the first is dead and its bytes are removed. The chain
   is anchored on adjacency (any emitted byte breaks it) and dropped at label
   binds, since a drop removes bytes and a bound label's recorded offset must
   not move under it. OLS text 5,161,326 -> 5,156,302; hello direct 423,216
   -> 417,712.
3. **32-bit rip-relative lea in fixed-address output.** `lea reg, [rip +
   disp32]` only needs REX.W to compute a 64-bit address; in a fixed-address
   image (everything below 4 GiB) the 32-bit form computes the same address
   and zero-extends it, one byte shorter - 7,702 sites in OLS. Shared objects
   keep the 64-bit form (`Emitter.pic`, set from the module's shared flag).

### Measured and rejected

- **Dead jumps after an unconditional transfer** (re-attacked): keeping the
  cache bookkeeping and dropping only the bytes still segfaults OLS. A
  procedure-by-procedure disassembly comparison shows the only differences
  are removed `jmp`s, so a dropped jump was live at runtime even though the
  emitter's `flow_unreachable` said otherwise. The flag is not a proof of
  unreachability; 6.7 KB stay unlost.
- **Compound assignment with a slot RHS as a memory operand**: 341 bytes of
  text, not worth the extra path.
- **Absolute `mov r32, imm32` for rip leas** (5 bytes instead of 6) would need
  a 32-bit absolute relocation kind in the linker, its cache and the fold
  pass: the 32-bit lea above takes half of that win for a fraction of the
  work.
- **`mov r64, -1` via push imm8/pop** (sign-extends exactly): 207 sites,
  828 bytes.
- **Destination-direct struct literals**: bounded by the measured
  struct-literal Init_Local copies (392 calls), about 10 KB.

### Results

| step | OLS text | OLS exe | hello direct | hello SSA |
|---|---|---|---|---|
| baseline | 5,161,326 | 5,508,192 | 423,216 | 421,360 |
| 1. shared zero arrays | 5,161,326 | 5,490,336 | 421,808 | 419,952 |
| 2. dead-write drops | 5,156,302 | 5,486,240 | 417,712 | 419,952 |
| 3. 32-bit rip leas | **5,148,590** | **5,478,048** | **417,712** | **415,856** |

Final: OLS 5,508,192 -> **5,478,048** (-30,144, -0.55%), text 5,161,326 ->
**5,148,590** (-12,736, -0.25%). hello 423,216 -> **417,712** direct /
421,360 -> **415,856** SSA, both well under 500 KB.

### Base

main's tip could not build OLS in this environment: `2bbd191e types:
one-probe Name_Index over aliases/named_ids/suffix_ids` makes `slice.sort`
fail with `constant 'SIGN' is not a compile-time constant` (repro: a program
importing core:slice and calling slice.sort; bisected over the 16 commits
after a6fa3ec0). Instrumenting find_named against the plain maps shows the
index returning stale ids for mangled nested procedure names
(`__pkg4$V$nested...`: index 1024, maps 1023): a Table whose name maps were
merged shares the index pointer with another table whose maps still hold the
fresh registrations. The round therefore sits on b2dfb74c, the last commit
before the regression (and the first with the repaired e2e script).

### Coverage

- hello prints `hi` on both backends; OLS builds and runs (`ols version
  dev`).
- `odin test src/backend/x64`: 144 pass (the rip lea test now covers the
  32-bit form and the PIC form); `src/sema`: 59 pass; `src/ir`: 54 pass.
- `tests/e2e.sh` (full): 1,536 cases pass; the one failure,
  `endian_field_leaf_operand`, fails identically with the unmodified
  compiler at b2dfb74c (verified), so it is pre-existing.
- `tests/run.sh` (full): all sections pass and the native spike prints
  `ok`; the paused LLVM backend's scalar corpus shift case fails as it does
  at main.

## M8.237 (tentative) - direct backend: slot memory operands, interned type-info names, pushed R15

Round 6 on OLS after the M8.235 round. The census is re-taken on the
rebased tree and the remaining mass is again the stack-machine frame traffic
and disp32 operands; three encoding rules survived measurement this time, and
two larger ones were re-measured and rejected with their numbers.

Baseline in this worktree at main 9ef8f941, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) 427,824 direct / 421,872 SSA; OLS (`/var/tmp/ols_size5`,
`build src -collection:src=src -no-bounds-check`) **exe 5,545,584**, text
5,190,748 / rodata 101,648 / data 243,232 - 1,360,606 instructions in 3,559
dumped procedures. Frame operands: local 182,481, arena 129,593, permanent
164,466; 237,607 disp8 against 235,531 disp32; memory-operand bytes 1,656,271.

### Attribution

Per mnemonic (bytes, instructions): `mov` 2,310,572 / 487,771, `lea` 673,506 /
116,794, `movups` 444,664 / 93,020, `push` 209,505 / 133,950, `add` 197,098 /
50,282, `movzx` 162,547 / 33,394, `pop` 145,809 / 130,924, `sub` 142,554 /
33,123, `cmp` 122,239 / 31,220, `je` 104,186 / 27,705, `jmp` 93,053 /
27,685, `call` 104,328 / 20,570, `test` 93,156 / 31,052, `xor` 69,331 /
33,580.

Memory operands by base and displacement: rbp disp32 244,103, rbp disp8
123,848, r15 disp8 111,548, rsp disp8 22,732, rip 8,196. Jumps are relaxed:
55,396 short against 33,658 near, of which only 2,243 would fit a short form
today - the rest are separated by more than 127 bytes of block, which is
layout, not encoding.

Aggregate copy volume, measured with temporary counters (not committed):
`emit_copy_bytes_to` 26,194 calls / 2,488,540 bytes copied,
`emit_copy_rbp_to_rbp` 8,323 / 380,102, `emit_copy_bytes` 6,259 / 681,540.
Aggregate `Init_Local` copies alone: 392 struct-literal calls (128,776
bytes) and 2,987 other calls (355,347 bytes) - the copy work is semantic
value traffic, not literal construction.

### Changes

1. **A slot operand is read as an ALU/compare memory operand.** A binary
   operation whose right operand is a plain frame slot loaded it into RCX
   first (`mov rcx,[slot]` 7 + `add rax,rcx` 3); the ALU's r, r/m form reads
   the slot itself (`add rax,[slot]`, 7) - 3 bytes shorter per site, and no
   register is loaded, so nothing has to be proven dead. Only u32 and 64-bit
   kinds qualify (narrower ones load with an extension or normalization a
   plain memory operand would not reproduce), compares require the 64-bit
   form (a 32-bit leaf load zero-extends first), and bit-set/boolean compares
   keep their own operand handling.
2. **Type-info name strings are interned.** Type-info blobs store every
   field, package, enum-member and parameter name inline in the data image;
   the same names repeat across hundreds of types ("data", "len", a package
   name once per type in it). The name bytes now share one copy - the header
   is a {ptr, len} pair, so two fields pointing at the same bytes are exactly
   equivalent: data 243,232 -> 238,608, type-info table data 213,880 ->
   209,256.
3. **The prologue pushes R15 instead of storing it.** The caller's R15 is
   kept in [rbp-8]; a push of it, emitted while RSP is still RBP, lands in
   that exact slot in 2 bytes where the store took 4. The frame reservation
   (patched after the body) is padded by 8 so calls still see a 16-byte
   aligned RSP; the epilogue is unchanged.

### Measured and rejected

- **Dead jumps after an unconditional transfer** (M8.233's rejection,
  re-attacked): keep the cache bookkeeping (the label record and the
  back-edge restore) and drop only the jump bytes. OLS still segfaults at
  startup. Comparing every changed procedure's disassembly between the two
  builds shows the only differences are removed `jmp`s - so at least one
  dropped jump was live at runtime even though the emitter's
  `flow_unreachable` said otherwise. That flag is not a proof of
  unreachability and the 6.7 KB stay unlost.
- **Compound assignment with a slot RHS as a memory operand**
  (`x op= y` loading the old value first, then `op rax,[y]`): 341 bytes of
  text. Too small to carry its own risk; not landed.
- **Destination-direct struct literals** (build `x := T{...}` in x's slot
  instead of a temp plus a copy): bounded by the measured Init_Local copy
  392 calls / 128,776 bytes, i.e. about 10 KB of text - the copies are cheap
  rep sequences for the large literals. Not worth the central-path change.

### Results

| step | OLS text | OLS exe | hello direct | hello SSA |
|---|---|---|---|---|
| baseline | 5,190,748 | 5,545,584 | 427,824 | 421,872 |
| 1. slot ALU/compare operand | 5,183,570 | 5,537,392 | 427,824 | 421,872 |
| 2. interned type-info names | - | 5,532,768 | - | - |
| 3. R15 via push | **5,177,520** | **5,524,576** | **427,312** | **421,360** |

Final: OLS 5,545,584 -> **5,524,576** (-21,008, -0.38%), text 5,190,748 ->
**5,177,520** (-13,228, -0.25%). hello 427,824 -> **427,312** direct /
421,872 -> **421,360** SSA, both well under 500 KB.

### Coverage

- hello prints `hi` on both backends; OLS builds and runs (`ols version
  dev`).
- `odin test src/backend/x64`: 143 pass; `src/ir`: 54 pass (with
  `ODINC_BIN`); `src/sema`: 59 pass.
- `tests/e2e.sh` (full): 1,535 cases pass, 0 fail.
- `tests/run.sh` (full): every section passes (e2e, incremental, replay,
  interface pruning, session) and the native spike prints `ok`. The only
  failing unit package is the paused LLVM backend's scalar corpus shift
  case, which fails identically at main.

## M8.235 (tentative) - direct backend: stack-staged constants, one outgoing area, push staging beside stack arguments

This round re-measures OLS (`/var/tmp/ols_size5`, the same tree as
`/var/tmp/ols_incr`) after the M8.233/M8.234 rounds and ranks what is left by
disassembling the dumped text image (`ODINC_DEBUG_EMIT_DUMP` + `objdump -D -b
binary -m i386:x86-64`): per-mnemonic and per-shape byte histograms, disp8 vs
disp32 by base register, and consecutive-pair totals. Five rules survived
measurement.

Baseline in this worktree at main e3e0ea83, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) 440,112 direct / 434,160 SSA; OLS **exe 5,815,920**,
text 5,464,808 / rodata 101,648 / data 243,232 - 1,312,730 instructions,
3,559 procedures. Identical bodies: 141 procedures (35,571 bytes) left after
folding 506 (213,016 bytes). Value-cache hits 17,411, address folds 11,502.

### Attribution

Per mnemonic (bytes, instructions): `mov` 2,762,214 / 570,339, `lea` 679,441 /
118,204, `movups` 469,778 / 98,878, `add` 203,113 / 51,573, `movzx` 160,993 /
33,060, `sub` 148,953 / 34,512, `cmp` 122,239 / 31,220, `je` 104,446 /
27,705, `call` 98,102 / 20,570, `jmp` 93,254 / 27,685, `push` 79,808 /
64,183, `xor` 68,995 / 33,448, `pop` 63,861 / 61,157.

Frame memory operands by base and displacement: rbp disp32 268,268, rbp
disp8 122,537, r15 disp8 123,394 (r15 disp32 4,668) - 259,830 disp32 operands
are worth ~780 KB of pure displacement against the disp8 form. A second arena
window was already measured and rejected in M8.233; the buckets were
re-checked (perm accesses by 256-byte distance above the window: 15,833 in the
first, then 12,530, 10,929, ... 113,624 past 2 KB) and confirm that one extra
window covers too little of a long tail to pay for its register.

Jumps are already relaxed: 55,396 short branches against 33,658 near ones,
and only 2,243 of the near ones (6.7 KB) would fit a short form at their
current distances - block layout, not encoding, is what keeps them near.

The instruction stream is dominated by the stack machine's frame traffic, and
what remains addressable by a *local* rule is the repeated setup around it:
constant materialization into registers, the per-call stack area, and the
register-argument staging.

### Changes

1. **Small non-negative constants stage through the stack.**
   `mov r32, imm32` is 5-6 bytes for any value; for 0..127 the pair
   `push imm8` (2) + `pop reg` (1-2) materializes the same 64-bit value two
   bytes shorter (push imm8 sign-extends, which equals the 32-bit form's zero
   extension exactly in that range). The pair is adjacent and balanced: no
   flags, and the transient write below RSP is the ABI red zone. This trades
   one uop for two on ~50 K sites - the instruction count rises while the
   bytes fall - and OLS startup time is unchanged (100 runs of `ols version`:
   0.13 s both before and after). RSP is excluded as a destination: the pop
   would overwrite its own push.
2. **The outgoing-argument area is reserved once per frame.** Every call with
   stack-passed arguments emitted `sub rsp, N` before placing them and
   `add rsp, N` after (8-14 bytes per such call). The area is only live from
   the placement to the call instruction (arguments are evaluated into temps
   first), so one shared area sized by the largest call is reserved in the
   frame instead; the prologue reservation is patched after the body and now
   includes it. A call nested inside another call's fill span keeps its own
   area below the reserved one, and a procedure whose body may execute an
   inline `#alloca` keeps the per-call area entirely (RSP is no longer the
   reservation base; the scan covers every checked Stmt/Expr child so a loop
   cannot re-run a call after RSP moved).
3. **Indirect calls read their target from its slot.** An indirect call
   loaded its target into R11 and called R11: `call qword [slot]` is 4 bytes
   shorter, and R11 needs no preservation (caller-saved: the callee may clobber
   it, so the loaded value cannot be live past the call). 2,309 sites.
4. **Materialized frame addresses are reused.** A `lea` of `[rbp + disp]`
   whose address already lives in a register is redundant: when it targets the
   same register the lea is dropped, when another register holds it the lea
   becomes a register move (3 bytes against 4-7). The address cache dies with
   writes to the register (`peep_kill`) and at the same control-flow
   boundaries as the value cache; a skipped lea needs no new pin because a
   register holding an arena slot's address means an earlier lea already
   leaked that slot.

5. **Calls with stack arguments also push-stage their register arguments.**
   Staging was limited to calls with no stack-passed arguments because the
   area was placed after the pops, and the placement's scratch registers
   (RSI/RDI/RCX for `rep` copies, R8/RAX otherwise) overlap the argument
   registers. Placing the area first - one reservation below the staged words
   - lets the pops deliver the arguments afterwards: the area base is
   `rsp - total_stack` while the staged words sit above it, and the call's
   single `add` reclaims both. The padding counts the staged bytes so the call
   still sees a 16-byte aligned RSP. A register argument of such a call went
   store-to-temp + load-from-temp (14 bytes each) and is now push + pop (2).
   The naive version (popping first, as before) built OLS but corrupted its
   heap: the stack-argument placement overwrote already-popped registers.
### Measured and rejected

- **8-byte copy blocks as push/pop**: `push [src]; pop [dst]` is two bytes
  shorter than the R8 round trip, but the copy helpers only run their 8-byte
  loop on sizes with an 8-byte remainder: OLS text moved by 1,347 bytes while
  every block doubles its memory ops. Reverted.
- **The `mov A,B; mov B,A` no-op pair**: the surviving instances are
  store/reload loop headers (2,011 of 2,036), not register swaps - the value
  cache already merges what it can, and a loop-carried value needs a phi.
- **Re-pinning the arena base lazily**: only 508 of 3,533 procedures never
  touch the arena, and they are tiny (136 bytes together), so a lazy `lea r15`
  is worth 3.5 KB.

### Results

| step | OLS text | OLS exe | hello direct | hello SSA |
|---|---|---|---|---|
| baseline | 5,464,808 | 5,815,920 | 440,112 | 434,160 |
| 1. stack-staged constants | - | 5,717,616 | 431,920 | 421,872 |
| 2. one outgoing area | - | 5,652,080 | 427,824 | 421,872 |
| 3. indirect call through the slot | - | 5,643,888 | 427,824 | 421,872 |
| 4. frame-address reuse | 5,284,485 | 5,635,696 | 427,824 | 421,872 |
| 5. push staging beside stack args | **5,190,748** | **5,545,584** | **427,824** | **421,872** |

Each row is that step's own binary; the executable is page-granular, so the
text column (where measured) is the fine-grained metric.

Final: OLS 5,815,920 -> **5,545,584** (-270,336, -4.65%), text 5,464,808 ->
**5,190,748** (-274,060, -5.01%). hello 440,112 -> **427,824** direct /
434,160 -> **421,872** SSA, both well under 500 KB. Frame operands with a
disp32: 259,830 -> **235,531**, and the memory-operand bytes 1,801,835 ->
**1,656,271**: the direct-emitter changes recycle more temps (permanent-temp
accesses 188,907 -> 164,466), and the addressing structure, not the encoding,
still sets the disp32 number. Compile time is unchanged within noise (bst
check under the 150 ms gate; OLS builds in the usual time).

### Coverage

- hello prints `hi` on both backends; OLS builds and runs (`ols version
  dev`), and `ols version` startup timing is unchanged.
- `odin test src/backend/x64`: 142 pass; `src/ir`: 54 pass (with
  `ODINC_BIN`); `src/sema`: 58 pass.
- `tests/e2e.sh` (full): 1,528 cases pass, 0 fail - run after every change.
- `tests/run.sh` (full): the e2e, incremental, replay, interface-pruning and
  session sections all pass. The three unit failures it shows are known or
  fixed since: the paused LLVM backend's scalar corpus shift failure
  (pre-existing at main), `ir.test_pair_values_differential` flaked under the
  suite's load and passes standalone, and the native spike - which the constant
  change broke by patching a mov immediate by offset - is fixed in the last
  commit (it prints `ok` again).

## M8.233 (tentative) - direct backend: switch values, use-ordered locals, shorter copies

This round starts from the frame-operand census the previous rounds left open:
with the stack-machine value model still the dominant cost, the question is
which of the remaining disp32 accesses and repeated dispatch sequences a
*general* rule can remove. Six rules survived measurement; five structural
ideas did not, and their numbers are recorded here so a later round does not
re-measure them.

Baseline in this worktree at main 960ae3f4, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) 453,232 direct / 439,104 SSA; bst 498,544; OLS
(`/var/tmp/ols_incr`, `build src -collection:src=src -no-bounds-check`) **exe
5,894,656**, text 5,542,410 / rodata 101,598 / data 244,152 - 1,301,185
instructions in 3,573 dumped procedures. Identical bodies: 141 procedures
(37,481 bytes) left after folding 514 (231,960 bytes). Value-cache hits 16,986,
address folds 11,493.

### Attribution

`ODINC_DEBUG_EMIT_SIZES` now also classifies every frame memory operand by
region and displacement width. OLS has 569,730 frame operands: 175,034 to
locals below the arena, 191,541 to recyclable arena slots, 203,155 to
permanent temps above it; 277,976 of all of them are disp32, and the memory
operands alone spend 1,969,319 bytes (modrm + sib + displacement). Permanent
temps are bucketed by distance above the arena window (256-byte buckets):
`[20348, 14522, 11750, 9277, 8523, 7463, 6729, 6424, 118119]` - 58% of them
are more than 2 KB out, so the region is a long tail, not a saturated window.
Local accesses by 128-byte bucket: `[101601, 23039, 9249, 5565, 6987, 3534,
2055, 23004]`.

### Measured and rejected

- **A second arena window.** Only 20,348 of 203,155 permanent-temp accesses
  (10%) land in the next 256 bytes above the window, so a second 256-byte
  window addressed through a second base register caps out at 61 KB - less
  than the cost of saving, restoring and reloading that register (8 bytes per
  procedure entry plus 4 per return is ~75 KB for OLS's 3,599 procedures and
  11,212 returns, and every asm/indirect call must re-establish it too).
- **Escape-aware pinning.** At all 51,738 arena-overflow events the pin bitmap
  averages 3.6 pinned bytes (51,141 events have none at all): the window is
  filled by live statement temps, not by addresses that escaped, so unpinning
  earlier gains nothing.
- **Value-cache capacity.** Raising `PEEP_CACHE_N` from 8 to 24 changed OLS
  hits from 16,986 to 17,017 and text by -750 bytes: the cache is limited by
  the clears at calls and labels, not by its size.
- **Redundant stores.** A store of the value a slot already holds (tracked by
  the cache) occurs 32 times in OLS: dead-store elimination has nothing to
  eat on the straight-line stream.
- **Dead jumps after an unconditional transfer.** 2,033 jumps (16 KB) are
  emitted while the flow is already unreachable, but dropping them broke OLS:
  a skipped jump changes the cache state a later label merges (the procedure
  still built and only crashed at runtime), so the skip is not cache-neutral
  and was not landed.

### Changes

1. **The switch tag hoist counts values, not cases, and keeps the tag in
   RAX.** The M8.217 hoist required at least three *cases* and parked the tag
   in RCX. A case that lists several values (`case 't', 'v', 'w':`) is one
   case, so a three-value switch never hoisted and every value cost
   `mov $imm,%eax; movslq %eax,%rax; mov %rax,%rcx; movslq tag,%rax;
   cmp %rcx,%rax; je` - 21 bytes, for a switch whose tag is a single frame
   load. The hoist now triggers on the number of case *values*, and while
   every value fits the sign-extended imm32 form the tag stays in RAX so the
   compares use the accumulator encodings (`cmp $imm8,%rax` is 4 bytes); only
   a wider value parks it in RCX first.
2. **Frame locals are laid out by use count, hottest nearest rbp.** Only the
   first 128 bytes of the frame are reachable with a disp8, and the layout
   was declaration order, so a local declared late paid a disp32 on every
   access however hot it was. `local_layout_order` counts each local's static
   `.Local` occurrences in the checked body and sorts descending (stable), and
   the layout places them in two passes: first the hottest slots that fit
   entirely inside the disp8 window, then everything else. The two-pass split
   matters - a hot 16 KB buffer would otherwise take the near slots while
   every one of its accesses stays disp32 (a naive frequency sort measured
   *worse*: text 5,544,192). Static count, not loop-weighted frequency, is the
   right weight: each static occurrence costs the same displacement bytes.
3. **Aggregate copies address their frame destination directly.** 35 sites
   materialized the destination slot with `lea rcx, [rbp + disp]` before a
   copy whose source is already in RAX; `emit_copy_bytes_to` takes the slot as
   `[rbp + disp]` instead, dropping the lea at every execution (and, for
   copies of 48 bytes and up, the `mov rdi, rcx`). Sites whose RCX value is
   still read after the copy keep the old form.
4. **The copy scratch XMM is XMM6, not XMM15.** XMM8-15 need a REX prefix on
   every instruction; XMM6 needs none. The aggregate copy helpers are the
   only user of the scratch XMM, so every 16-byte block move loses a byte
   (`44 0f 10 38` -> `0f 10 30`): 97,340 `movups` in OLS.
5. **No REX.W on a memory push/pop.** Long mode's push/pop operand size is 64
   by default, so the prefix was ignored: `48 ff 30` -> `ff 30`, worth 10,943
   bytes in OLS.
6. **Aggregate copies between frame slots skip both address temps.** An
   aggregate initialization or assignment whose source is a plain local and
   whose destination is a local went `lea rax, src; lea rcx, dst; copy
   [rax] -> [rcx]`; both are static frame displacements, so the copy is
   emitted slot to slot (`emit_copy_rbp_to_rbp`) with no address registers at
   all. The direct-assignment path also passes its destination slot to the
   copy instead of lea-ing it into RCX.

### Results

| step | OLS text | OLS exe | hello | bst |
|---|---|---|---|---|
| baseline | 5,542,410 | 5,894,656 | 453,232 | 498,544 |
| 1. switch values | 5,533,468 | 5,886,464 | - | - |
| 2. use-ordered locals | 5,507,253 | 5,861,888 | 449,136 | 494,448 |
| 3. direct copy destinations | 5,487,028 | 5,841,408 | 449,136 | 494,448 |
| 4. XMM6 copy scratch | 5,401,512 | 5,755,392 | - | - |
| 5. memory push/pop REX | 5,390,569 | 5,743,104 | 445,040 | 490,352 |
| 6. aggregate slot copies | **5,384,398** | **5,739,008** | **440,944** | **490,352** |

Final: OLS 5,894,656 -> **5,739,008** (-155,648, -2.64%), text 5,542,410 ->
**5,384,398** (-158,012, -2.85%). hello 453,232 -> **440,944** direct /
**435,008** SSA, bst 498,544 -> **490,352**. Frame operands with a disp32:
277,976 -> **258,335**. The local reorder alone moved 9,541 more frame
accesses into the disp8 reach (local bucket 0: 101,601 -> 111,142).
Compile time is unchanged within noise (bst check 110-130 ms, the gate is
150 ms).

### Coverage

- hello prints `hi` on both backends (440,944 direct / 435,008 SSA, both
  under 500 KB); OLS builds and runs (`ols version dev`, 5,739,008) and an
  out-of-range index still reports `odinc: index out of bounds`.
- `odin test src/backend/x64`: 140 pass; `src/ir`: 54 pass (with
  `ODINC_BIN`); `src/sema`: 57 pass.
- `tests/run.sh` (full): 1,502 e2e cases pass, 0 fail. Two unit packages
  flaked once under the suite's concurrent load - the paused LLVM backend
  (`opt verify` on `unsigned_shift`) and `src/ir`
  (`test_interp_matches_direct_emitter` reported an `odinc build` killed by
  signal 15) - and both pass when run standalone (the whole `src/ir`
  package re-run: 54/54). The export-data differential is OK.

## M8.217 (tentative) - direct backend: typeid switch compares and shorter encodings

The data side is small now (OLS: 244 KB of data and 102 KB of rodata against
5.73 MB of text), so this round works the instruction stream itself: a census of
where the text goes, then general encoding and selection rules for the repeat
patterns it ranks highest.

Baseline in this worktree at main cacf4dc5 (+ cd8d123c), `ODINC_NO_CACHE=1`:
hello (`fmt.println("hi")`) 469,600 direct / 459,552 SSA; OLS
(`/var/tmp/ols_incr`, `build src -collection:src=src -no-bounds-check`) **exe
6,087,008**, text 5,734,048 / rodata 101,598 / data 243,984 - 5,647,968 text
bytes in 3,599 procedures, plus 9,088 helper bytes, 67,104 type-info bytes and a
9,888-byte entry stub. Identical bodies: 142 procedures (38,140 bytes) left
after folding 515 (243,611 bytes). Value-cache hits 17,341, address folds
5,978. The SSA backend on the same tree is *larger* (text 5,998,872 / exe
6,364,096), so the direct emitter is the smaller of the two and both are far
from the reference compiler's 4,104,071-byte build.

### Attribution

The text image is 1.39 M instructions; by category (bytes, instructions):

| category | bytes | insns |
|---|---|---|
| rbp-relative memory | 2,421,354 | 398,859 |
| - mov | 1,619,688 | 275,846 |
| - lea | 507,236 | 77,936 |
| - movups | 191,644 | 28,724 |
| - movzbl | 78,187 | 12,275 |
| arena (r15) memory | 618,074 | 151,017 |
| plain mov (reg/indirect) | 600,945 | 175,846 |
| mov reg, imm | 345,604 | 67,859 |
| branches (jcc/jmp) | 283,047 | 86,090 |
| movups (non-frame) | 267,422 | 58,740 |
| push/pop | 125,081 | 121,753 |
| calls | 98,984 | 20,708 |

The stack-machine value traffic is the story: 275,846 frame `mov`s and 77,936
frame `lea`s, with the value cache already serving every reload it can see
(17,341 hits) and the rest separated by calls or labels.

Two structural ideas were measured and rejected:

- **Frame layout reordering.** 277,709 of the 398,859 rbp operands (70%) are
  disp32, worth 3 bytes each. But disp8 only reaches 16 eight-byte slots, and
  the current declaration order already puts the hottest slots nearest rbp: the
  top 16 slots take 29.7% of all frame accesses, the top 256 take 60%, of 8,557
  distinct slots. There is nothing to gain by moving slots around.
- **A second arena window.** `ODINC_DEBUG_FRAME` over OLS: 5,010,472 bytes of
  frame in 3,572 procedures, 2,452,812 of it permanent temp spills (51,966
  overflow events, 45,953 of them <= 16 bytes), with the 256-byte arena
  peaking at 117 bytes on average. The spills are caused by long-lived pins,
  not by the window being full at the peak; doubling the window is the
  documented next step, not a one-line change.

The remaining big repeat is structural: a `#type switch` case compared the
type id with five instructions, reloading the tag for every case.

### Changes

1. **Typeid switch compares.** The M8.209 tag hoist required
   `is_int_scalar_kind(tag_kind)` (which excludes `.Typeid`) and
   `!has_base_temp`, but the heaviest user of the five-instruction chain
   (`mov $id,%eax; mov %rax,%rcx; mov tag,%rax; cmp %rcx,%rax; je`, 2,509 in
   OLS) is exactly a type switch: tag kind `.Typeid`, a base temp, and case
   values that are the type ids as integer literals. The hoist now accepts
   `.Typeid` and no longer requires the absence of a base temp (the tag temp is
   what is compared). With the tag in RCX each case compares against an
   immediate - `cmp $imm,%rcx` with the encoder picking the imm8 form - instead
   of materializing the constant in RAX. One tag load per switch, one compare
   per case.
2. **Negative imm32 takes the imm8 form.** `0x83` sign-extends its immediate,
   but the encoder only chose it for `imm <= 127` as u32, so a negative
   displacement took the 4-byte imm32 form. 633 sites in OLS.
3. **`cmp reg, 0` is `test reg, reg`.** One byte shorter, and every flag a
   consumer can read is identical (ZF/SF/PF from the result, CF=OF=0; only AF
   differs, and nothing outside BCD adjusts reads AF). 1,397 sites.
4. **Accumulator short form for ALU immediates.** `add rax, imm32` and friends
   have a one-byte-shorter encoding (`05/0D/.../3D`) than `81 /x`; used for
   RAX whenever the imm8 form does not apply. 8,727 sites.
5. **No `cld` before the emitted `rep` sequences.** DF is clear per the ABI on
   entry and return, and nothing in odinc sets it (the asm templates do not
   even expose `std`). 7,617 bytes in OLS.
6. **A plain `defer` statement's context capture stops saving scratch.** At a
   statement boundary rax/rcx/r8/xmm15 hold nothing live, so the copy that
   captures the context can use them; the `@(deferred_*)` registration site is
   mid-expression and keeps the save.

### Results

| step | OLS text | OLS exe |
|---|---|---|
| baseline | 5,734,048 | 6,087,008 |
| 1. typeid switch compares | 5,706,574 | 6,058,336 |
| 2-6 together | 5,689,076 | 6,041,952 |
| 4 (accumulator form, last) | **5,680,670** | **6,033,760** |

Final: OLS 6,087,008 -> **6,033,760** (-53,248, -0.87%), text -53,378. hello:
469,600 -> **465,504** direct (SSA unchanged at 459,552), both well under
500 KB. Compile time is unchanged within noise.

### Coverage

- The differential IR suite caught the first version of change 3: the modrm
  reg field was not REX-extended, so `test %r10, %r10` encoded as
  `test %rdx, %r10` and the `soa_fixed_cap` case returned 2 instead of 42. The
  test now goes through `test_r64_r64`, and the new encoder unit test
  `test_alu_imm_short_forms` covers the imm8 sign form, the accumulator form
  and the r8-r15 test encoding.
- `odin test src/backend/x64`: 137 pass; `src/ir`: 54 pass (with `ODINC_BIN`);
  `src/sema`: 57 pass.
- `tests/e2e.sh` (full, `E2E_JOBS=4`): 1,477 cases pass, 0 fail.
- hello prints `hi` on both backends; OLS builds and runs (`ols version dev`).

## M8.213 (tentative) - direct backend: procedure-scoped value cache with conservative merge

The M8.210 value cache is block-scoped: a label bind, a jump or a call drops it.
Most frame-slot reloads are not adjacent to their store, so this round extends
the cache across branches with a phi-free conservative merge - a label's state
is the intersection of every path that reaches it - and measures the result
against the loop problem that makes the naive extension unsound.

Baseline in this worktree at main 4791c3b2, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) text 399,147 / exe 477,792 (cache hits 1,225); bst text
448,866 / exe 527,200 (1,321); OLS (`/var/tmp/ols_incr`, `build src
-collection:src=src -no-bounds-check`) text 5,796,287 / exe 6,148,416 (14,120),
1,390,487 instructions.

### Design

Every `Label` now records the merge of the cache states of the forward jumps
that reached it before it was bound (`record_label_cache`: entry-by-entry
intersection, exact agreement on slot, register and width required). A
`bind_label` installs the intersection of the fall-through state with that
merge - or the merge alone when the fall-through is unreachable, tracked by
`Proc_Builder.flow_unreachable` (set after `emit_jmp`/`emit_epilogue`, cleared
at binds; its zero value means reachable, so helper builders that do not track
flow merge conservatively). Any disagreement drops the entry and the code falls
back to the frame slot.

### The loop problem

A backward jump arrives at an already-bound label with the cache cleared by the
`jmp`, while the code after the label was emitted assuming the installed state.
Merging at such a label is unsound: the first full-merge build passed hello,
bst and OLS but miscompiled `pointer_in_loop` (`x := 0; p := &x; for p^ < 10`):
the entry for `p` from before the loop survived into the header, the reload of
`p` at the top of the loop was dropped, and the second iteration dereferenced a
clobbered register. The e2e suite caught it (65 cases failed).

Three sound rules were measured:

| rule | OLS cache hits | OLS text |
|---|---|---|
| baseline (M8.210) | 14,120 | 5,796,287 |
| full merge + repair at back edges | 19,355 | 5,799,488 |
| **clear at labels with no incoming jump, merge otherwise (+ repair)** | **16,728** | **5,785,635** |

The repair restores the installed state at a backward jump by reloading missing
entries from their frame slots (memory is authoritative for a live entry; a
conditional back edge gets a trampoline so the fall-through keeps its
registers). It makes the merge sound, but the repaired entries are killed again
immediately - the reloads cost more than they save (4,440 repairs on OLS).

The shipped rule merges only at labels that actually received a jump: a label
with no incoming jump clears exactly like the block cache did, which is what
fixes the loop case (the `pointer_in_loop` header had no incoming jump, so its
pre-loop state no longer leaks into the loop). Labels with incoming jumps
intersect with the fall-through, or install the incoming state after an
unconditional transfer, and the repair stays as a safety net for backward
jumps (0 repairs are needed on hello, bst and OLS; the path is covered by unit
tests).

### Results

| program | text before | text after | exe before | exe after | hits before | hits after |
|---|---|---|---|---|---|---|
| hello | 399,147 | **398,598** | 477,792 | 477,792 | 1,225 | **1,461** |
| bst | 448,866 | **448,253** | 527,200 | 527,200 | 1,321 | **1,576** |
| OLS | 5,796,287 | **5,785,635** | 6,148,416 | **6,140,224** | 14,120 | **16,728** |

OLS instructions 1,390,487 -> 1,388,617 (mov 611,116 -> 609,249). Compile time
is unchanged within noise (bst build best-of-5 interleaved under the timing
lock: 184 ms before, 186 ms after).

### Remaining gap

The merge now serves ~19% more reloads, but the ceiling is structural: of the
212 K frame-slot loads in OLS, 144 K are separated from their store by three or
more calls, and a call drops every entry because the registers holding them are
caller-saved. Crossing calls needs values in callee-saved registers for long
lifetimes - i.e. a real register allocator for the stack-machine stream, which
is the documented next level. It is not a small win: the SSA backend, whose
linear-scan allocator does assign registers, emits 1,462,398 instructions on
OLS - more than the direct emitter's 1,388,617 - so the remaining 2.6x gap to
the reference (535,643) is LLVM-class optimization (inlining, GVN, better
selection), not register allocation alone.

### Coverage

- hello prints `hi`; OLS builds and runs (`ols version dev`); an out-of-range
  index still reports `odinc: index out of bounds` (exit 1).
- `odin test src/backend/x64`: 136 pass (new `test_value_cache_branch_merge`:
  diamond merge, unreachable fall-through install, register disagreement,
  backward-jump repair and the conditional-back-edge trampoline);
  `src/ir`: 54 pass (with `ODINC_BIN`); `src/sema`: 57 pass.
- `tests/e2e.sh` (full, `E2E_JOBS=4`): 1,477 cases pass, 0 fail.

## M8.210 (tentative) - direct backend: block-scoped value cache

The stack-machine value model is the dominant remaining cost (M8.209: OLS at
1,400,104 instructions against the reference's 535,643), so this round extends
the frame-slot move peephole from an adjacent-instruction fusion into a
block-scoped value cache: a frame slot's value is remembered in a register
until the register is overwritten, the slot is re-stored, or control flow
reaches a boundary.

Baseline in this worktree at main 0f4401fa, `ODINC_NO_CACHE=1`: hello
(`fmt.println("hi")`) text 403,977 / exe 481,888; bst text 454,025 / exe
535,392; OLS (`/var/tmp/ols_incr`, `build src -collection:src=src
-no-bounds-check`) text 5,860,303 / exe 6,213,952.

### Design

`Peep_State` gains `cache`, eight `Peep_Entry{slot, reg, bits}` records: the
low `bits` bits of frame slot `[rbp + disp]` equal the low bits of `reg`
(`bits` is 64 after a 64-bit store/load, 32 after a 32-bit one). A load of the
slot consults it: an exact hit drops the load, a hit of another register
becomes `mov dst, reg` (or the 32-bit form, which keeps the zero-extension),
and a `movsxd` reload takes the sign-extension of the cached low word. A load
also records its result, so `mov rax, [s] ... mov rcx, [s]` skips the second
load. The key is the rbp-relative displacement the access was expressed with
(the arena rebase to R15 happens later, in the memory-operand encoder, so a
slot always has one key).

The soundness rules, each enforced at one place:

- A cached register is only trusted until it is written: every helper in
  `encoder.odin` that writes a general-purpose register calls `peep_kill`
  (the r/m and reg destinations are classified centrally in `emit_alu_rr` and
  `emit_mem_op`; the remaining direct-append helpers were audited one by one).
- A frame store of known width updates its slot's entry, a partial store
  (byte/word/SSE) or a pop to memory invalidates it.
- A store through any other base register drops the whole cache: a pointer to
  a frame slot can live anywhere. (rsp-based stores are exempt - they address
  the outgoing argument area below the frame.) Calls drop it too (they clobber
  registers and may write escaped slots), as do label binds, jumps and
  returns. A jcc keeps it: the fall-through path sees the same registers, and
  its target starts with a label bind, which drops it.
- Raw emissions that bypass the helpers (rep string ops, inline asm bytes,
  atomics, syscalls, the TLS sequences) clear it explicitly.

### The audit is the feature

An incomplete register-write audit is a silent miscompile, not a missed
optimization. The first build of the cache passed hello, bst and OLS, but the
e2e case `const_operands`
(`if (x ~ 128) != (x ~ c128)`) failed: `xor rax, imm32` did not kill the
entry for rax, so the reload of `x` for the right-hand side was dropped and
both sides compared the same register. Putting the kill in
`emit_alu_r64_imm32` (for every extension except cmp) fixed it; the same
audit pass also found the memory-form `movzx`/`movsx` and
`lea [base + index*scale + disp]` helpers. No test failed after that.

### Results

| program | text before | text after | exe before | exe after | cache hits |
|---|---|---|---|---|---|
| hello | 403,977 | **399,147** | 481,888 | **477,792** | 1,225 |
| bst | 454,025 | **448,866** | 535,392 | **527,200** | 1,321 |
| OLS | 5,860,303 | **5,796,287** | 6,213,952 | **6,148,416** | 14,120 |

OLS instructions: 1,400,104 -> 1,390,487. Compile time is unchanged within
noise (bst `check` 133 ms median before, 129 ms after; hello build 191 ms both,
interleaved best-of-six under the timing lock; OLS build 1,002 ms before,
997 ms after).

### What the cache does not fix

The cache serves ~14 K loads on OLS. Offline simulation of the same linear
stream says the ceiling is not much higher: ~16 K if a store through an
unknown pointer only killed entries whose slot address actually escaped, and
~25 K if such stores never aliased the frame at all (and the frame-slot
aliasing rule already exempts rsp, which addresses only the outgoing area -
that exemption alone was worth 2,878 hits). Even a perfect aliasing analysis
would therefore roughly double a small number. The 2.6x instruction gap is
the absence of a register allocator for expression values - every
intermediate still round-trips RAX and a frame slot - not the adjacency of
store and reload, which is what a block cache can see.

### Coverage

- hello prints `hi`; OLS builds and runs (`ols version dev`); an out-of-range
  index still reports `odinc: index out of bounds` (exit 1).
- `odin test src/backend/x64`: 134 pass (the peephole tests now expect the
  cache's longer reach, plus a new `test_value_cache_block_scope` covering
  survival across unrelated instructions and death on a register write, an
  aliasing store and a call); `src/ir`: 54 pass (with `ODINC_BIN`);
  `src/sema`: 57 pass.
- `tests/e2e.sh` (full, `E2E_JOBS=4`): 1,472 cases pass, 0 fail.

## M8.209 (tentative) - OLS: bulk stack-argument copies and zero fills, leaf compound assignment, movzx REX, switch chains

The hello-specific structural wins are exhausted (M8.204/M8.205), so this round
targets OLS, a real 3,599-procedure program (`/var/tmp/ols_incr`,
`build src -collection:src=src -no-bounds-check`, against the reference
compiler's 4,104,071-byte build of the same tree). Baseline in this worktree at
main 77ff739f, `ODINC_NO_CACHE=1`: **7,774,528** bytes (text 7,419,816 /
rodata 101,598 / data 243,952). hello (`fmt.println("hi")`) is 498,272.

### Attribution

`ODINC_DEBUG_EMIT_DUMP=<prefix>` (added here) writes the final text image and
a symbol table (offset, size, name) so each procedure can be disassembled on
its own and compared with the reference binary's `nm` symbols:

- 1,630,076 instructions against the reference's 535,643 (3.0x); `mov` alone
  is 885,687 (54%) of them.
- The single largest procedure was `server.is_symbol_same_typed`: 112,159
  bytes against the reference's 7,360 (15x). Its body was 151 copies of a
  520-byte `Symbol` plus word-at-a-time stores.
- Stack-passed aggregate arguments were copied to the outgoing area one
  8-byte word at a time (`emit_copy_rbp_to_rsp`: a load/store pair per word,
  ~600 bytes for one 520-byte argument). 117,519 word stores to `(%rsp)`.
- Large struct literals zeroed their temp word by word
  (`emit_struct_literal`: 65 stores for `Symbol{}`), though every other long
  zero fill already used `rep stosq`.

### Changes

1. **`emit_copy_rbp_to_rsp` uses the shared copy strategy**: `movups` for
   16-byte blocks below 48 bytes, `rep movsb` above. RSI/RDI/RCX are free
   there - the outgoing area is filled before any argument register is
   loaded - so no registers are saved.
2. **Struct-literal and zero-through-out-slot fills** go through the
   `rep stosq` helper (`emit_zero_fill_at`, generalized from
   `emit_zero_bytes_at_rbp`) once the size reaches 32 bytes.
3. **Compound assignment with a leaf RHS** (`x += 1`, `x += y` for a scalar
   local): the RHS is a pure leaf, so it cannot change the slot; it is
   evaluated into RCX first and the old value is loaded afterwards, with no
   temp round trip.
4. **`movzx r64, r8` drops its REX prefix** when neither register is extended
   and the byte source is not spl/bpl/sil/dil (the prefix is only needed to
   select those over ah/ch/dh/bh). 8,217 instructions lost a byte.
5. **Scalar switch chains load the tag once.** When every case value of an
   integer switch is a plain literal, the tag is loaded into RCX once and each
   case becomes `mov eax, imm; cmp rcx, rax; je` instead of reloading the tag
   from its temp for every case.

| step | OLS executable | hello executable |
|---|---|---|
| baseline | 7,774,528 | 498,272 |
| stack-argument copies (1) | 6,459,712 | 490,080 |
| zero fills (2) | 6,259,008 | 490,080 |
| leaf compound assignment (3) | 6,230,336 | 485,984 |
| movzx REX (4) | 6,222,144 | 485,984 |
| switch chain (5) | **6,213,952** | **481,888** |

Final: OLS 7,774,528 -> **6,213,952** (-1,560,576, -20.1%), text 7,419,816 ->
5,860,303 (-21.0%); hello 498,272 -> **481,888** (SSA backend: 459,552), both
well under 500 KB. The reference OLS build remains 4,104,071: the remaining
gap is per-procedure code quality, not structure - after the round OLS is
1,400,486 instructions (mov 620,733, lea 120,442, movups 97,782) against the
reference's 535,643, i.e. the stack-machine value model (every intermediate in
a frame slot) is the dominant cost now. The SSA backend, which does allocate
registers, produces 6,035,431 bytes of text (6,400,928-byte executable) on
OLS - comparable, and the direct backend is now the smaller of the two - so
closing the rest needs optimization-level work (mem2reg-style promotion,
local value caching), not another copy helper.

### Coverage

- OLS builds and runs (`ols version dev`); hello prints `hi` on both backends.
- `odin test src/backend/x64`: 133 pass (the movzx test gained the spl and
  R8 cases); `src/ir`: 54 pass (with `ODINC_BIN`); `src/sema`: 57 pass.
- `tests/e2e.sh` (full): 1,475 cases pass, 0 fail (exit 0).

## M8.205 (tentative) - direct backend: arena base after asm, cpuid staging

Two regressions from the M8.201/M8.204 direct-backend rounds, found by the e2e
cases `asm_named_register_clobbers`, `cpuid_xgetbv` and `ssa_machine_builtins`
after the merge batch.

### R15 (temp-arena base) clobbered by asm

The temp arena addresses its slots through R15 = rbp - arena_top -
ARENA_BIAS. A call to an asm template (or an indirect call, which may target
one) can clobber any register including R15, so the call path already
re-established it with `lea r15, [rbp - (arena_top + ARENA_BIAS)]` - but that
lea went through the encoder's arena rebase, which rewrites exactly that
access onto `[r15 + 0]`: the reload was a self-move, a no-op. With
`trash :: asm() [#volatile] { mov %r15, 0 }` called mid-procedure, the next
arena access faulted (r15 = 0, `mov %rax,0x78(%r15)`).

Fix: `reload_arena_base` (encoder.odin) emits the lea raw ([rbp + disp32]),
never rebased, and is called after asm/indirect calls in the direct emitter.
The arena stays enabled: the base is re-established immediately after the
call returns (the epilogue also restores the caller's R15 from [rbp-8]).

### cpuid/xgetbv arguments staged on the stack

Push staging stages one-word GP arguments on the machine stack and pops them
into their argument registers, leaving `stage_offsets` unset. cpuid/xgetbv
are lowered after staging and read their arguments back from the staged frame
slots, so they read `[rbp]` (the saved frame pointer) as leaf/subleaf: cpuid 0
reported a bogus max leaf, and xgetbv with a garbage ECX #GP-faulted (the
direct twin of `ssa_machine_builtins` segfaulted).

Fix: `inline_lowered_stub` disables push/simple staging for cpuid/xgetbv, so
their arguments stay in frame temps.

### Coverage

- encoder unit test `test_reload_arena_base`: the reload encodes raw
  RBP-relative (`4C 8D BD <disp32>`) while a normal arena access still
  rebases onto R15.
- e2e `asm_indirect_call_clobbers_arena`: the same R15 clobber reached
  through a procedure value (the indirect-call branch of the reload), next to
  the existing direct-call case.

### Results

- The three cases: before segfault (asm), `cpuid leaf 0 max < 1` exit 1,
  and direct exit 139 / ssa 42; after all pass (42 / `cpuid_ok` /
  ssa output identical to direct, exit 42).
- `tests/e2e.sh` (full): 1,472 cases pass, 0 fail.
- `odin test src/backend/x64`: 133 pass; `src/ir`: 54 pass; `src/sema`: 57.
- hello (`fmt.println("hi")`, direct): prints `hi`, 498,032 bytes (unchanged).
- OLS builds and runs (`ols version dev`, 7,679,968 bytes).

## M8.204 (tentative) - direct backend: zero fills, failure staging and leaf arguments

Round 4 of the hello-world size work (`fmt.println("hi")`, DEFAULT/direct
backend; `src/backend/x64/module_emit.odin` + `encoder.odin`). Baseline in this
worktree at main 25fdcad7, `ODINC_NO_CACHE=1`: executable **526,704** bytes
(text 445,566 / rodata 27,473 / data 45,848); the reference compiler builds the
same program at 443,440.

### Attribution

- `mov` was still 56% of the text (57.5 K instructions, 251 KB); frame
  loads/stores through RBP were ~153 KB of it.
- 28,966 RBP memory operands, 12,861 of them disp32 (89 KB of encoding vs
  63 KB for the disp8 ones).
- 2,256 consecutive 8-byte zero stores grouped in runs (15.2 KB): large
  zero-initialized locals were stored one word at a time (single runs of 128
  to 173 stores = 1-1.4 KB each).
- Every index bounds check emitted two identical out-of-line staging blocks
  (store index/count into the shared slots, jump to the stub), each preceded
  by a load-back pair that nothing read.
- `ODINC_DEBUG_FRAME` showed the 256-byte temp arena saturating in 40 of 409
  procedures. The window was filled by slots pinned for the procedure's
  lifetime (an address taken with `lea` is assumed to escape), after which
  every later statement's temps spilled permanently (24,848 bytes of
  permanent temps across 55 procedures).

### Changes

All direct-backend only except where the encoder is shared (the SSA backend
keeps `peep.enabled` false, so the branch fold never applies there).

1. **Long zero fills as a string store.** `emit_zero_bytes_at_rbp` keeps the
   per-word stores below 32 bytes; above that it emits
   `push rdi; push rcx; lea rdi; xor eax; mov ecx; cld; rep stosq
   [; rep stosb tail]; pop rcx; pop rdi` - ~20 bytes for any size. RDI/RCX
   are borrowed and restored; RAX stays the caller-visible scratch.
2. **Bounds-failure staging.** The failure stub already reads index/count
   from the shared slots, so the check sites store them and jump: the
   load-back pair before the jump is gone, the index is stored from its own
   register (no round trip through RAX), and the low and high checks of one
   index check share a single staging block (the low check jumps to it).
   Slice checks that just stored lo/hi/len jump to their stub directly.
3. **Bool-chain branch fold** (encoder). `setcc al; movzx eax, al` followed
   immediately by `test rax, rax; jcc` branches on the original flags
   instead: the two materialization instructions and the test are dropped
   (neither setcc nor movzx changes flags; the chain is anchored on byte
   length and invalidated by label binds). 482 sites.
4. **Direct staging copies.** Aggregate copies that wrote into a frame slot
   via `lea rcx, [slot]; copy [rax] -> [rcx]` now copy straight to
   `[rbp + disp]` (`emit_copy_bytes_to`): shorter by the lea and no longer
   pinning the slot (the address never escapes).
5. **Simple leaf call arguments.** A one-word GP argument that is a scalar
   local or literal loads straight into its argument register after the
   staged pops instead of `mov->rax; push; ...; pop`. It only defers when no
   later-evaluated argument can have a side effect (a call could change the
   leaf's storage before the deferred load), preserving left-to-right
   evaluation.
6. **Switch case-value temps** are released at the end of each case-value
   comparison (arena scope), so per-case comparison temps no longer fill the
   window for the whole switch.

Text and executable after each step (the executable is page-granular in the
LOAD segments, so a few KB of text change may not move it; text is the
fine-grained metric):

| step | text | executable |
|---|---|---|
| baseline | 445,566 | 526,704 |
| zero fills as rep stosq | - | 518,512 |
| bool-chain branch fold | - | 514,457 |
| bounds staging / nil compare | - | 510,361 |
| direct staging copies | - | 506,266 |
| simple leaf arguments | 424,888 | 506,224 |
| one staging block per index check, direct slice jumps | 415,686 | 493,936 |
| argument-order-safe simple leaves | **416,784** | **498,032** |

Final: executable 526,704 -> **498,032** (-28,672, -5.4%), text 445,566 ->
416,784 (-28,782, -6.5%). Target met: 1,968 bytes under 500,000 and 13,968
under 512,000 (500 KiB).

### The pin problem (measured, not fixed)

`ODINC_DEBUG_FRAME` counts set granules in the arena bitmap at procedure end:
in `write_type_writer` 31 of 32 granules stay set while the pin bitmap is
empty - a `lea`-pinned slot stays allocated after its statement releases,
consuming the window forever. `write_type_writer` keeps 11.8 KB of permanent
temps this way (frame 17,816 = 592 locals + 256 arena + 11,816 permanent).
A second window (R14) would double the recyclable space at ~17 bytes per
procedure; not implemented here.

Moving the shared bounds slots out of the arena (they are pinned for the whole
procedure) was measured and rejected: their accesses then need RBP disp32 and
the executable grew 526,704 -> 543,130.

### Suites

- `odin test src/backend/x64`: 129 pass; `src/ir`: 54 pass (also with
  `ODINC_BIN` pointing at the built odinc); `src/sema`: 57 pass.
- `tests/run.sh` (full, `E2E_TIMEOUT=7200`): 1,467 e2e cases pass, 3 fail
  (`ssa_machine_builtins`, `asm_named_register_clobbers`, `cpuid_xgetbv`) -
  all three fail identically with the base compiler at 25fdcad7 (two
  pre-existing direct-backend segfaults, and cpuid reporting no leaf 0), so
  they are not regressions. The `src/backend/llvm` unit package also fails
  (`opt verify failed`, the paused LLVM backend), likewise unrelated.
- hello prints `hi`; an out-of-range index reports `odinc: index out of
  bounds` and exits 1 (the with-context message path segfaults identically
  on the base compiler - pre-existing).
- OLS (`/var/tmp/ols_incr`, `build src -collection:src=src
  -no-bounds-check`): 7,667,680 bytes (M8.201: 8,196,080; pre-round-3
  8,880,112), and the binary runs (`ols version` -> `ols version dev`).
