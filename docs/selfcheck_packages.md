# Self-check: compiling odinc's own packages with odinc

The unit tests in `tests/run.sh` are built by the official Odin compiler, so
odinc never has to compile its own sources. This audit closes that gap: every
package under `src/` is compiled by the odinc binary built from the same tree,
so a conformance bug that only shows up on the compiler's own code surfaces
here instead of in a downstream program.

## Method

```sh
./build.sh
export ODIN_ROOT=/home/server/code/Odin ODINC_NO_CACHE=1 TMPDIR=/var/tmp
export ODINC_BIN="$PWD/bin/odinc"   # tests that spawn the compiler use it too
./bin/odinc test src/<pkg>
```

`odinc test` covers the packages with `@(test)` procedures. A package without
any is checked instead with `odinc check src/<pkg> -no-entry-point`: plain
`check` of a library package reports "no 'main' procedure found", which the
oracle does too, so `-no-entry-point` is the invocation that actually checks
the package. Classifications: PASS (exit 0), REJECT (compile errors), WRONG
OUTPUT (the test binary ran but a test failed), CRASH (signal/timeout).

## Matrix

| package | before | after |
| --- | --- | --- |
| src/arena | PASS (check) | PASS (check) |
| src/ast | PASS (check) | PASS (check) |
| src/backend/llvm | REJECT | **PASS** (1 known test failure: `llvm.test_emit_llvm_scalar_corpus`) |
| src/backend/x64 | REJECT | **PASS** (161/161 tests) |
| src/checked | PASS (check) | PASS (check) |
| src/diag | PASS (check) | PASS (check) |
| src/driver | REJECT | **PASS** (17/17 tests) |
| src/ir | WRONG OUTPUT | **PASS** (54/54 tests) |
| src/lexer2 | PASS | PASS |
| src/linker | PASS | PASS |
| src/object/elf | PASS | PASS |
| src/packages | PASS | PASS |
| src/parallel | PASS (check) | PASS (check) |
| src/parser2 | PASS | PASS |
| src/persist | PASS (check) | PASS (check) |
| src/sandbox | PASS (check) | PASS (check) |
| src/sema | PASS | PASS |
| src/source | PASS (check) | PASS (check) |
| src/spike | PASS (check) | PASS (check) |
| src/strtab | PASS | PASS |
| src/types | PASS | PASS |

Full self-build of the compiler itself (direct backend):

- `odinc check cmd/odinc`: clean.
- `odinc build cmd/odinc -out:<binary>`: succeeds and the produced binary runs
  (`version`).

## Fixed in this audit

### 1. An imported proc sharing an intrinsic's base name captured the call

`sema`, commit `40bcb99c`. Repro (odinc rejected, oracle accepts):

```odin
// lib/lib.odin
package lib
read_cycle_counter :: proc(b: ^int, t: int) -> int { return b^ + t }

// main.odin
package main
import "base:intrinsics"
import "lib"
main :: proc() {
	x := intrinsics.read_cycle_counter()
	_ = x
}
```

odinc reported `procedure '__builtin$read_cycle_counter' expects 2
argument(s), got 0 (missing 'b')`. Root cause: a selector on
`base:intrinsics` is rewritten to the intrinsic name `__builtin$<name>`, and
the call-resolution fallback that finds runtime builtins by base name
(`__pkgN$<name>`, lowest package index wins) matched the imported user proc,
because `call_base_name` splits on `$`. The `__builtin$` form is an intrinsic
callee, never a package symbol, so the fallback is skipped for it and the
intrinsic stub resolves. The same bug made three of the compiler's own
packages fail (`src/backend/x64`, `src/backend/llvm`, `src/driver` - their test
files import `core:testing`, whose runner calls
`intrinsics.read_cycle_counter()`, while `src/ir` declares a proc of that
name).

e2e: `package_intrinsic_shadow` (`tests/e2e.sh`).

### 2. ir pair-corpus case used the old pointer binding for `for &v`

`src/ir/lower_test.odin`, commit `b3e90c06`. The `for_map_iteration` case wrote
`v^ = v^ * 3` inside `for _, &v in m`. A range `&` binding is a reference with
the element type, so the write is `v = v * 3`; the oracle rejects `v^` on the
map value ("Cannot dereference 'v' of type 'int'") and so does the direct
backend after `82b7f06d` ("for-& loop variables bind as references with the
element type"). The test asserted the old shape and failed. The case now uses
the reference form and passes on both backends.

## Classified leftovers

- **Sema diagnostics from imported packages are attributed to the main file.**
  A diagnostic carries a byte offset within its own file, and
  `report_diagnostic` maps an offset against the entry file only; the loader
  attributes its own diagnostics (`add_at_loc`), but sema never sets an
  explicit file (`diag.add` only). Example: an undeclared identifier in
  `lib/lib.odin` is reported as `main.odin:<line>:<col>` computed from the
  offset in the wrong text. This is a diagnostics-quality issue, not a
  rejection: nothing fails to compile because of it.
  **Fixed** by per-declaration file plumbing through the checker plus a source
  map on the diagnostic list: see `docs/diag_positions.md` and
  `tools/diag_positions.py`.
- `llvm.test_emit_llvm_scalar_corpus` fails in `src/backend/llvm`'s test run,
  the pre-existing known failure (LLVM backend development is paused).
