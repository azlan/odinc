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
  (`x.i == c.raw`, both i32be, identical raw words) still compares false
  while copies of the same values compare equal.
- io - build failure: polymorphic inference of the nested `print_utf16` in
  the merged test file.
- math/linalg/hlsl - build failure: `#assert(type_of(hlsl.sign(hlsl.uint(1))) == hlsl.int)`
  fails in the merged context although the type is right at run time.
- net - 3 DNS tests (parse bounds, srv names outliving the temp allocator,
  parse-failure frees).
- time - 4 timezone tests.
- archive/zip (`test_write_options`), archive/sevenz (`test_write_metadata`),
  image (one test) - one extra failing test each on top of the failures both
  sides share.
