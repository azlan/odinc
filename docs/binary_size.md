# Binary size

## M8.201 (tentative) - direct backend: recyclable disp8 temp arena, shared failure stubs

Round 3 of the hello-world size work (`fmt.println("hi")`), now on the DEFAULT
(direct) backend: direct x86-64 emitter `src/backend/x64/module_emit.odin` plus
`encoder.odin`. Baseline in this worktree at main a01b888a, `ODINC_NO_CACHE=1`:
executable **670,080** bytes (text 591,736 / rodata 27,473 / data 45,856); the
reference compiler builds the same program at 443,608 and the SSA backend at
483,872 (M8.198).

### Attribution

The direct text census (objdump over the image) put `mov` at 63.5% of the text
(372,456 bytes of 586,879); of that, `[rbp +/- disp]` traffic was ~370 KB, and
two thirds of the rbp moves were frame temporaries, 98% of them disp32. Every
expression temporary got its own slot from a bump allocator
(`alloc_temp`/`frame_used`), slots were never reused, and the frame size is
only patched into the prologue after the body is emitted - so temps always sat
above the locals and their displacements were almost always disp32.

The same census showed 1,306 out-of-line failure tails (each `ud2`-terminated:
bounds checks, panics), each repeating its own argument setup: 186 KB of
error-path text in total. And every bounds-check argument or one-word call
argument was staged through a frame slot (`mov [temp], rax` ... `mov rdi,
[temp]`).

### Changes

All are direct-backend only; the SSA backend is untouched (it shares the
encoder, so its tests run too).

1. **Recyclable temp arena** (`alloc_temp`, `emit_stmt`). Temps allocated while
   a statement is being emitted come from a 256-byte window right above the
   pre-body frame, addressed through R15: `R15 = rbp - arena_top - 128`, so a
   slot at level k (`rbp - arena_top - k`) encodes `disp = 128 - k`, a disp8
   for the whole window. R15 is callee-saved; the caller's value is kept in a
   reserved frame slot at `[rbp-8]` (a slot, not a push, so a dynamic `#alloca`
   stack cannot disturb it) and restored by the epilogue. The window is
   released at the end of each statement.
   - Allocation is first fit over a 32-granule bitmap (8-byte granules), with
     the slot end aligned exactly like the permanent allocators (16-byte slots
     only when the size can hold a 16-byte value).
   - A `lea` of a slot's address pins that allocation: a pointer to it may
     outlive the statement, so the slot is kept for the rest of the procedure
     (matched per allocation, so the rest of the window keeps being reused).
     Defer-captured contexts and arguments, cached multi-return buffers and
     bounds-check slots are pinned explicitly.
   - Temps allocated while lowering a call are released when it returns,
     except when the call's aggregate result stays in the frame for the
     caller.
   - The translation lives in the encoder's single memory-operand path
     (`arena_rebase`) and is purely an encoding choice - an untranslated
     access is still correct - so shared helper sequences and asm ranges keep
     plain rbp addressing. The wide-division sequence preserves R15 and calls
     to asm templates re-establish it.
2. **Shared bounds-failure stubs.** Each check now stages index/count into the
   shared bounds slots and jumps to one out-of-line stub per procedure and
   error shape (index, slice), emitted after the epilogue. The stub resets RSP
   to the frame pointer (the path never returns), clears the location once per
   procedure instead of once per check, and calls the runtime.
3. **Push-staged call arguments.** One-word GP arguments are pushed as they are
   evaluated and popped into their argument registers before the call;
   16-byte header arguments (string/slice/any/soa pointer) push their two words
   straight from memory, and 128-bit values push their pair. This needs no
   stack-passed arguments (the pops and the outgoing area would collide), no
   deferred-call capture of the staged inputs, no asm template or stub-runtime
   builtin (lowered from the staged offsets), and no inline `#alloca` in an
   argument (it moves RSP without restoring it).
4. **Encoder wins**: `leave` for the epilogue, the REX.W-free zero-extending
   byte/word loads (`movzbl`/`movzwl` already zero the upper bits; a REX prefix
   is still required for the spl/bpl/sil/dil byte sources), fall-through jumps
   removed by the relaxation pass, and the address self-fold
   (`lea R, [x]; mov R, [R]` -> `mov R, [x]`, truncating the lea - it is
   provably the last instruction).

Text and executable after each step:

| step | text | executable |
|---|---|---|
| baseline | 591,736 | 670,080 |
| arena, first version (128-byte window, prefix pin) | - | 645,504 |
| arena, granule free list with per-allocation pin retention (256-byte window) | - | 596,352 |
| R15 saved in a frame slot instead of push/pop (alloca-safe) | - | 600,448 |
| 8-byte slot packing | 512,046 | - |
| shared bounds-failure stubs | 466,309 | 547,200 |
| push-staged one-word GP args | 455,207 | 534,912 |
| push-staged 16-byte header args | 450,997 | 530,816 |
| `leave` epilogue | 446,956 | 526,720 |
| fall-through jump removal | 446,190 | 526,720 |
| failure-stub RSP reset | **445,566** | **526,720** |

The executable sizes are page-granular in the LOAD segments (a few KB of text
change may not move the file size); text is the fine-grained metric. Final:
executable 670,080 -> **526,720** (-143,360, -21.4%), text 591,736 -> 445,566
(-146,170, -24.7%). That is 14,720 bytes over the 512,000 (500 KiB) target and
26,720 over 500,000 - the remaining deficit is reported, not closed.

### Remaining deficit

After the arena most of the leftover rbp disp32 traffic is permanent temps that
spill out of the 256-byte window (a proc's statement peak exceeds it: 42 of 409
procedures saturate) or locals past disp8. The measured levers left:

- A second arena window (R14) would double the recyclable space; the per-proc
  setup (save/lea/restore) costs ~14 bytes and the recovered traffic is the
  spilled-slot accesses - a modest net win, not implemented.
- The `mov` census is still 2x the reference's instruction count: the stack
  machine's per-node spilling is the structural gap, and a register allocator
  (the SSA backend's answer) is out of scope for the direct path.
- Outgoing-stack-argument calls cannot push-stage (the pops and the outgoing
  area collide below RSP).

### Suites

- `odin test src/backend/x64`: 129 tests, pass; `src/ir`: 54, pass;
  `src/sema`: 57, pass (the shared encoder is exercised by all three).
- `tests/e2e.sh` (full): 1,466 cases, exit 0.
- hello prints `hi`; a bounds violation reports "(0) Bounds check failed: 5 is
  out of range 0..<3" and traps.
- OLS (`/var/tmp/ols_incr`, `build src -collection:src=src -no-bounds-check`,
  same tree and flags for both compilers): 8,880,112 -> 8,196,080 bytes
  (-7.7%), and the binary runs (`ols version dev`).

## M8.198 (tentative) - SSA encoding: direct operands, branch relaxation, address folding

Round 2 of the hello-world size work (`fmt.println("hi")`). Baseline in this
worktree at main 9545987, `ODINC_NO_CACHE=1`, SSA backend
(`-backend:ssa`): executable **578,080** bytes (text 498,302 / rodata 26,858 /
data 48,064), 414 procedures (281 emitted by SSA, 128 fell back to the direct
emitter). The reference compiler builds the same program at 443,608 bytes.
Direct backend baseline: 670,080 (text 591,736).

### Attribution

`ODINC_DEBUG_EMIT_SIZES=1`, plus `nm -S` on the reference binary for the
oracle side. Package aggregates (SSA vs oracle):

| package | SSA | oracle |
|---|---|---|
| fmt | 133,281 | 65,562 |
| runtime | 85,110 | 68,489 |
| strconv | 90,710 | 45,847 |
| reflect | 79,953 | 39,163 |
| os | 31,341 | 8,528 |
| io | 16,487 | 5,972 |

The gap is spread uniformly (~2x per package, 1.24x for runtime), so this is
per-procedure code quality, not a few pathological procedures. Largest
procedures (SSA / direct / oracle):

| procedure | SSA | direct | oracle |
|---|---|---|---|
| reflect.write_type_writer | 58,655 | 51,761 | 27,325 |
| fmt._fmt_arg | 11,368 | 12,378 | 5,993 |
| strconv._write_digits_128 | 10,466 | 5,601 | 2,183 |
| fmt.__handle_raw_union_tag | 9,555 | 17,976 | 3,681 |
| reflect.as_i64 | 6,307 | 4,887 | 4,843 |
| strconv.generic_ftoa | 6,132 | 6,751 | 2,079 |

A machine-code census of the SSA text (104 K-149 K instructions decoded with
objdump) shows where the bytes go: `mov` is 63% of all instructions (78,396 of
124,931), and of those most are register-to-register copies produced by
two-address legalization and by fixed-register staging. `write_type_writer`
alone is 14,473 instructions: 11,019 `mov` (5,719 reg-reg, 1,968 touching
rbp), 2,251 branches, 155 calls. Its MIR is 8,729 instructions over 4,039
vregs with 946 labels, 788 `jmp` and 379 `jcc` (the 24-arm union switch plus
one error diamond per `or_return`).

Three systematic wastes were measured in the whole SSA text:

- **fixed-register staging**: every load staged its address through RAX and
  its result back out of RAX, every store through R10/RAX, every Cmp/Test
  through RAX/RCX. `mov S, R; mov (R), R` occurred 3,939 times.
- **rel32-only branches**: SSA kept the direct emitter's long encodings, and
  26,010 text bytes were in branches whose displacement fit in i8. 1,520
  unconditional jumps targeted the immediately following instruction.
- **address materialization**: 1,096 `mov`/859 `lea` results were consumed
  only by a load through the same register.

### Fixes

All are general (every SSA procedure benefits; the direct emitter is
untouched):

1. **Direct-operand encoding** (`ssa_encode.odin`). Load/Store use the
   operands' own registers: a plain integer or pointer load is one
   `mov (base), dst` when both ends are registers. Cmp/Test compare the
   operands' own GP registers (operand order preserved, so every predicate is
   unchanged), and integer ALU ops use the second source where it already is
   instead of copying it to RCX (not when it lives in the accumulator, which
   the first load would clobber). Values that need the RAX-fixed endian swap,
   bit-set mask or XMM path keep the old sequence.
2. **Branch relaxation** (the direct emitter's M8.193 pass, ported to the MIR
   jump fixups): rel32 -> rel8 to a fixpoint, text compaction, and re-basing
   of every recorded position (relocations, call/helper/proc-value/hasher/
   memcmp/bounds/deep-eq fixups, helper text maps). Ranges emitted by shared
   helper sequences that patch their own internal branches are kept opaque.
3. **Redundant branch removal** (`ssa_peephole.odin`): `Jmp` to the next
   label is dropped, and `Jcc L1; Jmp L2; Label L1` becomes `Jcc !p L2`.
4. **Address folding** (`ssa_peephole.odin`): `mov R, S; load R, R` (or
   `lea R, S + k; load R, R`) is rewritten to load from S (at S + k): the load
   overwrites R, so every register ends up holding exactly what it held
   before the fold.
5. **Constant shift counts** (`ssa_encode.odin`): when the count register was
   just loaded with a constant, the shift encodes as the immediate form. The
   width clamp (`cmp; jcc; xor/jmp` around the shift) only guards a runtime
   count; the defined result for a count at or past the width is emitted
   directly (zero, or the sign fill for arithmetic right shift).
6. **Setcc into the destination** (`ssa_encode.odin`): `setcc dst; movzx
   dst32, dst8` instead of always staging through AL/EAX.

Executable and text after each step:

| step | executable | text |
|---|---|---|
| baseline | 578,080 | 498,302 |
| Load/Store direct operands | 537,120 | 454,559 |
| Cmp/Test/ALU direct operands | 524,832 | 443,054 |
| branch relaxation | 500,256 | 419,112 |
| redundant branch removal | 496,160 | 415,119 |
| address folding (and self-moves) | 487,968 | 408,073 |
| constant shifts, destination setcc, label-skipping branch removal | **483,872** | **403,485** |

Total: SSA executable 578,080 -> **483,872** (-94,208, -16.3%); text
498,302 -> 403,485. That is **28,128 bytes under** the 500 KiB target and
16,128 under 500,000 bytes. The reference is 443,608, so 1.09x remains.

The largest procedure `write_type_writer` went 58,655 -> 40,773 (oracle
27,325). Per-package after the fixes: fmt 133,281 -> 104,073, strconv 90,710
-> 70,657, reflect 79,953 -> 56,381.

### Direct backend

Unchanged at 670,080 (text 591,736): 158,080 bytes over the 512,000 target.
Its remaining gap is the frame-temp traffic documented in M8.189/M8.192 -
72.9% of the mov bytes are `[rbp +/- disp]` accesses, two thirds of them
temporaries, and 98% of temp accesses are disp32. The lever with numbers: if
temps were placed near rbp (disp8) instead of below the locals, each 7-byte
`mov [rbp+disp32], reg` becomes 4 bytes; roughly 120 KB of the 591,736 text is
recoverable, which would still leave the executable above 500 KB. It needs a
two-pass frame layout (the frame size is only known after the body is
emitted) or a statement-scoped temp arena (the 550 `alloc_temp` site audit),
neither of which is a local change.

### Suites

- `odin test src/backend/x64`: 129 tests, pass; `src/ir`: 54, pass;
  `src/sema`: 57, pass.
- `tests/run.sh` (full): all unit packages except the pre-existing LLVM
  backend test (`unsigned_shift`, fails identically at main), the native spike
  and the full e2e pass (1,466 cases, 0 failures), as do the cache/replay/
  daemon/export-diff sections.
- Forced-SSA e2e (`ODINC_BACKEND=ssa tests/e2e.sh`): 1,448 cases pass; the 17
  failures are exactly the incremental/replay/session/interface-pruning cases
  that exercise the direct emitter's emission replay, not code generation.
- A thread-local-globals regression found during the `src/ir` differential
  (SSA built binary trapped) was fixed before landing: the shared TLS helper's
  call fixup (`helper_call_fixups`) was not re-based by the relaxation, and
  internally patched helper branches are now kept opaque.

## M8.194 (tentative) - identical code folding

Odin monomorphizes generic procedures and the direct emitter emits the same
body once per specialization (and per package: the runtime's allocator helpers,
`new`/`new_aligned` wrappers, ...). M8.189 measured the duplicate bodies but
left them inert: every procedure was concatenated into one text image.

### Design

Folding runs at the start of `finish_module`, after every body is emitted and
before any patched field is resolved (`src/backend/x64/fold.odin`):

- Procedures are partitioned by an equivalence key: body length, the body
  bytes with every patched field masked out, and the fixup/relocation shape at
  the same relative positions. Procedure targets start wildcarded; the
  partition is then refined by callee class until it stops splitting - the
  greatest fixed point of "same bytes and equivalent callees", so a merged
  body behaves identically for every input. Non-procedure targets must match
  exactly: type ids for hasher/deep-equality fixups, memcmp keys, helper
  offsets, and relocation (section, symbol, addend) triples, so two bodies
  that reference different data are never merged.
- Address-observable procedures stay out: `@(export)`ed ones, ones whose
  address is taken (procedure values, addresses stored in `@(rodata)`
  initializers, runtime init descriptors) and ones targeted by calls into
  their middle (relative calls from replayed package records): merging them
  would change pointer identity or intra-procedure targets.
- The text image is compacted (folded bodies removed, later bytes shifted) and
  every fixup list, relocation, type-info/map fixup index, memoized helper
  offset and capture range is rewritten to the new layout. Calls are patched
  after the fold, so every reference to a merged procedure resolves to its
  representative.
- The emission caches store the folded layout: a capture range for a folded
  procedure carries an `alias` to its representative and no text span
  (`Proc_Emit_Range.alias`, emit cache format v5). Replay restores the
  representative's offset for an alias and re-emits one whose representative
  changed or vanished; the package emission cache does not store aliased
  procedures.

### Measurements

Text bytes from `ODINC_DEBUG_EMIT_SIZES=1`, executable sizes from the same
builds (`ODINC_NO_CACHE=1`; OLS with `-no-bounds-check`):

| program | text before | text after | folded | executable before | executable after |
|---|---|---|---|---|---|
| hello (`fmt.println("hi")`, 405 procs) | 698,655 | 697,968 | 3 procs, 687 B | 1,188,192 | 1,188,192 |
| bst (478 procs) | 771,126 | 770,439 | 3 procs, 687 B | 1,265,824 | 1,265,824 |
| OLS (3,541 procs) | 9,975,589 | 9,580,896 | 508 procs, 394,693 B | 10,960,688 | 10,563,376 (-3.6%) |
| odinc built by odinc (`cmd/odinc`, no `-o:minimal`) | - | - | - | 30,935,760 | 29,072,080 (-6.0%) |

hello and bst keep their executable size: their text saving is below the
page granularity of the loaded image. In OLS the folded text is 394,693 bytes
and the executable shrinks by 397,312 bytes. The duplicate-bodies line of the
size report shows what is left after folding (OLS: 154 procs, 54,739 bytes):
those pairs are not equivalent - different callees, different referenced data,
or an address-observable procedure - and are correctly left alone.

Folding costs about 30 ms of the 268 ms emit phase on OLS (median total build
935 -> 952 ms, ~2%): the equivalence partition hashes each body once and the
refinement rounds only hash procedure targets.

### Suites

- `odin test src/backend/x64` (with `ODINC_BIN`): 121 tests, all pass.
- `odin test src/ir`: 54 tests, all pass.
- `tests/run.sh` (full): every end-to-end case passes. The only failing unit
  test is the pre-existing LLVM backend emit test (`unsigned_shift`), which
  fails identically without the fold.
- OLS runs (`ols version`, and an LSP `initialize` request returns the same
  response as the unfolded build), hello prints `hi`, bst runs.
- A cached OLS build (identity replay and a full build) is byte-identical to
  the uncached build.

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
  (Done in M8.193.)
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

## M8.195 (tentative) - type-info pruning: the probe holes were the bug

M8.189 rejected type-info pruning because `fmt.println(42)` printed an empty
value once only the needed type closure got blobs. The needed set was blamed
(a suspected missed implicit boxing). It was not the needed set: it was the
holes.

### Root cause

`runtime.__type_info_of` (`base/runtime/core.odin`) is an open-addressing hash
table over `type_table`: it starts at `hash(id) = (id << 1) * len % 2^64` and
probes linearly, and it **stops at the first nil slot** (then returns
`type_table[0]`, the invalid Type_Info). The M8.189 experiment left every
pruned slot nil, so any lookup whose probe path crossed a pruned slot failed -
including `int` and `string` for `fmt.println`, whose blobs were present.
A bisection build with independent switches "restoring the full table fixes
it" was really restoring the probe chains.

Proof: the same pruning with pruned slots pointing at the invalid Type_Info
(`id == 0`, no variant) instead of nil makes `fmt.println(42)` print `42`,
`fmt.println("hi")` print `hi`, and the full e2e suite pass. The needed count
is unchanged (152 in hello, 661 in OLS), so no boxing site was added.

### Design

The table stays dense over type ids (index == id, length == type count), so
both backends' direct-index dynamic `type_info_of` paths
(`src/backend/x64/module_emit.odin` `.Type_Info_Of` with `dyn_ti`,
`src/backend/x64/ssa_select.odin` `.Type_Info_Dynamic`) keep working: a
pruned id reads the invalid entry, not nil.

- `emit_type_info_blobs` allocates a real blob only for ids in the needed
  closure. Every other slot is filled with the address of `type_table[0]`.
  `type_table[0]` itself is always a valid zeroed `Type_Info` (variant nil),
  so a probe chain is never broken and a lookup of an unpruned type always
  reaches its entry. A pruned type degrades to exactly the reference's
  unknown-id behaviour instead of corrupting unrelated lookups.
- A needed type whose blob cannot be allocated is also pointed at the
  invalid entry rather than left nil, for the same chain reason.
- If no invalid entry can be built (no Type_Info type at all), pruning is
  skipped and the table is emitted as before.

### Needed set

The set comes from the checked tree and is a conservative over-approximation
of what can reach `__type_info_of`:

- every boxing conversion to `any` (`Conversion` with type `any`): sema
  inserts these for implicit conversions too - call arguments, variadic
  `..any` packs, assignments, returns, map/slice/struct-literal elements and
  default parameter values - so the checked tree sees them all;
- `typeid` constants (`Int_Literal` of type `typeid`), `typeid` globals,
  static `type_info_of` and `type_info(T)` expressions;
- then a closure over the type graph (`mark_ti_closure`): distinct/enum base,
  array/matrix element and index type, pointer/slice/dynamic/simd/bit_set/
  SOA-pointer element, map key and value, union variants, struct and `#soa`
  fields (plus bit-field backing), procedure parameter and result types.

M8.195 also closed closure gaps: `.Matrix`, `.Soa`, `.Soa_Pointer` are
expanded, and the `.Context` early-out is gone (a boxed Context must have its
field types in the table too).

### Sizes

Attribution report (`ODINC_DEBUG_EMIT_SIZES=1`), before -> after:

| program | text | data | executable |
|---|---|---|---|
| hello | 698,655 -> 675,700 | 457,472 -> 45,856 | 1,188,192 -> 756,096 (-36.4%) |
| OLS, `-no-bounds-check` | 9,975,589 -> 9,911,519 | 874,208 -> 243,680 | 10,960,688 -> 10,264,624 (-6.3%) |

Type-info table data: hello 451,056 -> 39,344 (pruned 1,621 of 1,773 types);
OLS 848,000 -> 214,336 (pruned 2,727 of 3,388 types). The text delta is the
per-type hasher/equaler helper procedures that only pruned blobs referenced.
The table array itself (type count * 8) is unchanged.

### Soundness argument and evidence

With every slot non-nil, `__type_info_of` can no longer lose a lookup to a
hole: for a kept id its probe path is entirely non-nil and terminates at its
entry, and for any other id it walks the table and returns the same invalid
entry the reference returns for an unknown id. The remaining risk is a
runtime `typeid` that cannot be derived from boxing, constants or blob fields
(e.g. `transmute(typeid)` of arbitrary data, a typeid from FFI or `#load`
bytes): such an id is pruned and now returns the invalid entry where the
reference returns real info. The reference has no such hole because it emits
every type.

Evidence:

- `fmt.println(42)` prints `42`, `fmt.println("hi")` prints `hi`.
- A reflection differential corpus against the unmodified compiler - fmt of
  structs/unions/enums/maps/dynamic arrays/`Maybe`, `%v`/`%#v`/`%T`,
  `encoding/json` marshal+unmarshal, type switches, `core:reflect` field
  iteration, `map[any]V`, `map[typeid]V`, `..any` varargs, generic boxing,
  `any` in struct fields/returns/slices/maps/unions, dynamic
  `type_info_of(v.id)` with `typeid_base`/`typeid_core` - produces identical
  output (modulo heap addresses and map iteration order).
- Full `tests/e2e.sh`: 1469 cases, 0 failures.
- OLS binary runs (`ols version` -> `ols version dev`).
## M8.196 (tentative) - inliner template copies: #force_inline bodies stay compact

Baseline in this worktree (main 33dbde0, `ODINC_NO_CACHE=1`): hello
(`fmt.println("hi")`) executable 1,188,192 bytes (text 698,655 / rodata 27,473
/ data 457,472), 405 procedures. The reference compiler builds the same
program at 443,768 bytes, with 544 function symbols totalling 266,666 text
bytes - fewer bytes per procedure, not fewer features: the reachable surface
(procedure sets per package) is essentially the same.

### Finding: force-inlined callees inflate their own out-of-line copies

A `#force_inline` procedure is a template: its callers paste its body. The
inliner also spliced every force-inline callee into the template's *own*
out-of-line copy - the copy that exists for call sites the inliner did not
splice (the body is over the node cap) and for address-taking. The copies
therefore carried a full recursive expansion of their helper chain, while
the helpers were emitted separately anyway.

hello's `strconv._ftoa_fast` (three monomorphizations, f16/f32/f64) was
21,236 / 20,758 / 20,747 bytes; the reference's equivalents are 2,217 /
2,219 / 2,661. `_shortest_decimal`, `_to_decimal_precision`, `_scale`,
`_to_decimal_fixed` and `_format_precision` were all inlined into each copy
*and* emitted on their own.

### Fix

`Inline_State.no_stmt_splice`: while the caller is itself `#force_inline`,
force-inline statement splicing is skipped (`src/sema/inline.odin`). The
callees are still spliced where the template expands into ordinary code.
Expression inlining (shape 1) is unchanged.

Measured with the attribution report:

| | before | after |
|---|---|---|
| hello text | 698,655 | 665,600 |
| hello executable | 1,188,192 | 1,155,424 (-32,768, -2.8%) |
| `_ftoa_fast` copies | 21,236 / 20,758 / 20,747 | 7,680 / 7,662 / 7,654 |
| emitted procedures | 405 | 414 (`_format_precision` etc. now keep their own copy) |
| OLS, `-no-bounds-check -o:speed` | 10,960,688 | 10,534,704 (-425,984, -3.9%) |

Variants measured and rejected: `INLINE_FORCE_MAX_NODES` 200 -> 100/60/30
made no difference once the template rule is in (the cap does not bind);
blocking only multi-return splices was worse (hello 1,171,808); disabling
force-inline splicing entirely was worse (hello 1,192,288 - small helpers
are cheaper inlined than called).

### Other leads investigated and closed

- Dead procedures: a call/address-reference closure over the final image
  leaves ~37 procedures (~31 KB) unreferenced, but they are exported
  compiler-rt entry points (`__floattidf`, `__udivmod128_wide`, ...) seeded
  as roots by design; the reference keeps them too (`__floattidf` 732 B).
- bss: the data image is 83% zero bytes, but the longest zero run is 2,734
  bytes and only one 4 KB page is entirely zero, so page-granular NOBITS
  splitting would save ~4 KB. Rejected.
- Per-procedure size is the remaining factor: hello's procedures average
  1,638 bytes vs the reference's 490. The SSA backend (register allocation)
  only reaches 1,054,304 for the whole executable, so stacking-frame traffic
  alone does not explain the gap; the direct emitter's frame-temp traffic
  (1,918 of `_ftoa_fast`'s 4,032 instructions are `mov` between a frame slot
  and a register) remains the dominant term and is tracked separately.

### Suites

- `odin test src/sema`: 57 tests, pass.
- `odin test src/backend/x64` (with `ODINC_BIN`): 121 tests, pass.
- `odin test src/ir` (with `ODINC_BIN`): 54 tests, pass.
- `tests/e2e.sh` (full): pass.
## M8.193 (tentative) - jump relaxation in the direct emitter

Every branch the direct emitter produced was its rel32 form: `jmp` was always
`E9 rel32` (5 bytes) and `jcc` always `0F 8x rel32` (6 bytes), because the target
offset is not known while the body is emitted. Once a procedure is complete all
of its labels are bound, so a branch whose displacement fits in 8 bits can be
re-encoded as `EB rel8` / `7x rel8` (2 bytes). M8.189 estimated ~285 KB
recoverable on OLS from this; the measured text saving is 275,429 bytes.

### Design

A branch is still emitted long (`emit_jmp` / `emit_jcc` record a `Jump_Fixup`
with its kind and condition), so no emission decision changes. At the end of
`emit_procedure` (both the normal and the naked path), `relax_and_patch_jumps`
runs over the procedure's text span:

1. **Fixpoint.** Each branch is a `Jump_Relax{start, old_len, target, short}`.
   A branch is shortened when its displacement, *computed with its own short
   length already in place*, fits i8. The decision is monotone: shortening a
   branch never increases the distance between another branch and its target
   (a branch between them sees its target come closer; one outside sees both
   ends move together), so a branch that fits once stays fitting and the loop
   terminates with the maximal set. A forward branch's own shortening removes
   bytes before its target, which is why the decision uses the short length
   for the branch itself.
2. **Compaction.** The procedure text is rebuilt once: unchanged stretches are
   copied, each shortened branch writes its 2-byte form. The buffer is a
   suffix of `m.e.code`, so the rebuild is `resize` + one append.
3. **Re-basing.** A single monotone position map (sorted shortened-branch
   starts + prefix sums of removed bytes) translates every position recorded
   while the procedure was emitted: the remaining long branches, call/proc
   value/helper/hasher/memcmp/bounds fixups, deferred deep-equality call
   sites, ELF relocation offsets, the helper text offset maps
   (hasher/equal/map info/map cell/memcmp) and scalars
   (hash/eq bytes/cstring/utf16, TLS address helper). Positions outside the
   shortened prefix are unchanged, so entries from earlier procedures are
   untouched by construction.
4. **asm templates.** A template resolves its own labels, but its bytes can
   move afterwards, so `asm_resolve_fixups` now records (displacement, target,
   addend) in the procedure and the patch happens after relaxation. Template
   internal targets shift with their source; RIP-relative references to
   external labels do not.

The decision is asserted to be a fixpoint after compaction (the rel8 form fits
exactly for the branches marked short and the would-be rel8 form does not fit
for the rest), and `ODINC_DEBUG_JUMP=1` reports the per-module census:

| program | jmp short/total | jcc short/total | text saved |
|---|---|---|---|
| hello | 1,192 / 2,033 | 2,949 / 5,074 | 15,372 |
| bst | 1,327 / 2,237 | 3,304 / 5,567 | 17,197 |
| OLS | 15,975 / 26,985 | 56,876 / 76,100 | 275,429 |

(OLS text was 10,165,697 bytes at M8.189; the saving is 2.6% of it.)

### Results

| program | before | after | delta |
|---|---|---|---|
| hello | 1,188,192 | 1,175,904 | -12,288 (-1.0%) |
| bst | 1,265,824 | 1,249,440 | -16,384 (-1.3%) |
| OLS, -no-bounds-check | 10,960,688 | 10,682,160 | -278,528 (-2.5%) |

The executable delta differs from the text saving because segments are page
aligned. hello/bst/OLS binaries run and print their expected output (`hi`,
`Inorder: ...`, `ols version dev`).

Nothing else changes: the emit cache stores the final (relaxed) bytes and
final offsets per procedure, so replay re-bases them like any other cached
procedure; the SSA backend keeps its own rel32 encoder.

### Suites

- `odin test src/backend/x64`: 127 tests (6 new relaxation tests in
  `jump_relax_test.odin`), all pass.
- `odin test src/ir`: pass.
- `tests/run.sh`: native spike, full e2e, export differential and the
  cache/interface/package-emission/session sections all pass. The only
  failure is the paused-LLVM backend unit test (`src/backend/llvm`), which
  fails identically with the unmodified compiler (clang/opt reject its IR
  types). The bst 150 ms timing gate is load-flaky: 161 ms under the
  concurrent suite, 124 ms on the final run, 103-120 ms idle.
- The OLS binary is byte-identical between a cached and an uncached build
  (10,682,160 B).
- `odin test src/ir` (with `ODINC_BIN`): pass.
- `tests/e2e.sh` (full): 1,469 cases, 0 failures.
- hello prints `hi`; OLS built with the changed compiler runs.
## M8.192 (tentative) - frame-slot move peephole and encoder byte wins

Text bytes are from `ODINC_DEBUG_EMIT_SIZES=1`, baseline from this worktree at
main before any change. OLS is `build src -collection:src=src -no-bounds-check`
in `/var/tmp/ols_incr`.

| program | before | after | delta |
|---|---|---|---|
| hello (`fmt.println("hi")`) | 698,655 | 662,805 | -5.13% |
| bst.odin | 771,126 | 732,654 | -4.99% |
| OLS | 9,975,589 | 9,628,049 | -3.48% |

OLS executable: 10,960,688 -> 10,612,528 (-3.17%). All three binaries run and
produce their expected output (`hi`, bst's tree output with exit 0, `ols
version dev`).

Per change (text bytes, same three programs):

| change | hello | bst | OLS |
|---|---|---|---|
| 16-byte staging, XMM/rep copy helper, byte-store REX | -13,720 | -15,002 | -291,618 |
| mov peephole | -22,130 | -23,470 | -55,922 |

### Where the OLS text goes (attribution done first)

Instruction census of the OLS text segment (objdump over the raw image):

- 1.93 M instructions; `mov` is 66.2% of the bytes, `lea` 9.8%, `movups`
  2.8%, `add` 2.8%, branches ~7%.
- 46% of the whole text is `mov` with an `[rbp +/- disp]` operand (4.54 MB of
  9.88 MB).

A per-procedure layout dump (`ODINC_DEBUG_FRAME` extended with the locals high
water mark, cross-referenced with the procedure ranges) splits the rbp traffic:

| rbp mov traffic (OLS) | accesses | bytes |
|---|---|---|
| locals, disp8 | 97,857 | 393,654 |
| locals, disp32 | 147,249 | 1,024,711 |
| temps, disp8 | 16,824 | 68,140 |
| temps, disp32 | 436,607 | 3,049,917 |

Two thirds of the rbp bytes are frame temporaries, and 98% of those are beyond
the disp8 range. That is the shape of the remaining problem: each intermediate
value gets its own 16-byte-aligned slot, slots are never reused, and every slot
lives above the locals, so its displacement is disp32.

Why a peephole cannot recover most of it: a slot-value cache over the stream
(store-to-load forwarding, invalidation on calls/branches/unknown stores)
recovers only ~152 KB of the 3 MB in a sound model; the values are not
redundant, they are single-use spills around calls and branches. The same
conclusion from the per-proc text totals: `get_selector_completion` is 108,699
bytes against the oracle's 16,284, `resolve_hover_information` 102,236 against
23,369 - and the first one has an 87,936-byte frame. The SSA backend, which
does have a register allocator, produces 7,730,414 bytes of text for OLS
(-22.5%) from the same frontend; the oracle produces 3,446,933.

### Changes

1. **Frame-slot mov peephole** (`src/backend/x64/encoder.odin`,
   `Peep_State`). The direct emitter records which register holds a frame
   slot's current value, so `mov [s], rax; mov rax, [s]` drops the load,
   `mov [s], rax; mov rcx, [s]` becomes `mov [s], rax; mov rcx, rax`, and
   `mov rax, [s]; mov [s], rax` drops the store. A 32-bit reload of a 64-bit
   slot becomes `mov r32, r32` (the zero-extension is preserved), and a 64-bit
   reload of a 32-bit slot is not fused (the upper half is unknown).
   Safety: the chain is anchored on the byte length, so any instruction the
   record does not see (calls, branches, SSE moves, all non-mov emission)
   breaks it; `bind_label` calls `peep_invalidate` because a jump target emits
   no bytes; a store through a non-rbp base ends the chain (a frame pointer can
   be in that register); the peephole is enabled only for the direct backend
   and never spans procedures. Two bugs were caught by `odin test src/ir`
   while developing it: a dropped 32-bit self-mov (which zero-extends) and
   keeping the record across a store through a pointer that could alias the
   slot.
2. **16-byte call argument staging** (`emit_call`). A string/slice/any/soa
   argument was copied with two GPR load/store pairs through an address temp
   (6 instructions); it is now one `movups` load + one `movups` store.
3. **`emit_copy_rbp_to_rbp`** now uses 16-byte XMM15 blocks and `rep movsb`
   from 48 bytes, like `emit_copy_bytes`, and `emit_copy_rbp_slots` (defer
   context save/restore) uses it instead of materializing both addresses.
4. **`mov_m8_r64`** no longer emits a bare REX prefix when the byte register
   is al/cl/dl/bl and the base is a low register (18,724 such prefixes in OLS).

### Remaining leads

- Frame-slot reuse: with temps at offsets below 128, essentially all of the
  3.05 MB of temp disp32 traffic would become disp8. A statement-scoped arena
  is the obvious scheme, but it is only sound if no temp outlives its
  statement; the known carriers are `bounds_temps`, `defer_ctx_offs`,
  `multi_results`, the deferred-call argument temps, and escaping addresses
  (`&T{...}`, pointers passed to calls). That audit (561 `alloc_temp` sites)
  is the work item.
- Register allocation is the structural answer; the SSA backend already gets
  22.5% on OLS and is the place to push (frame shrinking, more procedures).
- Jump shortening (every branch is rel32) and identical code folding need a
  text compaction pass with fixup rebasing.

### Suites

- `odin test src/backend/x64` (with `ODINC_BIN`): 123 tests, all pass (two new
  peephole tests).
- `odin test src/ir`: 54 tests, all pass.
- `tests/e2e.sh` (full): pass (1466 cases, exit 0).
- hello, bst and OLS binaries run; `ols version` prints `ols version dev`.
