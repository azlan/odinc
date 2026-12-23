# Stdlib re-audit against the fbea30ba6 oracle

Date: 2026-12-22. Harness: `tools/official_chunks.sh` (merged-file method of
`tests/run.sh` / `tools/mk_official_test.py`), oracle `/home/server/code/Odin`
at `fbea30ba6` (dev-2026-12), odinc at the `audit/stdlib-fbea` branch (based on
`f2e2d395`). Every `$ODIN_ROOT/core/<pkg>` directory with test `.odin` files
was run (85 suites), chunked for the long ones. A failure identical under the
oracle is environmental, not a divergence. Full suite on the branch: 1498 ok;
only the load-flaky bst timing gate failed.

## Package table

MATCH (identical output; both pass):
bytes, c/libc, container, diff, encoding/asn1, encoding/base32,
encoding/base64, encoding/csv, encoding/endian, encoding/entity,
encoding/hex, encoding/hxa, encoding/ini, encoding/json,
encoding/json/differential, encoding/json/reference,
encoding/json/user_unmarshaler, encoding/pem, encoding/uuid,
encoding/varint, encoding/xml, flags, fmt, hash, math, math/big_cutoffs,
math/bits, math/cmplx, math/ease, math/linalg, math/linalg/glsl,
math/noise, mem, nbio, odin, path/filepath, reflect, simd, slice, sort,
strconv, strings, sync, sys/darwin, sys/info, sys/kqueue, sys/linux,
sys/posix, sys/uefi, sys/windows, terminal/ansi, testing, text/edit,
text/match, text/scanner, thread

BOTH_FAIL_EQUAL (fails identically under the oracle - environmental or
upstream):
- archive/tar, os, text/i18n, unicode - same failing tests on both sides
- dynlib - `win32.GetModuleHandleW` does not exist on Linux (both reject)
- sync/chan - upstream test/implementation skew
  (`chan.__try_select_raw_pause`, both reject)
- sys/kqueue/structs, sys/posix/structs - merged harness redeclares `main`
  (both reject)
- http/server - no libcurl here: the oracle fails at link; odinc links with
  the missing-library stub and the run traps in it

ORACLE_ONLY_FAIL:
- crypto/wycheproof - the merged file redeclares imports so the oracle cannot
  build it; odinc builds and passes all 4 chunks

ODINC_DIVERGE, fixed in this round (now matching):
- encoding/cbor - `test_bit_set_endianness` (u64be bit-set storage kept both
  the native and byte-swapped pattern) and `test_diagnostic_and_json_oom`
  (the make-map reserve error was dropped)
- compress - all 16 chunks failed to build: a named enum shorthand argument
  (`.Default`) of a proc group resolved against the wrong enum
- math/rand - build failure: a wide negative literal was range-checked
  against a non-numeric (bool) expected type
- math/fixed - an `i32be` conversion as a leaf operand skipped the
  memory-boundary byte swap
- text/regex - 31/36 tests: empty match everywhere. Value-cache aliasing bug
  (overlapping frame slots), first bad commit `e657e909`; fixed on
  `fix/value-cache-merge`, see `docs/value_cache_merge_soundness.md`.
- math/big - build failure: a nested proc named `add` shadowed the
  qualified package member `big.add` (the alias rewrite matched by base name
  across a package qualifier); fixed on `fix/value-cache-merge`. The suite
  now runs: 166/167, `test_fix_powmod_aliasing` fails in the direct backend
  (SSA and the oracle pass) - pre-existing at main, reproduced there with the
  shadowing renamed away.

ODINC_DIVERGE, remaining (documented, not fixed):
- runtime - `test_soa_array_elem_swizzle`: indexing a #soa element swizzle
  with a runtime index drops the swizzle map (`fixed[1].wz[i]` returns
  element lanes 0..n instead of the swizzled ones). Constant indices and
  swizzle values are correct; both backends agree, so the checked tree is
  wrong.
  FIXED (2026-12-22, `fix/soa-swizzle-index`): the indexed swizzle is now a
  value, not a place - runtime indices are lowered through a same-type
  conversion so both backends materialize the swizzled lanes, and
  assignment/address-of/slicing are rejected like the reference. See
  `docs/soa_swizzle_index.md`; the runtime suite now matches the oracle
  chunk for chunk.
- math/fixed - the BE comparison inside a generic instantiation
  (`x.i == c.raw`, both i32be, identical raw words) compared false while
  copies of the same values compared equal. FIXED (`b0b9c683`): the
  `.Field` leaf operand now byte-swaps like `.Local`; merged suite
  `PASSED 15` both sides.
- io - build failure: polymorphic inference of the nested `print_utf16` in
  the merged test file. Handled in the other odinc workspace (parser2 where-clause
  poly fixup + nested generic `$T` inference); not touched here.
- math/linalg/hlsl - build failure: `#assert(type_of(hlsl.sign(hlsl.uint(1))) == hlsl.int)`
  failed in the merged context although the type is right at run time.
  FIXED (`2dbe124e`): the const-eval base-name fallback ignores the package
  qualifier, so `hlsl.sign` ran `core:time/datetime/internal.sign`; merged
  suite `PASSED 13` both sides.
- net - 3 DNS tests (parse bounds, srv names outliving the temp allocator,
  parse-failure frees). No longer reproduces on the current tree: oracle and
  odinc both `PASSED 29` (checked 2026-12-22, `audit/divergences-2`).
- time - 4 timezone tests. No longer reproduces: both `PASSED 13`.
- archive/zip (`test_write_options`), archive/sevenz (`test_write_metadata`),
  image (three qoi tests, not one) - one extra failing test each on top of
  the failures both sides share. FIXED (`85535e46`, `9682f261`): the `.Field`
  leaf load used a full 8-byte `mov` for a 2-byte bit-set field, and
  `emit_binary_const_right` compared a big-endian local against an immediate
  by its byte-swapped memory image. All three suites now fail exactly like
  the oracle.

## Checkpoint 2026-12-23

Regression checkpoint after the backend/sema changes that landed since the
audit (never types and diverging statements, proc-group validation, RBX
preservation across ABI boundaries, 128-bit operand fixes, value-cache
byte-range invalidation, locked-atomics cache invalidation). Same harness
(`tools/official_chunks.sh`, merged-file method), odinc at
`audit/stdlib-checkpoint` (main `f7df42ff`), oracle `fbea30ba6`. Every MATCH
package above was rerun, plus the fixed/remaining priority suites
(math/big, math/fixed, math/rand, compress, text/regex, runtime, os) - 63
suites, chunked where long (compress 16).

Result: all 63 suites match the oracle - identical stdout per chunk and
identical run exit codes (`os` still fails the same tests on both sides;
`math/big` is now fully oracle-identical, the documented
`test_fix_powmod_aliasing` direct-backend failure no longer reproduces).
No new divergence.
Full e2e suite: green except the known/accepted failures: pre-existing
`llvm.test_emit_llvm_scalar_corpus`, the load-flaky bst timing gate (213 ms in
suite; best 102 ms of 5 standalone at load ~4) and 2 ir SSA tests that pass
standalone (54/54).

## Re-audit 2026-12-24

After the ~240 commits following the checkpoint, 26 suites (this audit's MATCH set
plus the previously diverging io, time and os) were rerun: all byte-identical to
the oracle, no regressions. See `docs/stdlib_audit_2026-12-24.md`.
