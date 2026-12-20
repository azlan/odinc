# AGENTS.md — odinc reference for agents

Working reference for `odinc`: an independent Odin compiler, written in Odin, that
compiles Odin source directly to native x86-64 machine code and executables without
LLVM, an external assembler, or a C compiler.

**Main purpose:** fast code iteration. Compile-and-link latency, incremental rebuilds
and behavioral correctness are the product; generated-code quality is secondary.
Long-term codegen end goal: own QBE-class backend (`docs/qbe_backend_design.md`).

**Session objective:** handle all of Odin's standard library, then real incremental
compilation.

Reference compiler for language semantics: official Odin (source/tests at
`/home/server/code/Odin`, which moved to `210bf08f5` on 2026-12-18 - earlier
work was against `dev-2026-12:2666f9c85`). Oracle for behavior, not a code model.

## Quick commands

```sh
./build.sh                                    # official odin build cmd/odinc -o:minimal -> bin/odinc
./bin/odinc version
ODIN_ROOT=/home/server/code/Odin ODINC_NO_CACHE=1 ./tests/run.sh   # full suite; must stay green
./bin/odinc check <file.odin> [-show-timings]
ODIN_ROOT=/home/server/code/Odin /home/server/code/Odin/odin build <file> -file -out:<bin>  # oracle
GIT_SSH_COMMAND="ssh -i ~/.ssh/id_ecdsa_384 -o IdentitiesOnly=yes" git push origin main  # push (no ssh-agent here)
perf record -g -F 999 ./bin/odinc check <file.odin>   # profiling allowed (perf_event_paranoid=1)
```

`/tmp` is a small shared tmpfs: for worktrees and big test runs use disk-backed paths
(`/home/server/code/wt_*`) or `TMPDIR=/var/tmp` - a full `/tmp` looks like random test failures.

`build.sh` produces the minimal binary the e2e gate measures. `-o:speed` builds are
allowed for profiling, benchmarks and production use of the compiler
(`odin build cmd/odinc -o:speed -out:...`).

Perf targets (quiet machine, minimal binary): cold `hello` <100 ms, binary <500 KB,
incremental `hello` edit <15 ms (met: ~15 ms server), `odinc check tests/src/bst.odin`
under 150 ms gate (currently ~126-140 ms best; target <120).

Testing: `./tests/run.sh` = unit tests + e2e (465 cases) + native spike. Every child is time-bounded (E2E_CMD_TIMEOUT=300 s per compiler call, E2E_RUN_TIMEOUT=60 s per produced binary, UNIT_TIMEOUT=1800, E2E_TIMEOUT=3600, CPU_LIMIT=3600 CPU-seconds): a hang or spin fails the case instead of wedging the machine. Every bug gets a
minimized test; known failures are quarantined by name, never silently skipped. Process hygiene: kill every binary or server you start (repro binaries, hung test binaries, gdb/strace sessions); never leave spinning or futex-blocked processes behind - `tests/run.sh` sweeps its own leftovers on exit. Never rebuild `bin/odinc` while a suite is running in the same checkout: concurrent exec of a rewritten binary fails spuriously (ETXTBSY/EACCES), which poisoned a run with 9 fake failures.

## Non-negotiable constraints

- **No LLVM in the default pipeline.** LLVM is never required to build or run `odinc`. A future *optional* LLVM backend may be supported (lowered from the typed SSA IR `src/ir`, never from the x64-specific MIR); the direct emitter and the SSA backend remain the shipping paths.
- **No external assembler or C compiler in the normal pipeline.** `PATH=/nonexistent odinc build ...` must succeed.
- **Linux x86-64 first.** Other targets only after real programs work.
- **Unmodified official runtime/core.** No parallel stdlib.
- **Correct before clever.** The direct stack emitter is the default and bootstrap fallback; an SSA backend (`-backend:ssa`, `src/ir`) must never gate stdlib parity until proven.
- Prefer smaller logical commits.
- **Flat rebase merging** (user preference, 2026-12-20): bring branches into main by rebasing/cherry-picking their commits onto main, never `git merge` - history stays linear without merge commits.
- Keep independent work queued: launch parallel workstreams (subagents in their own worktrees) without waiting to be asked, and merge/verify them as they report.
- If a tool or permission is needed (perf, network, credentials, an installed binary), always ask the user instead of assuming it is unavailable or silently working around it.

### Backend policy (two codegens)

Keep both backends for now, with strict rules: (1) the checked tree is the single source of truth - language features are implemented once in sema, backends only handle checked-node kinds; (2) the direct TCC-style emitter is the reference: every feature must work there first and it stays the default; (3) the QBE-style SSA backend is enabled per program only when benchmarks show it wins on runtime without violating compile-speed budgets, and differential tests prove behavioral equivalence; (4) long term, if SSA reaches full parity at acceptable compile speed, retire the direct path to bootstrap-only duty instead of maintaining both forever.

## What "fast" means

Optimize end-to-end wall time of `odinc build`/`check`: demand-driven analysis (only
reachable packages/procs/specializations), one check + one emission per proc, direct
emission with no IR pass manager on the default path, built-in static/dynamic linker,
no per-compilation subprocesses, caching instead of recompiling stdlib, lazy metadata,
arena allocation and slices over hash maps in hot paths, deterministic output.

## Current status (agent-maintained snapshot)

- Direct x86-64 emitter, built-in static/dynamic linkers, whole-program cache, incremental daemon with per-proc recheck AND per-proc emission replay, and self-hosted stage builds working. Self-host fixed point = byte-identical stage1/stage2.
- E2E suite green (474 cases; the bst timing gate is load-flaky on shared machines). Differential stdlib suites oracle-matching: strings, csv, hex, base32, asn1(42), base64(41), varint, endian, entity(14), pem(21), hash, time, thread, sync, os, mem (69), reflect, fmt, net, path/filepath, text/regex, text/scanner, testing, math(86), nbio(63), diff(83), http/server(80), odin(20), simd(4), flags(74), terminal/ansi(2), c/libc(4), archive/tar, archive/sevenz, archive/zip, slice, json, ini, strconv, bytes, sort, uuid (oracle SIGILLs), crypto (oracle timeout), unicode, cbor(82), container(25), math/bits(12), math/noise(16), text/edit(21), text/match(10), text/i18n, sys/info(2), sys/posix, math/big_cutoffs, crypto/{bigint,noise,x509,x509_limbo}, encoding/json/differential.
- core:slice PASSES the official suite within the harness timeout after the sema lookup-indexing work: check ~195 s -> ~16 s, full build ~22 s (oracle 4.1 s). Remaining profile is map string hashing/equality (~26%), const eval and bounds checks.
- Math audit status: oracle-matching: math/linalg (8), math/linalg/glsl (10), math/linalg/hlsl (13), math/cmplx (23), math/rand (21), math/ease (18), math/fixed (15), math/bits (12), math/noise (16), math (86). (`sqrt` on Matrix2f16 is rejected by the oracle too - not a divergence.)
- Re-audit (fresh oracles): io, sort, strconv PASS; math/big PASS (167/167, oracle-identical after scoping when-group activation to its procedure); image PASS (official suite builds and runs 79/79 under odinc, output identical to the oracle once the test-asset fixtures are extracted; the #simd/Lanes build failure was fixed by a1ffc11); runtime PASS (the named test was already fixed; the remaining divergence was a #soa keyed-literal build failure plus a fixed-capacity dynamic literal length, both fixed - the official suite output now matches the oracle). Full re-audit against the moved checkout (210bf08f5): no remaining odinc-specific stdlib divergence - every remaining mismatch fails identically under the oracle (archive/*, image, unicode, text/i18n with missing assets), and crypto passes chunked (8x slower). Fixes landed on the way: when-group member calls as constant dependencies, #soa zero value and nil comparison, test-merge harness, export_diff imported bodies.
- Stdlib re-audit 2026-12-20 (current compiler + official_chunks harness, checkout 210bf08f5): oracle-matching re-confirmed for strings, strconv, slice, sort, bytes, fmt, path/filepath, mem, thread, time, os, sync, encoding/json (+differential, user_unmarshaler), math/big, math (86), math/{bits,cmplx,ease,linalg,glsl,hlsl,noise,rand,big_cutoffs}, crypto (chunked), crypto/{bigint,cert_store,noise,x509,x509_limbo}, encoding/{asn1,base32,base64,cbor,csv,endian,entity,hex,hxa,ini,pem,uuid,varint,xml}, io, nbio, net, hash, reflect, unicode, testing, flags, terminal/ansi, simd, odin, text/{regex,scanner,edit,match,i18n}, container, archive/{tar,zip,sevenz}, diff, c/libc, sys/info, image (both run the same 37 asset-dependent failures with identical output), dynlib (both reject win32.GetModuleHandleW on Linux), sync/chan (the oracle itself rejects `chan.__try_select_raw_pause` - test/impl version skew), crypto/wycheproof (odinc builds and passes; the merged file redeclares imports so the oracle cannot build it). Fixed: constant scalar-to-matrix conversion broadcast instead of the diagonal (`M4(1)` as a constant was all-ones; math/linalg test_matrix4_determinant_and_inverse failed), poly inference from a named composite literal used the elements' default type instead of the literal's checked type (`P :: [4]u8; f(a: [$N]$T)` called with `P{...}` bound T=int; core:image did not build), the core:sys/posix official suite (now oracle-matching: `#load_directory` inside a procedure goes through the shared backing-global builder, and symlinked directory entries are resolved like the reference; constant string expressions implicitly convert to cstring; foreign procedure parameter defaults stay reachable; `@(link_name=EXPR)` is folded against the constant environment, so `posix.basename` links `__xpg_basename`) - commits `4eb4ee8`, `ac9baef`, `8dd17de`, `f4097d6` - math/fixed (a shift keeps the left operand's type in constant evaluation, with exact low bits plus a float magnitude past 128 bits) - commit `8edfa2f` - and core:http/server (type_merge unions are built complete and const aliases are retried after layout, an empty `{}` is the zero value against any comparable operand, array-literal type expressions prime `type_of` operands, and a local proc adapts to a generic template only when it is a recorded alias) - commits `6d0a213`, `35ae3ab`, `1d6ca05`, `ca93402`; its official test suite now checks clean exactly like the oracle (it still cannot be linked here without libcurl). Open: runtime #soa (`#soa[dynamic; N]T` field access yields the raw [N] column instead of a []T view over __$len: 5 official tests fail; the merged suite also segfaults deterministically, context-dependent, from an uninitialized header in a #soa helper).
- Open bugs: compress (no memory blowup at HEAD - the suite is simply long: oracle 1048 s > the 240 s harness timeout, ours ~3.6x slower per test; the old SIGKILL was the fixed spread-append mmap leak. the rare layout-dependent heap corruption (`free(): invalid pointer`) was the over-aligned-frame realignment bug - fixed in `d6208d4` and now covered by a deterministic e2e regression that exercises every `rbp` residue), encoding/hxa (missing upstream asset), encoding/xml (both binaries segfault identically), `-debug`-built odinc spurious slice.odin errors were NOT reproduced at main (debug build checks slice/bst/t_nestedstruct cleanly - likely an artifact of an instrumented intermediate build).
- The production parser and lexer are REMOVED (2026-12-19): parser2 over lexer2 is the only frontend. `src/parser`, `src/lexer`, the `-parser:`/`-parser2-lexer:` flags, `ODINC_PARSER`/`ODINC_PARSER2_LEXER` and the legacy token adapter are gone (git history keeps them). parser2 is self-contained: the helpers it shared with the old parser live in `src/parser2/shared.odin`, and `tools/parser2_diff.sh` compares against the official compiler.
- Explicit user decision (2026-12-18, later): after the in-flight rounds finish, STOP performance improvement for lexer, parser and sema - do other tasks (correctness, SSA backend, incremental compilation, stdlib parity, vendor support later). No new perf rounds in those three areas; merge the running ones and move on.
- Explicit user decision (2026-12-20): self-hosting is NOT a goal. The official Odin compiler is always available to compile odinc, and it is the production path. Self-host builds (stage fixed point, SSA chain g2 == g3) remain useful as optional sanity checks and for finding miscompiles, but they are not a gate and must not drive priorities.
- Parser2 (port of the official parser, `src/parser2`) is the only frontend: it consumes `src/lexer2` (port of the official tokenizer) and lowers to ast.File. 100% accept rate on the official corpus, 0 crashes. e2e under parser2: 676/677 (only the load-flaky bst timing gate, which also fails under production on a loaded machine). bst check best-of-5 on a loaded machine: parser2 138 ms vs production 111 ms (gate 150 ms); instructions 1058.8 M vs 719.0 M (+47%), of which packages parse 23 vs 7 ms and sema ast_reach 24 vs 16 ms. Differential harness: `tools/parser2_diff.sh`.
- Optional LLVM backend: L0 landed (scalar IR subset -> LLVM text, opt-in `-backend:llvm`/`-emit-llvm`, verified with clang at -O0/-O2 on 28 programs, `src/backend/llvm`), but LLVM development is PAUSED INDEFINITELY by decision - do not extend it unless asked. Design: `docs/llvm_backend_design.md`.
- Incremental: daemon edit-rebuild verified (~15 ms server; 400 replayed / 1 emitted) and top-level const edits now replay too (~23 ms vs ~640 ms full rebuild). The per-package interface cache (export data) is on by default for `check` (`ODINC_CACHE=all,-iface` opts out, `ODINC_NO_CACHE=1` disables everything): it prunes 22 of 30 bst packages and cuts bst check ~34% median. Persistent emission replay for builds (the `emit_replay` feature of `ODINC_CACHE`, `docs/emit_replay.md`): a fresh process reloads the daemon's Emit_Cache keyed by compiler fingerprint, backend flags, import graph fingerprint and main skeleton hash, re-validates it (procedure names, globals fingerprint, program shape, per-procedure checked-content hashes) and replays unchanged procedures (bst emit 30.9 -> 5.9 ms median; total ~6% because the check still dominates); any mismatch is a full emission. Re-validated after the later sema/backend/parser work by the 53-suite corpus differential (53/53 agree, 0 divergences; 42 suites retry once by the documented specialization-miss fallback), with `ODINC_CACHE=all,-iface` and `ODINC_NO_CACHE=1` paths checked unaffected - docs/export_data_design.md S11. Interface-pruned builds (the `build_iface` feature of `ODINC_CACHE`, design in docs/iface_payload_manifest.md) are on by default since the static/TLS backing globals got portable identities: the 53-suite differential is total (with a liveness-based procedure comparison in tools/emit_replay_diff.py) and bst/hello builds are ~2x faster pruned (no retry). The strict invariant's data closure remains the residual risk.
- Persistent checker session (on by default, `ODINC_CACHE=all,-session_persist` opts out; `docs/session_persist.md`): the daemon's whole checker session (checked program + type table + const/template/group tables) is written to `<cache>/session/` keyed by compiler fingerprint + main path + test mode, and a fresh process after a daemon restart restores it (identity type-table import, format v2 with bit-field data) and re-validates it (import-graph fingerprint, skeleton hash, type-table fingerprint, program shape, every procedure's checked-content hash) before re-checking only edited procedures through the daemon's own edit path. Any mismatch falls back to a full check; `#load` target bytes (including `#load_directory` expansions, imported loads and static expression paths) are hashed into the skeleton/body hashes (truly dynamic load paths still fall back). Baselines are hashed from a main-only parse, not the flattened AST (package loading const-folds there). Saves are dirty-only (unchanged procedure records copied byte-for-byte). bst resume after kill+edit is byte-identical at ~0.61 B instructions vs 2.62 B cold (best of 5); a full save adds ~35% to a cold build, delta saves ~75 ms vs ~133 ms. Full 53-suite session differential is total (49 resumed byte-identical, 2 fallback, 2 fail-equal).
- Built-in linker now links **static archives** (`src/linker/archive.odin` reads GNU/BSD/thin ar + symbol indexes; `merge.odin` pulls members on undefined symbols to a fixpoint, merges sections, applies ELF relocations, errors on duplicate strongs) and reports **unresolved symbols as a link error** instead of emitting a broken binary. `raylib_game.odin` links `libraylib.a` with no external linker (DT_NEEDED: libc, libdl, libpthread, libX11, libm; 0 unresolved dynsyms) and renders under xvfb. Note: this checkout's `vendor/raylib/linux/libraylib.a` is an LFS pointer, not the archive - fetch the real object or use a shadow ODIN_ROOT.
- SSA backend (`-backend:ssa`, `src/ir`) is a full second codegen: linear-scan regalloc default (all-spilled reference behind `-ssa-regalloc:spill`), context passing, maps (reads), type info, complex components, aggregates, syscalls. The wider call-graph rule is ON (M8.52): bst 215 emitted / 229 fell back, self-host 2485 / 1421, and the SSA self-host chain g1 -> g2 -> g3 has g2 == g3 byte-identical with gen2 passing the src/ir corpus 32/32. The self-build needs a 256 MB stack (check_expr_impl's direct frame is 0x4b7d0 bytes; frame shrinking is in progress). Two linear-scan parallel-copy bugs were fixed (dead entry param sharing a register with the context; cycle-save type from the wrong reader). The SSA-built compiler now passes the src/ir corpus 34/34 at HEAD and `test_argon2id` passes under SSA (the earlier `index out of bounds` corpus symptom came from a pre-spill-soundness binary, and the argon2id miscompile is gone). Details: docs/ssa_backend_status.md.
- Checker port deferred by decision: `docs/sema2_port_assessment.md` (~45-70 slices to parity).

**Active objective (user, 2026-12-18):** support Odin's vendor libraries alongside incremental compilation. Audit with blank imports: most vendor packages check cleanly (stb/*, x11/*, lua/5.4, raylib, glfw, sdl3, vulkan, zlib, curl, egl, OpenGL, commonmark, microui, portmidi, wgpu, box2d, cgltf, nanovg, fontstash). The three check failures found then are fixed (`vendor:sdl2` builtin enum table during registration, `vendor:miniaudio` bit_set member const-eval, `vendor:kb_text_shape` array-length from enum members), plus `@(link_prefix)` and foreign-lib spec rewriting; sdl2/miniaudio/kb_text_shape now link and run. Verified link+run on Linux: raylib, x11/xlib, x11/xrender, vulkan, zlib, curl, sdl2, miniaudio, kb_text_shape, egl, OpenGL (EGL pbuffer context), and - after building the bundled C sources in a shadow ODIN_ROOT - stb/{image,rect_pack,sprintf,truetype,easy_font} and cgltf. Both remaining check failures are fixed (`vendor:glfw`/`vendor:commonmark` resolved `context.allocator` to the first type named Allocator instead of the Context struct field), and type-position `when`s whose condition the parser cannot evaluate are now resolved by sema instead of defaulting to the first branch (vendor:miniaudio referenced a Windows-only type in an inactive branch after the Odin checkout move). All audited vendor packages check. #by_ptr parameters are supported (pointer ABI, value accepted at call sites). The built-in linker supports static TLS from archive members (local-exec, initial-exec, general/local-dynamic through a link-time tls_index; TLSDESC unsupported), so C libraries with thread-local statics link; stb_image was verified with real thread-locals under all three models and coexisting with Odin thread_local globals. Still blocked for lack of a Linux binary or asset: stb/vorbis (no OGG), lua/5.4 (LFS pointers), sdl3, wgpu, portmidi, microui, box2d, nanovg, fontstash, commonmark (no C source in tree), glfw (no Linux lib in tree). Bare `vendor:stb`/`vendor:x11`/`vendor:lua` are directory-only - use the subpackage. Linking then needs the bundled archives/shared objects. The official vendor test suite (`tests/vendor`) runs in single-file test mode: PASS curl, kb_text_shape (27/27), sdl2/test-sdl, stb/{image_resize,misc,truetype}; SKIP sdl2 image/mixer/net/ttf and sdl3/* (missing Linux SDL libraries), lua/5.4 and all/all_lua54 (LFS pointers / aggregates), glfw/commonmark/lz4/OpenEXRCore/lua 5.5 (not built on Linux). Test mode now supports the official `@(test) proc(t: ^testing.T)` signature through `testing.runner`.

**Environment surface (trimmed 2026-12-19, user directive):** the per-feature cache opt-outs are folded into one `ODINC_CACHE` knob - comma-separated `iface`, `build_iface`, `emit_replay`, `pkg_emit`, `session_persist`; default all, `none` disables all, `all,-feature` disables one - with `ODINC_NO_CACHE` as the master switch. The internal diagnostic knobs live under `ODINC_DEBUG_*`. `ODINC_PARSER`/`ODINC_PARSER2_LEXER` are gone with the production parser and legacy adapter, `ODINC_LLVM_*` with the paused LLVM backend. Kept: `ODIN_ROOT`, `ODINC_CACHE_DIR`, `ODINC_NO_CACHE`, `ODINC_CACHE`, `ODINC_BACKEND`, `ODINC_LAZY_BODIES`, `ODINC_NO_INCREMENTAL`, the SSA bench knobs (`ODINC_SSA_REGALLOC`, `ODINC_SSA_PASSES`) and the bench/tool variables (`ODINC_BIN`, `ODINC_VERSION`, `ODINC_BENCH_SLICE_SRC`). README stays usage-only.

**Next:** (1) bst margin under parser2 as default (+47% instructions vs production; packages parse and sema ast_reach are the remaining terms); (2) compress heap corruption; (3) M8.3 linear-scan regalloc; (4) persistent incremental state/export-data cache; keep `./tests/run.sh` green (the self-host fixed point is an optional sanity check, not a gate).

## Layout

- `cmd/odinc/` CLI; `src/source/` files + positions; `src/types/` canonical type table; `src/lexer/`; `src/ast/`, `src/parser/`; `src/parser2/` experimental official-parser port; `src/checked/` checked tree; `src/sema/` checker; `src/backend/x64/` encoder + direct emitter; `src/object/elf/` ELF writers; `src/packages/` import loader/mangling/flattening; `src/linker/` built-in static + dynamic linkers; `src/driver/` pipeline/cache/incremental daemon; `src/ir/` M8 SSA IR skeleton; `tests/` unit + e2e; `tools/` bench + parser2 diff harness; `docs/` design/assessment notes.
- User-facing feature list: `README.md`. Milestones/architecture: `PLAN.md`.

## Architecture / pipeline

```
source -> lexer/parser -> AST -> declaration collection -> reachable procs only:
  check body -> checked tree -> emit directly -> x86-64 bytes + fixups -> ELF64 object
  -> built-in linker -> executable
```

No whole-program HIR/MIR/SSA/optimizer pass on the default path. The checked tree is
the last representation before machine code, used once and discarded. Generic code is
checked+emitted once per specialization. Calls to queued procs use symbol relocations
(callee queued, call sites never rewritten). One shared layout module serves sema and
backend. Frontend is lazy/demand-driven (Odin is order-independent).

## Odin language gotchas (for writing compiler code in Odin)

- `defer` inside an `if` block runs at if-scope exit, not proc exit - use proc-scope `defer if cond { ... }`.
- XOR is `~` (not `^`); and-not is `&~`.
- `return a ^ b, true` parses wrong - parenthesize/assign first.
- Cast `(Type)operand` heuristic requires the operand on the same line.
