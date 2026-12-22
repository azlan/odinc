# OLS test-binary address-space footprint: constant string concatenation

Date: 2026-12-23. Branch `fix/va-footprint`.
Follow-up to `docs/verification_round2_stdlib_ols.md`, which recorded that the
odinc-built OLS test binary peaks at 2.9-7.8 GB of virtual address space
(oracle: 2.75 GB) and aborts under an 8 GB `RLIMIT_AS` inside glibc's lazy
`dlopen` of libgcc_s during `pthread_cancel`, with 16 x 32 MB thread stacks,
heap and "a ~4 GB anonymous reservation" in the core.

## Measurement

The OLS test binary is built the documented way from the OLS checkout
(`/home/yuzer/code/ols`, `tests/` directory):

```
odin build ../tests -build-mode:test -collection:src=../src \
     -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:<binary>
```

for each compiler (oracle `fbea30ba6`, odinc from this tree). A sampler reads
`/proc/<pid>/status` and `/proc/<pid>/maps` every 10-20 ms, records `VmSize`,
`VmRSS` and the full mapping list at the peak, and classifies the mappings.
`OLS_BUILTIN_FOLDER=/home/yuzer/code/ols/builtin` is set at run time.

### Full suite (1115 tests): peak address space

| build                | peak VmSize | anon `rw-p` maps | anon `rw-p` | anon `---p` | wall  |
|----------------------|------------:|-----------------:|------------:|------------:|------:|
| oracle               | 2778.6 MiB  | 90               | 1864.1 MiB  | 906.4 MiB   | 11.1 s |
| odinc, before        | 5086-5143 MiB (round 2 doc: 2.9 / 5.2 / 7.8 GB across runs) | 1099 | 4316.9 MiB | 772.1 MiB | 19.7 s |
| odinc, after this fix| 2650-2862 MiB | 98              | 1925.5 MiB  | 925.0 MiB   | 9.6 s |

After the fix the mapping profile matches the oracle's shape: the
`anon rw-p` size histogram has no flood in the 512 KiB-4 MiB range
(before: 984 mappings there, 1099 total; after: 98 total, like the oracle's 90).
The `VmRSS` peak drops from 4032 MiB to 960 MiB (oracle: 725 MiB).

### One test (`ast_hover_in_nested_blocks`): syscall counts

`strace -f -e trace=mmap,munmap,mprotect,madvise,brk`:

| build         | mmap calls | of which 37/39-byte | peak VA |
|---------------|-----------:|--------------------:|--------:|
| oracle        | 24         | 0                   | 136.3 MiB |
| odinc, before | 747        | 714                 | 142.3 MiB |
| odinc, after  | 33         | 0                   | 139.4 MiB |

The 714 tiny mappings were made by a thread-pool worker, each a separate
one-page mapping that is never unmapped.

## Root cause

Two layers, both in odinc.

1. **sema never folded string concatenation in expression contexts.**
   The constant-folding block in `check_expr` only attempted const-eval when
   both operands had integer constant values, so `"a" + "b"` - and
   `#procedure + " expr"` - stayed a runtime `Binary` node even though both
   operands are compile-time constants. (String concatenation *was* folded in
   constant contexts such as `X :: "a" + "b"`, which is why the existing
   tests and globals looked fine.)

2. **The x64 direct emitter implements runtime string concat with a leaking
   `mmap`.** `emit_string_concat` (src/backend/x64/module_emit.odin) issues a
   raw `SYS_mmap(NULL, 16 + total + 1, RW, PRIVATE|ANON)`, writes a 16-byte
   header `{data = base + 16, len = total}` at the base, copies both operands
   and a trailing NUL. Nothing ever `munmap`s the result, so every runtime
   concatenation permanently consumes at least one page and fragments the
   address space into many small mappings.

The oracle folds the same expressions to string literals and emits no
allocation at all. (Official Odin rejects a non-constant `+` on strings
outright - "String concatenation is only allowed with constant strings" -
so its runtime path is never reached.)

OLS's indexer calls `spall.trace(#procedure + " expr", ...)` and
`spall.trace(#procedure + " common")` for every symbol batch. The two
operands are constants, but odinc evaluated them at run time: the allocation
sizes observed (37 and 39 bytes = 16-byte header + 20/22 bytes + NUL) are
exactly `len("collect_symbols") + len(" expr")` and
`len("collect_symbols") + len(" common")`. Hundreds of these per test,
thousands across the suite, produced the ~4 GB anonymous reservation and the
matching RSS growth documented in round 2.

## Fix

Commit `sema: fold constant string concatenation in expression contexts`.

In `check_expr`, before building the runtime `Binary` node: for `.Add` with
both operands of the same string type, attempt `const_eval_expr`; on success
replace the expression with the folded `String_Literal` (the operand type is
preserved), on failure discard the diagnostics the attempt produced and
continue exactly as before. Runtime concatenation of non-constant operands -
an odinc extension covered by `tests/e2e.sh` (`string_concatenation`,
`string_concatenation_printf`) - is unchanged.

## Verification

- OLS test suite: 5/5 runs pass under `ulimit -v 8000000` (8 GB `RLIMIT_AS`),
  all 1115 tests successful each time; peak VA 2.65-2.86 GB, i.e. oracle
  parity instead of 5-8 GB.
- `src/sema` (59 tests), `src/backend/x64` (143), `src/ir` (54) unit suites:
  all pass; a new sema assertion checks that `d := "x" + "y"` in a body is a
  `String_Literal`, not a `Binary`.
- Full `tests/run.sh`: e2e 1535 ok / 0 failed, native spike ok, every unit
  package green except the pre-existing documented LLVM shift IR failures
  (`unsigned_shift`, `u8_shift`; docs/llvm_backend_design.md, unrelated - the
  LLVM backend is paused and this change does not touch it).
- bst sema perf, same machine, `perf stat -e instructions` on
  `odinc check tests/src/bst.odin`: warm 482.0-482.6 M on this branch vs
  482.0-482.6 M on a pristine main build; `ODINC_NO_CACHE=1`
  1011.4-1011.7 M vs 1011.1-1011.3 M. No measurable cost from the fold.

## Remaining

The runtime-concat extension still allocates with `mmap` and never frees.
That is inherent to the extension's design (the result is an immortal string),
it is now unreachable for constant operands - the only form the official
language accepts - and OLS no longer triggers it at all.
