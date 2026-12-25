# Language-conformance sweep: official tests beyond `core`

Official checkout: `/home/server/code/Odin` at `210bf08f5` (reference semantics
only). odinc built from this tree with `./build.sh`. Method: each official test
directory is merged into one `package main` program by
`tools/mk_official_test.py` (platform `#+build` filtering, `when` platform
guards, attribute-aware name deconfliction, synthesized `main` calling every
`@(test)` proc, or `MERGE_NO_MAIN=1` for directories with their own `main`).
The same merged source is built by odinc and by the oracle and the outputs are
compared, so a result is never a difference in driver behavior. `tests/abi`
uses the official `run.sh` corpus generator instead (it needs clang).

## Suite summary

| suite | classification | detail |
| --- | --- | --- |
| `tests/internal` | **PASS** (matches the reference) | 385 tests in 112 platform-relevant files (checkout `fbea30ba6`). The merged harness source checks clean, builds and runs to completion. The only failing group is `test_type_info_subtype_records`, the same one the reference fails in the merged harness (a merge artifact: the test asserts the package name `test_internal` while the merged harness is `package main`, round 60). Round 61 fixed the four ABI conformance groups (`test_abi_scalars/arrays/simd/records`) whose corrupted state also crashed a later map test; the root cause was identical-code folding merging generic specializations that differ only in a type-info reference. Earlier rounds: `#branch_location` (45), the `#unroll` tail errors (45), asm-template XMM/AVX operands (38), asm call targets and negated memory indexes (39), down from 456 check errors before round 35. |
| `tests/issues` | **mixed** | 284 directories (round 49 re-run): 159 PASS, 96 PASS (both reject), 17 ORACLE_FAIL (odinc accepts what the oracle rejects), 2 OUR_BUILD_FAIL, 8 SKIP, 2 DIFF (one non-defect, one real). The full table at the end is the round-49 snapshot. |
| `tests/issues` | **mixed** | 284 directories (round 52 re-run, `docs/sweep_round52.tsv`): 162 PASS, 103 PASS (both reject), 10 ORACLE_FAIL, 8 SKIP, 1 DIFF (round 49 was 159/96/17/8/2 plus 2 OUR_BUILD_FAIL). The round-49 table further down is the previous snapshot; the Round 52 section at the end classifies every remaining non-PASS entry. |
| `tests/issues` | **mixed** | Round 55 re-ran all 284 directories (`docs/sweep_round55.tsv`): **167 PASS, 104 PASS (both reject), 9 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF**. The ordinary directories are unchanged from round 54; the difference is the 4 multi-package recipe directories: `test_paths_identity` and `test_paths_sandbox` now **PASS** their official run.sh recipes, while `test_paths_needed` and `test_issue_4273` are **BLOCKED** on shared-library output (`-build-mode:dll`, documented in the Round 55 section). The 4 remaining SKIPs are Windows-only directories. A later round (57) closed 8 of the 9 ORACLE_FAILs: **167 PASS, 112 PASS (both reject), 1 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF**. |
| `tests/issues` | **mixed** | Round 63 re-ran all 287 directories (`docs/sweep_round63.tsv`): **170 PASS, 112 PASS (both reject), 1 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF** - the same classification, mode and detail for every directory as round 62 (zero delta), after the 64 commits merged since. See the Round 63 section. |
| `tests/issues` | **mixed** | Round 64 re-ran all 287 directories at HEAD after 182 further commits (`docs/sweep_round64.tsv`): **170 PASS, 112 PASS (both reject), 1 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF** - again zero delta, per-directory identical to rounds 62 and 63. See the Round 64 section. |
| `tests/issues` | **mixed** | Round 65 re-ran all 287 directories (`docs/sweep_round65.tsv`): **170 PASS, 112 PASS (both reject), 1 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF** - zero delta again, per-directory identical to round 62 after normalizing the scratch path. The merged `tests/internal` program did regress in this round (min/max operand typing) and is fixed here; see the Round 65 section. |
| `tests/parapoly` | **PASS** | 23 tests; the merged harness source builds and runs under odinc (PASSED 23) with the same output as the oracle. Fixed in this round: float brace literals through `[]$T`/`[$N]$T` (a speculative diagnostic leaked), untyped ternary arguments to poly params, mixed int/string/bool const params of a generic struct, the `append` builtin group with untyped braces, deferred selector/empty literals, `when ODIN_DEBUG` (build-context constants past index 17). Re-audited 2026-12-23 at oracle `fbea30ba6`: still 23/23 with identical output; the round's 96-case differential probe set found two more odinc rejections of oracle-valid code (both fixed, see the parapoly round section). |
| `tests/parapoly_concurrency` | **SKIP** | `poly_stress.py` stress-tests the official compiler's *multithreaded* checker (deadlocks, races, nondeterminism across thread counts). odinc's checker is single threaded and has no equivalent failure mode. Its generated corpora (struct 300 pairs/200 procs, spec 120/200, union 20) do build and exit 0 under odinc and the oracle alike. |
| `tests/abi` | **PASS** | Re-verified at round 64 (2026-12-23): the generated corpus (`abi_corpus.odin`, 229 tests, all tiers) reports `Finished 229 tests ... All tests were successful.` under odinc, and `com.odin` (3 tests, C++ method ABI) passes 3/3. See `docs/abi_round.md` for the method and the reference-compiler comparison. |

## Fixed in this sweep (commit `dae2c51`)

Every fix has an e2e regression under `tests/src` inline cases in `tests/e2e.sh`.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | file-private `Either :: union($T)` and `Pair :: struct($T,$U)` in one file, then `Pair(int,int)` | `same_base_name` compared only the last `$` segment; `Either$file0` and `Pair$file0` both end in `$file0`, so the struct call was routed to the union template | compare every shared `$` segment from the end |
| 2 | `S :: struct { tail: intrinsics.Unroll_Tail }` | `base:intrinsics` is an empty package, so its types must be pre-registered in the type table; `Unroll_Tail` was missing | register the enum and its members (`Loop`, `Unrolled`, `None`) |
| 3 | `Box :: struct($T: typeid){...}; Alias :: Box; A :: Alias(int)` | a const aliasing a generic template was not recognized; `Alias(int)` never reached instantiation, and identity would have diverged from `Box(int)` | record template aliases in `types.Table`, canonicalize the template name before lookup and instantiation |
| 4 | `Return :: intrinsics.type_proc_return_type(proc() -> T, 0)` | the intrinsic was not implemented in type position at all | implement `type_proc_return_type` / `type_proc_parameter_type` in `resolve_type_arg` and `resolve_type_expr` |
| 5 | `n := u64(256); u8(1) << n` | narrow shift kinds only used `CL` (masked by the CPU); 64-bit signed `>>` overflow returned the sign of the *count* | shared `emit_shift_checked`: counts >= bit width give 0 or the sign fill for every width |
| 6 | `g := #soa[]P{1023 = {9, 10}}` | an `#soa` slice global was initialized as if the 24-byte header were the element storage; keyed literals with a large index wrote past it (compiler bounds panic) | lower the literal into a fixed SOA backing array and a new `Soa_Slice` init descriptor (one pointer per column, then the length) |
| 7 | `Outer{inner = &Inner{...}}` as a global | address-of-compound-literal was only recognized for top-level pointer globals, not for a pointer field inside an aggregate initializer | try `eval_pointer_literal_address` first in the aggregate `.Pointer` case |
| 8 | `intrinsics.non_temporal_load/store` | not implemented | lower to ordinary deref/assign (same as `volatile_*`) |

Second round (asm and clobbers):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 9 | `xorps %xmm1, %xmm1` in an `asm` body | the encoder had XMM operands and `movaps` but no `xorps`; unknown instructions emit `ud2`, so the binary died with SIGILL | encode `xorps`/`xorpd` |
| 10 | `proc "naked" ()` | `"naked"` was parsed but dropped, so the backend emitted a full prologue/epilogue; the body's asm `ret` then returned to a stack address (SIGSEGV) | `Proc.naked` -> `checked.Procedure.is_naked`; the backend emits the body with no prologue, no parameter spill and no epilogue, and inlines zero-arg asm template calls so their `ret` returns from the naked proc |
| 11 | bare `in` in an asm body (`test_issue_asm_keyword_mnemonic`) | `in`/`out` were unsupported and encoded as `ud2` | encode `in`/`out` (implicit accumulator from pinned registers, `dx`/imm port, explicit forms); the binary now segfaults on the privileged port exactly like the oracle |
| 12 | `[dynamic; 8]union{[dynamic; 8]int}` as a struct-literal field | a fixed-capacity dynamic array interned while its element type was incomplete froze a length offset from the old element size (size 8 instead of 648), so literal writes were based on the wrong layout | recompute fixed-cap dynamic sizes after all unions/structs are laid out and relayout dependents (same fixpoint as stale unions) |

Third round:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 13 | `Q :: distinct quaternion128; q: Q; q = 1` segfaults | quaternion conversion took the component type from `elem_of(expr.type)`, which for a distinct type is the whole quaternion (32 bytes), so component stores were spaced 32 bytes apart and wrote outside the temporary | strip distincts before reading the component type (conversion and `Complex_Construct`) |
| 14 | `Type_Info_Struct.equal` is nil for a non-simple struct (`test_issue_equal_proc_dependencies`) | the type-info emitter only generated equality helpers for map keys, never filled the `.equal` field the runtime contract expects | set `.equal` for comparable struct/union type infos that are not Simple_Compare, reusing `ensure_type_equal` |

Fourth round:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 15 | `v.xy, v.zw = v.zw, v.xy` (`test_issue_swizzle_multi_assign`) | multi-assignment addressed a multi-lane swizzle target with `emit_lvalue_addr`, which has no single address for it; the address slots held stale values | keep the base address for multi-lane swizzle targets and scatter each lane from the result temp |
| 16 | `bit_set[Key; [6]u64]` (`test_issue_8152`) | an explicit backing type was rounded to a machine word (16 bytes), the backing array type was dropped by parser2 (`bitset_underlying` is a name), and literals/loads/stores/`in` only handled <= 128 bits | keep the backing type's size/align, lower the backing as a type expression (`bitset_underlying_te`), and handle wide sets as aggregates: byte-indexed `in`, full literal init, aggregate load/store, in-place compound ops, `#reverse` iteration |
| 17 | `c.zyx.x = 7` / `s[1].zyx.x = 7` (`test_issue_7889`) | chained swizzle lvalues were not composed; SOA swizzle stores were not scattered to columns | flatten chained swizzles to base + composed lanes, including the SOA column path for single- and multi-lane targets |
| 18 | `switch text { case "0"..="9": }` with a cstring tag (`test_issue_7853`) | range case bounds were compared as integers (pointer values) for cstring tags | lexicographic cstring/cstring16 range compare (`emit_cstring_cmp_to_rax`) |

Fifth round:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 19 | `switch s { case "0"..<"9": }` with a `string16` tag (`test_issue_7853`) | string range cases fell through to the integer compare; the bound expression was also evaluated after the tag pointer was loaded into R9, so it could be clobbered | `emit_string_cmp_to_rax` (header lexicographic compare, u16 units for string16) and spill the bound to a temp before loading the tag and bound comparison operands |
| 20 | `[ab: u8 = a]` width view in an asm template (`test_issue_asm_written_inputs`) | the view's declared type was dropped by the parser, so the view inherited the aliased operand's 64-bit width and `add ab, 1` encoded as a 64-bit add | carry the view/scratch type through `Asm_Map.view_type` into the checked procedure and take the binding width from it |

Sixth round (parapoly):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 21 | `p :: proc(s: struct{x: $T, y: T}) -> T` (`parapoly`) | `infer_poly_from_type` had no anonymous struct case, so `$T` declared inside an anon struct parameter was never bound at the call | infer field by field from the argument struct (by name, positionally for unnamed fields) |
| 22 | same | parser2 fixed bare poly references per anon struct field with only the struct's explicit poly list, so `y: T` after `x: $T` stayed a named type | accumulate poly names across an anon struct's fields and an anon union's variants while fixing |
| 23 | `f :: proc(a: ^[dynamic]$E, e: E); f(&a, {1, 2, 3})` | the untyped brace literal argument was checked to a default bit_set and used as the inference source for `E`, conflicting with the `&a` bound | defer brace-literal inference when the other arguments already bound every poly parameter of that parameter |

Seventh round (parapoly):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 24 | `uf :: proc(u: union{$T, int}) -> T` | `infer_poly_from_type` had no anonymous-union case, and anonymous unions were only uniqued by AST node, so the instantiated `union{f32, int}` was a different type from the argument's identical union | infer template variants against the argument's variants; unique anonymous unions structurally (ordered variant ids + flags) in `types.Table.anon_union_shapes` |
| 25 | `pp_ptr(m)` where `m: [^]int` and `pp_ptr :: proc(p: ^$T)` | `.Pointer`/`.Multi_Pointer` inference rejected the other pointer kind, though `^T` and `[^]T` are interchangeable | accept either kind and infer the element |
| 26 | `elem :: proc(a: [3]$T); elem({1, 2, 3})` | an untyped brace literal was inferred from its default checked type (a bit_set), so its elements never bound `$T` | infer from the literal's AST elements (`[$N]$T` binds N from the count, T from the element literals) when the parameter shape is an array/slice |

Eighth round (parapoly):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 27 | `pp_elem_sli({1.5, 2.5})` | an untyped float brace literal is not checkable without an expected type, so the whole candidate was rejected before inference could bind `$T` from the AST | keep a placeholder checked argument for untyped brace literals that fail to check; the call is re-checked after instantiation. The remaining failure is in that re-check (the literal is still treated as a set literal) |

Ninth/tenth rounds (tests/internal):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 28 | `g: any = 1` global | `.Any` globals had no initializer path (no backing storage for the boxed value, and the header bytes were not emitted) | back the value with an anonymous global, write the header address via a `.Pointer` init and the type id at offset 8, emit aggregate bytes for `.Any` globals |
| 29 | `s: string16 = "hi"` global | UTF-16 string globals were not routed through the aggregate initializer, so the string literal was not re-encoded | route `string_encoding == 1` string globals through `const_eval_aggregate_into`, which converts UTF-8 to UTF-16 and records the unit length |

Also fixed in the merge harness (`tools/mk_official_test.py`, commit `a455ef8`):
proper `#+build` boolean evaluation for linux/amd64, attribute-aware top-level
renaming, dropping `#+private` file tags, and `MERGE_NO_MAIN=1`.

## Round: range interval counters (2026-12-20)

`for v in u8(0)..=255` never terminated: the desugar drove the loop by the
element value, which wraps at the top of `u8`, so `v <= end` stayed true.

Root cause: the desugared loop condition was the value comparison alone and the
post statement incremented `v` in the element type. The oracle
(`lb_build_range_interval` in `llvm_backend_stmt.cpp`) keeps the value
condition but re-reads the upper bound on every condition check, advances an
`int` index next to the value, and adds a wrapping check after the body for
inclusive ranges.

Fix (`src/parser2/lower_stmt.odin`, `src/sema/sema.odin`):

- the low bound is read once into `__range_low_`; the upper bound is read into
  `__range_end_` before the loop and again in the loop's post statement, so the
  end expression is evaluated exactly once per condition check (the oracle
  re-evaluates it each time - `for v in 0..<end` with `end` changed in the body
  stops after one iteration, as under the oracle);
- the post statement advances the value and the index together
  (`__range_idx_`, or the loop's second name);
- inclusive ranges guard with `idx < int(end) - int(low) + 1`, so the value
  wrapping cannot loop forever while the end expression is still evaluated
  only once per check;
- sema's For-loop unification looks through the `&&` guard and accepts the
  `__range_low_` initializer, so `for i in 0..<size` with `size: uintptr` still
  unifies `i` to `uintptr` (the `core:fmt` `read_bits` pattern);
- the `#unroll` tail marker's remainder is converted to `int` (the range element
  can be narrow, e.g. `u8`).

Regressions in `tests/e2e.sh`: `range_untyped_index_coercion`,
`range_narrow_element_terminates`, `range_exclusive_and_empty`,
`range_i16_u16_extremes`, `range_bound_reread`, `range_unroll_tail_none`.

Second round (2026-12-20, both corners closed):

- the post statement's upper-bound re-read is conditional for inclusive
  ranges (`v < end ? end_expr : end`): the oracle exits right after the body of
  the last inclusive iteration without reading the bound again, so a
  side-effecting end expression runs exactly as often as under the oracle
  (`for v in 0..=g()` calls `g` 3 times for 0,1,2 - the exclusive case keeps the
  unconditional re-read because the oracle does read the failing check's
  bound: `for v in 0..<f()` calls `f` 4 times for 3 iterations);
- constant invalid intervals are rejected: both bounds constant and
  `low <op> end` false gives `invalid interval range` (recorded for the
  `__range_low_` temp as well as `__range_end_`, compared as i128 with the
  stored type's signedness so `u64` bounds above `max(i64)` stay valid). The
  oracle reports `Invalid interval range` for the same programs; runtime-valued
  empty ranges still run zero times. e2e:
  `range_invalid_interval_inclusive`, `range_invalid_interval_exclusive`.

Third round (2026-12-20, the last two divergences closed):

- `..` in a for range is rejected like the oracle's parser
  (`'..' for ranges are not allowed, did you mean '..<' or '..='?`); it used to
  be accepted as exclusive;
- two typed bounds of different types are rejected
  (`mismatched types in interval expression`): the desugar keeps the original
  bound expressions in a `__range_bounds_check` marker (the temps have lost
  their untyped form) and the checker compares them when both forms can only
  be typed - literals, identifiers and operator expressions still adopt the
  other side, so `0..<size` with `size: uintptr` stays valid. A named constant
  or call result mixed with a typed bound is still accepted (untyped-ness of
  checked constants is lost).

e2e: `range_ellipsis_operator`, `range_mixed_bound_types`.

## Round: #sparse enum array iteration (2026-12-20)

Iterating a `#sparse` array whose key enum has a non-zero or gapped minimum
(`Gappy :: enum {A = 2, B = 5, C = 6}`) panicked with `index out of bounds`, and
the panic hung the multithreaded test runner (the official
`tests/internal/test_unroll.odin` cases `unroll_full_arrays`,
`unroll_n_matches_plain_loop`, `unroll_n_unrolled_tail_matches_plain_loop`).

Root cause: the for-in desugar iterates the array's dense range with an integer
counter and synthesized `key := Key_Type(idx)` (no `+ min`) and
`value := arr[idx]`. The array index path subtracts the enum's minimum for
enum-keyed arrays, so `arr[idx]` addresses before the array, and the key values
were shifted down by the minimum.

Fix (`src/sema/sema.odin`): `enum_index_expr` synthesizes `Key_Type(idx + min)`
for both the index variable and the element access, so the dense counter is
converted exactly once. `#sparse[Gappy]int` now yields the same entries and keys
as the oracle (`.A, 3, 4, .B, .C`) and the three official tests terminate.

Remaining in those tests (pre-existing, exposed once the hang was gone):
`unroll_full_arrays` fails on `&p` pointer identity for `#soa` element
iteration (already wrong without `#unroll`), and `unroll_by_ref` fails to find
an element through a returned `&p` in an unrolled body. Neither involves
enum-keyed arrays.

## Round: parapoly re-audit (2026-12-23)

Re-ran the two official polymorphic-procedure suites against oracle `fbea30ba6`
with the merge method above, plus a 96-case differential probe set written for
this round (one small program per case, built and run by both compilers, output
and exit code compared). Probes are classified like the sweep: MATCH, DIFF
(both build, output differs), ODINC_DIVERGE (odinc rejects where the oracle
runs), ORACLE_FAIL (both reject), and "odinc accepts / oracle rejects" for the
lenient direction.

| suite | result |
| --- | --- |
| `tests/parapoly` | **PASS**: 1 file, 23 tests; merged harness builds and runs under odinc with the oracle's exact output (`PASSED 23`). |
| `tests/parapoly_concurrency` | **SKIP**: no `.odin` files to merge - it is `poly_stress.py`, a harness for the oracle's *multithreaded* checker (deadlocks, races, nondeterministic specialization sets). odinc's checker is single threaded. Its generated corpora were still built and run under both compilers: `struct` (300 recursive pairs, 200 churn procs), `spec` (120 specialization-constraint families) and `union` (20 pairs) all build and exit 0 under odinc and the oracle. |

Probe set: 96 cases. Final: **66 MATCH, 9 "odinc accepts / oracle rejects",
20 ORACLE_FAIL, 0 ODINC_DIVERGE, 0 DIFF of real code** (one DIFF, below,
turned out to be a general non-poly bug).

Fixed in this round (`8f65804d`):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | `f :: proc($s: string) -> int { when s == "a" { return 1 } else { return 2 } }` | `const_eval_expr`'s identifier case resolved int and type poly substitutions but had no string case, so `s` was "not a compile-time constant" in `when` (and `#assert`) although the oracle accepts it. | look up `string_subst` / `string_consts` like the int path (regression `poly_when_string_const`). |
| 2 | `p :: proc(p: $P/proc(..$A)) -> typeid { return A }` called with `proc(xs: ..int)` | `.Procedure` inference matched `..$A` against the checked parameter type, which for a variadic parameter is the slice `[]int`: `A` bound to `[]int` instead of `int`. Variadic-ness was also ignored, so `proc([]int)`/`proc(int)` matched `proc(..$A)` (the oracle rejects both). | require the template parameter's variadic flag to equal the target's variadic position, and infer `..$A` against `variadic_elem` (regression `poly_proc_constraint_variadic_elem`). |

"odinc accepts / oracle rejects" (documented, not changed - odinc is the more
lenient side and no valid program is rejected):

| probe | construct | note |
| --- | --- | --- |
| `p05` | `proc(a: #sparse[$E]$T)` with `#sparse[E]int` | oracle cannot infer through `#sparse`; odinc binds E. |
| `p07` | `[$N]$T` from `D :: distinct [3]int` | oracle reports `[0]$T`; odinc infers N=3, T=int. |
| `p16` | `g := f` for a procedure group | oracle: "Cannot determine type from overloaded procedure"; odinc resolves the group to one member at the assignment (concrete over generic), so `g(3.5)` then fails on the int member. |
| `p17` | passing a group to `$P/proc(int) -> string` | oracle rejects the group as a poly argument; odinc picks the matching member. |
| `q21` | map literal with no `#+feature dynamic-literals` | oracle gates dynamic literals behind the feature flag; odinc does not. |
| `q34` | two `using` fields exposing the same member name | oracle rejects the duplicate promoted name; odinc accepts. |
| `r10` | `offset_of(S(T), b)` | oracle emits a spurious int-overflow diagnostic; odinc returns the offset. |
| `r17` | `v[0]` on a `#simd` value | oracle asks for `simd.extract`; odinc indexes. |
| `r29` | `proc(s: bit_set[$T; $U])` | oracle infers only `T`; odinc infers `T` and `U`. |

ORACLE_FAIL probes (20) are cases both compilers reject, e.g. defaults on poly
parameters (`$N: int = 3`), nested proc constraints `$B/Bar($F/Foo($T))`,
`complex[$T]`/`quaternion[$T]` parameter inference, `#no_nil` on a poly pointer,
a nested procedure group, and explicit partial specialization. Error messages
differ but neither accepts.

Out of scope of polymorphism, found by probe `r06` and reproducible without it
- a real divergence, now FIXED (e2e `any_uninit_named_struct_field`): reading a
field of an *uninitialized* local of a named struct type as an `any` printed
`<nil>` the first time and `0` afterwards (the oracle prints `0`):

```odin
package main
import "core:fmt"
R :: struct { v: int }
main :: proc() {
	r: R
	fmt.println(r.v) // odinc: <nil>, oracle: 0
	fmt.println(r.v) // odinc: 0
}
```

The first read's implicit `any` conversion boxed a nil data pointer: the
direct backend's frame-address peephole kept its record for a `lea` that an
address fold had removed, so the next `lea` of the same slot was elided as
"already in the register" - which held the loaded value, not the address.
`peep_addr_fold` (and `peep_dead_before`) now drop the record together with
the instruction.

## Remaining divergences with minimized repros

### tests/internal (all verified against this odinc; the oracle accepts each)

```odin
// 1. type_of(value) in a nested procedure's signature (test_signature_scope.odin) - FIXED
//    (round 28: the value-dependent signature parts are resolved when the
//    enclosing body reaches the nested procedure's declaration)
package main
main :: proc() {
	n := 1
	next := proc(x: type_of(n)) -> (y: type_of(n)) { return x }
	_ = next
}

// 2. foreign procedures with multiple return values (test_simd_x86.odin, llvm.x86.rdtscp) - FIXED
package main
foreign { f :: proc() -> (u64, u32) --- }
main :: proc() { a, b := f(); _ = a; _ = b }

// 3. `any` global initializer (test_global_any.odin) - FIXED (round 9)
package main
g: any = 1
main :: proc() {}

// 4. string16 global initializer (test_string16.odin) - FIXED (round 10)
package main
s: string16 = "hi"
main :: proc() {}

// 5. union field broadcast in a global aggregate (test_union_compound_lit.odin) - FIXED (round 12)
package main
U :: union { [4]int, string }
S :: struct { u: U }
g := S{u = 1}
main :: proc() {}

// 6. union constant conversion as a global initializer (test_union_const.odin) - FIXED (round 12)
package main
U :: union { string, int }
G := U(int(3))
main :: proc() {}

// 7. #soa <-> array casts (test_soa_conversions.odin) - FIXED (round 11)
package main
P :: struct { x, y: f32 }
g := (#soa[2]P)([2]P{{1, 2}, {3, 4}})
main :: proc() {}

// 8. asm template whose body/spec names a constant depending on the template
//    itself (test_asm_deferred.odin) - FIXED (the checked const asm body now
//    resolves after the template's own signature)
package main
K :: size_of(f(0))
f :: asm(a: u64) -> (r: u64) [a -> r] { add r, K }
main :: proc() {}

// 9. #unroll with the extra `lane` loop variable (test_unroll.odin) - FIXED
package main
import "base:intrinsics"
main :: proc() {
	s := []int{1, 2, 3}
	#unroll(2) for _, i, lane in s { _ = i; _ = lane }
}
```

### Round 11 (language-conformance fixes)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 30 | `g := (#soa[2]P)([2]P{{1,2,3},{4,5,6}})` and `([2]P)(#soa[2]P{...})` | a `#soa[N]T` and `[N]T` share a size but not a layout, and neither the cast checker nor the constant evaluator handled the conversion | `soa_aos_compatible` recognises the pair; the checked cast desugars into an aggregate literal the existing emitters already transpose (`#soa[N]T{a[0], ...}` scatters, `[N]T{s[0], ...}` gathers), the constant path transposes the byte image (`transpose_soa_aos`), and a fixed `#soa` literal now has a constant byte image |
| 31 | same | the SOA column layout of a `#soa` type built before its element struct completed was empty (stale `Struct_Data.fields`) | `types.soa_data_current` rebuilds the columns lazily when the SOA struct is not complete; used by the constant paths |
| 32 | `p: proc(x: type_of(n)) -> type_of(arr)`, `q: proc(x: [len(arr)]int, y: [size_of(n)]type_of(n))`, `[2][len(arr)]int` | the scope-free type resolver only knew type names; array lengths and `type_of` operands naming values of the current scope were unresolvable | `scoped_type_expr_begin/end` evaluate the value-scope-dependent parts before resolution and record the results in `types.Table.scoped_expr_values` (cleared after), consulted by `resolve_type_expr`'s `Type_Of_Expr` case and `resolve_array_len`; hooked at local variable declarations, generic instantiation and (with the enclosing procedure's locals restored by `enclosing_scope_push`) the file-level signature pass |
| 33 | `bit_field [2]u16 { a: u8 | 5, b: u8 | 5 }` | the backing type had to be a single integer | an array of an integer is accepted as backing when its total size fits the 64-bit storage path (wider arrays keep the existing diagnostic) |

### Round 12 (tests/issues OUR_BUILD_FAIL triage)

Every `OUR_BUILD_FAIL` case was triaged against the oracle (the oracle builds
all of them by definition; all but `test_issue_7700` also run cleanly). Fixed
causes, each with an e2e regression:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 34 | `CONST_ARR : [4]S : S{MAGIC}`, nested `S` | the nested-name mangling rewrote a const's initializer but not its declared type (`[4]S` kept the plain `S`) | `rewrite_decl_exprs` rewrites `Const_Decl.type_expr` too |
| 35 | same | `resolve_const` never applied an aggregate declared type to the value (`S{MAGIC}` stayed a `S`) | `const_value_with_declared_type` evaluates the initializer into the declared layout; also used by the nested-override path |
| 36 | `[4]S : S{MAGIC}`, `[4]int : 1`, `[4][8]S : S{3}`, `[8]U : U(Item{..})` | a single value must fill every element of every level; only scalar immediate elements were broadcast | recursive element broadcast in `const_eval_aggregate_into` (`can_fill_array`, plus a speculative element evaluation for non-literal forms) |
| 37 | `Struct{...}` as a constant aggregate | the parser's `T{...}` form arrives as an `Array_Literal`; the struct case rejected it | re-evaluate it as the struct literal it is |
| 38 | `(double)(f32(1.5))` with `double` both a proc and (formerly) a builtin C alias | a parenthesized callee that fails to resolve as a type was never retried as a call; the bogus `double` alias made it a cast to f64 | retry as a call in `check_expr`'s `.Cast`; removed the C aliases Odin does not define (`double`) |
| 39 | `cast([2][2]int)a` | same-sized arrays transmuted instead of converting element-wise | `cast_checked_to` builds the element-wise conversion (stable operands) |
| 40 | `#load(f, []u32le)`, `#load(f, []B)`, `hinted: []u32 = #load(f)` | `#load` only accepted `[]byte` and defaulted to it without an expected type | any slice of a simple type (element-counted, aligned data) and the destination type is used when none is written |
| 41 | `offset_of(foo.value)` | only the two-argument type form existed | the one-argument selector form checks the base as an expression |
| 42 | `[E]int` with `$E: typeid` bound to an enum | array lengths did not consult type substitutions | `resolve_array_len` maps an enum substitution to its span |
| 43 | `foreign import lib "missing"` (unused) | a missing library failed the build even when no symbol needed it | the link reports it only on failure (e2e updated: unused import builds, used symbol is rejected) |
| 44 | `(matrix[4,4]f32)(1)`, `global := matrix[2,3]i32{...}` | no scalar-to-matrix cast and no matrix literal type inference | diagonal matrix coercion in casts; `infer_global_type` accepts matrix/SIMD literals |
| 45 | `@(disabled = true)` on a polymorphic proc | the attribute was dropped, so the body was checked on instantiation | `@(disabled)` is lowered, evaluated after enums, and the instantiated body is skipped (non-generic disabled procedures are still checked, like the reference); disabled procedures may not return values |

### Round 13 (continued OUR_BUILD_FAIL triage)

All 66 remaining cases were confirmed to build and run under the oracle except
`test_issue_7700` (the oracle fails it too). The remaining failures are mostly
singletons; the shared causes found and fixed this round:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 47 | `assigned: Target = TARGET_SIZE` with `Target :: union { []Item, [2]u32 }` | the union coercion never tried a variant the value implicitly coerces to (an integer scalar broadcast into an array variant) | pass 1 of the union conversion tries `coerce_expr` on the variant |
| 48 | `B_AS_A : A : B{...}` with `B :: struct { using u: A }` | constant struct initialization required the literal's type to be the target; a `using` field never reached | the constant struct case evaluates through a using field and copies the reached field (rebasing its runtime descriptors) |
| 49 | `L1_CONST : L1{c = 7, a = 1}` (promoted keys) | the constant keyed-literal path only matched direct fields | promoted keys fill a nested literal for their using field, like the checker |

Still open in this group: `test_issue_4137` also needs promoted fields of a
`using` ARRAY field in the checker (`Vec{x = 1}` with `using p: [3]f32`);
`test_issue_const_array_broadcast` reports a call at the wrong source position
(`U$file0` blamed while the callee is `take_target`); `test_issue_4578` checks
default arguments that reference `$T` after the substitutions are popped;
`test_issue_7708`/`7817` are polymorphic-record identity cases;
`test_issue_6302`/`7875_7471`/`8729` need matrix-against-array-of-matrix
broadcasting and matrix map keys; `#location` and `#load_directory` are not
implemented at all.

### Round 14 (using-array promotion and constant struct coercion)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 50 | `Vec :: struct { using p: [3]f32 }`, `v.x` / `Vec{x = 1}` | `using` promotion only recursed into struct fields; the reference also promotes array elements (x/y/z/w and r/g/b/a for arrays of up to 4) | `using_array_index` + array support in `find_promoted_field`, in the checker's keyed literal path and in the constant keyed path |
| 51 | `VEC :: Vec{y = 2, w = 4}` | the constant struct-literal path wrote untyped field bits without coercing them to the field type (`w: f32` became the raw integer 4) | the constant struct case evaluates through `const_eval_aggregate_into` (field coercion, promoted keys, broadcast) and keeps the old byte path only for values needing runtime descriptors |
| 52 | same | keyed detection only looked at `arg_names`; designators may arrive as Ident key expressions | `literal_key_at` reads both forms |

`test_issue_4137` now builds (5 of its 6 test procs pass); the remaining runtime
failure is a promoted bit_field member reached through `using`
(`test_6966_promoted_bit_field_member`).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 53 | `typed_conversion :: proc($T: typeid, x: T = T(3), y: T = cast(T)4)` | default argument expressions are checked at the call site, after the instantiation's substitutions were popped, so `T` was unresolvable | the checked procedure keeps its type substitutions (`poly_names`/`poly_bounds`) and `check_default_arg` re-pushes them while a default is checked |

`test_issue_4578` still fails on a default that is a procedure literal naming
`$T` (the hoisted literal's body is checked outside that window).

### Round 15 (bit_field members)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 54 | `BF :: bit_field u32 { x: u32 | 16, y: u32 | 16 }`, `C :: BF{x = 5}` read back `C.y == 5` | bit_field members share one storage offset; constant writes wrote the whole value at that offset without masking/shifting, and constant reads (the field path and `decode_const_value_expr`) read the storage as the member's type | constant writes merge the masked, shifted member into the storage word (`const_eval_bit_field_into`); constant reads extract offset/width (sign-extended, bool from a non-zero payload), also for members promoted through `using` |

`test_issue_4137` now passes completely (all 6 test procs).

### Round 16 (file-private call bases, matrix-array broadcasting)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 55 | `U :: union { int }` and `take :: proc(...)` both `@(private="file")`, then `U(5)` | the `call_has_dollar` callee fallback looked a procedure up by `call_base_name(name)`, which is the LAST `$` segment - for a file-private name that is the artifact `file0`, so an unrelated procedure registered under the same artifact matched (the call silently became `take(5)`, and a parameter-count mismatch surfaced at the union call's position) | `declared_base_name` (first segment after the package prefix) must match before accepting the base-index hit |
| 56 | `[2]matrix + matrix`, `b - a`, `a * b`, `b * a`, `a * a`, `a *= b`, nested `[2][2]matrix * matrix` | matrix binary checking only combined matrix-with-matrix or matrix-with-scalar at the top level | `mat_broadcast_op` recursively builds the element-wise operation (an array literal of per-element matrix binaries); compound assignment of an array of matrices desugars to that binary then assigns |

Both directories now pass (`test_issue_const_array_broadcast`, `test_issue_6302`).

### Round 17 (#location in constant contexts)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 57 | `main_symbol := #location(main)` as a global (`test_issue_7564`) | `#location` already lowered to the `Caller_Location` checked node (expression contexts worked), but the constant/global paths had no case for it: `infer_global_type` could not type it and the aggregate constant initializer could not produce the two string fields | `infer_global_type` maps it to `Source_Code_Location`; the aggregate constant initializer writes `file_path`/`procedure` as runtime string init descriptors plus the line/column bytes |

### Round 18 (#load_directory)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 58 | `D := #load_directory("data")` (`test_paths_load_directory_subdirs`, `test_issue_8177`) | the directive was not lowered at all | the parser lowers it to a `Load` expression with `load_dir`; the global slice initializer reads the directory (regular files only, sorted by name, hidden files included), emits a backing blob global plus a backing `[N]File_Info` array whose `name`/`data` fields are string and slice init descriptors, and points the `[]File_Info` global at it. `File_Info` is found by shape, or created when `base:runtime` is not imported |

`test_paths_load_directory_subdirs` passes.

### Round 19 (#load element counts in globals)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 59 | `global_u16s := #load("data/a.txt", []u16)` (`test_issue_8177`) | the checked expression counted elements (`len/4`), but the global slice initializer for `#load` used the byte count as the element count and sized the backing array by it | the backing array and the slice length are `bytes / element size` |

`test_issue_8177` now passes completely (the "startup panic" was a failing
`expect` on the wrong slice length).

### Round 20 (map keys with aggregate types)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 60 | `m[{matrix[2,2]f32{...}, matrix[2,2]f32{...}}] = 3` (`test_issue_7875_7471`) | a map index's key expression was checked without the key type as the expected type, so an untyped brace literal resolved to a default bit_set ("set elements must be enum or integer values, got matrix") | the map key type is the expected type while the index expression is checked |
| 61 | `k in rules` with `k: matrix` (`test_issue_8729`) | the matrix binary block intercepted `in`/`not_in` and rejected them as matrix operators | map membership is left to the general map handling |

`test_issue_8729` passes; `test_issue_7875_7471` now builds and 5 of its 6 test
procs pass (the remaining one is SIMD float key hashing of signed zero).

### Round 22 (float map keys)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 62 | `m: map[f64]int`; `m[0.0] = 1` then `m[-0.0]` (`test_issue_7875_7471`'s last proc, SIMD variants too) | the generated type-info hasher and equaler hashed/compared raw float bytes, so `-0.0` and `+0.0` (which compare equal) landed in different buckets and compared unequal | the float hasher normalizes `-0.0` to `+0.0` (`x + 0.0`) before hashing; the float equaler compares payloads with `-0.0` treated as `0.0`. SIMD and array keys of floats recurse through the element hasher/equaler (matrix keys keep the byte path), and floats are no longer "raw key safe" |

`test_issue_7875_7471` now passes completely.

### Round 23 (poly defaults, continued)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 63 | `literal_default :: proc($T: typeid, p := proc(x: T) -> T { return x + x })` (`test_issue_4578`) | procedure literals inside a signature are lowered before that signature's polymorphic names enter `poly_scope`, so they were checked eagerly with `$T` unresolved; and integer substitutions were popped when a default argument was checked | nested procedures lowered in a signature inherit the procedure's poly names as enclosing ones (so they are checked per instantiation), and default-argument checking re-pushes the instantiation's integer substitutions as well as its type substitutions |

`test_issue_4578` is reduced to one remaining case (an explicit procedure argument for a
parameter whose type is inferred from its default).

### Round 25 (poly inference from defaults)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 64 | `literal_default :: proc($T: typeid, p := proc(x: T) -> T { return x + x }) -> T` called with an explicit procedure argument | during call inference the default value of a parameter without a type expression was checked speculatively while the bounds already inferred from the other arguments were not pushed, so the argument was scored against a half-resolved procedure type and rejected | push the candidate's bound type substitutions around that speculative check |

`test_issue_4578` now passes completely.

### Round 26 (poly procedure values in overload-group scoring)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 65 | `foo_group(1, f_poly)` with `foo_group :: proc { foo_concrete, foo_impossible }`, `foo_concrete :: proc(x: int, g: proc(int) -> int)` and `f_poly :: proc(x: $T) -> T` (`test_issue_6753`) | overload scoring checked each argument once without a candidate's expected type, so the polymorphic procedure argument was materialized as an unspecialized placeholder whose signature could never match the candidate's `proc(int) -> int` parameter and every member was rejected | during scoring, a `.Proc_Value` argument whose AST is a generic procedure name is re-checked with the candidate's procedure parameter type as the expected type; the existing proc-value path then adapts it and infers the remaining poly bounds. The score falls back to the original when the re-check fails, so bad calls keep their existing diagnostics |

`test_issue_6753` now passes completely (all 6 tests, including the `bar_group`
default-poly-proc cases). e2e regressions: `poly_proc_value_arg_group`,
`poly_proc_value_arg_direct`.

### Round 27 (polymorphic-record identity)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 66 | `M :: struct($R, $C: int, $T: typeid)`; group of `m11 :: proc(m: M(1, 1, $T))` and `m33 :: proc(m: M(3, 3, $T))`; `m_group(b)` with `b: M(3, 3, f64)` (`test_issue_7708`) | matching a polymorphic-record constraint against an instance ignored the instance's constant (int/string/enum) parameters, so `M(1, 1, $T)` accepted `M(3, 3, f64)` and the group locked onto its first member | `infer_poly_from_type` compares a concrete constraint argument with the instance's recorded int/string bound (enum members resolve through the parameter's declared enum type) |
| 67 | `U :: union($N: int, $T: typeid) { [N]T }`; `U(1, int)` (`test_issue_7708`) | generic union instantiation only accepted type arguments, so a constant parameter failed with `unsupported type argument` | `instantiate_generic_union` evaluates constant arguments like the struct path: int bounds enter the identity key and mangled name and are pushed as substitutions while the variants resolve |
| 68 | `unwrap :: proc(m: Maybe(Box($T)))`; `unwrap(Maybe(Box(int))(Box(int){42}))` (`test_issue_7817`) | (a) inference had no case matching an instantiated generic union against its constraint; (b) a generic instantiation whose type argument is itself a call (`Maybe(Box(int))`) could not be used as a conversion callee | (a) `infer_poly_from_type` matches `generic_union_insts` by name and id and infers each parameter from the instance's bounds; (b) the recursive `type_expr_from_expr` builds the `Type_Expr` for nested instantiation arguments |

`test_issue_7708` and `test_issue_7817` now pass completely. e2e regressions:
`poly_record_const_identity_group`, `generic_union_const_param`,
`poly_union_of_poly_record`.

### Round 28 (nested-signature type_of body locals)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 69 | `main :: proc() { n := 1; next := proc(x: type_of(n)) -> (y: type_of(n)) { return x } }` (`test_signature_scope.odin`) | hoisted nested procedures are checked from the flat procedure list, so their signatures are resolved before the enclosing body exists; the scoped-value mechanism that resolves `type_of(v)`/`[len(v)]T` had nothing to find for the enclosing body's locals | a nested procedure's signature parts that name a value of the enclosing body are deferred: the flat pass records them and resolves them (with the live scope) when the enclosing body reaches the nested procedure's declaration. A local declared after the declaration is still out of scope, matching the oracle |

`test_signature_scope.odin`'s five nested-signature errors are gone; the merged
internal suite now proceeds past the signature stage. e2e regressions:
`nested_sig_type_of_enclosing_local`, `nested_sig_type_of_proc_literal_arg`,
`nested_sig_type_of_later_local`.

### Round 29 (ABI conformance)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 70 | `S :: struct($T: typeid) { x: T }` with `S(#simd[2]f32)` and `S(#simd[4]f32)` (`test_abi_conformance`) | every SIMD type was named `#simd` (and every matrix `matrix`), and generic instantiation identity is name-based (`find_named_exact`), so the first SIMD/matrix instantiation of a generic type was reused for all other SIMD/matrix bounds | SIMD and matrix type names are unique and official-style: `#simd[2]f32`, `matrix[2, 2]f32` |
| 71 | runtime `Type_Info` of a `bit_field` (`test_abi_conformance`) | the type-info emitter classified a bit_field as a plain struct, so the runtime saw field byte offsets instead of bit sizes and bit offsets | emit `Type_Info_Bit_Field` with its backing type and per-member bit sizes/offsets |
| 72 | `PK :: struct #packed { a: u8, b: f64 }` passed and returned by value (`test_abi_conformance`) | SysV eightbyte classification marked only the eightbyte containing a field's start, so the second eightbyte of an f64 at offset 1 stayed NO_CLASS and its bytes were dropped in registers | mark every eightbyte a field spans |
| 73 | `f :: proc(x: u8, a: any, y: f64, b: any, z: i32) -> (any, u8)` with the second `any` stack passed (`test_abi_conformance`) | the prologue's stack-parameter copy handled every 16-byte type except `any`, copying only its data word (the typeid was stale stack memory) | include `.Any` in the 16-byte stack copy |

`test_abi_conformance` now builds and passes all 4 tests (was 608 compile
errors); the merged internal suite's error count fell from 1100 to 492. e2e
regressions: `generic_inst_simd_matrix_identity`, `bit_field_type_info`,
`packed_struct_abi`, `stack_passed_any_param`.

### Round 30 (#soa pointer nil)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 74 | `find :: proc(s: ^#soa[]Pair, key: int) -> #soa^#soa[]Pair { ... return nil }` and `if p != nil` (`test_unroll.odin`) | `#soa` pointers were missing from the nil-coercion and nil-comparison kind lists, and the backend's nil-header comparison fell through to a path that compares the address of the nil header instead of the pointer's base word | accept `.Soa_Pointer` where nil is coerced or compared, and compare a `#soa` pointer with nil by its base pointer (the index word is irrelevant, like the official compiler) |

e2e regression: `soa_pointer_nil_compare`.

### Round 31 (merged internal suite, multi-cluster)

The merged `tests/internal` program started this round at 456 check errors
and is at 190 after the fixes below (each cluster minimized against the
oracle, which accepts every repro).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 75 | local `proc_int :: proc(...)`; `group :: proc{proc_int}`; `group(1)` | a proc group declared in a body is hoisted to file scope, but its member names were the source names while the nested procedures are hoisted as `__odinc_nested_N_name`; groups from different bodies also merged by name | map members through the hoisted names and rename every nested group through the nested-mangling pass (`group$nestedN`), rewriting body references |
| 76 | `W :: quaternion(w=0, x=0, y=0, z=0)`, `C :: complex(1, 2)`, `R :: real(2+3i)` | the constant evaluator had no case for the builtin constructors (declared with a `---` body) or component builtins | evaluate the component arguments into a complex/quaternion constant; `real` of an integer is its value, not its float component |
| 77 | `if W == 0` with a quaternion | equality did not convert a scalar constant to the complex/quaternion type of the other operand | coerce the scalar operand for `==`/`!=` |
| 78 | `intrinsics.simd_approx_recip(_sqrt)(v)`, `simd_pairwise_add/sub(a, b)` | not implemented | approximate reciprocals lower to the exact per-lane `1/x`/`1/sqrt(x)` (within the documented tolerance); pairwise add/sub shuffles adjacent lanes of both vectors; new checked kinds `Simd_Approx_Recip(_Sqrt)`/`Simd_Pairwise` in the x64 direct emitter |
| 79 | `intrinsics.c_va_arg(&list, f32)` after the builtin stub exists | package flattening rewrites the call to `__builtin$c_va_arg`, so `callee_index >= 0` and the intrinsic path was skipped, then arity failed | treat the builtin stub itself as the intrinsic |
| 80 | `X : string16 : "..."`, `S :: string16("a😀é")`, `A :: Latin[0:2]`, `len(A)` | the global-const pass and the const-evaluator's nested-override path evaluated initializers without their declared type (a string16 constant was a plain `string`); constant materialization only accepted exactly `string`/`cstring`; constant string slicing and `len` were byte-based | apply the declared type in both passes, materialize any string kind (UTF-8 bytes converted to UTF-16 for `string16`), slice/len by UTF-16 code units |
| 81 | `[1]typeid{Box(int)}` with `@(private="file") Box` and another file-private struct | the conversion-target fallback used the last `$` segment (`file0`) as the type base and `find_by_suffix` returned the first file-private struct | use `declared_base_name` for the suffix fallbacks |
| 82 | `Inner :: union { int, f32 }`, `X :: Inner(1)` | a conversion of a constant to a union target was not constant-evaluated | build the aggregate byte image through `const_eval_aggregate_into` |
| 83 | `intrinsics.type_integer_to_signed(u32)` (and every endian variant) | the intrinsic was only recognized under an old spelling (`type_unsigned_to_integer`), `u32` mapped to `u32` instead of `i32`, and endian variants lost their endianness | recognize the official name, fix the mapping, preserve the operand endianness (`i16le` -> `u16le`) |
| 84 | `len([3.0]u8{})`, `size_of([3.0]u32)` | an integral float array count was rejected | accept float constants with an integral value as array lengths (also when the length-constant map is not ready yet) |
| 85 | `intrinsics.type_field_bit_size/offset(BF, "a")`, `jmag(3)`, `imag(3)` | the type-field bit intrinsics were not implemented and the component builtins rejected plain numeric constants | return the bit width/offset of the field; an untyped numeric constant answers `real` = value, `imag`/`jmag`/`kmag` = 0 |
| 86 | `second({1, 2})` with `second :: proc(p: Pair($T)) -> T`, `Pair :: struct($T: typeid) {a, b: T}` | brace-literal inference had cases for array/slice parameter shapes but not for polymorphic records | bind the record template's poly parameters from the literal's fields against the template's field types (positional or keyed) |

e2e regressions: `nested_proc_group_call`, `complex_quaternion_constants`,
`simd_recip_and_pairwise`, `string16_constant_ops`,
`file_private_generic_typeid`, `union_conversion_constant`,
`integer_type_procs`, `array_count_integral_float`, `bit_field_type_procs`,
`poly_record_literal_field_inference`.

### Round 32 (#soa family)

The merged `tests/internal` program was at 190 check errors at the start of
this round and is at 132 after it.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 87 | `a, b: #soa[4]Q`; `a == b`, also as a map key and with `#soa[3][2]f32` | equality for fixed `#soa[N]T` was not handled | gather both operands into their AoS image (`[N]T{operand[0], ...}`, the same desugar the casts use) and compare those, so the padding between columns is not compared; the map key works through the existing type-info hasher |
| 88 | `offset_of(#soa[1024]I, b)`, `size_of(#soa[1024]I)` | `offset_of` only accepted structs, and the inline-column layout lacked the reference's page staggering (a column starting within 128 bytes of an earlier one, modulo 4 KiB, moves to a 128-byte boundary that does not) | accept `#soa` in `offset_of` (column offsets from the SOA layout) and port `soa_stagger_column` into `soa_rebuild_fields` |
| 89 | `m := #soa[]P{{1, 2}, {3, 4}}`, `#soa[]P{1023 = {...}}` | an `#soa[]T` literal was treated as a slice with zero declared length and rejected | build the fixed SOA backing array from the literal and slice it (`#soa[N]P{...}[:]`), for sparse designators too |
| 90 | `ELEM :: FIXED[1]` with `FIXED :: #soa[3]P{...}` | constant indexing had no `#soa` case | gather the element out of every column of the stored image |
| 91 | `SLICE :: #soa[]P{...}` used in a proc | a `#soa` slice constant has no scalar materialization; it was reported as valueless | re-check the declaration expression at the use site (like slice constants) |
| 92 | `C :: [dynamic; 1]U{0 = U(1)}` | a fixed-capacity dynamic literal is not a plain byte image, so the constant failed to resolve | keep the declaration resolved with its type and re-check the literal at the use site |
| 93 | `#simd[4]int{two(), 5, 6}` with `two :: proc() -> (int, int)`, `matrix[2,2]f32{three(), 4}` | array-literal elements were counted one per call; a call returning several values expands into several elements | count the expanded arity and emit one `Multi_Result` extraction per element (matrix slot permutation included); `#simd` literals also accept fewer elements than lanes |
| 94 | `a := #simd[?]i32{1, 2, 3, 4}` | `#simd[?]` was resolved as a plain `[?]` array | infer the lane count into `#simd[N]T` |
| 95 | `intrinsics.stack_pointer()`, `frame_address(1)`, `return_address(1)`, `address_of_return_address()` | the four builtins were not implemented at all | builtin stubs with the level folded at check time; the x64 direct emitter reads `rsp`, walks the `rbp` chain and reads the return-address slot |
| 96 | `group(&{1, 2})` with `proc_s :: proc(p: ^S) -> int` in a proc group | the scoring re-check with a candidate parameter type only covered bare brace literals, not `&{...}` | treat address-of-brace literals like brace literals in the scoring re-check (and restore the inner literal afterwards) |
| 97 | `CONST_ARRAY :: [2]typeid{Box(int), Pair(int, f32)}` | a generic type instantiation in a constant value position had no constant evaluator case | resolve the call as a type expression and return its typeid |
| 98 | hole designators after a multi-value expansion change (`#soa[4]V{3 = {...}}`, `#soa[]P{1023 = {...}}`) | the multi-value element cursor only advanced for non-nil elements, shifting every element after a hole | keep the source index for the ordinary path and advance the cursor only for expanded values |

e2e regressions: `soa_fixed_equality`, `soa_layout_stagger`,
`soa_slice_literal`, `soa_const_index`, `multi_value_in_literal`,
`simd_inferred_length`, `stack_address_builtins`,
`proc_group_address_of_literal`.

Remaining in the merged program: `soa_unzip` (not implemented), promoted
column access through `using` (`h.x` on a `using ps: #soa[]P`),
`#soa_split` column literals, multi-value expansion inside SIMD/matrix
literals, `#simd[?]T` inferred lengths, some proc-group inference cases,
`make_array` in signature scope, unroll tail argument types, and a handful of
single-file cases (`#branch_location`, `intrinsics.stack_pointer`,
`type_of` on a non-type, `#soa` transmute, asm target features).

### Round 33 (merged internal suite, poly inference and nested signatures)

The merged `tests/internal` program was at 132 check errors at the start of
this round and is at 84 after it (106 after the selector work, 90 after the
`#soa`/unzip work, 84 after the nested-signature fixes).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 99 | `a: [3]E = .B`, `b: [2][2]E = .C` | an implicit selector expected in an aggregate type was only resolved against the aggregate itself, never its element enum | broadcast recursively into array/simd/matrix elements |
| 100 | `second :: proc(a: $T, b: T) -> T`; `second(.A, e)`, `second(1, x)` with `x: f32` | an untyped selector/literal argument decided a poly parameter before a later argument with a concrete type, and a selector with no expected type had no hint at all | a later concrete argument wins over an earlier untyped literal or brace literal, and a selector takes the enum type of a sibling argument that has the member |
| 101 | nested `make_array :: proc(x: $T, y: type_of(n)) -> (res: [size_of(n)]T)` with `n: i32` in an enclosing block | inference resolved every parameter type, including scope-dependent concrete ones, against a checker whose live scope is not pushed during the trial; the leaked `type_of` error rejected the call | skip speculative resolution of scope-dependent parameter types that use no poly name; they are resolved when the template is instantiated |
| 102 | file-level `make_array($N, v)` plus a nested `make_array(x: $T, ...)` declared earlier in the caller | nested template names are mangled (`__odinc_nested_N_name`) and the call name had already been rewritten to the file-level template, so the lexically shadowing declaration was never a candidate | prepend the nearest preceding nested template of the current procedure whose declared name matches the call |

e2e regressions: `implicit_selector_inference`,
`signature_scope_polymorphic`, `nested_template_shadowing`.

### Round 34 (file-scope `when` branch constants)

The merged `tests/internal` program was at 83 check errors at the start of
this round and is at 82 after it.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 103 | `C :: 1`; `when C == 0 { FIRST :: 1 } else { SECOND :: 2 }` | the parser's `when` evaluator classed the comparison as parse-time safe but had no key for the constant operand, so it assumed the condition true: the first branch always won at parse time, the `else` branch's declarations were never lowered, and a false branch's constants stayed visible | `when_operand_key` resolves an already-folded integer constant to its value, so the comparison is numeric and the right branch is selected |

e2e regressions: `when_else_branch_const`, `when_false_branch_const`.

### Round 35 (merged internal suite, inference/scoring/#soa columns)

The merged `tests/internal` program was at 82 check errors at the start of
this round and is at 14 after it (measured with `ODINC_NO_CACHE=1`; 9 of the
remaining 14 are the skipped clusters below).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 104 | `max(.A, e, .C)`, `clamp(.C, .A, e)` with `e: E` | the sibling-enum hint from round 33 was only applied in the template trial, not in the min/max/clamp builtin branch | apply the hint in both (shared `selector_sibling_enum_hint`/`check_expr_sel_hint`) |
| 105 | `group :: proc{p0, p1}` declared before `p0`/`p1` in a body | group members were mapped to hoisted names only if already declared; the mangling pass also rewrote every batch proc's signature for every marker regardless of scope, so sibling-block types rewrote each other's procs | rewrite the batch's group members through the body's aliases (scoped by the group marker), and scope per-marker proc rewrites to procs declared in the marker's scope |
| 106 | `group(1)` exact vs `proc(x: int, r: ..int)`; `group()` with defaults; `group(v: f32)` vs a defaulted sibling | overload scores tied: synthesized defaults and empty variadic tails counted as evidence for a candidate | synthesized defaults/empty variadics are a tie-break key (the reference discounts them); int literals prefer integer parameters over float ones; nil matches map/dynamic parameters; scalar literals match matrix parameters |
| 107 | `x: []u8 = {0=1, 2=3}`, `[dynamic]u8 = {2=9}` | keyed brace literals only accepted array/simd/soa expected types | build the keyed array and wrap it as a slice/dynamic literal like the positional path |
| 108 | `first(1, y)` with `y: f32`, `first :: proc(args: ..$E) -> E` | the untyped first variadic argument bound `E` to its default type before the typed later argument was considered | a later typed argument of the same parameter decides the poly parameter over an earlier untyped literal |
| 109 | `x86._mm_prefetch(&data, x86._MM_HINT_T0)` | imported constants check as const globals, which int-bound binding did not read | read const-global int/bool values when binding `$` int/bool parameters |
| 110 | nested `f_poly :: proc(x: $T) -> T` passed to a concrete proc parameter or group member | generic proc values referenced through alias locals never adapted to the expected procedure type (top-level references did) | adapt through the alias local by re-checking the hoisted template name; group scoring accepts `.Local` checked arguments for this |
| 111 | `quaternion256(2+3i+0j+0k) == 2+3i`, `+ (2+3i)` | equality/arithmetic rejected mixed complex/quaternion operands | untyped complex literals promote to the quaternion/complex operand (typed values still rejected, matching the reference); cross-kind conversion in `coerce_expr` is gated to literal operands |
| 112 | `CS :: U("s")`, `Av: A: Bv` chained union constants | string payloads need runtime descriptors a `Const_Value` cannot hold, so conversion failed with a numeric-argument diagnostic; zero-size struct variants and already-typed union values failed aggregate-into | union aggregate results are accepted (materialization re-checks the decl when bytes contain pointers); zero-size struct consts satisfy the aggregate pre-check; already-typed union values copy through it. Re-checks now run under the declared type and coerce back to it |
| 113 | `h.x` on `Holder{using ps: #soa[]P}`, `using s: #soa[]P` parameters, `sum(d.y)` for `#soa[dynamic]P` | promoted #soa columns were not resolved through using fields/params, and a column's `[ ^ ]` type did not convert to a slice | extend the soa-pointer chain and ident promotion to #soa fields (columns and split views); a marked conversion builds the slice header from the column pointer and SOA length; range loops over promoted columns detect the soa column from the checked probe |
| 114 | `intrinsics.type_soa_field_sizes(#soa[]Split_Particle)^` | field sizes/counts ignored `#soa_split` expansion | count and report the flattened SOA leaves |
| 115 | `len([Halved]u8{})` with `Halved :: 6.0/2.0`; grouped asm params `asm(a, b: #simd[4]f32)` | array-length evaluation had no float-literal case and never registered float constants; the asm parser typed all but the last grouped parameter as uintptr | integral float literals/constants are valid array lengths; only genuinely untyped asm parameters default to uintptr (the asm encoder also gains a VEX encoding for `vaddps`-style forms) |
| 116 | `abs(i32(-2147483647))` in `when` conditions and constants | const evaluation had no `abs` case | fold `abs` in const evaluation (signed wrap, float sign clear, complex/quaternion magnitudes) |
| 117 | `make(type_of(entries), ...)` in generic bodies (`slice.map_entries`) | `make` resolved its type argument without the live scope, so `type_of(local)` failed | resolve under `scoped_type_expr_begin/end` |
| 118 | `{1, 2} * s` with `u: V2 = ...` | a scalar sibling's type overrode the declared result type as the brace hint | brace-literal hints from scalar siblings are skipped in favour of the outer expected type (selector hints unchanged) |
| 119 | `type_is_simd_vector(type_of(a))`, `type_is_array(type_of(c))` | `type_is_*` resolution could not see locals through `type_of(...)` | fall back to checking the `type_of` operand as a value, like `typeid_of` |

e2e regressions: `min_max_clamp_selector_hint`,
`nested_proc_group_forward_members`, `proc_group_scoring_tiebreaks`,
`proc_group_untyped_int_family`, `keyed_slice_dynamic_literals`,
`poly_variadic_first_typed`, `nested_generic_proc_value`,
`imported_const_int_poly_param`, `quaternion_complex_literal_promotion`,
`union_string_and_chained_constants`, `addr_brace_literal_inference`,
`soa_using_columns_and_split_sizes`.

### Round 36 (merged-context name registration)

The merged `tests/internal` program was at 14 check errors at the start of
this round and is at 9 after it, all of them the skipped clusters
(`#unroll` tail, range-loop selectors, `#branch_location`).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 120 | nested asm `fill`/`big`/`bump` shadow same-named `@(private="file")` top-level procs; calls resolved to the top-level proc (2 params) | package flattening rewrites the callee to `fill$file0` while the alias local stays plain `fill`, so scope and alias lookups missed | the proc-alias lookup also tries the declared base name (gated by the alias record, so unrelated locals are unaffected); the asm emitter also carries a prefix standing alone on its own line (`rep`/`lock`) to the next instruction |
| 121 | `Id(bone_1) in m` with nested `Id :: union{BoneId, VertexId}` | conversion resolution fell through the exact nested name to the `conv_base` fallback, which suffix-matched an unrelated imported `Id` (a distinct uint) | resolve a `$nested`-mangled conversion target exactly before the base-name fallbacks |
| 122 | `transmute(Bsa_Arr)[4]u64{...}` and `card()` on array-backed bit_sets | `type_bit_set_underlying_type` computed the backing from size alone (u64 for 32-byte sets), so `card` took the scalar branch and its transmute size-mismatched | return the declared backing type (`key_elem`) when present, in both the checker and const-eval handlers |
| 123 | `~s` on a 256-bit array-backed bit_set segfaulted | complement fell into the scalar path, NOT-ing the value's address | wide sets copy to a temp and complement per lane, masked to named elements (enum members or the contiguous range); small sets use the same named-element mask instead of the span mask |

e2e regressions: `shadowed_nested_asm_templates`,
`nested_union_conversion_identity`, `wide_bit_set_transmute_complement`.

Remaining runtime gaps in this area (not check errors): `card()` on
array-backed bit_sets reads garbage through the generic instantiation's
transmute-via-type-const path, and wide bit_set equality/binary ops
compare incorrectly past 16 bytes.

### Round 37 (wide bit_set runtime)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 124 | `card(s)` garbage, `s` a 256-bit array-backed bit_set passed by value (direct transmute in caller correct) | >16-byte bit_sets were classified as single-register scalars: staging/caller/callee copied one word, returns never wrote the sret buffer, so lanes past the first were uninitialized | classify >16-byte bit_sets as MEMORY (stack params, sret returns); copy whole values in staging, caller placement and callee spill; wide returns copy through the sret buffer in both return paths |
| 125 | `a | b`, `a &~ b`, `a == b`, `a <= b` on 256-bit bit_sets garbage/segfault | binary ops only had a 128-bit (16-byte) path; wider sets fell into the scalar path | per-lane wide binary emission (arithmetic, equality, subset ordering) over temp copies |

e2e regression: `wide_bit_set_ops_and_card`. The remaining `card()` and
wide-op results now match the oracle; wide bit_set complement (round 36)
also verified against the oracle including gap-element masking.

### Round 38 (asm template XMM/AVX operands)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 126 | asm templates over `f32`/`f64`/`#simd[...]` operands SIGILL at runtime (check passes): `movss r, [p]:f32`, `movaps`/`addps`/`pxor` on vectors, `vaddps` on `#simd[8]f32` | float/simd operands were allocated GPRs and loaded/stored as words, and most SSE mnemonics were missing from the asm dispatcher (only `xorps`/`xorpd`, reg-reg `mov` and one VEX case existed), so the rest emitted `ud2`; `%ymm` names and explicit `%xmm` pins were unhandled | xmm marshaling in `asm_emit_procedure` (separate XMM allocation, `%xmm`/`%ymm` pins, tied pairs share a register, slot load/store by size); generic legacy-SSE and VEX emitters in `asm_dispatch_simd` covering scalar/packed moves and arithmetic, logic, conversions, `pinsrb`/`pextrb` family, `movmsk*`, shuffles, VEX 2- and 3-operand forms, and basic x87 memory/stack forms |
| 127 | official `test_asm_att_spelling` gaps: `crc32` UD2, unsuffixed `stos`/`lods` unhandled, `pushf` delta 8 instead of 2 | `crc32` had no asm case; string ops required suffixes; `pushf`/`popf` encoded the 64-bit form instead of the 16-bit default | `crc32` case (F2 0F38 F0/F1), unsuffixed string-op aliases, `pushf`/`popf` = `66 9C`/`66 9D` (`pushfq`/`popfq` unchanged) |

e2e regressions: `asm_simd_template_sse_vex`, `asm_x87_template_memory`.
Official amd64 asm test files run individually under `odinc test`: 24/24
tests pass across 12 files (`test_asm_att_spelling` 5, `test_asm_operands`,
`test_asm_target_features`, `test_asm_call`, `test_asm_extend`,
`test_asm_imm64`, `test_asm_label` 2, `test_asm_opmask`,
`test_asm_param_reads` 2, `test_asm_reg_width`, `test_asm_shift_cl` 4,
`test_asm_stack_pointer_reads` 4). `test_asm_call_targets`,
`test_asm_mem_disp` and `test_asm_deferred` still fail; each reproduces
identically with the pre-round-38 main binary (indirect/package call
targets, negative-index memory operands, lazy-template result inference),
so they are pre-existing and untouched.

### Round 39 (asm call targets, negated index, poly diagnostics)

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 128 | `call add_c` where `add_c` is `@(private="file")`, `call libc.strlen`, `call %r11` / `call [f]:u64` / `call f` (`test_asm_call_targets`) | asm body text names procedures by their declared names, but the registry keys file-private and imported ones by mangled names (`add_c$file0`), so the call target was never registered and the reach walk pruned the callee; a foreign target got an internal call fixup although no body is emitted in this module, leaving a zero disp32 (SIGILL) | match a call target by declared base name when the exact name misses (`find_proc_by_declared_base`, unambiguous only), mark every same-base procedure reachable from asm bodies (`Ast_Reach.base_heads`), and emit a `PLT32` symbol relocation for foreign targets exactly like an ordinary foreign call |
| 129 | `mov r, [p - n + 24]` (`test_asm_mem_disp`; a `$n` constant folds into the displacement, a runtime index does not) | the memory-operand parser rejected every negative register term, and x86 SIB has no subtract form | record the negated index and rewrite it at line emission: copy it to an unused scratch GP, `not` it, and add the scale to the displacement (`-x == ~x + 1`); `not` rather than `neg` keeps the flags intact for `adc`/`sbb`/`setcc`/`cmovcc` with a negated index |
| 130 | `testing.expect_value(nil, nosuch_proc(2), u64(42))` | every candidate trial rolls its diagnostics back, so the only surviving message was the generic "cannot infer polymorphic type arguments" | keep the first failing candidate's diagnostics and re-emit them ahead of the generic message |

e2e regressions: `asm_call_targets_private_and_foreign`,
`asm_mem_disp_negative_index` (runtime negated index plus a flag-reading
`adc`), `asm_poly_arg_undeclared`. All three repros fail at `fe1db59`: the
call-target case SIGILLs, the memory case is rejected, and the poly case
reports only the generic inference error. Official asm test files:
`test_asm_mem_disp` now passes under `odinc test` (it fails at HEAD), and
`test_asm_call_targets` reports 7 of the oracle's 8 errors - the remaining one
("no reachable path that returns ... declare it diverging") needs asm-template
control-flow analysis, which is not implemented. `test_asm_deferred` passes in
a merged single-file reproduction both with and without its `#+lazy`
companion, but that reproduction also passes at HEAD, so it does not
demonstrate a fix: the lazy-file aspect needs a multi-file package, which
single-file mode cannot faithfully reproduce.

Remaining in the merged program after round 35 (14): the skipped clusters
below plus the merged-context name-registration cluster fixed in round 36.

### Round 33 (full tests/issues re-sweep, 2026-12-20)

Re-ran all 284 `tests/issues` directories (per directory: merged into one
program, built and run under odinc and the oracle, outputs compared). The
round-16 snapshot had 108 PASS and 53 OUR_BUILD_FAIL; this round started at
121 PASS / 38 OUR_BUILD_FAIL and ends at 146 PASS / 15 OUR_BUILD_FAIL / 2 DIFF
(both non-defects, see below).

Fixed causes (every repro minimized against the oracle, which accepts each):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 99 | `A :: struct { using b: ^B }`, `a.y` with `y` in `B` | promotion only recursed into struct fields, and the selector built one flat offset | promote through pointer fields by building the full field chain; the `using` parameter scope lookup and the struct-to-field conversions (value, pointer, `^Target` upcast) follow the same chain, with a cycle guard |
| 100 | `min(1, 2.5)`, `clamp(3, 0.5, 2)`, `min("b", "a")` | every argument was coerced to the first argument's type; the backend compared string min/max as pointers | unify the argument types pairwise (untyped constants convert, like the reference); lexicographic string min/max |
| 101 | `import "vendor:vulkan"` with a package-level `DWORD` | package flattening did not rewrite the anonymous `bit_field` backing type, so a renamed backing name stayed unmangled | rewrite `anon_bit_backing` and the bit width expressions |
| 102 | `A :: [3]int; X :: A(1)`, `M :: matrix[2,2]f32; I :: M(1)`, `U: union{S} : S{}` | constant conversions to array/struct/simd/soa targets were not implemented; matrix targets broadcast instead of building a diagonal; a typed empty literal zeroed the union | accept those target kinds in the constant conversion, build the matrix diagonal, select the variant of a typed empty literal |
| 103 | `g: S = C` with `C: S : S{name = "x"}` | the byte image of a global constant was copied without its runtime init descriptors | carry the source global's descriptors (rebased), following `using`/`#subtype` fields to the reached sub-object |
| 104 | `Callback{cast(proc "c" ())p}`, `Raw{p = cast(rawptr)p}` | procedure values in aggregate global initializers were only accepted as bare idents | unwrap conversions to a proc index; rawptr fields get a proc-value descriptor |
| 105 | `$f: $F` value parameter, `$f: proc(...)` forwarding | `$f: $F` was not counted/mapped as an argument, dropped as a local, and a proc-typed `$param` was consumed by the explicit-typeid path; `f(...)` in the body resolved as a conversion | count/map/keep it as a value parameter, exclude proc-typed `$params` from the explicit-typeid path, resolve `f(...)` through the string substitution |
| 106 | `transmute(bool)2 == true`, `switch` on it | eq/ne compared raw payloads and switch compared the tag with 1 | bool and b8-family eq/ne/switch compare truthiness |
| 107 | `any(1)`, `cast(any)X` | `any` was not a conversion target | box the value like an implicit `any` conversion |
| 108 | `doc_asm_group :: asm { a, b }`, `foreign { f :: proc "odin" () --- }`, `proc "naked"` | asm groups were not lowered; foreign procs were forced contextless; naked procs were contextful | lower asm groups as proc groups; foreign procs default to `"c"` but keep `"odin"`; naked is contextless |
| 109 | `libc.atexit` | glibc's libc.so.6 does not export `atexit` (it lives in libc_nonshared.a) | link libc_nonshared.a and define `__dso_handle` |
| 110 | `test_s{case0(), 3, 4, 5}` with `case0() -> (u64, u64)` | struct literals counted a multi-value call as one element | multi-value expansion in positional struct literals |
| 111 | `Array :: struct($T: typeid, $N: int)` nested in a body | `collect_struct_poly_names` REPLACED the declared poly names with the field-referenced ones | merge instead of replace |
| 112 | `g :: f` with a nested proc `f` | the hoisted constant referenced the body-local alias | rewrite nested proc references in hoisted constants to the hoisted names |
| 113 | `U :: union{P, int}; []U{f}` with `P :: proc() -> int` | a proc value matched a proc-type variant only by exact type id | match procedure variants by signature |

Also fixed on the way: a global aggregate initializer naming a generic
procedure (`global_foo := Foo(4){update = foo_update}`) is deferred to the
synthetic runtime init procedure, where the checker can specialize it, when
the constant path names a generic template.

Remaining OUR_BUILD_FAIL (15):

- `test_issue_2975`, `test_issue_procedure_of_specialized`: `type_of(value)`
  in a struct field - the layout pass runs before a checker scope exists.
- `test_issue_5318`, `test_issue_6419`, `test_issue_poly_proc_dollar_param`:
  polymorphic procedure values and defaults (`$f: proc(...)` forwarding,
  proc-literal defaults in a poly signature).
- `test_issue_7167`: `filepath.join({})` - variadic poly inference from an
  empty brace literal.
- `test_issue_7490`: `intrinsics.concatenate([2][dynamic]int{}, ...)` - poly
  inference on nested array arguments.
- `test_issue_7700`: `#soa` constant field extraction feeding `expect_value`.
- `test_issue_decl_order`: a constant aliasing a foreign import name
  (`lib :: lib_`).
- `test_issue_disabled_proc_value`: `rawptr(assert)` as a global initializer
  (the runtime procedure is registered by the checker later).
- `test_issue_global_when_cycle_accepted`: a global init cycle through
  procedures (`copy_slice_raw` argument type).
- `test_issue_global_when_shadowing`: a `when`-shadowed builtin `uint`
  (a `-vet-when-shadowing` case; the harness does not pass `-vet`).
- `test_issue_split_globals`: initialization order of globals that depend on
  other packages' globals.
- `test_issue_type_info_variant_shim`: the deprecated
  `Type_Info.variant.(T)` value assertion (the union holds `^T`).
- `test_pr_6470`: procedure-value covariance through a `using` field
  (`proc(self: ^Foo)` assigned to `proc(self: ^IFoo)`).
- `test_range_snapshot`: assignment to a `for &v` loop variable over a
  `#soa[dynamic]` pointer.

The 2 remaining DIFFs are the same non-defects as before: `test_issue_8819`
(the oracle crashes, odinc rejects with a diagnostic) and
`test_issue_udivmod128_zero_divisor` (both crash, undefined behaviour).

### Round 41 (multi-value variadic arguments, poly proc values)

- A multi-value call as an argument of an internal-variadic procedure now fills
  the remaining fixed parameters and spills the rest into the variadic pack
  (`fmt.printf(filepath.join({}))`), fixing `test_issue_7167`.
- Procedure parameter covariance through offset-zero `using`/`#subtype`
  fields, `$f: Named_Proc_Type` and `$f: $F` as value parameters, and
  `type_of(value)` in struct fields resolved from the AST (`test_pr_6470`,
  `test_issue_5318`, `test_issue_6419`, `test_issue_2975`).
- A constant may alias a foreign import name (`lib :: lib_`), so
  `test_issue_decl_order` builds; it still fails at runtime because its
  globals are initialized in source order instead of dependency order.

Still failing (9): `test_issue_7490` (`intrinsics.concatenate` is not
implemented), `test_issue_7700` (`#soa` constant fields), `test_issue_disabled_proc_value`
(`rawptr(assert)` as a global), `test_issue_global_when_shadowing` (a builtin
shadowed by a `when`), `test_issue_poly_proc_dollar_param` (proc-group dispatch
with a consumed poly proc argument), `test_issue_procedure_of_specialized`
(specialized proc constant in a struct field), `test_issue_split_globals`
(cross-package global init order), `test_issue_type_info_variant_shim`
(duplicate anon-union identity) and `test_range_snapshot` (`#soa[dynamic]`
`for &v`).

### Round 42 (dependency-ordered global initialization)

- A global initializer that reads a global which is not initialized yet is
  deferred and retried after the pass, so globals take their values in
  dependency order instead of source order. A contextless call that folds to a
  constant is tried before a global is deferred to the runtime init procedure,
  and the dynamic globals are assigned in dependency order too.
  `test_issue_decl_order` now passes; `test_issue_split_globals` still fails
  (a package-mangled global type is not inferred).

Still failing (9): `test_issue_7490` (`intrinsics.concatenate` is not
implemented), `test_issue_7700` (`#soa` constant fields),
`test_issue_disabled_proc_value` (`rawptr(assert)` as a global),
`test_issue_global_when_shadowing` (a builtin shadowed by a `when`),
`test_issue_poly_proc_dollar_param` (proc-group dispatch with a consumed poly
proc argument), `test_issue_procedure_of_specialized` (specialized proc
constant in a struct field), `test_issue_split_globals` (cross-package global
init order), `test_issue_type_info_variant_shim` (duplicate anon-union
identity) and `test_range_snapshot` (`#soa[dynamic]` `for &v`).

### Round 43 (core suite follow-ups, 2026-12-20)

Driven by the official core test suites; each fix carries an e2e regression.

| suite | before | fix | commits |
| --- | --- | --- | --- |
| `core:sys/posix` | build failed | `#load_directory` in a procedure goes through the shared backing-global builder and symlinked directory entries resolve like the reference; constant string expressions implicitly convert to cstring; foreign procedure parameter defaults stay reachable; `@(link_name=EXPR)` folds against the constant environment (`posix.basename` links `__xpg_basename`) | `4eb4ee8`, `ac9baef`, `8dd17de`, `f4097d6` |
| `core:math/fixed` | build failed | a shift keeps the left operand's type in constant evaluation; past 128 bits it keeps exact low bits plus a float magnitude for float bounds | `8edfa2f` |
| `core:http/server` | check failed | `type_merge` unions are built complete (deferred until the operand unions are laid out) and const aliases are retried inside the layout fixpoint; `{}` is the zero value against any comparable operand; array-literal type expressions prime `type_of` operands; a local proc adapts to a generic template only when it is a recorded alias | `6d0a213`, `35ae3ab`, `1d6ca05`, `ca93402` |

`core:sys/posix` and `math/fixed` now produce the same output as the oracle
under `tools/official_chunks.sh`. `core:http/server`'s official test suite now
checks clean exactly like the oracle, but it cannot be linked in this
environment without libcurl, so only the check is compared.

### tests/issues

17 DIFF entries in the first sweep: runtime crashes or failing tests where
the oracle passes. In `/var/tmp/langtest/issues_work/<dir>` (regenerated by
copying the official dir and merging). Fixed since: `test_issue_7781` (wide
shift counts), `test_issue_7089` (fixed-cap dynamic of unions), `test_issue_4584`
(matrix adjugate: nested local const array lengths now resolve from the scoped
substitutions, no more stack corruption) and `test_issue_7566` (aggregate
constant parameters are ordinary parameters when the name is not used as a
type), plus the three asm cases, `test_issue_7853`, `test_issue_7889`,
`test_issue_8152`, `test_issue_swizzle_multi_assign`, `test_issue_asm_written_inputs`,
`test_issue_equal_proc_dependencies`, `test_issue_statics_across_modules` and
`test_paths_prefix_map`.

Current sweep (round 49, full re-run): 159 PASS, 96 PASS (both reject),
2 OUR_BUILD_FAIL, 17 ORACLE_FAIL, 8 SKIP and 2 DIFF. Round 42 had 152 PASS,
75 PASS (both reject), 9 OUR_BUILD_FAIL, 38 ORACLE_FAIL, 8 SKIP and 2 DIFF;
33 directories changed classification:

(After this snapshot the sweep was re-run again as round 52 - see the Round 52 section at the end of this document and `docs/sweep_round52.tsv`: the remaining OUR_BUILD_FAIL and DIFF entries are fixed, 7 more ORACLE_FAIL entries became PASS (both reject) and one PASS regressed and was fixed.)

- 21 ORACLE_FAIL -> PASS (both reject): odinc now rejects programs it used to
  accept where the oracle rejects them too: `test_issue_2042_errors`,
  `test_issue_2395`, `test_issue_2595_errors`, `test_issue_2602`,
  `test_issue_5105_5569`, `test_issue_6874`, `test_issue_7304`,
  `test_issue_7421_tagged_duplicate`, `test_issue_8258`,
  `test_issue_8819_errors`, `test_issue_asm_accumulator_forms`,
  `test_issue_asm_baseless_riscv`, `test_issue_asm_call_flow`,
  `test_issue_asm_deferred_errors`, `test_issue_asm_shift_cl_errors`,
  `test_issue_asm_target_features`, `test_issue_asm_writeback_errors`,
  `test_issue_foreign_redeclaration_mismatch`, `test_issue_imaginary_literal`,
  `test_issue_integer_literal_exponent`, `test_paths_quoting`.
- 9 OUR_BUILD_FAIL -> PASS: `test_issue_7490`,
  `test_issue_disabled_proc_value`, `test_issue_global_when_shadowing`,
  `test_issue_poly_proc_dollar_param`, `test_issue_procedure_of_specialized`,
  `test_issue_split_globals`, `test_issue_type_info_variant_shim`,
  `test_range_snapshot`, and `test_issue_7700` (exit 1: both binaries now build
  and fail the same test identically - a match, not a fix of the test).
- 3 regressions or reclassifications: `test_issue_7662` PASS ->
  OUR_BUILD_FAIL, `test_issue_7817` PASS -> DIFF, `test_issue_8819` DIFF ->
  OUR_BUILD_FAIL.

Remaining OUR_BUILD_FAIL (2):

- `test_issue_7662`: `using sdl.Scancode` in a package importing
  `vendor:sdl3` -> `undeclared procedure '__builtin$debug_trap'` (the oracle
  builds it).
- `test_issue_8819`: odinc rejects a defer that is reachable through an
  earlier `return` when the scope also ends in `unreachable()`
  (`Unreachable defer statement due to diverging procedure call`); the oracle
  builds it (and its binary then crashes with SIGILL at runtime).

Remaining DIFF (2):

- `test_issue_7817`: `test_no_nil_union_of_poly_record` fails at runtime under
  odinc (`depth` returns 0 instead of 1 and 2 from the `switch _ in e` over the
  `#no_nil` union of a poly record); the oracle passes both. This is a real
  regression.
- `test_issue_udivmod128_zero_divisor`: both crash on the zero divisor (odinc
  SIGFPE 136, oracle SIGILL 132 from `ud2`) - undefined behaviour, non-defect.

The 17 ORACLE_FAIL entries are check-mode differences on programs odinc builds
and the oracle rejects. Under `ODINC_DEBUG_FULL_CHECK=1` (the check path)
odinc rejects 7 of them too: `test_issue_bit_field_tag_identity`,
`test_issue_ellipsis_type_call`, `test_issue_asm_clobber_pinned_output`,
`test_issue_8074`, `test_issue_7938`,
`test_issue_type_info_variant_shim_duplicate`, `test_issue_8097`; the other
10 are accepted even with a full check (`test_issue_2221_errors`,
`test_issue_6240`, `test_issue_6401`, `test_issue_7502_cycle`,
`test_issue_7598_all_entities_checked`, `test_issue_7947`,
`test_issue_atomic_errors`, `test_issue_soa_column_escape`,
`test_issue_soa_slice_escape`, `test_issue_soa_split_address`), so they are
missing diagnostics rather than only reachability pruning.

Nonzero-exit PASS entries (identical on both sides, not defects): `139`
(`test_issue_asm_keyword_mnemonic`), `132` (`test_paths_prefix_map`), and
`exit 1` (`test_issue_7700`, `test_issue_define_config`, `test_pr_7848`).

### tests/parapoly

PASS: the merged harness source builds and runs under odinc with
`PASSED 23` (re-checked in round 11). The package's own header documents that it
is not part of official CI.

### tests/abi

PASS: the generated corpus now builds and runs under odinc with all 229 tests
passing, matching the oracle (`Finished 229 tests ... All tests were successful.`),
and `com.odin` passes its 3 tests too. Invocation (from the generated tree):

```sh
ODIN_ROOT=/home/server/code/Odin odinc test abi_corpus.odin -define:ODIN_TEST_FANCY=false \
    -file -vet -strict-style -ignore-unused-defineables -microarch:x86-64 \
    -define:ABI_TIER_GNU=true -define:ABI_TIER_F16=true \
    -define:ABI_TIER_I128=true -define:ABI_TIER_COMPLEX=true
```

What had to be fixed: `-define:NAME=VALUE` (folded into `#config` while
lowering), any package name in single-file test mode, the runtime's `__` link
name helpers (compiler-rt/libgcc symbols such as `__extendhfsf2`) as linker
roots so C objects resolve them, `__ODIN_LLVM_F16_SUPPORTED` = true on Linux
amd64 (the runtime's f16 helper signatures), `proc "com"` being C-like (no
context parameter), and the SysV classifier: aggregates with unaligned fields
are MEMORY class (stack argument, hidden result pointer), sub-eightbyte vectors
are INTEGER class, 32/64-byte vector returns use consecutive XMM registers, and
frame temporaries are aligned for XMM/over-aligned values.

## Full tests/issues table

Columns: directory, driver mode (`prog` = own main, `test` = @(test) procs,
`check` = build only), classification, first diagnostic. Round-49 snapshot.

| directory | mode | classification | detail |
| --- | --- | --- | --- |
| test_issue_1202_errors | prog | PASS(both reject) | -  |
| test_issue_1202 | prog | PASS | exit 0 |
| test_issue_1592 | test | PASS | exit 0 |
| test_issue_1730 | test | PASS | exit 0 |
| test_issue_1847 | test | PASS | exit 0 |
| test_issue_1909 | prog | PASS(both reject) | -  |
| test_issue_1942_errors | prog | PASS(both reject) | -  |
| test_issue_1942 | test | PASS | exit 0 |
| test_issue_2039 | test | PASS | exit 0 |
| test_issue_2042_errors | prog | PASS(both reject) | -  |
| test_issue_2042 | test | PASS | exit 0 |
| test_issue_2056 | test | PASS | exit 0 |
| test_issue_2113 | prog | PASS | exit 0 |
| test_issue_2123_errors | prog | PASS(both reject) | -  |
| test_issue_2123 | test | PASS | exit 0 |
| test_issue_2135_errors | prog | PASS(both reject) | -  |
| test_issue_2135 | prog | PASS(both reject) | -  |
| test_issue_2221_errors | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_2221_errors/src/merged.odin(10:7) Error: 'transmute' cannot be applied to a '#load' without an explicit type, as the '#load' would load the file as the target type  |
| test_issue_2221 | test | PASS | exit 0 |
| test_issue_2320 | test | PASS | exit 0 |
| test_issue_2395 | prog | PASS(both reject) | -  |
| test_issue_2466 | test | PASS | exit 0 |
| test_issue_2527_errors | prog | PASS(both reject) | -  |
| test_issue_2527 | prog | PASS | exit 0 |
| test_issue_2538 | test | PASS | exit 0 |
| test_issue_2595_errors | prog | PASS(both reject) | -  |
| test_issue_2602 | prog | PASS(both reject) | -  |
| test_issue_2615 | test | PASS | exit 0 |
| test_issue_2637 | test | PASS | exit 0 |
| test_issue_2666 | test | PASS | exit 0 |
| test_issue_2678 | prog | PASS | exit 0 |
| test_issue_2694 | test | PASS | exit 0 |
| test_issue_2959_errors | prog | PASS(both reject) | -  |
| test_issue_2959 | prog | PASS | exit 0 |
| test_issue_2975 | prog | PASS | exit 0 |
| test_issue_3435 | test | PASS | exit 0 |
| test_issue_3443 | prog | PASS(both reject) | -  |
| test_issue_3973 | prog | PASS(both reject) | -  |
| test_issue_3973_valid | test | PASS | exit 0 |
| test_issue_4137 | test | PASS | exit 0 |
| test_issue_4210 | test | PASS | exit 0 |
| test_issue_4273 | - | SKIP | no top-level .odin files |
| test_issue_4364 | test | PASS | exit 0 |
| test_issue_4578 | test | PASS | exit 0 |
| test_issue_4584 | test | PASS | exit 0 |
| test_issue_5024 | prog | PASS(both reject) | -  |
| test_issue_5043 | prog | PASS | exit 0 |
| test_issue_5097-2 | prog | PASS | exit 0 |
| test_issue_5097 | prog | PASS | exit 0 |
| test_issue_5105_5569 | prog | PASS(both reject) | -  |
| test_issue_5265 | prog | PASS | exit 0 |
| test_issue_5318 | test | PASS | exit 0 |
| test_issue_5335 | prog | PASS(both reject) | -  |
| test_issue_5573 | prog | PASS(both reject) | -  |
| test_issue_5640 | test | PASS(both reject) | -  |
| test_issue_5699 | test | PASS | exit 0 |
| test_issue_6068 | test | PASS | exit 0 |
| test_issue_6165 | test | PASS | exit 0 |
| test_issue_6240 | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_6240/src/merged.odin(14:33) Error: Undeclared name: asdf  |
| test_issue_6302 | test | PASS | exit 0 |
| test_issue_6344 | test | PASS | exit 0 |
| test_issue_6396 | test | PASS | exit 0 |
| test_issue_6401 | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_6401/src/merged.odin(10:12) Error: 	Wrapper($T=B) refers to  |
| test_issue_6419 | test | PASS | exit 0 |
| test_issue_6484 | check | PASS | exit 0 |
| test_issue_6594 | prog | PASS(both reject) | -  |
| test_issue_6621 | prog | PASS(both reject) | -  |
| test_issue_6753 | test | PASS | exit 0 |
| test_issue_6809_6816 | test | PASS(both reject) | -  |
| test_issue_6853 | test | PASS | exit 0 |
| test_issue_6874 | prog | PASS(both reject) | -  |
| test_issue_6951_5214 | test | PASS | exit 0 |
| test_issue_6979 | check | PASS | exit 0 |
| test_issue_7008 | test | PASS | exit 0 |
| test_issue_7010 | test | PASS(both reject) | -  |
| test_issue_7012 | check | PASS | exit 0 |
| test_issue_7037 | prog | PASS | exit 0 |
| test_issue_7073-1 | prog | PASS(both reject) | -  |
| test_issue_7089 | test | PASS | exit 0 |
| test_issue_7108 | prog | PASS(both reject) | -  |
| test_issue_7120_7699 | test | PASS | exit 0 |
| test_issue_7167 | prog | PASS | exit 0 |
| test_issue_7188 | prog | PASS | exit 0 |
| test_issue_7199 | prog | PASS(both reject) | -  |
| test_issue_7260 | check | PASS | exit 0 |
| test_issue_7304 | check | PASS(both reject) | -  |
| test_issue_7316 | test | PASS | exit 0 |
| test_issue_7336 | test | PASS | exit 0 |
| test_issue_7356 | test | PASS | exit 0 |
| test_issue_7421_tagged_duplicate | prog | PASS(both reject) | -  |
| test_issue_7421 | test | PASS | exit 0 |
| test_issue_7429 | prog | PASS | exit 0 |
| test_issue_7430 | test | PASS | exit 0 |
| test_issue_7433 | test | PASS | exit 0 |
| test_issue_7442 | prog | SKIP | all files filtered for linux/amd64 |
| test_issue_7477_7506 | test | PASS | exit 0 |
| test_issue_7482 | prog | PASS | exit 0 |
| test_issue_7490 | test | PASS | exit 0 |
| test_issue_7502_cycle | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_7502_cycle/src/merged.odin(9:45) Error: 'where' clause evaluated to false:  |
| test_issue_7502 | test | PASS | exit 0 |
| test_issue_7547 | test | SKIP | all files filtered for linux/amd64 |
| test_issue_7560 | test | PASS | exit 0 |
| test_issue_7562 | prog | SKIP | all files filtered for linux/amd64 |
| test_issue_7564 | prog | PASS | exit 0 |
| test_issue_7566 | test | PASS | exit 0 |
| test_issue_7587 | test | PASS | exit 0 |
| test_issue_7596 | prog | PASS | exit 0 |
| test_issue_7598_all_entities_checked | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_7598_all_entities_checked/src/merged.odin(29:8) Error: Undeclared name: undeclared_name_5  |
| test_issue_7598 | test | PASS | exit 0 |
| test_issue_7662 | prog | OUR_BUILD_FAIL | /var/tmp/sweep49/work/test_issue_7662/src/merged.odin:14:1: error: undeclared procedure '__builtin$debug_trap' |
| test_issue_7689 | prog | PASS | exit 0 |
| test_issue_7700 | test | PASS | exit 1 |
| test_issue_7708_mismatch | prog | PASS(both reject) | -  |
| test_issue_7708 | test | PASS | exit 0 |
| test_issue_7763 | test | PASS | exit 0 |
| test_issue_7774 | test | PASS | exit 0 |
| test_issue_7779 | test | PASS | exit 0 |
| test_issue_7781 | test | PASS | exit 0 |
| test_issue_7798 | prog | PASS | exit 0 |
| test_issue_7817 | test | DIFF | exit odinc=1 oracle=0 |
| test_issue_7822 | test | PASS | exit 0 |
| test_issue_7853 | test | PASS | exit 0 |
| test_issue_7875_7471 | test | PASS | exit 0 |
| test_issue_7889 | test | PASS | exit 0 |
| test_issue_7938 | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_7938/src/merged.odin(23:1) Error: Missing return statement at the end of the procedure 'or_else_fallback'  |
| test_issue_7947 | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_7947/src/merged.odin(10:10) Error: Unspecialized polymorphic procedure literal  |
| test_issue_7975_7976_mismatch | prog | PASS(both reject) | -  |
| test_issue_7975_7976 | test | PASS | exit 0 |
| test_issue_7980 | prog | PASS(both reject) | -  |
| test_issue_7990 | prog | PASS(both reject) | -  |
| test_issue_8072 | test | PASS | exit 0 |
| test_issue_8074 | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_8074/src/merged.odin(21:10) Error: 'return' cannot be used within a defer statement  |
| test_issue_8097 | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_8097/src/merged.odin(24:7) Error: Invalid use of a polymorphic type 'proc($T: typeid)' in a type switch case  |
| test_issue_8102 | test | PASS | exit 0 |
| test_issue_8152 | test | PASS | exit 0 |
| test_issue_8156 | prog | PASS | exit 0 |
| test_issue_8177 | prog | PASS | exit 0 |
| test_issue_8188 | test | PASS | exit 0 |
| test_issue_8194 | test | PASS | exit 0 |
| test_issue_8258 | prog | PASS(both reject) | -  |
| test_issue_8294 | prog | PASS(both reject) | -  |
| test_issue_829 | test | PASS | exit 0 |
| test_issue_8455 | prog | PASS(both reject) | -  |
| test_issue_8513_errors | prog | PASS(both reject) | -  |
| test_issue_8513 | test | PASS | exit 0 |
| test_issue_8554 | check | PASS | exit 0 |
| test_issue_8555 | check | PASS | exit 0 |
| test_issue_8557 | prog | PASS(both reject) | -  |
| test_issue_8703_missing | check | PASS | exit 0 |
| test_issue_8703 | prog | PASS(both reject) | -  |
| test_issue_8719 | prog | PASS(both reject) | -  |
| test_issue_8729_in_only | prog | PASS | exit 0 |
| test_issue_8729 | prog | PASS | exit 0 |
| test_issue_8741 | prog | PASS | exit 0 |
| test_issue_8819_errors | prog | PASS(both reject) | -  |
| test_issue_8819 | prog | OUR_BUILD_FAIL | /var/tmp/sweep49/work/test_issue_8819/src/merged.odin:45:3: error: Unreachable defer statement due to diverging procedure call at the end of the current scope |
| test_issue_ambiguous_union_literal | prog | PASS(both reject) | -  |
| test_issue_any_constant_conversion | test | PASS | exit 0 |
| test_issue_array_conversion_parens | prog | PASS(both reject) | -  |
| test_issue_asm_accumulator_forms | prog | PASS(both reject) | -  |
| test_issue_asm_align_stack | prog | PASS(both reject) | -  |
| test_issue_asm_baseless_errors | prog | PASS | exit 0 |
| test_issue_asm_baseless_riscv | prog | PASS(both reject) | -  |
| test_issue_asm_call_clobbers | test | PASS | exit 0 |
| test_issue_asm_call_flow | prog | PASS(both reject) | -  |
| test_issue_asm_call_targets | prog | PASS(both reject) | -  |
| test_issue_asm_clobber_pinned_output | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_asm_clobber_pinned_output/src/merged.odin(11:34) Error: 'asm' output 'r' is pinned to %rax, which '#clobber' also names; an output's register is already written, so re |
| test_issue_asm_deferred_errors | prog | PASS(both reject) | -  |
| test_issue_asm_doc_category | check | PASS | exit 0 |
| test_issue_asm_keyword_mnemonic | prog | PASS | exit 139 |
| test_issue_asm_named_register_clobbers | test | PASS | exit 0 |
| test_issue_asm_pinned_clobbers | test | PASS | exit 0 |
| test_issue_asm_shift_cl_errors | prog | PASS(both reject) | -  |
| test_issue_asm_target_features | prog | PASS(both reject) | -  |
| test_issue_asm_writeback_errors | prog | PASS(both reject) | -  |
| test_issue_asm_written_inputs | test | PASS | exit 0 |
| test_issue_atomic_access | check | PASS | exit 0 |
| test_issue_atomic_errors | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_atomic_errors/src/merged.odin(14:50) Error: 'read_only' is @(rodata), which faults when written, as 'atomic_store' does  |
| test_issue_atomic_orderings | check | PASS | exit 0 |
| test_issue_avx512_vector_abi | test | PASS(both reject) | -  |
| test_issue_bit_field_tag_identity | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_bit_field_tag_identity/src/merged.odin(14:7) Error: Cannot assign value 'b2' of type 'bit_field u8 {x: u8 \| 4 }' to 'bit_field u8 {x: u8 \| 4 }' in assignment  |
| test_issue_bool_comparison_truthiness | test | PASS | exit 0 |
| test_issue_bool_to_be_conversion | test | PASS | exit 0 |
| test_issue_const_array_broadcast | test | PASS | exit 0 |
| test_issue_cstring_hasher_no_crt | prog | SKIP | all files filtered for linux/amd64 |
| test_issue_decl_order | test | PASS | exit 0 |
| test_issue_define_config_errors | check | PASS | exit 0 |
| test_issue_define_config | test | PASS | exit 1 |
| test_issue_disabled_proc_value | test | PASS | exit 0 |
| test_issue_distinct_constraint | test | PASS | exit 0 |
| test_issue_dwarf_nocall | prog | PASS | exit 0 |
| test_issue_ellipsis_type_call | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_ellipsis_type_call/src/merged.odin(20:5) Error: Too few polymorphic type arguments, expected 1, got 0  |
| test_issue_equal_proc_dependencies | test | PASS | exit 0 |
| test_issue_escape_cleared_stores | check | PASS | exit 0 |
| test_issue_escape_deferred_procs | check | PASS | exit 0 |
| test_issue_escape_diagnostics | check | PASS | exit 0 |
| test_issue_escape_nested_calls | check | PASS | exit 0 |
| test_issue_escape_out_of_range | check | PASS(both reject) | -  |
| test_issue_escape_stored_field | check | PASS | exit 0 |
| test_issue_escape_union_loop | check | PASS | exit 0 |
| test_issue_escape_variadic | check | PASS | exit 0 |
| test_issue_fast_isel_lowering | test | PASS | exit 0 |
| test_issue_fixed_point_scale | prog | PASS(both reject) | -  |
| test_issue_foreign_import_attributes | check | PASS | exit 0 |
| test_issue_foreign_redeclaration | check | PASS | exit 0 |
| test_issue_foreign_redeclaration_mismatch | check | PASS(both reject) | -  |
| test_issue_global_address_of_literal | test | PASS | exit 0 |
| test_issue_global_proc_lits | test | PASS | exit 0 |
| test_issue_global_when_cycle_accepted | test | PASS | exit 0 |
| test_issue_global_when_cycle_ambiguous | check | PASS(both reject) | -  |
| test_issue_global_when_cycle | check | PASS(both reject) | -  |
| test_issue_global_when_order | test | PASS | exit 0 |
| test_issue_global_when_shadowing | check | PASS | exit 0 |
| test_issue_imaginary_literal | check | PASS(both reject) | -  |
| test_issue_inferred_default_overflow | check | PASS(both reject) | -  |
| test_issue_integer_literal_exponent | check | PASS(both reject) | -  |
| test_issue_invalid_tests_only | test | PASS(both reject) | -  |
| test_issue_loaded_pointer_alignment | test | PASS | exit 0 |
| test_issue_max_simd_align | test | PASS | exit 0 |
| test_issue_missing_operand_type | check | PASS(both reject) | -  |
| test_issue_nesting_limit | prog | PASS(both reject) | -  |
| test_issue_objc_class_method_calls | prog | PASS(both reject) | -  |
| test_issue_objc_deferred_import | check | PASS(both reject) | -  |
| test_issue_objc_import_missing_selector | check | PASS(both reject) | -  |
| test_issue_omitted_field_union | test | PASS | exit 0 |
| test_issue_or_branch_postfix | check | PASS(both reject) | -  |
| test_issue_packed_field_by_value | test | PASS | exit 0 |
| test_issue_paren_poly_callee | test | PASS | exit 0 |
| test_issue_poly_proc_dollar_param | test | PASS | exit 0 |
| test_issue_poly_proc_value | prog | PASS(both reject) | -  |
| test_issue_poly_record_unspecialized_field | prog | PASS(both reject) | -  |
| test_issue_poly_recursion_limit | prog | PASS(both reject) | -  |
| test_issue_poly_recursion_limit_record | prog | PASS(both reject) | -  |
| test_issue_poly_using_subtype | test | PASS | exit 0 |
| test_issue_poly_variadic_errors | prog | PASS(both reject) | -  |
| test_issue_proc_constant_instantiation | test | PASS | exit 0 |
| test_issue_procedure_of_specialized | test | PASS | exit 0 |
| test_issue_soa_column_escape | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_soa_column_escape/src/merged.odin(17:9) Error: It is unsafe to return 'c.x' from a procedure, as it refers to 'c.x' in the stack memory of the local variable 'c'  |
| test_issue_soa_column_not_addressable | prog | PASS(both reject) | -  |
| test_issue_soa_conversion_errors | prog | PASS(both reject) | -  |
| test_issue_soa_dynamic_literal | prog | PASS(both reject) | -  |
| test_issue_soa_field_unroll | prog | PASS(both reject) | -  |
| test_issue_soa_no_rtti | check | PASS | exit 0 |
| test_issue_soa_of_soa | prog | PASS(both reject) | -  |
| test_issue_soa_slice_escape | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_soa_slice_escape/src/merged.odin(22:9) Error: It is unsafe to return 'a[:]' from a procedure, as it refers to the stack memory of the local variable 'a'  |
| test_issue_soa_split_address | prog | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_soa_split_address/src/merged.odin(27:6) Error: Cannot take the pointer address of 's[0].v' which is a '#soa_split' field of an #soa element  |
| test_issue_soa_split_errors | prog | PASS(both reject) | -  |
| test_issue_split_globals | test | PASS | exit 0 |
| test_issue_statics_across_modules | test | PASS | exit 0 |
| test_issue_swizzle_multi_assign | test | PASS | exit 0 |
| test_issue_sysv_abi | test | PASS(both reject) | -  |
| test_issue_sysv_wide_vectors | test | PASS(both reject) | -  |
| test_issue_type_info_variant_shim_duplicate | check | ORACLE_FAIL | /var/tmp/sweep49/work/test_issue_type_info_variant_shim_duplicate/src/merged.odin(16:7) Error: Duplicate type case 'runtime.Type_Info_Struct'  |
| test_issue_type_info_variant_shim | test | PASS | exit 0 |
| test_issue_udivmod128_zero_divisor | test | DIFF | exit odinc=136 oracle=132 |
| test_issue_wasi_wasm64p32_target | prog | PASS(both reject) | -  |
| test_issue_wasm_c_vectors | prog | PASS(both reject) | -  |
| test_issue_wasm_union_i128 | prog | PASS | exit 0 |
| test_issue_weak_read_only | test | PASS(both reject) | -  |
| test_issue_win64_wide_vector_args | test | PASS(both reject) | -  |
| test_lifetime_markers | test | PASS | exit 0 |
| test_paths_debug | prog | PASS | exit 0 |
| test_paths_deps | prog | PASS | exit 0 |
| test_paths_directives | check | PASS(both reject) | -  |
| test_paths_identity | - | SKIP | no top-level .odin files |
| test_paths_load_directory_subdirs | check | PASS | exit 0 |
| test_paths_needed | - | SKIP | no top-level .odin files |
| test_paths_prefix_map | prog | PASS | exit 132 |
| test_paths_quoting | prog | PASS(both reject) | -  |
| test_paths_resource | prog | PASS(both reject) | -  |
| test_paths_sandbox | - | SKIP | no top-level .odin files |
| test_paths_tempfiles | prog | PASS | exit 0 |
| test_pr_6470 | test | PASS | exit 0 |
| test_pr_7848 | test | PASS | exit 1 |
| test_range_snapshot | test | PASS | exit 0 |
| test_signature_scope | prog | PASS(both reject) | -  |
| test_unroll_by_ref_errors | prog | PASS(both reject) | -  |
| test_unroll_enum_no_rtti | check | PASS | exit 0 |
| test_unroll_for_stmt_errors | prog | PASS(both reject) | -  |
| test_unroll_lane_errors | prog | PASS(both reject) | -  |
| test_unroll_missing_return | prog | PASS(both reject) | -  |
| test_unroll_soa_errors | prog | PASS(both reject) | -  |
| test_unroll_string_errors | prog | PASS(both reject) | -  |
| test_unroll_tail_errors | prog | PASS(both reject) | -  |

### Round 44 (the last tests/issues OUR_BUILD_FAIL cases, 2026-12-20)

The 9 remaining `tests/issues` build failures from round 42 were triaged one by
one against the oracle. Four now pass, one builds but still fails its runtime
`#soa` tests, and four remain. Per-case status (verified individually with the
same merged sources; the full 284-directory sweep was not re-run this round):

| case | before | after | root cause / fix |
| --- | --- | --- | --- |
| `test_issue_split_globals` | OUR_BUILD_FAIL | **PASS** | (a) global type inference marked a global inferred with an INVALID type when its initializer named a global declared later; the retry fixpoint now rejects INVALID/VOID and a real diagnostic is reported when a type never resolves. (b) `G := P_ptr` stored `&P_ptr` instead of the pointer value: a pointer-typed global initializer follows the target's pointer descriptor (retrying or going dynamic when it is not available). (c) `E := data.PTR^` with `PTR := &VALUES[1]`: the constant deref read the whole global; it now reads the addressed element out of the global's byte image at the descriptor offset. (d) `A := next()` initializers were folded by the const interpreter while `next` mutates a global: an assignment to a global is no longer shadowed as a local, so the initializer stays dynamic and runs in dependency order. |
| `test_issue_7490` | OUR_BUILD_FAIL | **PASS** | `intrinsics.concatenate` was not implemented. Checker and constant evaluator now concatenate constant arrays/slices of a shared element type into one array (arrays zero-filled to their full length) or keep the first slice's type. |
| `test_issue_disabled_proc_value` | OUR_BUILD_FAIL | **PASS** | `rawptr(assert)` as a global initializer: a bare builtin procedure name now resolves to the runtime's declaration (unique base-name match, preferring the runtime package) in the const evaluator and the checker, and a rawptr global accepts a procedure address as a `Proc_Value` relocation. `@(disabled)` calls are also dropped now (checker flag, x64 backend, SSA lowerer) while the procedure's value stays usable. |
| `test_issue_procedure_of_specialized` | OUR_BUILD_FAIL | **PASS** | `intrinsics.procedure_of` was not implemented. The checker returns the specialized callee of the argument call as a procedure value; the constant evaluator resolves the signature from the AST with the call's poly arguments bound (`x: $T` inferred from the argument types) for `type_of` positions and pre-signature alias resolution. Constant `type_of(CONST)` and constants naming procedures also resolve now. |
| `test_range_snapshot` | OUR_BUILD_FAIL | still failing (builds) | The checker accepted `for &v` over a `^#soa[dynamic]` collection after the `is_soa_for_ref` marking stripped every pointer layer. The test's runtime `#soa` failures (10 test procedures) are the open runtime `#soa` representation bugs, not a new cause. |
| `test_issue_7700` | OUR_BUILD_FAIL | OUR_BUILD_FAIL | Field extraction from a constant `#soa` array produces the right column shape but loses string contents (`["", "", ""]` instead of `["i", "f", "p"]`: the const byte image keeps no string data), and `intrinsics.type_canonical_name` is not implemented. |
| `test_issue_global_when_shadowing` | OUR_BUILD_FAIL | OUR_BUILD_FAIL | A file-scope `when`-guarded `uint :: u32` is registered as the global type alias `uint`, shadowing the builtin for every package checked afterwards (core code then sees `uint` as `u32`). The alias table is program-wide and the main package's names carry no prefix; no scoped fix landed this round. |
| `test_issue_poly_proc_dollar_param` | OUR_BUILD_FAIL | OUR_BUILD_FAIL | Proc-group dispatch with a consumed poly procedure argument (`apply_with_arg(add_one, i32(41))` selects the i16 member; `apply_box` inference fails). |
| `test_issue_type_info_variant_shim` | OUR_BUILD_FAIL | OUR_BUILD_FAIL | The deprecated by-value `switch v in Type_Info.variant { case Type_Info_X: }` shim: the value assertion shim exists, but switch cases (value and reference bindings, multi-type cases) are not implemented, and the case binding must dereference the stored `^T`. |

Fixes in this round also covered, on the way:

- a non-foldable global initializer that calls procedures (and reads a
  runtime-initialized global) runs in the synthetic init procedure, whose
  assignments are ordered by the read dependencies of the checked
  expressions; contextful calls keep the old "procedure calls are not
  allowed in constant expressions" error;
- dynamic globals are no longer marked initialized for later constant
  evaluation, so a dependent initializer never keeps a zero placeholder;
- `#soa` `for &v` through a pointer to the collection.

e2e regressions: `global_pointer_value_and_element_deref`,
`global_init_mutating_call_dynamic`, `disabled_proc_call_dropped`,
`procedure_of_specialized`, `intrinsics_concatenate`.

### Round 45 (#branch_location)

`#branch_location` (the `Source_Code_Location` of the branch statement that
runs the enclosing `defer`) was not lowered at all.

- parser2 lowers `#branch_location` like `#location`, but keeps the file's
  line table on the call loc; bodies containing it are parsed eagerly like the
  other location directives;
- the checker requires it inside a `defer` body (`#branch_location may only be
  used within a 'defer' statement`, the oracle's message) and records the file
  path and line table on the checked procedure;
- the direct emitter and the SSA lowerer set the branch position while
  emitting deferred statements for returns, `break`/`continue` and
  or-actions, and resolve the directive's line/column from it (the directive's
  own position is the fallback for a defer that runs at scope exit). The line
  table is the one of the file the directive appears in, so a branch from
  inlined code reports the defer's file - the existing positions are per-file
  offsets with the same limitation.

`tests/internal/test_branch_location.odin` passes under `odinc test` (the
package renamed to main for single-file mode) and the merged internal program
no longer reports the `#branch_location` check error. e2e:
`branch_location_defer`, `branch_location_defer_ssa`,
`branch_location_outside_defer`.

### Round 46 (#no_nil variants, exits in defers)

- A `#no_nil` union with fewer than two variants is rejected like the
  reference (`A union with #no_nil must have at least 2 variants`): at
  declaration for named unions (a generic template counts its declared
  variants, a polymorphic one included), at generic instantiation and for
  anonymous unions. `test_issue_2395` now produces the oracle's two errors.
  e2e: `union_no_nil_single_variant`, `union_no_nil_anon_single_variant`.
- `return`, `or_return`, `or_break` and `or_continue` inside a `defer` body are
  rejected with the reference's messages. The check reuses the `in_defer`
  depth added for `#branch_location`: it is reset while an instantiated
  procedure body is checked (a `defer delete_soa(x)` instantiates inside the
  defer and its own returns are legal), and an `or_*` diagnostic fails the
  check instead of being dropped with the successful attempt. A nested
  procedure literal's own `return` is still accepted. `test_issue_8074`
  matches the oracle under a full check; under the default reachability
  pruning its procedures are never called, so nothing is checked there (the
  sweep's ORACLE_FAIL entries for such directories are a checking-mode
  difference, not a missing rule). e2e: `return_in_defer`,
  `or_return_in_defer`, `defer_nested_literal_return`.

### Round 47 (#assert)

`#assert(...)` was dropped by the frontend entirely (file scope and procedure
bodies), so a false assertion was silently accepted.

- the parser lowers it to a synthetic call instead of dropping it; a
  file-scope directive becomes a synthetic constant declaration, so the
  constant machinery evaluates it (with the branch condition recorded when it
  sits in a `when` the parser could not evaluate);
- the checker evaluates the condition through the constant evaluator (exact
  arithmetic, polymorphic substitutions) and reports
  `Compile time assertion: <cond>` - with `("<msg>")` when a message is given -
  when it is definitely false; a satisfied assertion is a void no-op (the SSA
  lowerer ignores the marker);
- the parser captures the condition's source text for the diagnostic (the AST
  cannot reproduce it: a binary node starts at its operator).

Deliberately lenient: a condition the evaluator cannot fold stays accepted.
The reference reports it as non-constant, but odinc folds less (type_of on
locals, some builtins in early passes) and a hard error would reject valid
programs; a definitely-false condition is still an error.

Two checker bugs the assertions exposed are fixed on the way:
`intrinsics.type_is_comparable` did not handle `#soa` (a fixed `#soa[N]T` is
comparable when its element is), and `intrinsics.type_is_superset_of` had no
enum/union rule (only a struct-field comparison the reference does not accept)
- `File_Stream_Mode` vs `io.Stream_Mode` now answers true like the oracle.

e2e: `compile_time_assert`, `compile_time_assert_false`,
`compile_time_assert_message`.

### Round 48 (#soa runtime representation)

The remaining #soa representation bugs from `tests/internal/test_unroll.odin`
and the #soa_split family (2026-12-20):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | `for v in soa[i]` (an element of an `#soa` array, e.g. `dyn[1]` of `#soa[dynamic][4]int`) | the range desugar assumed an index into an #soa collection is a pointer into it and synthesized `(*iter)[k]`; the indexed result is the element value, so the deref was rejected (`cannot dereference value of type [4]int`) | drop that assumption: an element of an #soa array iterates like a plain array (value copy; `&` loops still index the real columns through the element lvalue) |
| 2 | `q == &d[i]` for `q := &p` from `for &p in d` | `#soa^` pointer equality compared the addresses of the two operand temporaries (always different); the header words were never compared | compare both header words (base and index) for `==`/`!=`; nil comparison stays base-only |
| 3 | `s[2].pos = {...}`, `s[2].col.yx = ...`, `s[2].col += 1` | a field of an #soa element spanning several leaf columns has no single address: the lvalue path gathered it into a temp and every write went to the temp | scatter the temp back to the columns after the write (plain aggregate, compound array/simd, multi-lane swizzle) |
| 4 | `s[2].col[j] = 99` (runtime lane) | a runtime lane into a split field was resolved as if the columns were evenly spaced (page staggering and mixed column sizes break that) | dispatch on the lane to each column's real address, with lane bounds checks |
| 5 | `C.id`, `C[0]` for `C :: #soa[2]SP{...}` with `#soa_split` fields | the constant #soa aggregate initializer and `decode_const_value_expr` mapped struct fields one-to-one onto SOA columns; a split field owns several columns, so the image was written and read at the wrong columns | map each struct field's byte range onto the leaves covering it |

e2e: `soa_range_array_elem`, `soa_pointer_equality`, `soa_split_field_writes`,
`soa_range_and_pointer_ssa` (SSA backend, may fall back to the direct emitter).

Remaining: ref iteration over a multi-leaf field (`for &x in s[3].col`, one
expect in `test_soa_split_fields`), and multi-leaf field access through a
`#soa^` pointer (a pre-existing latent bug: `sp.pos` reads garbage and
`sp.pos.x = 4` can fault).

### Round 49 (#soa runtime representation, part 2)

The gaps left by round 48, plus what the official #soa suites exposed:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | `sp := &s[0]; sp.pos` (a multi-leaf split field through a `#soa^` pointer) | the pointer-field path only handled fields fitting one leaf; wider fields fell through to the generic field path, which used the pointer header itself as the struct address (garbage reads, and `sp.pos = ...` overwrote the pointer) | gather the covered leaves into a temp like the index path, and scatter the temp back after a write (plain aggregate, compound, swizzle) |
| 2 | `sp.col[j] = v` (runtime lane of a split field) | the lane was only resolved for an Index target, and the old dyn path assumed evenly spaced columns | `Soa_Loc` covers both an Index into an #soa and a `#soa^` pointer; the runtime lane dispatches on each column's real address (page staggering, mixed sizes) |
| 3 | `s[3].col.w = 7` (`w` is a single-lane swizzle over a split field) | the swizzle lvalue path special-cased only a direct Index base, so it gathered the field to a temp and wrote the temp | resolve the swizzled lane through `Soa_Loc` to its real column |
| 4 | `for v in soa[i]` with a write in the body | the element was copied once; the reference re-reads it from the columns | iterate through a `#soa^` pointer to the element (`Index(ptr, k)`), so reads are live and the element index is still evaluated once |
| 5 | `for &x in s[3].col` | the address of a multi-leaf field was a gather temp, so `&x` wrote the temp | index the element expression per iteration (`&field[k]`) when the field is multi-leaf |

e2e: `soa_ptr_split_fields` (+`_ssa`), `soa_element_live_iteration`
(+`_ssa`), `soa_split_ref_iteration`.

Official #soa internal suites after this round: `test_soa_split`,
`test_soa_columns`, `test_soa_conversions`, `test_soa_equal`,
`test_soa_literals`, `test_soa_fixed_stagger`, `test_soa_poly_count` pass.
`test_soa_field_sizes` still differs on pointer identity: the reference
returns one cached table per type for `intrinsics.type_soa_field_sizes`, while
odinc materializes a fresh literal per call (`&[1, 8, 6, 8] == &[1, 8, 6, 8]`
is false); the contents match.

### Round 50 (#soa escape and address diagnostics)

The three #soa directories the round-49 sweep still had as ORACLE_FAIL
(odinc accepted, the reference rejects):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | `return c.x` for a local `#soa[dynamic; 4]P` (`test_issue_soa_column_escape`) | no check that a returned value borrows a local's stack storage | reject returning a column or slice of a local #soa with inline columns (fixed array, fixed-capacity dynamic); heap-backed columns, dynamic slices and pointer-based views stay accepted |
| 2 | `return a[:]`, `return #soa[]P{...}`, `return &d[0]`, `return &d[1]` (parameter) (`test_issue_soa_slice_escape`) | same | reject slices of inline local #soa values, #soa compound literals, and `#soa^` pointers made from a local/parameter #soa header (the pointer keeps the header address, not just the column data) |
| 3 | `_ = &s[0].v` (`test_issue_soa_split_address`) | `&` of a `#soa_split` field was accepted | reject it: a split field spans several columns and has no address; the same for the `#soa` view of one, and for a split view whose base is not addressable |

The three directories now reject like the oracle. e2e: `soa_column_escape`,
`soa_slice_escape`, `soa_split_address`.

Remaining: the escape check covers the #soa shapes above; plain
pointer/slice returns are still not diagnosed. As before, a block stops at
its first error, so odinc reports fewer errors than the oracle for the same
file (the same statements are rejected).

### Round 51 (merged internal suite: clean check, first full build and run)

The merged `tests/internal` program (382 tests, 111 files) now checks clean
and builds end to end; before this round it had 14 check errors and then a
series of runtime crashes. Every cause below was minimized against the oracle
(which accepts every repro) and carries an e2e regression.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 131 | `for x, i in a[1]` with `a: #soa[dynamic][4]int` | the range lowering dereferenced `__iter_` whenever the iterated expression indexed an `#soa` base, but `__iter_` only holds an address when the loop iterates by address (it holds the value for a plain array element) | `len` and the element access dereference only `iter_by_addr`; `make_len` lost its separate `soa_ptr` parameter |
| 132 | `transmute(BF)x` of a `bit_field u32` in a program that also has `#soa` types | the post-check aggregate size fixpoint (for unions/generics/soa) re-laid out EVERY complete struct as an ordinary struct; a bit_field's fields carry bit offsets, so it grew to the byte-packed size | the fixpoint skips `is_bit_field` structs |
| 133 | `Summed :: 1.5 + 1.5; len([Summed]u8{})` | the array-length evaluator only understood integral operands (it truncates each float operand), so a fractional intermediate failed even when the final value is integral | a floating-point fallback evaluation of the expression, accepted when the result is integral |
| 134 | `make_array(u8(7), 2)` with a file-level `make_array($N: int, v: int)` and a nested `make_array(x: $T, y: type_of(n))` | the explicit `$N: int` bound consumed a typed `u8` argument (the value 7 was read regardless of its type), then the filtered call was one argument short | a `$` integer bound only consumes an untyped constant (integer, rune, integral float) or a value of exactly the parameter type |
| 135 | `group :: proc{proc_type, proc_value}` with `group([]int)`, `proc_type :: proc($T: typeid/[]$E)` | the list of arguments consumed as explicit type arguments was kept for the LAST candidate tried, not the winning one, so a winning candidate that consumed an argument kept it in the call | the consumed list is saved with the best candidate |
| 136 | `group :: proc{foo_concrete, foo_impossible}` called with a polymorphic proc value for a `$less: proc(...)` parameter | a procedure variable was accepted for a `$` parameter (the reference requires a constant) | a `$` proc-typed parameter rejects non-`Proc_Value` arguments |
| 137 | `c_va_arg(&list, f16)` | the float branch of `c_va_arg` left its `done` label unbound (assert at emission), and the f16 bits were lost to the offset bookkeeping | bind the label, park the f16 bits in a temp, and restore them as the result |
| 138 | `min(i64) / -1`, `%% -1`, `min(i32)` lanes | `idiv` raises #DE for the one overflowing case; the reference wraps. Lane-wise signed division also treated zero-extended lanes as unsigned, the floored-modulo adjust clobbered the operand base register and RAX, and unsigned `%%` applied the signed floor adjust | a divisor of -1 is handled by negation (or a zero remainder) in every division path, lanes are sign-extended first, the adjust uses R11 and preserves RAX, and the scalar/lane floor adjust is signed-only |
| 139 | `simd_select(bmask, fx, fy)` with `bmask: #simd[4]b32` | the selection was byte-wise; a b32 mask lane has only its low byte set, so lanes were mixed from both operands | select whole lanes, testing each mask lane as a whole |
| 140 | `simd.sqrt(v)`, `simd.neg(v)` | `sqrt` gave a non-float operand the type f64 (so a vector call returned f64), the vector `.Sqrt` case had no per-lane lowering, and `simd_neg` had no intrinsic handler | keep the vector type, lower `.Sqrt` per lane for simd/array/matrix, lower `simd_neg` to unary negation |
| 141 | `g_arr + bump_arr()`, `g_big == bump(&g_big)` | an aggregate binary operand kept the ADDRESS of the left operand across the right operand's evaluation, so a right-hand call mutating the left's storage changed the already-read value | aggregate binary/equality paths snapshot the left value into a frame temp before evaluating the right |
| 142 | `m[0], _ = b, large_bump(&b)` | a map target of a multi-assignment has no cell before its key exists: the pre-computed address was nil and the store crashed | the lookup inserts a zero entry for a missing key (bounded retry, refreshing the header copy) |
| 143 | `v, a = a, b` with `v: any` | the implicit `any` conversion aliased the source lvalue, so later writes to it changed what `v` saw; the reference copies each right-hand side first | inside a multi-assignment the conversion boxes a copy |
| 144 | `named(b = note(1), a = note(2))` | arguments were evaluated in parameter order | the checked call records the source order of its slots (`arg_order`) and the emitter stages them in that order |
| 145 | `type_enum_is_contiguous(enum{A=1, B=3})` | anonymous enums were never found (their members live in `anon_enum_members`), values were ordered as unsigned (negatives), and duplicates/gaps were not distinguished | anonymous members are read, values are ordered by the backing type's signedness, and only gaps (>1) reject |
| 146 | `for e in E.A ..= .C` with another enum of the same member names in scope | the range's two bounds were declared as separate statements, so the selector bound was resolved alone | both bounds are declared together and the selector takes the other bound's type |
| 147 | `@(deferred_out_by_ptr=release)` | the deferred call was queued only for `Out`/`In_Out` and only for scalar or sret results; a `deferred_proc` index of 0 was treated as unset by both reachability walks | all by-pointer kinds are wired, the deferred call is staged for aggregate results, and index 0 is a valid target |

Remaining under odinc in the merged program (the reference fails only
`test_type_info_subtype_records`, and odinc fails it too):

- `test_intrinsic_integer_to`-adjacent proc-group preference with `$` parameters: `test_proc_group_constant_parameter` and its variants, `test_proc_group_polymorphic_precedence`, `test_proc_group_type_and_value_parameters`;
- `test_rvo_declaration_value`: `@(align=64)` on a local is not represented;
- `test_type_inference_of_polymorphic_types_from_later_arguments`;
- `simd_x86_intrinsic_signatures`: `llvm.x86.sse2.*` conversions such as `cvtsd2ss` are not lowered;
- union constant tests (`union_constant_as_a_global_initializer`, `union_const_access`, `nested_union_implicit_cast`, `union_named_constants`, `union_static_and_rodata`), `test_variable_align` (`@(align)` on locals), `test_volatile_load_in_any`, `compare_constant_nans_f64` and one expectation of `test_type_info_subtype_base_chains` (see round 52).

### Round 52 (#soa runtime representation, part 3: swizzle compound assignment, cached field-size tables)

The round-51 leftovers in the #soa representation cluster, plus the crash
that stopped the merged program partway through. Each fix carries an e2e
regression.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 1 | `a.xxy += {10, 20, 30}`, `b.yx -= {10, 20}` (`test_swizzle_compound_assign_repeated`, `_large`) | a compound assignment to a multi-lane swizzle went through one address; for non-contiguous or repeated lanes `emit_lvalue_addr` returns the swizzle's value temp, so the read-modify-write updated the temp and nothing was stored | desugar any multi-lane swizzle compound assignment in sema to the plain assignment `x.s = x.s op y` (the scatter path already implements it; last occurrence wins), broadcasting the scalar right-hand side like the binary checker |
| 2 | `z := e.wzyx + 100` | a swizzle operand consumed the destination hint meant for the enclosing array binary and marked it used, so the assignment stored the swizzle value and dropped the sum | `emit_array_binary` clears the hint while it evaluates its operands, like `emit_simd_binary` |
| 3 | `intrinsics.type_soa_field_sizes(#soa[dynamic]T) == intrinsics.type_soa_field_sizes(#soa[]T)` (`test_soa_field_sizes`) | the intrinsic materialized a fresh array literal on every call; the reference returns one cached table per element type | intern the table as an anonymous global keyed by the element type's canonical name and return its address |
| 4 | `s[0], s[1] = s[1], s[0]` with `s: #soa[2]Large` (`multi_assign_large_other_targets`) | a multi-leaf #soa element target has no single address (its lvalue is a gather temp); the multi-assignment stored only the temp | scatter the temp back to the leaf columns after the store, in both the multi-call and the plain multi-assignment paths |
| 5 | `runtime.type_table[0]`, `runtime.__type_info_of` of an unknown id (crash in `test_type_info_subtype_base_chains`) | the `$type_table` global search stopped one index short (`0 ..< len-11` never reaches the last start), so the runtime type table was never initialized; the dense-table lookup also indexed an out-of-range id unchecked | search the full range, bounds-check the runtime id and fall back to `type_table[0]` like the reference, and give entry 0 a valid zeroed `Type_Info` when the type has none |

`test_soa_split_arithmetic`, `test_soa_split_constants_and_conversions` and
`test_soa_split_fields` already pass on this main (the round-51 list was
stale). The merged program now runs to completion without crashing:
`test_soa_field_sizes`, every `test_soa_split*` and `test_swizzle*` group and
`multi_assign_large_other_targets` pass. `test_type_info_subtype_base_chains`
no longer crashes but keeps one failing expectation (`type_table[0]` is the
type at id 0, `u0`, so its variant is not nil). Newly reachable pre-existing
failures beyond the round-51 list: `union_*` constant tests,
`test_variable_align` (`@(align)` on locals, the same category as
`test_rvo_declaration_value`), `test_volatile_load_in_any` and
`compare_constant_nans_f64`.
### Round 52 (tests/issues re-triage, 2026-12-21)

All 284 directories were re-run with the documented merge method on main at
`312f236`, then again after the fixes below. The new table is
`docs/sweep_round52.tsv`: **162 PASS, 103 PASS (both reject), 10 ORACLE_FAIL,
8 SKIP, 1 DIFF** (round 49: 159/96/17/8/2 plus 2 OUR_BUILD_FAIL).

Reclassified to PASS by the round 50/51 work (verified by the re-run):

- `test_issue_7662` (OUR_BUILD_FAIL -> PASS): the `debug_trap` intrinsic is
  implemented (`355a4f4`).
- `test_issue_8819` (OUR_BUILD_FAIL -> PASS): a defer reachable through an
  or-exit is not unreachable (`beaff70`). Both binaries then die with SIGILL on
  the same test, which is a match, not a fix of the test.
- `test_issue_7817` (DIFF -> PASS): both merged test binaries now print
  `PASSED 2` and exit 0.
- ORACLE_FAIL -> PASS (both reject): `test_issue_2221_errors`,
  `test_issue_6240` (fixed below), `test_issue_6401`,
  `test_issue_atomic_errors`, `test_issue_soa_column_escape`,
  `test_issue_soa_slice_escape`, `test_issue_soa_split_address`.

Regression found and fixed: `test_issue_5318` went PASS -> OUR_BUILD_FAIL after
`a060f75` (a `$f: proc(...)` parameter rejects anything that is not a
`.Proc_Value` checked expression, but a nested procedure declaration is
referenced through a `.Local` slot). Fixed in `3470ed0`: a local slot whose
position and name match a hoisted nested procedure is a constant; a procedure
variable is still rejected. e2e: `nested_proc_const_poly_arg`,
`poly_proc_var_not_constant`.

Fixed this round:

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 148 | `A :: struct($N: int) where N > 0`, then `a: A(0)` | struct/union `where` clauses were parsed but dropped: the AST had no field for them and generic type instantiation never evaluated them | lower the clause into the AST and the generic template info, and evaluate it per instantiation with the arguments substituted (trusted expression shapes only, like the procedure call path); a false clause is an error. e2e: `generic_struct_where_false`, `generic_struct_where_true` |
| 149 | `bar :: proc(b: $B/bit_set[0 ..< asdf]) {}`; `bar(bit_set[0 ..< 1]{})` (`test_issue_6240`) | `infer_poly_from_type`'s Bit_Set case ignored the interval expressions, so an undeclared bound was never resolved and a mismatched range was never compared | when the bounds name no polymorphic parameter, resolve the constraint and require the argument's element and interval to match. e2e: `poly_bitset_constraint_range` |

Remaining ORACLE_FAIL (10): odinc accepts, the oracle rejects. None of them is
the reverse (the oracle accepting what odinc rejects), so none is a build gap:

- the diagnostic exists but is only reached under `ODINC_DEBUG_FULL_CHECK=1`:
  the bodies are unreachable in the merged harness and odinc checks only
  reachable procedures - `test_issue_7938`, `test_issue_8074`,
  `test_issue_8097`, `test_issue_asm_clobber_pinned_output`,
  `test_issue_bit_field_tag_identity`, `test_issue_ellipsis_type_call`,
  `test_issue_type_info_variant_shim_duplicate`;
- demand-driven by design: `test_issue_7598_all_entities_checked` (the invalid
  declarations sit in procedures nothing calls);
- layout order: `test_issue_7502_cycle` (the where clause is
  `size_of(T) > 0` on a struct whose layout is mid-cycle in the oracle, which
  evaluates it to false; odinc completes the pointer-holding struct's layout
  first, so the clause holds);
- missing diagnostic: `test_issue_7947` (an unspecialized polymorphic
  procedure literal is accepted).

Remaining DIFF (1): `test_issue_udivmod128_zero_divisor` - non-defect: integer
division by zero is undefined; odinc's `div` traps with SIGFPE, the oracle's
`ud2` with SIGILL.

Remaining SKIP (8): `test_issue_4273` (needs a shared library plus separate
modules), `test_issue_7442`, `test_issue_7547`, `test_issue_7562`,
`test_issue_cstring_hasher_no_crt` (Windows-only sources), and
`test_paths_identity`, `test_paths_needed`, `test_paths_sandbox` (the official
driver builds several packages with symlink/sandbox flags).

Also found while triaging (not fixed): a **global** const whose initializer is a
generic type instantiation that fails to resolve is silently dropped - with
`A :: struct($N: int) where N > 0`, `Y :: A(0)` is accepted (and so is
`Y :: A("x")`), while the same instantiations in a body are rejected. The alias
resolution loop retries speculatively and discards the diagnostics, and no
final pass reports unresolved alias candidates. Using `Y` later fails with
"undeclared identifier" instead.
### Round 52 (merged internal suite: exact constant arithmetic, uint)

The exact constant arithmetic cluster and the `uint`/`u64` conflation are
fixed. The merged program now fails 15 test groups (was 23), none of them
from this cluster; the reference fails 1, `test_type_info_subtype_records`,
which odinc fails too. The run still crashes in the `#soa` family
(`test_soa_split_fields`), so the remaining `#soa` groups are listed from the
single-file runs.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 152 | `f64(13178926230986450909076205558044537159093795760067206394393)` (also the 309-digit max-f64 literal) | an integer literal past 128 bits was saturated to `max(u128)` and converted from that, so it became `3.4e38` | the literal scanner re-reads the exact digits into a `big.Int` when the value overflows and stores the correctly rounded f64 on the token (`ast.Expr.float_value`); the overflow conversion paths use it |
| 153 | `0.1 + 0.2i + 0.2 + 0.1i == 0.3 + 0.3i`, `(0.1+0i) * 3 == 0.3+0i`, `(0.3+0.6i) / 3 == 0.1+0.2i` | complex/quaternion components were folded in f64; the exact rational machinery only covered the real component of plain floats | `Const_Value` carries an exact rational per component (`imag_exact`, `j_exact`, `k_exact`); component add/sub/mul/div, equality and the `real`/`imag`/`jmag`/`kmag` accessors use them, and a conversion to a concrete complex type rounds each component once and drops exactness |
| 154 | `jmag(3j)`, `kmag(3k)`, `jmag(3i)` | the direct emitter placed an imaginary literal at `(or_index+1)` components, a complex layout, but a quaternion is stored `[i, j, k, real]`; `jmag`/`kmag` of a complex read past its two lanes | quaternion imaginary literals use `or_index` as the lane; `jmag`/`kmag` of a complex answer zero |
| 155 | `typeid_of(intrinsics.type_integer_to_signed(uint)) == typeid_of(int)` | `uint` was the `u64` type ID in the builtin table, so the platform-sized pair mapped to `i64`/`u64` | `uint` is its own builtin type (kind `U64`, 8 bytes, appended after `c_va_list`); the integer-to-unsigned/signed intrinsics map `int`↔`uint` for the platform pair and `i64`↔`u64` for the fixed-width one |

e2e regressions: `big_integer_literal_to_f64`,
`exact_complex_quaternion_folding`, `uint_distinct_from_u64` (and
`type_intrinsic_conversions` updated to compare `uint` with `uint`).


### Round 53 (merged internal suite: @(align=N) storage, union constants)

`@(align=N)` now places globals, static/thread-local locals and SSA allocas at
their declared alignment, the union constant cluster is fixed, NaN ordered
comparisons are false, a load intrinsic's result is a value (not a place), and
`type_table[0]` is the invalid `Type_Info`: the merged `tests/internal`
program's failing groups dropped from 10 to **1 - `test_type_info_subtype_records`,
the same group the reference fails**. Full internal-suite parity.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 156 | `@(align=4096) g: [64]u8`, `@(align=32, thread_local) g_tls: int` | `@(align=N)` on a package-level variable was parsed and dropped: `Global_Decl` had no field for it, so neither the storage alignment nor the TLS template layout saw it | `Global_Decl.align_expr` (one lowered copy per declared name) is evaluated by the checker into `checked.Global.align`; the x64 global/TLS layout uses the raised alignment, the TLS block alignment includes it, and the value is carried by the package interface and the checked-program serialization |
| 157 | the same global | even with an aligned offset inside `.data`, the section base was only page aligned by accident of the image layout | the driver reports the largest `.rodata`/`.data` alignment to the linker: the static linker aligns the segment virtual addresses (free), the dynamic linker solves `(DYNAMIC_BASE + data_off) % align == 0` for its identity offset/vaddr mapping and accounts for archive section alignments |
| 158 | `@(static, align=256) s: int`, `@(thread_local, align=128) tl: int` | a static local's storage is a synthesized backing global, created by `register_static_local` without the declaration's alignment | the backing global carries `checked.Local.align` |
| 159 | `@(align=512) x: int` under `-backend:ssa` | the SSA backend's frame allocas were built with `align_of(type)` only; its frame allocator (slot coloring, over-aligned prologue) already reads the alloca alignment | `alloca_aligned` raises the alloca's alignment from `checked.Local.align` for both scalar and padded aggregate locals |
| 160 | `@(align=3) x: int` | `eval_local_align` reported the diagnostic but never marked the check failed, so the diagnostic was discarded and the alignment silently ignored | mark the checker failed (`c.ok = false`) for an invalid alignment, like the reference's error |
e2e regressions: `global_align_attribute`, `local_align_attribute_ssa`,
`global_align_not_power_of_two`, `local_align_not_power_of_two`.

| # | repro | root cause | fix |
| 161 | `Av: A: Bv` with `Bv: B: Cv` (`nested_union_implicit_cast`) | `const_value_with_declared_type` relabeled a union constant of a variant type as the declared union whenever both were unions, keeping the variant's byte image: the payload tag stayed at the inner union's tag offset and the outer tag read as nil | the same-kind relabel requires equal sizes and excludes unions, so the declared aggregate is built by `const_eval_aggregate_into` (which selects the variant and writes the outer tag) |
| 162 | `Y : [E]A : {.y = true}`, `Z : [E]A : {.y = B(C{})}`, `[dynamic; 1]Outer{0 = Inner(.a)}` (`union_const_access`, `union_named_constants`) | constant array/SIMD/struct-literal elements were written with `write_const_value_bytes`, which stores the scalar payload without building the target aggregate, so a union element never got its variant tag | `const_eval_slot_into` evaluates each element and, when it implicitly converts to an aggregate target, builds the target image with `const_eval_aggregate_into`; descriptor-bearing results are rejected so materialization re-checks the declaration |
| 163 | `GS := U_G("hello")`, `GS2 := GS_CONST` with `GS_CONST :: U_G("hello")` (`union_constant_as_a_global_initializer`) | the byte-image shortcut in `const_eval_aggregate_into` copied a union constant's image without its runtime init descriptors (only `Ident` sources carried them); a string payload was left as a stale integer | for union targets containing pointers the aggregate path is retried first (rolled back to the byte image on failure) and the shortcut is never taken inside that retry; the Ident re-check also accepts `Call` initializers |
| 164 | `@(static) s_str: VSS = "xy"` vs `s: VSS = "xy"` (`union_static_and_rodata`) | identical string literals were emitted as separate rodata blobs, so the static's string payload and the runtime literal had different data pointers | `rodata_string` interns NUL-terminated string blobs in rodata (two NULs emitted so UTF-16 data shares the same blob); every string emission site (literals, caller locations, global init descriptors) uses it |
| 167 | `NaN <= NaN`, `NaN >= NaN` (`compare_constant_nans_f64`) | the exact float comparison has no rational for a NaN, so the f64 fallback decided the order and answered `cmp == 0` - the same value as "equal" | NaN is unordered: every ordered comparison (`<`, `<=`, `>`, `>=`) is false for a NaN operand |
| 168 | `intrinsics.volatile_load(p)` boxed into `any` (`test_volatile_load_in_any`) | the load's `Deref` result was treated as a place, so boxing the aggregate into `any` aliased the memory the load read from instead of copying | `checked.Expr.is_load_result` marks a load intrinsic's deref result: it is not an lvalue (no assign/address), and boxing copies it (direct: temp store; SSA: blit into a fresh alloca) |
| 169 | `type_table[0]` (`test_type_info_subtype_base_chains`) | type id 0 was described with a `Type_Info_Integer` variant (printed `u0`) instead of the invalid type's zeroed entry | `ti_variant_struct` returns `INVALID` for the invalid type, so entry 0 is the zeroed `Type_Info` with a nil variant, like the reference |

e2e regressions: `union_constant_declared_type`,
`union_aggregate_constants`, `union_string_global_initializer`,
`static_union_string_pointer`, `constant_nan_ordered_comparison`,
`any_load_intrinsic_copies`, `any_load_intrinsic_copies_ssa`,
`type_table_zero_variant_nil`.
### Round 53 (tests/issues residuals: poly procedure literals, failing global const instantiations, the 7502 cycle)

Re-triaged with the oracle on main `6a4fb02` and re-run through the merge
harness for the affected directories:

| dir | round 52 | round 53 |
| --- | --- | --- |
| `test_issue_7947` | ORACLE_FAIL (odinc accepts) | **PASS (both reject)** |
| `test_issue_7502_cycle` | ORACLE_FAIL | ORACLE_FAIL (not fixed, see below) |

A full re-run with fresh merges against the current Odin checkout
(`docs/sweep_round53.tsv`) is 161 PASS, 104 PASS (both reject), 9 ORACLE_FAIL,
1 OUR_BUILD_FAIL, 8 SKIP, 1 DIFF. Apart from `test_issue_7947`, the only entry
that differs from the round-52 table is `test_pr_7848` (PASS -> OUR_BUILD_FAIL,
`no overload of '__pkg42$err_conv' accepts 1 argument(s)`): it is not a
regression of this round - the same merged source fails identically with the
main binary, while the oracle builds it. The round-52 sweep had reused a
cached merge of an older checkout state for it.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 165 | `(proc($T: typeid, x: T) -> T { return x })(int, 42)` (`test_issue_7947`) | an anonymous procedure literal is hoisted as `__odinc_literal_<hash>_<counter>` and treated like any generic template, so it specialized on demand. The reference never lets a literal declare its own polymorphic parameters: only a named declaration is a specialization template (`check_proc_info` rejects `is_polymorphic && !is_poly_specialized` with an empty name). | in the template scan, a `__odinc_literal_` procedure whose parameter list declares `$` parameters reports `Unspecialized polymorphic procedure literal` at the `proc` token. Bare references to an enclosing procedure's parameters are not declarations, so a literal inside a generic procedure stays valid. e2e: `poly_proc_literal_unspecialized`, `poly_proc_literal_enclosing_param`, `poly_named_nested_proc_specialized` |
| 166 | `A :: struct($N: int) where N > 0`; `Y :: A(0)` as a global const | alias candidates are resolved speculatively with scratch diagnostics, and every attempt is discarded: when the instantiation fails the constant is left unresolved with no diagnostic, and no final pass reported it. Using `Y` then failed the check with no diagnostic at all (`semantic check failed without a diagnostic`), or with `undeclared identifier` in other contexts; `Y :: A("x")` was accepted silently. | after the last alias retry (layouts are final by then), each still-unresolved candidate of an active `when` branch is re-evaluated and the diagnostics it produces are reported. e2e: `global_const_failed_generic_where`, `global_const_failed_generic_arg`, `global_const_generic_instantiation` |

#### `test_issue_7502_cycle`: why the oracle's ordering is not reproduced

The test declares, inside a procedure, `View :: struct { name: string, ctx: ^Context }`
first and `Context :: struct { views: Array(View, 33) }` second, where
`Array :: struct($T: typeid, $N: int) where size_of(T) > 0, N > 0`. The oracle
reports `'where' clause evaluated to false` (for `size_of(View)` = 0) and
`Illegal type declaration cycle of View`.

The reference checker is eager and recursive: checking `View`'s field
`^Context` checks `Context`'s declaration, whose `Array(View, 33)` evaluates
the `where` clause while `View` is still mid-check, so `size_of(View)` is 0.
odinc's layout is a demand-driven fixpoint: laying out `View` never forces
`Context` (a pointer does not need a complete pointee - `struct_dependencies_ready`
returns true for `.Pointer`), `View` completes at 24 bytes, and the fixpoint's
next pass resolves `Array(View, 33)` with `size_of(View) = 24`; the failed
speculative attempts discard their diagnostics by design.

This oracle behavior is itself order-dependent: with `Context` declared before
`View` the oracle accepts the same program (verified), because checking
`Context` first completes `View` from inside the `where` evaluation. Matching
it would require two foundational changes: pointer fields forcing their
pointee's layout eagerly (like the reference's check-on-reference, which would
also turn legal pointer cycles such as `Node :: struct { next: ^Node }` into
layout recursion), and a `where`-clause failure observed during a cycle to be
permanent instead of retried once the layout completes. Both would undo the
fixpoint's documented repairs (stale unions, fixed-capacity dynamic arrays,
`#soa` rebuilds, generic instantiations frozen mid-layout) for an oracle
outcome that depends on declaration order, so it is left as is.


### Round 54 (operand modes and a direct-emitter switch tag; `test_pr_7848` restored to PASS)

The `tests/issues` sweep is back to **162 PASS / 104 PASS (both reject) / 9
ORACLE_FAIL / 8 SKIP / 1 DIFF** with **0 OUR_BUILD_FAIL**: round 52's PASS for
`test_pr_7848` had reused a cached merge, and round 53's fresh merge exposed a
real build failure which is now fixed and re-verified (odinc builds, the
oracle builds, both binaries run with byte-identical output). The remaining
non-PASS entries are unchanged and documented above (checking-mode differences,
the declaration-order-dependent 7502 cycle, environment SKIPs, the UB DIFF).

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 170 | `conv(two()) or_return` where `two() -> ([]byte, E)` and `conv` is a group `{plain(err: E), poly(v: $T, err: E)}` (`test_pr_7848`, `core:encoding/cbor`'s `err_conv`) | a multi-return call argument spreads into one argument per result, but the template trial that ranks polymorphic group members against plain ones built its probe list with one entry per AST argument: the 2-value call looked like 1 argument, so a 1-parameter plain member scored as exact, beat the template, and overload scoring then had only plain members | the plain-member probe expands multi-return call arguments into one probe entry per result (the same rule as the overload scoring), so the polymorphic member is kept |
| 171 | `U :: union { i64, bool }`; `switch x in v { case bool: switch x { case true: ... case false: ... } }` - the cbor encode of a decoded `\xf4` emitted `\xf5` | the switch tag was stored into an 8-byte temp at its real width (1 byte for `bool`) but reloaded with a raw 64-bit load for the truthiness test, so 7 uninitialized stack bytes were part of the payload: `false` matched `true` whenever the stale bytes were non-zero (context-dependent) | the tag is reloaded at `types.size_of(tag.type)` (`movzx` m8/m16, `mov` r32/r64) before the truthiness test. The official `core:encoding/cbor` merged suite now passes 82/82, identical to the oracle (it previously failed `test_encode_simples` and `test_review_appendix_a_scalars`) |
| 172 | `f().a = 5`, `&f().a`, `f()[0] = 5`, `f().v.xy = 5`, `volatile_load(p).a = 5` (oracle rejects; odinc accepted) | `is_lvalue` treated every `Field`/`Index`/`Swizzle` as a place without looking at its base: selecting out of an rvalue (call result, load result) is a value | `is_lvalue` recurses through the checked tree (`is_place`) like the reference's operand modes; map targets now match the oracle's two diagnostics (`Cannot assign to the value of a map ...`, `Cannot assign to struct field ... in map`); slice fields, pointer fields, `^S`-returning calls, map index assignment and `&f().sl[0]` stay legal (oracle-verified). Slicing an rvalue array (`f().s[0:2]`) is rejected too |
| 173 | `d.len = 5`, `x := d.len`, `d.data`, `d.cap` on `[dynamic]T`; `.allocator` on `[dynamic; N]T` | odinc exposed the dynamic array's internal fields as pseudo-fields; the oracle exposes only `.allocator`, and only on true dynamic arrays (not fixed-capacity) | the field set matches the oracle: only `.allocator` (read/assign) on `[dynamic]T` and `^[dynamic]T`, plus map `.allocator`; `data`/`len`/`cap` and fixed-cap `.allocator` are rejected |
| 174 | `sv[0] = 1`, `sv[0] += 1`, `&sv[0]`, `v.x = 1`, `&v.xy` on `#simd` values | `#simd` lanes were treated as addressable storage | lanes are not places: every write/address form is rejected (oracle accept/reject parity; reads remain accepted, a deliberate divergence - the oracle rejects lane reads too with a `simd.extract` suggestion, which would make the SIMD backend untestable from source), matrix indexing/assignment and `[^]#simd` assignment stay legal |

e2e regressions: `proc_group_multi_return_expansion`,
`bool_switch_tag_load_width` (+ `_ssa`), `rvalue_field_assign`,
`rvalue_nested_field_assign`, `rvalue_field_address`, `rvalue_index_assign`,
`rvalue_array_field_index_assign`, `rvalue_map_field_index_assign`,
`rvalue_swizzle_assign`, `swizzle_multilane_address`, `rvalue_array_slice`,
`load_intrinsic_field_assign`, `load_intrinsic_index_assign`,
`load_intrinsic_field_address`, `rvalue_selection_legal`,
`simd_index_assign`, `simd_index_compound_assign`, `simd_index_address`,
`simd_pointer_index_assign`, `simd_field_assign`,
`simd_field_compound_assign`, `simd_swizzle_assign`, `simd_field_address`,
`simd_lane_reads`, `dynamic_array_len_assign`, `dynamic_array_cap_assign`,
`dynamic_array_data_assign`, `dynamic_array_allocator_field`.

### Round 55 (multi-package recipes: symlinked paths, sandbox roots)

The `tests/issues` sweep had 8 SKIP entries: 4 directories whose sources are
Windows-only (they stay SKIP on Linux) and 4 multi-package scenario
directories with no top-level `.odin` files, which the official
`tests/issues/run.sh` exercises with per-directory recipes
(`test_paths_identity`, `test_paths_needed`, `test_issue_4273`,
`test_paths_sandbox`). `tools/sweep_issues.py` is now the committed sweep
runner: it keeps the merged-file method for ordinary directories and runs a
recipe for the multi-package ones, so they get a real classification:

| directory | before | after |
| --- | --- | --- |
| `test_paths_identity` | SKIP | **PASS** |
| `test_paths_sandbox` | SKIP | **PASS** |
| `test_paths_needed` | SKIP | **PASS** (after shared-library output landed) |
| `test_issue_4273` | SKIP | **PASS** (after shared-library output landed) |

The full sweep is `docs/sweep_round55.tsv`: **167 PASS, 104 PASS (both
reject), 9 ORACLE_FAIL, 4 SKIP, 0 BLOCKED, 0 DIFF** (round 54: 162/104/9/8/1).
The two recipe BLOCKEDs were later closed by shared-library output
(`-build-mode:dll`, `docs/shared_library_output.md`): both recipes PASS now.
The final table was re-run on the merged tree: the round-54 DIFF
(`test_issue_udivmod128_zero_divisor`) is a PASS now that integer division by
zero traps with `ud2` like the oracle.
The ordinary directories are unchanged; the four recipe directories moved
from SKIP as shown above. `--oracle` runs each recipe with the reference
compiler too, as a harness self-check (it passes for all four).

What the two runnable recipes required:

- `test_paths_identity` (symlinked package directories, `#load_directory`,
  reached paths):
  - import targets are canonicalized through symlinks: `import "../pkg"` and
    `import "../alias"` (a symlink to `pkg`) were loaded as two distinct
    packages (`cannot initialize '__pkg1$T' with '__pkg2$T'`);
  - the main package directory is the spelled directory of the entry file,
    not the real location of the file: `r4/d/f.odin` is a symlink to
    `r4/src/f.odin`, and its `import "helper"` must resolve to `r4/d/helper`;
  - the entry package may have any name: the recipe builds packages named
    `main`, `loaddir`, `helper` and `f` (the entry point is the `main`
    procedure); odinc rejected every non-`main` name.
- `test_paths_sandbox` (`-sandbox-root`, `-collection`, `#load`/`#exists`
  through symlinked roots):
  - `#exists(path)` is implemented (bool constant; it was not lowered at
    all);
  - `#load`/`#load_directory`/`#exists` paths resolve `name:rest` library
    collections, including `-collection:name=dir` (previously only imports
    knew `core:`/`base:`/`vendor:`, and relative constant paths resolved
    against the process CWD);
  - `-sandbox-root:<dir>` confines every path directive and foreign import
    (`system:` libraries must be plain names), and requires the main package
    inside a root. The official openat2 walk is replaced by realpath
    canonicalization compared against the roots' spelled and real paths
    (documented in `src/sandbox/sandbox.odin`); all run.sh diagnostic counts
    match exactly (LOAD 8 outside + 1 NUL + 2 collection = 11 errors,
    FOREIGN 2 name + 1 outside, ROOTS 2 outside, MAIN 1);
  - a package with no procedures checks cleanly with `-no-entry-point` (it
    failed without a diagnostic: the reachability result is legitimately a
    nil slice for an empty package, which was mistaken for a failed deferred
    body).

The two blocked recipes need `-build-mode:dll` (shared-library output) and,
for `test_issue_4273`, `-use-separate-modules`. That is a real missing feature
of odinc, not an environment limitation: its direct emitter produces
position-dependent code and the built-in linker only writes executables.
Once shared-library output exists, `tools/sweep_issues.py`'s recipes are the
ready-made conformance tests. Note that odinc also emits no `$ORIGIN` RUNPATH,
so even the application half of `test_paths_needed` could not run the linked
executable without `LD_LIBRARY_PATH` today.

e2e regressions: `package_identity_symlink_import`,
`package_reached_through_symlink`, `entry_package_name`,
`empty_package_no_entry_point`, `exists_and_collection`,
`sandbox_root_inside`, `sandbox_root_outside`.

### Round 56 (shared-library output: the last two blocked recipes)

`-build-mode:dll` now produces a working ET_DYN shared object (see
`docs/shared_library_output.md`), dynamic executables get the reference's
default `$ORIGIN` `DT_RUNPATH`, and `-use-separate-modules` is accepted
(odinc's whole-program model already keeps each module's non-exported symbols
private). Both recipe directories that round 55 left BLOCKED now PASS under
`tools/sweep_issues.py`:

| directory | round 55 | round 56 |
| --- | --- | --- |
| `test_paths_needed` | BLOCKED (no shared-library output) | **PASS**: `DT_NEEDED names libtpneeded.so once` |
| `test_issue_4273` | BLOCKED (no shared-library output, no `-use-separate-modules`) | **PASS**: `no Odin :: symbols in the shared library or the executable` |

The `tests/issues` classification is therefore **167 PASS, 104 PASS (both
reject), 9 ORACLE_FAIL, 4 SKIP, 0 BLOCKED** (the four SKIPs are the
Windows-only directories).

e2e regressions: `shared_library_export_init` (an exported library procedure
sees `@(init)`-initialized state, and the app finds the library through
`$ORIGIN`), `shared_library_no_rpath`.

### Round 57 (entry-package full check; forced local constants)

8 of the 9 remaining ORACLE_FAILs are closed; `test_issue_7502_cycle` is the
sole remaining one (its oracle outcome is declaration-order-dependent - see
round 53 - and is deliberately not reproduced).

- **The entry package is checked whole by default.** A `full_entry_package`
  parameter seeds every procedure of the entry package in the AST-reach walk
  and the body-check queue (entry detection: package number <= 0, i.e. no
  `__pkgN$` prefix); imported packages stay reachable-only, and
  `ODINC_DEBUG_FULL_CHECK=1` keeps its stronger meaning (check everything).
  Dead entry procedures are checked but not emitted (hello/bst binaries
  byte-identical; bst and `core:slice`-import checks within ~0.1% noise).
  The checker session gains the flag (on-disk format v3; older sessions are
  rejected/re-validated rather than trusted). This flips
  `test_issue_7938`, `test_issue_8074`, `test_issue_8097`,
  `test_issue_asm_clobber_pinned_output`,
  `test_issue_bit_field_tag_identity`, `test_issue_ellipsis_type_call` and
  `test_issue_type_info_variant_shim_duplicate` to PASS (both reject) - the
  diagnostics already existed under full check. e2e:
  `check_dead_entry_proc_rejects`, `build_dead_entry_proc_rejected`,
  `dead_entry_proc_valid`.
- **Unused local constants are force-resolved.** Local `name :: expr`
  declarations are recorded during body checking and resolved with real
  diagnostics at the enclosing block/body end (all three body loops),
  mirroring the oracle: forward references to later local consts/types stay
  legal, inactive `when` branches are not checked, and unspecialized
  templates are unaffected. This flips
  `test_issue_7598_all_entities_checked` to PASS (both reject). e2e:
  `local_const_unused_undeclared`, `local_const_unused_div_zero`,
  `local_const_self_cycle`, `local_const_instantiated_generic`,
  `local_const_unused_valid`.

Final classification: **167 PASS, 112 PASS (both reject), 1 ORACLE_FAIL
(`test_issue_7502_cycle`), 4 SKIP (Windows-only), 0 BLOCKED, 0 DIFF** -
279/284 (98.2%) oracle agreement, 279/280 (99.6%) excluding the
Windows-only directories.

### Round 58 (conformance residuals; the #soa chained-swizzle regression)

A cluster of pre-existing accept/reject divergences surfaced by earlier
workstreams was closed (7 commits, e2e `poly_type_alias_dollar`,
`poly_literal_dollar_params`, `poly_duplicate_dollar_param`,
`poly_where_dollar`, `size_of_value_in_const`, `local_const_forward_nested_proc`,
`poly_default_dollar` and friends):

- a written `$T` in proc-type declarations, local procedure literals' own
  parameters, struct `where` clauses, and default values is rejected like the
  oracle (the oracle's rule: a written `$Name` reference is only legal where
  the name is declared by the enclosing scopes; bare `T` stays legal);
- a duplicate written `$T` anywhere in one parameter signature
  (`proc(x: $T, y: $T)`) is `Redeclaration`, while bare `T` references and
  grouped `x, y: $T` stay legal;
- `size_of`/`align_of` of a parameter or global inside a constant resolve
  (local variables stay rejected, like the oracle);
- a local constant may alias a nested procedure declared later in the same
  body (forward references resolve at body end).

Separately, origin-side commit `8f183cd` (multi-lane #soa swizzle store
scatter) had regressed `test_issue_7889` to a DIFF: a chained swizzle target
(`s[1].zyx.xy = {8, 9}`) wrote the outermost lanes at base columns instead of
the composed ones. Both backends skipped nested swizzle nodes when taking the
SOA location; they now flatten through the composed lanes (direct
`emit_soa_swizzle_store`, SSA `lower_soa_swizzle_store` - the SSA path had
silently fallen back to the direct emitter). e2e: `soa_chained_swizzle_store`,
`soa_chained_swizzle_store_ssa`. `test_issue_7889` and
`test_issue_swizzle_multi_assign` are PASS again, so the classification is
back to **167 PASS, 112 PASS (both reject), 1 ORACLE_FAIL, 4 SKIP, 0 DIFF**.

### Round 59 (local struct literals in generic bodies; polymorphic scope order; #soa multi-assignment swizzles)

Three accept/reject and miscompile residuals from earlier rounds were closed
(3 commits, e2e `local_struct_literal_in_generic`,
`local_struct_literal_in_generic_arity`, `poly_forward_ref_param`,
`poly_forward_ref_array_len`, `poly_scope_order`, `soa_multi_assign_swizzle`,
`soa_multi_assign_swizzle_ssa`):

- A struct literal naming a **local struct type of an instantiated generic
  body** (`S :: struct { ... }` then `s := S{}`) failed with `unknown struct
  type 'S$nested1'`: the literal-name path resolved against the type table
  only, where the nested template is not materialized yet. It now resolves
  like a type position (the shared `instantiate_nested_generic_name`):
  a bare nested generic template is instantiated with the in-scope
  substitutions, and a local alias chain (`_G :: S`) resolves its target
  through the same path (`const_decl_type_id`).
- A bare polymorphic name used **before its `$T` declaration point** in the
  same procedure signature (`f :: proc(x: Box(T), $T: typeid)`,
  `f :: proc(x: [N]int, $N: int)`, a default value, a proc-typed parameter)
  was accepted because the signature's substitutions are pushed for the whole
  signature; the reference resolves names left to right and reports
  `Undeclared name: T`. The signature is now walked in textual order
  (parameters, defaults, returns, where clause) tracking declared polymorphic
  names. A concrete same-named declaration in the surrounding scope still
  wins (the reference resolves `T :: int` over a later `$T`), names declared
  by an enclosing generic stay in scope, and nested procedures of a generic
  are validated when the enclosing template instantiates (deferred while it
  is unspecialized, like the reference).
- A **multi-assignment into an #soa element swizzle**
  (`s[1].xy, s[1].zx = s[1].zx, s[1].xy`) lost the store: the target's lvalue
  was the element's gather temp and the lanes were written into it (the
  multi-return path scattered the wrong byte range - a `zx` target even
  segfaulted). Each lane is now written to its real leaf column in the direct
  emitter: the element base and index are evaluated once in target order and
  the result temp's lanes are scattered per lane (a scalar returned into a
  multi-lane swizzle is replayed for every lane). The SSA backend still
  falls back to the direct emitter for these procedures (`element store
  through an #soa index`), so both build paths are covered through it.

The sweep classification is unchanged: **167 PASS, 112 PASS (both reject),
1 ORACLE_FAIL (`test_issue_7502_cycle`), 4 SKIP, 0 DIFF**.

### Round 62 (swizzle range iteration; oracle now at fbea30ba6)

A fresh sweep against the updated official checkout (`fbea30ba6`, 287
directories - upstream added `test_issue_7514`, `test_issue_lto_target_cpu`
and `test_issue_lto_unnamed_constants`, all PASS) found one drift:
`test_issue_1730` moved from PASS to OUR_BUILD_FAIL because the current
test ranges over a multi-lane array swizzle (`for l, i in ll.yz`).
`is_place` deliberately accepts a multi-lane swizzle (it is a legal
assignment target), so the range lowering synthesized `&ll.yz`, which the
address-of check rejects; the oracle materializes the swizzle value and
iterates the copy. A top-level multi-lane swizzle range now binds by value,
`for &l` gets the oracle's own "cannot be made addressable" diagnostic, and
the official directory passes again (e2e `swizzle_range_iter`,
`swizzle_range_iter_ssa`, `swizzle_range_iter_ref`,
`odinc_test_mode_issue_1730`).

The per-directory table is `docs/sweep_round62.tsv`: **170 PASS, 112 PASS
(both reject), 1 ORACLE_FAIL (`test_issue_7502_cycle`, declaration-order
dependent in the oracle), 4 SKIP (Windows-only), 0 DIFF**.
### Round 60 (M8.219: tests/internal subtype records)

`test_type_info_subtype_records` was the one merged-`tests/internal` group both
odinc and the reference failed, which read as "the test is wrong or both
compilers share a bug". It is neither. The official package passes the test
under the reference (`odin test tests/internal`: 390 tests, all successful),
and odinc now passes it too. In the merged harness the group's failure is one
merge artifact plus (for odinc) three real gaps:

- The harness merges the directory into `package main`, but the test asserts
  `named.pkg == "test_internal"` (`test_type_info_subtypes.odin:49`). The
  reference reports `"main"` there, so that assertion fails for every compiler
  in the merged program - it is not an oracle bug and not a test bug.
- odinc also left `Type_Info_Named.pkg` empty for every named type (line 49),
  the `Type_Info_Parameters.names` array all-empty for procedure types
  (line 98, `params.names[1] == "b"`), and gave a `#soa^#soa[]T` pointer the
  `Type_Info_Integer` variant instead of `Type_Info_Soa_Pointer` (line 134; the
  id printed as `u128` because a 16-byte integer variant was chosen).

Fixed in `src/backend/x64/module_emit.odin`: the Soa_Pointer kind maps to
`$Type_Info_Soa_Pointer` (and fills its `elem`), the parameter-name slice is
filled from `Proc_Data.param_names` (results keep empty names), and a named
type's `pkg` is the entry package's name (`types.Table.package_name`). Types
from imported packages keep a mangled `__pkgN$` name; the type table does not
know their package names yet, so they still report an empty `pkg`. e2e:
`type_info_subtype_records`.

With the fix, the subtype file merged alone reports exactly the reference's
single `pkg` failure. The whole merged program no longer checks clean under
odinc on the moved checkout (`fbea30ba6`) because of unrelated, pre-existing
failures: the swizzle-address error in `test_unroll.odin` (`xyzw.zyx` range), a
`#soa_split` field address in `test_soa_split.odin`, and a `len` on a bit-set
range in `test_bit_set_iteration.odin`. The `test_abs.odin` endian-float
"constant '' has no value" errors are a cascade from the first error, not a
separate failure (with `test_unroll.odin` excluded, `test_abs.odin` checks
clean). The official directory run under odinc also hits broader multi-file
package errors (e.g. `E$nested1` member lookups in `test_128.odin`) that the
merged single-file program does not.

### Round 61 (M8.221: the ABI conformance groups and identical-code folding)

The merged `tests/internal` program (112 files, 385 tests) now runs to
completion with exactly the reference's one failing group
(`test_type_info_subtype_records`, the merge artifact of round 60). The four
ABI conformance groups were the last real failures: `test_abi_scalars`,
`test_abi_arrays`, `test_abi_simd` and `test_abi_records` reported 48, 44, 24
and 102 mismatches, and after 145 tests the program segfaulted in
`set_insert_random_key_value` - the ABI groups had already corrupted the stack.

Root cause (not an ABI classifier bug): identical-code folding merged generic
specializations whose bodies differ only in a type-info reference.
`abi_fill($T)`, `abi_check($T)` and friends are byte-identical apart from the
`type_info_of(T)` displacement, and at fold time that field is still a
placeholder, so masked bytes, fixup shape and relocations all compared equal.
`fold.odin`'s equivalence key covered call/proc-value/hasher/memcmp/bounds/
helper fixups but not the fixup lists keyed by relocation index
(`ti_fixups`, `ti_table_relocs`, `map_info_fixups`, `map_cell_fixups`), so every
folded instance then used the representative's type information: a folded
`abi_fill` walked the representative's leaves - too few bytes for a larger type
(a `[2]int` filled only 2 of its 16 bytes when `i16` was the representative) and
too many for a smaller one (2 bytes into a 1-byte local), which is the stack
corruption that later crashed the map test.

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 75 | `fill :: #force_no_inline proc(p: ^$T) -> int { return type_info_of(T).size }` with `i16`, `u8`, `[2]int` | type-info relocations are patched after the fold, and their placeholder fields made distinct bodies look identical | every post-fold-patched relocation carries an identity tag (type info by type id, type table, map info, map cell) that the fold key and equality compare (`src/backend/x64/fold.odin`) |

`static_temp` references are already distinguished by their relocation addend,
and `@(rodata)` procedure references live outside procedure text (their callee
is never folded). e2e regressions:
`fold_keeps_type_info_specializations` (direct and SSA twin). The SSA backend
now passes the four ABI groups too; it still has pre-existing failures later in
the merged program (`modmod_*`, `pow_test`, deferred arguments, a swizzle
assign, a volatile load), which reproduce identically on the base commit's
compiler when run standalone and are unrelated to folding.

Other checks in this round: the official ABI corpus (`tests/abi`, 229 types,
generated with the oracle and linked against the clang-built C side) runs
229/229 under odinc; `odin test src/backend/x64` (137) and `src/sema` (57) and
`src/types` (21) pass; `src/ir` has one pre-existing failure
(`test_pair_values_differential`, `union_map_key_deep_equal`: the direct
backend returns 2, SSA 42 - unchanged from the base commit); the full e2e
suite is green.

### Round 62 (M8.224: the merged internal suite under SSA)

The merged `tests/internal` program (112 files, 385 tests) built with
`-backend:ssa` used to fail 14 groups; 12 of them now pass and only
`test_type_info_subtype_records` remains - the same package-name merge
artifact the direct backend fails. The groups and their root causes:

| group | root cause |
| --- | --- |
| `modmod_*` (5 groups) | `%%` lowered to a plain truncated remainder for signed integers (no floor adjustment) |
| `test_deferred_in_*`, `test_volatile_load_deferred_in` | deferred-argument capture copied only IR value-class arguments; an aggregate's `^T` address classed as `Int`, so the deferred call read the source object at scope exit |
| `test_evaluation_order_values_read_where_evaluated` | multi-valued return copied memory-class results after all operands were evaluated |
| `test_evaluation_order_left_to_right` | named arguments evaluated in parameter order instead of source order |
| `test_swizzle_assign_large_self` | swizzle scatter read the live source, so a self assignment saw its own writes |
| `pow_test` | `llvm.*.f16` intrinsics call the f32 libm function but were passed raw f16 bit patterns (now declined to the direct emitter) |

One caveat: the compiler's output is nondeterministic (identical builds give
different binaries; pre-existing, the SSA plan is stable but procedure order
or layout varies), and the merged SSA run intermittently fails
`test_wide_simd_target_features` in some of those layouts - at the base commit
`64d4e6a1` as well as on this branch, so it is a pre-existing latent bug, not
a regression of this round. All other groups pass in every build checked.

### Round 63 (re-run after the post-round-62 merges)

A full re-run of the 287 official `tests/issues` directories against oracle
`fbea30ba6` (same checkout), odinc at `8b82f41a`, with the committed runner
`tools/sweep_issues.py` (12 chunks, 6 at a time, `ODINC_NO_CACHE=1`). This is
the first sweep after the 64 commits merged since round 62 (types interning,
daemon request floor, deterministic output, cold-build and incremental work,
bit-set interning, ...).

| classification | round 62 | round 63 | delta |
| --- | --- | --- | --- |
| PASS | 170 | 170 | 0 |
| PASS (both reject) | 112 | 112 | 0 |
| ORACLE_FAIL | 1 | 1 | 0 |
| SKIP | 4 | 4 | 0 |
| BLOCKED | 0 | 0 | 0 |
| DIFF | 0 | 0 | 0 |
| OUR_BUILD_FAIL / FAIL | 0 | 0 | 0 |
| total directories | 287 | 287 | |

The per-directory table is `docs/sweep_round63.tsv`; it is identical to
`docs/sweep_round62.tsv` in every column except the scratch path inside the
ORACLE_FAIL detail string. The only non-PASS entries are the same as round 62:
`test_issue_7502_cycle` ORACLE_FAIL (`where` clause, declaration-order
dependent in the oracle) and the 4 Windows-only SKIPs (`test_issue_7442`,
`test_issue_7547`, `test_issue_7562`, `test_issue_cstring_hasher_no_crt`, all
filtered for linux/amd64).

The 4 multi-package recipe directories (`test_issue_4273`,
`test_paths_identity`, `test_paths_needed`, `test_paths_sandbox`) also pass
when the same recipe is run against the oracle itself (`--oracle` self-check),
so the harness is not the difference. There was no DIFF or BLOCKED entry to
investigate and no fix was needed in this round.

### Round 64 (re-verification at HEAD, 2026-12-23)

A full re-run of the 287 official `tests/issues` directories at HEAD
(`63132773`), after the 182 commits merged since round 63 (x64 encoder peephole
invariants, canonical image type ids, sema perf rounds, SSA codegen rounds,
...). odinc was built from this tree with `./build.sh`; the oracle is
`fbea30ba6` at `/home/yuzer/code/Odin`. Same method as round 63: the committed
runner `tools/sweep_issues.py` with `ODINC_NO_CACHE=1`, 12 chunks run 6 at a
time, scratch `/var/tmp/sweep_verify`, every compiler invocation capped with
`ulimit -v 8000000` and `timeout`.

| classification | round 62 | round 63 | round 64 | delta (64 vs 62) |
| --- | --- | --- | --- | --- |
| PASS | 170 | 170 | 170 | 0 |
| PASS (both reject) | 112 | 112 | 112 | 0 |
| ORACLE_FAIL | 1 | 1 | 1 | 0 |
| SKIP | 4 | 4 | 4 | 0 |
| BLOCKED | 0 | 0 | 0 | 0 |
| DIFF | 0 | 0 | 0 | 0 |
| OUR_BUILD_FAIL / FAIL | 0 | 0 | 0 | 0 |
| total directories | 287 | 287 | 287 | |

The per-directory table is `docs/sweep_round64.tsv`: name, mode, classification
and detail are identical to `docs/sweep_round62.tsv` after normalizing the
scratch path in the one ORACLE_FAIL detail string. The only non-PASS entries
remain `test_issue_7502_cycle` ORACLE_FAIL (a `where` clause; the oracle's
result is declaration-order dependent, see `docs/sweep_round62.tsv`) and the 4
Windows-only SKIPs (`test_issue_7442`, `test_issue_7547`, `test_issue_7562`,
`test_issue_cstring_hasher_no_crt`). The 4 multi-package recipe directories
(`test_issue_4273`, `test_paths_identity`, `test_paths_needed`,
`test_paths_sandbox`) pass their official run.sh recipes. There was no DIFF or
BLOCKED entry to investigate.

Re-checked at the same HEAD:

- `tests/abi` corpus: **229/229** tests pass (all tiers GNU/F16/I128/COMPLEX),
  and `com.odin` (C++ method ABI) **3/3** - see `docs/abi_round.md`.
- merged `tests/internal` (112 files, 385 tests): odinc and the oracle both
  report `FAILED 1 of 385` (`test_type_info_subtype_records`, the known
  package-name merge artifact), with byte-identical output.

Numbering note: round 63 was already recorded against `8b82f41a` before this
run, so this round records the re-verification at the later HEAD instead of
overwriting that entry.

### Round 65 (re-sweep; the min/max constant-conversion regression)

Full re-run of the 287 official `tests/issues` directories at HEAD (`7e41b65e`)
with the committed runner `tools/sweep_issues.py` (12 chunks, 2 at a time,
`ODINC_NO_CACHE=1`, scratch `/var/tmp/sweep_run`, capped with `ulimit -v
8000000` and `timeout`), odinc built from this tree with `./build.sh`, oracle
`fbea30ba6` at `/home/server/code/Odin`.

| classification | round 62 | round 65 | delta |
| --- | --- | --- | --- |
| PASS | 170 | 170 | 0 |
| PASS (both reject) | 112 | 112 | 0 |
| ORACLE_FAIL | 1 | 1 | 0 |
| SKIP | 4 | 4 | 0 |
| BLOCKED | 0 | 0 | 0 |
| DIFF | 0 | 0 | 0 |
| OUR_BUILD_FAIL / FAIL | 0 | 0 | 0 |
| total directories | 287 | 287 | |

The per-directory table is `docs/sweep_round65.tsv`; name, mode, classification
and detail are identical to `docs/sweep_round62.tsv` after normalizing the
scratch path in the one ORACLE_FAIL detail string (`test_issue_7502_cycle`,
declaration-order dependent in the oracle) and the 4 Windows-only SKIPs
(`test_issue_7442`, `test_issue_7547`, `test_issue_7562`,
`test_issue_cstring_hasher_no_crt`). No DIFF, BLOCKED or FAIL entry appeared,
so no `tests/issues` directory regressed and none moved to PASS.

The merged `tests/internal` program did regress and is fixed here. At round 64
it built and ran with the single known `test_type_info_subtype_records`
failure; at this HEAD odinc rejected it with 98 errors (96 `constant '' has no
value` plus 2 `argument 2 to 'is_aligned' has type int, expected uintptr`),
while the oracle still built it. Minimized from the merged file (bisected down
to `test_abs.odin` + `test_variable_align.odin`, then to the source below) and
bisected in the compiler history to `711d8444` ("types, sema: uintptr is its
own type"):

| # | repro | root cause | fix |
| --- | --- | --- | --- |
| 76 | `f :: proc(a: uintptr); f(max(64, align_of(u8)))`; also `is_aligned(&x, max(64, align_of(T)))` and, as a cascade, `abs(f16le(0.))` "constant '' has no value" | a `min`/`max` of constants is an untyped constant in the reference (`max(64, 8)` converts to `uintptr` like a literal, and `size_of`/`align_of` are `-> untyped int` there). odinc types it `INT`/`F64`, but `is_const_int_expr` and `checked_const_int_value` did not recognize `.Min_Max`, so the implicit-conversion paths saw no constant. This was masked while `uintptr` was an alias of `u64`; once `uintptr` became its own type (`711d8444`) the conversion stopped matching. | fold constant `Min_Max` in `checked_const_int_value` and recognize it in `is_const_int_expr` (`src/sema/sema.odin`) |

e2e regression: `min_max_const_converts` (a `uintptr` parameter, the
`is_aligned(&x, max(64, align_of(T)))` pattern, and a runtime `max(x, 8)`
that must stay typed `int`). With the fix the merged program builds, runs and
its output is byte-identical to the oracle's: `FAILED 1 of 385`
(`test_type_info_subtype_records`, the known package-name merge artifact).

## Round: documented over-acceptances closed (2026-12-25)

The fuzz rounds and the parapoly re-audit recorded cases where odinc
accepted code the reference rejects. Each was re-probed against the
oracle at `fbea30ba6` for the exact rule, fixed narrowly in sema or
parser2, and given `expect_reject` e2e cases plus adjacent valid-code
cases (all in `tests/e2e.sh`). `odinc check cmd/odinc`, the
`core:strings` and `core:math/big` chunked suites and the full
`./tests/run.sh` stay green.

Closed:

- **Procedure parameters are not assignable or addressable** (io fuzz
  round, `docs/io_diff.md`): `p = p[0:3]`, `s.x = 1`, `a[0] = 1` on an
  array parameter, compound and multi assignment, and `&x` / `&s.x` /
  `&a[0]` are rejected, including `#by_ptr` parameters. Selections
  into pointed-to memory (slice elements, pointer fields) and named
  results stay mutable. `for &x in` over a parameter's own array
  storage, a constant array, or an array returned by value is
  rejected ("cannot be made addressable"); slice/dynamic/#soa headers
  are fine. Synthesized loop-lowering addresses are exempted by node
  identity.
- **`&` of a constant aggregate** (for-& round): `&A` / `&A.f` on a
  `::` constant are rejected; mutable globals and literals stay legal.
- **`cap()` on a slice** (map/slice fuzz rounds): plain slices, `#soa`
  slices and pointers to slices are rejected; arrays, dynamic arrays
  and maps keep their capacity.
- **Runtime `string + string`** (strings fuzz round): both operands
  must be constant strings (`string` and `string16`); variables and
  mutable globals are rejected, and the constant-fold shortcut no
  longer folds through a mutable global's initializer.
- **`u32(-1)` family** (strings/const fuzz rounds, `docs/const_diff.md`):
  constant conversions outside the target range (`i8(u8(200))`,
  `f16(70000)`, fractional float-to-int, `f64(1e400)`), constant
  arithmetic/shift results outside their typed result type
  (`u8(200) + u8(100)`, `u8(1) << 8`), negated unsigned constants
  (`-u8(1)`, `-u8(0)`), `abs(i32 min)`, and the same forms in constant
  declarations are rejected. Runtime conversions and variable
  arithmetic still wrap; the `-(1 << 63)` min-magnitude idiom and
  hex-float Inf/NaN literals stay legal.
- **Signed shift amounts** (`docs/const_diff.md`): typed signed,
  distinct-signed, rune and enum shift amounts are rejected in binary
  and compound shifts; untyped constants, unsigned types, `len`/`cap`
  results and `size_of`-derived constants (`core:math/big`'s
  `_DIGIT_BITS`) stay legal.
- **`nil` for `[dynamic; N]T`** (slice fuzz round): nil no longer
  converts to a fixed-capacity dynamic array (comparison, assignment,
  distinct wrappers); plain dynamic arrays stay nullable.
- **Map literals without the feature** (parapoly probe q21): a
  non-empty map literal now requires `#+feature dynamic-literals`,
  like dynamic-array literals; empty map and slice literals are
  ungated.
- **`#simd` lane reads and iteration** (parapoly probe r17,
  `docs/soa_simd_diff.md`): `v[i]`, `v.x`, `v.xy`, through pointers,
  derefs, struct fields and multi-pointer elements, and `for x in v`
  are rejected; `simd.extract`/`replace`/`swizzle`, whole-vector
  multi-pointer reads and matrix indexing stay legal. (The
  comma-form `transmute(T, x)` / `cast(T, x)` extension is also gone:
  prefix forms only, a syntax error at the comma.)
- **Distinct unfolding in poly inference** (parapoly probes p07):
  shape inference (`[$N]$T`, `[]$T`, `[dynamic]$T`, `^$T`, `map[$K]$V`,
  `bit_set[$T]`, matrix/#soa/anon shapes) does not unfold a distinct
  argument type; generic-instance constraints still do.
- **`#sparse[$E]$T` inference** (parapoly probe p05): a `#sparse` tag
  on a polymorphic length is not inferred through (rejected like the
  reference's invalid-tag error); concrete sparse keys infer.
- **`offset_of` typing** (parapoly probe r10): `offset_of` yields a
  typed `uintptr` (only it; `size_of`/`align_of` stay untyped), so
  assigning it to `int` or narrow types is rejected.
- **Surrogate string escapes** (`docs/string_diff.md`): `"\uD800"`
  encodes as U+FFFD per escape instead of CESU-8.
- Already at parity when re-probed (no change needed): group used as
  a value or as a poly argument (p16/p17, all variants reject in
  both), duplicate `using` member names (q34, both reject).

Deliberately open, with reasons:

- **bit_set[$T; $U] backing inference** (r29): the reference infers
  only $T, leaving $U undeclared elsewhere (`-> U` uses fail there).
  odinc binds $U from the argument's bit count because the binding
  is needed to instantiate the bit_set parameter type at all
  (`core:bits` `card`, used across the compiler source). Matching
  the reference requires separating declaration of the underlying
  name from inference binding; the divergence is accepting a few
  `$U` uses the reference rejects as undeclared.
- **Constant ternary / aggregate-or-untyped transmute folding**
  (`docs/const_diff.md`): the reference does not const-evaluate
  `cond ? a : b` (even constant conditions) or transmute with an
  untyped/aggregate operand in constant declarations, `when`
  conditions, array lengths or enum values, while odinc folds them.
  Closing it needs care across the several const evaluators
  (`const_eval_expr`, cheap-constant paths, array-length and enum
  registration evaluators) and parser2 lowers `a when cond else b`
  and `cond ? a : b` to the same Ternary node, while the reference
  const-evaluates the former but not the latter (a blanket
  const-eval rejection broke `core:mem`'s `when`-expression
  `PAGE_SIZE` global).
