# SSA backend status: MIR, selection, allocation, IR passes

Status: M8.63 makes every huge sema procedure SSA-emittable: `For_Map`,
`For_String`, `make` of a map, container `clear`, spread `append`, 128-bit
integer shifts/multiply/division and `context`-typed loads are lowered, so
`check_expr_impl`, `check_impl`, `const_eval_expr` and `check_stmt` are all
SSA-emitted (they were all direct before). The SSA self-host chain reaches
its fixed point (gen2 == gen3 byte-identical; see the M8.65 and M8.67
evidence), which also fixed the last dropped-instruction gap in the encoder's
swap-and-fold path; the default direct backend is unaffected. M8.57 complete
(indirect calls are SSA-emitted again, with one
documented limitation that keeps the known-miscompiled sort-network shape on
the direct emitter; the self-host chain is byte-identical again). M8.58 did
not reproduce the bug outside the sort network; M8.59 froze a stable repro;
M8.60 narrowed it to lowering/selection, not register allocation; M8.61
located the loss inside one procedure (parity_swap_five). M8.62 closed the
allocation family (`make`/`new`/`free`) in the lowering and fixed two
spill-store soundness bugs the self-host chain exposed (the chain reaches its
fixed point again, g2 == g3); dynamic-array `append` is lowered too, after an
allocator soundness pass and an aggregate-staging fix (see the M8.62 evidence).
M8.63 removed the indirect-call stack-aggregate quarantine (the self-host
chain's fixed point confirms the sort-network miscompile is gone), fixed the
`append` value result (it returned the allocator error instead of the number
appended) and stopped SSA `free` from clearing the caller's header.
Afterwards the rest of the lowering was swept against the strict IR verifier:
the e2e suite, bst and the whole SSA self-host build now report zero verifier
failures (see the M8.63 evidence). No verifier rule was weakened. M8.127
nil-checks the dynamic header in both backends' append/clear lowering, so
`append(&m[k], v)` / `clear(&m[k])` on a missing key (a nil address, no
insert) and through a nil `^[dynamic]T` are no-ops like the runtime
procedures, instead of segfaulting (see the M8.127 evidence). M8.134
raises the fixed-size Blit/Mem_Zero unroll to measured 512/1024-byte
16-byte-vector caps and lowers runtime-size copies to dynamic rep ops,
replacing an IR byte loop that ran up to ~90x slower; its GVN/LICM
measurements found no realistic win, so the pass list is unchanged.
Opt-in via
`-backend:ssa` (or
`ODINC_BACKEND=ssa`);
the direct emitter stays the default backend. The register allocator is
selectable with `-ssa-regalloc:linear` (default) or `-ssa-regalloc:spill` (the
M8.2 reference), and the IR pass pipeline with `-ssa-passes:basic` (default) or
`-ssa-passes:off` (the pre-pass reference, byte-identical to M8.3 output).
`ODINC_DEBUG_SSA_VERIFY=1` runs the machine-level allocation verifier,
`ODINC_DEBUG_SSA_NOSPLIT=1` disables interval splitting for A/B measurements,
and `ODINC_DEBUG_SSA_ONLY`/`ODINC_DEBUG_SSA_SKIP` (comma-separated procedure-name
substrings) narrow which procedures the SSA backend emits, for bisecting a
miscompile.

## What the SSA backend compiles today

Per procedure: lower checked -> SSA IR -> MIR -> register allocation ->
machine code through the existing encoder.

Covered operations (one-word `Int` and `Float` value classes):

- constants (int/float), `Copy`, `Phi`, `Select`, `Undef`;
- integer add/sub/mul/div/rem (signed and unsigned), and/or/xor, shifts,
  negate, complement; a compound assignment (`x /= y`, `x <<= y`, ...) shares
  the binary lowering, so it covers the same operations and pair classes;
- float add/sub/mul/div/negate (f32 and f64);
- f16: a half is an integer-class 16-bit pattern. Arithmetic widens to f32
  and narrows back with the direct emitter's own rounding helpers,
  comparisons run in f32, negation flips the sign bit, `abs` clears it,
  `min`/`max` widen, and conversions to/from f32/f64/integers go through
  f32. f16 parameters, results and call arguments cross the ABI in XMM
  registers (`movd`/`movss` at the boundary, a normalized word inside);
- integer and float comparisons (`Setcc`, with the unordered handling the
  direct emitter uses; `ICmp` feeding a `Cond_Br` is fused into `Cmp`+`Jcc`
  when the compare has a single use);
- scalar conversions: extend/truncate, bitcast int<->float, int<->float,
  f32<->f64;
- `Alloca`, `Load`, `Store`, `Field_Ptr`, `Elem_Ptr` (base + index*stride +
  offset), `Global_Addr`, `Proc_Addr`, `Hasher_Addr` (the
  `type_hasher_proc(T)` helper address, patched like the direct emitter's), and
  `Const_Str` (the selector emits a
  `Rodata_Addr` MIR op whose bytes are appended to `.rodata` at encode time);
- direct calls with the shared SysV classifier (`classify_arguments`):
  register and stack arguments, integer and SSE banks, context slot, scalar
  and aggregate results (a small aggregate returns in rax:rdx/xmm0:xmm1 and
  is reassembled into a temp object whose address is the value; a large one
  goes through the hidden result-buffer pointer), and multi-return calls
  through the hidden result-buffer pointer (the callee stores each result at
  `ir.multi_return_slot_offset` and returns void; `:=`, `=` and `return f()`
  forms are lowered);
- foreign (C) calls with aggregate arguments and results: the same shared
  classifier decides the C ABI (integer/SSE eightbytes per aggregate word,
  stack spill when a bank is exhausted, hidden result pointer for a
  >16-byte return, `SSEUP` in one XMM for 16-byte SIMD); aggregate arguments
  stage their eightbytes from the value's address, and a by-value aggregate
  in a variadic tail is retagged with its own type (the lowered value is an
  address) so the classifier sees the struct, not a pointer;
- foreign (C) variadic calls (`printf`, `snprintf`, ...): the variadic tail is
  a flat list after the fixed parameters (a foreign `..T` parameter is not a
  packed slice), lowered with the C default argument promotions (`f32` ->
  `f64`; narrow integers are already canonical 64-bit sign/zero-extended
  words, i.e. the promoted `int` in the low 32 bits) and classified by the
  same SysV classifier; AL is set to the argument SSE-register count (at most
  8) before the call. The same holds through a foreign procedure value
  (indirect call);
- `Br`, `Cond_Br`, `Ret`, `Unreachable`; phis become edge copies with
  trampolines for conditional edges;
- `Switch` lowering (integer, enum, string and boolean tags, range cases,
  default, `fallthrough`, non-ref bindings) as a compare-and-branch chain;
- `Ternary` (`cond ? a : b`) as two blocks joined by a phi (only the taken arm
  evaluates), and the `min`/`max` builtins as a compare plus `Select` (a
  branch-and-phi for 2-word values, NaN keeps the running best); a `Select` on
  a 2-word value copies both words of the chosen arm;
- variadic calls: `Variadic_Pack` stores the extra arguments into an
  alloca-backed array and passes `{data, len}`; `Spread` of a slice passes it
  through; the same through a variadic procedure value (indirect call), with
  the foreign flat tail handled like a direct C variadic call;
- a labeled `Block`/`If` is a break target: the frontend inliner wraps a
  spliced callee body in a labeled block and turns its returns into
  `break __odinc_inline$`; break/continue resolution mirrors the direct
  emitter (innermost target, continue skips break-only targets);
- `len` of a fixed array (or a pointer to one) is a constant, and `len` of a
  cstring/cstring16 is a runtime NUL walk (bytes, or 16-bit units; nil is 0); a procedure
  whose body was pruned by the frontend (already validated stdlib) emits a
  zero return instead of falling back.
- string concatenation (`s + t`): a context-allocator buffer of
  len(s)+len(t)+1 bytes, both operands copied, NUL-terminated (so a cstring
  conversion of the result stays valid); empty operands work and a failed
  allocation yields the empty string;
- string/cstring content comparison as one `Mem_Cmp` IR op, selected to a
  call to a shared backend helper (one per unit-size/mode class, M8.127):
  string equality and ordering (distinct string types resolve to their base
  element type first; unsigned elements, shorter prefix first, string16
  element stride), cstring/cstring16 (units until a zero unit: bytes, or
  16-bit units for cstring16, M8.136), and raw-safe slice elements in deep
  equality;
- aggregate content equality (`==`/`!=`) as an early-exit deep-compare CFG:
  structs field by field, arrays and slices with counted loops, unions by tag
  plus active-variant payload, complex128 by numeric components; floats use
  IEEE equality and bit sets/any/i128 compare their words. `nil` aggregates
  are zeroed temps;
- union construction from a variant (`U(x)`, including `#shared_nil` nil
  sources) as a zeroed padded temp with payload and tag stores;
- `defer` with a compile-time defer stack and scope marks (LIFO, nested
  scopes, blocks, if arms, switch cases, loop bodies, return/break/continue
  unwinding) and `or_return`/`or_break`/`or_continue` on calls and bool/error
  expressions (multi-return calls through the hidden result buffer, enum/
  int/union/bool errors, defers on the error edge, union boxing of returned
  errors), and `or_else` (the first result of a multi-result call, type
  assertion, map index, allocation-family expression or atomic
  compare-exchange when its trailing ok/error result says success, else the
  fallback);
- aggregates as memory objects: padded alloca locals whose value is the
  address, `Blit`/`Mem_Zero` copies (16-byte unrolled up to 512/1024 bytes,
  `rep movsb`/`rep stosb` above; runtime-size `mem_copy`/`mem_zero` are one
  dynamic rep op - M8.134), array indexing and `a[:]` slicing with
  bounds traps, struct/array literals (zeroed alloca plus per-field
  stores/blits), by-value aggregate parameters (register words or stack
  words copied into the parameter alloca in the prologue), small aggregate
  returns in rax:rdx/xmm registers, and sret returns through the hidden
  result buffer;
- the allocator error of `make`/`append`/`new` as the second result of the
  same evaluation: `p, err := make(...)`, `n, err := append(...)`,
  `return append(...)` from a two-result procedure, and `make(...) or_return`.
  A failed grow keeps the old header (the count is the partial fill), a
  failed make keeps the zeroed header, and a nil payload for a non-zero
  size reports `Out_Of_Memory`;
- multi-result procedures whose hidden result buffer holds aggregate
  (memory-object) results too: the callee blits each aggregate into its slot
  and callers address/blit the slots, so union error types flow through
  `or_return`; a pruned empty body zeroes the buffer and returns;
- `assert`/`panic` as a Trap carrying the message address: the encoder writes
  the bytes to stderr and exits 1 (the direct emitter's behavior, including
  the generic message for non-literal operands);
- `transmute` between aggregates and scalars through a typed temp object, and
  same-word pair transmutes;
- `real`/`imag`/`jmag`/`kmag` components: the pair words of a complex128, the
  packed f32 halves of a complex64, and the `[i, j, k, real]` storage slot of a
  quaternion (quaternion64's f16 components still hit the f16 gap);
- complex values: `complex(re, im)` construction and `1i` (complex128 as a
  {real, imag} pair, complex64 as the packed halves), component-wise add/sub
  for both widths, loads/stores (complex128 through the pair legalization),
  word-wise `transmute` between complex128 and u128/i128, and conversions
  between complex32/complex64/complex128 (component-wise, f16 through the bit
  helpers); quaternion64/128/256 conversions convert each `[i, j, k, real]`
  slot;
- `raw_data` of slices/strings/dynamic arrays/arrays, `abs` (float sign-bit
  clear, signed-integer select), `count_leading_zeros`/`count_trailing_zeros`
  (zero-masked bsr/bsf at the operand width), `len`/indexing/slicing of
  dynamic arrays, and bit sets of any width: membership/`in`, literals,
  equality, subset orderings, union/intersection/difference/complement and
  compound assignment. Sets up to 16 bytes are one/two integer words
  (one-word sets work through a Bitcast to their storage integer); wider sets
  are memory objects whose operations are word loops over the backing
  storage;
- union and `any` type switches (`switch v in u`) with per-case payload
  binding (value copy, blit for memory objects, address for ref bindings,
  whole-value default), type assertions `u.(T)` both aborting and as the
  `v, ok :=` slot pair, and implicit conversions to `any` (an addressable
  source aliases its address, like the direct emitter);
- `syscall(number, args...)` with up to six arguments moved into the ABI
  registers as one parallel group, and `#caller_location`;
- the machine-state builtins the direct emitter expands inline at the call
  site: `stack_pointer`/`frame_address`/`return_address`/
  `address_of_return_address` (rsp, or rbp walked `level` frames up, then
  the return-address slot or its address), `read_cycle_counter` (rdtsc
  combined into one 64-bit word), `x86_cpuid`/`x86_xgetbv` (the
  instruction, the direct emitter's feature filter, and the four/two
  results stored into the multi-return buffer at its slot offsets),
  `debug_trap` (int3), and `valgrind_client_request` (the zero its stub
  returns; the real request sequence is unimplemented in both backends);
- atomics: `atomic_load`/`atomic_store` as plain word accesses (acquire/
  release on x86-64), `atomic_add`/`atomic_sub` as `lock xadd`,
  `atomic_exchange` as `lock xchg`, `atomic_and`/`or`/`xor` as a
  `lock cmpxchg` retry loop, the compare-exchange as `lock cmpxchg`
  (including the `v, ok` pair and the or-check forms), and fences as
  no-ops. The memory-order arguments are ignored, exactly like the direct
  emitter;
- the overflow intrinsics `overflow_add`/`overflow_sub`/`overflow_mul` for
  every 8/16/32/64-bit integer type: the wrapped result is a plain
  add/sub/mul and the did-overflow flag is derived with comparisons only
  (M8.105 evidence). The two-value forms (`v, ok :=`, `v, ok =`,
  `return overflow_add(...)`, `or_return`/`or_else`, a union target and a
  multi-result argument) lower through the same pair; 128-bit operands fall
  back to the direct emitter;
- thread-local globals (`@(thread_local)`): their address is the direct
  emitter's own TLS sequence - `fs:[0] + offset` with a `Tpoff32`
  relocation in a dynamic executable, the runtime registry helper when
  freestanding - shared by both backends (`emit_tls_addr`), including the
  per-procedure TLS bookkeeping the emission caches replay;
- array-to-slice conversions (`[]T{a, b}`, `arr[:]` in conversion form) and
  slicing multi-pointers (`p[lo:hi]` with an unknown length, `p[lo:]` as a
  pointer);
- bit-set comparisons with Odin's semantics: bit equality for `==`/`!=`,
  subset/superset (`(x &~ y) == 0`) for the orderings, word by word;
- the implicit context: the context local is materialized (the 112-byte
  struct or the runtime's pointer form), the incoming context is an entry
  parameter, entry points initialize it through the runtime's
  `default_context`, and calls to context-taking callees carry it,
  including compound literals of it (`context.allocator` and friends);
- map operations: `m[k]` (value and address forms), the `v, ok := m[k]`
  pair, `k in m`, `m[k] = v`, `delete_key`, `clear` and `len`, through the
  runtime helpers with the packed-cell address math of the direct emitter;
  `make(map[K]V[, allocator])` (a zeroed Raw_Map header carrying the
  allocator), map literals (`map[K]V{k = v, ...}`: the same header, then one
  set-helper call per entry; an empty literal is just the header) and
  `for k, v in m` (the table walk: slot order, empty and
  tombstoned slots skipped, key/value by copy or `&` reference, `break` to
  the exit and `continue` to the increment block);
- `for c, i in s` over UTF-8 strings, cstrings and pointers to them: the
  direct emitter's rune decoder (lead/continuation validation, overlong and
  surrogate rejection, malformed bytes as U+FFFD with width one), `c` the
  rune and `i` the byte index; and over UTF-16 strings (string16/cstring16):
  surrogate pairs combine into one code point (width two), unpaired
  surrogates become U+FFFD (width one), `i` the code-unit index;
- 128-bit integer pairs in arithmetic beyond the selector's word ops, word
  by word like the direct emitter: shifts by a constant or a dynamic count
  (saturating at 128, signed right shifts fill the sign), multiplication
  (low 128 bits), division/remainder/modulo (a restoring long division with
  signed sign fixups; a zero divisor faults like the hardware divide error),
  and complement/negation;
- spread `append(&d, s...)` for dynamic arrays (the source header is read
  before the grow and its bytes copied after the length), and `clear` of
  slices, dynamic arrays and SOA containers (the length word is zeroed);
- dynamic array literals (`[dynamic]T{a, b, ...}`, with the frontend's
  `#+feature dynamic-literals` gate): a header made empty with capacity
  `len(args)` (the context allocator, like `make`) and one element append per
  argument - capacity is exact, so nothing grows; scalars store, aggregates
  and pairs stage as memory objects. len, indexing and a later append then
  read the same header;
- fixed-capacity dynamic arrays (`[dynamic; N]T`): inline element storage,
  length/index/slicing, append with partial-capacity truncation, and `pop` /
  `pop_safe`. Append and safe pop return counts/status without an allocator
  or context; spread sources are slices such as `a[:]`;
- static `type_info_of(T)` as a patched Type_Info address and the dynamic
  form `type_info_of(id)` as an index into the generated type-info table
  (plus the `type_info_base` unwrap of the Named chain), `len` of maps,
  bool <-> integer conversions through the one-byte representation, and nil
  comparison of map/dynamic-array headers (their data word);
- 16-byte SIMD (`#simd[N]T` whose size is 16) as the `Vec128` value class:
  one whole XMM register per value, `movups` moves to and from memory,
  packed lane add/sub/and/or/xor (integer `padd*`/`psub*`/`pand`/`por`/`pxor`
  or float `addps`/`addpd`/`subps`/`subpd`/`mulps`/`mulpd`/`divps`/`divpd`),
  lane shifts by a vector count or a scalar (the uniform-count packed form
  with the direct emitter's scalar fallback), `pshufd` shuffles and general
  lane-granular shuffles (multi-source, sub-dword) through memory temps,
  lane-wise compares to a mask for every predicate (`pcmpeq*`/`pcmpgt*` for
  integer lanes, the sign-bit flip for unsigned ones, `cmpps`/`cmppd` for
  float lanes; f16 lanes widen to f32 lane by lane at lowering, and 64-bit
  integer ordered compares walk the lanes scalar because SSE2 has no packed
  64-bit compare - see M8.112), lane-wise
  select (built from xor/and/xor), horizontal reductions (and/or/xor by
  folding, min/max/add/mul by a scalar lane walk; f16 lanes reduce through
  the wide lane loop), vector literals, lane indexing/extract/replace, SIMD
  transmutes, and SSE + SSEUP parameters/results as one whole XMM register.
  Half vectors have no packed arithmetic: an arithmetic or negating
  operation spills the XMM word and runs the wide lane loop (widen to f32,
  operate, round back).
- wide SIMD (`#simd[N]T` whose size is not 16, including 8-byte vectors) as a
  memory object: locals/parameters/results, literals, whole-value copies,
  lane indexing, swizzles/shuffles, `simd.extract`/`simd.replace`,
  element-wise add/sub/mul/div/rem/bitwise as unrolled lane loops (plus
  compound assignment and unary negation), mask comparisons
  (`simd.lanes_*`), shifts by a vector or scalar count (float counts keep
  their bit pattern), `simd.select` with any mask/data lane widths,
  horizontal reductions, `simd.min`/`max`, and the bit-gather extracts up to
  the two-word bit set (see the M8.112, M8.111 and M8.98 evidence). Remaining
  fallback: f16 `min`/`max` (the direct emitter's f16 arithmetic stores the
  left operand back). 12-byte vectors cross calls as one XMM register
  (SSE + SSEUP) since the M8.101 selector work.

  compound assignment, unary negation and lane-type conversions), mask comparisons
  (`simd.lanes_*`), shifts by a vector or scalar count, `simd.select`,
  horizontal reductions, `simd.min`/`max`, and the bit-gather extracts
  (see the M8.111, M8.112 and M8.98 evidence). Half lanes widen to f32 per
  lane for arithmetic, min/max and reductions. Remaining fallbacks: a shift
  count of float type, `simd.select` whose mask and data lane sizes differ,
  bit-gather of a set wider than 8 bytes, and 12-byte vectors around calls
  (SSEUP).

Everything else falls back per procedure to the direct emitter. The fallback
count is printed with `-show-timings` as
`timings: ssa backend: N proc(s) emitted, M fell back to direct, ...`.

## Per-procedure fallback policy

A procedure is emitted by the SSA backend only when it lowers, selects, and
*every procedure it calls* is either SSA-emittable or takes no context
(`has_context == false`; greatest fixpoint over the call graph, recursion
allowed). SSA procedures do not carry a context value, so this rule
guarantees an SSA caller never calls a direct-emitted callee that might use
its context; a context-free direct callee manages its own calls, foreign
ones included. Direct code may call SSA procedures (the SSA side ignores the
context register). Foreign procedures themselves are still rejected by
lowering (they have no body to emit), though calls to them are supported.

Shapes the IR lowering or selector does not model fall back per procedure:
bit-set operations on sets wider than 16 bytes, indirect variadic calls,
deferred calls on a single-result shape the direct emitter does not stage
(a float scalar, by value or by pointer), complex32 shapes that need
the f16 components (arithmetic, component access, comparisons and
scalar conversions; pure movement of the 4-byte word lowers, M8.142),
`#simd` f16 lane arithmetic on 16-byte vectors (f16 comparisons are covered), sret call
conventions the selector does not build, unmodeled
`__builtin$*` stubs, and the simd/matrix builtins outside the covered
forms. Aggregate hashing is not covered either; matrix/quaternion/simd
equality is outside the subset.

Map indexing, membership, insertion, deletion and clearing lower through
`map_lookup_dynamic`/`__dynamic_map_set_without_hash`/`map_erase_dynamic`/
`map_clear_dynamic` and a Map_Info reference patched like a procedure
address; those runtime helpers are builtin wrapper procedures, which SSA
procedures may call. `len(m)` reads the header directly.

## IR passes (M8.4)

`src/ir/mem2reg.odin`, `src/ir/simplify.odin`, `src/ir/passes.odin`. Opt-in with
the SSA backend; the direct emitter is untouched.

- **mem2reg / SSA construction**: promotes entry allocas whose address never
  escapes (only used as the pointer operand of `Load`/`Store`) with the
  sealed-block algorithm of Braun et al. (2013). Blocks are processed in RPO, a
  block seals once every predecessor is processed, reads in unsealed blocks
  create incomplete phis filled at seal time. Loads become the reaching value
  and the alloca/load/store instructions are dropped. Address-taken locals
  (`&x`, `is_ref`, soa/for-ref) stay in memory. `types.elem_of` gives the phi
  type; no dominance-frontier precomputation.
- **Constant folding**: in-place fold of integer/float arithmetic, compares,
  extend/truncate/bitcast/int-float conversions, `Select` on a constant
  condition and `Copy` of a constant. Division/remainder by a constant is not
  folded (it can trap) and NaN float compares are left alone (unordered
  semantics are architecture-specific). Sub-64-bit results are normalized
  exactly like lowering does.
- **Copy propagation**: union-find over `Copy` results and trivial `Phi`
  results (one distinct incoming value, ignoring self references), then one
  operand rewrite and removal of the dead copies/phis.
- **GVN (M8.8, dominator cost M8.9)**: value numbering over pure
  instructions (keyed by kind, type, sub-opcode, pointer-math payload and
  operands) carried along the dominator tree with a scoped table, so repeats
  in dominated blocks are unified too and sibling branches never see each
  other. Memory operations, allocas, phis and calls are excluded; the
  duplicate is replaced by its canonical value and dropped. M8.9 computes the
  dominator tree with the iterative Cooper et al. algorithm over RPO (the
  verifier's own computation) and walks it with an explicit stack, replacing
  the bitset fixpoint and per-block child rescans: near-linear in
  blocks/edges, and it also fixed an idom bug on long block chains.
- **Store-to-load forwarding (M8.6, dominator-scoped M8.9)**: a load of an
  address stored to earlier becomes the stored value. The (address -> value)
  map is carried along the dominator tree, so a store in a dominating block
  forwards into dominated blocks while siblings never see it. Aliasing rules
  keep it sound: a store through an address not provably disjoint
  (different alloca/global roots or non-overlapping constant offsets)
  invalidates tracked entries, blit/zero/call clear the map, loop headers
  drop inherited entries (the back edge may rewrite memory), and endian
  types are skipped.
- **Dead code elimination**: mark from side-effecting roots (`Store`, `Blit`,
  `Mem_Zero`, `Call`) and terminators, walk operands and phi incoming values,
  sweep unmarked pure instructions. `Alloca`/`Load`/arithmetic are pure.
- **Block cleanup**: `Cond_Br` on a constant condition (or with identical
  targets) becomes `Br`, removing the dead edge's phi incoming; a block is
  merged into its only predecessor when that predecessor has no other
  successor; unreachable blocks are removed (edges from them are dropped from
  preds and phi lists first).

The pipeline is fixed: mem2reg once, then at most 3 rounds of
`const_fold -> copy_prop -> gvn -> store_forward -> block_cleanup -> dce`,
stopping when a round changes nothing. `ODINC_DEBUG_IR_VERIFY=1` runs the IR verifier after every pass;
`ODINC_DEBUG_IR_DUMP=1` prints the textual IR after every pass (a procedure-name
substring in `ODINC_DEBUG_IR_DUMP_PROC` narrows the dump). `-show-timings`
reports the totals on a second `ssa passes:` line.

## Register allocation (M8.3)

`src/backend/x64/ssa_regalloc.odin`:

- **Liveness**: block table over the flat MIR list (every `Label` starts a
  block), CFG edges from every branch in a block (a block may hold a `Jcc`
  followed by more code and a `Jmp`), and standard backward dataflow for
  block live-in/live-out sets.
- **Live intervals**: per vreg over doubled instruction positions (`[start,
  end)` half-open; a def starts at `2p+1`, a use ends at `2p+1`, and all
  members of a parallel-move group sit at `2p`, so a group's destinations
  interfere with all of its sources while an ordinary copy's destination
  may coalesce with its source). Loop extension across back edges plus a
  backward extension for values live-in to a block but defined later in
  layout order (loop-carried values and phi results).
- **Banks**: GP and XMM. As of M8.7 every register except rsp/rbp is
  allocatable (14 GP, 16 SSE); the encoder's scratch usage is modeled as fixed
  clobber points (see the M8.7 section).
- **Fixed ABI intervals**: calls are clobber points occupying both halves of
  their position for every caller-saved register. A value whose interval
  covers a call can only take a callee-saved GP register (all XMM registers
  are caller-saved, so XMM values crossing calls spill). Used callee-saved
  registers are saved in the prologue and restored in the epilogue.
- **Spill weights**: `10^loop_depth` per use, normalized by interval length,
  with a `1 + 2*calls_crossed` bonus for call-crossing values. Lowest-weight
  eviction, whole-interval spilling (no splitting yet), and spill slot reuse
  for non-overlapping intervals (8/16-byte slots).
- **Pairs**: 2-word values (`Pair_Int`/`Pair_Float`) get one interval with two
  registers from the same bank, or a 16-byte slot. The M8.3 encoder subset has
  no pair operations yet, so this is exercised by unit tests only.
- **Move hints**: `Mov dst, src` pairs prefer each other's register (checked
  against interference), and self-moves are eliminated after assignment.
- **Parallel moves**: phi edge groups and ABI argument groups are resolved
  after allocation (dependency ordering, cycle breaking through
  `r11`/`xmm15`, self-move elimination).
- **Prologue**: entry parameters are one parallel copy from the ABI registers
  to their assigned locations (registers or slots), then stack parameters are
  loaded. The epilogue restores callee-saved registers before tearing down
  the frame.

The reference allocator stays available with `-ssa-regalloc:spill`; its
output is byte-identical to M8.2 (verified against the pre-change compiler).

### Register allocation (M8.5): splitting and rematerialization

Splitting turns a live interval into a chain of *segments* `[start, end)` with
one location each (`M_Alloc.segs`, `seg_head`):

- **Split the head, spill the tail (M8.17).** Under pressure the allocator
  compares spill weights. When an active segment is the cheapest victim it is
  split at the current position: the head keeps its register for the positions
  before the split and the remainder of the range lives in the segment's slot
  (the victim's register is handed to the interval that needed it). The tail
  is deliberately not re-queued for a second chance at a register: the tail's
  short segments then need a restore move at the loop latch, which measured
  worse than the folded reloads a plain spill gets (pressure_loop 244M vs
  210M retired instructions; see M8.17).
- **Rematerialization.** Constants (`Mov_Imm`, 32-bit immediates) never take a
  register under pressure: every use becomes an immediate and the defining
  move is dropped by the rewrite. Split tails of `Alloca`/`Global_Addr`/
  `Proc_Addr` re-emit the definition into their new register instead of
  reloading the slot. Spill slots are still reused across non-overlapping
  segments (8/16 bytes).
- **Splits respect the back edge.** A value live at a loop header is never
  split *inside* that loop: after the back edge the next iteration reads
  positions before the split point, which would map to the head's clobbered
  register. Loop ranges come from the liveness back edges; splitting at or
  before the header, or after the latch, stays allowed (the whole loop remains
  in one part). A value defined inside the loop body is redefined every
  iteration and can split anywhere. The back-edge test uses the value's
  *interval* start (pinned to the header by the live-in extension), not the
  current segment's start: a split tail begins at a use and would otherwise
  look loop-local.
- **Splits stay within a block (M8.10), and the store must dominate every read
  (M8.14).** The head's value is stored to the spill slot at the split point
  and reloaded at the next use; a path that reaches the use without executing
  the store would read stale slot contents (the bug behind the self-host
  miscompile). The split is declined when the store and the first reload are
  not in the same block (jumps only target block starts, so straight-line code
  between them cannot be entered in the middle), and also when any later read
  of the tail is in a block the store does not dominate - the same-block check
  alone is vacuous when the next use is the split point's own group source.
  The interval that needed the register is spilled instead.
- **Boundary moves are one parallel copy.** All location changes starting at
  one instruction are resolved together, so a reload cannot clobber a register
  another reload still reads; rematerializations run after the moves that read
  their destination.
- Stats: `-show-timings` reports `N split(s), M remat use(s)`.

### 2-word values (M8.5)

`M_Operand` carries a word index; selection legalizes 2-word operations into
one MIR instruction per word so a pair vreg keeps a single interval with two
registers (or a 16-byte slot), which is exercised end to end.

- Covered: `string`/`[]T`/`any`/`complex128` parameters (register words from
  `word_is_float`/`word_reg`, or stack), pair locals (`Alloca`/`Load`/`Store`),
  pair copies and phi edges (one parallel-move group per copy), `len()`
  (`Pair_Hi`), zero constants, prologue moves for pair parameters, 16-byte pair
  spill slots, 2-word returns (`rax:rdx` or `xmm0:xmm1`), 2-word call arguments
  and results inside SSA code, pair bitcast between equal classes, word-wise
  bitwise operations, 2-word add/sub with carry (`Adc`/`Sbb`), equality and
  ordered comparisons (high word first, low word gated on equality), i128
  literals/conversions, and indexing a string or slice (bounds check with a
  `Trap`).
- Not covered yet (the procedure falls back to the direct emitter):
  string/slice/complex comparison (contents, not words), slicing a pair,
  and 2-word values in switches or multi-returns.

### Machine verifier (M8.5)

`src/backend/x64/ssa_verify.odin`, run before the rewrite: segment chains are
ordered and cover every use/def position; each location is a valid bank/word
count (2 distinct registers of one bank for pairs, 8/16-byte slot otherwise);
no two live values share a register or slot at any point (swept per location);
call-crossing values use callee-saved GP registers only; every callee-saved
register used is saved; slots and allocas stay inside the frame. A second check
after the rewrite rejects leftover virtual registers or parallel-move groups,
runs definite assignment over the spill slots, and checks the spill-store
provenance the rewrite recorded (see "Spill-store provenance" below).
The x64 unit tests call it directly, and `ODINC_DEBUG_SSA_VERIFY=1` runs it in the
driver (used for the full e2e run below).

### Post-allocation peepholes (M8.5)

`src/backend/x64/ssa_peephole.odin`, only on the linear-scan output (the
all-spilled reference stays byte-identical):

- redundant sign/zero extension elimination: a `Normalize` whose extension is
  already guaranteed by a preceding `Ext`/`Normalize`/`Mov` on the same
  register (tracked with per-register width/signedness facts) becomes a plain
  move or disappears;
- re-fusing a materialized compare with its branch: `Cmp; Setcc d; Test d;
  Jcc Ne` becomes `Cmp; Setcc d; Jcc <pred>` (`Setcc` does not modify flags).

Both peepholes keep their facts along straight-line code only: a `Label`
starts a block that other predecessors can jump to, so the extension facts and
the pending compare are reset there (M8.11). `Adc`/`Sbb` count as flag writers
too, since the 2-word add/sub legalization puts them right after the
flags-setting low word. The rewrite also keeps the old instruction slice alive
until it is done: `defer delete(fn.insts)` after `fn.insts = out` frees the new
slice (Odin evaluates deferred operands at scope exit), which left every
linear-scan procedure reading freed MIR (M8.11).

### Register allocation (M8.7): the full register file

The encoder sequences use fixed scratch registers, so those registers used to
be reserved outright (9 of 14 GP, 13 of 16 SSE). Since M8.7:

- `m_instr_scratch` (in `ssa_encode.odin`, next to the encodings it describes)
  reports exactly which registers each instruction's sequence writes as
  scratch, depending on the operand shape (e.g. an integer ALU op with a
  register destination only clobbers rcx, because it accumulates in the
  destination).
- The allocator indexes those clobber points per register and computes a
  clobber mask for every live range; a register cannot be assigned across a
  point where it is clobbered - the same fixed-interval mechanism as call
  clobbers. Operands are live at their instruction, so a sequence never finds
  an operand (or a bystander) in its way.
- `Lea`, `Alloca`, `Global_Addr` and `Proc_Addr` accumulate directly in a GP
  destination register instead of staging through rax, removing a common
  clobber. Since M8.16 parallel moves break cycles through an 8-byte frame
  temp instead of r11/xmm15 (the pre-allocation group itself clobbers no
  register; its concrete Mov encodings preserve every register they touch),
  so R11 and XMM15 are allocatable again. The first instruction still reserves
  rax/xmm0 for the prologue's parameter moves.
- The machine verifier checks that no live value sits in a scratch register
  over its range.
- The legacy registers are tried first, so low-pressure code keeps the M8.6
  assignments; the recovered ones are used under pressure.

Spills fall on the pressure benchmarks (20-value loop 14 -> 11 spilled, 85 in
registers; 20-value straight line 12 -> 9). The instruction-count effect is
mixed: fib and the call-heavy loop are unchanged, the 20-value loop body is
~4% higher (more values kept across the loop body trade folded memory
operands for extra moves). Tuning that trade-off is future work.

M8.16 also added whole-segment eviction: a victim that cannot be split
(loop-carried across the back edge, or a split whose spill store would not
dominate its reload) moves to a slot as a whole segment and its register goes
to the higher-weight interval. On `pressure_loop` this lets the short-lived
loop temporaries take the last GP register instead of every long-lived value
holding one; with R11 reclaimed the micro is 310M -> 244M retired
instructions (29 spilled segments, 114 in registers).

### Loop-carried splitting: the restore plan (M8.127)

A value live at a loop header flows around the back edge, so a split at a
position `p` inside the loop (`ra_split_unsafe`) is only sound with per-range
locations: the head `[start, p)` keeps its register for the next iteration's
header reads, the tail `[p, end)` lives in its spill slot, a
slot->register restore move runs before every unconditional latch jump back
to a head block, and the header register stays reserved against values
live-in to a spanned header (their next-iteration reads come from that
register), while body-local values may reuse it. `ra_loop_split_plan` proves
the shape or declines with a precise reason (rematerializable or Vec128
values, a value not live-in to every spanned header, a latch without an
edge to its header, or a conditional tail->head edge whose taken-edge
trampoline cannot be placed safely); declines keep the whole-segment spill
fallback. Conditional tail->head edges restore on a trampoline block the
rewrite appends at the end of the function (M8.144): the Jcc is redirected
there, the slot->register restore runs only on the taken edge, and the
fallthrough exit path is untouched. 2-word values are covered since M8.137: the head keeps both
registers, the tail is the 16-byte slot pair, both head registers are
reserved the same way, and the latch restore moves both words. The earlier
reasoning here - that the head register could never be freed - no longer
holds: it is freed for the body on every iteration and
restored at the latch, which is what `test_loop_carried_value_splits_inside_loop`
asserts. Splits at/before the header or after the latch remain the plain
segment-boundary case.

### Spill-cost tuning (M8.8)

This backend folds most reloads into memory operands, so a spilled value
usually costs one store while keeping it in a register can cost moves:

- a constant used once is always rematerialized (the use materializes the same
  immediate with or without a register), freeing the register for something
  that cannot fold;
- eviction requires the victim to weigh at most half of the current interval,
  because evicting for an equal trade adds boundary moves for a spill that
  would have folded.

### Encoder support

`src/backend/x64/ssa_encode.odin` keeps using fixed scratch registers, which
are never allocated, so every M8.2 sequence stays valid for any assignment.
ALU and SSE operations accumulate in the destination register when it has
one (2-address form) and fold a spilled second (or, for commutative ops,
first) operand into the instruction's memory form; the fold count is reported
as `folded reload(s)`.

## Randomized codegen differential (tools/codegen_fuzz.py)

`tools/codegen_fuzz.py` generates seeded, small, well-typed Odin programs and
executes them differentially: every program is compiled three ways - odinc
direct, odinc `-backend:ssa`, and the official oracle - and the three
binaries' stdout and exit codes are compared. It complements the hand-written
INTERP/PAIR corpus in `src/ir/lower_test.odin` with randomized coverage.

**Coverage.** A program is a handful of independent blocks, each rendered as
its own procedure (so block deletion is always a valid shrink). Block kinds:
integers of every width (i8..i128, u8..u128) with `+ - * / % & | ~ &~`,
comparisons, min/max/abs, boundary values and wrapping, compound assignments,
constant and variable shifts at 0, width-1, width and past width; f16/f32/f64
arithmetic, comparisons and conversions; bools; runes; enums (u8- and
i16-backed) with bit_sets (incl/excl, `in`, `card`, transmute); arrays
(indexing, value copies, iteration), slices (sub-slices aliasing the backing
array), dynamic arrays (append/resize/pop), maps (int and string keys,
lookups, `in`, `delete_key`, iteration folded order-independently); structs
(field mutation, copies, pointers to fields), unions (type switch and
two-value assertions); pointers (to locals, elements and fields, through
procs); multi-return and named-return procedures, `defer` (reverse order, in
loops, on named results); switch/if/for (continue/break/while/range); 128-bit
arithmetic, division and shifts (including `u128` struct fields); endian-backed
fields (`i16be`..`u64be`, `i32le`, `u64le`) with stores, loads, compound
assignments, pointers to them and raw memory images, nested structs whose
fields are endian-backed with a union holding an endian variant, arrays
(multi-dimensional arrays iterated with nested range loops), slices of
structs with element and pointer mutation, strings (comparison, indexing,
slicing, rune iteration, constant concatenation, runtime formatting),
procedure values and callbacks (`proc(int) -> int` passed, stored and
called), `#force_inline` procedures and switches over enums with several
members per case; conversions between every representation; and
package-level constant folding (`when` included). Every computed value is
printed, so stdout is a complete trace of the program's results.

**Determinism.** No time, randomness, pointer value or map iteration order is
printed - the reference's own map iteration order varies run to run, so map
iteration is folded into order-independent sums instead. Each compile/run is
capped (`ulimit -v 8G` plus timeouts) and runs in its own /var/tmp scratch
directory.

**Triage.** A mismatch is classified as a miscompile (odinc vs oracle) or a
backend divergence (direct vs SSA only), saved with all three outputs, and
minimized by greedily deleting blocks and then individual lines while the
same mismatch signature persists; every candidate is recompiled, so invalid
programs are rejected.

**Results.** 20 seeds x 300 programs = **6000 programs: 0 mismatches, 0
invalid** (3.24 programs/s with 8 workers, shrinking enabled), after the
round-1 runs of 1800 programs (9 seeds x 200) on the same harness. The
minimizer was validated separately (a 4-block/116-line program shrinks to the
single offending line in 11 compile attempts), and the endian block was
proven to catch a real bug: against the pre-fix direct emitter it reported
20/20 programs, and its minimized repro was a bare `x.v = u64be(180)` store
followed by a raw read of the field's memory image.

**Finding (fixed): float conversion of a typed signed `Int_Literal`.** The
first 30-program campaign found `f64(i32(-7))` evaluating to `1.8446744e19`
(the f64 of the sign-extended two's complement image read as unsigned;
`f32` and `f16` gave the same wrong magnitude and `+Inf`) in both backends,
so the checked constant itself was wrong. A typed signed `Int_Literal`
stores its value sign-extended, but `checked_const_int_value128` read every
literal as a non-negative magnitude; the checker's float coercions
(`coerce_expr` and the conversion-call fold) trusted that. It now reads a
typed signed literal as signed (narrow values through their sign-extended
low word, 128-bit values through `int_hi`), and the two float-coercion sites
go through it. `u32(4294967289)` and positive values were already correct;
i8/i16/i64 happened to be right because their folds fell back to the exact
constant evaluator, while i32/rune fit the wrong fold. Regression:
`const_float_conversion_signed_literals` in `tests/e2e.sh`.

## Evidence

## M8.240 (tentative) OLS codegen-quality round under -backend:ssa: immediate ALU/cmp operands

**Summary.** Built, ran and profiled OLS under `-backend:ssa`, ranked the
SSA-specific wastes in its code, and closed the top one: a constant ALU or
compare operand was materialized into a register (small values as
`push imm8; pop reg`) instead of using the x86 immediate forms. The OLS
test suite executes **3.0% fewer instructions** and the OLS text shrinks
1.3%; the SSA micro benchmarks get 1.2-1.5x faster. The blit unroll cap
was re-measured on the real program and on a copy microbench and kept at
512.

**Baseline** (`ODINC_NO_CACHE=1`, `ODIN_ROOT=/home/yuzer/code/Odin`,
`-o:speed -no-bounds-check`, OLS at its checkout, `ols version dev`):

| measurement | SSA | direct |
| --- | --- | --- |
| OLS exe | 5,285,408 B | 5,580,320 B |
| OLS text (module dump) | 4,953,152 B | 5,249,402 B |
| OLS test exe | 7,010,880 B | 7,416,384 B |
| `ols version` startup | 0.00 s, 6,692 KB RSS | 0.00 s, 7,600 KB RSS |
| OLS suite | 1115/1115 pass | (segfaults in `action_invert_if_*` tests, pre-existing, not this round) |
| OLS suite instructions | 344.2-346.3 G (median 344.3 G) | - |
| hello | 413,584 B | 421,776 B |
| bst | 454,672 B | 471,056 B |

**Profiling.** `perf record -e cycles:u` on the OLS test binary (fixed
random seed), symbolized by joining the addresses with an
`ODINC_DEBUG_SYM_MAP` dump and the `ODINC_DEBUG_SSA` link-layout line
(module offset 0 at vaddr 0x400f80). Top procedures by sample share:

| procedure | share |
| --- | --- |
| `map_cell_index_dynamic` | 9.46% |
| `map_lookup_dynamic` | 6.80% |
| `hodgepodge_sorted_at_scale$N` | 6.56% |
| `map_log2_cap` | 3.50% |
| `map_kvh_data_dynamic` | 3.40% |
| `map_probe_distance` | 3.02% |
| `__odinc_nested_..._track_free` / `copy` | 2.8 / 2.8% |
| `map_insert_hash_dynamic_with_key` | 2.72% |
| `tracking_allocator_proc` | 2.30% |

The hottest procedures are core map runtime code whose SSA and direct
sizes are identical (`map_cell_index_dynamic` 304 vs 308 B,
`map_lookup_dynamic` 1019 vs 1019, `map_log2_cap` 64 vs 64), so OLS's
runtime profile says nothing about SSA code quality - the SSA-specific
waste shows up in the static comparison below and in the micro
benchmarks.

**Static census** (whole OLS, SSA vs direct, disassembled module text):

| item | SSA | direct |
| --- | --- | --- |
| text | 4,887,031 B | 5,249,402 B |
| `mov` | 565,016 insts / 3.96 MB | 493,053 / 3.45 MB |
| `movups` | 148,100 / 1.04 MB | 93,430 / 654 KB |
| `push` + `pop` | 122,379 insts / 857 KB | 268,303 / 1.88 MB |
| `lea` | 88,166 / 617 KB | 117,178 / 820 KB |
| register-to-register `mov` | 207,263 | 46,255 |
| reg-reg `mov` in the 15 instructions before a `call` | 66,485 over 21,496 calls | 5,054 over 20,557 calls |

**Ranked SSA-specific wastes.**

1. *Constant operands materialized instead of immediate forms* (closed
   here). `add/sub/and/or/xor/imul/cmp` with an `.Imm` second operand went
   through `enc_load_gp` into RCX: `mov $0x989680,%ecx; cmp %rcx,%rsi`
   where `cmp $0x989680,%rsi` exists, and `mov $3,%rcx; imul %rcx,%r8`
   where `imul $3,%rsi,%r8` exists. The direct emitter always used the
   immediate forms.
2. *Call-site register shuffles*: 3.1 reg-reg moves per call on average
   (direct: 0.25). The ABI fixed hints only win when the value's segment
   covers the hint position and the ABI register is free; values live
   across the call must be copied. Not addressed: it needs allocator work
   and a careful measurement setup.
3. *Loop-carried phi and 2-address copies*: on `pressure_loop`
   (21 live-across-back-edge values, 14 GP registers) SSA executes 166M
   against direct's 124M even after fix 1; count = 20 chains x 6 + ~46
   moves/branches per iteration. Not addressed.
4. *Aggregate copies*: SSA `movups` is 1.04 MB against direct's 654 KB
   because blits up to 512 B are unrolled (direct switches to `rep movsb`
   at 48 B). Re-measured, kept - see below.
5. *`push imm8; pop reg` constant staging* is shared with the direct
   emitter and is a deliberate 2-byte size optimization, not SSA-specific.

**Fix: immediate forms for constant ALU and compare operands**
(`src/backend/x64/ssa_encode.odin`, commit `d40bc423`). When the second
operand is an exact i32 `.Imm`, the group-1 ALU ops and `cmp` use
0x83/0x81 (`imul` uses the three-operand `69 /r id`, which also removes
the copy of the first source into the destination). Measured:

| measurement | before | after |
| --- | --- | --- |
| OLS suite instructions | 344.5 G | **333.9 G** (-3.0%) |
| OLS exe / text | 5,285,408 / 4,953,152 B | **5,215,776 / 4,887,031 B** |
| OLS test exe | 7,010,880 B | **6,937,152 B** |
| hello | 413,584 B | **405,392 B** |
| bst | 454,672 B | **450,576 B** |
| `call_heavy` instructions (direct 100.0M) | 190.0M | **120.0M** |
| `pressure_loop` (direct 124.0M) | 209.0M | **166.0M** |
| `pressure_straight` (direct 100) | 149 | **112** |
| `fib30` (direct 64.6M) | 82.1M | **71.4M** |

**Measured and rejected: blit unroll cap 128.** Capping the unrolled
16-byte copy at 128 B (instead of 512) shrinks OLS 5,285,408 -> 5,117,472 B
(-3.2%) and the test exe 7,010,880 -> 6,838,848 B with the OLS suite
instructions and cycles unchanged (344.5 G / 375 G either way). But a hot
copy microbench (`[N]u8` copies in a 1M-iteration loop, 512-byte cap vs
128) shows the copies the cap would hand to `rep movsb` are much slower:
256 B 4 -> 11 ns, 512 B 7 -> 13 ns per copy. The unroll is what makes hot
copies fast, and OLS rarely copies that much, so the documented cap stays.

**Correctness.** `src/ir` 54/54, `src/backend/x64` 146/146, `src/sema`
64/64 (official Odin compiles the test packages, `ODINC_BIN` is this
compiler), OLS's own suite under `-backend:ssa` 1115/1115, hello prints
`hi` on both backends and stays under 500 KB, an LSP smoke session
(initialize, didOpen, hover, documentSymbol, completion, shutdown)
against the SSA-built OLS answers every request and exits 0.
`tools/codegen_fuzz.py` (seeds 1-5, 300 programs, direct vs SSA vs
oracle): 0 findings. The default e2e suite passes 1590/1590; the
forced-SSA sweep (`ODINC_BACKEND=ssa ./tests/e2e.sh`) is 1545 ok / 43
failed, and all 43 are the incremental / daemon / emit-replay / session /
interface-cache family that the driver gates on the direct backend by
design (the same triage as M8.104 and M8.234 - the family has grown from
29 to 43 cases since), with no semantic failure. The incremental cache
and interface store checks pass, and the only failing unit package is
`src/backend/llvm` (`test_emit_llvm_scalar_corpus`, a pre-existing
failure in the paused LLVM backend).

**Round 2** (after M8.240 was merged into main, rebased on top of the
zero-sized / invert-if encoder fixes, canonical type ids and a sema perf
round). Re-measured baseline: OLS exe 5,218,800 B, test exe 6,940,288 B,
suite 336.5 / 336.3 G instructions (median 336.4 G), hello 401,984 B
(233,940 instructions), bst 447,136 B. Three encoder-level fixes landed,
each measured on OLS and the SSA micros:

1. *Memory-to-memory moves* (`b6c7b901`): a `Mov` between two frame
   slots went through RAX saved on the stack (4 instructions, 10 bytes);
   `push qword [src]; pop qword [dst]` clobbers no register (2
   instructions, 6 bytes). `pressure_loop` 166.0 -> 146.0 M
   instructions, OLS test exe 6,940,288 -> 6,919,808 B, suite median
   336.4 -> 335.5 G. Cycles stay flat (median 69.3 -> 71.9 M on the
   micro, min 62.5 -> 65.1 M): four micro-ops either way, and the
   staged form has no store-forward chain.
2. *`imul` with a spilled multiplicand* (`6a58f9f1`): the three-operand
   encoding takes the memory source directly, one instruction instead
   of the load plus multiply. `pressure_loop` 146.0 -> 126.0 M,
   `pressure_straight` 112 -> 109, OLS test exe 6,919,808 -> 6,911,616 B,
   OLS exe 5,218,800 -> 5,198,320 B; suite interleaved A/B median
   336.3 -> 335.9 G.
3. *Commutative operand swap* (`59175f98`): when allocation put the
   second source of `add/and/or/xor/imul` in the destination register,
   the encoder still copied both operands around; accumulating the first
   source into the ready register needs no copy (the flags are
   identical). `call_heavy` 120.0 -> 100.0 M (exactly the direct
   emitter's 100.0 M), `pressure_straight` 109 -> 105, `fib30` 71.4 ->
   68.7 M, OLS test exe 6,911,616 -> 6,899,328 B, OLS exe 5,198,320 ->
   5,190,128 B; suite interleaved A/B median 336.9 -> 335.1 G.

Final micro table (direct / SSA): `call_heavy` 100.0 M / **100.0 M**,
`pressure_loop` 124.0 M / **126.0 M**, `pressure_straight` 100 / **106**,
`fib30` 64.6 M / **68.7 M** - from 190.0 / 209.0 / 149 / 82.1 M at the
start of the round. Final OLS: exe **5,190,128 B** (-28,672, -0.55%),
test exe **6,899,328 B**, text 4,880,892 B, suite **335.1 G** (median,
-0.4%); bst 443,040 B; hello unchanged at 401,984 B.

**Call-site shuffles: investigated, no allocator change landed.** The
fixed-hint mechanism already records one preferred ABI location per
vreg word from the first `Mov` against a fixed register, and
`ra_pick_regs` honors it whenever the segment covers the hint position
and the register is free of active segments and loop reservations. The
moves that remain are not a missing hint: (a) a value live across the
call cannot stay in a caller-saved argument register, so its in/out
copies are inherent; (b) every argument register is live at the call at
once, so under pressure some hints must lose; (c) parallel-copy group
destinations interfere with their sources by construction
(`ra_build_liveness` gives group defs position `2i`), so a group pair can
never share a register even when the copy is the source's last use -
changing that would be a real allocator project with its own correctness
risk, and the near-call reg-reg count is essentially unchanged by this
round (66,485 -> 66,290 across 21,468 calls; direct 5,054). The
loop-carried / 2-address copy side is where the measured wins are.

**Round 2 correctness.** `src/ir` 54/54, `src/backend/x64` 148/148,
`src/sema` 64/64, OLS suite under SSA 1115/1115, codegen fuzzer 460
programs over seeds 1-3 with 0 findings, default e2e 1595/1595 PASS, and
the forced-SSA sweep 1550 ok / 43 failed with exactly the same 43 names
as round 1 (the incremental / daemon / emit-replay / session /
interface-cache family), no semantic failure. hello prints `hi` on both
backends (401,984 B SSA / 418,368 B direct, under 500 KB).


## M8.234 (tentative) Stack and frame size: the SSA self-build census, near-optimal layout, two stack fixes

**Summary.** Measured every SSA frame of a near-full SSA self build and the
stack the SSA-built compiler actually needs. The layout is close to its lower
bound (the unified pool spends 6.5% of its bytes above the maximum concurrent
request bytes, and no packing order tried does better), so the remaining
bytes are genuine long-lived data: two frontend locals that dominated their
procedures were moved to the heap, and the Alloca color choice now minimizes
growth instead of taking the earliest-ending color. Max SSA frame
43,008 -> **35,824 B**, the self-build total 2,468,800 -> **2,425,104 B**,
the OLS corpus -14,896 B (-0.52%), and a full `-backend:ssa` self build
completes under an **8 MB** stack.

**Census method.** `ODINC_NO_CACHE=1`, `ODINC_DEBUG_FRAME=1`,
`ODINC_SSA_MEM_BUDGET_MB=12000` (the default budget is half of `ulimit -v`;
at the 8 GB cap used for memory-guarded builds that budget demotes every
procedure to the direct emitter), `ulimit -v 16000000`,
`/var/tmp/odinc_ssa_dbg*` self build of `cmd/odinc` with
`-backend:ssa -o:minimal`. The run emits 5,946 of 6,288 procedures with SSA
(342 fall back). Frames are read from the `frame:` lines; composition from
`slots=`/`allocas=`/`outgoing=`; the pool comparison from `pack: area=...
peak=...` (peak is the maximum over positions of the summed sizes of the
requests whose span covers that position - a lower bound for any packing).

*Environment note:* the Odin checkout at `fbea30ba6` moved `core/runtime`
to `base/runtime`, and odinc does not implement the deprecated
`core:runtime` alias the official compiler still accepts, so a self build
against it needs a shadow `ODIN_ROOT` with `core/runtime -> ../base/runtime`
(or the alias). This is unrelated to code generation but blocks the
documented self-build command.

**Where the bytes are** (baseline, 5,946 procedures):

| part | bytes | share |
| --- | --- | --- |
| Alloca objects | 1,810,824 | 73.4% |
| outgoing call area | 205,808 | 8.3% |
| spill slots | 151,496 | 6.1% |
| fixed (callee-saved saves, scratch temp, alignment) | 300,672 | 12.2% |
| **total** | **2,468,800** | median 176 B |

**Largest frames** (baseline):

| frame | largest item | what it is |
| --- | --- | --- |
| `compute_ast_reachable` 43,008 B | `Ast_Reach` 41,848 B | reachability state (blooms, 512-entry head cache) |
| `check_impl` 35,824 B | many small items | recursive checker core; `Program` 2,992, `Checker` 1,360 x2 |
| `asm_check_outputs_assigned` 33,904 B | `[4096]u64` 32,768 B | the asm output-definition bit set |
| `check_expr_impl` 20,560 B | many small items | 4,324 items packed from 117,216 B |
| `const_eval_expr` 18,752 B | `[24]Builtin_Const_Def` 960 B | 2,913 items packed from 133,152 B |
| `hodgepodge_buffered_sort$N` 16,448 B x6 | `[512]E` | the sort swap buffer, one per instantiation |

**The layout is near its lower bound.**

- *Packing*: summed pool area 1,966,418 B against a 1,838,376 B lower bound,
  128,042 B (6.5% of the pool) above it. The two largest procedures are
  `check_expr_impl` 20,368 vs 19,416 B and `check_impl` 32,496 vs 29,488 B.
  Sorting requests by (start, end) instead of (start, size) gives 1,917,835 B
  (-0.06%), worst fit gives 1,982,834 B (+0.8%).
- *Alloca sharing*: 2,989,725 B of Alloca items across the corpus, of which
  2,114,835 B (70.7%) are provably confined and shareable; the rest escape
  (769,294 B through a `Mov` out of the class - a call argument or a frame
  slot, 31,981 B stored as a value, 28,856 B other) or belong to prologue
  objects (44,759 B).
- *Liveness holes* (surveyed, not landed): a block-boundary liveness count
  suggests large holes in many item spans (at the baseline, 50.2% of the
  item-span positions are not live across a block boundary; shareable items
  63,204,672 vs 31,671,471). The metric does not count liveness inside a
  block, so the true hole fraction is smaller and unmeasured. Exploiting
  holes needs set-based occupancy (a color reused by another object while
  its owner is not live), which the contiguous request model of
  `ra_frame_pack` cannot express, and per-class live sets stored as
  interval runs. Left open.

**Changes.**

1. `src/sema/asm_validate.odin`: `instr_defs` is a heap slice of
   `len(insts)` entries instead of a `[4096]u64` stack array (the bound check
   for templates over 4096 instructions disappears with it). This was the
   largest SSA frame in the compiler; the direct emitter's statement arena
   only partly recycled the array (39,200 B direct frame before, 7,056 B
   after), while the SSA layout paid for the whole object.
2. `src/sema/sema.odin`: `Ast_Reach` is heap-allocated in
   `compute_ast_reachable` (fields assigned one by one, so no 42 KB
   composite-literal temporary is materialized).
3. `src/backend/x64/ssa_regalloc.odin` (`ra_alloca_place`): when several
   colors are free at an item's span start, choose the one with the least
   growth (a color that already fits costs nothing; ties prefer the smallest)
   instead of the earliest-ending one. The earliest-ending color may be tiny
   and grow to the item's size, permanently adding that size to the area.

**Evidence** (frame bytes; before = main `739a4dc8`, after = this round):

| measurement | before | after | delta |
| --- | --- | --- | --- |
| max SSA frame | 43,008 | **35,824** | -7,184 |
| `compute_ast_reachable` (SSA) | 43,008 | 1,168 | -41,840 |
| `asm_check_outputs_assigned` (SSA) | 33,904 | 1,152 | -32,752 |
| `asm_check_outputs_assigned` (direct) | 39,200 | 7,056 | -32,144 |
| `compute_ast_reachable` (direct) | 101,512 | 18,816 | -82,696 |
| self-build total, common procedures (5,493) | 2,202,960 | 2,127,840 | -75,120 (-3.41%) |
| self-build total, all SSA procedures | 2,468,800 | 2,425,104 | -43,696 |
| OLS test corpus total (4,549 procedures) | 2,860,544 | 2,845,648 | -14,896 (-0.52%) |
| `src/ir` test corpus total (2,813 procedures) | 1,083,232 | 1,076,704 | -6,528 (-0.60%) |

The OLS and `src/ir` corpora are fixed programs, so they isolate the color
choice: 98 and 66 procedures win and none loses (OLS max unchanged at
44,672 B; `check_text` 9,248 -> 6,352 B in `src/ir`). The self-build totals
include the new code's own procedures (6,012 vs 5,946 SSA procedures), so
the common-procedure row is the comparable one; its 34 losses are the
compiler's own new/changed procedures (+288 to +560 B each).

**Stack.** The SSA backend cuts `check_expr_impl`, the deep-recursion driver,
from 605,088 B (direct) to 20,560 B. On the static call graph (the plan's
`ssa calls:` dump) the deepest acyclic chain sums to 110,880 B of frames, and
`check_expr_impl` sits in a 120-procedure SCC (max frame 20,560 B): the
empirical figures below imply a few dozen passes through that recursion.
Measured minimum stack (binary search with `ulimit -s`) for
`odinc check cmd/odinc`, the deepest real input:

| compiler build | min stack |
| --- | --- |
| direct | 2,432 KB passes, 2,304 KB fails |
| SSA | 800 KB passes, 768 KB fails (784-792 KB is the noisy boundary) |

The full `-backend:ssa` self build itself runs under the default 8 MB stack
limit of this environment (every census above did), so the 256 MB figure
recorded for the self build is stale - it predates the frame rounds. The
SSA-built compiler's own build (the self-host chain) was not re-measured
under a small stack, but its checker needs 800 KB for the same input and
code emission is iterative.

**Suites** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`, `ODINC_BIN`
set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54, `odin test
src/backend/x64` 142/142 (the new `test_alloca_layout_prefers_a_fitting_free_slot`
asserts 72 B where the earliest-ending choice gives 96 B), `odin test
src/sema` 57/57, OLS's own suite under `-backend:ssa` 1113/1113, the default
e2e sweep 1,506 cases with 0 failures, and the forced-SSA e2e sweep
(`ODINC_BACKEND=ssa ./tests/e2e.sh`): 1,478 cases pass, 29 fail - all in the
incremental / emission-replay / persistent-session / interface-cache family
that the driver gates on `backend == .Direct` by design (the same triage as
M8.104); no semantic case fails.


### M8.133 evidence

**Direct-emitter wide bit sets: byte tails, switch, nested equality**
(the three M8.125 findings outside SSA, now closed in the direct emitter;
SSA behavior unchanged).

Before: on a 17-byte set `s == t` and `t <= s` came out false for equal /
subset operands (the word loops compared the garbage bytes past byte 17
in the operand temps); `switch` on a 17- or 48-byte set always took the
default, and on a 12-byte pair set matched the low word only (`{1}`
matched `{1, 95}`); equal values compared unequal when the set sat in an
array, a union, or a struct made non-simple by a float field (the deep
equality compared storage addresses); and `w.s &~= ...` on a struct field
overwrote the `u8` fields after the set. The oracle and SSA were correct
in all of these.

After (identical output/exits across oracle, direct and SSA): the wide
binary, complement and compound-assignment loops move the trailing chunk
with the exact tail bytes (`emit_load_mem_chunk` / `emit_store_mem_chunk`
over `emit_load_bitset_tail` / `emit_store_bitset_tail`); the switch tag
temp is sized to the set and pair/memory-class cases compare backing
bytes chunk by chunk; deep equality over a >16-byte set compares the
backing bytes from the operand pointers instead of loading the
memory-class address as a register pair. The pre-existing masked-pair
semantics for exotic transmuted pair sets carrying unnamed bits are
unchanged (direct and SSA agree there; the oracle compares raw storage).

Evidence:

- `tests/e2e.sh`: `bit_set_wide_tail` and `bit_set_wide_tail_ssa`, exit
  42 on both backends (17/20/23-byte tails, 12-byte pair switch, 48-byte
  switch, nested struct/array/union equality, guard-field compound
  assignment). The `bit_set_wide_ssa` program now also passes under the
  direct emitter.
- `src/ir` 42/42 with the new PAIR case `wide_bit_set_tail_pair` (direct
  and SSA agree under linear/spill x passes on/off; 5 procedures emitted,
  0 fallbacks); `src/backend/x64` 100/100; `src/sema` 46/46.

### M8.127 evidence

**Nil dynamic headers in append/clear (the `&m[k]` missing-key crash).**

`&m[k]` for a missing key is nil and does not insert (the reference's
map-address get-ptr; the inserting forms are the assignment stores
`m[k] = v` / `m[k] += v`, which already worked). The runtime
`append_elem`/`_append_elems`, `_append_soa_elems` and `clear_*`
procedures all nil-check their array pointer, so `append(&m[k], v)` and
`clear(&m[k])` with k absent - and the same forms through a nil
`^[dynamic]T` - are no-ops reporting 0 appended. odinc's inline
append/clear lowering in both backends dereferenced the header address
unconditionally and segfaulted on exactly those forms (reserve, resize
and shrink already worked: they reach the nil-checking runtime
procedures as ordinary calls).

Both backends now nil-check: the direct emitter in `emit_append_expr` /
`emit_soa_append` / `.Clear`, and the SSA lowering in
`lower_append_impl` / `lower_soa_append_impl` / `.Clear`, branching to
(0, nil) after the element arguments are evaluated. Fixed-capacity
append (dynamic and #soa) has no runtime nil check and still
dereferences, like the reference - as do `pop`/`pop_safe` and a user
write through `&m[k]` (`(&m[k])^ = v`): those segfault identically
under the reference and odinc. The plain address-of form is unchanged
(nil, no insert) in both backends.

Evidence:

- Repro matrix identical across oracle, direct and SSA (values and exit
  codes): append in single, multi-return and spread form through a
  missing key (0 appended, `len(m)` stays 0), append/clear through a
  nil `^[dynamic]T` and through a `#force_no_inline` forwarder, clear
  through a missing key, the present-key forms, and `#soa[dynamic]`
  map values in both missing and present forms. Before the fix every
  missing-key/nil append and clear segfaulted in both odinc backends,
  while the oracle no-ops.
- `tests/e2e.sh` cases `map_index_addr_append_nil` and its SSA variant:
  exit 42 on both backends.
- `src/ir` 42/42 with the new corpus case `map_append_missing`
  (missing-key append/clear, present-key append, nil-pointer forwarder);
  `src/backend/x64` 97/97; `src/sema` 44/44.

### M8.129 evidence

**Loop-carried values split inside loops, with a restore move at the latch.**

Known gap 5 closed for the unconditional-latch shapes. `ra_split_unsafe`
still declines a split inside a spanned loop by itself; the allocator now
consults `ra_loop_split_plan`, which approves the split only when the
per-range locations are provably sound: the victim is the value's first
segment, the value is live-in to every spanned header, the tail segment
exists as a plain spill slot (a use or definition at/after the split point),
every spanned latch jumps to its header unconditionally, and no conditional
jump in the tail targets a head-region block. The head segment is marked
`loop_split`; `ra_rewrite` emits a slot->register restore before every
unconditional jump from the tail segment to a head-segment block (after the
latch block's phi copies). Exits need no edge move: the rewrite's at-def
stores keep the slot canonical at every definition, so a post-loop slot read
is current on every path - the existing dominance checks in
`ra_split_victim` still gate the tail reads, and a split they decline (for
example a post-loop read only reachable through a header exit the split
store does not dominate) keeps the whole-segment fallback. A header-register
reservation (`Ra_Reservation`) blocks reuse of the head register by values
live-in to a spanned header until the outermost spanned latch_end; body-local
values - the point of freeing the register - may reuse it. Declined, with the
reasons in `ra_loop_split_plan`'s comment: rematerializable values, 2-word
values, Vec128 values, values not live-in to a spanned header, latches
without an unconditional jump to the header, and conditional tail->head
edges (a taken-edge-only restore would need an edge trampoline).

Repro (before/after on the same program: a `#force_no_inline` accumulator
loop-carried through a header compare, under the pressure of 20 body values
used four times each): before, the accumulator phi was one whole-spilled
segment `[12,287)`; after, it is a head segment `[12,77)` in a register plus a
spilled tail `[77,287)`, the post-alloc MIR shows the body reusing the freed
register and `mov gp8, [rbp-64]` restoring it immediately before the latch
jump, and the output is unchanged (923371 for seed 3). The SSA verifier
(`ODINC_DEBUG_SSA_VERIFY=1`) passes on the program.

Evidence:

- `src/backend/x64` 100/100: `test_loop_carried_value_splits_inside_loop`
  (two-segment split, freed-register reuse, restore before the latch jump),
  `test_loop_carried_value_never_splits_on_conditional_latch`,
  `test_loop_carried_const_never_splits_inside_loop` and
  `test_loop_carried_pair_never_splits_inside_loop` (the precise declines;
  single segment, no `loop_split` mark).
- `src/ir` 42/42 with the new `loop_carried_split` INTERP case (the repro
  shape as a whole program, checked under the direct emitter, linear scan
  and the all-spilled reference).
- Oracle: `probe(3) = 923371`, `probe(0) = 833357`, `probe(7) = 796982` agree
  across the official compiler, odinc's direct emitter and both SSA
  allocators.

### M8.131 evidence

**String/slice/cstring content compares are one shared helper call.**

String equality/ordering and cstring comparison used to expand to a
per-site IR loop (7-12 blocks and ~20-30 instructions each). They now lower
to a single new IR op, `Mem_Cmp` (`src/ir/ir.odin`): operands are the two
data pointers and the two unit counts, `size` is the unit in bytes
(1/2/4/8), `op` is the `Mem_Cmp_Mode` (lexicographic unsigned with a
shorter prefix first, or NUL-terminated units with nil first), and the INT
result is -1/0/1. The interpreter, verifier and dump support the op;
`lower_string_eq`, `lower_string_cmp` and `lower_cstring_cmp` each emit one
compare plus the predicate test, and nested string/cstring compares inside
aggregate deep equality go through the same functions.

Selection (`sel_mem_cmp`) moves the four operands into RDI/RSI/RDX/RCX as
one parallel group, emits the new `Helper_Call` MIR op - a call-clobber
point for the linear allocator, the machine verifier and the peepholes,
exactly like `Call` - and moves RAX out. The encoder records a
`Memcmp_Fixup`; `finish_module` ensures one helper per class key
(`ensure_memcmp_helper` in `module_emit.odin`, beside `ensure_eq_bytes`)
and patches the displacements there, like the hasher fixups. The one-byte
lexicographic helper keeps a whole-word fast path (eight bytes at a time,
byte loop on a differing word); the found prefix-case bug (left/right
lengths swapped) is covered by `pair_string_eq_edges`-style prefix checks
in the new cases. Memcmp fixups ride both emit caches' span plumbing (emit
cache format v3, pkg emit v7), so replayed procedures re-ensure and
re-patch their helpers; a cache-on edit rebuild of the benchmark below is
byte-identical to a no-cache build.

Slice equality: the deep-equal slice check uses the same helper over the
byte ranges when the element is raw-compare-safe (integers, pointers, bit
sets, raw arrays/SIMD, `#simple` structs - the direct emitter's
`type_raw_key_safe` rule); floats, complex, nested strings/slices and
padded structs keep the element loop, since their equality is not byte
equality. Content slice equality is in fact unreachable from source:
the official compiler rejects `[]T == []T`, struct/array-of-slice equality
and generic specializations thereof ("not simply comparable",
oracle-verified), and slice ordering is likewise illegal - so the helper
path covers the internal deep-equal shape and is exercised by the
hand-built IR test (`test_mem_cmp_insts`: builder, verifier, dump and
interpreter, including the slice-shaped byte-range use over multi-word
buffers). Slice-vs-nil and empty-string shapes are covered by
`pair_slice_nil_empty` and `pair_string_eq_edges`.

cstring16 comparison still falls back: the C_Str helper is emitted for
one-byte units only (`sel_mem_cmp` rejects other units, and the lowering
keeps its existing "cstring16 comparison" rejection), so procedures using
it stay on the direct emitter unchanged.

Bug found and fixed on the way: the direct emitter's deep equality
compared string16 fields byte-by-byte with step 1, so `"ab"` vs `"ac"`
as u16 units compared equal inside structs/arrays. It now loads u16
units and steps by two (`emit_deep_eq_depth`'s String case); oracle,
direct and SSA agree on the repro shapes.

Evidence (benchmark: 17 small procedures over runtime string/string16/
cstring values plus a `fmt` main, built `-backend:ssa`):

- Binary size 1,094,192 -> 1,077,808 bytes (-16,384); SSA vregs
  32,404 -> 31,155 (-1,249); full IR dump 784,391 -> 748,479 lines
  (-35,912); fallback count unchanged (130). Output `10 100` matches the
  official compiler (the baseline printed `9 100` through the direct
  string16 deep-eq bug above, in fallback-emitted procedures).
- `src/ir` 43/43: new PAIR cases `pair_string_order` (all six operators,
  prefixes both ways, empty operands, word-boundary differences,
  string16 units, string switch), `pair_cstring_order` (nil ordering,
  distinct equal buffers), `pair_agg_string_cstring_eq` (nested fields),
  `pair_slice_nil_empty`, one INTERP case with an exact exit, and
  `test_mem_cmp_insts`. `src/backend/x64` 97/97.

Limitations: a helper call replaces the inline loop even for very short
strings (accepted for the size win; the word path bounds the cost);
`Mem_Cmp` is not GVN'd (it reads memory, like `Load`); cstring16 and
non-raw slice/struct elements keep their previous shapes as above.

### M8.135 evidence

**Aggregate-argument staging cap removed (known gap 1 remainder).**

Before: stack-passed `.Mem` arguments up to 256 bytes (`AGG_STAGE_MAX`)
materialized one temp per eightbyte (a `Lea`+`Load` per word, then a
`Store_Stack` per word - 3 MIR ops per word), larger ones took one
`rep movsb` straight to the outgoing area, and a register-passed
aggregate over the cap fell back with "aggregate argument too large"
(unreachable through `classify_arguments`, which only register-passes
aggregates of at most 16 bytes, but a hard fail all the same).

After: stack-passed aggregates of **every** size stage through
`sel_blit` - the selector materializes the outgoing slot address (a new
`Lea` form off rsp, encoded `lea reg,[rsp+disp]`) and copies with the
M8.134 measured shapes: 16-byte Vec128 load/store pairs up to
`BLIT_MAX_UNROLL` (512), one `rep movsb` above it, GP-word and byte
tails for partial eightbytes (exact-byte reads, no overread past the
value - the old padded-temp staging for `size % 8 != 0` is gone on this
path). Register-passed aggregates (<=16 bytes by the classifier) keep
the per-word temps, including the padded staging copy for partial
eightbytes; a register aggregate wider than 16 bytes now fails with the
precise classifier-invariant reason instead of the size cap.
`AGG_STAGE_MAX` is deleted. Native (direct `Call`), indirect
(procedure-value) and foreign (C ABI) calls share this staging code;
the foreign multi-result C staging image scatter was already per-result
`Rep_Copy` with no cap and is unchanged. The callee side
(`emit_aggregate_param`) has no cap either and still copies incoming
stack words word by word - a `rep movsb` there would clobber
rsi/rdi/rcx while later register parameters are still unread; left as
is.

Shapes verified before/after (all SSA-emit, never fallback, under
`ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1`, outputs matching the
direct backend): `[300]u8` and 512-byte struct arguments (already
worked via the old rep path), `distinct` 512-byte struct / `[300]u8`,
32-byte `#simd` value, 300-byte `[300]u8` and 513-byte struct arguments
(odd sizes: Vec128 unroll + GP/byte tail, and rep + 1-byte tail),
multiple large aggregates in one call interleaved with register
arguments, an indirect call through a procedure value, and foreign C
calls taking a 512-byte and a 300-byte struct by value (plus a 300-byte
struct return).

Evidence:

- `src/ir` 43/43: PAIR `large_agg_call` extended with `B300`
  ([300]u8, direct and indirect calls) and `S513` (513-byte struct)
  checks against independently computed checksums, under direct,
  linear-scan and all-spilled; INTERP `large_agg_call` gains the
  [300]u8 shape.
- `src/backend/x64` 102/102.
- `foreign_aggregate_abi` e2e extended with `Odd300` (300-byte C
  struct by value in both directions, return codes 31/32); both the
  direct and SSA variants pass with `ssa emit: run_cases` asserted.

### M8.134 evidence

**Blit/Mem_Zero thresholds (known gap 1) and a GVN/LICM measurement pass
(known gap 6).**

Fixed-size copies (`Blit`, aggregate assignment and zero-init `Mem_Zero`)
were word-unrolled with a Lea per word up to 256 bytes, then `rep movsb`/
`rep stosb`. On this machine (Ryzen 7 5700X, Zen 3, ERMS+FSRM, one pinned
core, best of 5 runs, ~0.15-0.6 s per measurement) the SSA form lost to the
direct emitter's 16-byte XMM unroll (`emit_copy_bytes`, no cap) at every
size from 128 to 512 bytes - 2x at 256 - while `rep` above the cap already
beat the direct unroll from ~1024 bytes up (16384 B copy: 122 ns SSA rep
vs 221 ns direct). The selector now emits the direct emitter's shape:
16-byte Vec128 load/store pairs with the offset as the MIR displacement
(`Load`/`Store` imm, encoder-honoured), GP words then bytes for the tail,
and a zero vector store for `Mem_Zero`. Two caps, measured separately:

| size | copy direct | copy SSA before | copy SSA after | zero direct | zero SSA before | zero SSA after |
|--- |--- |--- |--- |--- |--- |--- |
| 64 | 4.5 | 4.7 | 2.8 | 6.0 | 3.6 | 2.6 |
| 128 | 5.3 | 7.5 | 3.6 | 7.7 | 4.9 | 3.0 |
| 256 | 6.5 | 13.2 | 5.3 | 11.0 | 7.7 | 3.9 |
| 512 | 9.1 | 11.5 (rep) | 8.8 | 11.2 | 18.6 (rep) | 6.9 |
| 1024 | 15.3 | 14.8 (rep) | 17.5 (rep) | 18.4 | 22.2 (rep) | 13.7 |
| 4096 | 55.7 | 35.6 | 35.6 | 60.7 | 42.9 | 42.9 |
| 16384 | 221 | 122 | 121 | 227 | 127 | 126 |

(ns per operation, hot loop, in-cache. Threshold experiments: copy
Vec128-unrolled measured 7.1 ns at 384 B and 8.8 ns at 512 B (clear wins
over rep's 10.5/11.5), 12.2 vs rep 13.1 at 768 B (noise), 15.6 vs rep
14.8 at 1024 B (rep ahead) - copy cap 512 (`BLIT_MAX_UNROLL`); zero
Vec128-unrolled measured 6.9 ns at 512 B (rep 18.6) and 14.0 ns at
1024 B (rep 22.1) - zero cap 1024 (`ZERO_MAX_UNROLL`). The aggregate-
argument staging cap stays 256 (`AGG_STAGE_MAX`): it materializes one
temp per word. Cold-data check (streaming through rotating 64 MiB
buffers, ~256 MiB per buffer, best of 3): the same ordering - copy
1024 B rep 683 ns beats the direct Vec128 unroll's 909 ns, zero 1024 B
Vec128 605 ns beats direct's 875 ns; SSA-after beats direct 1.3-1.5x at
every size 256..16384 in both regimes.)

Runtime-size copies were the larger hole: the IR lowered `mem_copy`/
`mem_zero` (and append growth, spread append, string concatenation) to a
byte loop. Measured SSA before vs after (ns/op; direct for reference):

| size | mem_copy SSA before | mem_copy SSA after | mem_copy direct | mem_zero SSA before | mem_zero SSA after | mem_zero direct (byte loop) |
|--- |--- |--- |--- |--- |--- |--- |
| 64 | 62 | 6.9 | 8.5 | 43 | 20.3 | 32.8 |
| 256 | 224 | 13.0 | 14.9 | 170 | 26.7 | 117 |
| 512 | 442 | 14.9 | 16.5 | 332 | 28.7 | 226 |
| 1024 | 876 | 19.0 | 20.4 | 659 | 32.7 | 443 |
| 4096 | 3497 | 43.0 | 43.9 | 2617 | 47.1 | 1751 |
| 16384 | 13927 | 138 | 149 | 10448 | 142 | 7125 |

`Mem_Copy_Dyn`/`Mem_Zero_Dyn` IR ops (runtime count operand) select to
new `Rep_Copy_Dyn`/`Rep_Zero_Dyn` MIR ops - a third source operand (`c`,
a use at the instruction position in liveness, the rewrite, the
verifier's slot analyses and the alloca-escape scan) - and encode as one
`rep movsb`/`rep stosb` at every size. The direct emitter word-loops
variable copies below 128 bytes; the selector has no small-size word
loop to branch to, and rep measured ahead of the SSA byte loop it
replaces at every size (and ahead of or level with direct at >=64 B,
short totals there carry ~5 ms process startup in both). A negative
count faults through the unsigned rep count, like the direct emitter
(the IR byte loop's signed `size > 0` guard is gone; backward
`mem_move` keeps its byte loop, matching direct). IR passes treat the
new ops as side-effect roots and store-forward invalidators; the
interpreter mirrors the old byte-loop guard for non-positive counts.

GVN/LICM (gap 6): measured, no pass added. Hand-hoisted source variants
bound the headroom (SSA backend, best of 3-5, single core):

| shape | as written | hand-hoisted | note |
| --- | --- | --- | --- |
| invariant arithmetic, 2 muls + add per element | 0.256 s | 0.171 s | synthetic worst case, -33% |
| one invariant mul `data[i] * (a*b)` | 0.298 s | 0.298 s | 0% - OoO hides it |
| invariant load `cfg.factor` per element | 0.256 s | 0.256 s | 0% - L1 hit |
| redundant factor load, 2x per element | 0.319 s | 0.298 s | -7% synthetic upper bound |
| `core:slice` sort, 20x300k ints | 0.266 s (passes on) | 0.394 s (passes off) | direct: 0.541 s |

A static IR-dump census of the sort program (900 SSA procedures after
the existing passes) found loop-invariant pure instructions dominated
by free ops (`field_ptr` 4792 - selection is a Mov at offset 0 or a
folded displacement; `pair_lo`/`pair_hi` 1318 - register renames),
then loads (1032, measured worthless above) and only ~284 arithmetic
ops (add/sub/mul/icmp/trunc/neg total) across all 900 procedures; in
sort's own hot loops the invariant arithmetic count is zero. Existing
GVN already CSEs pure ops in dominator scope and store forwarding
covers store-to-load; the remaining LICM shapes measured 0-7% on
synthetic loops and nothing on the realistic one, so the pass list is
unchanged (a LICM would need preheader/phi surgery for a shape real
loops here do not contain).

Evidence:

- `src/ir` 42/42 with the new INTERP case `dyn_mem_interp` (runtime
  counts 0..4096) and PAIR cases `blit_size_caps` (fixed sizes 7..1032
  at/above both caps, tails included, zero-init at 1024/1025) and
  `dyn_mem_sizes` (counts 0..4097, sentinel preservation, backward
  `mem_move`, string concatenation through the dynamic copy), each
  under direct, linear scan and the all-spilled reference.
- `src/backend/x64` 100/100.
- `tests/src/bst.odin` output byte-identical under direct and SSA.
- The `ODINC_DEBUG_IR_VERIFY=1` phi-type failure in
  `__pkg16$tracking_allocator_proc` on bst reproduces identically at
  dee33b5 - pre-existing, unrelated to this change.

### M8.141 evidence

**128-bit shifts by a 2-word count.**

`lower_shift_pair` used to fail with "128-bit shift by a 2-word count" (4
emitted instances in the M8.138 census: `internal_small_pow` and
`_private_int_mul_comba` in core:math/big, declined there because correct
lowering needs the >=128-count guard plus masked-count semantics at IR
level). The count is now read as one unsigned 128-bit number, reusing the
existing dynamic word composition.

Reference semantics, probed empirically against the direct emitter and the
official oracle (runtime counts through `#force_no_inline` procs; counts
0, 63, 64, 127, 128, 200, 2^64, 2^64+5, 2^64+63, 2^64+128, and negative
counts via transmute; binary and compound forms; u128 and i128):

| count (as unsigned 128) | `<<` | `>>` on u128 | `>>` on i128 |
| --- | --- | --- | --- |
| 0 | identity | identity | identity |
| 1..127 | normal | logical | arithmetic (sign-extending) |
| >= 128 (high word nonzero, or low word >= 128) | 0 | 0 | sign fill (0 or -1) |

No top-level masking to 6 bits: a count of 2^64+5 saturates, it does not
shift by 5. Odin has no `>>>` token (both compilers reject it as a syntax
error); the logical right shift is `>>` on an unsigned type. The oracle
rejects signed count types outright ("Shift amount must be an unsigned
integer"); odinc's sema currently accepts them - a pre-existing divergence
outside this milestone - and both backends treat the count's bit pattern
as unsigned, so a negative count saturates.

- `lower_shift_pair` (`src/ir/lower.odin`): a Pair_Int count whose
  distinct-resolved kind is I128/U128 contributes `pair_lo` as the dynamic
  count word and `pair_hi` to the branch tests: the zero test requires both
  words zero, the saturate test is `hi != 0 || lo >= 128`; below 128 the
  existing composition (0 / >=64 / <64 branches joined by phis, and the
  constant-count word sequence for one-word counts) is reused unchanged.
  Non-integer 2-word counts keep a precise failure naming the type. The
  math/big census instances now lower instead of falling back.
- Direct-emitter consistency fix (`emit_int128_binary` in
  `src/backend/x64/module_emit.odin`): the probe showed the dynamic
  *binary* shift by a 2-word count used only the low word (2^64+5 shifted
  by 5, 2^64 was the identity) - while the same emitter's
  compound-assignment path (`emit_int128_compound_op`) and literal path
  already saturated on a nonzero high word, matching the oracle. The
  binary path now tests the count's high word and substitutes count 128,
  exactly like the compound path. After the fix the direct probe output
  is byte-identical to the oracle on every row.

Declines / limitations:

- Signed count *types* remain a sema divergence (oracle rejects, odinc
  accepts); not touched here. The lowering treats every 2-word count as
  unsigned, which matches the transmute-to-u128 reading on both backends.
- The IR interpreter executes scalar binary ops on pair-typed values (the
  `lower_binary` fallthrough for pair `|`/`+`/`-` and pair negation, which
  lower to one scalar IR op on the pair) on the low word only, dropping
  the high word. Pre-existing and unrelated to this change - compiled
  direct/SSA output is correct - but it constrains INTERP-case
  construction: `pair_shift_wide_count`'s INTERP form uses hex-literal
  counts and typed-constant i128 operands (which materialize as word
  pairs) and word-extraction pattern checks, while its PAIR form uses the
  natural source forms (`(u128(1) << 64) | 5`, transmute bit patterns,
  negative counts via transmute). Word-wise pair scalar ops in the
  interpreter (or at lowering) are the proper follow-up.

Evidence:

- The three-way probe (one program, builds under the direct emitter, the
  oracle, and `-backend:ssa`): outputs identical on every boundary count
  and form; all eight shift procs (`shl_u`, `shr_u`, `shl_i`, `shr_i`,
  `shl_us`, `shr_is`, `shla_u`, `shra_i`) report `ssa emit` under
  `ODINC_DEBUG_SSA=1` with no "2-word count" fallback.
- `src/ir` 43/43 with the new INTERP and PAIR `pair_shift_wide_count`
  cases (counts 0, 63, 64, 127, 128, 200, 2^64, 2^64+5, 2^64+63,
  2^64+128 for `<<`/`>>`/`<<=`/`>>=` on u128/i128; the INTERP form also
  asserts zero SSA fallbacks through the interp-matches-direct harness),
  `src/backend/x64` 102/102. Commands:
  `ODIN=/home/yuzer/code/Odin/odin ./build.sh`, then
  `ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1 ODINC_BIN=$PWD/bin/odinc odin test src/ir -define:ODIN_TEST_THREADS=2`
  and the same for `src/backend/x64`.

### M8.136 evidence

**cstring16 comparison in SSA lowering.**

Comparison of `cstring16` values used to fall back to the direct emitter at
both lowering sites: the binary-op path in `lower_binary` and the
deep-equality path in `lower_eq_value_check` both rejected
`string_encoding == 1` with "cstring16 comparison" (the M8.131 note above
records the state then). The mechanism already in place made this a small
extension rather than a new IR loop: `Mem_Cmp` carries the unit size in
`Inst.size` and the Lex helpers already emit two-byte units for string16,
the verifier accepts any unit in {1,2,4,8} with either mode, and the IR
interpreter's C_Str walk is already unit-generic (little-endian unsigned
units via `mem_read_int`). What was missing was the C_Str helper's unit
generality in the native backend and the lowering's unit selection.

- `lower_cstring_cmp` now takes the operand type, resolves distinct types,
  and derives the unit from `string_encoding` (1 byte for cstring, 2 bytes
  for cstring16), emitting `Mem_Cmp{.C_Str, unit}`. Both rejection sites
  are gone, so `==`, `!=`, `<`, `<=`, `>`, `>=` on cstring16, and deep
  equality of aggregates holding a cstring16 (struct/array fields, union
  payloads), lower to the same one-helper-call shape as cstring.
  Semantics mirror the direct emitter's `emit_cstring_comparison`
  (runtime.cstring16_cmp): equal pointers are equal, nil sorts first
  (nil equals only nil, not the empty string), then unsigned 16-bit units
  compare until a zero unit - so a proper prefix sorts first (0x0000
  < the next unit) and unit order is not byte order (0x0100 > 0x00FF).
- `sel_mem_cmp` drops its "one-byte units only" rejection, and
  `ensure_memcmp_helper`'s C_Str loop loads the inst's unit size
  (zero-extended byte/u16 loads, 32/64-bit loads for units 4/8) and steps
  by the unit, so a new helper class (C_Str, 2) is emitted once per
  program like the others. The one-byte form is byte-identical to before.
- Fixed on the way: a cstring16 switch *range* case already routed through
  `lower_cstring_cmp` at unit 1 (byte comparison - wrong for units whose
  high byte differs); it now passes the tag type, so range arms compare
  in 2-byte units. The equality arm went through `lower_binary` and fell
  back; it emits now too.

Declined shapes: none for cstring16 comparison itself. (A `main` that
transcodes string->string16 still falls back for that conversion, as
before; that is the encoding-change rejection, not comparison.)

Evidence:

- Manual differential (odinc direct vs `-backend:ssa` vs the official
  compiler on a `proc()`-main variant printing each result): identical
  output on all shapes - later-unit difference, equal distinct buffers,
  prefix both ways, empty vs "a", nil ordering/equality, 0x0100 vs 0x00FF
  units, struct deep equality. The comparison helpers SSA-emit with zero
  fallbacks (8 emitted / 0 fell back on the operator probe).
- `src/ir` 43/43 with `ODINC_BIN` set (direct + three SSA configurations
  per case): new INTERP case `cstring16_cmp_ops` (all six operators,
  prefix, empty, nil, whole-unit ordering, struct deep equality; exact
  exit 42, and probe-verified non-vacuous by flipping the expected exit),
  new PAIR case `cstring16_cmp_array_distinct_switch` (`[2]cstring16`
  deep equality, distinct cstring16, switch range + equality cases), and
  unit-2 C_Str cases in `test_mem_cmp_insts` (builder/verifier shape plus
  interpreter order for unit-vs-byte, later-unit, prefix, equal, empty
  and nil operands).
- `src/backend/x64` 102/102.

### M8.142 evidence

**complex32 movement-only lowering (the blanket guard narrowed).**

`lower_expr` used to decline every expression whose type is `complex32`
(two f16 halves packed in one 4-byte word, kind `Complex64` at half width)
with the single reason "complex32 values", so a procedure that merely
moved a complex32 value - a parameter, a return, a local copy - fell back
even though no f16 component was ever touched. The M8.138 fallback census
counted 9 such fallbacks (`_fmt_arg` in essentially every program,
`_marshal_to_writer`, `assign_float`).

The guard is now a movement gate keyed on the distinct-resolved type
(`is_complex32_type` in `src/ir/lower.odin`), with a precise decline per
shape:

- **Allowed (opaque-word movement):** `Local`, `Global`, `Deref`, `Index`,
  `Field`, `Call`, `Multi_Result`, `Ternary` (phi), `Pop`, and the
  `Or_Return`/`Or_Break`/`Or_Continue`/`Or_Else` result extractions. The
  value rides the ordinary Float-class paths (one XMM word, like
  complex64 at half width): parameter/return ABI classification is the
  shared SysV classifier's aggregate branch (one SSE eightbyte), locals
  load/store at 4 bytes, struct fields and array elements are memory
  traffic at the field's own width. This also re-enables the struct-field
  traffic whose M8.81 miscompile motivated the blanket guard; the narrow
  load/store encodings that fixed it are still in place and covered.
- **Allowed (already modelled):** `Complex_Construct` (the existing
  `complex_pack` f16-halves packing) and complex<->complex conversions
  (`complex128(c32)`, `complex32(c64)`: the existing component-wise
  `complex_component`/`convert_component` helpers, unchanged), plus
  same-size `Transmute` reinterpretation through the existing bitcast
  path.
- **Declined, precise reasons:** arithmetic (`Binary`/`Overflow_Op`/
  `Fused_Mul_Add` and compound assignments, which reach `lower_binary`
  directly: "complex32 arithmetic"), unary ops ("complex32 unary
  operation"), literals ("complex32 literal"), min/max ("complex32
  min/max"), atomics ("complex32 atomic operation"), direct
  `real()`/`imag()` component access ("complex32 component access" - the
  halves are only unpacked by the modelled conversion path), scalar
  conversions to/from complex32 ("conversion to complex32 from %s" /
  "conversion involving complex32 (%s -> %s)"), comparisons (the existing
  "comparison of complex32 values" decline, including deep equality of
  aggregates holding a complex32 field), and anything else with that
  result type ("complex32 expression: %s").

Backend audit findings, all in the narrow paths complex32 now exercises:

- The encoder already had size-narrow forms for complex32: `Mov_Imm`
  (movd), `Load` (movss) and `Store` (movss). `Store_Stack` had no
  Complex64 branch at all: a stack-passed packed complex word went down
  the GP path and panicked on an XMM-bank vreg (`enc_load_gp`). It now
  stores at the value's own width, like `Store`.
- `Mov` and the two `Bitcast` directions treated complex32 as a full
  64-bit float word, propagating stale upper slot bits that a later
  widening read (a GP compare after a transmute) could observe. All
  three now move complex32 at f32 width so the bits above the low dword
  stay canonical zero.
- Two pre-existing linear-scan crashes for stack-passed packed complex
  parameters (complex64 reproduced identically before this change):
  `emit_param_moves_linear` indexed `ARG_REGS` with an XMM register
  number for float words in the 7th/8th XMM slot (bounds-check panic),
  and its stack-parameter loader had no Complex64 case, storing through
  a bogus displacement for XMM destinations (runtime segfault). Both
  fixed; the spill allocator path was already correct.
- The IR interpreter carries a packed complex word in the integer field
  of its `Reg` on the load/store paths, but `Bitcast` reconstructed it
  in the float field - so a constructed complex32 stored back as zero.
  Bitcasts to/from a Complex64-kind type now preserve the word bits in
  the integer field (plain-float sources still convert through `f`).

Census expectation: procedures whose only complex32 contact is movement
now emit (the `_fmt_arg`-class fallbacks: a complex argument is only
boxed/forwarded), so most of the 9 counted fallbacks should flip where
the rest of the procedure is in the subset; procedures that do f16
component arithmetic keep falling back, now with a named reason instead
of the blanket one. (The census itself lives on the fallback branch and
was not re-run here.)

Evidence (probes are throwaway programs built direct vs `-backend:ssa`
under linear/basic, linear/off and spill/basic, exits compared):

- movement (param/return/local/if-join/ternary): 3 emitted / 0 fell
  back in all three configurations, exit 42 (baseline: 0/3).
- conversions complex32<->complex128, complex64->complex32 and a
  distinct-over-complex32 identity: 4/0, exit 42 (baseline: 0/4).
- struct by value (construct, field read, array element store/read):
  3/0, exit 42 (baseline: 0/3).
- stack-passed arguments (10 complex32 parameters, the last two on the
  stack) and the complex64 twin: 2/0, exit 42 in all configurations
  (baseline: 0/2; linear mode crashed in the compiler before the two
  `ssa_emit` fixes above).
- arithmetic/component/negation/equality probes decline at lowering
  with the reasons listed above (`complex32 arithmetic`, `complex32
  unary operation`, `complex32 component access`, `comparison of
  complex32 values`) and run identically through the direct fallback.

Found on the way (pre-existing, not this change): odinc's sema rejects
`a += a` on complex32 ("compound assignment requires 'int' operands")
where the oracle accepts and evaluates it - both odinc backends reject
the program at check time, so the `lower_binary` compound guard above
is currently defense-in-depth only. Also pre-existing: two linear-mode
crashes on stack-passed packed-complex parameters (above), reproduced
with complex64.

Suites (with `ODINC_BIN` set): `src/ir` 44/44 (new INTERP case
`complex32_move`, new PAIR case `complex32_move_pair`, the
`test_complex32_movement_emitted` emission pin, and the precise-decline
cases in `test_lower_unsupported_cleanly`) and `src/backend/x64`
102/102, green with a fresh cache dir and with `ODINC_NO_CACHE=1`. One
earlier full run failed `partial_eightbyte_arg_guard` with the direct
binary exiting 4 in-suite while passing standalone: a torn home-cache
entry from concurrent test-thread builds, replayed deterministically
until the cache was bypassed - unrelated to this change (the canonical
suite invocation runs with `ODINC_NO_CACHE=1`).

### M8.126 evidence

**Map capacity, map assignment targets, and 2-word float copies.**

The map surface was audited against the direct emitter
(`src/backend/x64/module_emit.odin`): lookup (value, address and the
`v, ok :=` pair), membership, insert, literal, delete, clear, iteration,
`len`, the Map_Info reference and nil-header comparison were already lowered.
Three holes remained, all closed here:

- `cap(m)` fell back with "cap of unsupported type: Map". It now reads the
  capacity out of the handle's data word exactly like the direct emitter: the
  low six bits are log2(capacity), zero for a nil map, so the result is
  `data == 0 ? 0 : 1 << (data & 63)`.
- A map index in a multi-assignment target (`m[k], x = a, b`) had no key to
  address: `lower_map_index_addr` yields the null address for a missing key
  and the following store segfaulted, while the direct emitter inserts a zero
  entry and retries (`emit_map_index_addr(insert_missing=true)`). The lookup
  is split into `lower_map_lookup_prepare` (key and map expressions evaluated
  once, matching the direct retry loop) and `lower_map_lookup_run` (helper
  call plus packed-cell address, re-copying the header each run because an
  insert can grow or rehash the map); `lower_map_index_addr_insert` inserts
  through the set helper and retries once, bounded like the direct emitter.
  (The official compiler rejects map values as multi-assignment targets;
  odinc's direct backend implements the form, so the SSA backend must match
  it rather than crash.)
- Two-word *float* values (complex128) lost their second word on phi edges
  and on `Copy`: `sel_phi_copies` and the `.Copy` case only special-cased
  `Pair_Int`. Both now use the shared pair-class check and `sel_pair_mov`.
  A `m[k]` read of a complex128 value joins the found and zero paths through
  a phi, which is how the loss surfaced (`3+0i` instead of `3+4i`).

Evidence:

- `src/ir` 42/42 with the new PAIR cases `pair_float_map_phi` (complex128
  map read, copy and phi), `map_cap` (empty and grown map, capacity a power
  of two and stable) and `map_multi_assign_insert` (two-key stores, then a
  swap through existing keys), each under linear scan with and without the
  IR passes and the all-spilled reference.
- `src/backend/x64` 97/97.
- Oracle: `cap` agrees with the official compiler on nil and grown maps and
  on distinct/pointer forms; the multi-assignment shape is rejected by the
  official compiler, so its reference is odinc's direct emitter (same exit
  status under direct and SSA).

### M8.128 evidence

**Wide bit_set constants: the 128-bit frontend limit is closed.**

A bit_set constant is now stored uniformly as a little-endian byte image
of `size_of(type)` in `Const_Value.bytes` when the backing storage is
wider than 16 bytes (sets of at most 16 bytes keep the
`int_value`/`int_hi` form), with `bitset_const_from_image` /
`bitset_const_image` converting between the forms. Every constant
operation goes through the image: literal construction (set, struct and
array literal forms and the named call form), `| & ~ ^ + -`, `in`,
equality and subset ordering, complement masking (to the valid range,
and for enum elements to the members' bits, matching the runtime
complement), aggregate materialization into globals and struct/array
slots, fields read back out of constant aggregates
(`read_const_value_at`), switch-case keys, and materialization at use
sites (`decode_const_value_expr` now decodes a bit_set to a wide
`Set_Literal` instead of a 128-bit `Int_Literal` - the old scalar form
also segfaulted at run time for constants whose backing exceeds 16
bytes even when every element was below bit 128). Session persistence
and the package-interface const value already carried `bytes`, so no
format changed. Element bounds are the type's valid range
(`bitset_upper - bitset_lower + 1`), widened to the element enum's full
member range for compiler-defined enum bit_sets (`Odin_OS_Types` and
kin, whose upper bound is patched to the scalar storage width);
out-of-range elements are now rejected in the aggregate/global
initializer path too, where they were silently dropped. Type-level
rules now match the reference: a range wider than its backing type is
rejected, and an enum range over 128 bits without a backing type is
rejected (previously accepted and truncated).

Validation: `src/sema` 46/46 (two new wide-constant tests), `src/types`
21/21, `src/ir` 42/42, `src/backend/x64` 97/97; the e2e cases
`bit_set_wide_const` / `bit_set_wide_const_ssa` (constant and global
wide sets incl. the 127/128 boundary, enum elements, nested constant
struct/array slots) and the neighbouring wide-bit_set cases pass under
both backends, and the repro matrix against the official
compiler agrees except for two pre-existing divergences outside this
change: an untyped `{200}` constant is accepted (with an empty value)
where the reference rejects the missing type, and `switch` on a wide
set still selects the default case under the direct emitter (the
M8.125/M8.84 direct-emitter bug above; correct under SSA).

### M8.132 evidence

**Untyped bit-set literals without a determinable type are rejected (the
second M8.128 divergence is closed).**

`X :: {200}` (and `{}`, `{1} + {2}`, `x := {1, 2}`, `X := {200}`) was
accepted and defaulted to a 64-bit set with elements at or beyond bit
128 silently dropped; the reference rejects it with "Missing type in
compound literal". Both the checker and the constant evaluator now emit
that diagnostic when no bit_set type comes from a typed literal, an
expected type, or a typed sibling operand (`{}` against an expected
type and union expected types keep their existing zero-value/variant
paths). Sibling inference was completed in both directions while there:
`S{1} | {200}`, `{200} | S{1}` and subset comparisons against a wide
typed operand now take the full wide bit_set type in constant
evaluation and in the checker's binary handling, where the reverse
forms previously dropped wide elements. Validation: `src/sema` 48/48
(two new tests next to the M8.128 pair), `src/types` 21/21, `src/ir`
42/42, `src/backend/x64` 100/100; e2e `bit_set_untyped_*_missing_type`
(expect_reject) and `bit_set_sibling_inference_wide` (direct and SSA,
exit 42). Remaining known divergences in this corner, all pre-existing:
constant ternaries over bit_sets (the reference rejects them outright;
odinc accepts when the taken branch is typed), `&{...}` on a typed
pointer variable segfaults under the direct emitter, and map-literal
values accept untyped set braces where the reference's dynamic-lite
gate rejects the literal.

### M8.118 evidence

**`#simple` structs: the attribute reaches the type table and the raw-byte
compare/hash decisions.**

The reference marks a struct `is_simple` when `#simple` is present and every
field is at least *nearly* simple compare (memcmp-able, floats allowed) and
then treats the struct as simple compare: hashed as raw bytes (padding
included), compared with memcmp, and reported as `Simple_Compare` in its type
info. odinc parsed the tag but dropped it, so a `#simple` struct with a field
that is not simple on its own (a float, complex, nested union, ...) was hashed
and compared field by field.

- `src/parser2` stores the tag on the struct node (`tags` bit 4); the
  lowering carries it to `ast.Type_Expr.struct_simple` and
  `ast.Struct_Decl.is_simple`, and the incremental fingerprint hashes it.
- `types.Struct_Data.is_simple` (plus `Generic_Struct_Info.is_simple`) is part
  of the type identity: the key, export/import data, package-interface
  payload, session template data and the anonymous-struct shape key all carry
  it, so `struct #simple { x: f32 }` and `struct { x: f32 }` stay distinct
  types.
- sema validates the promise: each field must pass the nearly-simple rule
  (`type_is_simple_compare_rec(..., allow_float = true)`), with the
  reference's diagnostic and field position; an invalid `#simple` named
  struct reports it and falls back to field-wise behaviour. The helper itself
  now models `#simple` structs and single-variant unions like the reference.
- consumers: sema's `type_is_simple_compare`/`type_is_nearly_simple_compare`
  builtins, the direct backend's `type_simple_compare` (hasher selection,
  deep-equality raw compare, `type_raw_key_safe`) and `ti_simple_compare`
  (`Simple_Compare` type info, the `.equal` slot), the map key hasher/equal
  helpers, and the SSA lowering's deep equality (a byte loop for `#simple`
  structs).

Evidence:

- Differential program built with the official compiler and odinc: a
  `#simple` struct with padding dirtied by hand through `transmute` compares
  unequal (the oracle memcmps), its hash differs from the clean value, a
  `#simple` float field compares NaN-equal and `-0.0` distinct while a plain
  float struct does the opposite, a map keyed by the padded struct misses the
  dirty-padding key, and `type_is_simple_compare`/type-info flags agree with
  the oracle for `#simple` and plain structs - identical output line for
  line on both backends (`tests/e2e.sh` case `simple_attr`, SSA variant
  `simple_attr_ssa`).
- `#simple` with a `string` field is rejected with the reference's message
  and position (e2e `simple_attr_bad_field`).
- `src/ir` 41/41, `src/backend/x64` 96/96, `src/types` 19/19,
  `src/parser2` 19/19, `src/sema` 44/44.

Limitations: an invalid `#simple` on an *anonymous* struct or a generic
specialization fails the type (the precise `#simple` diagnostic plus one
cascading "undeclared" error) instead of the oracle's single error, because
the diagnostic must not be lost in a speculative resolution; the runtime's
`Type_Info_Struct_Flag.simple` bit is left unset exactly like the reference
compiler, which never fills it.

### M8.116 evidence

**Wide SIMD leftovers: lane-width select, multi-word bit-gather, float shift
counts; 12-byte ABI and the 16-byte float reduce.**

- `simd.select` with mask and data lane sizes that differ: the direct emitter
  copied the mask lane size worth of bytes out of the data operand at every
  selected mask offset, and sized its mask temp as the result - a
  `#simd[4]u32` mask over `#simd[4]u16` data lost the upper mask lanes and
  selected pairs of data lanes. Both emitters now copy whole data lane i when
  mask lane i is non-zero, whatever the two lane widths are (the SSA side runs
  the lane loop for a 16-byte vector too when the lane widths differ). The
  official compiler prints `<10, 2, 30, 40>` for that select and odinc now
  matches it.
- Bit-gather extract (`simd.extract_msbs`/`extract_lsbs`) for bit sets wider
  than 8 bytes: the fold accumulates one u64 word per 64 lanes (the direct
  emitter into RAX:RDX for a two-word set, the SSA side into an IR pair), so a
  16-byte bit set keeps every lane bit above 63. odinc's `bit_set`
  representation caps at 16 bytes, so lane bits past 128 are not representable
  and drop out in both emitters (the official compiler rejects `#simd` vectors
  beyond 64 lanes, so wider sets have no oracle).
- A shift count operand of float type keeps its raw bit pattern, exactly like
  a float vector count lane: the direct emitter moves the count's XMM0 bits
  into R9 (it used to shift by whatever stale value R9 held), and the SSA
  lowering bitcasts the count to its integer width before zero-extending to
  u64 instead of rejecting it.
- 12-byte SIMD vectors around calls: a 12-byte vector is SSE + SSEUP, one XMM
  register for both an argument and a result. That already works since the
  M8.101 selector work; the M8.98 note predates it and is no longer true. The
  official compiler rejects non-power-of-two `#simd` lengths, so the case is
  verified direct-vs-SSA only.
- A 16-byte float `simd.reduce` crashed the SSA encoder: `enc_vec_reduce` fed
  F32/F64 lanes to `emit_load_int_from_mem`, whose float kinds are
  `unreachable()`. Float lanes now fold in XMM0 with the direct emitter's
  scalar sequence (one `movss`/`movsd` per lane and
  `addss`/`mulss`/`minss`/`maxss`) and store through `enc_store_xmm`.

Evidence:

- `INTERP_CASES` gained `simd_select_lane_widths` (16- and 32-byte data with
  narrower and wider mask lanes, non-canonical mask lanes), `simd_bit_gather_words`
  (128- and 256-lane vectors, both words of the set), `simd_shift_float_count`
  (f32 and f64 scalar counts on a 32-byte vector), `simd_vec12_call_abi`
  (12-byte vector argument, result and a mixed register argument) and
  `simd_reduce_float_16` (f32 and f64 min/max/add/mul). The interpreter gained
  `Vec_Reduce` so the reduce case is interpreted too. All pass interpreted
  (`test_interp_scalar_cases`) and `test_interp_matches_direct_emitter` builds
  them with the direct emitter and with `-backend:ssa` under linear scan with
  and without the IR passes and the all-spilled reference allocator: identical
  exit status and **zero SSA fallbacks** in all three configurations.
- Oracle agreement where the official compiler accepts the shape: the select
  prints (`<10, 2, 30, 40>`, `<10, 2, 30, 4, 5, 60, 70, 8>`), the f32/f64
  min/max reductions (`1.5 4.5 1.5 2.5`) and the equal-lane-width selects are
  identical under both compilers.
- `src/ir` 39/39, `src/backend/x64` 96/96.

### M8.114 evidence

**Inline-only builtins: frame addresses, the cycle counter, cpuid and xgetbv.**

These are the `base:intrinsics` members the direct emitter expands inside
`emit_call` (by stub-procedure name); the SSA backend used to reject them and
demote the whole procedure. They now lower to four IR ops (`src/ir/ir.odin`):

- `Frame_Addr` (`op` = the checked call's or_index, `int_value` = level) for
  `stack_pointer`, `frame_address`, `return_address` and
  `address_of_return_address`. The MIR `Frame_Addr` reads `rsp` for the stack
  pointer and otherwise starts from `rbp`, follows the saved frame pointer
  chain `level` times, then loads `[fp + 8]` (return address) or adds 8
  (address of the return address). An over-aligned SSA frame rounds `rbp`
  down and saves the original at `[rbp - rbp_save_disp]`, so the walk starts
  from the saved value there - the direct emitter reads the rounded register
  and is wrong in that corner, the SSA backend is not (the aligned case is
  covered SSA-only).
- `Rdtsc` for `read_cycle_counter`: `rdtsc`, then `edx:eax` combined into one
  64-bit result.
- `Cpuid` for `x86_cpuid`: leaf/subleaf staged into eax/ecx by one parallel
  move group, then `cpuid` writes eax/ebx/ecx/edx into the four u32 slots of
  the hidden result buffer (`multi_return_slot_offset`, the same layout as
  the direct emitter). `rbx` is callee-saved and pushed around the sequence.
- `Xgetbv` for `x86_xgetbv`: the state component staged in ecx, `xgetbv`
  writes eax/edx into the two buffer slots.

The MIR sequences declare every register they write as an encoder scratch
clobber (`m_instr_scratch`), so the linear-scan allocator keeps live values
out of them; the staged operands are read at the group before the clobber
point, the same pattern as `Atomic_CAS`'s rax/rdx staging.

The intrinsic stub procedures now lower like ordinary procedures
(`intrinsic_stub_name`), so a program that calls one has zero fallbacks: the
stub is still emitted (an indirect call can reach it) and returns zeros
exactly like the direct emitter's. The C-varargs family was already fully
lowered (lower_c_va.odin); `debug_trap` and `valgrind_client_request` still
fall back at this point - the direct emitter does not expand
`valgrind_client_request` either (it calls the zero-returning stub). M8.120
lowers both.

Tests: `INTRINSIC_CASES` in `src/ir/lower_test.odin` builds each program with
the direct emitter and with `-backend:ssa` under the linear-scan and the
all-spilled allocator, requires zero fallbacks, and checks the runtime
property program (exit 42): stack pointer inside the frame below the frame
address and the caller frame, `return_address(0)` equal to the word at
`address_of_return_address(0)`, a nonzero monotonic cycle counter, and the
cpuid leaf 0 vendor string (ebx, edx, ecx order) plus an xgetbv OSXSAVE gate.
`test_intrinsic_insts` hand-builds every new IR op and runs the verifier and
the dump. `src/ir` (41 tests) and `src/backend/x64` (96 tests) pass.

### M8.113 evidence

**8-byte SIMD values end to end; ordered compares of 64-bit integer lanes.**

8-byte (one-word) SIMD vectors (`#simd[2]f32`, `#simd[2]i32`, `#simd[1]u64`,
`#simd[8]u8`, `#simd[4]u16`, ...) lower as `Mem` values. The representation
decision is to keep that class instead of introducing a one-word integer
class: every memory-object SIMD operator (mask compares, shifts, select,
reduce, min/max, negate, bit-gather, extract/replace, lane conversion) is
written against an address and shared with the wider vectors, while a
one-word integer class would either duplicate all of it or silently make
lane-wise arithmetic scalar word arithmetic (wrong for every multi-lane
vector). The ABI still classifies the object as its one machine word
exactly like the direct emitter. What was actually missing: an 8-byte
vector lane conversion (`(#simd[2]i32)(v)`) fell back because `convert_value`
had no float <-> integer scalar forms; it now mirrors `lower_conversion`
(`FPToSI`/`FPToUI`, `SIToFP`/`UIToFP`).

64-bit integer ordered lane compares (`simd.lanes_lt/le/gt/ge` on
`#simd[N]i64/u64`) had no packed form: SSE2 has no 64-bit compare. On
16-byte vectors (`Vec128`) `enc_vec_cmp` now walks the two lanes scalar
through the red zone - load the full 64-bit lanes, `cmp`, the predicate's
signed or unsigned condition via `setcc`, zero-extend, negate to an
all-ones mask - exactly the direct emitter's lane loop, and
`m_instr_scratch` declares `rax`/`rcx` for it. The selector's `ordered
comparison of 64-bit integer vector lanes` fallback is gone. Wider vectors
already used the memory-object lane loop.

The direct emitter moved 16-byte `movups` chunks over float vectors
narrower than 16 bytes (8-byte vectors, 4-byte f32), reading and writing
past the object; the chunk width is now `min(16, remaining)`
(`movups`/`movsd`/`movss`). It showed up as a wrong `#simd[2]f32` multiply
result.

Evidence:

- `INTERP_CASES` gained `simd64_local_ops`: 8-byte locals, copies and
  literals, static and dynamic lane access, `simd_extract`/`simd_replace`,
  float and integer arithmetic/bitwise/shift/min/max/negate/abs, mask
  compares, lane conversions both ways, a transmute, a struct field, an
  array element, a pointer store, indexing an rvalue result, a by-value
  parameter/result, reductions, and a 4-byte `#simd[1]f32` multiply.
- `INTERP_CASES` gained `simd_lanes_64bit_ordered`: signed and unsigned
  lt/le/gt/ge on 16-byte vectors with boundary values (the signed extremes
  and the unsigned sign bit), 32-byte i64/u64 compares, select and a
  32-byte mask reduction.
- Both pass interpreted (`test_interp_scalar_cases`,
  `test_passes_preserve_interp_results`) and are built with the direct
  emitter and with `-backend:ssa` under linear scan with and without the IR
  passes and the all-spilled reference allocator: identical exit status and
  **zero SSA fallbacks** in all three configurations.
- Oracle agreement: the same computations written with `core:simd`
  (`extract` instead of lane indexing) return the same values under the
  official compiler, and a boundary-value sweep over all eight predicates
  (every pair of 0, +-1, +-5, `INT64_MAX`/`MIN`, the unsigned sign bit, ...)
  matched scalar `i64`/`u64` expectations under SSA.
- `src/ir` 39 tests, all but the pre-existing `test_pair_values_differential`
  direct-emitter SIGSEGV cases (also failing with the pre-change compiler);
  `src/backend/x64` 96/96.

Known limitation (pre-existing, not introduced here): 16-byte `Vec128`
`simd.select` is a bitwise blend while the direct emitter's select copies
whole non-zero mask lanes, so a non-canonical mask literal selects
differently; comparison-produced masks (all-ones lanes) agree. The direct
emitter also mis-reads an 8-byte mask lane in some stack layouts
(`simd.select` after another mask/extract sequence), reproduced on the
pre-change compiler.

**Machine-state builtins under SSA: stack/frame addresses, rdtsc,
cpuid/xgetbv and the debug trap.**

The inline-only builtins the direct emitter expands at the call site had no
IR operation, so any SSA procedure using them fell back: `stack_pointer`,
`frame_address`, `return_address`, `address_of_return_address`,
`read_cycle_counter`, `x86_cpuid`, `x86_xgetbv`, `debug_trap` and
`valgrind_client_request`. New IR instructions carry them, and the selector
and encoder emit the direct emitter's exact sequences:

- `Stack_Addr` (op = source, int_value = level): `rsp` for `stack_pointer`;
  otherwise `rbp` walked `level` frames up the saved-frame chain, then
  `[rax+8]` for `return_address` or `rax+8` for
  `address_of_return_address`.
- `Read_Cycle_Counter`: rdtsc, then the high half shifted into place and
  combined into one 64-bit word.
- `Cpuid`: leaf and subleaf go to eax/ecx through one parallel move group (a
  swap between their locations is ordered), then cpuid with rbx pushed, the
  direct emitter's feature filter (the same CPU_FEATURE_CLEARS table, its
  skips as MIR labels), and the four results stored into the multi-return
  buffer at the same slot offsets the direct emitter uses - the offsets are
  packed into the instruction's immediate. `Xgetbv` is the same for
  eax/edx, with the component selector moved to ecx.
- `Debug_Trap`: int3.
- `valgrind_client_request`: the zero its stub returns (the real request
  sequence is unimplemented in both backends).

The builtin stub procedure bodies now lower too. Every direct call site is
expanded, so the stubs are dead code, but the whole-program differential
tests require zero per-procedure fallbacks, and a call through a procedure
value (which the direct emitter does not expand either) reaches the stub.

The allocator models each instruction's fixed scratch registers
(`m_instr_scratch`): rax for the address read, rax/rdx for rdtsc,
rax/rbx/rcx/rdx/r8/r9/r10 for cpuid and rax/rcx/rdx/r10 for xgetbv, so no
live value - operands included - can sit in a clobbered register; the rbx
cpuid clobbers is saved and restored around the instruction.

Evidence:

- `src/ir` 39/39, also with `ODINC_DEBUG_SSA_VERIFY=1`. The new
  `stack_frame_cycle` INTERP case checks the stack/frame/return addresses
  and a monotonic counter; every case is built with the linear allocator
  with and without the IR passes and with the all-spilled reference, with
  zero SSA fallbacks.
- `src/backend/x64` 97/97 (new `test_encode_machine_state_ops` pins the
  int3, rdtsc and stack-pointer encodings).
- e2e `ssa_machine_builtins`: `main`, `recurse`, `walk`, `trap_probe` and
  `cpuid_probe` are asserted SSA-emitted with the IR and allocation
  verifiers on, and the SSA and direct binaries print byte-identical
  cpuid/xgetbv/tsc/frame output and both exit 42 (cpuid results and the
  time-stamp counter are machine-specific, so parity is against the direct
  backend on the same machine; leaf 1's per-core APIC id is masked). e2e
  `debug_trap_builtin_ssa` traps with SIGTRAP (exit 133).
- Forced-SSA e2e sweep (`ODINC_BACKEND=ssa ./tests/e2e.sh`): the failure set
  is identical to a main build run the same way (26 pre-existing failures -
  incremental/cache tests that are direct-only by design plus pre-existing
  SSA miscompiles - and the load-flaky bst timing gate); no new failure.

### M8.124 evidence

**Mask comparisons: every lane kind the frontend accepts is lowered, bool
lanes included.**

`simd.lanes_eq/ne/lt/le/gt/ge` were already lowered for integer (signed and
unsigned, 1/2/4/8-byte), f16, f32 and f64 lanes at every vector size: the
packed `Vec_Cmp` forms for 16-byte vectors, the lane loop over the memory
object otherwise (M8.111). A differential matrix of 12 lane types across
vector sizes 4/8/12/16/32 bytes (each program compares two distinct operands
and then re-runs every predicate against itself), built with the direct
emitter and with `-backend:ssa`, produced identical exit codes and zero SSA
fallbacks for every lane type except `bool`. That was the one fallback left:
`#simd[N]bool` on a non-16-byte vector, where `lower_simd_mem_mask_cmp`
rejected bool because it has no integer kind. Bool lanes now load through the
lane's raw bit type and compare unsigned - exactly the direct emitter's
zero-extended byte compare - and store the all-ones/zero byte mask. The
16-byte bool vector already went through the packed path.

- The official compiler rejects `simd.lanes_*` on bool vectors ("expected a
  #simd type with an integer or floating point element"), so bool SIMD lanes
  are an odinc extension and their oracle is the direct emitter, which
  already accepted and emitted `#simd[N]bool`.
- Tests: the new `simd_bool_mask_lanes` INTERP case - all six predicates on
  4-, 8-, 12-, 16- and 32-byte bool vectors - and `simd_mask_predicates`
  (every predicate diffed against the scalar comparison per lane for i16, u32,
  f32 with a NaN and a -0.0 lane, f64, f16 and i64 vectors) are interpreted,
  built by the direct emitter and built by the SSA backend under linear scan
  with and without the IR passes and with the all-spilled reference allocator;
  every configuration exits 42 with zero fallbacks. Rewritten with
  `core:simd` (lane reads through `simd.extract`), the same program exits 42
  under the official compiler.
- `src/ir` 42/42, `src/backend/x64` 97/97.

### M8.125 evidence

**Wide bit sets: re-audit of the memory-object lowering; `or_*` over
memory-class results.**

The >16-byte bit-set lowering landed earlier in this effort (M8.84: the value
is the address of its backing storage, with word loops plus byte tails for
literals, `in`, equality, orderings, algebra, complement, compound assignment,
nested equality, conversions, and sret/by-value calls through the aggregate
ABI). This round re-audited it on the current tree, found one shape that still
fell back and closed it:

- `or_*` on a multi-return call whose first result is a memory object (a wide
  bit set, struct, array, ...) fell back with "or_* on an unsupported
  multi-return call": `allows_or_multi_return` only accepted the scalar and
  pair classes. It now accepts `.Mem` too. The value is the address of the
  hidden result buffer's slot (`slot_value`), copied by the ok path before the
  buffer is reused, and the error edge already blitted memory-class values into
  the buffer slots and named result locals. Repro: `s := f() or_return` with
  `f :: proc() -> (Set, bool)`.

Validation:

- New INTERP case `wide_bit_set_memory`: load/store as a value copy through
  globals, a struct field at a non-zero offset, an array element, a slice and a
  pointer; by-value and `#by_ptr` parameters; sret returns, multi-returns and
  `or_return` of a set; union boxing with a payload copy; `transmute` to the
  backing array and back; and the whole-word plus tail-byte loops on 17- and
  20-byte storage. It is interpreted, built with the direct emitter, and built
  with `-backend:ssa` under linear scan with and without the IR passes and the
  all-spilled reference, with zero SSA fallbacks.
- New PAIR case `wide_bit_set_containers`: wide sets as map values, union
  variants and `any` payloads, compared with the direct emitter under both
  allocators.
- `src/ir` 42/42, `src/backend/x64` 97/97. Both new programs also build with
  `ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1` (verifier-clean IR and
  allocation) and exit 42.

Findings left outside SSA (documented, not regressions):

- The direct emitter still diverged on wide sets whose storage size is not a
  multiple of 8: its comparison and algebra loops stepped whole u64 words and
  read/write past the object (a 17-byte `s <= t` can see stack garbage), and
  the M8.84-noted `switch`-on-a-wide-set and nested-aggregate equality bugs
  applied. All three are closed by M8.133 below (the e2e `bit_set_wide_ssa`
  pins the SSA side; `bit_set_wide_tail` pins the direct side).
- The frontend's bit-set constant was 128 bits wide: a literal with an element
  above bit 127 was rejected ("bit_set element is out of range") in a
  constant-required context (a `::` constant or a file-scope global
  initializer) although the official compiler accepts it. Runtime literals of
  any width worked. This was a frontend representation limit, not an SSA one;
  it is closed by M8.127 below.

### M8.123 evidence

**Union equality: tag plus the active variant's own deep equality, in both
backends and in the shared map `key_equal` helper.**

The repro (`map[union{i32, string}]` missing a string key whose header address
differed from the inserted one) was not in the deep-equality paths themselves -
those already dispatched on the union tag - but in `ensure_type_equal` in
`src/backend/x64/module_emit.odin`, which the runtime `Map_Info.key_equal`
points at for both backends (SSA map operations call `map_lookup_dynamic` like
the direct emitter). It fell through to a raw byte comparison of the whole
union: the string variant compared data pointers, and the i32 variant compared
12 bytes of padding past the payload. The union hasher already hashed the tag
plus the active variant, so hashes agreed while equality did not.

- `ensure_type_equal` now mirrors the reference `lb_equal_proc_generate_body`
  for unions: compare tags, nil equals nil, then dispatch on the tag to the
  variant's own generated equal helper at payload offset 0 (strings by content,
  floats with signed-zero normalization, structs field-wise, nested unions
  recursively). A single pointer-like variant compares as the variant value
  (the reference ABI elides that tag), matching the union hasher's prefix hash.
  Unknown tags are unequal.
- `emit_deep_eq_depth` (direct) and `lower_eq_union_check` (SSA) already
  compared tag + variant; they now also take the single-pointer-like-variant
  path (payload only), so `union{^int}` values that differ only in tag
  presence (nil tag vs an explicit nil pointer) compare equal like the
  reference.
- Padding audit: the direct emitter's `depth > 8` raw-byte fallback was the
  other leak - a union nested nine aggregates deep compared raw bytes, so a
  string variant with a different data pointer compared unequal (oracle and
  SSA both said equal). The fallback is gone: deep equality recurses on the
  type structure, which is finite (by-value containment cannot cycle), exactly
  like the SSA lowerer. Struct equality still skips padding field-wise, and
  union equality never reads past the active variant.
- The `union{^T}` layout difference stays: odinc keeps a tag (size 16 vs the
  reference's 8), so `size_of`, reflection and C interop still see the larger
  type. Equality and hashing special-case it to the reference semantics
  instead of changing the layout. `emit_map_key_not_equal` (currently
  unreferenced) still raw-compares non-string keys; simple-compare unions still
  hash raw bytes including the tag, as the reference does.

Tests: the `union_map_key_deep_equal` PAIR case (string key across pointers,
dirty padding, struct/array keys, 10-deep nested structs, pointer-union nil) is
the direct-vs-SSA differential and is pinned to exit 42; the e2e cases
`union_map_key_deep_equal` and `union_eq_ssa` (asserting `probe` is really
SSA-emitted and verifier-clean) cover the same matrix; a wider scratch program
(9 union shapes) matches the official compiler's output on both backends.
`odin test src/ir` (39 tests) and `odin test src/backend/x64` (96 tests) pass.

### M8.130 evidence

**SSA frame shrink: `Elem_Ptr`-derived pointers stay in their object's class,
destination operands are definitions (not leaks), `Cmp`/`Test` reads and the
`Rep_Zero` address are safe, and alloca layout places the strictest alignment
first.**

Baseline (full SSA build of `cmd/odinc` with `ODINC_DEBUG_FRAME=1`, before
this change): 4,935 procedures with full frame lines, frame sum 2,904,256 B -
allocas 2,041,049 B (70%), spill slots 477,504 B, outgoing 157,552 B. Largest
frame: `const_eval_expr` at 108,624 B (allocas 104,792 B). The escape histogram
is dominated by `Mov` call arguments (~19k events over the partial run), then
`Elem_Ptr`, `Store` and `Store_Stack`: an address handed to a call genuinely
escapes, so alloca sharing is near its sound limit and the wins below are the
cases the old rules misclassified.

- `Elem_Ptr` is a class edge like `Mov`/`Lea` (the result points inside, or
  one past the end of, the same object); the base is a safe read and the
  result is safe exactly when it is in the base's class.
- A class member as an instruction's `dst` is a definition, not a leak: the
  computed value lands in a vreg whose uses are all checked. (A pointer moved
  into a physical register or frame slot is the `Mov` *source*, still caught
  by the `Mov` rule.) This was the biggest single win.
- `Cmp`/`Test` are read-safe (nil checks compare an address without leaking
  it) and `Rep_Zero`'s address operand is safe like `Store`'s.
- Alloca layout orders colors by descending alignment (stable within a
  class), so strict requirements are met while `used` is small and padding
  waste on milder alignments shrinks.

Rejected after measurement (not landed):

- Merging the 8/16-byte spill-slot size classes into one heap: +0.55% total
  frame bytes on the probe (slots +3.9%) - growing an 8-byte color to 16
  costs more area than the extra reuse saves; `check_expr_impl` alone grew
  1,824 B.
- Breaking class merges at parameter vregs: no frame change at all.
- A unified slot+alloca pool: even with every item shareable, the combined
  ceiling equals the sum of the separate ceilings (`const_eval_expr`:
  slots+allocas 108,102 B vs combined ceiling 79,720 B; the theoretical
  alloca-only ceiling is 76,136 B) - the spans barely interleave, and the
  residual is prologue objects plus call-argument escapes, which no layout
  pass can share.

Probe A/B (bounded SSA build of the temporary frame-probe program, which
reaches the large sema procedures; peak RSS ~5.1 GB): 1,254 common procedures,
total 799,968 -> 782,080 B (-17,888, -2.24%); allocas 597,688 -> 579,645 B
(-3.02%); slots and outgoing unchanged. `const_eval_expr` 108,624 -> 95,632 B
(-12.8%), `check_expr_impl` 66,096 -> 65,312 B.

Tests: new unit tests `test_alloca_elem_ptr_stays_confined` and
`test_alloca_layout_places_stricter_alignment_first`; `odin test
src/backend/x64` (99 tests) and `src/ir` (42 tests) pass; `tools/ssa_fuzz.py
--count 150 --seed 7` reports 0 failures; a `-backend:ssa` build of
`tests/src/bst.odin` builds and runs.

Limitation: the full `-backend:ssa` build of `cmd/odinc` needs ~11-12 GB RSS
(killed by the 8 GB guard used for these measurements), so there is no
full-program after number - the probe above is the before/after evidence, and
its `const_eval_expr` baseline (108,624 B) matches the full-build baseline.
Known gap 4 (the SSA-built compiler's stack need) is essentially unchanged:
recursion depth and the large direct-checker frames dominate, and alloca
sharing is at its sound limit given call-argument escapes.

### M8.140 evidence

**SSA frame shrink, call-argument escapes: compiler-generated result
buffers handed over through the hidden sret pointer (RDI) no longer
escape their alloca class, so sequential result buffers (above all the
multi-return allocator-call buffers) share frame slots with confined
objects outside their spans.**

Reproduction of the M8.130 probe at this branch's base (707b857): the
temporary frame-probe program was reconstructed (`tools/frame_probe`:
a main that parses a file with parser2 and checks it with `sema.check`,
reaching the large sema procedures; bounded `-backend:ssa` build with
`ODINC_DEBUG_FRAME=1` under an 8 GB RSS guard, peak ~7.5 GB). It does
not reproduce M8.130's exact baseline (1,254 procs, 799,968 B then;
`const_eval_expr` 108,624 B): the probe main is not the original and 24
later commits changed sema/selection/regalloc. At HEAD the same probe
gives 2,110 common SSA procedures, frame sum 1,303,056 B (allocas
983,944 B, spill slots 162,328 B); `const_eval_expr` 51,968 B,
`check_expr_impl` 59,552 B, `check_impl` 81,792 B. All A/B numbers
below are on this probe at HEAD.

Escape histogram at HEAD before (29,216 alloca items over the probe,
temporary instrumentation, removed after measuring): confined/
shareable 15,771 items / 855,914 aligned B; escaping only through a
parallel-group `Mov` to a register (a call argument) 10,951 /
463,566 B - the M8.130 wall, dominated by `Mov` call arguments;
escaping as a stored value only 1,833 / 38,558 B; prologue objects
(aggregate parameters, hidden result pointer, context) 471 / 18,280 B,
never shared; everything else 200 items / ~21 KB combined.

The call-argument shape splits into two very different cases. A user
pointer argument (`f(&local)`, `f(ptr)`) genuinely escapes: the callee
may retain the address past the return, so those classes stay
unshareable. A compiler-generated result buffer is different: the
buffer is created by the caller for one call, its address reaches the
callee only as the hidden sret pointer in RDI, it is not user-visible
in the callee (multi-return results are values the callee's generated
code stores through the pointer; no user expression can name it), and
its storage lifetime ends at the return. Sequential buffers therefore
have disjoint spans and may share a slot - the same discipline as
confined-object sharing, with the span still covering the post-call
reads of the callee-written contents.

Implementation: selection marks the hidden-buffer `Mov` with a new
`M_Instr.sret` flag, and the escape analysis in `ra_layout_allocas`
treats a marked move's source as a confined use (the class's other
uses still count - a buffer also stored as a value still escapes).
Marking policy in `sel_call`:

- direct internal callees (`callee_idx >= 0 && !is_foreign`): marked;
- indirect multi-return callees (proc type with >1 results): marked -
  a conforming callee implements the Odin hidden-buffer convention,
  which only Odin-generated procs do (an indirect foreign callee for
  such a proc type would already be ABI-incompatible with the hidden
  buffer passed in RDI). This is the allocator-proc shape and the
  largest single contributor;
- foreign multi-result MEMORY-class calls (the C staging image passed
  as the SysV sret pointer): marked (SysV sret lifetime is the call);
- direct foreign single-result sret and indirect single-result sret:
  left unmarked (conservative; a C SysV sret callee is possible).
  Measured on the probe either way: marking them too changes the sums
  by 0 B.

Probe A/B (2,110 common procedures): total 1,303,056 -> 1,102,656 B
(-200,400, -15.4%); allocas 983,944 -> 783,430 B (-200,514, -20.4%);
spill slots unchanged; 622 procedures shrink. Direct-internal marking
alone: -76,688 B (3,013 items); the indirect-multi allocator shape
adds -123,712 B. `const_eval_expr` 51,968 -> 24,496 B (-52.9%),
`check_expr_impl` 59,552 -> 32,224 B (-45.9%), `check_impl` 81,792 ->
58,272 B (-28.7%). After the change, 8,571 sret-only items (250,592
aligned B) share slots; the remaining call-argument-only escapes are
2,372 items / 212,398 B, essentially all genuine user pointer
arguments (declined: the callee may retain them).

Rejected after measurement (not landed):

- Marking `Mem_Cmp` helper-call arguments (generated helpers only
  read): 0 B on the probe - compared objects are long-lived or escape
  elsewhere. The flag stays sret-only.

Tests: new unit tests `test_alloca_sret_buffers_share_disjoint_slots`,
`test_alloca_unmarked_call_arg_keeps_own_slot`,
`test_alloca_sret_buffers_overlapping_do_not_share` and
`test_alloca_sret_buffer_with_other_escape_keeps_slot`;
`odin test src/backend/x64` and `odin test src/ir` pass (see the commit
message for counts). The probe program built with `-backend:ssa` runs
and checks a self-contained program cleanly (bare `sema.check` cannot
resolve `core:` imports, so `tests/src/bst.odin` is not usable input
for it).

Known gap 4 update: the SSA-built compiler's stack need shrinks with
these frames (the large sema procedures above are direct-emitter
frames in a self-build, not SSA frames, so the self-build stack floor
is only indirectly helped); the remaining call-argument escapes are
genuine user pointer escapes.

### M8.122 evidence

**#soa element ranges through a `#soa^` pointer (`for v in ep^`,
`for &v in ep^`), and the previously reported `#soa[dynamic] for &v` crash.**

The `#soa[dynamic] for &v` runtime crash reported in the earlier limitation
notes does not reproduce at this base: the official
`tests/issues/test_range_snapshot` package (merged by
`tools/mk_official_test.py`) passes 30/30 under both backends, every one of its
six files also passes under odinc's official test runner (direct and SSA), and
the merged official `tests/core/runtime` suite passes 68/68 under both
backends (it used to crash in `test_copy_soa_blocks`; that is fixed too).

What was still broken is the neighbouring `#soa^` element range:

- `ep := &fixed[1]` over an #soa array is a `#soa^` pair; ranging over `ep^`
  was rejected with `cannot dereference value of type [4]u16`. The for-in
  desugar downgraded `__iter_` to a by-value copy of the element for
  non-dynamic collections, while the synthesized length and index still
  dereferenced it (`__iter_^`). A second path re-indexed the gathered `ep^`
  for multi-leaf elements, addressing a copy.
- Fix (shared sema): a `#soa^`-rooted iterable keeps `__iter_` as the pointer
  (the header-copy rule for plain arrays and slices does not apply), and the
  multi-leaf re-index is skipped for a `#soa^` deref, which is a gathered
  value and not a place. `for &v` then writes the real columns, `for v` and
  `#reverse for` read them.

Validation:

- A minimal program (`&fixed[1]` over `#soa[3][4]u16`, value loop, `&v` loop,
  `#reverse`, then the direct `ep` forms) prints the same output as the
  official compiler under both backends; a `[4]S` element with multi-leaf
  struct fields matches too.
- `tests/e2e.sh`: new `soa_pointer_deref_range` case (exit 42, the same
  program exits 42 under the official compiler); the #soa subset of the suite
  is 499 passed, 0 failed.
- `src/ir` 41/41 and `src/backend/x64` 96/96.
- `tests/issues/test_range_snapshot` 30/30 and `tests/core/runtime` 68/68,
  merged, under both backends.

Limitation: the reported crash being absent, no crash-specific fix was made;
the fix above is the one remaining `#soa` range defect found in this area.

### M8.117 evidence

**#soa leftovers: multi-leaf stores and lanes, swizzle stores,
`return soa_unzip(x)`, contextless `make` with an explicit allocator, and the
official runtime `copy` crash.**

- Whole-field stores through a multi-leaf field now land in the columns in
  both backends, through an #soa index (`s[i].pos = v`) and through a #soa^
  pair (`p.pos = v`). The SSA lowers them statement-wise (the address path
  would gather a temporary and lose the write); the direct emitter gained the
  same for multi-lane swizzle stores (`.yx`, `.xz`, ...), which previously
  wrote through a gathered temporary - non-contiguous lanes even wrote outside
  the scatter window.
- A runtime lane index into a split field (`s[i].col[j]`, `p.col[j]`) is now
  its real column: inline columns by a dispatch over the staggered offsets,
  stored column pointers through their eight-byte slots. Both a read and a
  write.
- `return soa_unzip(x)` is accepted by the frontend (the return check treated
  the multi-valued expression as one value) and lowered by the SSA backend
  from the operand header resolved once.
- `make(#soa[...], len, cap, alloc)` in a contextless procedure: the Allocator
  ABI is derived from the argument's type (it lives in the type, not the
  context), and the allocator call passes a null context like the direct
  emitter's zeroed context register. A contextless callee reached through a
  contextful procedure value accepts the caller's trailing context argument
  (it is dead).
- The official `tests/core/runtime` chunk-4 crash in `test_copy_soa_blocks`
  was not #soa-specific: staging a by-value aggregate whose size is not a
  multiple of eight loaded its partial final eightbyte as a whole 8 bytes,
  and the test's source ends exactly at an inaccessible page. The selector
  now stages such aggregates through a padded frame temp (commit 363be8f).

Validation:

- `src/ir` 39/39 and `src/backend/x64` 96/96.
- `src/ir/lower_test.odin`: new INTERP cases `soa_return_unzip` and
  `soa_multileaf_index_store` (multi-leaf stores through an index and a #soa^
  pair, a runtime lane into a split field, a multi-lane swizzle store; all
  three SSA configurations, zero fallbacks), PAIR cases
  `soa_contextless_make_alloc` (pinned SSA-emitted by `PAIR_MUST_LOWER` via
  the debug procedure list) and `partial_eightbyte_arg_guard` (a 12-byte
  struct ending at a guarded page).
- All 45 #soa cases extracted from `tests/e2e.sh` exit with their expected
  code under both backends, including `soa_ptr_split_fields` and
  `soa_split_ref_iteration` (both were SSA miscompiles at the previous
  HEAD).
- The merged official `tests/core/runtime` chunk 4 (17 tests, including
  `test_copy_soa_blocks`) passes under both backends.

Limitations: compound assignment to a multi-leaf field (`s[i].pos += v`)
still reports a clean lowering failure in the SSA; a swizzle store whose
selected lanes are not uniform leaves keeps the old gather-then-write path;
`#soa[dynamic] for &v` still crashes at runtime (`test_range_snapshot`).

### M8.119 evidence

**Dynamic type information: the Type_Info base unwrap and the runtime type
reflection helpers.**

- `type_info_of` of a runtime type id already indexed the generated type
  table (`Type_Info_Dynamic`: table address + id * 8, then a load). The
  `type_info_base` form (`or_index == 1`) was the remaining fallback: after
  the table lookup it must strip the `Type_Info_Named` wrappers at runtime.
  `lower_type_info_base` emits the direct emitter's loop: load the
  `Type_Info.variant` union tag (at the variant field offset plus the
  union's tag offset, at the tag's own width), compare it with the Named
  variant's tag (`union_tag_for_variant`, so `#no_nil` unions agree), and on
  a match load the Named's `base` pointer and repeat. The loop-carried
  pointer lives in a slot (a phi cannot reference its own back-edge value
  before it exists; mem2reg promotes the slot when it can). When the program
  carries no `$Type_Info`/`$Type_Info_Named` structs, or the variant field is
  not a union, the value is returned unchanged exactly like the direct
  emitter; a union tag size other than 1/2/4/8 bytes falls back with a reason.
- base:runtime is imported wholesale as builtin wrapper procedures, which
  lowering rejected outright. The type reflection helpers have ordinary
  Odin bodies with no compiler-lowered shape, so `type_info_base`,
  `type_info_core`, `typeid_base` and `typeid_core` are now allowed through
  (`runtime_type_info_helper`) and the rest stay direct. `typeid_base` and
  `typeid_core` lower the dynamic `type_info_of` plus the unwrap and the
  `Type_Info.id` read; `type_info_base`/`type_info_core` lower their variant
  walks.
- Type switches and assertions on `any` already lower with the dynamic tag
  (the header's type id): the switch chain is an integer compare per case,
  binding copies the payload (blit for memory objects, address for ref
  bindings, the whole header for a default), the `v, ok :=` assertion is a
  branch and phi so the payload is only read on a tag match. This round adds
  corpus coverage for `any` values read back from an array with a dynamic
  tag, not new code.

Evidence:

- **Differential**: the `dynamic_type_info_base` pair case (base/core
  unwraps through a multi-level Named chain and an enum, `typeid_base`/
  `typeid_core`, the bare `type_info_base(id)` unwrap, a variant switch on
  the unwrapped Type_Info, `any` type switches and assertions on array
  elements) agrees with the direct emitter under linear scan with and
  without the IR passes and under the all-spilled reference allocator.
  `src/ir` 42/42, `src/backend/x64` 96/96.
- **Zero fallbacks**: `test_runtime_type_info_helpers_ssa` builds a
  reflection program with `ODINC_DEBUG_SSA=1` (plus both verifiers) and
  asserts that `main`, the probe procedures and `type_info_base`,
  `type_info_core`, `typeid_base`, `typeid_core` all have `ssa emit:` lines
  and the program exits 42.
- **Oracle**: a reflection program using `core:reflect` (`type_info_base`/
  `type_info_core`, `typeid_base`/`typeid_core`, `type_kind`, a
  `#partial switch` on `Type_Info.variant`) prints identical output under
  the official compiler, the direct emitter and SSA (linear scan).

### M8.120 evidence

**By-pointer deferred calls, `debug_trap` and `valgrind_client_request`.**

- *Direct emitter, `@(deferred_in_out_by_ptr)`.* The call was queued twice: an
  input-only deferred call before the call (the `@(deferred_in_by_ptr)` rule
  also matched in_out) and the combined input+result one after it. It queues a
  single call now, with the input addresses first and the result addresses
  after, exactly like `@(deferred_in_out)` and the reference compiler.
- *SSA, `@(deferred_in_by_ptr)` / `@(deferred_out_by_ptr)` /
  `@(deferred_in_out_by_ptr)`.* The lowering reuses the existing deferred-call
  machinery: by-pointer inputs are captured at the call site and passed as
  addresses of their own copies; by-pointer results are staged into fresh frame
  objects and passed as `^T`. `capture_deferred_results` takes the by-pointer
  flag, the sret buffer is queued for both by-value and by-pointer kinds (the
  direct emitter already did), and `deferred_call_unsupported` accepts all six
  kinds. The copy is keyed by the checked argument type, not the IR value
  type: an aggregate value is represented by a `^T`-typed address, and using
  the IR type would have stored the address instead of the aggregate.
- *`debug_trap`.* New IR `Debug_Trap` (no operands, no result, not a
  terminator) selected to the new MIR `Int3` and encoded as `0xCC` - the direct
  emitter's instruction, now shared through `encoder.int3`. It is a DCE root
  (it has a side effect), and the IR interpreter reports it as an error. The
  call site in `lower_call` expands the builtin; the stub body lowers like any
  other void procedure.
- *`valgrind_client_request`.* No inline expansion in either backend: SSA
  leaves it an ordinary call to its zero-returning stub, and the stub body is
  now in `intrinsic_stub_name` so it lowers instead of falling back.

Evidence:

- `INTERP_CASES` gained `deferred_by_ptr` (sret, register-returned aggregate,
  in-out and in-by-ptr with a scalar and an aggregate input - the caller's
  later writes are not visible to the deferred procedure) and
  `deferred_by_ptr_multi` (multi-return out, in-out and in-by-ptr). Both pass
  interpreted and in `test_interp_matches_direct_emitter`: the direct emitter
  and `-backend:ssa` under linear scan with and without the IR passes and the
  all-spilled reference allocator produce the same exit status with **zero SSA
  fallbacks** in all three configurations.
- `INTRINSIC_CASES` gained `debug_trap_guarded` (the trap sits behind a false
  global, so it is compiled but never executed; both backends and the stub are
  SSA-emitted) and `valgrind_stub` (the request returns 0). Zero fallbacks
  under the linear-scan and all-spilled allocators, exit 42. An unguarded
  `debug_trap` call exits with SIGTRAP (status 133) under both backends.
- `src/ir` 41/41, `src/backend/x64` 96/96.

### M8.121 evidence

**Tagless unions: the reference layout for a single pointer-like variant.**

The reference elides a union's tag exactly when the union has one variant and
that variant is internally pointer-like (`^T`, `[^]T`, `cstring`,
`cstring16`, `proc`, `rawptr`; a named distinct type through to its base).
It is not "all variants pointer-like" and not "max variant size <= 8":
`union{^int, ^f64}` and `union{uintptr}` keep a tag (16 bytes), while
`union{^int}`, `union{rawptr}`, `union{cstring}`, `union{proc()}`,
`union{[^]int}` and `union{MyDistinctPtr}` are 8 bytes, `size_of(variant)`.
Nil is the nil pointer; `#no_nil`/`#shared_nil` do not change the rule (the
reference predicate ignores the union kind).

- `types`: `is_internally_pointer_like` and `union_is_tagless` mirror the
  reference predicate; `finalize_union_layout` stores no tag for such a union
  (size = align_up(max variant size, union align), align = max variant align,
  `tag_offset = max variant size` - the reference `Type_Info_Union.tag_offset`
  reports the variant block size even without a tag). `union_tag_for_variant`
  returns the logical tag 1 (the tag is not stored; backends derive it).
- Both backends derive the effective tag from the stored pointer (non-nil ->
  1, nil -> 0) and skip tag stores, so assertions, `.(type)` switches,
  `or_return`/`or_else` nil checks, `u == nil` and the `type_of` switch tag
  all agree with the layout by construction. The union-equality round's
  duplicated "single pointer-like variant" special cases are gone: equality,
  deep equality and hashing branch on `tag_size == 0`.
- Type info: a single-variant union of simple variants is Simple_Compare (so
  no `equal` proc), matching the reference; `proc`, `bit_set` and
  `Soa_Pointer` are simple compare and `cstring` is not, as in the reference.
- The SysV classifier no longer marks a tag eightbyte: `union{^int}` is one
  INTEGER eightbyte, and a struct field, a by-value union argument and a
  union-plus-int pair match a gcc-built C shared library under both backends.

Found on the way: nil `cstring` deep equality dereferenced address 0 in the
direct emitter (now equal pointers are equal and nil only equals nil, like
`cstring ==`), and aggregate cstring equality in the SSA lowering compared
pointers instead of content.

Validation: a differential program (shapes, `size_of`/`align_of`, type-info
flags/tag offset/`equal`, nil and non-nil comparisons, single- and two-result
assertions, switches, map keys, `type_hasher_proc` values for fixed fake
pointers, union-in-struct/array/any) is byte-identical to the official
compiler under both backends, as is a second program for `#shared_nil`,
`or_return` and tagless error unions; `src/types` 19/19, `src/sema` 44/44,
`src/ir` 41/41 and `src/backend/x64` 96/96.

Limitations: the official compiler crashes generating a hasher for a tagless
union with a non-simple variant (`union{cstring}`); odinc hashes the variant
content. `union{}` is accepted by the reference (0 bytes) but still rejected
by odinc. `union #align(N)` is dropped by odinc's parser (pre-existing:
`union #align(16) {^int}` is 16/16 in the reference, 8/8 in odinc). The
displayed `tag_type` name differs (`uint` vs `u64`) because odinc folds
`uint`/`uintptr`/`u64` into one builtin type id.

### M8.111 evidence

**Wide SIMD operations beyond element-wise arithmetic: masks, shifts, select,
reduce, min/max and bit-gather.**

The M8.98 wide-SIMD round left these as fallbacks. They now lower as unrolled
lane loops over the memory object, each lane matching the current direct
emitter's scalar lane sequence:

- mask comparisons (`simd.lanes_eq/ne/lt/le/gt/ge`): load both lanes as
  scalars, compare, and store an all-ones or zero mask lane of the lane's bit
  width. Float lanes use IEEE comparisons through `fcmp` (NaN never matches
  for eq/lt/le/gt/ge and always matches ne, -0.0 equals 0.0 - the direct
  emitter's `ucomis` + parity dance), f16 lanes widen to f32 first, integer
  lanes compare with their own signedness. This covers every vector width,
  including 8-byte vectors and f16/f64 lanes.
- shifts (`simd.shl/shr` with a vector count or a scalar count): every lane
  loads zero-extended as its own bit pattern (a signed right shift loads the
  signed lane type so it sign-extends first), the shift runs at 64 bits, the
  count is explicitly masked to 63, and the result truncates back to the lane
  width. The explicit mask is what reproduces the direct emitter: x86 masks a
  64-bit shift count, while the IR's checked shift semantics zero a count at
  or above the operand width. A scalar count is converted once and reused for
  every lane; a 16-byte vector count is materialized into a temp.
- `simd.select`: starts from the false operand and overwrites whole mask
  lanes that are non-zero, exactly like the direct emitter (which deliberately
  copies whole lanes - a b32 mask lane with only a high byte set must not mix
  two operands byte by byte).
- horizontal reductions (`simd.reduce_add/mul/min/max/and/or/xor`): float
  lanes fold with their scalar operations (`min`/`max` as `x < y ? x : y`,
  which is `minss`/`maxss` including their NaN and equality behavior); integer
  lanes fold at 64 bits (sign-extended for signed lanes) and truncate to the
  lane width once at the end; f16 lanes are bit patterns folded as u16, like
  the direct emitter's integer path.
- `simd.min`/`max`: float lanes as `minss`/`maxss` (`x < y ? x : y`), integer
  lanes as a signed/unsigned compare and select keeping the left lane on
  equality.
- bit-gather extract (`simd.extract_msbs`/`extract_lsbs`): lane 0 becomes the
  lowest bit of the result and each later lane the next one up, folding the
  top or low bit of every lane into a `u64` accumulator that truncates to the
  bit set's backing size. 16-byte vectors materialize their XMM value into a
  temp first.

Correct-or-fall-back keeps precise reasons for what stays out: f16
`min`/`max` (the direct emitter's f16 arithmetic path stores the left operand
back for min/max - a pre-existing direct-emitter bug, not replicated here),
`simd.select` whose mask lane size differs from the data lane size (the direct
emitter copies the data size out of the mask object), bit-gather of a bit set
wider than 8 bytes (the direct emitter only fills RAX), and a shift count of
float type.

Evidence:

- `INTERP_CASES` gained `wide_simd_masks_folds`: lane comparisons on 32-byte
  f32, f64, u64 and f16 vectors and on 8-byte f32 vectors (NaN lanes
  included), whole-lane select with non-canonical mask lanes, vector and
  scalar shift counts with signed and unsigned lanes and counts past the lane
  width, `min`/`max` on float and signed integer lanes, the reductions
  (including f16 and signed i8 lanes and a NaN fold), and bit-gather extracts
  on 8-, 16- and 32-byte vectors. It passes interpreted
  (`test_interp_scalar_cases`) and `test_interp_matches_direct_emitter`
  builds it with the direct emitter and with `-backend:ssa` under linear scan
  with and without the IR passes and the all-spilled reference allocator:
  identical exit status and **zero SSA fallbacks** in all three
  configurations. `wide_simd_local_ops` and `wide_simd_lanes_abi` still pass
  unchanged.
- Oracle agreement: the same computations written with `core:simd`
  (`extract` instead of lane indexing) print identical values under the
  official compiler and under odinc with both backends for `select`,
  `min`/`max`, vector shifts, the signed right shift, the min/max/xor
  reductions and the bit-gather extracts.
- `src/ir` 39/39, `src/backend/x64` 96/96.

Not fixed here (pre-existing on mainline): a 16-byte float `simd.reduce`
(`#simd[4]f32`) crashes the compiler - `enc_vec_reduce` feeds float lanes to
`emit_load_int_from_mem`, which has no float case.

### M8.115 evidence

**Half-precision SIMD arithmetic, reductions and negation.**

SSE has no packed half arithmetic: every half operation widens the lane to
f32 (exact), operates there, and rounds back to a half. The direct emitter
already did this per lane for element-wise add/sub/mul/div; the SSA backend
now matches it and the remaining half operations are corrected on both
sides:

- 16-byte half vectors (`#simd[8]f16`) fell back with "f16 vector
  operation": the packed Vec128 path would have added the bit patterns as
  integers. Half arithmetic on a Vec128 value now spills the operands to
  temps, runs the same lane loop as the wide memory path, and loads the
  result back as one XMM word.
- `simd.min`/`max` of half vectors fell back ("unsupported f16 binary
  operator"): the direct emitter's half loop had no min/max case and stored
  the left operand back. Both now compute `minss`/`maxss` on the widened
  lanes - the second operand wins a NaN or an equal pair, which is exactly
  the reference compiler's choice (min/max of `{-0.0, 2.0}` and `{+0.0, -0.0}`
  agree bit for bit).
- Horizontal half reductions were folded as u16 bit patterns (an integer
  add of the encodings). Add/mul now widen, operate in f32 and round back to
  a half after every step (the reference rounds each operation in half
  precision), starting from the intrinsic's identity (+0.0 / 1.0); min/max
  use fmin/fmax semantics - a NaN lane is ignored, an accumulator NaN is
  replaced, and an equal pair keeps the accumulator. and/or/xor stay
  bitwise folds. 16-byte half vectors reduce through the lane loop as well.
- Unary negation of half vectors treated each 4-byte group as one f32 and
  flipped the sign of every second lane: the direct emitter now flips each
  2-byte lane's sign bit (for arrays, matrices and every SIMD width), and
  16-byte half vectors lower through the wide lane loop.

Evidence:

- `INTERP_CASES` gained `f16_vec_arith`, `f16_vec_special` and
  `f16_vec_reduce`: lane-wise add/sub/mul/div and negation on 8-, 16- and
  32-byte vectors, min/max and arithmetic around NaN, infinities and -0.0
  (bit-exact checks), and add/mul/min/max reductions on all three widths
  including a per-step rounding input, the -0.0 identity and NaN in first and
  last position. They pass interpreted and
  `test_interp_matches_direct_emitter` builds them with the direct emitter
  and `-backend:ssa` under linear scan with and without the IR passes and the
  all-spilled reference allocator: identical exit status and **zero SSA
  fallbacks** in all three configurations.
- Oracle agreement: a differential program printing every lane and reduction
  as hex matches the official compiler on all values except the sign of NaNs
  produced by invalid operations (e.g. `inf - inf`): x86 yields -NaN
  (`0xfe00`) there while the reference canonicalizes to +NaN (`0x7e00`). NaN
  signs are unspecified by IEEE, and the direct emitter is the reference for
  the SSA subset, so this is documented rather than chased.
- The old bit-pattern reduce expectation in `wide_simd_masks_folds`
  (1 + ... + 16 = `0x6E00` as raw encodings) is now `0x5840` (136.0).
- `src/ir` 39/39, `src/backend/x64` 96/96.

### M8.100 evidence

**Forced-SSA e2e sweep, round 3: no miscompile found.**

The whole e2e suite was run with `ODINC_BACKEND=ssa`
(`ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ./tests/e2e.sh`), which
makes SSA the default backend for every build that does not pass an explicit
`-backend:` flag (the CLI flag still wins; only the two LLVM cases and the
handful of explicit `-backend:ssa` helpers name a backend). Same methodology
as the M8.91 and M8.88 sweeps, on a tree that gained the pair-size bit sets,
f16 and ordered SIMD mask compares, matrix literals/indexing/arithmetic,
foreign by-value aggregates, C-varargs intrinsics, `@(deferred_out)`/
`@(deferred_in_out)`, indirect variadics, vector equality and the `#soa`
fallback ABI fix. Result: **1059 passed, 14 failed** of 1073 cases. The 14
failures are the same non-semantic set as in the previous sweeps:

- 13 incremental / emission-replay / interface-cache / persistent-session
  tests (`incremental_main_edit_reuses_semantic_state`,
  `incremental_emit_replay_matches_full_build`,
  `incremental_const_edit_matches_full_build`,
  `emit_replay_{reuses_unchanged_procs,daemon_refreshes_entry,on_by_default}`,
  `build_iface_{prunes_and_matches,retries_on_replay_miss}` (three rounds
  each) and `session_resume_after_daemon_restart`). They are
  direct-backend-only by design: `driver.odin` gates interface pruning,
  session restore/save, package-emit caching and emission replay on
  `backend == .Direct`, so under a forced SSA default there is no replay or
  session to assert and the tests fail on their own "replay not reported" /
  "seed build failed" checks. Same triage as M8.91 and M8.88.
- `check_bst_under_150ms` - the known load-flaky timing gate: 160 ms during
  the linear sweep and 155 ms during the spill sweep (both with the suite's
  parallel jobs running). Best-of-5 on the idle machine: 155 ms with the
  direct backend and 156 ms with `ODINC_BACKEND=ssa`. `check` never emits
  code, so the backend cannot matter; the machine is simply at the gate.

The features under test are covered by their own e2e cases, all green under
the forced SSA default: `bit_set_pair_sizes(_ssa)`, `bit_set_wide_ssa`,
`wide_bit_set_transmute_complement`, `f16_scalar_ops_ssa`, `f16_procs_ssa`,
`foreign_aggregate_abi_ssa`, `foreign_variadic_{snprintf,printf}_ssa`,
`foreign_variadic_indirect_snprintf_ssa`, `ssa_c_va_arg`,
`variadic_proc_values_ssa`, `deferred_out_multi_args`, `deferred_out_in_out`,
`matrix_const_diagonal`, `matrix_intrinsic_{transpose,hadamard_outer_flatten}`,
`vec128_ssa` and `ssa_append_ptr`.

A second, full sweep with the all-spilled reference allocator
(`ODINC_BACKEND=ssa ODINC_SSA_REGALLOC=spill`) produced the identical result
- 1059 passed, 14 failed, the same 14 - so neither allocator mishandles the
new lowering shapes.

The `tests/e2e.sh` inherited from HEAD did not parse (`ssa_append() {
e2e_run_async _e2e_ssa_append "$@" }` lost the `;` before `}`, so the closing
brace became an argument and the function never closed). It was repaired
locally to run the sweep; the same repair is already on mainline and is not
part of this branch's commits.

Validation: `src/ir` 38/38 (also 38/38 with `ODINC_SSA_REGALLOC=spill`),
`src/backend/x64` 89/89, `src/sema` 42/42.

### M8.98 evidence

**Wide SIMD vectors as SSA values: memory objects with lane-loop operations.**

`ir.value_class` still gives a 16-byte `#simd` type the `Vec128` class and every
other SIMD width the `Mem` class, so a wide vector is an address in SSA exactly
like a matrix or a struct: the local is a padded alloca, whole-value copies are
`Blit`, and the ABI treats it as an aggregate (stack words for parameters, the
hidden result buffer for returns). What was missing was the lowering around
that representation, plus the up-front rejection: `lower_procedure` used to
fail every procedure with a `#simd` local or result that was not one XMM word
("simd/matrix local"), so such procedures always fell back to the direct
emitter.

What now lowers for memory-class vectors (wide, and the 8-byte vectors that
were rejected the same way):

- locals, parameters and results of any SIMD width; whole-value assignment,
  initialization and zeroing (blit/mem_zero);
- literals: `#simd[N]T{a, b, ...}` fills a zeroed alloca lane by lane (16-byte
  vectors still load the whole XMM word);
- element access: `v[i]` read and write (the existing address path), `v.x`
  single-lane swizzles, arbitrary swizzles/shuffles as lane-copy loops (the
  packed `pshufd` and general `Vec_Shuffle` forms stay for 16-byte vectors),
  and the `simd.extract`/`simd.replace` intrinsics (`replace` copies the object
  first, preserving value semantics). `simd_replace` on 16-byte vectors also
  lowers now: the old check required `or_index == 2`, a form the checked tree
  never sets for replace;
- arithmetic: `+ - * / % & | ~ &~` on two vectors of the same type as an
  unrolled lane loop (per lane: load of the lane type, the scalar operation,
  store into a fresh result object), with f16 lanes widening to f32 and
  narrowing back exactly like scalar f16. Compound assignment (`v += w`, ...)
  computes the result and copies it back; `-v` negates lane by lane (floats
  `FNeg`, halves flip the sign bit, integers subtract from zero);
- `len(v)` is the static lane count;
- vector-to-vector conversions convert lane by lane (a same-size reinterpret
  would be wrong for e.g. integer to float lanes); array <-> vector
  conversions keep the same-size reinterpret.

Correct-or-fall-back: the aggregate binary guard lets SIMD through to
`lower_binary`, which lowers the operators above and fails the rest with a
precise reason; scalar paths that would otherwise treat an address as a word
were closed (`min`/`max` of a memory aggregate now fails instead of comparing
addresses). Mask-valued comparisons (`simd.lanes_*`), shifts,
`simd.select`/`simd.reduce` and bit-gather extract still fall back. The ABI's
SSEUP gate now only applies to aggregates of at most 16 bytes: anything larger
is MEMORY-class on the stack, which is what lets 32-byte vectors cross call
boundaries.

Evidence:

- `INTERP_CASES` gained `wide_simd_local_ops` (a 32-byte f32 vector: literal,
  whole-value copy, static and dynamic lane read/write, compound lane
  assignment, `+ - * /`, `len`, equality, a swizzle to a 16-byte result,
  extract/replace) and `wide_simd_lanes_abi` (u32 bitwise operators, 32-byte f16
  arithmetic, and a 32-byte vector passed by value and returned through the
  hidden result buffer). Both pass interpreted (`test_interp_scalar_cases`),
  and `test_interp_matches_direct_emitter` builds them with the direct emitter
  and with `-backend:ssa` under linear scan with and without the IR passes and
  the all-spilled reference allocator: identical exit status and **zero SSA
  fallbacks** in all three configurations.
- Oracle agreement: the same computations written with `core:simd`'s
  `extract`/`replace`/`swizzle` (the official compiler rejects `v[i]` on a
  vector, and a `main` returning `int`) print identical lines under the
  official compiler and under odinc: `sum0 11 sum3 7`, `prod0 10 prod7 64`,
  `diff0 -9`, `quot0 1 quot7 8`, `acc 28`, `len 8`, `eq false`, `c0 3`,
  `q0 3 q3 4`, `ext5 6`, `r0 42 v0 1`, `b4 5`, `cc0 17`, `d1 3`, `h2 2 32`,
  `hd 1 4`.
- `src/ir` 38/38, `src/backend/x64` 89/89.

Limitations: mask comparisons/select/reduce, shifts, `min`/`max` and
bit-gather extract on wide vectors still fall back; vectors of 12 bytes keep
falling back around calls because their ABI uses SSEUP. Two pre-existing
direct-emitter bugs surfaced while diffing (the oracle agrees with the SSA
backend on both, and the direct emitter is not fixed here): `-h` on
`#simd[16]f16` is a no-op, and 8-byte SIMD float multiplication runs a 16-byte
`movups` chunk on an 8-byte object and corrupts a neighbouring temp.

**Forced-SSA e2e sweep, round 3: no miscompile found.**

The whole e2e suite was run with `ODINC_BACKEND=ssa`
(`ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ./tests/e2e.sh`), which
makes SSA the default backend for every build that does not pass an explicit
`-backend:` flag (the CLI flag still wins; only the two LLVM cases and the
handful of explicit `-backend:ssa` helpers name a backend). Same methodology
as the M8.91 and M8.88 sweeps, on a tree that gained the pair-size bit sets,
f16 and ordered SIMD mask compares, matrix literals/indexing/arithmetic,
foreign by-value aggregates, C-varargs intrinsics, `@(deferred_out)`/
`@(deferred_in_out)`, indirect variadics, vector equality and the `#soa`
fallback ABI fix. Result: **1059 passed, 14 failed** of 1073 cases. The 14
failures are the same non-semantic set as in the previous sweeps:

- 13 incremental / emission-replay / interface-cache / persistent-session
  tests (`incremental_main_edit_reuses_semantic_state`,
  `incremental_emit_replay_matches_full_build`,
  `incremental_const_edit_matches_full_build`,
  `emit_replay_{reuses_unchanged_procs,daemon_refreshes_entry,on_by_default}`,
  `build_iface_{prunes_and_matches,retries_on_replay_miss}` (three rounds
  each) and `session_resume_after_daemon_restart`). They are
  direct-backend-only by design: `driver.odin` gates interface pruning,
  session restore/save, package-emit caching and emission replay on
  `backend == .Direct`, so under a forced SSA default there is no replay or
  session to assert and the tests fail on their own "replay not reported" /
  "seed build failed" checks. Same triage as M8.91 and M8.88.
- `check_bst_under_150ms` - the known load-flaky timing gate: 160 ms during
  the linear sweep and 155 ms during the spill sweep (both with the suite's
  parallel jobs running). Best-of-5 on the idle machine: 155 ms with the
  direct backend and 156 ms with `ODINC_BACKEND=ssa`. `check` never emits
  code, so the backend cannot matter; the machine is simply at the gate.

The features under test are covered by their own e2e cases, all green under
the forced SSA default: `bit_set_pair_sizes(_ssa)`, `bit_set_wide_ssa`,
`wide_bit_set_transmute_complement`, `f16_scalar_ops_ssa`, `f16_procs_ssa`,
`foreign_aggregate_abi_ssa`, `foreign_variadic_{snprintf,printf}_ssa`,
`foreign_variadic_indirect_snprintf_ssa`, `ssa_c_va_arg`,
`variadic_proc_values_ssa`, `deferred_out_multi_args`, `deferred_out_in_out`,
`matrix_const_diagonal`, `matrix_intrinsic_{transpose,hadamard_outer_flatten}`,
`vec128_ssa` and `ssa_append_ptr`.

A second, full sweep with the all-spilled reference allocator
(`ODINC_BACKEND=ssa ODINC_SSA_REGALLOC=spill`) produced the identical result
- 1059 passed, 14 failed, the same 14 - so neither allocator mishandles the
new lowering shapes.

The `tests/e2e.sh` inherited from HEAD did not parse (`ssa_append() {
e2e_run_async _e2e_ssa_append "$@" }` lost the `;` before `}`, so the closing
brace became an argument and the function never closed). It was repaired
locally to run the sweep; the same repair is already on mainline and is not
part of this branch's commits.

Validation: `src/ir` 38/38 (also 38/38 with `ODINC_SSA_REGALLOC=spill`),
`src/backend/x64` 89/89, `src/sema` 42/42.

### M8.92 evidence

**C-varargs intrinsics under SSA: `c_va_start`, `c_va_arg`, `c_va_copy`.**

The frontend materializes an Odin `#c_vararg args: ..any` parameter as an
ordinary `[]any` slice argument, so the callee never sees raw argument
registers and the SSA prologue needs no register-save area. `src/ir/
lower_c_va.odin` fabricates the SysV va_list from the slice exactly like the
direct emitter's `emit_c_va_start`: it mmaps a 176-byte register save area
plus 16 bytes per argument, walks the slice dispatching on each element's
runtime type id (a chain of id comparisons over the type table, floats
promoted to double into the SSE slots, string/slice headers into two GP
slots, aggregates over one eightbyte into the overflow area), and writes
`gp_offset`/`fp_offset` from the checked `or_index` fixed-parameter counts
(no register spill involved: the counts are the va_arg start offsets).
`c_va_arg` mirrors `emit_c_va_arg` (SSE double for float types, GP/pair/
memory classes by eightbyte, advancing the offsets), `c_va_copy` copies the
24-byte list and `c_va_end` is a no-op. The C-varargs intrinsic stub bodies
themselves now lower (they are the empty/trapping stubs the direct emitter
emits); every direct call site is expanded, so the stubs are dead code.

The IR interpreter gained mmap syscall support (a heap arena) so the new
`c_va_arg` INTERP corpus case runs without codegen.

Two direct-emitter bugs surfaced while diffing, both fixed in
`src/backend/x64/module_emit.odin`: `emit_c_va_arg`'s float path jumped to a
`done` label it never bound (the compiler asserted `label.bound` on any
float `c_va_arg`), and `emit_va_float` copied the raw 8 bytes of an f32/f16
argument into the overflow area instead of the promoted double, so the 9th
and later float arguments formatted as garbage (they now match the
oracle, which prints all ten values).

Evidence:

- `src/ir` 38/38 with `ODINC_BIN=<bin>`: the new `c_va_arg` INTERP case
  passes interpreted and differentially, with **zero SSA fallbacks** in all
  three register-allocation configurations. `src/backend/x64` 89/89.
- e2e `ssa_c_va_arg`: `format` (vsnprintf through the fabricated va_list)
  and `sum` (`c_va_arg` of int/f64/string) are asserted SSA-emitted with
  `ODINC_DEBUG_SSA`, then the binary checks `"%d %s %.3f"`, 9 GP and 10 SSE
  arguments (overflow area); it exits 0.
- Oracle agreement: the same formatting programs print identical output
  under the official compiler, the direct backend and the SSA backend -
  `20 42 str 3.142 -7 99 A` (mixed int/string/double/uint/rune), 8 GP
  arguments, 10 f64 and 10 f32 arguments (the last two spill into the
  overflow area; the f32 run is what exposed the direct emitter's raw-copy
  bug).

Limitations (shared with the direct emitter): only `..any` element slices
are modeled, and `c_va_arg` of a 16-byte aggregate reads the GP area while
`c_va_start` places aggregates over one eightbyte in the overflow area, so
big structures through `c_va_arg` are not reliable yet.

### M8.101 evidence

**SSEUP aggregate halves and foreign multi-result calls in the SSA backend.**

Two C ABI gaps remained after the aggregate foreign-call work: an aggregate whose ABI classes put the upper eightbyte in the upper half of the preceding XMM register (SSEUP: a struct holding a 16-byte vector, or a vector straddling the eightbyte boundary) was rejected by `sel_call` (`SSEUP call argument`/`SSEUP call result`), and a foreign procedure with multiple results was rejected by the lowerer (`foreign call to '...'`).

**SSEUP.** The SSA selector now follows the direct emitter's `map_aggregate_words`/`word_high` decisions:

- Two MIR ops express the half-register moves. `Mov_High` merges 8 bytes into the upper half of an XMM register (kept low half): `movhps` from memory, `punpcklqdq` from another XMM register, red-zone staging for a GP word or immediate. `High_Out` captures the upper half (the inverse): `movhps` to memory, `movhlps` to another XMM, red-zone staging to a GP word. Neither touches a register other than its declared operands, so both are legal inside a parallel-move group. The allocator's parallel expansion now carries each member's MIR op through `resolve_moves` (it used to re-emit every resolved move as a plain `Mov`).
- Arguments: the lower eightbyte joins the argument parallel group as before; the SSEUP merge is emitted right after the group (nothing reads that XMM register again before the call), so a group member reading the old register content still sees it. Stack-passed aggregates need no merge: their eightbytes are stored in order.
- Results: the call-result, `return` and entry-parameter paths now assign words with `map_aggregate_words` instead of per-class counters. An SSEUP word is captured with `High_Out` in the result group and stored at its eightbyte, and the prologue stores it with `movhps` into the (word-padded) parameter alloca.
- The early `SSEUP parameter`/`SSEUP result` procedure fallbacks in `ssa_emit` are gone.

**Foreign multi-result calls.** `lower_multi_call` no longer rejects a foreign callee: it allocates the same internal result buffer and emits the call with the new `call_foreign_multi` (`Call` op = 2). `sel_call` realizes the C tuple return like the direct emitter: `foreign_return_layout` classifies the tuple; register eightbytes are captured from RAX/RDX/XMMn (SSEUP through `High_Out`) into a staging image; the hidden RDI pointer is passed when the tuple is MEMORY class; and every result is `rep movsb`-copied from its C tuple offset into its Odin slot. The lowerer also mirrors the direct emitter's deferred behavior: a foreign multi call queues `@(deferred_in)`, but not `@(deferred_out)`/`@(deferred_in_out)`.

Fallbacks: a single >16-byte aggregate return still needs sret, which the SSA selector does not build, so those procedures keep falling back as before. No SSEUP or foreign-multi shape is rejected any more.

**Tests.**

- `tests/e2e.sh`: `foreign_aggregate_abi` gained SSEUP members - `struct { v: #simd[2]f64 }` as argument and result, `struct { a: f32, v: #simd[2]f64 }` and the reversed form as 24-byte stack arguments, and `[2]#simd[2]f64` as a 32-byte stack argument. Its SSA variant still asserts `ssa emit: run_cases`.
- `foreign_multi_return` gained an SSEUP register tuple (`(V16, Empty)`: SSE + SSEUP in XMM0), an SSEUP MEMORY tuple, and now asserts `ssa emit: main` with `ODINC_DEBUG_SSA_VERIFY=1`.
- `abi_vector_packing` (the pure SSEUP C ABI case) gained an SSA variant asserting `ssa emit: main` with the verifier on.
- `src/ir/lower_test.odin` `PAIR_CASES` gained `sseup_aggregate_abi` (SSEUP aggregate arguments/results between SSA procedures) and `foreign_multi_ldiv` (libc `ldiv`, two INTEGER eightbytes in RAX:RDX). Both compare the SSA exits (linear and spill allocators) with the direct emitter.

**Validation.** `src/ir` 38/38, `src/backend/x64` 89/89. Targeted e2e subset (`foreign_multi_return`, `foreign_aggregate_abi`, `f16_c_abi`, `abi_stack_layout`, `abi_vector_packing`, `bit_field_c_abi`): 9/9 ok. The full `tests/e2e.sh` was not run in this environment.

### M8.96 evidence

**`#soa[dynamic] for &v` under the SSA backend: callee-saved registers in the
direct SOA fallback.**

Symptom: the official `tests/issues/test_range_snapshot` package (merged into
one program with `tools/mk_official_test.py`) built with `-backend:ssa`
segfaults right after `test_soa_header_in_elements`, while the direct build runs
to the end (with its known `#soa` failures). gdb/valgrind: an invalid read of
address `0x2` inside SSA-emitted `main`, at a `mov (%rax),%rax` after a call.

Cause: every `#soa` range-loop procedure fails SSA lowering cleanly (`len of
unsupported type`, `append of unsupported type: Soa`) and falls back to the
direct emitter - so the crash was in the fallback path, not in the SSA lowering.
The direct emitter's SOA append scatter (`emit_soa_append` in
`src/backend/x64/module_emit.odin`) uses R12 as the destination index, but R12
is callee-saved on x86-64 and the direct procedure prologue only saves RBP. The
SSA backend legally keeps a long-lived value in R12 across calls (here
`main`'s address of `failed`); the fallback procedure overwrote it with a small
column index, and the next `failed += 1` in `main` dereferenced `0x2`. The pure
direct build never keeps a value in R12 across a call, which is why only the
mixed SSA/direct build crashed.

Fix: `emit_soa_append` stores R12 into a frame temp on entry and restores it
before both returns, so the SOA scatter cannot leak a clobber into its caller.
The SSA lowering still rejects the SOA range loop (correct-or-fall-back); the
fallback is now ABI-safe.

Validation:

- `src/ir/lower_test.odin`: `PAIR_CASES` gained `soa_range_callee_saved` - an
  SSA-emitted `main` loop calling a direct-only procedure that appends to and
  ranges over `#soa[dynamic]` values (plain, spread, and `#soa_split` columns),
  with a global call guard so a reintroduced corruption fails cleanly (exit 99)
  instead of running away. Against the pre-fix compiler it fails with
  `ssa backend exit 99 != direct emitter exit 42` (linear allocator); with the
  fix both allocators return 42.
- The merged official package no longer crashes under `-backend:ssa`; it
  reaches the same known `#soa` failures as the direct build, including the
  pre-existing `test_soa_loops` bounds trap (identical in isolation under both
  backends).
- `src/ir` 38/38, `src/backend/x64` 89/89.

Limitation: the SSA backend still does not lower `#soa` range loops (or `#soa`
append), so these procedures keep falling back to the direct emitter. A
related latent ABI issue was observed but not fixed here: the direct emitter's
wide 128/256-bit division helper uses RBX/R13/R14/R15 without saving them.

### M8.102 evidence

**#soa operations lowered by the SSA backend.**

Symptom: every procedure touching an #soa value fell back to the direct
emitter - `len of unsupported type`, `append of unsupported type: Soa`,
`make of unsupported type: Soa`, `unsupported statement: Soa_Merge`,
`unsupported expression: Soa_Zip`, `unsupported lvalue: Swizzle` - so #soa
range loops, columns, appends and the iteration write-back were always
direct-emitted (M8.96 only made that fallback ABI-safe).

Fix (`src/ir/lower_soa.odin` plus dispatch in `lower.odin`), following the
direct emitter's layout rules:

- `len`/`cap` read the #soa length/capacity words (fixed arrays are
  constant); `x[i]` gathers an element from its columns with a bounds
  check; `x[i] = v` scatters one; `x[i].f` addresses the column element
  directly (a field spanning leaves materializes a temporary, like the
  direct emitter); `x.col` builds a column slice view; `#soa_split` field
  reads build the #soa slice view over the sub-columns.
- `&x[i]` builds the #soa^ `{header, index}` pair, `p^` and `p.f` gather /
  address through it, and a path rooted at a #soa^ field stops the offset
  walk at the pair.
- `Soa_Merge` (the `for &v in soa` write-back) stores each leaf whose
  bytes differ from the iteration snapshot, so it does not clobber direct
  column writes.
- `make` allocates the staggered column block (the reference's
  `_soa_layout`: aligned columns with 4 KiB page staggering), fills the
  column pointers, length, capacity and allocator; `append` stages the
  elements, grows through the header allocator (copying columns and
  freeing the old block), scatters, and bumps the length; `append(..src)`
  stages an #soa source into a private block first (growth frees the
  destination block the source may alias); `delete` frees the block and
  zeroes the header; `reserve` reuses the growth; `soa_zip` builds the
  header over the argument slices; #soa array literals fill the inline
  columns.
- A constant lane index in a chained access (`x[i][j].f`, `p[i][j]`)
  folds into the element offset.

A column's offset is stored after its page-stagger adjustment, and the
retry loop's state lives in a non-promoted alloca: the retry edge carries
the stagger start unchanged, a self-referential phi that the pass
pipeline's SSA construction does not simplify (mem2reg lacks
`tryRemoveTrivialPhi`; the workaround keeps the slots in memory instead of
touching the pass).

Validation:

- `src/ir` 38/38 and `src/backend/x64` 89/89.
- `src/ir/lower_test.odin` gains #soa INTERP_CASES (`soa_fixed_ops`,
  `soa_fixed_cap`) and PAIR_CASES (`soa_dynamic_ops`, `soa_merge_snapshot`,
  `soa_columns_staggered`, `soa_append_spread`, `soa_reserve_zip_literal`,
  `soa_split_field_view`): direct vs both SSA allocators (and the 3-config
  differential for the interpreted cases).
- The 27 #soa e2e cases from `tests/e2e.sh` all exit with their expected
  code under both backends.
- The official `tests/core/runtime` suite (merged by
  `tools/mk_official_test.py`, split in 4 chunks): chunks 1-3 pass every
  test (chunk 1 used to fail `test_soa_columns_staggered`); chunk 4 still
  crashes in `test_copy_soa_blocks`, the same pre-existing crash as before
  this round.
- `tests/issues/test_range_snapshot`: `test_soa_header_in_elements` and
  `test_soa_header_in_split_column` pass under SSA (they fail under the
  direct emitter); the remaining 9 failures are the same list as before
  this round, 2 of them failing under the direct emitter too.

Limitations: the frontend's copy-in/copy-out desugaring re-reads the #soa
header for the merge, so a loop that reassigns the array inside the body
merges into the new columns (the official compiler merges into the
iteration's columns; the direct emitter behaves like this backend). The
`for &v in h` merge through a `^#soa` parameter is correct here but broken
in the direct emitter. `soa_unzip` (multi-result), multi-leaf fields
through a #soa^ pointer, runtime lane indices in chained access, and
`make` in a contextless procedure still fall back with their own reasons.

### M8.109 evidence

**The remaining #soa lowering gaps: `soa_unzip`, multi-leaf fields through
a #soa^ pointer, runtime lane indices and contextless `make`.**

M8.102 closed the main #soa round; four fallbacks were left. All four now
lower.

- `soa_unzip(x)` (multi-result). Each result slot is built from the operand
  header: a `{column storage, length}` slice per element field, and an #soa
  slice view over the sub-columns per `#soa_split` field, exactly the slots
  the direct emitter writes into its result buffer. The operand header is
  resolved once per statement, so a `soa_unzip(make(...))` operand is not
  evaluated twice; the views alias the parent storage. Covered in
  declarations (`a, b :=`), assignments (`a, b =`), and single-value uses
  (`a := soa_unzip(x)` takes the first result, like the direct emitter).
- A field spanning several leaves read through a `#soa^` pointer
  (`p.pos` for a `#soa_split pos`) gathers its leaves into a temporary,
  the same materialization the #soa index path already used.
- Runtime lane indices in chained access: `x[i][j]`, `p[i]`, `p[i][j]`
  and `p^[i][j]` with a non-constant lane now address the column
  dynamically (inline columns by their staggered field stride, stored
  column pointers through their eight-byte slots), then add the element
  index times the leaf size and the deeper index offsets. Deeper levels are
  bounds-checked against their level's array length.
- `make(#soa[...], ...)` in a contextless procedure: without a context the
  column block comes from the mmap allocator (the direct emitter's
  `emit_soa_alloc_block` fallback) and the header keeps a zero allocator.

Along the way, the #soa `make` lowering now emits verifier-clean IR for its
stagger state (the raw alloca is addressed through a bitcast to `^int`,
which also keeps the slots in memory for mem2reg).

Validation:

- `src/ir` 38/38 and `src/backend/x64` 96/96.
- `src/ir/lower_test.odin`: new INTERP case `soa_contextless_make`, and
  PAIR cases `soa_ptr_multi_leaf`, `soa_unzip_multi`, `soa_runtime_lane_chain`
  and `soa_runtime_lane_dynamic`. The PAIR differential now runs all three
  SSA configurations (linear with and without the IR passes, plus the
  all-spilled reference), and `PAIR_MUST_LOWER` asserts zero fallbacks for
  the new cases that do not pull in runtime code (the dynamic-column lane
  case allocates, so it is differential-only).
- The 27 `build_and_run` #soa e2e cases from `tests/e2e.sh` all exit with
  their expected code under both backends (54 runs).
- The direct emitter's `#soa^` field path gathered multi-leaf fields into a
  temporary as well (it used to address the pointer pair itself as the
  element), so the two backends agree on the new differential cases.

Limitations: a `make` with an explicit allocator argument in a contextless
procedure still falls back (the allocator ABI is resolved through the
context in this IR). Whole-field *stores* through a multi-leaf field
(`s[i].pos = v`, `p.pos = v`) still go through a gather temporary in both
backends, so the write is lost (the official compiler scatters; the direct
emitter behaves like this backend). Runtime lane indices over a staggered
or heterogeneous column layout fall back with a reason instead of
computing a wrong address. `return soa_unzip(x)` is rejected by the
frontend before lowering (the official compiler accepts it).

### M8.110 evidence

**Oracle-identical hash values from the per-type hasher helpers.**

`intrinsics.type_hasher_proc(T)` exposes the same helper the map machinery
uses, so its values are user-visible: they must match the reference
compiler, not merely stay self-consistent. A differential program (109
values x 5 seeds, kept as the `type_hasher_oracle_values` e2e case) printed
the hashes for every key shape and was compiled with both compilers,
measuring first.

Divergence set before the port (measured on the direct backend; the SSA
backend shares these helpers and diverged on the same shapes, plus a
padding-dependent difference for unions that the tag switch removes):

- f16 and f32 hashed their native 2/4 bytes instead of widening to f64,
  which also moved every aggregate containing one (SIMD lanes, matrix
  elements, struct fields, complex/quaternion components).
- cstring used the legacy FNV-1a byte loop instead of default_hasher_fixed
  over cstring_len bytes.
- unions hashed their raw bytes (tag, payload and padding) instead of
  dispatching on the tag; a nil union hashed the zeroed bytes instead of
  returning the seed.
- structs whose fields are all simple-compare hashed field by field
  (padding skipped) instead of the raw bytes (padding included).
- SIMD vectors of simple elements hashed per element instead of raw.
- matrices of non-simple elements hashed raw instead of per element.
- complex and quaternion values hashed raw instead of component by
  component through default_hasher_f64.

Already matching: integers, bool, enums, bit sets, strings,
string16/cstring16, f64 (including -0.0 and NaN), arrays of simple
elements and distinct types. `typeid` and pointer *values* are excluded
from the battery: the typeid numbering is compiler-internal and a live
address differs per process, so only the hasher input would differ, not the
rule.

Ported rules (`ensure_type_hasher` now mirrors lb_hasher_proc_for_type):

- `type_simple_compare` mirrors is_type_simple_compare (arrays, SIMD
  vectors, matrices and structs recurse; pointers, procs, bit sets and
  integers are raw; a single-variant union of simple variants is raw).
- Simple-compare types hash their raw bytes with default_hasher_fixed. A
  single pointer-like union variant hashes only the variant prefix: the
  reference stores no tag there, while odinc keeps one.
- Structs hash each field at its offset, zero-sized fields included.
- Unions load the tag and switch to the active variant's hasher at the
  union base; nil (or an unknown tag) leaves the seed untouched.
- Arrays, SIMD vectors and matrices hash each element through its element
  hasher.
- cstrings scan to the NUL and hash exactly those bytes (cstring16 keeps
  its u16 scan and doubles the length).
- Floats widen f16 -> f32 -> f64 or f32 -> f64, signed zeros hash as +0 and
  NaN by (widened) bit pattern. The component hashers are the canonical
  f16/f32/f64 type hashers, so they share the existing `hasher_offsets`
  cache.
- Complex and quaternion values hash each component with the widened
  component hasher, in order.

Validation:

- The 545-line differential output is byte-identical to the official
  compiler's under both the direct and the SSA backend, and stable across
  runs.
- `src/ir` 39/39 and `src/backend/x64` 96/96.
- Map smoke test (f32, struct and union keys) built twice through the emit
  cache: the fresh and the replayed build agree.

Limitations: the `#simple` struct attribute is not modelled in the type
table, so a `#simple` struct with a non-simple field hashes field by field
instead of raw. `#soa` struct keys keep the raw-byte fallback. The cstring
equality helper is unchanged; only hashing moved to default_hasher_fixed.

### M8.97 evidence

**Matrices and quaternion construction in the SSA backend.**

`lower_literal` now accepts `.Matrix`: a memory aggregate of `rows*cols`
scalar elements, stored column-major unless the type is `#row_major`. The
checker already emits matrix literal arguments in storage-slot order, so the
existing array-literal path (zeroed alloca, per-element store, address as the
value) applies unchanged. On top of that:

- `lower_matrix_index_addr` lowers `m[i]` (a column, or a row for
  `#row_major`) and `m[i, j]`, with the direct emitter's bounds checks,
  including indexing through `^matrix` pointers.
- `lower_matrix_binary` unrolls matrix+matrix (element-wise), matrix*matrix,
  matrix*vector, vector*matrix and matrix*scalar for integer and f32/f64
  elements. Matrix compound assignment (`m *= 2`) computes the binary result
  and copies it back over the target; `-m` negates element-wise.
- The `transpose`, `hadamard_product` and `outer_product` intrinsics
  (`.Matrix_Transpose`, `.Matrix_Hadamard`, `.Matrix_Outer` checked node
  kinds) unroll over the static dimensions, honouring majorness.
- `Complex_Construct` also builds quaternions (memory objects stored
  `[i, j, k, real]`, the direct emitter's layout), so `1 + 2i + 3j + 4k` no
  longer falls back for quaternion128/256/64.

Unmodeled shapes fall back with a precise reason rather than emitting a
scalar instruction on an address: f16 or complex elements (`matrix operation
on f16 elements`, `matrix operation on unsupported element type ...`),
unsupported operators (`unsupported matrix binary operator: ...`), and unary
`!`/`~` on aggregates.

Verified against the official compiler on probe programs covering literal
layout (raw storage via `transmute`), `m*m`, `m*v`, `v*m`, `m+m`, `m-m`,
`m*scalar`, `scalar+m`, `m[i, j]`, `m[i]`, pointer indexing, `#row_major`
matrices, transpose/hadamard/outer product, compound assignment, negation and
quaternion construction: identical output on every line. Tests: the new
`matrix_arith_lit` INTERP_CASES entry (differential - direct emitter vs the 3
SSA configurations, zero fallbacks; the official compiler is the oracle for
the checked values). Validation: `src/ir` 38/38, `src/backend/x64` 89/89.

**By-value aggregates across the C ABI: foreign calls with struct arguments
and struct results now select in the SSA backend.**

`sel_call` used to reject any foreign argument or result whose
`ir.value_class` was `.Pair_Int`, `.Pair_Float` or `.Mem`
("foreign call argument/result of unsupported type"), so every procedure
calling a C function that takes or returns a struct by value stayed on the
direct emitter (raylib, sdl2, glfw and `core:c/libc`'s `div`/`ldiv`/`lldiv`
all have such calls).

**What changed.**

- The rejection is gone. The layout was already the shared
  `classify_arguments` (the same procedure the direct emitter calls, and
  `is_foreign` does not change its decisions), so the ABI decisions match by
  construction: integer/SSE eightbytes per aggregate word, whole-aggregate
  stack spill when a bank is exhausted, natural stack alignment, the hidden
  result pointer in RDI for returns larger than 16 bytes and `SSE + SSEUP` in
  one XMM for 16-byte SIMD.
- Aggregate arguments reuse the existing `.Mem` staging: each ABI eightbyte
  is loaded from the value's address into a temp before the parallel
  argument moves (so an argument's destination register cannot clobber
  another argument's source address), then moved into its GP/XMM register or
  stored to its outgoing stack slot; a stack aggregate over 256 bytes is one
  `rep movsb` into the outgoing area. `Pair_Int`/`Pair_Float` arguments
  (`i128`, `string`, `slice`, `any`, `complex128`) go through the same
  per-word moves.
- Aggregate results: a small aggregate arrives in rax:rdx/xmm0:xmm1 and is
  reassembled into a temp object whose address is the result value. The
  padding eightbyte of a `NO_CLASS` word is now stored as zero, like the
  direct emitter does (an aligned 16-byte struct returning one field used to
  leave 8 garbage bytes reachable through a transmute), and the temp object
  is at least one eightbyte even for a zero-sized aggregate. A >16-byte
  return goes through the hidden buffer (`call_multi` from `lower_call`'s
  sret path; the C ABI and the Odin multi-out ABI both pass it first).
- A by-value aggregate in a C variadic tail keeps its by-value type: the
  lowered argument is an address (`^T`), so `lower_call` retags it with the
  aggregate type through a `Copy` (`retag_aggregate`). The verifier's `Copy`
  rule now uses `mem_type_match` (the same address-as-aggregate convention as
  phi arms and returns), and `copy_prop` no longer unifies a `Copy` whose
  operand and result types differ - it used to rewrite the argument back to
  the `^T` value and the classifier saw a pointer (a `P2` struct went to one
  integer register instead of two).

**Tests.**

- `tests/e2e.sh`: new `foreign_aggregate_abi` case. A C object provides
  struct arguments and results in the integer bank (`P2`), SSE bank (`D2`),
  mixed (`UD`), one-word (`U3`, `Pad`), stack-spilled by register exhaustion,
  >16-byte stack arguments, hidden-pointer returns (`U24`, `U48`, a 512-byte
  `Big` through `rep movsb`), 16-byte SIMD (`v4f`), a NO_CLASS padding
  eightbyte checked by transmute, and two C variadic functions reading a
  struct from `...`. The direct build must exit 0; the SSA build
  (`-backend:ssa`, `ODINC_DEBUG_SSA=1`) must exit 0 *and* its log must
  contain `ssa emit: run_cases`, so the case cannot silently pass by falling
  back.
- `src/ir/lower_test.odin` `PAIR_CASES` gained `foreign_struct_return`
  (`libc.div`/`ldiv`/`lldiv`, 1- and 2-word struct returns from C) and
  `foreign_variadic_struct` (a one-double struct through `snprintf`'s C
  variadic tail). Both build and run under the direct emitter and SSA with
  the linear-scan and spill allocators, comparing exits.
- The existing `f16_c_abi_ssa` case now really exercises aggregate foreign
  calls: its `Pair16`/`Trio`/`quaternion64` parameters and results used to be
  direct-emitter work under an SSA build.

**Validation.** `src/ir` 38/38, `src/backend/x64` 89/89. Full `tests/e2e.sh`:
1072 passed, 1 failed - only `check_bst_under_150ms`, the load-flaky timing
gate (`check` never emits code, so the backend cannot affect it).

**Limitations (clean fallbacks, never wrong code).** An aggregate with a
vector member (`SSEUP` beyond a whole 16-byte SIMD value) still fails with
`SSEUP call argument`/`SSEUP call result`. Foreign multi-result calls (the C
tuple return layout differs from the Odin result-buffer slots) are still
rejected by the lowerer and stay on the direct emitter.

### M8.106 evidence

**mem2reg now eliminates trivial phis, so a slot read across a retry edge
cannot stay self-referential.**

**The bug.** `m2r_fill_phi` appended each predecessor's reaching value,
including the phi itself when a back edge carries the variable unchanged
(`%p = phi(X, %p)`). Nothing removed that shape, so the phi stayed in the IR
and the allocator had to order a value that depends on itself. It went
unnoticed until the `#soa` lowering hit it: a loop-invariant slot read in a
loop header, on a retry edge that does not write the slot, produces exactly
`%p = phi(X, %p)`.

**The fix** (`m2r_try_remove_trivial_phi`, Braun et al. section 3). A phi
whose incoming values - resolved through the existing replacement map - are
only itself and one other value X is equivalent to X: `repl[phi] = X`, and
the final operand rewrite forwards every use to X. A per-phi users list
(`phi_users`, filled as phi operands are appended) drives the recursion:
removing a phi can make a phi that used it trivial, so each user is retried;
an already-replaced phi returns its resolved value, which terminates use
cycles. A phi whose incoming values are all itself (an unreachable merge)
is left alone - there is no better representative.

**Regression test.** `test_mem2reg_removes_trivial_retry_phi` builds the
minimal shape by hand (preheader store, loop header load, retry edge with no
store) and asserts no phi has itself as an operand and that the returned
value is the invariant constant. Before the fix it fails with
`phi %2 still has itself as an operand`; after it, it passes.

**The `#soa` workaround was re-verified and stays.** With the loop-state
slots restored to plain promotable allocas, the loop-invariant *start* phi is
now folded (`%26 = phi [@entry: %23, @b4: %23, @b6: %23]`, later removed by
`copy_prop`), but the running-offset phi remains genuinely non-trivial:
`%24 = phi [@entry: %23, @b4: %24, @b6: %33]` has two distinct non-self
incoming values, so Braun's rule does not fold it. Promoting the running
offset still miscompiles `soa_columns_staggered` under the SSA backend with
both allocators (exit 1 instead of 42). Probing further: a restructured retry
loop that re-reads the offset at a retry header removes the self-reference
entirely (`%24 = phi [@entry: %23, @b7: %34]`) and still miscompiles with
mem2reg as the only pass, so a separate backend bug in selecting/allocating
the promoted loop state remains - not something trivial-phi elimination can
fix. Skipping the `%v = %v` edge move at selection does not help either.
`soa_col_offsets` therefore keeps its loop state in one non-promoted alloca
(the comment there records why); its `offs_buf` stays memory for the same
indexed-access reason.

**Validation.** `src/ir` 39/39 and `src/backend/x64` 96/96; `src/ir` again
with `ODINC_DEBUG_SSA_VERIFY=1` (machine-level allocation verification, 39/39).
The `#soa` stagger case also runs under linear+passes, linear without passes
and the all-spilled reference: 42 in all three.

**Limitation.** This is Braun's local rule, so mutually recursive trivial phis
(`%a = phi(%b, X)`, `%b = phi(%a, X)`) are not collapsed; neither is a
self-reference with two or more distinct other incoming values (the
running-offset shape above). Both are valid SSA that consumers must handle;
the backend's trouble with the latter is a separate, open issue.

### M8.103 evidence

**Frame sizing: SSA frames were already smaller than direct ones, and the
frame is now ~31% smaller still.**

**Measurement.** `ODINC_DEBUG_FRAME` now also prints on the SSA path:
`frame: NAME total=N vregs=N spilled=N slots=N allocas=N outgoing=N`
(the composition is recorded in `M_Alloc.frame_slots`/`frame_allocas`).
On the full SSA self build at HEAD (4272 of 4555 procedures SSA-emitted):
SSA frame sum 3.60 MB, of which alloca objects are 59.4%, spill slots
31.3% and the outgoing call area 3.9%. The largest SSA frame is 185,056 B
(`check_impl`), then `check_expr_impl` 175,360 and `const_eval_expr`
88,032. Compared with the direct emitter on the same source, SSA frames
are already about half as large (median ratio 0.50), and the SSA-built
compiler runs a full SSA self build at the default 8 MB stack: the
`ulimit -s 262144` note from the M8.63 era was stale. Measured floors for
`check cmd/odinc/main.odin`: direct build 10.4 MB, SSA build 5.3 MB.

**Spill-slot reuse** (`ra_color_slots`). A slot is storage: two spilled
segments that can never be live at the same point may share it. Each
segment's span is its own range widened to whole blocks and to the
value's full loop-extended interval - the same interference range
register assignment already trusts - and requests are colored greedily
by span start (per size class, earliest-ending expired slot first).
Segments of one value never share a slot. The provenance verifier now
treats a slot word's owners as a list: a second owner is an error only
when its segment overlaps an existing one, and a read is an error only
when an owner overlaps the reader.

**Alloca object sharing** (`ra_layout_allocas`). Alloca objects were one
frame area each, and they are the biggest frame component. Address
classes follow Mov/Lea edges outward from each Alloca dst, so a class is
exactly the pointers derived from one object. A class is confined when
every use is a memory access through it (`Load`/`Store` address,
`Rep_Copy`/`Rep_Zero` operand), a copy/Lea inside the class, or the
Alloca definition; the ABI prologue's aggregate-parameter objects, the
hidden result pointer and the context are never reused. A class's span
is every position where a member is used, extended to every block where
a member is live, and objects with disjoint spans share a slot (a shared
slot's size and alignment are the maxima of its occupants).

Two span bugs were found the hard way - the SSA-built compiler segfaulted
on real inputs while the alloca pool was shared, and the forced-SSA e2e
suite was clean (except the known non-semantic failures) once fixed:
1. a use-only span misses a value live across a back edge with no use
   inside the loop (its next use is after the loop), so the span now
   includes live blocks;
2. the live-block scan attributed every set bit after the first in a
   64-bit word to the wrong vreg (the bit index was relative to the
   shifted word), under-extending exactly the spans it was meant to
   protect.
Both have unit regressions (`test_alloca_span_includes_loop_carried_liveness`,
`test_alloca_objects_share_disjoint_slots`).

**Results** (same source, full SSA self build, common procedures):

| metric | before | after |
|---|---|---|
| SSA frame sum (3940 common procs) | 3,367,008 B | 2,319,712 B (-31.1%) |
| max SSA frame | 185,056 B | 93,232 B |
| `check_expr_impl` | 175,360 B | 69,216 B (-61%) |
| `check_impl` | 185,056 B | 93,232 B (-50%) |
| spill-slot bytes, all SSA procs | 1,127,104 B | 486,208 B (-57%) |
| alloca bytes, all SSA procs | 2,137,337 B | 1,761,393 B (-18%) |
| stack floor, `check cmd/odinc/main.odin` | 5,286-5,348 KB | 2,248-2,310 KB |
| stack floor, `check tests/src/bst.odin` | 1,256-1,318 KB | 884-946 KB |

The self build still peaks at 11.3 GB RSS in 4:35 (unchanged within noise:
allocation time and memory are not the bottleneck); the stack is what
shrank.

**Validation.** `src/ir` 38/38 (every case built with linear+passes,
linear without passes and the all-spilled reference, exits compared) and
`src/backend/x64` 96/96; `src/ir` again with `ODINC_DEBUG_SSA_VERIFY=1`
(true-liveness machine verification) and with the SSA-built compiler as
`ODINC_BIN`. The verifier's live-set scan now iterates the set bits of
each word instead of every vreg, which is what makes verification of a
55k-vreg procedure practical. Full `tests/e2e.sh` with
`ODINC_BACKEND=ssa` and the SSA-built compiler as `ODIN_BIN`: 1059
passed, 14 failed - only the incremental/daemon/cache tests (bypassed
under forced SSA) and the load-flaky bst timing gate. Finally the
SSA-built compiler reproduces itself byte-identically (`g2 == g1`) while
running under `ulimit -s 4096`.

**Limitation.** Alloca sharing keeps the .Spill reference allocator's
per-site layout (only linear scan colors alloca objects); the reference
is for allocator differentials, not frame size.

### M8.104 evidence

**Forced-SSA e2e sweep, round 4: one miscompile found and fixed (multi-lane
swizzle assignment targets).**

The whole e2e suite was run with `ODINC_BACKEND=ssa`
(`ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ./tests/e2e.sh`), which
makes SSA the default backend for every build that does not pass an explicit
`-backend:` flag (the CLI flag still wins; only the two LLVM cases and the
handful of explicit `-backend:ssa` helpers name a backend). Same methodology
as the M8.100, M8.91 and M8.88 sweeps, on a tree that gained `#soa` lowering,
aggregate hashing, SSEUP/foreign multi-result calls, wide SIMD values and
spill-slot/alloca frame reuse. Result after the fix: **1062 passed, 14
failed** of 1076 cases; the same run with the all-spilled reference allocator
(`ODINC_BACKEND=ssa ODINC_SSA_REGALLOC=spill`) produced the identical result
- 1062 passed, 14 failed, the same 14. The 14 remaining failures are not
backend-semantics failures:

- 13 incremental / emission-replay / interface-cache / persistent-session
  tests (`incremental_main_edit_reuses_semantic_state`,
  `incremental_emit_replay_matches_full_build`,
  `incremental_const_edit_matches_full_build`,
  `emit_replay_{reuses_unchanged_procs,daemon_refreshes_entry,on_by_default}`,
  `build_iface_{prunes_and_matches,retries_on_replay_miss}` (three rounds
  each) and `session_resume_after_daemon_restart`). They are
  direct-backend-only by design: `driver.odin` gates interface pruning,
  session restore/save, package-emit caching and emission replay on
  `backend == .Direct`, so under a forced SSA default there is no replay or
  session to assert and the tests fail on their own "replay not reported" /
  "seed build failed" checks. Same triage as M8.100.
- `check_bst_under_150ms` - the known load-flaky timing gate: 151 ms during
  the linear sweep and 164 ms during the spill sweep, on a machine shared
  with other build jobs (best-of-5 at the time of writing was 180 ms with a
  load average of ~2 from other workstreams). `check` never emits code, so
  the backend cannot matter.

The one real failure was multi-lane swizzle assignment: `v := [4]f32{1, 2, 3, 4};
v.xy = v.zw` left `v` unchanged under SSA (the direct emitter gives
`{3, 4, 3, 4}`), and the two e2e cases covering it failed
(`swizzle_multi_assign_swap`: exit 1 instead of 42;
`const_slices_128bit_using_allocator_and_swizzle`: stdout mismatch on
`a.xy = {7, 6}`). `lower_addr` on a multi-lane swizzle goes through
`lower_swizzle_addr`/`swizzle_from_base`, which materializes a temporary copy
of the selected lanes - correct for an rvalue, but a store through it was
silently dropped. The direct emitter's Assign path addresses the base
storage once, evaluates the value and scatters each lane into its selected
slot; the lowering now does the same (`lower_swizzle_target`/
`lower_swizzle_store`) for `Assign` and `Multi_Assign`, with the same
chained-swizzle flattening (`c.zyx.xy` -> base `c`, lanes {2, 1}) and for
every lane class (byte array, float array, small `Int`, 16-byte `Vec128` and
wide memory SIMD). `#soa`-rooted swizzles keep their column addressing, and
the scalar-pair assignment paths (allocation/atomic/overflow results) reject
a multi-lane target instead of treating the base as one whole value.

Regression: the `swizzle_lane_store` e2e case (every lane class, a chained
swizzle and a pointer base). Unit suites: `src/ir` 38, `src/backend/x64` 96
and `src/sema` 42 tests, all passing.

### M8.95 evidence

**By-value aggregates across the C ABI: foreign calls with struct arguments
and struct results now select in the SSA backend.**

`sel_call` used to reject any foreign argument or result whose
`ir.value_class` was `.Pair_Int`, `.Pair_Float` or `.Mem`
("foreign call argument/result of unsupported type"), so every procedure
calling a C function that takes or returns a struct by value stayed on the
direct emitter (raylib, sdl2, glfw and `core:c/libc`'s `div`/`ldiv`/`lldiv`
all have such calls).

**What changed.**

- The rejection is gone. The layout was already the shared
  `classify_arguments` (the same procedure the direct emitter calls, and
  `is_foreign` does not change its decisions), so the ABI decisions match by
  construction: integer/SSE eightbytes per aggregate word, whole-aggregate
  stack spill when a bank is exhausted, natural stack alignment, the hidden
  result pointer in RDI for returns larger than 16 bytes and `SSE + SSEUP` in
  one XMM for 16-byte SIMD.
- Aggregate arguments reuse the existing `.Mem` staging: each ABI eightbyte
  is loaded from the value's address into a temp before the parallel
  argument moves (so an argument's destination register cannot clobber
  another argument's source address), then moved into its GP/XMM register or
  stored to its outgoing stack slot; a stack aggregate over 256 bytes is one
  `rep movsb` into the outgoing area. `Pair_Int`/`Pair_Float` arguments
  (`i128`, `string`, `slice`, `any`, `complex128`) go through the same
  per-word moves.
- Aggregate results: a small aggregate arrives in rax:rdx/xmm0:xmm1 and is
  reassembled into a temp object whose address is the result value. The
  padding eightbyte of a `NO_CLASS` word is now stored as zero, like the
  direct emitter does (an aligned 16-byte struct returning one field used to
  leave 8 garbage bytes reachable through a transmute), and the temp object
  is at least one eightbyte even for a zero-sized aggregate. A >16-byte
  return goes through the hidden buffer (`call_multi` from `lower_call`'s
  sret path; the C ABI and the Odin multi-out ABI both pass it first).
- A by-value aggregate in a C variadic tail keeps its by-value type: the
  lowered argument is an address (`^T`), so `lower_call` retags it with the
  aggregate type through a `Copy` (`retag_aggregate`). The verifier's `Copy`
  rule now uses `mem_type_match` (the same address-as-aggregate convention as
  phi arms and returns), and `copy_prop` no longer unifies a `Copy` whose
  operand and result types differ - it used to rewrite the argument back to
  the `^T` value and the classifier saw a pointer (a `P2` struct went to one
  integer register instead of two).

**Tests.**

- `tests/e2e.sh`: new `foreign_aggregate_abi` case. A C object provides
  struct arguments and results in the integer bank (`P2`), SSE bank (`D2`),
  mixed (`UD`), one-word (`U3`, `Pad`), stack-spilled by register exhaustion,
  >16-byte stack arguments, hidden-pointer returns (`U24`, `U48`, a 512-byte
  `Big` through `rep movsb`), 16-byte SIMD (`v4f`), a NO_CLASS padding
  eightbyte checked by transmute, and two C variadic functions reading a
  struct from `...`. The direct build must exit 0; the SSA build
  (`-backend:ssa`, `ODINC_DEBUG_SSA=1`) must exit 0 *and* its log must
  contain `ssa emit: run_cases`, so the case cannot silently pass by falling
  back.
- `src/ir/lower_test.odin` `PAIR_CASES` gained `foreign_struct_return`
  (`libc.div`/`ldiv`/`lldiv`, 1- and 2-word struct returns from C) and
  `foreign_variadic_struct` (a one-double struct through `snprintf`'s C
  variadic tail). Both build and run under the direct emitter and SSA with
  the linear-scan and spill allocators, comparing exits.
- The existing `f16_c_abi_ssa` case now really exercises aggregate foreign
  calls: its `Pair16`/`Trio`/`quaternion64` parameters and results used to be
  direct-emitter work under an SSA build.

**Validation.** `src/ir` 38/38, `src/backend/x64` 89/89. Full `tests/e2e.sh`:
1072 passed, 1 failed - only `check_bst_under_150ms`, the load-flaky timing
gate (`check` never emits code, so the backend cannot affect it).

**Limitations (clean fallbacks, never wrong code).** An aggregate with a
vector member (`SSEUP` beyond a whole 16-byte SIMD value) still fails with
`SSEUP call argument`/`SSEUP call result`. Foreign multi-result calls (the C
tuple return layout differs from the Odin result-buffer slots) are still
rejected by the lowerer and stay on the direct emitter.

### M8.91 evidence

**Forced-SSA e2e sweep after the M8.85-M8.90 rounds: no miscompile found.**

The whole e2e suite was run with `ODINC_BACKEND=ssa`
(`ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ./tests/e2e.sh`), which
makes SSA the default backend for every build that does not pass an explicit
`-backend:` flag (the CLI flag still wins; only the two LLVM cases and the
handful of explicit `-backend:ssa` helpers name a backend). This is the same
methodology as the M8.88 sweep, now on a tree that gained vector/matrix/
quaternion/SIMD equality, `@(deferred_out)`/`@(deferred_in_out)`, indirect
variadic calls, 9..15-byte bit sets and the narrow bit-set complement fix.
Result: **1056 passed, 14 failed** of 1070 cases (5 more cases than the
M8.88 sweep, all passing). The 14 failures are the same non-semantic set as
before:

- 13 incremental / emission-replay / interface-cache / persistent-session
  tests (`incremental_main_edit_reuses_semantic_state`,
  `incremental_emit_replay_matches_full_build`,
  `incremental_const_edit_matches_full_build`,
  `emit_replay_{reuses_unchanged_procs,daemon_refreshes_entry,on_by_default}`,
  `build_iface_{prunes_and_matches,retries_on_replay_miss}` (three rounds
  each) and `session_resume_after_daemon_restart`). They are
  direct-backend-only by design: `driver.odin` gates interface pruning,
  session restore/save, package-emit caching and emission replay on
  `backend == .Direct`, so under a forced SSA default there is no replay or
  session to assert and the tests fail on their own "replay not reported" /
  "seed build failed" checks. Same triage as M8.88 and M8.63.
- `check_bst_under_150ms` - the timing gate: 152 ms during the concurrent
  e2e run and 150-160 ms best-of-5 on this machine at the moment, with the
  direct backend and with `ODINC_BACKEND=ssa` alike. `check` never emits
  code, so the backend cannot matter; the machine is simply at the gate.

The features under test are covered by their own e2e cases, all green under
the forced SSA default: `bit_set_pair_sizes(_ssa)`, `bit_set_wide_ssa`,
`wide_bit_set_transmute_complement`, `foreign_variadic_indirect_snprintf(_ssa)`,
`variadic_proc_values_ssa`, `deferred_out_multi_args` and
`deferred_out_in_out`.

A second sweep with the all-spilled reference allocator
(`ODINC_BACKEND=ssa ODINC_SSA_REGALLOC=spill`) produced the identical result
- 1056 passed, 14 failed, the same 14 - so neither allocator mishandles the
new lowering shapes.

Validation: `src/ir` 38/38, `src/backend/x64` 89/89, `src/sema` 42/42.

### M8.86 evidence

**Indirect variadic calls.**

- A call through a procedure value whose procedure type is variadic no
  longer falls back. The lowerer and the selector derive the signature from
  the callee's procedure type (`types.proc_data` of the pointer's element
  type), like every other indirect call.
- Two shapes are distinguished by `variadic_index`:
  - `variadic_index >= 0` (an Odin `..T` procedure type, also a `#c_vararg`
    type expression): the checker already packed the tail into one slice
    argument at `variadic_index`, so the call has exactly `len(params)`
    arguments and the slice is an ordinary pair argument
    (`Variadic_Pack`/`Spread` lower to `{data, len}`).
  - `variadic_index < 0` (a foreign procedure value: sema keeps a foreign
    `..T` flat and excludes it from the parameters): the tail is flat after
    the fixed parameters, so `arg_count >= param_count` is accepted, the
    fixed parameters are classified by their declared types and the tail by
    the lowered value types, the C default argument promotions apply (`f32`
    -> `f64`, in the lowerer), and AL holds the SSE-register count before
    the call. AL is emitted after the callee address is moved to R11: the
    callee value may live in RAX, which the AL write clobbers.
- The direct emitter had the same hole for the AL rule: it only set AL for a
  direct foreign callee, so an indirect C variadic call with a float
  argument formatted garbage (the callee skips saving XMM registers when AL
  is zero). `emit_call` now sets AL for a flat variadic procedure value too.
- Multi-return calls through a packed variadic procedure type lower through
  the hidden result buffer (`lower_multi_call`); the `or_*` guard only
  rejects the flat foreign shape.

**Tests.**

- `src/ir/lower_test.odin`: `INTERP_CASES` gained `indirect_variadic` - an
  Odin `..int` procedure value called with arguments, empty and spread
  (executed and interpreted), plus a foreign `snprintf` call through a `$F`
  procedure value in a not-taken branch (compiled and SSA-emitted, zero
  fallbacks, not executed: the interpreter cannot run C calls).
  `PAIR_CASES` gained `foreign_variadic_indirect` - `snprintf` through a
  `$F` procedure value with mixed integer/string/float arguments and a
  nine-int line (stack arguments), executed and compared between the direct
  emitter and both SSA allocators.
- `tests/e2e.sh`: `foreign_variadic_indirect_snprintf` (direct) and
  `foreign_variadic_indirect_snprintf_ssa`; `variadic_proc_values_ssa` adds
  the SSA twin of the packed-tail case with arguments, empty, spread and a
  call from another procedure.

**Validation.** `src/ir` 38/38, `src/backend/x64` 89/89; each new case
agrees with the direct emitter under the three SSA configurations (linear
with and without passes, all-spilled) with zero fallbacks. Full
`tests/run.sh` is left to the merge.

### M8.87 evidence

**9..15-byte bit sets completed as two-word pair values (direct emitter and
shared ABI).**

A 9..15-byte bit set was a half-supported shape: `emit_load_bitset_from_mem` /
`emit_store_bitset_to_mem` kept only the low word (silently dropping the tail),
compound assignment saved only one limb of the old value, and
`classify_arguments` passed it in a single register. It is now a proper
RAX:RDX pair everywhere the 16-byte set already was one:

- the value load/store reads and writes the exact tail bytes, zero-extended
  into RDX (`emit_load_bitset_tail` / `emit_store_bitset_tail`), so pair
  operations (eq, subset, named masks) see a clean high word;
- the shared classifier gives it two integer words, the prologue stores
  both, call staging snapshots both, and a pair return goes through RAX:RDX;
- bit-set compound assignment combines both limbs (it used to keep the old
  low word but the right operand's tail);
- literals, complements, unaligned stores, deep equality and the 128-bit
  binary dispatch treat it as a pair (`bitset_is_pair`), and the pair binary
  path zeroes its operand slots first.

The SSA IR lowering still rejects the set operations of these sizes
(membership, set literal), so such procedures keep falling back cleanly to
the direct emitter; the fix is in the direct emitter and the shared ABI that
both backends call through.

New e2e cases `bit_set_pair_sizes` and `bit_set_pair_sizes_ssa`. Sizes 9..16
were diffed against the official compiler for by-value arguments, returns,
literals, membership, `card`, equality, ordering, set algebra, compound
assignment, transmute, struct nesting, multi-returns, arrays, slices and
`any` - identical output. `src/ir` 38/38, `src/backend/x64` 89/89.

### M8.88 evidence

**Forced-SSA e2e sweep: one miscompile found and fixed (narrow bit-set
complement).**

The whole e2e suite was run with `ODINC_BACKEND=ssa`
(`ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ./tests/e2e.sh`), which
makes SSA the default backend for every build that does not pass an explicit
`-backend:` flag (the CLI flag still wins; only the two LLVM cases and the
handful of explicit `-backend:ssa` helpers name a backend). Result after the
fix: **1051 passed, 14 failed** of 1065 cases. The 14 remaining failures are
not backend-semantics failures:

- 13 incremental / emission-replay / interface-cache / persistent-session
  tests (`incremental_main_edit_reuses_semantic_state`,
  `incremental_emit_replay_matches_full_build`,
  `incremental_const_edit_matches_full_build`,
  `emit_replay_{reuses_unchanged_procs,daemon_refreshes_entry,on_by_default}`,
  `build_iface_{prunes_and_matches,retries_on_replay_miss}` (three rounds
  each) and `session_resume_after_daemon_restart`). Those features are
  direct-backend-only by design - `driver.odin` gates interface pruning,
  session restore/save, package-emit caching and emission replay on
  `backend == .Direct` - so under a forced SSA default there is no replay or
  session to assert and the tests fail on their own "replay not reported" /
  "seed build failed" checks. The same 13 were triaged the same way in the
  M8.63 evidence.
- `check_bst_under_150ms` - the known load-flaky timing gate: 157-165 ms
  while the e2e jobs run concurrently, 53-54 ms on an idle machine
  (best-of-5). `check` never emits code, so the backend cannot matter.

The one real failure was `wide_bit_set_transmute_complement` (exit 5 instead
of 0). Minimized: `Gap_E :: enum u8 { A = 0, C = 2 }`, `Gap :: bit_set[Gap_E;
u8]`, `g: Gap = {}`, `~g` gave `0xFF` where the direct emitter and the
oracle give `0b101`. `lower_unary` masked the complement only for
memory-class (wider than 16-byte) sets; a one- or two-word set fell through
to a plain bitwise `Not` of the backing words, which leaves bits set that no
element can address. The direct emitter (`module_emit.odin`, `.Complement`)
masks every lane with `bitset_named_mask_lane`. `lower_bitset_narrow_not`
does the same in IR: extract the word(s), complement, AND with the lane mask,
rebuild the value - so `~{}` is the named mask for sparse enums, integer
element ranges and 2-word sets (high lane included).

Regression: the `narrow_bit_set_complement_mask` INTERP_CASES entry
(u8-backed sparse enum, a 2-word set with an element above bit 64, and an
integer range `bit_set[3 ..< 8; u8]`). It asserts the expected exit and
compares the interpreter, the direct emitter and all three SSA
configurations with zero fallbacks; without the fix it reports "interpreted
1, want 0" and "ssa backend exit 1 != direct emitter exit 0", with it the
suite is green.

Validation: `src/ir` 38/38, `src/backend/x64` 89/89, `src/sema` 42/42.

### M8.83 evidence

**Foreign (C) variadic calls.**

- The lowerer no longer rejects a variadic foreign callee (`foreign
  variadic call to '%s'` is gone). A foreign `..T` parameter is not a packed
  slice: sema keeps the variadic arguments flat after the fixed parameters
  (`param_count` excludes the variadic one, `variadic_index` stays -1), so
  they lower like ordinary arguments and the selector sees them as extra
  arguments past `param_count`.
- The lowering applies the C default argument promotions to the variadic
  tail: `f32` becomes `f64` (`FPExt`). Narrow integers need no instruction:
  an SSA value is canonical (sign- or zero-extended to 64 bits), which is
  exactly the C promoted `int` in the low 32 bits, and the selector moves
  the whole word.
- The selector accepts `arg_count >= param_count` for a variadic foreign
  callee, builds the classifier input from the fixed parameters' declared
  types plus the lowered value types of the tail (already promoted), and
  emits `mov eax, <xmm count>` (clamped to 8) right before the call: SysV
  requires AL to hold the number of vector registers used by a variadic
  call, and the direct emitter does the same. RAX is not an argument
  register and is dead at that point (the call clobbers it).
- Shapes that stay on the direct emitter: pair/memory-class variadic
  arguments (a `string`, `any` or by-value aggregate in the tail - the
  existing foreign-argument restriction), indirect variadic calls, and
  `f16` varargs (no promotion, exactly like the direct emitter).

**Tests.** `tests/e2e.sh`: `foreign_variadic_snprintf` (direct) and
`foreign_variadic_snprintf_ssa` build the same program - `snprintf` with
`%d %u %ld %s %c %.2f` over mixed integer/float arguments (the `f32` must
arrive as a double) and a nine-integer line (stack arguments) - and require
exit 42; `foreign_variadic_printf_ssa` prints through `printf`.
`src/ir/lower_test.odin`: the PAIR_CASES program `foreign_variadic` builds
the snprintf program with the direct emitter and with the SSA backend under
both allocators, comparing exits.

**Validation.** `tests/run.sh`: every unit package green (`src/ir` 38/38,
`src/backend/x64` 89/89) except the paused LLVM backend's pre-existing shift
type-width failure, the native spike ok, e2e 1064 passed / 1 failed - the
known load-flaky bst 150 ms timing gate (188 ms with the unit suites
running concurrently), unrelated to this change - and the export-data
differential and cache checks ok.

### Over-aligned frames evidence

**Problem.** The selector rejected every `Alloca` with `align > 16`
("over-aligned alloca"), so any procedure with a 32/64-byte aligned local (a
`struct #align(32)`/`#align(64)`, a wide SIMD object, an aggregate parameter
of such a type) fell back to the direct emitter.

**Why the frame base must move.** Frame slots are `[rbp - disp]` and the
prologue only guarantees rbp is 16-byte aligned (the SysV call aligns rsp to
16). A slot laid out with `align_up(used + size, 64)` is 64-aligned only
relative to a 64-aligned rbp, so a merely 16-aligned rbp cannot host it. The
direct emitter solves this with its `aligned_frame` scheme
(`src/backend/x64/module_emit.odin`): `mov rax, rbp; and rbp, ~(align-1);
sub rsp, frame; mov [rbp-8], rax`, and `mov rsp, [rbp-8]` in the epilogue. It
only does so when nothing is stack-passed, because incoming stack arguments
are addressed `[rbp + 16 + off]` and rbp has moved.

**SSA design** (`src/backend/x64/ssa_regalloc.odin`, `ssa_emit.odin`,
`ssa_encode.odin`): the same realignment, plus a reservation that keeps stack
arguments addressable at a fixed displacement.

- `ra_layout_frame_align` computes `frame_align`: the largest alloca
  alignment, rounded up to a power of two (1 when every alloca is <= 16
  aligned). When it exceeds 16 it reserves the first 8 bytes of the frame for
  the saved rbp (`rbp_save_disp = 8`) and both allocators lay the rest out from
  there, each slot ending at a multiple of its own alignment below rbp.
- The prologue rounds rbp down (`mov rax, rbp; and rbp, ~(align-1)`) and then
  subtracts `frame_size + frame_align` from the **original rsp** (rsp is still
  the caller's frame pointer there; only rbp was rounded). Afterwards
  `rsp + frame_size + frame_align == original rbp`, so incoming stack
  arguments keep a compile-time `rsp`-relative displacement - the reason the
  SSA backend does not need the direct emitter's stack-argument restriction -
  and the padding keeps rsp below every slot. The saved rbp goes to
  `[rbp - 8]`; rsp stays 16-aligned at every call.
- The epilogue restores rsp from the save slot instead of `mov rsp, rbp`;
  `pop rbp` and `ret` are unchanged.
- The selector accepts any alloca alignment.

**Tests.**
- `test_over_aligned_frame_layout` (`ssa_regalloc_test.odin`): with 8/32/64
  aligned allocas, both allocators report `frame_align = 64`,
  `rbp_save_disp = 8`, a call-aligned frame size, and every alloca at a
  multiple of its own alignment, above the save slot and inside the frame.
- `ALIGN_CASES` + `test_over_aligned_frame_differential`
  (`src/ir/lower_test.odin`): two whole programs built with both allocators,
  asserting zero SSA fallbacks and exit 42. `over_aligned_frame_mixed` has a
  32-byte and a 64-byte aligned local, a 16-byte SIMD value, a call, a loop
  and a recursive call from the over-aligned frame; it is also built with the
  direct emitter and the exits are compared.
  `over_aligned_frame_stack_args` passes more arguments than ABI registers
  plus a 32-byte aggregate by value. It is SSA-only because the direct
  emitter misaligns the local when arguments are stack-passed
  (`aligned_frame` requires `stack_bytes == 0`): on that program the direct
  build exits 1 from its address check while the SSA backend and the
  reference Odin compiler both compute the expected value. (32-byte
  `#simd` locals are not lowerable at all - "simd/matrix local" - so the
  32-byte alignment coverage comes from `struct #align(32)`.)

**Validation.** `tests/run.sh` with `ODIN_ROOT` set: every unit package green
except the paused LLVM backend's `test_emit_llvm_scalar_corpus` (a shift
type-width failure that also fails without this change), the native spike ok,
e2e 1057 passed / 0 failed, export-data differential ok, cache checks ok.
`src/backend/x64` 88/88 and `src/ir` 38/38 with the new tests.

### M8.65 evidence

**Adc with a spilled first operand** (`src/backend/x64/ssa_encode.odin`). The
2-word add/sub legalization (`sel_pair_addsub`) emits the low-word `Add`/`Sub`
(which sets the carry/borrow) followed by the high-word `Adc`/`Sbb` (which
consumes it). After allocation the `Adc`'s first operand can be a Frame
operand. The encoder's commutative swap-and-fold path then loaded the second
operand into the accumulator and expected to fold the first into the
instruction's memory form - but the fold switch has no `Adc` case, so the
`Adc` was dropped entirely: `hi = a.hi + b.hi + carry` became `hi = b.hi`.
Every SSA-emitted procedure doing 128-bit addition was miscompiled whenever
the first operand's high word was spilled, including the compiler's own
`const_eval_expr`: an SSA-built compiler folded 128-bit constants wrongly.

Minimal repro:

```odin
package main

main :: proc() -> int {
	if u128(0xffffffffffffffff) + 1 != u128(0x10000000000000000) { return 1 }
	return 42
}
```

The direct backend returns 42; a compiler built with
`ODINC_DEBUG_SSA_ONLY=const_eval_expr` from the unfixed source returned 1;
with the fix it returns 42. The same miscompile made the e2e case
`int128_wide_edge_ops` return 21 under an SSA-built compiler (42 again now,
direct and under `-backend:ssa`).

Fix: `Adc`/`Sbb` never take the swapped fold path - they keep their own
instruction. Unit regression
`test_encode_adc_keeps_instruction_with_spilled_first_operand`
(`src/backend/x64/ssa_encode_test.odin`) encodes an `Adc` whose first operand
is a Frame operand and asserts the code contains a real `adc`; it fails
without the fix.

Chain with the fix (`ulimit -s 262144`, full SSA set): gen1 -> gen2 -> gen3
with `gen2 == gen3` byte-identical; gen2 checks a one-procedure program,
builds and runs bst under SSA, passes the `src/ir` corpus 36/36, the
`src/backend/x64` corpus 78/78 and the differential fuzzer (300 programs,
seed 42, 0 failures). Full suite: all unit packages pass, e2e 954 passed and
1 failed - only the load-flaky bst timing gate (246 ms on a loaded machine).
### M8.67 evidence

**Encoder audit: operations dropped by the swap-and-fold path.** `enc_inst`
has three operand-folding paths: the integer ALU group (`Add, Sub, Adc, Sbb,
IMul, And, Or, Xor`), the float group (`FAdd, FSub, FMul, FDiv`) and `Cmp`.
For a commutative op with a spilled first operand the encoder computes the
second operand into the accumulator and folds the first into the instruction's
memory form, so every kind that can be swapped must have a case in the fold
switch (and a memory-form primitive in the encoder).

| kind | swapped | fold-switch form | memory primitive | verdict |
|---|---|---|---|---|
| Add | yes | add_r64_m64 | exists | ok |
| Sub | no | sub_r64_m64 | exists | ok |
| Adc | yes | **missing** | **missing** | **instruction dropped** |
| Sbb | no | missing | missing | ok (never folded) |
| And / Or / Xor | yes | and/or/xor_r64_m64 | exist | ok |
| IMul | yes | imul_r64_m64 | exists | ok |
| FAdd / FMul | yes | addss/sd, mulss/sd m32/m64 | exist | ok |
| FSub / FDiv | no | subss/sd, divss/sd m32/m64 | exist | ok |
| Cmp | no swap (b only) | cmp_reg_r64_m64 | exists | ok |

`Adc` was the only gap. The 2-word add legalization emits the low `Add`
(which sets the carry) followed by the high `Adc` (which consumes it); with a
spilled first operand the `Adc` took the swap path, whose switch has no `Adc`
case, so the instruction was dropped: `hi = a.hi + b.hi + carry` became
`hi = b.hi`. Every SSA-emitted procedure doing 128-bit addition was
miscompiled whenever the first operand's high word was spilled - including
the compiler's own `const_eval_expr`, so an SSA-built compiler folded 128-bit
constants wrongly (e.g. `u128(0xffffffffffffffff) + 1` lost its carry). This
is also the likely explanation for the latent linear-scan-only miscompile
recorded in M8.66: the all-spilled reference allocator leaves operands as
vregs (never a Frame operand), so only linear scan can reach the path.

`Adc`/`Sbb` now never take the swapped fold path. The other encoder paths
were re-checked: `UCmp`, `Test`, the shifts, the vector ALU/compare/shuffle/
reduce, `Div`/`Rem`, `MulHi` and `Mov` (memory-to-memory staging through a
saved rax) never swap operands, and the scratch-clobber model
(`m_instr_scratch`) keeps the accumulator out of the fixed scratch registers.

New unit tests (`src/backend/x64/ssa_encode_test.odin`):
`test_encode_adc_keeps_instruction_with_spilled_first_operand` (register,
memory and spilled-destination forms) and
`test_commutative_alu_kinds_with_spilled_first_operand_still_operate` (a table
over Add/Adc/And/Or/Xor/IMul asserting each operation is present). Both fail
without the fix.

Validation: `src/backend/x64` 81/81 and `src/ir` 36/36 with
`ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1`; fuzz 300/0 (seed 42); SSA
self-host chain gen1 -> gen2 -> gen3 with `gen2 == gen3` byte-identical, and
gen2 checks a one-procedure program and builds/runs bst under SSA; full suite
all unit packages green, e2e 954 passed (the bst timing gate is load-flaky).

### M8.78 evidence

**Map and dynamic array literals.**

- `.Map_Literal` lowers as the make header plus one insert per entry: a
  zeroed 32-byte Raw_Map header carrying the context allocator (the same
  helper `make(map[K]V)` uses, now factored to take an optional allocator
  expression), then each flat `key, value` pair of `e.args` through the set
  helper. The empty literal is the header alone, with or without an
  available allocator, exactly like the direct emitter.
- The insert core of `m[k] = v` was factored into one helper (typed key and
  value cells, the Map_Info reference, a zeroed Caller_Location and the
  `__dynamic_map_set_without_hash` call), shared by the assignment and by
  every literal entry, so both go through the identical sequence.
- `.Dynamic_Literal` lowers as `make(T, 0, len(args))` (the header starts
  empty with room for every element, the context allocator) and then one
  element append per argument: the element is stored after the current
  length (a store for scalars and pairs, a blit for memory objects) and the
  length is bumped. The capacity is exact, so the grow path never runs.
  len, indexing and a later append read the same header.

Coverage (`ODINC_DEBUG_SSA`): bst 313 -> 313 emitted (130 -> 130 fell back;
bst builds no map or dynamic literals). The corpus cases show the flip: in
`map_literal`, `literal3`/`empty_lit`/`lookup_after` fell back at plan
before and are emitted now (1 -> 4 emitted); in `dynamic_literal`,
`dyn_elems`/`dyn_aggs` likewise (1 -> 3 emitted).

New corpus cases: `map_literal` (three entries, the empty literal, lookups
after the literal, a string-keyed literal walked by For_Map) and
`dynamic_literal` (element stores, len, indexing, an append that grows,
aggregate and string elements) in PAIR_CASES.

Validation: `src/ir` 37/37 (both register allocators through the
differential), e2e 1057 passed; the probe programs run under
`ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1`.

Gap left: a procedure whose body never mentions `context` still cannot lower
`make` (the allocator lookup needs the runtime Context type in play), so a
dynamic literal there falls back - a pre-existing limitation of the make
lowering, unchanged by this round. A map literal in such a procedure still
lowers (the map runtime helpers bring the Context type in).

### M8.82 evidence

**SSA self-host chain re-verified; two nil-header miscompiles found.**

Chain (`ulimit -s 262144`, `ODIN_ROOT` at the official checkout,
`ODINC_NO_CACHE=1`): the direct-built compiler builds g1 with
`-backend:ssa`, g1 builds g2, g2 builds g3. **g1 == g2 == g3** (sha256
`6693302d31d2a28963f2cd03e9a35fe22f44a2873434334927fd3d7590d53de4`), i.e.
the fixed point is reached one generation earlier than the documented
`g2 == g3`. Wall times 4m34s / 2m55s / 2m55s, peak RSS 10.9 GB per build.
Coverage of the self-host build: **4202 proc(s) emitted, 285 fell back**
(93.6%); bst 314 / 129 (70.9%, binary runs).

The SSA-built compiler was then validated as a compiler, not just for
byte-identity: the full e2e under g1 is **1061 passed, 1 failed** - only
`check_bst_under_150ms` (270 ms; the SSA-built compiler is ~1.7x slower on
bst check, a performance gap, not a correctness one), and `src/ir` 38/38.

Two bugs were found and fixed on the way (commits `54a2441`, `4fae5c6`):

- **`slice == nil` / `string == nil` compared contents.** `lower_deep_eq`
  compared a slice with nil by length and element contents, so
  `{data != nil, len = 0}` equalled nil; the direct emitter
  (`emit_nil_header_comparison`) and the official compiler compare the
  header words. Repro: `arr: [4]int; s := arr[:0]; s == nil` printed
  `false` under direct and the oracle, `true` under SSA. In the self-host
  this made parser2's `if n.list2 != nil` false for a bare `#unroll for`
  (an empty non-nil list), so every `#unroll` without a count skipped its
  count-less validation: `#unroll` over a runtime-length `#soa`, a
  `cstring`, a non-constant string, and the third `lane` name were
  accepted instead of rejected. The e2e cases `unroll_bare_lane_needs_count`,
  `unroll_string_nonconst`, `unroll_soa_nocount` and `unroll_cstring` failed
  under g1 and pass with the fix.
- **The empty string literal was not the nil header.** `Const_Str`
  materialized `""` as a `.rodata` address with len 0, while the direct
  emitter and the oracle give `raw_data("") == nil`; `"" == nil` then
  differed between backends.

A third blocker was in sema, not the SSA backend: a user procedure named
like an atomic intrinsic (`src/ir`'s own `atomic_load(b: ^Builder, ...)`)
was resolved as the builtin, so the SSA self-host failed to check with
"cannot return value of type Builder from procedure returning Value_ID".
Fixed by gating the intrinsic path on `!user_named_callee` (commit
`e6bbc91`); the official compiler lets the declaration shadow the builtin.

### M8.105 evidence

**or_else on every operand form; e2e coverage for the rest of the item-3
lowerings.**

- `or_else` now also lowers the allocation family (`make`/`append`/`new`,
  whose second result is the allocator error), a map index (the value and
  the found flag) and an atomic compare-exchange (the old value and the ok
  flag), on top of the existing multi-result call and type assertion forms.
  Each form evaluates its operand once, branches on the trailing ok/error
  result and joins the first result with the fallback through a phi; a
  fallback that never completes (a panic) still short-circuits the join.
- The rest of the old item-3 list was already lowered but not covered by
  SSA e2e cases. A new `ssa_emit_and_run` helper requires each named
  procedure to be SSA-emitted (with `ODINC_DEBUG_IR_VERIFY=1
  ODINC_DEBUG_SSA_VERIFY=1`, so the emission also proves verifier-clean IR)
  and the self-checking program to exit 42. New cases:
  `or_else_forms_ssa` (type assertion, scalar and struct map index, CAS,
  `make` overflow and `append`), `for_string_ssa` (`for` over string,
  cstring, string16 and a pointer to a string, value+index and value-only),
  `component_ssa`
  (real/imag/jmag/kmag on complex64/128 and quaternion64/128/256) and
  `type_info_dynamic_ssa` (`type_info_of` on a runtime typeid, checking the
  table entry's `id` and `size`). `ssa_append_ptr` now also appends several
  values at once and a spread slice after the initial growth.

Coverage: bst is unchanged at 314 emitted / 159 fell back (no bst
procedure uses the newly lowered or_else forms). The probes for every new
case run identically under both backends.

Validation: `src/ir` 38/38 (including the new
`or_else_map_allocation_atomic` pair case, compiled under both register
allocators and compared with the direct emitter), and the full suite: e2e
1181 passed, 1 failed - only the load-flaky bst 150 ms timing gate
(373 ms on a loaded machine).
### M8.84 evidence

**Wide bit sets: memory objects with word-loop operations.**

- `ir.value_class` now maps a bit set larger than 16 bytes to `.Mem` (it
  claimed `.Pair_Int` for every set over 8 bytes, which only fits 16-byte
  sets): the value is the address of the backing storage, matching the direct
  emitter's aggregate convention and the SysV MEMORY-class ABI that
  `classify_arguments` already assigned to >16-byte sets. Parameters, returns
  through the hidden result buffer, and by-value copies reuse the aggregate
  paths (`proc_type_uses_sret` now classifies a wide set return like the
  direct emitter).
- New lowerings in `src/ir/lower.odin`, unrolled word loops over the backing
  storage plus byte loops for a non-multiple-of-8 tail (the direct emitter
  steps whole words only and overreads the object there):
  - set literals: a zeroed object with each element's bit OR-ed in at
    `byte = idx / 8`, `bit = idx % 8`; an element outside the storage uses a
    clamped address and a zero mask, so the store never goes out of bounds;
  - membership (`x in set` / `not_in`): a byte load with the index
    bounds-checked against `size * 8`, exactly the direct emitter's wide `in`;
  - `==`/`!=`: word equality (unused bits are zero on both sides);
  - subset/superset orderings (`<`, `<=`, `>`, `>=`): `(x &~ y) == 0`, strict
    forms also require inequality;
  - union/intersection/symmetric difference/difference (`+`/`|`, `&`, binary
    `~`, `-`/`&~`): per-word operations into a fresh object;
  - complement (`~set`, which the frontend spells `!set` for bit sets too):
    per-word not masked to the bits that name an element, mirroring the direct
    emitter's `bitset_named_mask_lane` (enum members, or the contiguous range),
    so `~Set{}` iterates exactly the named elements;
  - compound assignment (`s |= x`, `s &= x`, `s ~= x`, `s -= x`): the binary
    loop on the lhs address, then a copy back;
  - nested aggregate equality (a wide set inside a struct/array/union) through
    `lower_eq_mem_check`, and aggregate-to-aggregate conversions (a distinct
    set retag) returning the same address;
  - `for k in set` / `#reverse for k in set` need no dedicated lowering: sema
    desugars them into an index loop with `not_in` tests.
- Validation: the new `INTERP_CASES` program `wide_bit_set_ops` (48-byte enum
  set with member gaps, 24-byte range-backed set with a lower bound, 20-byte
  `[5]u32` set with a 4-byte tail) is interpreted, compared against the direct
  emitter, and built with `-backend:ssa` under linear scan, the spill
  reference and `-ssa-passes:off` with zero fallbacks; the e2e
  `bit_set_wide_ssa` covers nested struct equality, `switch` on a wide set,
  algebra, complement and compound assignment under SSA; the existing
  `bit_set_wide_backing` case passes unchanged. `src/ir` 38/38,
  `src/backend/x64` 89/89, full e2e green apart from the load-flaky bst timing
  gate.
- Pre-existing direct-emitter bugs found on the way (the SSA path is correct
  and the e2e pins it): deep equality of a wide set nested in an aggregate
  compares the two addresses instead of the storage, and `switch` on a wide
  set always takes the default case. Out-of-range `in` also differs from the
  official compiler: odinc returns false (bounds-checked), the oracle reads
  past the object.

**Overflow intrinsics (`overflow_add`/`overflow_sub`/`overflow_mul`).**

- The checked node is `.Overflow_Op`: operands in `args`, `or_index`
  0/1/2 for add/sub/mul, the operand type in `type`, and two results (the
  wrapped value and a did-overflow bool). `lower_overflow_pair`
  (`src/ir/lower.odin`) lowers the operands once and returns both.
- The operands are extended to `i64`/`u64` (by the operand type's
  signedness) before anything else: sub-64-bit IR arithmetic is only
  meaningful modulo its width, while the flag identities need the exact
  value. The wrapped result is a plain `Add`/`Sub`/`Mul` on the 64-bit
  values, truncated back to the operand type.
- The flag uses no MIR additions:
  - below 64 bits the 64-bit result is exact, so it fits the operand type
    iff `trunc` followed by re-extension is the identity (`ICmp Ne`);
  - unsigned 64-bit add: `r < a`; sub: `a < b`;
  - signed 64-bit add: `((a ^ r) & (b ^ r)) < 0`; sub:
    `((a ^ b) & (a ^ r)) < 0`;
  - 64-bit multiply: the high word of the unsigned product (`umul_hi`,
    the same helper the 128-bit pair multiply uses). Unsigned overflows iff
    it is nonzero; for signed, `hi - sign(a)*b - sign(b)*a` is the signed
    product's high word, which must equal the sign extension of the low
    word (`min(i64) * -1` is caught).
- The two-value statement forms are wired to the pair: `Init_Locals` and
  `Multi_Assign` (including `or_return`, the union-target boxing through
  `lower_store_multi_slot`), `Multi_Return` (`return overflow_add(...)`),
  `Or_Return`/`Or_Else` expression forms (the bool flag is the or-check
  value; like the direct emitter a bool "error" is ok when true), and
  `lower_multi_result_slot` for `Multi_Result` wrappers (arguments, array
  elements, coerced targets).
- 128-bit operands (`u128`/`i128`, 2-word values) fall back: the IR has
  pair add/sub but the interpreter has no 2-word integer arithmetic, so the
  flag path cannot be proven by the differential. Verified clean: a `u128`
  overflow program reports `1 fell back to direct` and runs correctly.

Validation: `INTERP_CASES` gained `overflow_add_sub_unsigned`,
`overflow_add_sub_signed`, `overflow_mul_unsigned`, `overflow_mul_signed`
(all widths, overflow and no-overflow, min/max edges) and `overflow_forms`
(declaration, assignment, return, `or_return`, `or_else`, union target).
`src/ir` 38/38 and `src/backend/x64` 89/89 pass; each new case is built by
the differential harness with the direct emitter and the three SSA
configurations (linear scan with/without passes, all-spilled reference)
with zero fallbacks and identical exit status.

### M8.93 evidence

**f16 SIMD comparisons and the ordered vector-compare predicates.**

The direct emitter compared f16 SIMD lanes as raw integers through
`simd_lane_load`, which loads a whole 64-bit word for a 2-byte lane: every
lane at or past offset 8 read neighbouring lanes (and stack bytes past the
vector), so `a == b` on identical `#simd[8]f16` values could be false and the
mask lanes were wrong. `emit_simd_binary` now widens each f16 lane to f32 with
the same bit-exact `emit_f16_to_f32_bits_rax` helper the arithmetic path uses
(the base addresses are spilled to stack slots first, since the helper
clobbers r8-r11) and compares with `ucomiss` and the existing parity-branch
logic, for both the mask-producing form and the bool `==`/`!=` form. NaN is
never equal and -0.0 equals 0.0, matching the official compiler: oracle
programs covering NaN, ±0, ±inf, subnormals and max f16 lanes (plus struct
and array aggregates containing f16 SIMD) print byte-identical output under
odinc and under `odin`.

SSA side:

- The bool form of `#simd` equality reaches `lower_eq_scalar_check` lane by
  lane; f16 lanes now widen to f32 (`FPExt`, which the selector turns into
  `F16_To_F32_Bits` + `Bitcast`) and compare with `FCmp`, instead of failing
  with "comparison of f16 values".
- The mask form (`simd.lanes_*`, result type is a SIMD vector) of f16 is
  lowered by `lower_f16_simd_mask_cmp`: each lane is widened the same way,
  compared with the full predicate set, and written back as an all-ones or
  zero 16-bit mask lane. It builds the mask in a temp object, so no new MIR op
  is needed.
- `Vec_Cmp` now selects every predicate, not only equality: f32/f64 lanes use
  `cmpps`/`cmppd` with the ordered immediates (the legacy SSE form decodes
  only three immediate bits, so Gt/Ge swap operands and use Lt/Le), integer
  lanes use `pcmpgt*` with a sign-bit flip for the unsigned predicates.
  64-bit integer ordering still falls back ("ordered comparison of 64-bit
  integer vector lanes") - SSE2 has no 64-bit packed compare.
- A mask-valued comparison of a SIMD value that is not one 16-byte XMM word
  (8-byte vectors are GP words, wider ones memory objects) now fails cleanly
  ("mask comparison of ... values"). Before, a wide mask comparison could be
  lowered as a bool and segfaulted.
- Indexing a SIMD value with no address (a call result, `f(v)[i]`) crashed
  the encoder with "invalid GP operand": `lower_addr` used the vector value as
  the element-address base. It is now materialized into a temp first.

The IR interpreter gained `Vec_Cmp` and `Vec_Select` (two-word Vec128
values) so the differential harness can execute the mask cases.

New corpus cases (INTERP_CASES): `vec_simd_f16_eq` (bool form, NaN and -0.0),
`vec_simd_f16_mask` (every predicate, select, NaN), `vec_simd_f32_mask`
(f32 and f64 ordered predicates, NaN, select), `vec_simd_int_mask`
(u32/i32/u8 lanes) and `vec_index_call` (indexing a call result). Each is
built by the direct emitter and the three SSA configurations with zero
fallbacks and an identical exit status, and interpreted by the IR
interpreter. The e2e `vec128_ssa` case gained `f16_checks` (bool and mask f16
comparisons plus select) and asserts it is SSA-emitted, not fallen back.

Validation: `src/ir` 38/38 and `src/backend/x64` 89/89 pass.

### M8.94 evidence

**9..15-byte bit sets as two-word pairs.**

- A bit set with more than one and at most 16 bytes travels as the
  `Pair_Int` value `RAX:RDX`; for 9..15-byte storage the high word is
  exactly the tail bytes zero-extended. The SSA lowering only handled the
  16-byte case: membership failed with "membership test of 12-byte bit set"
  and set literals with "unsupported set literal (12-byte bit set)", while
  `+`/`-` fell through to pair integer add/subtract, whose carry and borrow
  are wrong for set union and difference.
- `lower_bit_set_in` (`src/ir/lower.odin`) now handles every pair size: it
  picks the word holding the bit for indices >= 64, masks the shift count to
  63 like the x86 shift, and bounds the index by the storage size in bits
  exactly like the direct emitter's byte index.
- `lower_set_literal` reuses the 16-byte pair builder (a zeroed 16-byte
  temp, each element's bit OR-ed into the low or high word) for every pair
  size and masks the result to the element range.
- `lower_binary` maps a pair set's `+`/`|` to union, `&` to intersection,
  `~` to symmetric difference and `-`/`&~` to difference word by word, with
  the element-range mask the direct emitter's `emit_bitset128_binary`
  applies. Compound assignment (`|=`, `&=`, `~=`, `-=`, `+=`) shares the
  mapping through `lower_compound`, comparisons keep the set
  equality/subset lowering over both words, and nested aggregate equality
  already compared a field's bit set word by word through its address.
- `sel_pair_load`/`sel_pair_store` (`src/backend/x64/ssa_select.odin`) no
  longer move a whole second word for a 9..15-byte set: the load reads the
  low word plus the exact tail bytes (zero-extended) and applies the
  element-range mask, and the store writes the low word plus only the tail
  bytes. A whole word would read past the object, leave stale bits in the
  pair, and overwrite memory past the destination. The IR interpreter's pair
  load/store is byte-exact for the same reason.

New corpus cases (INTERP_CASES): `bit_set_pair_9`, `bit_set_pair_12`,
`bit_set_pair_15` - membership/`not_in`, literals, `==`/`!=`, the four
subset orderings, union/intersection/xor/difference, complement (named-bit
mask on both words), compound assignment, iteration, pair arguments and
returns, and nested aggregate equality. Each is run through the IR
interpreter and built by the direct emitter and the three SSA
configurations (linear scan with/without passes, all-spilled reference)
with zero fallbacks and an identical exit status.

Validation: `src/ir` 38/38 and `src/backend/x64` 89/89 pass. Programs with
9/10/12/15-byte sets, sparse enum elements, nonzero lower bounds, 8-argument
pair calls (stack-passed), mixed integer/float/string/pair signatures, pair
returns and struct/array nesting were also checked against the official
compiler's result under `-backend:ssa`.

### M8.90 evidence

**`@(deferred_out)` and `@(deferred_in_out)` calls.**

- The deferred-call machinery only replayed `@(deferred_in)`: an
  `@(deferred_out=...)` call never queued its paired procedure, so cleanup of
  a call's result was dropped under SSA (a procedure with such a call fell
  back to the direct emitter).
- A call now queues its pairing after the call returns, with the result
  values captured at the call site (the direct emitter's frame-temp staging):
  `@(deferred_out)` passes the results, `@(deferred_in_out)` passes the input
  arguments first and then the results, both capped at the paired procedure's
  parameter count. Multi-return calls stage every result out of the hidden
  result buffer (a memory-class struct result is copied and passed by
  address); single results are staged for the integer-like scalar kinds the
  direct emitter supports. Memory-class results are copied so the deferred
  call sees the value from the call site, and the entry goes through the
  existing defer stack: it runs at scope exit in LIFO order on every exit
  path (fallthrough, return, break, continue) and in nested scopes.
- Shapes the direct emitter drops stay on the direct emitter: a single
  non-integer-like result (float, string, pointer, aggregate/sret) fails
  lowering with a precise reason, as do the `*_by_ptr` kinds.
- The reach passes skipped a paired procedure at index 0 (`deferred_proc > 0`
  read the unset default as a sentinel), so such a program failed to link
  with an unplaced call target; `mark_reachable_proc` and the checker's
  `reach_mark_proc` now test `>= 0`.

New corpus cases (INTERP_CASES): `deferred_out_result_variable`,
`deferred_out_discarded`, `deferred_in_out`, `deferred_out_lifo`,
`deferred_out_early_return`, `deferred_out_nested_scopes`,
`deferred_out_multi_mem` (a struct result passed by address) and
`deferred_out_return_call` (registered while lowering a return expression).
Each is built
by the direct emitter and the three SSA configurations with zero fallbacks
and an identical exit status, and each program was also run under the
official Odin compiler as the semantic oracle (same exit status).

Validation: `src/ir` 38/38 and `src/backend/x64` 89/89 pass.

### M8.89 evidence

**Matrix, quaternion and SIMD equality.**

The direct emitter compares these shapes through `emit_deep_eq` (top-level
`==`/`!=` on arrays, structs, matrices and quaternions), or through
`emit_simd_binary` for `#simd` operands. The SSA lowering now matches it:

- `emit_deep_eq` walks `.Array`, `.Simd` and `.Matrix` elements
  (`info.array_len` x `info.elem`), quaternion components (four elements),
  and compares `f32`/`f64` leaves with `ucomiss`/`ucomisd` plus a parity
  branch: NaN is never equal (not even to itself) and `-0.0` equals `0.0`;
  integer and bool leaves compare their raw bits.
- A plain `#simd` comparison (`a == b`, `a != b`) is a bool in the checked
  tree: the direct emitter compares lane by lane with an early exit and
  reports whether every lane matched. `simd.lanes_*` intrinsics are the
  mask-producing form (their result type is a SIMD type) and still take the
  `Vec_Cmp` path unchanged.
- Ordered comparisons of `#simd` with a bool result now fail cleanly
  instead of returning a lane mask where a bool is expected (sema rejects
  them today, so the path is defensive).

The lowerer handles the memory shapes in `lower_eq_mem_check`
(`.Matrix`/`.Simd` reuse the array walk, quaternions walk four components),
16-byte SIMD values in `lower_eq_value_check`/`lower_eq_addr_check` through a
new lane walk (`lower_eq_simd_check`), and matrix locals are no longer
rejected up front (`type_is_unsupported_vector` only keeps SIMD wider than
one XMM register; other matrix operations still fail at their own lowering
site). The IR interpreter gained 16-byte SIMD load/store (two machine words
in `Reg.i`/`i2`, plus the Vec128 `Bitcast`) so the differential can execute
SIMD cases.

New corpus cases: `vec_matrix_eq`, `vec_quaternion_eq`, `vec_simd_f32_eq`,
`vec_simd_u32_eq`, `vec_nested_struct_eq` (matrix, quaternion, 16-byte SIMD,
a wider SIMD and an array of SIMD inside one struct) and `vec_nan_eq`
(NaN/signed-zero for SIMD, matrix and quaternion).

Validation: `src/ir` 38/38 and `src/backend/x64` 89/89 pass; every new case
is built by the differential harness with the direct emitter and the three
SSA configurations (linear scan with/without passes, all-spilled reference)
with zero fallbacks and identical exit status, and the interpreted IR agrees.
The official compiler agrees on the printed runtime results; its optimizer
folds some NaN self-comparisons, so the expected exits come from the
direct emitter's IEEE semantics. `tools/ssa_fuzz.py` 60/0 (seed 42); probes
for unions with matrix payloads, arrays of matrices and nested SIMD structs
print identical results under both backends.

### M8.85 evidence

**String concatenation and pointer indexing.**

- `s + t` lowers with the context allocator: a buffer of len(s)+len(t)+1
  bytes, a byte copy of each operand, a NUL terminator, and the {data, len}
  pair as the result. Empty operands and a failed allocation (the empty
  string) are handled, and a helper call and a chained `a + b + c` work.
- `p[i]` on a plain `^T` (single pointer) is now unchecked pointer
  arithmetic, like a multi-pointer; the index is converted to `int` first.

New corpus case: `string_concat` (PAIR_CASES; the program mentions
`context.allocator` so the runtime Context type is in play).

Validation: `src/ir` 38/38; a pointer-index probe and a concat probe print
identical results under both backends with every procedure SSA-emitted.

### M8.81 evidence

**Template-alias procedure values; complex32 declined.**

- A `.Proc_Value` with a negative callee that is not the type-hasher
  sentinel (`-2`: a generic template alias with no instantiated procedure)
  lowers to a nil procedure value, exactly like the direct emitter's
  `callee < 0` fallback. The `-3` type-hasher sentinel still falls back: its
  address is patched into the emitted code after procedure emission, which
  the SSA path does not build.
- `complex32` (two f16 halves in a 4-byte word, but kind `Complex64`) is
  declined by the SSA lowering: its struct-field traffic read back zero
  under SSA (an isolated local/conversion probe is correct, a literal stored
  into a struct field is not). complex64 and complex128 stay fully
  supported; complex32 procedures fall back to the direct emitter.
- bst: 314 emitted / 129 fell back. The `unsupported procedure value`
  failures are gone; the complex32 decline costs `_fmt_arg` and the caller
  chain that only it reached.

Validation: `src/ir` 38/38, `src/backend/x64` 89/89, bst runs, and the full
SSA-backend e2e is clean apart from the intentionally bypassed cache/daemon
tests.

### M8.80 evidence

**TLS address scratch registers.**

- `Tls_Addr` was grouped with `Global_Addr` in `m_instr_scratch`, which
  declares rax only when the destination is not a register. But
  `emit_tls_addr` always accumulates in rax, and its freestanding registry
  helper takes the template offset in rdi (it preserves every other register
  it touches). A procedure keeping a live value in rdi or rax across a
  `@(thread_local)` access had it clobbered: a thread-local counter inside a
  proc literal read and wrote through a corrupted base (SIGSEGV).
- The scratch model now declares rax and rdi for `Tls_Addr`, so the allocator
  keeps both free at that instruction.
- The e2e `package_static_literal_shared` (a proc literal with
  `@(static)`/`@(thread_local)` locals called through a package-level proc
  array) passes under `-backend:ssa` again.

### M8.79 evidence

**`for` over UTF-16 strings.**

- `lower_for_string` no longer rejects string16/cstring16: the loop index and
  the remaining count are code units, the byte address is `ptr + idx*2`, and
  a new `lower_decode_utf16` mirrors the direct emitter's rules - a high
  surrogate followed by a low one combines into `0x10000 + ((hi-0xD800)<<10)
  + (lo-0xDC00)` with width two, an unpaired surrogate becomes U+FFFD with
  width one, and ordinary BMP units pass through.
- The cstring16 strlen reuses the shared NUL walk with 16-bit units.

New corpus case: `for_utf16_string` (PAIR_CASES) - a valid string with a
surrogate pair, a string with unpaired surrogates, and the code-unit key.
The old negative lowering case is removed.

Validation: `src/ir` 37/37; a probe of sum/last-index/pair-count over
string16 prints identical results under both backends with every procedure
SSA-emitted.

### M8.77 evidence

**Complex and quaternion conversions.**

- Conversions between complex32/complex64/complex128 go component-wise: the
  components are unpacked from the packed word (f16 or f32 halves) or the
  pair, converted (f16 through the bit helpers), and repacked. The packed
  component extraction is shared, so `real`/`imag` of a complex32 are the low
  and high f16 halves.
- Packed complex add/sub handles f16 halves too (widen, operate, narrow).
- Conversions between quaternion64/128/256 convert each `[i, j, k, real]`
  storage slot and rebuild the object.

Coverage (`ODINC_DEBUG_SSA`): bst 312 -> 313 emitted (116 -> 115 fell back;
`_fmt_arg` flips).

New corpus case: `complex_quaternion_conversions` (PAIR_CASES).

Validation: `src/ir` 37/37.

### M8.76 evidence

**`@(deferred_in)` calls.**

- The SSA lowering never registered the paired procedure of an
  `@(deferred_in=...)` call (the direct emitter does), so an SSA-emitted
  procedure calling e.g. `sync.mutex_guard(&m)` locked the mutex and never
  unlocked it: the second allocation through a `mem.Tracking_Allocator`
  deadlocked on its own mutex (the mutex word stuck at 2, the thread waiting
  in futex).
- A call to such a procedure now captures its argument values and pushes a
  synthetic defer that replays the paired call (same argument values, the
  context appended when the callee takes one) on every exit path - normal
  fallthrough, return, break, continue - through the existing defer
  machinery. The captured values are SSA values from the call site, which
  dominate the exits that run the defer.
- Other deferred kinds (`@(deferred_in_out)` and friends) still fall back
  with `unsupported deferred call kind`.

New corpus case: `deferred_in_scope_exit` (PAIR_CASES) - a guard/release
pair at procedure scope and in a loop body left by `break`.

Validation: `src/ir` 37/37; the tracking-allocator probe and `bst` (which
deadlocked the same way) run again under `-backend:ssa`.

### M8.75 evidence

**Atomics.**

- New IR kinds `Atomic_Load`, `Atomic_Store`, `Atomic_RMW` (op = `Add/Sub/
  And/Or/Xor/Xchg`), `Atomic_CAS` and `Atomic_Fence`, with builder helpers,
  verifier rules, dump text, interpreter semantics and DCE/forwarding
  treatment (an atomic is never removed and never forwarded across).
- Lowering: `.Atomic` dispatches on the checked `or_index` (0 add, 1 sub,
  2 and, 3 or, 4 xor, 5 exchange, 6 compare-exchange, 7 load, 8 store; the
  add form with no value argument is a fence). The compare-exchange's ok flag
  is derived as `old == expected`, so one execution serves the single-value,
  `v, ok` pair, or-check and `return` forms.
- Selection/encoding: load/store reuse the MIR word load/store; RMW and CAS
  are new MIR ops. `lock xadd` (the sub form negates first), `lock xchg`, and
  a `lock cmpxchg` retry loop for and/or/xor; the CAS stages expected/new
  into RAX/RDX as one parallel group (the Syscall pattern) and leaves the old
  value in RAX. `m_instr_scratch` masks the fixed registers, and the peephole
  invalidates its facts at the new ops.
- 16-byte/pair atomics and float RMW still fall back (the selector rejects a
  non-Int class).

Tests: `INTERP_CASES` `atomic_ops` (all operations, the pair, a fence; run
through the interpreter, the direct emitter and all three SSA configurations
with zero fallbacks), and the e2e `atomic_threads_ssa` (two threads doing
`atomic_add` and the `atomic_xor` CAS loop; the counts must be exact).

Coverage (`ODINC_DEBUG_SSA`): bst 307 -> 311 emitted (121 -> 117 fell back;
`futex_wait`, `atomic_mutex_lock/unlock` and the nested slow lock flip).

Validation: `src/ir` 37/37, `src/backend/x64` 87/87; the threaded probe runs
clean repeatedly under SSA.

### M8.74 evidence

**complex64 / complex128 values.**

- complex64 is one 8-byte word held in XMM: loads and stores move it as a
  float word (`sel_mem_kind_ok` accepts it, the encoder uses `movsd`) instead
  of failing "load of unsupported type".
- A complex128 load/store goes through the pair legalization too (its
  `Pair_Float` words are f64).
- `complex(re, im)` lowers: complex128 as a {real, imag} pair of f64 words,
  complex64 as the packed f32 halves (real low); `1i` builds the imag-only
  pair.
- complex64 `+`/`-` are component-wise f32 operations on the unpacked halves
  (complex128 already had the pair form).
- `transmute` between complex128 and u128/i128 crosses banks word by word
  (a whole pair bitcast has no encoding).
- Flips `reflect.as_i64`.

New corpus case: `complex_values` (PAIR_CASES).

Coverage (`ODINC_DEBUG_SSA`): bst 302 -> 307 emitted (121 fell back; the
f16 round accounts for four of the five flips and this round for `as_i64`).

Validation: `src/ir` 37/37, `src/backend/x64` 87/87; complex64/complex128
probes print the same values under both backends.

### M8.73 evidence

**f16 in the SSA backend (conversions, arithmetic, ABI).**

- **Conversions (the bit helpers).** A half is an integer-class 16-bit word,
  while f32/f64 live in XMM. Two MIR ops, `F16_To_F32_Bits` and
  `F32_To_F16_Bits`, call the direct emitter's own bit-twiddling helpers
  (`emit_f16_to_f32_bits_rax`, `emit_f32_to_f16_bits_rax`) through
  `enc_helper_labels`, which patches the helper's internal jumps and drops its
  labels. Sharing the helpers is the compatibility guarantee: rounding,
  subnormals, inf/NaN can never diverge between the backends. The IR keeps the
  existing `FPExt`/`FPTrunc` kinds and the selector intercepts them for f16
  operands; a f16 <-> integer bitcast is the ordinary one-word move plus a
  16-bit normalize.
- **Arithmetic.** `lower_f16_binary` widens both operands to f32 (exact),
  applies the operation, and narrows back for add/sub/mul/div; comparisons run
  in f32. Negation flips the sign bit, `abs` clears it (both keep NaN
  payloads), `min`/`max` widen and keep the running best on unordered, and
  compound assignment shares the same path. f16 `%` and `bool(h)` still fall
  back.
- **ABI.** f16 is SSE-class in the SysV classifier, so parameters arrive in
  XMM registers and results in XMM0 while the SSA value stays a normalized
  integer word. The prologue moves XMM -> GP/slot (`movd` + normalize), call
  arguments move GP/slot -> XMM (`movd`/`movss`), and results and returns move
  back (`movd` + normalize, or into XMM0). `emit_mach_move` and the encoder's
  `Mov` gained the f16 cross-bank cases; the SSEUP aggregate fallback stays.
- The `#simd` f16 lane forms now fall back explicitly instead of hitting the
  packed integer encodings (`paddw` would add the bit patterns).

Tests: `INTERP_CASES` `f16_convert` and `f16_arith` (both run through the
interpreter, the direct emitter and all three SSA configurations with zero
fallbacks), the encoder probe `test_encode_f16_bit_helpers`, the negative
lowering case `f16_to_bool`, and the e2e `f16_scalar_ops_ssa`, `f16_procs_ssa`
and the `f16_c_abi` SSA build (a C `_Float16` ABI with aggregate f16 and an
exported callback).

Validation: `src/ir` 37/37, `src/backend/x64` 87/87; a probe with f16
parameters, pair results and mixed f32/f64/i32 conversions prints identical
output under both backends with every procedure SSA-emitted.

### M8.72 evidence

**The allocation family's optional error.**

- `make`/`append`/`new` now lower once and yield both results: the value and
  the allocator error. Before, the error slot of the allocator result buffer
  was discarded, so `p, err := make(...)`, `n, err := append(...)`,
  `return append(...)` from a two-result procedure and `make(...) or_return`
  all fell back (the or_return form also took the data value as the error and
  failed boxing a `[]u8` into the error union).
- append: the error is a phi at the join of the grow decision - zero from the
  no-grow entry, and from the grow path either the allocator's error or a
  forced `Out_Of_Memory` (nil payload for a non-zero request). A failed grow
  keeps the old header and fills only the remaining capacity, so the count is
  the direct emitter's partial count.
- make: an overflowing size reports `Out_Of_Memory`; a failed allocation
  keeps the zeroed header (the header stores are predicated on success).
- new: the allocator's error is carried; the object is zeroed only on success.
- Statement shapes: two-target declarations/assignments (`p, err :=` / `=`,
  a union target boxed by `lower_store_multi_slot`), the single-expression
  multi-return (`return append(...)`), and or-checks (`make(...) or_return`
  consumes the error).

Coverage (`ODINC_DEBUG_SSA`): bst 300 -> 302 emitted (128 -> 126 fell back;
`write_bytes` and `_read_link_cstr` flip).

New corpus entries: `alloc_error_paths` (PAIR_CASES - differential against
the direct emitter with a failing allocator across all the shapes) and
`test_alloc_error_shapes_lower` (the fixed-capacity append pair path; the
harness cannot resolve imports, so allocator-dependent shapes live in the
PAIR case).

Validation: `src/ir` 37/37, `src/backend/x64` 86/86; the failing-allocator
probe prints identical results under both backends.

### M8.71 evidence

**`or_else`.**

- `x or_else fallback` evaluates `x` once and yields its first result when
  the trailing ok/error result says success, else the fallback. Both source
  forms lower: a multi-result call (the hidden result buffer, slot 0 as the
  value, the last slot tested with the same ok condition as `or_return`) and
  a type assertion (`v.(T) or_else d`, reusing `lower_type_assert`'s tag
  compare and payload pointer, so a mismatch takes the fallback instead of
  aborting).
- A terminating fallback (a `panic`) skips the join phi.
- Flips `os.error_to_io_error` (`ferr.(io.Error) or_else .Unknown`).

New corpus case: `or_else_value_and_error` (PAIR_CASES) - the call form with
both outcomes, and the assertion form on a hit and a miss.

Coverage (`ODINC_DEBUG_SSA`): bst 299 -> 300 emitted (129 -> 128 fell back).

Validation: `src/ir` 36/36.

### M8.70 evidence

**Thread-local globals.**

- `@(thread_local)` globals were rejected by both the lowering and the
  selector ("unsupported global", "thread-local global"). They are now
  addressed with the direct emitter's TLS sequence, `emit_tls_addr`, which
  both backends share: `fs:[0] + offset` with a `Tpoff32` relocation in a
  dynamic executable (the offset is link-time because archive members may
  append their own TLS), and the mmap-based registry helper when freestanding.
- `m_instr_scratch` treats the sequence like `Global_Addr` (RAX is scratch
  only when the destination is not a register), and the existing
  per-procedure TLS capture/replay bookkeeping records the globals each SSA
  procedure addressed.
- Global access, address-of and aggregate field access all go through the
  same address.

New corpus case: `thread_local_globals` (PAIR_CASES) - scalar and struct TLS
fields, a compound update and `&counter`.

Coverage (`ODINC_DEBUG_SSA`): bst 298 -> 299 emitted (130 -> 129 fell back,
`temp_allocator_fini` flips).

Validation: `src/ir` 36/36 and `src/backend/x64` 86/86; a dynamic-executable
probe and a freestanding probe print identical results under both backends,
including a worker thread with its own TLS block and cached rebuilds.

### M8.69 evidence

**`len` of a cstring; never a bitcast across string encodings.**

- `len(cstring)` / `len(cstring16)` is a runtime NUL walk with the direct
  emitter's semantics: byte units for cstring, 16-bit units for cstring16
  (the encoding decides the element type and stride), and a nil pointer is
  length 0. Flips `reflect.length`.
- A conversion between string types of different encodings (`string16(s)`,
  `string(s16)`) is a transcode, not a reinterpretation. The pair-bitcast path
  that retypes `{data, len}` now fails the procedure instead of passing the
  UTF-8 bytes through as UTF-16 units, which produced a garbage pointer and a
  wrong length under `-backend:ssa` (`cstring16(string16("hello"))` counted 9
  instead of 5).

New corpus case: `cstring_len_and_encoding` (PAIR_CASES) - len over cstring
and cstring16 (including nil and a temporary string16), and the encoding
conversion that must not be bitcast.

Coverage (`ODINC_DEBUG_SSA`): bst 297 -> 298 emitted (131 -> 130 fell back).

Validation: `src/ir` 36/36; `src/backend/x64` 86/86; the full `tests/run.sh`
suite is re-run with the next round.

### M8.68 evidence

**Fallback-set reduction, round 4: compound assignment, pair select, or-return targets.**

- **Compound assignment shares the binary lowering.** `lower_compound` maps the
  `Assign_Op` onto its `Binary_Op` and calls `lower_binary`, which owns the
  pair-class handling. It used to emit raw IR binaries, so `u128 /= b` produced
  a `UDiv` on a 2-word value that the selector rejects, and `complex128 += z`
  took the integer carry path instead of the component-wise float add. This
  closes `_write_digits_128` (fmt's 128-bit digit writer, whose `u /= b` inside
  the fallback loop was the failing op) and every 128-bit compound `/=`, `%=`,
  `%%=`, shift and multiply form.
- **`Select` on a 2-word value** (`sel_pair_select`): one test of the
  condition, then both words of the chosen arm are moved per branch. Closes
  `is_integer_negative_128`.
- **Or-check targets.** A multi-target declaration/assignment whose single
  expression is a multi-return call with an or-check (`a, b, c := f()
  or_return`) binds one fewer target than the callee returns: the or-check
  consumes the trailing error result (`multi_return_target_count`). Closes two
  `_ftoa_fast` specializations (`sig, num_digits, lead_exp = _to_decimal_fixed(...)
  or_return`).
- **Quaternion components.** `real`/`imag`/`jmag`/`kmag` of a quaternion load
  the `[i, j, k, real]` storage slot of the memory object (the direct emitter's
  layout, real last). quaternion128/quaternion256 flip; quaternion64's f16
  components still hit the f16 gap.
- **Diagnostics.** Both multi-return count mismatches now report the actual
  target/result counts.

Coverage (`ODINC_DEBUG_SSA`): bst 292 -> 297 emitted (136 -> 131 fell back).
The remaining `_ftoa_fast` specialization now fails later, at an f16 bitcast
(f16 support is a separate gap).

New corpus case: `pair_compound_select_or_return` (PAIR_CASES) - 128-bit
compound division/remainder, pair select, and an or_return 3-of-4 binding with
a zero-divisor error edge; all four procedures are SSA-emitted and agree with
the direct emitter under both allocators.

Validation: `src/ir` 36/36 and `src/backend/x64` 86/86; full `tests/run.sh`
e2e 1044 passed, 0 failed; unit packages green except the paused LLVM
backend's pre-existing shift-emission failure (untouched by this round); bst
builds and runs under `-backend:ssa`.

### M8.63 evidence

**Goal.** The four huge sema procedures (`check_expr_impl`, `check_impl`,
`const_eval_expr`, `check_stmt`; direct frames of 306 KB, 289 KB, 136 KB and
83 KB at main) were the last large direct-emitted compiler procedures. They
fell back because IR lowering rejected one construct each, and every fix
uncovered the next: `For_Map` (check_expr_impl, check_impl), `For_String`
(const_eval_expr), `make` of a Map (check_stmt), then pair arithmetic,
`clear`, spread append, a multi-result call in single-value position and
`context`-typed loads.

**Result.** All four are SSA-emitted (4/4, was 0/4). SSA self-build coverage
moves from 2965 emitted / 885 fell back to 3314 emitted / 552 fell back (the
remaining fallbacks are the documented per-procedure gaps). SSA-emitting the
huge procedures costs: the SSA self-build takes ~8 minutes and peaks at ~9 GB
RSS (the register allocator's per-block live sets over a very large function),
so run the SSA chain alone on a quiet machine with `ulimit -s 262144` and
enough free memory (a parallel build on a shared machine can be OOM-killed).

**Lowered in this round** (all in `src/ir/lower.odin`):

- `For_Map` (the direct emitter's walk): data word from the map handle, cap
  from its low six bits, key/value/hash region bases from the packed-cell
  layout, then one slot at a time - empty and tombstoned (MSB) hashes skipped,
  key/value bound by copy (`Blit`) or by reference (the cell address stored
  into the loop local), `continue` to the increment block and `break` to the
  exit.
- `For_String`: the direct decoder ported byte for byte for the u8 encoding
  (string, cstring, pointer to string/cstring), including the strlen walk and
  the U+FFFD/width-1 rule; `string16` iteration fails with "for over a utf-16
  string".
- `make` of a Map: a zeroed 32-byte Raw_Map header with the explicit or
  context allocator at `{16 + proc_off, 16 + data_off}`; no allocator leaves
  the header zeroed, the direct emitter's behavior.
- `clear` of the non-map containers: the length word at offset 8, or the
  SOA/fixed-capacity length field.
- Spread `append(&d, s...)`: the source header is read before the grow and
  its bytes copied after the current length (no overlap staging yet; the
  direct emitter copies an aliasing source aside).
- 128-bit pairs: shifts (constant and dynamic counts), multiply, division/
  remainder/modulo and complement/negation, word by word as the direct
  emitter does, so `i128`/`u128` arithmetic lowers instead of falling back.
- `{}` set literals with a non-bit-set composite type (zeroed object/words).
- A multi-result call in single-value position (`single_optional`: the first
  result is the value, the optional allocator error is dropped).

**Selector/encoder fixes.** `.Context` (the runtime's 8-byte pointer-sized
`context` placeholder) is accepted as a memory kind and moved as one word
(`ssa_select.odin`, `module_emit.odin`); a `.Global` of a memory class yields
its address like a local (it used to `Load` the whole aggregate); the selector
failure messages name the offending type/value.

**Corpus.** Three new pair cases in `src/ir/lower_test.odin` -
`for_map_iteration` (order-dependent fold, hit and miss, deleted keys, `&`
value binding, `for _ in m`), `for_string_iteration` (ASCII, a 3-byte UTF-8
rune, a malformed lead byte) and `make_map` (with and without an explicit
allocator, insert/lookup/delete) - plus `test_for_map_string_make_lower`,
which asserts the lowering state of the loop/make procedures. 128-bit
arithmetic was differentially checked against the direct emitter over
signed/unsigned division, remainder, modulo, shifts (0/1/63/64/65/127),
multiply, negate and complement (all outputs identical).

**Validation.**

- `src/ir` 33/33 and `src/backend/x64` 66/66 with `ODINC_SSA_VERIFY=1` and
  `ODINC_IR_VERIFY=1` (the pair cases build through `ODINC_BIN`).
- Fuzz 300/0 (seed 42).
- The merged official crypto suite under `-backend:ssa`: PASSED 57,
  `test_argon2id` included.
- Full `tests/run.sh`: e2e 917 passed, 1 failed - only the load-flaky
  `check_bst_under_150ms` timing gate (198 ms on a machine loaded by other
  agents); the export-data differential is OK.
- **Open blocker: the SSA self-host chain** (resolved later: the chain is
  green again and the 128-bit add miscompile is fixed, see M8.65). g1 builds g2 (`-backend:ssa`),
  but g2 segfaults checking even a one-procedure program, so g2 -> g3 and the
  `g2 == g3` comparison cannot run. The SSA compiler at the parent commit
  (before this round) compiles the same program fine, so the regression comes
  from the newly SSA-emitted procedures. Isolation: with `ODINC_SSA_ONLY=
  check_impl` (only `check_impl` SSA, everything else direct) g2 still
  segfaults, and `ODINC_SSA_VERIFY=1` is clean for it, so the fault is a
  semantic miscompile inside `check_impl`'s SSA emission, not an allocation
  invariant and not a callee. It reproduces under both allocators
  (`-ssa-regalloc:spill`) and with `-ssa-passes:off`. The faulting machine
  instruction is a one-byte load whose string/slice base is `{nil, 0}` while
  the loop guard compared a different slice's length (an emit-map lookup
  places it in `check_impl`). Along the way the IR verifier found two real
  lowering bugs in `append` (both fixed here): the allocator-error phi was
  placed after the block's instructions and listed a stale second
  predecessor, and `lower_copy_bytes` built `Add`/`Load`/`Store` with
  mismatched operand types. The IR verifier now reports only
  type-mismatched stores into `alloca_raw` slots (untyped but correctly
  sized) for `check_impl`.

- **Differential**: the 26 cases of `src/ir/lower_test.odin` (the same list
  the IR interpreter validates) are compiled with `-backend:ssa` under both
  `-ssa-regalloc:linear` and `-ssa-regalloc:spill` and compared against both
  the interpreter and the direct emitter: identical exit codes, every case
  fully SSA-emitted (zero fallbacks). Across the corpus linear scan keeps 290
  of 300 vregs in registers with 0 spills (7 coalesced moves); the reference
  spills all 300. The test asserts the strict improvement, so it cannot pass
  vacuously.
- **Full e2e under `ODINC_BACKEND=ssa`**: 471 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.
- **Full suite (default backend)**: 474 e2e passed, the bst timing gate is
  load-flaky on shared machines (1 failure under load); unit packages green
  except the pre-existing `sema.test_check_variadic_errors` failure on main.
- **Stress programs** beyond the 26 cases (8+ int args, 10 float args, mixed
  int/float args, loops with calls, pointer swaps, u8/u32 narrowing, deep
  recursion, 24 simultaneous live values forcing spills): identical exit
  codes with both allocators.
- **Runtime** (best of 5, small programs): fib(30) direct 26 ms, SSA+linear
  19 ms, SSA+spill 28 ms; a call-heavy integer loop direct 90 ms, SSA+linear
  77 ms, SSA+spill 104 ms. Linear scan recovers roughly a quarter to a third
  of the all-spilled overhead and beats the direct emitter here; these are
  not gates.

### M8.11 evidence

The M8.10 finding "the SSA-built compiler crashes compiling programs that
import core:fmt" reproduced at this HEAD for both allocators and both pass
modes, so it was not mem2reg-exposed. The root cause is in the post-allocation
peepholes (linear scan only, which is why `-ssa-regalloc:spill` looked clean):

- `ra_peephole_normalize` and `ra_peephole_cmp_jcc` installed their rewritten
  instruction slice and then freed it: `defer delete(fn.insts)` reads
  `fn.insts` at scope exit, after `fn.insts = out`. Every linear-scan
  procedure was encoded from freed memory; whether the stale bytes were
  still intact was a matter of allocation luck, so symptoms moved between
  builds (wrong type errors in sema, then wrong casts).
- The same two passes carried per-register facts and the pending
  compare/branch across `Label`s, where another predecessor can enter with
  different flags or a different extension state.

Evidence: `odinc build cmd/odinc/main.odin -backend:ssa` (linear scan, passes
on) now produces a compiler that builds and runs fmt-importing programs
(`fmt.println` prints and exits 0); it also self-hosts (an SSA-built compiler
building itself with `-backend:ssa`) and the second generation passes the
`src/ir` differential corpus with the same results as the baseline binary.
`ODINC_DEBUG_SSA_VERIFY=1` and `ODINC_DEBUG_IR_VERIFY=1` on the self-host build report no
allocation failures and no verifier failure after mem2reg. A mem2reg-only
pipeline (temporary local switch, not committed) also passes the whole e2e
suite apart from the pre-existing failures below, so no mem2reg defect is
currently reproducible.

Also in this round: string/slice/complex comparisons fall back to the direct
emitter again (the 2-word `ICmp` compares the data pointer and length, not the
contents - a string equality in a `#force_inline` helper had made every
keyword in `src/lexer` compare as an identifier), and the production parser no
longer reads a `(` on the next line as a type argument list (`x: Token`
followed by a parenthesized statement used to parse as `Token(...)`).

Remaining, pre-existing on main and not from this round: a variadic-call
segfault under SSA (`internal_variadic_procedures`), the incremental-daemon
tests under SSA (the daemon is intentionally bypassed), and the load-flaky bst
timing gate. `pair_bitset128` was re-checked at this HEAD: direct, linear and
spill all exit 15, so the earlier exit 11 vs 15 observation is not
reproducible (see M8.12).

### M8.16 evidence

**Aggregate equality / content compare.** `lower_deep_eq` emits an early-exit
compare CFG (one shared fail block) over the same semantics as the direct
emitter's `emit_deep_eq`: struct fields, counted array/slice element loops,
union tag dispatch plus active-variant payload, complex128 numeric components,
IEEE float equality, and word equality for bit sets/any/i128/u128. Distinct
types resolve to their base before layout. `nil` of an aggregate type is a
zeroed temp; union construction (`U(x)`) stores the payload and tag into a
zeroed padded temp and handles `#shared_nil` nil sources.

**String ordering** is a lexicographic element loop (u8/u16 element stride,
unsigned comparisons, shorter prefix first) returning the requested predicate.

**Interpreter** now covers pair values (`Pair_Int`/`Pair_Float` load/store,
`Make_Pair`, `Pair_Lo`/`Pair_Hi`, pair `ICmp` incl. ordered lexicographic and
bit-set subset rules), `Blit`/`Mem_Zero`, string literal pooling, aggregate
parameters (`param_dsts` copy on the entry alloca), small aggregate call
returns (copied into a caller temp), and aggregate variables/fields.

**R11/XMM15 reclaimed.** Parallel-move cycle breaking now uses an 8-byte frame
temp reserved by the linear allocator (prologue, phi/argument groups and
boundary moves); the clobber model no longer marks parallel-move groups, and
the encoder's concrete Mov paths preserve rax. R11/XMM15 are back in the
allocatable lists, with a unit test that 16 live GP/FP values use R11/XMM15.
The m_instr_scratch model still covers the fixed scratch registers of every
instruction sequence; boundary moves are register-scratch-free now, closing
the M8.15 gap.

**Defer and or-return** lowering follows the direct emitter's scope/defer-mark
rules (LIFO defer stack, cleanup on normal exit, return, break, continue,
fallthrough; compile-time truncation on already-terminated paths). `or_return`
/`or_break` / `or_continue` handle single- and multi-return calls, bool
inverted errors, zero/nil error values (including union tags and pair
headers), union boxing, named-result stores for defers, and defers on the
error edge.

Evidence:

- **Differential**: `src/ir` has 32 unit test functions, 43 interpreter
  cases and 22 pair programs; all pass with `ODINC_DEBUG_SSA_VERIFY=1` and
  `ODINC_DEBUG_IR_VERIFY=1`, including the new `agg_struct_array_eq`,
  `agg_union_eq`, `agg_params_returns`, `agg_blit_copy`, `string_order`,
  `pair_string_ops`, `agg_shared_nil`, `defer_scopes` and
  `or_return_basic` cases (direct/linear/linear-no-passes/spill all agree,
  zero fallbacks on every interpreter case). `src/backend/x64` has 56 unit
  tests including `test_resolve_moves_frame_scratch` and
  `test_r11_xmm15_allocatable`.
- **Fuzz**: 300 random scalar programs (seed 42) agree across direct/linear/
  spill with the verifier on (0 disagreements).
- **Self-host**: an odinc built with `-backend:ssa` rebuilds itself and the
  resulting compiler passes the whole `src/ir` corpus (32/32 test functions,
  including the new interpreter cases) as `ODINC_BIN`.
- **Coverage**: bst build under `-backend:ssa`: 58 -> 63 emitted / 386 -> 381
  fell back; self-host odinc build: 474 -> 508 emitted / 2992 -> 2985 fell
  back, 35422 vregs with linear scan.
- **Instructions** (`perf stat -e instructions:u`, before = M8.15 95bbfcf):
  call_heavy 180.0M -> 180.0M, fib30 75.39M -> 75.39M, pressure_loop
  310.0M -> 244.0M (91 -> 29 spilled, 31 -> 114 in registers; the pre-M8.15
  measurement was 239M), pressure_straight 180 -> 183.
- **Suites**: full default suite green (674 e2e passed except the load-flaky
  bst timing gate at 247 ms under parallel test load); full e2e under
  `ODINC_BACKEND=ssa`: 672 passed, 3 failed - only the incremental-daemon
  tests, which are intentionally bypassed under SSA.

### M8.67 evidence

**A dropped `adc` in the ALU encoder's fold path.** Root cause of the M8.66
latent miscompile (the 521-bit primality test wrong under linear scan once
`&Int{}` literals became addressable):

- The ALU encoder folds a spilled operand into the instruction's memory form.
  The trigger for the *first* operand (`inst.a.kind == .Frame`, swapped into
  the commutative memory form) did not exclude `Adc`/`Sbb`, but the fold
  switch has no memory form for them: the instruction was silently dropped,
  keeping only the load of the second operand. The high word of a 2-word add
  (`adc hi, carry_hi, product_hi`) therefore lost its addition (and carry).
- Only the linear scan turns spilled operands into `Frame` ones; the
  all-spilled reference leaves them as `VReg` and reads them through the
  encoder's slot lookup - which is why the reference allocator was correct.
- Isolated repro: with only `internal_int_mul_digit` SSA-emitted
  (`ODINC_DEBUG_SSA_ONLY`), the primality driver loops forever on corrupted
  big-int state; `-ssa-regalloc:spill` returns 42. Instrumenting the
  procedure showed the 128-bit product's high word one below the true value
  with every limb intermediate correct: the low-word add carried (carry-out
  1) and the `adc` never added it.
- Fix: `alu_fold_plan`, a pure helper that encodes the rule "only ops with a
  memory form fold" (`Add/Sub/And/Or/Xor/IMul`); `Adc`/`Sbb` keep both
  operands in registers. Regression:
  `test_alu_fold_plan_never_folds_adc_sbb` in
  `src/backend/x64/ssa_encode_test.odin`.
- With the fix, `&Int{}` addressing is enabled again: the big.Int primality
  driver returns 42 under linear scan, and the corpus gains `literal_lvalue`.

Coverage (`ODINC_DEBUG_SSA`, `ODINC_NO_CACHE=1`): bst 291 emitted of 1147
(unchanged - the literal case does not occur there) and self-host odinc 4015
of 5469. The fix changes generated code, not coverage: the gain is that the
big.Int procedures now emit correctly, and `when_branch_array_len_first_local`
(the 521-bit primality e2e case) passes under `ODINC_BACKEND=ssa` again.

### M8.66 evidence

**Fallback-set reduction, round 3.**

- `x &&= y` / `x ||= y` on bools lower as the direct emitter's test plus
  conditional store: the right side only runs when the old value does not
  already decide the result.
- `byte_swap` is a new `Byte_Swap` IR op: MIR `Bswap` reverses the word's
  bytes within the operand width (`bswap` plus a shift for sub-64-bit widths,
  then normalize); a 2-word value swaps each word and exchanges them; the
  interpreter evaluates it too.
- `or_*` error checks handle aggregate errors (dynamic arrays, maps, structs)
  by testing the header words - the direct emitter's OR test, bounded by the
  object's size.
- A trailing optional error result may be dropped in a multi-target
  declaration/assignment of an `#optional_ok` callee.
- `lower_addr` materializes a temporary for a non-lvalue base (a call
  result), and a never-returning (`-> !`) procedure's fall-off is
  unreachable instead of a lowering failure.
- Failure diagnostics now name the offending type, op or slot (load, store,
  arithmetic, unary, set literal, aggregate literal, multi-return, or_return).

Not kept in this round: addressing a struct/array literal directly
(`&Int{}`). It flips several `core:math/big` procedures to SSA, and the
resulting program miscomputed a 521-bit primality test under the linear-scan
allocator (the all-spilled reference was correct and both verifiers stayed
clean) - a latent allocator defect exposed by more SSA coverage, root-caused
and fixed in M8.67.

Coverage (`ODINC_DEBUG_SSA`, `ODINC_NO_CACHE=1`): bst 286 -> 291 emitted of
1147. Self-host odinc: 4003 -> 4015 emitted (5465 -> 5468 procedures). The
removed groups (self-host plan-phase counts): `byte_swap` 2 -> 0, `LOr`
compound 3 -> 0, aggregate-error checks 5 -> 0, optional-result drops
3 -> 0, `unsupported lvalue: Call` 9 -> 0.

New corpus cases: `byte_swap` (interpreter), `pair_byte_swap`, `lor_compound`.

### M8.65 evidence

**Fallback-set reduction, round 2.** Continued the M8.64 sweep:

- 2-word `shl`/`shr`/`sar` by a runtime count (`sel_pair_shift`), mirroring
  `emit_int128_binary`/`emit_int128_dynamic_shift_slots`: count 0 copies,
  >= 128 gives zero (or the arithmetic sign fill), 64..127 shifts the other
  word, 1..63 cross-shifts.
- Multi-result calls through a procedure value: the signature comes from the
  procedure type (`multi_call_result_types`), and the hidden result buffer,
  or_check and assignment paths all use it.
- A multi-result call used as a single value (`x := clone(...)` and
  `return clone(...)` from a one-result procedure, which sema checks with
  `allow_multi`): the first result is read from the buffer, like the direct
  emitter.
- Explicit allocator arguments for `make`/`new`/`free`/`delete`, including a
  `using` field at a non-zero offset: the allocator's {procedure, data} words
  come from the argument instead of the context.
  `find_using_allocator_offset` moved to `src/types` so both backends share
  it.
- `free`/`delete` produce the allocator's error value (a phi joins the
  skipped and invoked paths), so `err := delete(...)` lowers; the discarded
  INVALID value used to crash the store that consumed it.
- Float pairs (`complex128`) negate component-wise; 2-word multiply stays
  integer-only (complex multiplication falls back).

Coverage (`ODINC_DEBUG_SSA`, `ODINC_NO_CACHE=1`): bst 266 -> 286 emitted of
1147. Self-host odinc: 3877 -> 3933 emitted (5385 -> 5388 procedures; the
compiler source itself changed). Removed groups (self-host plan-phase
counts): explicit-allocator make/free 33 -> 0, 2-word shifts 31 -> 0,
`type_info_of` of a runtime type id 16 -> 0, indirect multi-return assignment
9 -> 0, clone in single-value returns 8 -> 0. The groups already closed in
main by concurrent work (append with spread, `[]Allocator` set literals,
free of map) no longer appear either.

New corpus cases: `pair_shifts`, `pair_float_neg`, `dynamic_type_info`,
`indirect_multi_return`, `single_optional_return`, `explicit_allocator`
(pair differentials).

Verification: `src/ir` 36/36 and `src/backend/x64` 77/77 with
`ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; fuzz 300/0 (seed 42);
the KDF (argon2id) vector passes under `-backend:ssa`; the SSA self-host
chain g1 -> g2 -> g3 has g2 == g3 byte-identical.

The e2e suite under `ODINC_BACKEND=ssa` reports 16 failures that reproduce
identically with a compiler built from f0d0f56 (f16/matrix/quaternion/complex
cases), plus the 13 bypassed incremental/replay/iface/session cases and the
load-flaky bst gate.

### M8.64 evidence

**Fallback-set reduction.** The per-procedure fallback reasons
(`ODINC_SSA_DEBUG`, grouped from the `ssa lower failed:`/`ssa select failed:`
lines) were swept and the largest remaining lowering/selection gaps that do
not need the concurrent map work were closed:

- `count_ones` lowers to a new `Popcount` IR op (MIR `Popcnt`: mask to the
  operand width, `popcnt`, normalize), with interpreter support.
- A multi-result call with an optional trailing result (`#optional_ok` /
  `#optional_allocator_error`, e.g. `x := strings.clone(s)`) is lowered
  through the hidden result buffer and keeps its first result - the direct
  emitter's `single_optional` rule - both as an expression and in a
  one-target declaration/assignment. A call statement whose results are all
  discarded (`write_string(...)` alone) invokes the same buffer ABI.
- One-word bit sets load and store as their storage integer (masked to the
  set's range on every load, like the direct emitter) and `+`/`-`/`&`/`|`/`~`
  are set union/difference/intersection on the word.
- The `context` word type (the runtime's pointer-sized context handle) loads
  and stores as a plain word.
- An aggregate global's value is its address, like a local's - this removed
  every remaining "load of unsupported type".
- `any{data, id}` literals build the header pair directly (`any{x}` boxes
  through the existing any-construction rule), `clear(&dyn)`/`clear(s)`
  zeroes the length word, and `lower_addr` materializes a temporary for a
  non-lvalue base (`f().field`, `[N]T{...}[i]`).
- 2-word `mul` (the low 128 bits; the high half comes from a new `MulHi` MIR
  op) and 2-word `neg` (`~x + 1` with the carry chained) are selected.

Coverage (`ssa emit:` lines under `ODINC_SSA_DEBUG`): bst 207 -> 254 emitted
of 1147 procedures; self-host odinc 3219 -> 3527 emitted (the compiler source
itself grew by 8 procedures from this work; fallbacks 2058 -> 1758). The
remaining top fallbacks are the concurrent map work (make-of-map 102,
for-map 42), append with spread 37, explicit-allocator make/free 32, 2-word
shifts 31, dynamic `type_info_of` 16 and the `[]Allocator` set literals 9.

New corpus cases: `count_ones` (interpreter), `single_optional_call`,
`bitset_load_store`, `pair_mul` (pair differential).

### M8.61 evidence

Walking the comparator upward with the M8.59 frozen repro: entry breakpoints
on the eight active chain layers, logging rsi/rdx/rcx/r8/r9 at each entry.

- At `hodgepodge_parity_swap_five$803`'s entry the comparator is present
  (`rcx = r9 = 0x13096e6`).
- At `hodgepodge_greater$795`'s entry the comparator register (`rsi`) is nil.

So the **first layer receiving nil is greater**, and the value is lost
**inside `parity_swap_five$803`** - not in the layers above it, and not in the
allocator (M8.60). In the corresponding specialization analysable from a
fresh build (`parity_swap_five$136`): the prologue maps the comparator from
RCX into RBX, spills it **once** to slot 184 at MIR 24, reloads it into RSI at
every comparator call, and RBX is reallocated immediately after the spill -
that instance is clean, so the defect must be read from $803's own MIR
(which needs a MIR dump of the frozen build, since the frozen binary only
dumps the program it compiles).
- The instance matching the failing call in the current build
  (`parity_swap_five$813`, RSI reloaded from slot 184 for the 14-word call):
  prologue `RBX <- RCX` for the comparator, one spill to slot 184 at MIR 24,
  no earlier RBX writes, reloads at every call - clean as well.
- Lifting the quarantine on the current tree still fails: the stage-1
  compiler dies with `type id out of range` while building the stage-2
  compiler, so the defect is still present and the quarantine stays.

### M8.60 evidence

Tracing the comparator chain with the M8.59 frozen repro (plus local
prologue-move instrumentation):

- `hodgepodge_greater$805`: `params=3, has_context=true, ctx_reg=0`; the
  comparator is param 2 (v4) with prologue move `R8 <- RSI`. The caller's
  layout for the same call is `arg0 Stack 7 words, arg1 Stack 7 words,
  arg2 Register regs=[1] (RSI), context RDI` - caller and callee **agree**.
- `hodgepodge_parity_swap_five$136`: `params=2, has_context=true`; the
  comparator (procedure type) arrives in RCX (matching the caller's
  `arg1 regs=[3]`), is kept in RBX and spilled **once** to slot 184 at MIR 24,
  then reloaded into RSI at every comparator call. Nothing else writes slot
  184 in the procedure.
- The all-spilled reference allocator (`-ssa-regalloc:spill`) fails the same
  thread test 12/12, so the defect is in the **lowering/selection/encoding**
  path, not in linear scan.
- The caller of the failing `greater` invocation stages `RSI = nil`, i.e. the
  comparator is lost at least one layer above; which layer first sees nil is
  still open.

### M8.59 evidence

**Stable, self-contained repro.** The compiler binary built at M8.56
(indirect calls, no quarantine) crashes deterministically on a frozen input
snapshot:

```
# frozen artifacts (local, not in the repo):
#   /var/tmp/m856_s2map      compiler built at M8.56
#   /var/tmp/m856_s2map.log  its emit map (text base 0x401210)
#   /var/tmp/m859_src        source snapshot of 7b47890 (git archive)
ulimit -s 262144
ODIN_ROOT=<odin> /var/tmp/m856_s2map build /var/tmp/m859_src/cmd/odinc/main.odin     -backend:ssa -o /var/tmp/out
# -> deterministic SIGSEGV
```

**What it shows.** Under gdb: `rip = 0`, `r11 = 0`, and `[rsp] = 0x1588008`
= `hodgepodge_greater$795 + 0x22E`, the indirect comparator call. The
frozen binary's own env-driven dumps (plus a locally rebuilt compiler for the
prologue print) give, for that specialization: `params=3, has_context=true,
ctx_reg=0`, with prologue moves `R8 <- RSI` for the third parameter (the
procedure value) and `R9 <- RDI` for the context. The comparator is expected
in RSI because both aggregate parameters are stack-passed - so the callee's
parameter-to-ABI mapping is correct, and the caller stages `RSI = nil` for
this invocation.

**Conclusion.** The null comparator is a procedure value lost in the sort
network's caller chain (from `Sort_Shared_Call{greatest, &call}` down to the
comparator call), not an overlapping live range (machine verifier clean) and
not a callee-side layout mismatch. The repro makes the value traceable; the
quarantine stays until it is found.

### M8.58 evidence

Attempt to fix the wrong-value staging bug so the stack-aggregate quarantine
could be lifted. It was not fixed; the quarantine remains.

- **Repro hunt failed.** With the quarantine removed, 50 generated variants
  (aggregate argument 24..96 bytes, 0..16 live values across the call, with
  and without a 2-word argument) all ran correctly, and a variant verified in
  the MIR dump to spill the callee vreg itself also ran correctly.
- **Real-crash evidence.** Breaking at the indirect call when the target is
  null, the failing invocation of the sort network's comparator wrapper shows
  the caller staged `rsi = nil`, and the callee vreg is in R8, fed by the
  incoming RSI in the prologue. The ABI puts the first aggregate words in
  RSI, so this is equally consistent with a legitimate zero aggregate word
  and with a wrong parameter-to-vreg mapping; they could not be
  distinguished.
- **Why it is hard to finish:** the sort specialization indices shift with
  every source change (the M8.56 culprit `hodgepodge_greater$795` is
  `$805` after the next merge), so the binary artifacts and the MIR dumps no
  longer line up between attempts. A stable, minimal repro is the
  prerequisite for the next attempt.
- A filtered prologue-move dump was used locally as the debugging aid.

### M8.57 evidence

**Indirect calls re-landed.** A Call through a procedure value selects with
its signature from the procedure type (`types.proc_data`), the callee address
staged in R11 inside the argument parallel group, a `Call_Indirect` MIR op
(`call *reg`), multi-return through the hidden result buffer, and interpreter
support (a procedure value is the procedure index). The `indirect_call`
corpus case (through a local, a copy and a parameter) passes all three SSA
configurations with zero fallbacks, under `ODINC_DEBUG_SSA_VERIFY=1` and
`ODINC_DEBUG_IR_VERIFY=1`.

**Documented limitation (the M8.56 crash, still unfixed).** An indirect call
that passes an aggregate argument on the stack is rejected by `sel_call`
("indirect call with a stack-passed aggregate argument") and the procedure
falls back to the direct emitter. That shape - `hodgepodge_greater$795`'s
comparator call - was the null-callee segfault (`rip=0`, `r11=0`). What the
investigation established: the crashing call is in `hodgepodge_greater$795`;
its callee is a spilled entry parameter; the machine verifier is clean, so it
is a wrong-value staging bug, not an overlapping live range; the `rbp` chain
inside the crashing function is unreliable (its recorded caller address falls
mid-instruction), so caller-side attribution is not trusted; and it does not
reproduce in isolated small programs. The known `test_argon2id` SSA
miscompile at main may be the same family.

**Validation with the limitation.** SSA self-host chain g1 -> g2 -> g3 with
g2 == g3 byte-identical; gen2 passes the src/ir corpus 32/32; coverage 2393
proc(s) emitted / 1502 fell back.

### M8.56 evidence

**Attempt: indirect calls in SSA.** Implemented and tested: a `Call_Indirect`
MIR op (`call *reg`), `sel_call` resolving an indirect callee's signature from
its procedure type (`types.proc_data`: params, returns, `is_contextless`) and
moving the callee address into R11 inside the argument parallel group,
multi-return indirect calls through the hidden result buffer, the peephole
and clobber bookkeeping, and interpreter support (a procedure value is the
procedure index). An `indirect_call` corpus case through a local, a copy and
a parameter passed all three SSA configurations with zero fallbacks and both
verifiers.

**Why it is not enabled.** With indirect calls SSA-emitted,
`hodgepodge_greater$795` - the sort network's comparator wrapper, previously
direct because it contains an indirect call - is now SSA and is
miscompiled: the comparator value is null and the sort calls address 0
(`rip=0`, `r11=0`). `ODINC_DEBUG_SSA_VERIFY=1` is clean over the whole self-build,
so this is a wrong-value bug in argument staging, not an overlapping live
range; it does not reproduce in isolated small programs. The self-host chain
breaks (a stage-2 compiler segfaults building stage 3), and the discipline
requires a green chain, so the change was reverted.

**Consequence for the allocation family.** Indirect calls are representable,
but the procedure-value passing path has a wrong-value bug in SSA-emitted
code that has to be fixed before the wider SSA set is trustworthy. `make`,
`new`, `free` and `append` remain blocked (M8.55).
### Vec128 slice evidence (16-byte SIMD)

**What landed.** `Val_Class.Vec128` is one 16-byte SIMD value held in one XMM
register. The direct emitter keeps SIMD values as memory objects; the SSA
backend now keeps them in the XMM bank the register allocator already has,
with 16-byte spill slots. The `_dq_round_simd128` kind set:

| kind | checked shape | lowering (`src/ir`) | MIR (`src/backend/x64`) |
|---|---|---|---|
| aggregate local init/copy | `v0, v1, v2, v3 := v0, v1, v2, v3` | `Load`/`Store` of a Vec128 alloca | `Load`/`Store`/`Mov` -> `movups` |
| vector add | `simd.add(v0, v1)` | `.Add` | `Vec_Add` -> `paddd` / `addps` / `addpd` |
| vector xor | `simd.bit_xor(v3, v0)` | `.Xor` | `Vec_Xor` -> `pxor` |
| vector shift by a vector | `simd.shl/shr(v, _ROT_16)` | `.Shl`/`.Shr` (`.Sar` for signed lanes) | `Vec_Shl`/`Vec_Shr`/`Vec_Shr_A` -> `pslld`/`psrld`/`psrad`, with the uniform-count fast path and the direct emitter's scalar fallback |
| vector shift by a scalar | `simd.shl(v, 16)` | `.Shl` (count is an Int) | same, `op2 = 1`: the count is broadcast first |
| swizzle/shuffle | `simd.shuffle(v1, v1, 1, 2, 3, 0)` | `Vec_Shuffle` (pshufd form) | `Vec_Shuffle` -> `pshufd` |
| general shuffle | `_mm_alignr_epi8`, `_mm_unpacklo_epi64`, ... | `Vec_Shuffle` (lane table) | memory temps + lane copies |
| float vector arithmetic | `simd.add/mul/div` on `f32x4`/`f64x2` | `.Add`/`.Mul`/`.Quo` | `Vec_Add/Sub/Mul/Div` -> `addps`/`addpd`/... |
| lane extract/replace | `v[i]`, `simd.extract/replace` | temp object + `Elem_Ptr` | `Alloca`/`Store`/`Elem_Ptr`/`Load` |
| lane compare | `simd.lanes_eq(v, w)` | `Vec_Cmp` | `Vec_Cmp` -> `pcmpeq*` (`cmpps`/`cmppd` for float lanes) |
| lane select | `simd.select(mask, a, b)` | `Vec_Select` | `y ^ ((x ^ y) & mask)` from `Vec_Xor`/`Vec_And`/`Mov` |
| horizontal reduce | `simd.reduce_or/min/max/...` | `Vec_Reduce` | `Vec_Reduce` -> shift-fold or scalar lane walk |
| multi-return | `return v0, v1, v2, v3` | stores into the hidden result buffer | `Store` -> `movups` |

Also covered on the way: vector literals, SIMD indexing (`v[i]`), SIMD
transmutes, and 16-byte SIMD parameters/results (SysV SSE + SSEUP is one whole
XMM register).

**What flipped.** Merged crypto suite SSA coverage moves from 1013 emitted /
678 fell back to **1036 / 655** (deterministic across runs): 23 procedures are
newly SSA-emitted - the AES-NI/SHA-NI vector helpers `_mm_xor_si128`,
`_mm_shuffle_epi32$176/180/182`, `_mm_slli_epi64$192-195`,
`_mm_srli_epi64$189-191`, `aesenc`, `expand_step128/192a/192b/256b$file4`,
`reduce_f128$file1`, `sl_256$file1`, `absorb_hw`, `init_hw`, `rcon$file0`,
`bc_final$file2` - and four anonymous literal procedures were renamed.
`_dq_round_simd128` no longer reports a lowering failure, but it is
`#force_inline` and inlined at every call site, so it has no standalone
`ssa emit:` line in the suite; the e2e `vec128_ssa` case replicates its exact
kind set in callable procedures and asserts they are SSA-emitted.

**Instruction counts.** The deterministic crypto bench (`det.odin`, sha256 +
chacha20 + poly1305 + big-int multiply on fixed data) repeats to +-0.00%:
12,428,467,056 -> 12,428,467,016 instructions (no regression). The merged
crypto suite draws random keys, so single runs vary 10-25% (two runs of the
same direct binary: 1449.9 G and 1197.0 G); SSA single runs were 921.3 G
before and 1239.7 G after, which is inside that noise.

**Correctness.** Crypto suite under `-backend:ssa`: FAILED 1 of 57
(`test_argon2id`, the recorded pre-existing miscompile) both before and
after; direct 57/57. e2e: 919 passed, 1 failed (the load-flaky bst timing
gate at 265 ms under load 10 - the base compiler measures the same ~230 ms
under the same load). Fuzz 300/0. `src/ir` 32/32 and `src/backend/x64` 63/63
with `ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1`. Direct self-host chain
d1 -> d2 -> d3 with d2 == d3 byte-identical, and gen2 passes the `src/ir`
corpus 32/32 and the x64 backend tests 63/63. The SSA self-host chain still
crashes in `apply_parser_arg` (pre-existing: the base compiler's g1 crashes
identically at main 6a285e2).

**Follow-up: general shuffles, scalar counts, float lanes.** After the slice
was merged, the remaining Vec128 gaps were filled one kind at a time and
measured against the merged crypto program (baseline at that main: 1037
emitted / 654 fell back):

| kind | merged crypto coverage | deterministic bench |
|---|---|---|
| general (multi-source, sub-dword) shuffle | +6 (1043/648) | 12,428,469,155 -> 12,428,467,417 |
| byte-lane shift widths | 0 (the two affected procedures are inlined away) | unchanged |
| scalar shift count (`simd.shl(v, n)`) | 0 (not used by the program) | unchanged |
| float vector add/sub/mul/div | 0 (not used by the program) | unchanged |
| lane extract/replace | 0 (`_mm_extract_epi32` is inlined away) | unchanged |
| lane compare/select/reduce | +2 (1045/646): `bytes.index_byte`, `bytes.last_index_byte` | unchanged |

The general shuffle and the compare/select/reduce family flip procedures in
the crypto program; both expand to MIR ops that already existed (the shuffle
to memory temps and lane copies, the reduce to a shift fold or a scalar walk).
The remaining kinds are validated by `tests/e2e.sh`'s `vec128_ssa` case (each
against a scalar reference under both backends) and by direct differential
probes. Vectors wider than 16 bytes remain blocked on procedures that also
need foreign VAES intrinsics (`llvm_aesenc_256` and friends), which the SSA
backend rejects regardless of vector width.

### M8.55 evidence

**Demotion list.** With `ssa plan: demote` naming the demoting callee, a full
self-build log has **zero demote lines**: under the wider rule no procedure is
demoted because of a callee. The huge-frame procedures are rejected by their
own lowering:

| procedure | frame (bytes) | unsupported kinds |
|---|---|---|
| check_expr_impl | 306,040 | Append, Free, Make |
| check_impl | 288,832 | Make |
| const_eval_expr | 135,672 | Append, Free, Make, New_Alloc |
| check_stmt | 83,472 | Append, Free, Make, New_Alloc |

**Remaining kinds** (`ODINC_DEBUG_IR_COLLECT=1` over the whole compiler): Append
600, Make 471, Free 306, New_Alloc 46, Mem_Move 2, Or_Else 1. `cap`,
`to_cstring` and `pop` are lowered; `pop` needs a dynamic array, which cannot
be built in the corpus without the allocation family, so it has no
standalone test and is covered by the self-host chain.

**Why the allocation family is fundamental.** `make`, `append`, `free` and
`new` all lower to an invocation of `context.allocator.procedure`. In the SSA
pipeline that is an indirect call, which `sel_call` rejects ("indirect
call"); the runtime `make_*` helpers are direct calls but would need
reachability roots, the allocator and caller-location arguments, and the
aggregate/multi-return ABI. Closing it is a design-sized change to the call
lowering, not a missing instruction.

**Frames.** The worst direct frames are unchanged (same procedures, still
direct), so the self-build still needs `ulimit -s 262144`.

### M8.54 evidence

**Why the huge-frame procedures are not SSA.** It is not the context rule:
under the wider rule the plan demotes nobody for context reasons. They fail
IR lowering on allocation expressions:

| procedure | frame (bytes) | unsupported kinds |
|---|---|---|
| check_expr_impl | 309,400 | Append, Free, Make |
| check_impl | 283,952 | Make |
| const_eval_expr | 134,496 | Append, Free, Make, New_Alloc |
| check_stmt | 81,568 | Append, Free, Make, New_Alloc |

`ODINC_DEBUG_IR_COLLECT=1` (a new diagnostic that records unsupported kinds and
lowers them as Undef instead of failing) over the whole compiler gives the
complete gap list: Append 599, Make 469, Free 306, New_Alloc 46, To_CString
10, Pop 10, Mem_Move 2, Cap 2, Or_Else 1. Getting the huge procedures onto
SSA needs the allocation family: each of these lowers to an allocator
invocation (an indirect call, which the selector rejects with "indirect
call") or to a runtime helper (which needs reachability plumbing, the
allocator/location arguments and the multi-return ABI). That is a project,
not a patch; the plan-time demotion itself is already the wider rule.

**Landed**: `Cap` (fixed arrays, dynamic arrays including fixed capacity) and
`To_CString` (same-encoding string to cstring) lowering, the
`ODINC_DEBUG_IR_COLLECT` diagnostic, and a `ssa plan: demote` diagnostic naming the
demoting callee.

**Validation** (the allocation procedures are still direct, so the self-build
still needs `ulimit -s 262144`): SSA self-host chain g1 -> g2 -> g3 with g2
== g3 byte-identical; gen2 passes the src/ir corpus 32/32; src/ir 32/32 with
`ODINC_DEBUG_SSA_VERIFY=1` and `ODINC_DEBUG_IR_VERIFY=1`; SSA coverage 2397 proc(s)
emitted / 1493 fell back; fuzz 300/0.

### M8.53 evidence

**Goal**: shrink `check_expr_impl`'s direct-emitted frame (309,400 bytes,
recursive) so the SSA self-build fits the default 8 MB stack.

**Measured breakdown** (`ODINC_DEBUG_FRAME=1`, fixed locals + aggregate
temps): `check_expr_impl` 309,400 = 34,648 + 274,752; `check_impl` 283,952 =
32,144 + 251,808; `const_eval_expr` 134,496; `compute_ast_reachable` 91,816.
Temporaries dominate (~89%).

**Prototype**: statement-scoped reuse (`emit_stmt` saves the frame watermark
and releases its temps at the end; the prologue reserves the peak) with
escapes pinned. With a conservative pin of every aggregate expression that
allocated, the self-host chains (direct d1 == d2 and SSA s1 -> s2 -> s3 with
s2 == s3, gen2 passing the src/ir corpus 32/32) all run at the default 8 MB
limit, and `check_expr_impl` drops to 234,376 (129,488 with an additional
"only pin if the expression allocated" refinement).

**Why it is not enabled**: a thread-heavy test (the `test` runner over
`core:testing`/`core:thread`/`core:sync`) built with the reuse either hangs
(lost futex wakeup) or dies with SIGSEGV in the runner, 100% of runs; the
same test built without reuse is 10/10 clean, and the reference compiler's
build of the equivalent test is 10/10 clean too. Pinning at every frame
address materialization (`lea`, the only way an address enters a register)
still fails, and delta-debugging the per-procedure reuse switch converges to
a large set of thread/sync/channel primitives, so the escapes are not one
localizable site. The direct emitter has no value-lifetime information, and
a temporary's address can be kept in a local, a heap object or another
thread's data; making the reuse sound needs a real escape analysis, which is
a design change, not a patch.

**Kept**: `ODINC_DEBUG_FRAME=1` prints each procedure's final frame size.

### M8.52 evidence

**Exact symbolization.** The dynamic linker now prints
`link layout: text starts at vaddr 0x... (module offset 0)` under
`ODINC_DEBUG_SSA`, alongside the per-procedure emit map. Module offset 0 is
not the ELF entry: the entry points at the 33-byte start stub before the
text. For the analyzed binary the text base was `0x401210 = entry + 0x30`;
with base `0x1210` every one of the 3946 logged procedures lands exactly on
a `push %rbp; mov %rsp,%rbp`.

**Two linear-scan bugs fixed** (both `src/backend/x64/ssa_regalloc.odin`):

1. *Entry parallel copy* (the `mip.odin` crash). The prologue moves are one
   parallel group reading the incoming ABI registers, but a dead entry
   parameter had the empty interval `[0,0)` and expired exactly at position
   0, so it and the live context parameter could share a register. The group
   emitted `RDI <- R8` (the dead `eq` parameter over the context) before the
   body stored the context, and `new_node` then called the garbage context
   value as its allocator procedure. Fix: entry ABI sources (params, hidden
   result pointer) keep at least `[0,1)`.
2. *Cycle-breaking save type.* `resolve_moves` saved a register to the
   scratch location with the type of the move that WRITES that register, but
   the register holds the value the move's READERS expect: a `u32` writer
   normalized a saved context pointer to 32 bits (`mov %eax,%eax`) and
   `icmp` passed the truncated address on. Fix: the save uses the type of a
   remaining reader.

Unit regressions: `test_linear_entry_params_never_share_a_register` and
`test_resolve_moves_cycle_save_type` - both fail without the fixes and pass
with them.

**Chain and coverage (wider rule on).** g1 -> g2 -> g3 with g2 and g3
byte-identical; gen2 passes the src/ir corpus (32/32). bst: 215 proc(s)
emitted, 229 fell back. Self-host: 2485 emitted, 1421 fell back. One
separate pre-existing limit: `check_expr_impl`'s direct frame is 0x4b7d0
bytes and it recurses, so the self-build needs a larger stack
(`ulimit -s 262144`); that is frame-size, not allocator, work.

Suite: e2e 770 passed, 1 failed (the load-flaky bst timing gate; best of 8
runs 138 ms at load average 9); fuzz 300/0; src/ir 32/32 with
`ODINC_DEBUG_SSA_VERIFY=1` and `ODINC_DEBUG_IR_VERIFY=1`.

### M8.51 evidence

- `emit: NAME @offset` is now logged for **every** emitted procedure (direct
  ones too, under `ODINC_DEBUG_SSA`), so the procedure list is complete.
- The base is still not settled: mapping module offsets onto the binary with
  `base = ELF entry` (0x4011e0) puts `new_node`'s start in the middle of a
  block-copy sequence (the next function prologue is 48 bytes later), and
  `main`'s offset likewise lands mid-function. So the emitted code offsets
  are not `vaddr - entry`; the text section's start must be printed by the
  linker/emit to convert offsets to addresses exactly.
- The earlier frame readings (caller `ast_field_value`, faulting `new_node`)
  were derived with that unverified base and must be treated as provisional
  until the base is known.
- Not fixed.

**State kept**: the per-procedure emit map, the layout dump, the
slot-definite-assignment verifier, the segment dump, the tooling, the bool
cast fixes, the call-graph debug dump, the narrow call-graph rule and
`ODINC_PARSE_WORKERS`.

### M8.50 evidence

`ast_field_value`'s post-alloc MIR under the wider rule (20 instructions) and
the `new_node` layout:

```
call __pkg39$new_node: has_out=false ctx_reg=0 sret=false multi_out=false
  arg 0 (f)     kind=Register regs=[1]   // RSI
  arg 1 (kind)  kind=Register regs=[2]   // RDX
  arg 2 (begin) kind=Register regs=[3]   // RCX
...
  4 lea gp6, gp6, 8 ; 5 load gp6      // p.out -> RSI
  6 lea gp7, gp3, 24 ; 7 load gp7     // field.begin -> RCX
  8 load gp8, gp8                    // context -> RDI
  9 mov gp2, 29                      // kind -> RDX
 10 mov gp1, gp7 ; 11 mov gp7, gp8 ; 12 call
```

The group realizes the layout exactly (RDI context, RSI f, RDX kind, RCX
begin), so the call setup at the confirmed crash caller is **correct**: the
garbage context is already bad when it arrives at `ast_field_value`, and the
chain has to be followed further up. Not fixed.

**State kept**: the layout dump, the slot-definite-assignment verifier, the
segment dump, the tooling, the bool cast fixes, the call-graph debug dump,
the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.49 evidence

- The address mapping was verified: module offset 0 is the ELF entry
  (0x4011e0 for this build), so an emitted procedure's code address is
  `entry + module_offset`.
- At the crash (`mip.odin`, single-threaded, ASLR off): `[rsp]` is a return
  address into the faulting function and `[rbp+8]` is its caller. The caller
  maps to `ast_field_value` (SSA-emitted, 142 bytes into its span) -
  independently confirming the M8.26 prefix bisect's first hit.
- The breakpoint at the `expect_token` call site in `parse_asm_operand` (MIR
  1148, computed through the offsets log) is **not reached** before the
  crash in this repro, so that chain attribution (M8.46-48) is not
  corroborated: the crash path goes through `ast_field_value`.
- The faulting function lies in the `single_list`..`token_of_node` region,
  where direct procedures interleave with SSA ones, so its exact name is not
  established from the emit list alone.
- Not fixed.

**State kept**: the layout dump, the slot-definite-assignment verifier, the
segment dump, the tooling, the bool cast fixes, the call-graph debug dump,
the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.48 evidence

New `ODINC_DEBUG_SSA_DUMP_LAYOUT` prints each call's ABI decision (kind, word
registers, stack offset per argument, context register).

For the `expect_token` call in `parse_asm_operand`:

```
call __pkg39$expect_token: has_out=true ctx_reg=1 sret=false multi_out=true
  arg 0 kind=Register words=1 regs=[2,0] stack_off=0   // p    -> RDX
  arg 1 kind=Register words=1 regs=[3,0] stack_off=0   // kind -> RCX
```

Together with the hidden result buffer in RDI and the context in RSI, the
observed group (`RDX <- RBX`, `RCX <- 67`, `RDI <- buffer`) realizes the
layout exactly - the call setup is **correct**, and my earlier reading that
`RCX` was not an ABI argument register was wrong (it is arg 1 here because
the hidden buffer and the context take the first two registers).

So the garbage `Token` is what `expect_token` reads from the parser state
(`p.tok` and friends): the corruption is earlier in the parser/lexer
pipeline of the SSA-built compiler. Not fixed.

**State kept**: the layout dump, the slot-definite-assignment verifier, the
segment dump, the tooling, the bool cast fixes, the call-graph debug dump,
the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.47 evidence

- Callee `1973` (the call at MIR 1148 whose 32-byte result buffer fills the `open` Token temp in `parse_asm_operand`) is `__pkg39$expect_token`.
- It has a call-graph entry (it was selected OK at plan time) but **no `ssa emit` line** in the wider-rule debug log, and under the narrow rule `ODINC_DEBUG_SSA_DUMP_PROC=expect_token` produces no MIR dump: it is not SSA-emitted. Its body is direct code (correct by construction), so the Token it writes is produced by the direct emitter.
- Therefore the corruption is in the SSA caller's argument setup for that call (the result buffer address or the arguments feeding it) or in the parser state the Token is derived from - not in the Token construction itself.
- Not fixed.

**State kept**: the slot-definite-assignment verifier, the segment dump, the
tooling, the bool cast fixes, the call-graph debug dump, the narrow
call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.46 evidence

Dumping `parse_asm_operand`'s MIR under the wider rule
(`ODINC_DEBUG_SSA_DUMP_ALLOC=1 ODINC_DEBUG_SSA_DUMP_PROC=parse_asm_operand`, 1862
instructions) and looking at the only 12-word outgoing call (the
`ast_asm_register_group` call, callee 2025):

- the three 32-byte `Token` aggregates are loaded from their temps with
  `lea ..., imm=0/8/16/24` in order, and stored to `[rsp+0..88]` in order
  (`store_stack` offsets 0,8,16,24 / 32,40,48,56 / 64,72,80,88);
- the interleaved register shuffling only saves aggregate words into temps
  before their source registers are reused, and the register arguments are
  moved afterwards.

So the permuted-word hypothesis at this call site is **refuted**: the outgoing
stack area is correct. The bad `Token` must be built earlier (the temps
`[rbp-200]`, `[rbp-216]`, `[rbp-224]` that feed the call), or the value is
corrupted on a different path. Not fixed.

**State kept**: the slot-definite-assignment verifier, the segment dump, the
tooling, the bool cast fixes, the call-graph debug dump, the narrow
call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.45 evidence

**A definite-assignment verifier for frame slots** (`vr_check_slot_defs`,
under `ODINC_DEBUG_SSA_VERIFY`): a forward must-analysis over the CFG checks that
every read of a slot word is preceded by a write of that word on every path
- the property liveness alone cannot express.

Results:

| build | result |
|---|---|
| `src/ir` corpus (both allocators) | clean |
| whole compiler, narrow rule | clean |
| whole compiler, wider rule | clean |

So no slot is read before it is written: the garbage in `[rbp-0x98]` is a
*wrong value written*, not a missing write - consistent with the earlier
store log (the entry store writes the incoming argument). The remaining
concrete hypothesis is that an aggregate argument temp is loaded with
permuted words before being stored to the outgoing stack area (the skeleton
diff checks the store offsets, not the sources).

Not fixed.

**State kept**: the slot-definite-assignment verifier, the segment dump, the
tooling, the bool cast fixes, the call-graph debug dump, the narrow
call-graph rule and `ODINC_PARSE_WORKERS`.

### M8.44 evidence

New `ODINC_DEBUG_SSA_DUMP_SEGS` (with `ODINC_DEBUG_SSA_DUMP_PROC`) prints, for every MIR
instruction and vreg operand, the covering segment's range, state and
location - the join point with the all-spilled dump.

On `ast_asm_register_group` (wider rule) every operand position is covered;
the only uncovered uses are `Remat` constants (v14/v16/v18, segments ending
before the use) which is benign by design: the rewrite replaces their uses
with immediates, and the machine verifier skips Remat segments for the same
reason. No bank/word anomaly was found either (a 2-word value's two words
always agree in state and bank).

So the per-position segment chain of the parser suspects is consistent; the
miscompile is either in a procedure not yet examined or in a detail this
comparison cannot express (e.g. a boundary move whose source is wrong while
remaining self-consistent). Not fixed.

**State kept**: the segment dump, the tooling, the bool cast fixes, the
slot-overlap assertion, the call-graph debug dump, the narrow call-graph
rule and `ODINC_PARSE_WORKERS`.

### M8.43 evidence

`tools/ssa_mir_diff.sh` now aligns the two dumps' op sequences (LCS) and
compares each matched instruction's operands normalized to (kind, word).

- The shape layer immediately exposes its own limit: the all-spilled dump
  prints **virtual registers** (`V`) while the linear dump prints concrete
  locations (`R`/`S`), so shapes differ everywhere by construction. A
  meaningful shape diff needs the allocator's vreg -> location map, which is
  not part of the dump.
- The skeleton layer (labels, branch/call targets, outgoing stack store
  offsets) remains the working invariant and still matches on the suspects
  (`parse_asm_operand` 592 structural instructions, `ast_asm_register_group`
  2, `is_integer_negative` 45 under the wider rule).
- The earlier `ssa emit` bisect names (`ast_asm_group`, `ast_proc_lit`,
  `ast_field_value`) are not SSA-emitted under the narrow rule, so they were
  not re-checked this round.
- Not fixed.

**State kept**: the tooling, the bool cast fixes, the slot-overlap assertion,
the call-graph debug dump, the narrow call-graph rule and
`ODINC_PARSE_WORKERS`.

### M8.42 evidence

New tooling: `ODINC_DEBUG_SSA_DUMP_PROC=<substring>` narrows the MIR dumps to one
procedure (the dump header now names it), and `tools/ssa_mir_diff.sh
<source> <proc> [flags]` compiles the source under both allocators and diffs
the *structural skeleton* of the procedure - labels, branch and call targets,
and every outgoing stack-argument store offset - which must be identical
between allocators.

Results (compiler source, wider rule where needed):

| procedure | skeleton |
|---|---|
| `parse_asm_operand` | identical (592 structural instructions) |
| `ast_asm_register_group` | identical (2) |
| `is_integer_negative` | identical (45) |

So the control flow, branch targets and outgoing stack stores agree between
linear scan and all-spilled allocation for the prime suspects - the bad value
is in a register/slot *assignment* or an inserted boundary move, not in the
call setup. Not fixed.

**State kept**: the tooling, the bool cast fixes, the slot-overlap assertion,
the call-graph debug dump, the narrow call-graph rule and
`ODINC_PARSE_WORKERS`.

### M8.41 evidence

- Call-graph dump (wide rule, compiler program): `parse_asm_operand` is
  SSA-emitted and calls `ast_asm_register_group` (also SSA-emitted), which
  calls `new_node` (direct-emitted, falls back on `Make`).
- Therefore the garbage `open.pos` is produced by the SSA code of
  `ast_asm_register_group` or by `parse_asm_operand`'s call setup for the
  three 32-byte `Token` stack arguments. `ast_asm_register_group`'s prologue
  copies were verified correct (offsets 80/112/144, four words each), so the
  remaining suspect is the caller's outgoing stack stores for those
  aggregates.
- Inspecting `parse_asm_operand`'s MIR requires dumping one procedure out of
  ~2300 emitted ones; the current dumps are unnamed and all-or-nothing, so
  that step is not done here.
- Not fixed.

**State kept**: the bool cast fixes, the slot-overlap assertion, the
call-graph debug dump, the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

Evidence:

- **Differential**: `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1` and
  `ODINC_DEBUG_IR_VERIFY=1`.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).

### M8.40 evidence

- **Constant integer -> bool casts**: `bool(u32(3))` is rejected like
  `bool(3)` (a constant can never be a bool; only a variable's run-time
  nonzero test converts). A call-graph dump was added under
  `ODINC_DEBUG_SSA` for building call-closed `ODINC_DEBUG_SSA_ONLY` sets.
- **new_node is not SSA-emitted**: it fails lowering on `Make` and is
  direct-emitted, so its frame slot is correct by construction and the
  garbage comes from its caller. The earlier "new_node frame" reasoning is
  therefore superseded: the caller is `ast_asm_register_group`, whose
  aggregate `Token` parameter prologue copy was verified to use valid frame
  offsets (80/112/144, four stack words each), so the garbage `open.pos`
  must come from the Token's ABI words as passed by *its* caller - one level
  further up the parser call chain.
- Not fixed.

**State kept**: the bool cast fixes, the slot-overlap assertion, the
call-graph debug dump, the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

Evidence:

- **Differential**: `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1` and
  `ODINC_DEBUG_IR_VERIFY=1`.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: e2e 747 passed, 1 failed - the load-flaky
  bst timing gate (178 ms under the parallel load); fuzz 300/0.

### M8.39 evidence

- **bool lowering fixed** (M8.38) and validated: `bool(x)` of a typed integer
  is the nonzero test, `bool(3)` of an untyped integer constant is now
  rejected with the oracle's message ("Cannot cast '3' as 'bool' from
  'untyped integer'") for both `bool(3)` and `cast(bool)3`.
- **The wide-rule crash persists after the bool fix** (`mip.odin` still
  exits 139 under a wide-rule gen1), so that bug was not the cause.
- **Per-instruction MIR inspection attempted**: with `ODINC_DEBUG_SSA_ONLY=new_node`
  the function is demoted (its callees do not form an SSA-closed set), so no
  segment dump is produced for it; the inspection needs a call-closed
  procedure set rather than a single name.
- **Slot-overlap is refuted** (M8.38's assertion does not fire in either the
  narrow or wide verifier build).

**State kept**: the bool fixes, the slot-overlap assertion, the narrow
call-graph rule and `ODINC_PARSE_WORKERS`.

Evidence:

- **Differential**: `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1` and
  `ODINC_DEBUG_IR_VERIFY=1`.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: e2e 739 passed, 1 failed - the load-flaky
  bst timing gate (439 ms under the parallel load); fuzz 300/0.

### M8.38 evidence

- **Slot-overlap assertion added** (debug, under `ODINC_DEBUG_SSA_VERIFY`): segments
  sharing a frame slot must not overlap in time. It does not fire across the
  whole compiler build under either the narrow or the wide rule, and the
  wide-rule verifier build is otherwise clean - so a simple slot-reuse
  overlap is refuted as the cause of the stale-slot read.
- **A real lowering bug found on the way**: `bool(x)` of an integer was
  lowered as truncate-to-u8 + reinterpret, so `bool(3)` produced 3 (and
  `!bool(3)` produced 2, which is truthy) instead of 1. It is now the nonzero
  test the direct emitter uses (`test` + `setne`), with float sources testing
  their bit pattern; this fixes the `bool_conversions_map_nil` differential.
- **Still open**: the stale frame slot behind the `new_node` call.

**State kept**: the slot-overlap assertion, the bool fix, the narrow
call-graph rule and `ODINC_PARSE_WORKERS`.

Evidence:

- **Differential**: `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1` and
  `ODINC_DEBUG_IR_VERIFY=1`.
- **Memory**: narrow-rule SSA compiler build completes; all-skipped build
  2.94 GB; direct 0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).

### M8.37 evidence

- The crashing call is `ast_asm_register_group` -> `new_node` at file offset
  `0x4793c7`: `mov $0x1d,%edx` (a valid node kind) is immediately before it,
  and its return address is `0x8793cc`.
- In the callee (`new_node`, entry `0x38cef3`), `%rdx` is stored to
  `[rbp-0x98]` at entry (`0x38cfeb`) and read once for the cell/allocator
  work (`0x38d078`). A store-breakpoint log over the whole run shows the
  crashing invocation reads `0x7ffff7780b67` there - a library-region
  address - although the call site passed 29 and no other store to that
  slot exists in the callee's window.
- That inconsistency points at a frame-slot collision (two vregs sharing a
  slot while both are live) or an allocator liveness error rather than a bad
  argument value; the machine verifier's occupancy sweep does not flag it.
- Not fixed.

**State kept**: the narrow call-graph rule and `ODINC_PARSE_WORKERS`.

Evidence:

- **Memory**: narrow-rule SSA compiler build completes; all-skipped build
  2.94 GB; direct 0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: e2e 739 passed, 1 failed - the load-flaky
  bst timing gate (435 ms under the parallel load); fuzz 300/0.

### M8.36 evidence

- **Deterministic repro.** The parse pool now honors `ODINC_PARSE_WORKERS`
  (default 7, 0 runs it on the calling thread). With 0 the `mip.odin` crash
  still reproduces (exit 139), so it is not thread-dependent and can be
  debugged single-threaded under gdb with ASLR off.
- **Aggregate-parameter lead checked.** Instrumenting the linear prologue's
  aggregate copy shows `ast_asm_register_group`'s three `Token` parameters
  copied with valid frame offsets (80, 112, 144) and four stack words each -
  the "copy silently skipped" hypothesis is refuted for that procedure.
- **Attribution caveat.** Return addresses cannot be mapped to procedure
  names reliably: direct-emitted procedures are interleaved between
  SSA-emitted ones and do not appear in the emit list, so an address inside
  the next direct procedure maps to the preceding SSA name. The earlier
  `ast_asm_register_group`/`ast_asm_clobber` attributions share that
  uncertainty.
- **The slot chain itself is consistent**: the wild `call *%r11` reads a
  straight-line copy of an entry argument, so the garbage arrives from a
  caller; the caller frame's saved return address is not an instruction
  boundary, i.e. the frame is already unwound or reused.

**State kept**: `ODINC_PARSE_WORKERS` (a debugging switch, default
behavior unchanged) and the narrow call-graph rule.

Evidence:

- **Memory**: narrow-rule SSA compiler build completes; all-skipped build
  2.94 GB; direct 0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).

### M8.35 evidence

With M8.34's memory fix, a wide-rule gen1 builds and runs, so the chase was
retried:

- The `src/ir` corpus run with gen1 as `ODINC_BIN` fails on four small
  programs (`map_index_pair`, `map_ops`, `type_info_of`,
  `bool_conversions_map_nil`): gen1 itself segfaults while compiling them.
- A hardware watchpoint on the corrupted slot (gdb, ASLR off) is defeated by
  the worker threads: the crashing thread's stack address is not
  reproducible enough across runs, and the watch fires on unrelated writers
  in another run's layout. A single-threaded build (patching the parse pool)
  was attempted for determinism but the patch does not build cleanly and was
  reverted.
- No fix; the wide rule stays off.

**State kept**: M8.34's pointer-word fix and the narrow call-graph rule.

Evidence:

- **Memory**: narrow-rule SSA compiler build completes; all-skipped build
  2.94 GB; direct 0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite (unchanged tree since M8.34): e2e 735
  passed, 1 failed - the load-flaky bst gate; fuzz 300/0; SSA e2e 724
  passed, 12 failed - all incremental-daemon, emit-replay or interface-cache
  tests, bypassed under the SSA backend; `src/ir` 32/32 with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`.

### M8.34 evidence

**Root cause of the 14 GB peak: synthesized procedure types.** Comparing the
type-info emission state between a direct build and an all-skipped SSA build
(one that skips every SSA-emitted procedure, so no SSA code is in the
binary): `tt.infos` is 6350 in the SSA-path build vs 3383 in the direct one,
while `needed_ti_table` (80), the closure (172) and the table relocations
(17) are identical. The inflation comes from the SSA lowering calling
`types.add_proc_type` for every call site to type its `Proc_Addr` value -
the direct emitter never synthesizes those - and every distinct signature
adds a type-table entry that the type-info emission then expands.

**Fix.** A `Proc_Addr` value only needs a pointer-sized word: the selector
reads the `Proc_Addr` instruction for the callee index and never the value's
type. Lowering now uses `types.RAWPTR`. Effect on the all-skipped build:
13.99 GB -> 2.94 GB peak RSS, `tt.infos` 6350 -> 4807 (the direct build is
3383; the rest are other lowering-created types such as alloca pointers,
which mostly intern to existing entries). The full narrow-rule SSA build now
completes (previously OOM-killed), and the self-host chain works again:
gen1 builds gen2 with `-backend:ssa` and gen2 passes the `src/ir` corpus
(32/32).

The wider call-graph rule is unchanged and still blocked by the allocator
miscompile (a wide-rule gen1 segfaults while building gen2).

Evidence:

- **Memory**: all-skipped SSA build 13.99 GB -> 2.94 GB; direct 0.96 GB; the
  narrow-rule SSA build completes.
- **Self-host**: gen1 -> gen2 -> `src/ir` 32/32 (16 MB stack).
- **Coverage**: bst 140 emitted / 304 fell back; self-host 1044 / 2838.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: e2e 735 passed, 1 failed - the load-flaky
  bst timing gate (210 ms under load); fuzz 300/0. Full e2e under
  `ODINC_BACKEND=ssa`: 724 passed, 12 failed - all of them incremental-daemon,
  emit-replay or interface-cache tests, which are bypassed under the SSA
  backend.

### M8.33 evidence

A fresh skip list was generated from the current build (the `ssa emit` lines
are printed before the OOM, so the list is complete: 1040 SSA procedures
under the narrow rule). The bisect's baseline assertion failed because
skipping *all* of them does not bring the build back to the direct footprint:

- all 1040 skipped: **13.99 GB peak RSS, exit 0** (the build completes, barely);
- pure direct build: **0.96 GB**;
- nothing skipped: OOM-killed at 14 GB.

So the memory is not consumed by the SSA-emitted procedure code - with every
one of them skipped the build still peaks at 14 GB. The remaining difference
to a plain direct build is the SSA plan state (the lowering cache: ~2.4 GB
measured during the plan) plus whatever `finish_module`'s type-info emission
does on top of it. The type-info emission was measured earlier growing from
1.9 GB to 13.5 GB, with a healthy memo and the data buffer still ~1.6 MB, so
the allocation that explodes is neither a blob nor a params array.

That also means the 14 GB is not (only) a symptom of the miscompile: an
SSA-plan-state interaction in the type-info path accounts for it. It is not
fixed here.

**State kept**: the narrow call-graph rule and M8.31's memo guard.

Evidence:

- **Memory**: 14 GB OOM with everything emitted; 13.99 GB with everything
  skipped; 0.96 GB direct; plan phase ~2.4 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: e2e 729 passed, 1 failed - the load-flaky
  bst timing gate (218 ms under load); fuzz 300/0; `src/ir` 32/32 with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`.

### M8.32 evidence

- **The type table matches on small inputs.** Checking `tests/src/bst.odin`
  with the direct compiler and with an SSA-built one both produce 1581
  types, so the ~2x inflation needs the compiler-scale input (a divergence
  only visible in the big program).
- **A capped-type-info build runs at 2 GB.** With a temporary debug budget
  (`ODINC_TI_LIMIT`, 2500 type-info allocations then -1), the SSA-built
  compiler builds in 2.0 GB RSS instead of OOMing at 14 GB. It checks
  `bst.odin` identically to the direct compiler, but segfaults on the
  compiler's own source: truncated type info is not reliable for large
  inputs. The knob was removed again.
- **The plan phase is not the peak.** Dense RSS sampling of the plan loop
  shows ~2.4 GB at procedure 4800 (slow, roughly linear growth), so the
  14 GB is consumed later. A build with the entire (stale) SSA proc list
  skipped still peaked at 12.7 GB, because the skip list cannot cover the
  procedures added since it was generated - so the prefix bisect cannot
  assert a fully-direct baseline and did not converge.

**State kept**: the narrow call-graph rule and M8.31's memo guard.

Evidence:

- **Memory**: 14 GB OOM; direct build 0.96 GB; capped-type-info SSA build 2.0 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite (unchanged tree since M8.31's run);
  `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`.

### M8.31 evidence

**The force_base path is memoized** (`ti_base_offsets`): the base blob of a
named aggregate is emitted at most once and the entry is inserted before the
fields are filled, so a recursive type graph cannot expand without bound
through it. This is hardening: it did not change the measured peak.

**The 14 GB is not a ti_alloc cycle.** With the memo print still on, the
direct build finishes its type-info emission with its last miss at tid 3366
(data ~1 MB), while the SSA-built compiler reaches tid 6310 (data 1.6 MB)
with every miss a new sequential tid and a healthy memo. So the SSA-built
compiler's sema produces about twice as many types as the direct one's -
a behavioral difference caused by the miscompile - and the 12 GB is consumed
inside one procedure type's fill, after its last logged `ti_alloc` (the
params array is 3 entries, the blob 72 bytes). The process is OOM-killed with
the data buffer still at 1.6 MB, i.e. the allocation that explodes is neither
a type-info blob nor a params array.

**State kept**: the narrow call-graph rule; the memo guard.

Evidence:

- **Memory**: 14 GB OOM (data ~1.6 MB, memo ~6310 entries); direct build
  0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: unit packages green, e2e 723 passed, 1
  failed - the load-flaky bst timing gate (163 ms just over the gate under
  the parallel load); `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1`/
  `ODINC_DEBUG_IR_VERIFY=1`. The export-data differential step fails against the
  moved Odin checkout (`core:encoding/hex` mismatch, `core:fmt` interface
  check) - flagged for the parent, unrelated to the SSA backend.

### M8.30 evidence

Instrumenting `ti_alloc` (every memo miss and every `force_base` call, with
the type name and running sizes) on the current tree:

- The memo is healthy: every miss is a new type id in sequence (entries ==
  misses, no repeats) with the data buffer at only ~1.5 MB when the process
  dies at the 14 GB OOM kill. So the memory is consumed inside a single
  type's emission, not by duplicated blobs across the table.
- The last entries logged before the kill are procedure types, ending at
  tid 6155 (`proc`), and 1040 `force_base` calls were logged - the force
  path bypasses the memo by design, which is where a recursive type graph
  can expand without bound.
- **It is not the wider rule**: the same OOM happens with the committed
  narrow rule, and the main worktree's own `bin/odinc` is OOM-killed
  building gen1 with `-backend:ssa` too. It is a regression in main
  (compiler source growth and/or the moved Odin checkout), independent of
  this milestone's work, and it blocks the self-host chain in the current
  tree.

**State kept**: the narrow call-graph rule. The aggregate-parameter lead is
still unconfirmed.

Evidence:

- **Memory**: 14 GB OOM inside `emit_type_info_blobs`, data buffer ~1.5 MB,
  memo entries ~6155; the direct build of the same program is 0.96 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: unit packages green, e2e 723 passed, 1
  failed - the load-flaky bst timing gate (163 ms just over the gate under
  the parallel load); `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1`/
  `ODINC_DEBUG_IR_VERIFY=1`. The export-data differential step fails against the
  moved Odin checkout (`core:encoding/hex` mismatch, `core:fmt` interface
  check) - flagged for the parent, unrelated to the SSA backend.

### M8.29 evidence

**Where the memory goes.** RSS sampled stage by stage (statm, resident pages)
on the wider-rule compiler build: the SSA plan reaches ~1.5 GB, the whole
procedure emit loop stays at ~2.5-2.8 GB, and `finish_module` enters at
1.9 GB. Inside it the type-info emission takes it from 1.9 GB to 13.5 GB
(`emit_type_info_blobs`); the map fixups and section copies add nothing.
The direct build's whole peak is 0.96 GB, so the type-info emission normally
costs a fraction of a GB: the SSA build is duplicating type-info blobs
exponentially, which is what a failed memo lookup in the type-info table does
(the recursive variant graph then expands the same type over and over). That
makes the memory blow-up another symptom of the same miscompile - a
miscompiled procedure in the type-info path - not a separate leak. It also
means fixing the miscompile should bring memory back to normal, so no memory
change beyond M8.28's per-procedure IR release is kept.

**Aggregate-parameter lead.** A 32-byte struct parameter read through its
fields (`use_all`, `use_field`) is correct under SSA in a small program, so
the simple form is ruled out; the `ast_asm_register_group` shape (three
aggregate Token parameters plus the context, field-only reads) is not yet
reproduced in isolation.

Evidence:

- **Memory**: 13.5 GB resident after the type-info blobs (1.9 GB before), ~2.8 GB
  at the end of the procedure loop; the build is OOM-killed at 14 GB.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).
- **Suites**: full default suite: unit packages green, e2e 712 passed, 1
  failed - the load-flaky bst timing gate (278 ms under the parallel load);
  `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`.

### M8.28 evidence

**Back to the crash.** With main's self-check fix merged, gen1 was rebuilt
with the wider rule and the crash traced again: the faulting function's wild
`call *%r11` reads a slot that is a straight-line copy of its third ABI
argument, and the return address on its frame maps to
`parser2.ast_asm_register_group` - the first bisect's answer, now confirmed
independently. Its IR shows aggregate (`Token`) parameter allocas read
through `field_ptr` + `load` (e.g. `open.pos` at offset 16) while the entry
block contains no IR-level initialization: the copy is the machine
prologue's `agg_param_frame_off`/`emit_aggregate_param` job. If that copy is
skipped (the code path that returns 0 when the parameter alloca has no
frame offset), the code reads uninitialized frame memory and passes it on -
matching the observed garbage. That is the current lead; the prologue path
has not been instrumented yet because:

**The wider-rule build no longer fits in memory.** Building the compiler
with the wider rule peaks at ~14 GB RSS (measured with `/usr/bin/time -v`;
the direct build is 0.96 GB), so it is killed on the 14 GB machine. The
lowering cache held every procedure's IR until the module ended; a
per-procedure release after emission (`lower_module_proc_release`) was
added, but the peak is elsewhere (with `ODINC_DEBUG_SSA_ONLY=find_proc` it is
still 13.4 GB, so not the emit stage): the plan phase alone reaches ~2.5 GB
and the remaining growth is not yet located. This is a separate limitation
from the miscompile, and it blocks rebuilding gen1 for the bisect.

**State kept**: the narrow call-graph rule; the chain was last validated at
M8.25.

Evidence:

- **Suites**: full default suite: unit packages green, e2e 712 passed, 1
  failed - the load-flaky bst timing gate (863 ms under the parallel load);
  `src/ir` 32/32 with `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1` after the IR
  release.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664.
- **Instructions**: unchanged (fib30 95.59M, pressure_loop 210.0M,
  call_heavy 180.0M, pressure_straight 160).

### M8.27 evidence

**Tracing the corrupted slot.** In the crashing gen1 binary the wild
`call *%r11` reads r11 from `[rbp-0x110]`, which is written a few instructions
earlier in the same straight-line block from `[rbp-0x98]`, which in turn is
written at function entry from `%rdx` (the third ABI argument). So the slot
discipline inside that function is consistent: the garbage enters as a call
argument. The function itself is direct-emitted (it performs an indirect
allocator call, which the SSA backend does not emit), so its bad input comes
from an SSA-emitted caller - but the caller chain is not recoverable from the
crash (the saved return address slot reads zero, i.e. the frame was already
unwound or tail-called into).

**Environment blocker.** Mid-round the Odin checkout moved and the compiler
can no longer check its own source: `unknown struct type ''` at
`cmd/odinc/main.odin:79` - in this worktree, in the main worktree, and even at
the M8.26 commit, so it is not caused by this round. That blocks rebuilding
gen1, which the bisect needs.

**State kept.** The narrow call-graph rule; the chain was last validated at
M8.25.

Evidence:

- **Suites**: full default suite: unit packages green, e2e 711 passed, 1
  failed - the load-flaky bst timing gate (289 ms under the parallel load).
  Fuzz 300/0.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664 (the
  wider rule would give bst 215 and self-host 2302).
- **Instructions**: fib30 95.59M, pressure_loop 210.0M, call_heavy 180.0M,
  pressure_straight 160 (unchanged).

### M8.26 evidence

**Second linear-scan bug: narrowed, not fixed.** With the wider rule, gen1
miscompiles small programs now, so the repro is cheap: `gen1` (the SSA-built
compiler) exits with signal 11 while building `map_index_pair`, `map_ops`,
`type_info_of` or `bool_conversions_map_nil` (all compile and run under
`bin/odinc`). Running it under gdb shows a jump to an unmapped address with
the return address inside the parser2 code, i.e. a corrupted return address
or function pointer from a wrong-but-valid write. A prefix bisect over the
SSA-emitted procedures converges on one tiny parser2 AST constructor each
time (`ast_asm_group`, `ast_proc_lit`, `ast_field_value`); skipping
`ast_field_value` alone lets gen1 build the repro, but the constructor's IR
(and its MIR) is straightforward and correct-looking, so the marginal
attribution is most likely the demotion cascade of its callers rather than
the constructor itself. The all-spilled allocator passes the whole chain and
`ODINC_DEBUG_SSA_NOSPLIT=1` segfaults, so it stays a linear-scan semantic detail
that the machine verifier does not model.

**Context-copy optimization: does not apply.** The premise (a 112-byte copy
per callee) holds only for `main`: normal procedures use the runtime's
pointer representation (`^Context`, 8 bytes - visible in the lowered IR as
one-word context stores and loads), so there is no copy to elide. An
aliasing implementation (read the caller's context in place when the body
never writes it or takes its address) was written and measured: fib30 stayed
at 95.59M and the other micros were unchanged, so it was not kept. The fib30
regression (75.39M -> 95.59M vs the pre-context number; direct emitter
68.7M) is the cost of threading the context through every call - an extra
argument register and prologue store per call - not a copy.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; `src/backend/x64` 58 unit tests
  pass.
- **Repro**: `gen1 build <map_index_pair>` exits 11; `ODINC_DEBUG_SSA_SKIP=ast_field_value` makes it exit 0 (the built program returns 42).
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664
  (the wider rule would give bst 215 and self-host 2302 once the bug is
  fixed).
- **Instructions**: fib30 95.59M, pressure_loop 210.0M, call_heavy 180.0M,
  pressure_straight 160 (all unchanged by this round's work).
- **Suites**: full default suite: all 11 unit packages green (including the
  LLVM backend tests, adapted to the context-carrying IR), e2e 707 passed, 1
  failed - the load-flaky bst timing gate (256 ms under the parallel load).
  Fuzz 300/0.

### M8.25 evidence

**Live-range fix.** The verifier's case (`v230 is live at 1143 but no
segment covers it`, `sema.type_id_from_name`): a value live-in to a branch
target must be covered from the branch position itself, because the edge
copy that (re)defines it sits in the successor block. The interval
construction extended a start only to the target block's first instruction,
which lies after the branch when the branch is in the middle of a block.
The start now also extends to every `Jcc`/`Jmp` whose target block has the
value live-in. With that, a whole compiler build under
`ODINC_DEBUG_SSA_VERIFY=1` passes with the wider rule enabled, and the fix costs
almost nothing on the micros (the extension stops at the branch, not the
block start; pressure_straight 156 -> 160 instructions, the rest unchanged).

**The wider rule still fails.** With the rule enabled, gen1 now builds gen2,
but gen1 panics while compiling: `is_integer_negative: Unknown integer size`
(a strconv panic from a wrong bit size) - a second, semantic linear-scan bug.
`-ssa-regalloc:spill` passes the whole chain, `ODINC_DEBUG_SSA_NOSPLIT=1`
segfaults instead, and the machine verifier is clean, so the fault is a
semantic allocation detail that the existing checks do not model. The rule
stays at "callee needs no context".

**Context cost.** Context support itself regresses call-heavy code: fib30
75.39M -> 95.59M retired instructions (direct emitter 68.7M), because every
callee copies its 112-byte context in its prologue. A read-only context
could alias the caller's copy instead of copying it (the context is only
written if the body assigns to it) - recorded as next work, not done here.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; `src/backend/x64` 58 unit tests
  pass.
- **Verifier**: `ODINC_DEBUG_SSA_VERIFY=1 ./bin/odinc build cmd/odinc/main.odin
  -backend:ssa` is clean with the wider rule enabled (it panicked at v230
  before the fix).
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664 (the
  wider rule would give bst 215 and self-host 2302 once the remaining
  allocator bug is fixed).
- **Instructions**: fib30 95.59M (the context regression), pressure_loop
  210.0M, call_heavy 180.0M, pressure_straight 160.
- **Suites**: full default suite: unit packages green, e2e 707 passed, 1
  failed - the load-flaky bst timing gate (289 ms under the parallel load).
  Full e2e under `ODINC_BACKEND=ssa`: 701 passed, 7 failed - the
  incremental-daemon and emit-replay tests (intentionally bypassed under
  SSA) and the same bst gate (224 ms). Fuzz 300/0.

### M8.24 evidence

**Context support.** The context is a value every non-contextless procedure
receives as a hidden ABI argument. In this checkout the checked context local
is either the 112-byte `runtime.Context` struct (the ABI passes a pointer to
the caller's copy, which the callee copies) or the runtime's pointer form
(`^Context`, passed by value); the SSA lowering now materializes the local in
both forms, adds the entry parameter (placed in the layout's context
register), initializes it at the entry points through the runtime's
`default_context` (or zeroes it, as the direct emitter does), and appends the
context to every call of a context-taking callee (including the runtime
helper calls in `call_helper`). The selector moves it into the ABI context
register of the call layout. `context` expressions in bodies lower too.

**The wider rule is blocked by a live-range bug.** Allowing an SSA procedure
to call a context-taking callee (the policy rule) raises coverage a lot -
bst 140 -> 215 emitted, self-host 994 -> 2302 - and the full e2e under SSA
and the fuzzer stay green, but the SSA-built compiler then crashes while
building the next generation. The evidence narrows it to the allocator:
building gen1 with `-ssa-regalloc:spill` passes the whole chain, the linear
scan crashes, and `ODINC_DEBUG_SSA_VERIFY=1` names it: in
`sema.type_id_from_name`, `v230 is live at 1143 but no segment covers it`,
where v230 is a two-word value written by parallel groups at 572 and 618 and
whose only segment starts at 1144. A conservative extension of the interval
start over predecessor branches did not change it. The rule therefore stays
at "callee needs no context", and context support is exercised by the procs
that do not hand their context on.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; `src/backend/x64` 56 unit tests
  pass; golden dumps updated for the context prologue.
- **Targeted context programs** (`context` field reads, context passed to
  `fmt.println`, nested calls) agree with the direct emitter under both
  allocators and both verifiers.
- **Coverage**: bst 140 emitted / 304 fell back; self-host 994 / 2664
  (essentially M8.23's numbers - the win needs the wider rule).
- **Instructions**: unchanged this round: pressure_loop 210.0M, fib30
  75.39M, call_heavy 180.0M, pressure_straight 156.
- **Suites**: full default suite: unit packages green, e2e 699 passed, 1
  failed - the load-flaky bst timing gate (261 ms under the parallel load).
  Full e2e under `ODINC_BACKEND=ssa`: 696 passed, 4 failed - the
  incremental-daemon tests (intentionally bypassed under SSA) and the same
  bst gate (168 ms). Fuzz 300/0; the gen1/gen2 self-host chain passes the
  `src/ir` corpus (32/32).

### M8.23 evidence

**Map operations.** Reads emit: `m[k]` (value and address forms), the
`v, ok := m[k]` pair, `k in m` and `len(m)`. Writes do not: `m[k] = v`,
`delete_key`, `clear` and map literals call runtime helpers
(`__dynamic_map_set_without_hash`, `map_erase_dynamic`, `map_clear_dynamic`,
plus make+insert for a literal) that take a context, and an SSA procedure has
no context value to pass, so the call-graph rule demotes their callers
(e.g. `set_str` falls back at plan while `get_str`/`has_str` emit).

**make/append/free/new.** The same wall: their runtime helpers allocate
through the context allocator, so they need a context the SSA backend does not
have. They stay documented per-procedure fallbacks.

**Component.** `real`/`imag` of complex values lower: the pair words of a
complex128 and the two packed f32 halves of a complex64 (bitcast to u64,
shift, truncate to u32, bitcast back). Quaternions, matrices and vectors are
memory objects and still fall back.

**Open issue in main (not SSA).** The compiler can no longer check its own
source: `odinc check cmd/odinc/main.odin` reports
`return count mismatch: procedure returns 2 value(s), got 1` at a synthetic
position (421:1). The main worktree's compiler binary fails identically, so
this is a frontend bug on main, not an SSA one. It blocks this round's
self-host coverage measurement and chain; the last measured self-host
coverage is M8.22's 990 / 2660.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1` (new `complex_components` pair
  case); `src/backend/x64` 56 unit tests pass.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill.
- **Coverage**: bst build under `-backend:ssa`: 140 emitted / 304 fell back
  (unchanged from M8.22; component is used by fmt/math code blocked
  elsewhere).
- **Instructions**: unchanged this round: pressure_loop 210.0M, fib30
  75.39M, call_heavy 180.0M, pressure_straight 156.
- **Suites**: full default suite: all unit packages green, e2e 698 passed,
  1 failed - the load-flaky bst timing gate (it could not be measured under
  the parallel load). Full e2e under `ODINC_BACKEND=ssa`: 695 passed, 4
  failed - the incremental-daemon tests (intentionally bypassed under SSA)
  and the same bst gate at 150 ms.

### M8.22 evidence

**Root cause: `or_index` on a map index result.** For the pair form
`v, ok := m[k]` the checked tree gives the second local an `Index`
expression with `or_index == 1`, and lowering ignored `or_index`, lowering it
as a second *value* lookup. `ok` therefore received the map value: a nonzero
value looked true and a zero value false. That explains every observation of
M8.21: `m[k]` and `_, ok := m[k]` looked correct (their tested values were
nonzero), the failure was layout-sensitive (it depended on whether the value
happened to be zero and on how the pair was split), the MIR was individually
correct (each lookup was right - only which slot fed the second local was
wrong), and the compiler's map-heavy frontend was the only program large
enough to be corrupted reliably. The minimal repro:

```odin
find :: #force_no_inline proc(m: map[string]int, name: string) -> int {
	if id, ok := m[name]; ok { return id }
	return -1
}
main :: proc() -> int {
	m: map[string]int
	m["a"] = 0
	m["b"] = 5
	return find(m, "a") // direct: 0, SSA before the fix: -1
}
```

`lower_expr`'s `.Index` now returns the lookup's found flag when
`or_index == 1`. With that, the builtin-wrapper allowance is safe and is
re-enabled: the SSA-built compiler checks its own source cleanly, gen1 builds
gen2 with `-backend:ssa`, and gen2 passes the `src/ir` corpus. Map indexing,
the pair form, membership, insertion, `delete_key`, `clear` and `len` now
emit.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; `src/backend/x64` 56 unit tests
  pass. The pair-form repros (`w1`-`w5`, `bignamed`) now agree with the
  direct emitter under both allocators.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill (0 disagreements).
- **Self-host**: gen1 (SSA-built) builds gen2 with `-backend:ssa`; gen2
  passes the whole `src/ir` corpus (32/32) as `ODINC_BIN` (16 MB stack).
- **Coverage**: bst build under `-backend:ssa`: 140 emitted / 304 fell back
  (M8.21: 120 / 324). Self-host odinc build: 990 emitted / 2660 fell back
  (M8.21: 884 / 2702), 73679 vregs linear (2335 spilled, 52607 in
  registers, 327 splits).
- **Instructions**: unchanged this round (no allocator change):
  pressure_loop 210.0M, fib30 75.39M, call_heavy 180.0M, pressure_straight
  156.
- **Suites**: full default suite: all unit packages green, e2e 694 passed,
  1 failed - the load-flaky bst timing gate (313 ms under the parallel
  load). Full e2e under `ODINC_BACKEND=ssa`: 691 passed, 4 failed - the
  incremental-daemon tests (intentionally bypassed under SSA) and the same
  bst timing gate (173 ms under load).

### M8.21 evidence

The miscompile is reproducible in a three-procedure program:

```odin
pair :: #force_no_inline proc(m: map[string]int, name: string) -> int {
	idx, ok := m[name]
	if ok { return 100 + idx }
	return 200
}
main :: proc() -> int {
	m: map[string]int
	m["main"] = 0
	return pair(m, "main") // direct: 100, SSA: 200 (ok reported false)
}
```

Only the `idx, ok :=` pair form is affected: `m[k]` alone and `_, ok := m[k]`
alone are correct, and even the pair form varies with the surrounding code
(when the `ok` read is split from the `idx` read by another statement the
result is right), i.e. the failure is layout-sensitive. The same failure
appears with a map field of a struct and with integer keys, and it persists
under `-ssa-regalloc:spill`, with
`-ssa-passes:off`, and with both IR and machine verifiers enabled (they
find nothing). The lowered IR and the allocated MIR were inspected: the
lookup helper call arguments (hidden result buffer, Raw_Map copy on the
stack, map info pointer, key pointer), the slot 0/slot 1 loads and the
branch all look correct, so the fault is below that level (encoding or a
late detail) and is not yet isolated. Valgrind reports no invalid access.

Allowance experiments in the compiler build: rejecting every wrapper call
restores the self-check; allowing only the map helpers, or everything but
the type-info helpers, both keep it broken; wrappers have real bodies
(`map_lookup_dynamic` 7 statements, `copy_slice` 1, ...), so the flag alone
does not separate safe from unsafe calls. Until the root cause is found,
wrapper calls stay rejected: map indexing/membership/insert/delete/clear
fall back per procedure (`len(m)` is a plain header read and is lowered).
`map_index_pair` in the IR tests locks the fallback's correctness.

### M8.20 evidence

**Type info.** A static `type_info_of(T)` becomes a `Type_Info` IR value
selected as a new `Type_Info_Addr` MIR op: a RIP-relative `lea` whose
relocation joins the existing `ti_fixups`, patched after the type info blobs
are emitted (and replayed with the package range by the emit caches, exactly
like a procedure address). The dynamic form (a runtime type id indexing the
table) still falls back.

**Maps.** A Map_Info IR value and MIR `Map_Info_Addr` op materialize the map
info address through the existing map-info fixups; `m[k]`, `k in m`,
`m[k] = v`, `delete_key`, `clear` and `len` lower with the direct emitter's
packed-cell address math. `len(m)` reads the header and is lowered. The other
operations call runtime helpers that are builtin wrapper procedures: making
those calls legal in SSA broke the SSA-built compiler itself (the self-check
reported bogus type errors such as "array length must be a compile-time
constant"; rejecting the wrapper calls restores it, and a package/commit
bisect put the failure at the wrapper allowance, with no invalid memory
access under valgrind). The root cause is not isolated, so wrapper calls stay
rejected and those map operations are per-procedure fallbacks.

**bool and nil headers.** `bool` converts through its one-byte integer
representation (bitcast to u8 then extend), and a map or dynamic array
compares with `nil` through its header's data word.

**make/append/free/new** stay documented per-procedure fallbacks: they are
the direct emitter's inline allocator sequences rather than a helper call.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; new pair cases `map_ops`,
  `type_info_of`, `bool_conversions_map_nil`.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill (0 disagreements).
- **Self-host**: the gen1/gen2 chain passes the whole `src/ir` corpus
  (32/32) as `ODINC_BIN` (16 MB stack).
- **Coverage**: bst build under `-backend:ssa`: 120 emitted / 324 fell back
  (M8.19: 112 / 332). Self-host odinc build: 884 emitted / 2702 fell back
  (M8.19: 849 / 2704), 58519 vregs linear (1692 spilled, 41112 in
  registers, 227 splits).
- **Instructions**: unchanged this round (no allocator change):
  pressure_loop 210.0M, fib30 75.39M, call_heavy 180.0M, pressure_straight
  156.
- **Suites**: full default suite: all unit packages green, e2e 689 passed,
  1 failed - the load-flaky bst timing gate (237 ms under the parallel
  load). Full e2e under `ODINC_BACKEND=ssa`: 687 passed, 3 failed - only
  the incremental-daemon tests, intentionally bypassed under SSA.

### M8.19 evidence

**Context-free callees.** The call-graph fixpoint now accepts a non-SSA
callee when `has_context` is false (see the fallback policy above), instead
of demoting every caller. This is the sound form of the original rule and it
is what widened the emitted set. bst: 98 -> 112 emitted; self-host: 807 ->
849. The wider set exposed latent lowering bugs, each fixed in
`aedc591`:

- bit-set ordering compared the backing words numerically, so `S{.c} >=
  S{.a, .b}` was true; it now uses Odin's subset semantics (bit equality for
  `==`/`!=`, `(x &~ y) == 0` for the orderings), word by word.
- Aggregate operands in arithmetic (array/scalar division in linalg's
  `vector_normalize`) were lowered as scalar operations on addresses; they
  now fail lowering and fall back to the direct emitter's element-wise path.
- Calls to `__builtin$*` procedures were emitted as their zero stub bodies
  (`c_va_start` made `vsnprintf` read a garbage va_list); they now fall back
  - the direct emitter expands them inline.
- Pair zero values were one-word `Const_Int`s, nil/union/pruned-return temps
  were `^u8` allocas and pointer conversions used `Ext`; they are
  `Make_Pair`s, typed allocas and `Bitcast`s now, and a sema-retyped local
  load loads the declared type and reinterprets, so the IR verifier's
  pointee rule holds.
- The verifier names types in its messages and dumps the offending function.

**Sema inliner.** `inline_copy_stmt` left a case's `bound_local` at its zero
value for cases without a binding, so every inlined switch case claimed to
bind local 0 (the SSA lowering defended against it and the direct emitter
wrote the tag through it). It is -1 unless the case really binds, with a
sema test (`39d23f9`).

**Maps, make/append/free/new.** Not lowered. The map operations need the map
info reference (a fixup like type info) plus calls into the map runtime, and
`make`/`append`/`free`/`new` are the direct emitter's large inline sequences;
both remain clean per-procedure fallbacks. The context-free callee rule means
a future helper call would no longer demote its caller by itself.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; `src/backend/x64` 56 unit tests
  and `src/sema` 40 tests (including the new inliner test) pass.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill after fixing the generator to stop emitting `--x`
  (invalid Odin, rejected by every configuration).
- **Self-host**: the gen1/gen2 chain passes the whole `src/ir` corpus
  (32/32) as `ODINC_BIN` (16 MB stack, see the known limits).
- **Coverage**: bst build under `-backend:ssa`: 112 emitted / 332 fell back
  (M8.18: 98 / 346). Self-host odinc build: 849 emitted / 2704 fell back
  (M8.18: 807 / 2737), 55502 vregs linear (1552 spilled, 38978 in
  registers, 207 splits).
- **Instructions**: unchanged this round (no allocator change): pressure_loop
  210.0M, fib30 75.39M, call_heavy 180.0M, pressure_straight 156.
- **Suites**: full default suite: all unit packages green, e2e 676 passed, 1
  failed - the load-flaky bst timing gate (235 ms under the parallel load).
  Full e2e under `ODINC_BACKEND=ssa`: 674 passed, 3 failed - only the
  incremental-daemon tests, intentionally bypassed under SSA.

### M8.18 evidence

**Union/any type switches and assertions.** The type switch tag is the
union's tag field (widened to u64) or the `any` header's type id; sema
already resolves each case to a tag literal, so the chain is an integer
compare per case. Binding copies the payload (blit for memory objects,
address for ref bindings, whole header/union for the default). Type
assertions are the same tag compare plus a payload access, in the aborting
form and as the `v, ok :=` slot pair (the value slot is a branch and phi so
the payload is only read when the tag matches); `any` conversions build the
real `{data, type id}` header (addressable sources alias their address).

**Syscalls** are a new IR instruction: the number and up to six arguments
move into rax/rdi/rsi/rdx/r10/r8/r9 as one parallel group, the encoder emits
`syscall`, and the scratch model declares every ABI register so values live
across it are never assigned there. **#caller_location** builds the
CALLER_LOCATION struct from rodata strings and constants. **Array-to-slice
conversions** (`[]T{a, b}`) and **multi-pointer slicing** (`p[lo:hi]` with
an unknown length, `p[lo:]` as a pointer) lower too.

Two checked-tree findings along the way: the inliner leaves a case's
`bound_local` at zero (not -1) when the case has no binding, so the SSA
lowering treats an invalid bound type as no binding; and `switch` exits of
infinite loops (no predecessors) are dead blocks.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1`; new pair cases
  `type_switch_assert` (union/any switches, payload binding, both assertion
  forms, any boxing), `syscall_basic` (mmap/munmap/getpid through
  `core:sys/linux`), `caller_location`, `multi_pointer_slice`,
  `array_to_slice`. `src/backend/x64` 56 unit tests pass.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill (0 disagreements).
- **Self-host**: `bin/odinc` builds odinc with `-backend:ssa` (gen1), gen1
  builds itself with `-backend:ssa` (gen2), gen2 passes the whole `src/ir`
  corpus (32/32) as `ODINC_BIN`. The SSA-built compiler needs a larger
  stack for this input: it segfaults at the default 8 MB and completes at
  16 MB (measured with `ulimit -s`; 32 and 128 MB also pass). SSA frames are
  larger than direct ones and the compiler recurses deeply.
- **Coverage**: bst build under `-backend:ssa`: 98 emitted / 346 fell back
  (M8.17: 77 / 367). Self-host odinc build: 807 emitted / 2737 fell back
  (M8.17: 747 / 2777), 54709 vregs linear (1548 spilled, 38377 in
  registers, 207 splits).
- **Suites**: full default suite: all unit packages green, e2e 675 passed,
  2 failed - the load-flaky bst timing gate (269 ms under the parallel test
  load) and one transient `atomic_selector_args` compile error
  (`could not read imported file 'base:runtime'`) that compiles and runs
  (exit 42) standalone. Full e2e under `ODINC_BACKEND=ssa`: 674 passed, 3
  failed - only the incremental-daemon tests, intentionally bypassed under
  SSA.
- **Instructions**: unchanged this round (pressure_loop stays at 210.0M,
  fib30 75.39M, call_heavy 180.0M; pressure_straight 156).

### M8.17 evidence

**Split tails stay spilled.** The second chance (re-queueing a split tail so
a later-free register can pick it up) was measured to be a net loss: the
tail's short segments need a restore move at the loop latch. Keeping the
tail in its slot lets its reloads fold into memory operands.
`ODINC_DEBUG_SSA_NOSPLIT=1` now disables splitting entirely (whole-segment
eviction) for A/B measurements. The eviction threshold was re-checked
(victim weight <= current/1, /2, /4): no difference except that /1 is worse
on pressure_straight, so /2 stays.

**More lowering.** Multi-result procedures may return memory-object results
(blit into/out of the hidden buffer slots, union error types through
`or_return`); frontend-pruned empty bodies of multi-result procedures zero
their buffer instead of falling back. `assert`/`panic` abort with the
message (a Trap carrying a Const_Str address; the encoder writes it and
exits 1). `transmute` crosses aggregate/scalar boundaries through a typed
temp. `raw_data`, `abs`, `count_leading_zeros`/`count_trailing_zeros`
(new Clz/Ctz IR instructions), dynamic-array `len`/indexing/slicing, and
bit-set `in`/literals up to 16 bytes (one-word sets through a Bitcast to
their storage integer) lower too. Pair-to-pair conversions and transmutes
retype through a Copy so result-type checks see the target type.

Evidence:

- **Differential**: `src/ir` 32 test functions pass with
  `ODINC_DEBUG_SSA_VERIFY=1`/`ODINC_DEBUG_IR_VERIFY=1` on the new cases
  (`multi_return_aggregate`, `bit_set_abs_raw_data`, `count_zeros`,
  `dynamic_index_slice`, `assert_panic`); `src/backend/x64` 56 unit tests
  pass.
- **Fuzz**: 300 random scalar programs (seed 42) agree across
  direct/linear/spill (0 disagreements).
- **Self-host**: `bin/odinc` builds odinc with `-backend:ssa` (gen1), gen1
  builds itself with `-backend:ssa` (gen2), and gen2 passes the whole
  `src/ir` corpus (32/32) as `ODINC_BIN`.
- **Coverage**: bst build under `-backend:ssa`: 63 -> 77 emitted / 381 ->
  367 fell back. Self-host odinc build: 508 -> 747 emitted / 2985 -> 2777
  fell back, 51989 vregs linear (1432 spilled, 36334 in registers, 188
  splits).
- **Instructions** (`perf stat -e instructions:u`): pressure_loop 244.0M ->
  210.0M (direct 357.0M), pressure_straight 182 -> 156, fib30 75.39M and
  call_heavy 180.0M unchanged. This is below the pre-M8.15 239M.
- **Suites**: full default suite green except the load-flaky bst timing gate
  (195 ms under parallel load; 674 e2e passed, 1 failed); full e2e under
  `ODINC_BACKEND=ssa`: 672 passed, 3 failed - only the incremental-daemon
  tests, intentionally bypassed under SSA.

### M8.15 evidence

**String equality** landed as the IR byte loop recovered from 492da7c (the
M8.14 note suspected the loop shape itself; it was not). Lowering it exposed
three latent encoder/selector bugs, each minimized as a pair differential
case and fixed in its own commit:

- `Lea` with a spilled (Frame) base emitted `lea [rbp-disp]` - the slot
  *address* - instead of loading the pointer from the slot
  (`pair_field_ptr_spilled`). Inlined `text_of` field chains then computed
  token addresses from `&slice` instead of `slice.data`.
- `sel_phi_copies` matched phi incoming values by Cond_Br edge index, so a
  phi block that is the direct else target and lists the branch block once
  got no copy on the else edge (`pair_phi_else_edge`: `nested_at` kept a
  stale value and a plain name was reported as nested). Occurrences are now
  counted first; the edge index only selects when the predecessor appears
  twice.
- Boundary/group `Mov` encodings staged concrete operands through RAX (and
  XMM->XMM copies through RAX in `enc_load_xmm`), clobbering fixed ABI
  registers that neighbouring moves still read (`pair_call_pair_spill`).
  Concrete moves now store/load directly, memory-to-memory moves save RAX
  on the stack, and XMM->XMM staging preserves RAX.
- `#no_bounds_check` was ignored by IR lowering: index/slice lowering
  always emitted trap blocks where the direct emitter suppresses them.
  That was the last self-host blocker (`nested_base_name`'s slice trap).

A distinct-string stride bug in the recovered loop (elem_of a distinct
string is the 16-byte underlying type) is fixed by resolving distincts
first, as `lower_slice_expr` already did.

**Aggregate ABI** (the M8.13 address-only prototype, retried on the fixed
allocator): aggregate locals as padded allocas with the address as value,
word-wise zero init, array indexing with bounds traps, `a[:]`, `len`, whole
aggregate assignment/init via `Blit`, struct/array literals, by-value
parameters (ABI words copied into the parameter alloca; a synthetic entry
parameter plus `param_dsts` carries the destination past the IR verifier),
small returns through register words (caller temps moved out of the return
registers before any scratch-using encoding), sret returns through the
multi-return hidden buffer, and `Blit`/`Mem_Zero` selection as unrolled
word copies (<=256 bytes). Empty-body specializations whose parameter
alloca was DCE'd skip the prologue copy instead of writing frame offset 0.

**Pre-existing SSA segfaults fixed along the way:**

- `internal_variadic_procedures`: string `+` lowered to pair arithmetic
  on {data, len}. It now fails lowering (binary and compound) and falls
  back to the direct emitter's inline concat (`pair_string_concat_fallback`).
- `crc32_hw_matches_bitwise`: `__builtin$` stub procedures (cpuid/xgetbv)
  and simd/matrix procedures no longer lower (their checked bodies are
  synthetic zeros / address-wise vector ops); they fall back to direct.
- A hang/OOM in `resolve_moves` surfaced via `aes_hw_vectors`: when a
  parallel-copy cycle's destination equalled the scratch register
  (R11/XMM15 were allocatable), cycle-breaking looped forever. R11/XMM15
  are now reserved from allocation as documented, and cycle-breaking
  picks a scratch that cannot make the loop spin (panic instead of hang
  if none exists).

Evidence:

- **Differential**: 32 `src/ir` unit tests pass (interpreter cases plus the
  pair program corpus under direct/linear/spill, now including
  `pair_agg_locals`, `pair_agg_params_returns`, `pair_string_concat_fallback`,
  `pair_phi_else_edge`, `pair_field_ptr_spilled`, `pair_call_pair_spill`),
  with `ODINC_DEBUG_SSA_VERIFY=1` and `ODINC_DEBUG_IR_VERIFY=1` spot-checked on the new
  aggregate cases. The restored `tools/ssa_fuzz.py` runs 300 random scalar
  programs (seed 42) with 0 disagreements across direct/linear/spill.
- **Self-host**: a compiler built with `-backend:ssa` now rebuilds itself
  (gen2 exit 0, previously `odinc: index out of bounds` at main) and passes
  the `src/ir` corpus (32/32) when used as `ODINC_BIN`.
- **Coverage**: bst check under `-backend:ssa`: 58 emitted / 386 fell back
  (M8.14: 32/412). Self-host odinc build: 470 / 2990 (M8.14: 349/3100),
  31616 vregs linear.
- **Instructions** (`perf stat -e instructions:u`, base = 653cf9f):
  fib30 linear 75.39M -> 75.39M, call_heavy 180.0M -> 180.0M,
  pressure_straight 177 -> 180, pressure_loop 239.0M -> 310.0M (+30%: the
  reserved R11/XMM15 cost one register each under extreme pressure; spill
  and direct are unchanged). Byte-loop string equality has no micro
  representative here; workloads that hit it previously fell back to direct.
- **Suites**: full default suite green (659 e2e passed; the load-flaky bst
  timing gate failed at 231 ms under parallel load, ~130 ms idle). Full e2e
  under `ODINC_BACKEND=ssa`: 657 passed, 3 failed - only the incremental
  daemon tests, which are intentionally bypassed under SSA (both former
  segfault cases pass).

### M8.14 evidence

**Allocator audit (liveness and slot reuse).** The machine verifier
(`src/backend/x64/ssa_verify.odin`) got three invariants that are computed from
the MIR CFG instead of from the allocator's own intervals:

- *true-liveness coverage*: at every unit boundary, every vreg in the dataflow
  live set is covered by one of its segments and no two live vregs share a
  location word. The per-instruction live sets are recomputed with exact CFG
  semantics (a `Jcc` has both edges; a `Jmp`/`Ret` in the middle of a block
  does not fall through), so an interval construction that
  under-approximates liveness is caught even though the interval overlap sweep
  would accept it.
- *boundary dominance*: every use is dominated by the last location-changing
  boundary before it (a reload may not read a slot whose store is not
  guaranteed to have executed).
- *def at a boundary*: a def at a position where a segment ends and the next
  starts must map to the starting segment. `ra_map_operand` prefers the ending
  segment for defs (inclusive end); if that happened, the new value would be
  written to the old location while the boundary moves copy the old value
  forward.

The true-liveness oracle found no under-approximation on the self-host build
(after accepting one half-open back-edge boundary: a loop-carried value's
interval ends exactly at the latch boundary and is still read at the header,
which the same segment covers). The boundary-dominance check found a real
hole:

- `ra_split_victim`'s same-block rule compared the store position with the
  *first use at or after* it. When that use is the split point's own
  parallel-move source (`u == p`), the comparison is vacuous. The spill tail
  then spans the value's whole remaining interval, and a later read in a block
  the store does not dominate reads the slot before it has been written.
- Concrete case (self-host, `target_os_from_string`): the string parameter
  `v0` is split at a phi-copy group; the tail lives in a slot from the group
  on; a `Jcc` target block reads `v0` from the slot on a path that never
  executes the store. The interval overlap sweep accepts it (the ranges do
  not overlap), and the SSA-built compiler later corrupts a string pointer.
- Fix: splits compute dominators (Cooper-Harvey-Kennedy over reverse
  postorder, on demand, cached in `Ra_Liveness`) and decline a split when any
  read of the tail is not dominated by the store block.

Evidence:

- 54 x64 unit tests pass, including a new one that hand-builds an allocation
  with an undominated spill store and asserts the verifier rejects it.
- `ODINC_DEBUG_SSA_VERIFY=1` on the full self-host build reports no allocation
  failures; the same run fails on the pre-fix tree at `target_os_from_string`
  (`v0 use ... is not dominated by its last boundary`).
- The SSA-built compiler no longer segfaults in the parser's string-compare
  loop. Rebuilding itself with `-backend:ssa` now ends with the same
  `odinc: index out of bounds` that an SSA compiler built from main produces:
  the SSA self-host already fails at main (independent of this round), and
  the string-pointer corruption is gone.
- Allocation stats on the self-host build: splits 11 -> 8, spilled 142 ->
  152 (the three declined splits spill instead); 288 procs emitted, 3141
  fell back, 11538 vregs, 7222 in registers.
- Full suite (default backend): every unit package green except the
  pre-existing `src/ir` pair differential failure for `pair_string_eq` (string
  equality is not lowered, so that program has no SSA-emitted procedure to
  assert on - it fails the same way at main), and e2e 652 passed with the
  load-flaky bst timing gate the only failure (184 ms under load). The full
  e2e under `ODINC_BACKEND=ssa` is 647 passed, 6 failed: the three
  incremental-daemon tests (bypassed under SSA), the bst timing gate,
  `internal_variadic_procedures` and `crc32_hw_matches_bitwise` (both
  pre-existing SSA segfaults, also at main).

Negative results (kept so the next round does not repeat them): with string
equality lowered, the SSA self-host miscompile persisted with each of
splitting, rematerialization, move hints, slot reuse, peepholes, folded
reloads, the recovered M8.7 registers, 2-word register pairs, and even with
every value spilled - and it also reproduces with the reference all-spilled
allocator. That matrix is what ruled out liveness and slot reuse and pointed
at the store-dominance rule.

**String equality** stays on the direct emitter. With the allocator fixed the
byte-loop lowering (recovered from 492da7c) was re-tested and still
miscompiles the SSA-built compiler: it segfaults building
`pair_i128_compare` under both `-ssa-regalloc:linear` and
`-ssa-regalloc:spill`, while the build without the lowering succeeds under
both. Since the reference allocator also fails, the remaining problem is not
the linear allocator's liveness/slot handling (a lowering or shared-backend
issue); a helper-call lowering is the documented alternative.

**Aggregate ABI** was not attempted this round: the audit took the round.
It remains the largest gap (by-value parameters, sret, blit/mem-zero).

### M8.13 evidence

Lowering coverage (docs above): ternary, min/max, variadic pack and spread,
labeled block/if break targets (the inliner's return wrappers), 2-word `nil`,
wide one-word literals, empty pruned bodies, and `len` of a fixed array.

- **Differential**: the 35 interpreter cases and the 26 pair programs agree across
  `-ssa-regalloc:linear`, `-ssa-regalloc:spill` and the direct emitter with
  `ODINC_DEBUG_SSA_VERIFY=1` and `ODINC_DEBUG_IR_VERIFY=1`. New interpreter cases:
  `ternary`, `min_max`, `nil_pointer`, `wide_literal`, `labeled_block_break`,
  `inlined_early_return`, `len_array`. New pair cases: `pair_nil`,
  `pair_ternary`, `pair_variadic_pack`, `pair_distinct_string`.
- **Fuzz**: 300 random programs (seed 42) built with the verifier under both
  allocators: 0 disagreements with the direct emitter.
- **Full e2e under `ODINC_BACKEND=ssa`**: 587 passed, 5 failed - the three
  incremental-daemon tests (bypassed under SSA), `crc32_hw_matches_bitwise`
  (pre-existing SSA segfault, also fails at main) and the load-flaky bst
  timing gate. `internal_variadic_procedures`, which fails at main, passed
  this run (not claimed as fixed: it crashed in earlier runs).
- **Full suite (default backend)**: every unit package green; e2e 591 passed,
  1 failed (the bst timing gate, 221 ms while two suites ran in parallel; best
  alone 127 ms). The export-data differential could not run: `/tmp` is full in
  this environment and `tools/export_diff` hardcodes `/tmp/opencode`.
- **Self-host**: an SSA-built odinc passes the `src/ir` corpus with the same
  single pre-existing failure as a main-built one (the `pair_string_eq`
  assertion, which needs string equality).
- **Coverage**: bst check under `-backend:ssa` went from 31 procedures emitted
  / 413 fell back (main) to 32 / 412. The self-host odinc build went from 246
  / 3108 (main) to 270 / 3091: +24 procedures emitted, 10819 vregs, 136
  spilled with linear scan.

Fixes found along the way:

- A string literal of a distinct string type had length 0: `elem_of` of the
  distinct type is the 16-byte underlying type. The element type must resolve
  the distinct first (the string compare already did).
- A procedure returning a >16-byte aggregate reached the emitter's
  `sret in selected proc` assert (a compiler crash). It now falls back.

Negative results (documented so the next round does not repeat them):

- **String equality byte loop** (implemented, then reverted): it passes every
  differential case but deterministically miscompiles the SSA self-host build
  - a compiler built with `-backend:ssa` crashes 5/5 runs (vs 0/5 before)
  building a pair-heavy program under `-ssa-regalloc:linear`, inside the
  parser's inlined string-compare loop, with a corrupted string data pointer.
  It disappears with `-ssa-passes:off` or `-ssa-regalloc:spill`, and the
  machine verifier passes, so it points at a liveness/slot-reuse hole in the
  linear allocator under the new loop shape.
- **Address-only aggregates** (implemented, then reverted): aggregate locals
  as allocas with their value being the address, word-wise zero init, array
  indexing with a bounds trap, `a[:]` and `len(a)`. It raised bst to 47
  emitted / 397 fell back and the self-host to 331 / 3031, and passed the
  `src/ir` differential, but miscompiled the SSA self-host build (a parser
  procedure's token index ran past the token slice). It also hit the
  pre-existing distinct-string and sret bugs above. Aggregate ABI (by-value
  parameters, sret returns, blit) remains the largest gap.

### M8.12 evidence

- `pair_bitset128` is green: direct, `-ssa-regalloc:linear` and
  `-ssa-regalloc:spill` all exit 15, with and without
  `ODINC_DEBUG_SSA_VERIFY=1`, and also when the compiler is itself an SSA build.
  The M8.11 note's exit 11 vs 15 was not reproduced.
- Ordered comparisons of 2-word values were broken, though: `sel_pair_icmp`
  only mapped the signed predicate spellings (Lt/Le/Gt/Ge), while bit_set
  ordering lowers to Ult/Ugt. An unmapped predicate stayed at its zero value
  Eq, so the legalized compare degenerated to "high words equal" and
  e.g. `{70} < {70}` was true. Fixed in `src/backend/x64/ssa_select.odin`;
  `pair_bitset_cmp` is the new differential case. Verified against true
  lexicographic results over 50 value pairs x 4 predicate prefixes x both
  allocators, plus 40 random pair-op programs agreeing with the direct
  emitter.
- The IR verifier rejected bit_set pair `+`/`-` (Bit_Set is not an
  `is_integer` kind), so `ODINC_DEBUG_IR_VERIFY=1` silently disabled SSA emission
  for `pair_bitset128`; the pair forms are accepted now.
- Direct-emitter issues found while fuzzing, unchanged here: ordered pair
  compares are wrong for some values ({64} < {63} is true, and `<=`/`>=` can
  both hold when the high words differ), and bit_set ordering compares words
  lexicographically where the reference compiler implements subset ordering.

### M8.9 evidence

- **Differential**: the 28 interpreter cases and 19 pair programs agree
  across `-ssa-regalloc:linear`, `-ssa-regalloc:spill` and the direct emitter
  with `ODINC_DEBUG_SSA_VERIFY=1`; every interpreter case is fully SSA-emitted
  (zero fallbacks). New: `switch_int` (ranges, default, fallthrough),
  `pair_string_switch` (string tags), `pair_string_literal` (literal data and
  length through calls), `multi_return_int` (buffer + `:=`/`return f()`),
  `multi_return_pair` (string result in a multi-return).
- **Fuzzing**: 160 random programs (4 seeds) in the lowered subset (ints,
  strings, switches, loops, calls, multi-returns), each built with the
  verifier under both allocators: 320 SSA builds, 0 disagreements with the
  direct emitter.
- **Self-host**: odinc compiles itself with `-backend:ssa` (287 procs SSA,
  13955 vregs, 250 spilled, 73 splits after the pass pipeline) and the
  resulting compiler passes the whole `src/ir` differential corpus as
  `ODINC_BIN` (33 tests). Before M8.10 it failed on `main :: proc() -> int`
  with a bounds check. The root cause was an unsound split (see the register
  allocation section): the spill store sat in one branch and the reload at a
  join reachable without it, so a stale pointer was read as an index. A
  remaining M8.10 finding, not yet fixed, is that the SSA-built compiler
  still crashes compiling programs that import `core:fmt`; this reproduces
  with `-ssa-regalloc:spill` and `-ssa-passes:off` fixes it, so it is a
  separate mem2reg-exposed issue (the IR verifier accepts the affected
  procedures and no miscompiled procedure has been isolated yet).
- **Instruction counts** (retired user instructions, unchanged from M8.8):

  | program | SSA linear | SSA spill | direct emitter |
  |---|---|---|---|
  | fib(30) | 75.4M | 90.2M | 90.2M |
  | call-heavy loop | 400M | 740M | 920M |
  | 20-value loop body | 338M | 670M | 732M |
  | 20-value straight line | 136 | 233 | 273 |

- **Full e2e under `ODINC_BACKEND=ssa`**: 518 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.

### M8.8 evidence

- **Differential**: the 26 interpreter cases and 14 pair programs (adding pair
  indexing with a bounds trap and signed i128 ordered comparisons) agree
  across `-ssa-regalloc:linear`, `-ssa-regalloc:spill` and the direct emitter,
  with `ODINC_DEBUG_SSA_VERIFY=1`. An out-of-bounds pair index prints the same
  diagnostic and exits with the same code as the direct emitter.
- **Fuzzing**: 150 programs with the verifier: 0 disagreements.
- **Self-host**: odinc compiles itself with `-backend:ssa` (140 procs SSA,
  3881 vregs, 30 spilled after GVN; 6325 vregs/97 spilled without passes) and
  the resulting compiler builds and runs programs correctly and passes the
  whole `src/ir` differential corpus as `ODINC_BIN`.
- **GVN measurement**: 590 CSEs vs 206 for block-local CSE on the self-host
  build, with 2255 copy/phi unifications vs 772; this is the measurement that
  justified the pass.
- **Full suite**: 510 e2e passed, 1 failed (the load-flaky bst timing gate);
  the only unit failure is the pre-existing `sema.test_check_variadic_errors`.

Retired user instructions (`perf stat -e instructions:u`), M8.8 allocator:

| program | SSA linear | SSA spill | direct emitter |
|---|---|---|---|
| fib(30) | 75.4M | 90.2M | 90.2M |
| call-heavy loop | 400M | 740M | 920M |
| 20-value loop body | 338M | 670M | 732M |
| 20-value straight line | 136 | 233 | 273 |

Against M8.7 (86.2M / 560M / 428M / 191) the cost model is a 13-29% reduction
on the loop-shaped programs.

### M8.7 evidence

- **Differential**: the 26 interpreter cases and 12 pair programs (including
  i128 arithmetic/equality and complex128) agree across
  `-ssa-regalloc:linear`, `-ssa-regalloc:spill` and the direct emitter, with
  `ODINC_DEBUG_SSA_VERIFY=1`.
- **Fuzzing**: 200 random programs with the full register file and the
  verifier: 0 disagreements.
- **Self-host**: odinc compiles itself with `-backend:ssa` (55 procs SSA,
  2672 fallback, 775 vregs, 0 spilled) and the resulting compiler builds and
  runs programs correctly and passes the whole `src/ir` differential corpus
  as `ODINC_BIN`.
- **Full suite**: 510 e2e passed, 1 failed (the load-flaky bst timing gate);
  the only unit failure is the pre-existing `sema.test_check_variadic_errors`.

Retired user instructions (`perf stat -e instructions:u`):

| program | SSA linear | SSA spill | direct emitter |
|---|---|---|---|
| fib(30) | 86.2M | 90.2M | 90.2M |
| call-heavy loop | 560M | 740M | 920M |
| 20-value loop body | 428M | 670M | 732M |
| 20-value straight line | 191 | 233 | 273 |

### M8.6 evidence

- **Differential**: the 26 interpreter cases plus 11 pair programs (pair
  parameters, locals, copies, a pair crossing a call, a pair carried around a
  loop, call pressure spilling a pair to a 16-byte slot, two pair parameters,
  2-word return + 2-word call argument chains, `complex128` parameters and
  returns) agree across `-ssa-regalloc:linear`, `-ssa-regalloc:spill` and the
  direct emitter, with `ODINC_DEBUG_SSA_VERIFY=1` on.
- **Fuzzing**: 320 randomly generated programs (three seeds, including the
  new passes and CSE'd IR) agree with the direct emitter under both
  allocators: 0 disagreements.
- **Full e2e under SSA with the verifier**: 507 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.
- **Self-host**: odinc compiles itself with `-backend:ssa` (56 procs SSA,
  2658 fallback, 28 peepholes) and the resulting compiler builds and runs
  programs correctly (validated by running the `src/ir` differential corpus
  with `ODINC_BIN` pointing at it).
- **Pass measurements** on the self-host build: 222 local CSEs and 5
  forwarded loads over the SSA-emitted procedures (1436 allocas promoted, 957
  copy/phi unifications). The CSE key bug that first miscompiled the self-host
  build (pointer math payloads) is fixed and pinned by a unit test.
- **Reference allocator**: parallel-move groups are now resolved before slot
  assignment; the all-spilled reference was emitting read-after-write groups
  in program order and `-ssa-regalloc:spill` was wrong on loop-carried phi
  swaps. It is now correct (and no longer byte-identical to M8.2 for such
  groups: the old output was the bug).

Retired user instructions (`perf stat -e instructions:u`) at M8.6, after
main's inliner landed (so not directly comparable with the M8.5 table):

| program | SSA linear | SSA spill | direct emitter |
|---|---|---|---|
| fib(30) | 86.2M | 90.2M | 90.2M |
| call-heavy loop | 560M | 740M | 920M |
| 20-value loop body | 410M | 670M | 732M |
| 20-value straight line | 194 | 233 | 273 |

Wall time (best of 7, shared machine under load): fib(30) 18 ms SSA
(26 ms spill) vs 30 ms direct, call-heavy loop 54 ms (104 ms) vs 115 ms,
20-value loop body 38 ms (86 ms) vs 76 ms.

### M8.5 evidence

- **Differential**: the 26 interpreter cases build and run identically with
  `-backend:ssa` under `-ssa-regalloc:linear` and `-ssa-regalloc:spill`
  (compared against the direct emitter and the interpreter), including with
  `ODINC_DEBUG_SSA_VERIFY=1`. Seven pair programs (`string`/slice parameters, pair
  locals, pair copies, a pair crossing a call, a pair carried around a loop
  back edge, a pair under call pressure that spills to a 16-byte slot, two
  pair parameters at once) build and run
  identically under both allocators; the pair path is asserted non-vacuous
  (`2-word value(s)` > 0).
- **Fuzzing**: 160 randomly generated programs (arithmetic, calls, loops,
  branches, string helpers) compiled with the direct emitter and with SSA
  under both allocators: identical exit codes, 0 disagreements (100 of them
  with the machine verifier enabled).
- **Full e2e under SSA with the verifier**: 489 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.
- **Self-host**: odinc compiles itself with `-backend:ssa` (85 procs SSA,
  2716 fallback, 35 peepholes) and the resulting compiler builds and runs
  programs correctly.
- **Allocation**: across the benchmark set, constants are the main pressure
  source: on a 20-value loop body 16 constant uses are rematerialized instead
  of spilling (110 vregs, 14 spilled, 79 in registers); the pressure program
  splits 12 intervals and rematerializes 12 uses with the same spill count as
  M8.4.

Retired user instructions (`perf stat -e instructions:u`, deterministic) for
M8.4 vs M8.5 linear scan, same machine:

| program | M8.4 SSA | M8.5 SSA | direct emitter |
|---|---|---|---|
| fib(30) | 91.5M | 86.2M | 90.2M |
| call-heavy loop | 1000M | 1000M | 1600M |
| 20-value loop body | 470M | 410M | 732M |
| 20-value straight line | 182 | 194 | 273 |

Wall time (best of 5, shared machine under load ~7): fib(30) 13-17 ms direct
vs 13 ms SSA, the call-heavy loop 92 ms SSA vs 229 ms direct, the 20-value
loop body 64 ms SSA vs 80 ms direct. These are not gates. Splitting itself is
neutral on these programs (the backend folds reloads into memory operands, so
spilling is cheap); the measured wins come from rematerialization and the
existing linear scan.

### M8.4 evidence

- **Differential**: the 26 interpreter cases build and run identically with
  `-ssa-passes:basic` and `-ssa-passes:off` (both allocators compared against
  the direct emitter and the interpreter; the test asserts it). With passes
  off the emitted binaries are byte-identical to the M8.3 compiler for both
  `-ssa-regalloc:linear` and `-ssa-regalloc:spill`, so the off mode is a true
  reference.
- **Allocation**: across the corpus, 300 vregs before the passes vs 114 after
  (62% fewer), 0 spills with linear scan in both modes; the all-spilled
  reference spills all 114. Smaller IR = less pressure on the allocator.
- **Runtime** (best of 3/5): a 50M-iteration `x = x*3 + 7` loop takes 143 ms
  without passes and 104 ms with them (direct emitter 278 ms); fib(30) is
  12 ms with either (direct 16 ms) - call-bound code gains little, memory-bound
  loop code gains ~27%.
- **Verifier**: every pass run in the unit tests verifies the IR after each
  pass (and `ODINC_DEBUG_IR_VERIFY=1` does it in the driver); all 26 cases and the
  full stdlib-under-SSA run pass it.
- **Full e2e under SSA with passes**: 482 passed, 4 failed - the three
  incremental-daemon tests (the daemon is intentionally bypassed for SSA) and
  the load-flaky bst timing gate.
- **Full suite (default backend)**: 485 e2e passed; the bst timing gate is
  load-flaky on shared machines (185-211 ms under load; the pre-change main
  binary measures the same 181 ms on the same machine right now).

### M8.62 evidence

The allocation family is closed in the SSA lowering: `make` (slice and
dynamic array), `new` and `free` (pointer, slice, dynamic array) go through
the context allocator, addressed exactly like the direct emitter
(`make` payloads are capacity-sized with the overflow check, a dynamic header
keeps its allocator at +24, `free` uses the header's allocator when present,
and the caller location passed to the allocator is zeroed - the checked
program has no source table at lowering time and the allocator uses it for
diagnostics only). Corpus: the `make_slice_dynamic` pair case (`make`,
`new`+`free` in a `#force_no_inline` proc) agrees with the direct emitter
under both allocators; src/ir is 32/32 with `ODINC_DEBUG_SSA_VERIFY=1
ODINC_DEBUG_IR_VERIFY=1`.

The self-host chain exposed two soundness bugs in the allocator, both in
`ra_rewrite`'s handling of spill stores; both are fixed here:

- **Store emitted before a label.** A boundary move at a label was emitted
  just before the label instruction, i.e. at the end of the predecessor
  block, while `ra_split_victim`'s proof is about the block the label
  *starts*. A jump to the label skipped the move. The move is now emitted
  after the label.
- **Store reads a reused register.** The store at the split point saved the
  register the spilled value had in the head segment, but linear position is
  not dominance: a block later in the order that jumps back over the split
  (a loop body) can define another value in that register first, and a path
  can enter the spilled tail without passing the split at all. The slot is
  now written right after every definition of the value (the definition
  dominates all uses), and the reg->slot boundary moves are dropped.
  Spill-slot reuse by linear position went with it: a slot whose interval
  ended can still be live at the same time across a back edge.

Evidence after the fixes: the self-host chain g1 -> g2 -> g3 has
**g2 == g3 byte-identical** (SSA fixed point), gen2 passes src/ir 32/32,
and the s1 -> s2 build that previously died with a `type id out of range`
panic in `m_instr_scratch` now completes. `ODINC_DEBUG_SSA_SKIP=m_instr_scratch`
was the bisect that pinned the miscompile to that one procedure.

`append` is also lowered now for dynamic arrays (stage the values, grow
through the header's allocator or the context's, byte-copy the old
payload, free it, bump the length; the capacity policy matches the direct
emitter). Spread and fixed-capacity appends still fall back. With it, the
blockers left on the four huge procedures are `For_Map`
(`check_impl`, `check_expr_impl`), `make` of a Map (`check_stmt`) and
`For_String` (`const_eval_expr`).

**Allocator soundness pass (alloc-soundness).** A systematic audit of every
place linear-scan decisions rely on position instead of dominance found
three more unsoundnesses around the spill-store placement above, all fixed:

- **Group-member definitions got no slot store.** The definition scan that
  writes a spilled value's slot right after its definition only inspected
  the *first* instruction of each unit. A value defined as the second or
  later member of a parallel-move group (phi edge copies are exactly that)
  never had its slot written at the definition, so its tail was written by
  the old split-point boundary store - in a block that store does not
  dominate, from a register another value may already have reused. Every
  group member is scanned now.
- **`ra_split_victim` proved dominance for the wrong block.** It checked
  uses against the block of the instruction *before* the split point, from
  before boundary moves at a label were emitted after the label. The store
  executes in `block_of[p/2]` in both placements now. The stale check also
  wrongly declined splits at a loop header whose label directly follows
  the latch (the previous block is the latch, which dominates nothing).
- **Definition stores drifted after a following label.** A store written
  after a definition that is the last instruction of its block landed
  after the next label, i.e. in the successor block, whose other
  predecessors never execute the definition. Definition stores now emit
  before the label (in the defining block); segment-change boundaries
  keep the after-label placement. Carried as `Ra_Boundary.at_def`.

With append on, the chain still failed after those fixes
(`package import path is empty` while gen1 compiled programs) - and a gen1
built with the all-spilled reference allocator failed identically, which
cleared linear scan and pointed at the append lowering: staging an
aggregate element with a scalar `Store` saved the value's *address* word,
because a `.Mem` value is its address. Staging now copies memory objects
with `Blit`, like variadic packing. Regression: the `append_aggregate`
pair-corpus case (struct elements). Ruled out/dead in the same audit:
split tails re-entering the heap (never re-queued), `.Addr` rematerialized
tails and the remat re-emit at boundaries (unreachable - tails are only
`Spilled`/`Remat`, and `Remat` segments never take a boundary), hint
coalescing across live ranges (interval overlap checks cover it), and
spill-slot reuse (already removed; slots are never reused now).

Evidence: SSA self-host chain g1 -> g2 -> g3 with **g2 == g3 byte-identical**
with append on (pre-fix gen1 segfaulted on hello-world); src/ir 32/32 and
src/backend/x64 66/66 with `ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1` (three new
x64 regression tests - group-member store, header-label split, store
before label - each fails on the pre-fix allocator); fuzz 300/0 (seed 42);
`test_argon2id` passes under `-backend:ssa` (the KDF test file, 3/3). The
full merged crypto suite was not re-run to completion in this pass (killed
after ~14 min under load in the chacha20 tests). The verifier gap noted here
(definite assignment ran on pre-rewrite MIR only) was closed later by
`verify_rewritten`'s slot analysis and the provenance checks below.

### Spill-store provenance

Definite assignment over the rewritten MIR proves that every read of a slot
word is preceded by *some* store of that word. It cannot see *which value* a
store saved: a store of a stale register, a store into another value's slot,
or a store that drifted into the wrong block all count as writes. Those are
exactly the shapes of the allocator bugs the self-host chain exposed.

`ra_rewrite` now records provenance for the slot stores and reads it emits
(`Ra_Prov` in `M_Alloc.prov`, filled only when the rewrite runs for the
verifier, i.e. `ODINC_DEBUG_SSA_VERIFY=1`). For every store word: the vreg and
segment it fills, the word, the register it reads, the slot, whether it is a
definition store or a segment change, the definition it follows, the MIR
index it was emitted at, and the label region it is meant to execute in. For
every slot read: the vreg/segment the reader believes it reads. The
definition list is recorded by a plain per-instruction dst scan, deliberately
independent of the unit/parallel-group walk the store placement uses, so a
rewrite that skips a group member cannot hide it from itself.

`vr_check_store_provenance` (in `ssa_verify.odin`, run by `verify_rewritten`)
checks the trace against the segment chain and the rewritten MIR:

- **At-def coverage**: every definition of a spilled value stores to every
  spilled segment it does not already occupy, exactly once per word - the
  missing store of a group's 2nd+ member is a coverage error.
- **Placement**: every store executes in the label region the allocator
  claimed: definition stores stay in the defining block before a following
  label, segment changes at a label go after it.
- **Slot ownership and reads**: a slot word is written by one value's segment
  only (slot reuse across values is an error), and every read of it belongs to
  that same segment - a read can never consume another value's store.
- **Store source**: the register a store saves is the one holding the value
  at that position, and no other value holds it there (the split-point store
  of a value whose head register was already reused).

Together with definite assignment (a store reaches every read) and one-owner
per slot word, this proves every read sees a store of its own value.

Evidence: x64 unit tests 77/77 (new fixtures replay the pre-fix traces: a
missing group-member store, a definition store drifted after the label, a
reused slot read by another value, and a store from a reused register);
`src/ir` 32/32 and the x64 tests with `ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1`;
fuzz 300/0 (seed 42); SSA self-host chain with both verifiers on for the last
build reaching its fixed point (g3 == g4 byte-identical; g2 differs from g3
because the direct-built g1 is not the SSA fixed point). Historical
validation in a scratch tree with the fixes reverted one by one:
`test_spill_store_after_group_definition` fails with
"v1 definition at 1 has 0 at-def store(s) ... want 1";
`test_spill_store_before_following_label` fails with
"definition store of v0 ... executes in region 1, allocator claimed 0"; and
with the pre-fix slot reuse restored the pair corpus fails with
"read of slot -56 ... expects v58 segment 53, but the slot holds v0 segment
86" - the stale-slot read the `ra_split_victim` wrong-block bug produced.
(The named header-label test drives `ra_split_victim` directly and its
boundary store is superseded by the at-def store, so the stale-slot error
class shows on full programs, not in that unit test.)

Remaining gap: provenance is debug-only (no cost in normal builds) and
covers slot stores/reads the rewrite emits; value flow through registers at
boundaries is still only covered by the dominance and interference checks,
not by a full symbolic execution.

## Vec128 IR verifier and large stack aggregates

Two selector/verifier gaps closed:

- A multi-source vector shuffle is legal: the general `Vec_Shuffle` lane
  form concatenates its sources (the pshufd form is the one-source special
  case), so the verifier accepts one or more Vec128 sources instead of
  exactly one.
- A Vec128 `transmute` between different SIMD types is still one XMM word,
  but it lowers to a typed `Bitcast` instead of returning the source value:
  consumers (shifts, returns) read the value's declared type, and the old
  elision made a shift on a transmuted vector fail to verify (u32x4 operand,
  i32x4 result).
- By-value aggregate arguments above the 256-byte unrolled cap are no longer
  rejected: a stack-passed aggregate is copied to the outgoing area with one
  `rep movsb` (`Rep_Copy` accepts a stack destination). The ABI is
  unchanged: exactly `loc.size` bytes at the argument's stack offset, the
  same copy the direct emitter performs.

Regression coverage: the `vec128_ssa` e2e case now runs its SSA build with
`ODINC_DEBUG_IR_VERIFY=1` (its emission check then also proves the vector IR is
verifier-clean); `src/ir` has the `large_agg_call` pair/interp case (a
256-byte aggregate at the cap and 264/512-byte ones above it, with
mutation-after-call checks) plus the `test_vec128_transmute_retypes` and
`test_verify_vec_shuffle_multi_source` unit tests.

### M8.63 evidence

**Append value result.** `lower_append` returned the allocator error (a phi
typed as the append expression's int) instead of the number of elements
appended, so `n := append(&d, x)` read 0 under SSA while the direct emitter
leaves the count in RAX. The failed-allocation path also jumped into the common
copy block and appended every staged element past the existing capacity. Both
paths now meet in one join block that writes `min(count, cap - len)` staged
elements, bumps the length by that many and returns it: after a successful grow
the capacity always fits, after a failed allocation only the remaining
capacity is filled and reported (the direct emitter's partial-success rule).
Repro: `grow :: #force_no_inline proc(p: ^[dynamic]int, x: int) -> int {
return append(p, x) }` returned 0 instead of 1. A failing allocator
(`context.allocator = runtime.nil_allocator()`) now appends nothing instead of
writing through the nil buffer. Regression: the `ssa_append_ptr` e2e case
(which also asserts `grow_probe`/`append_probe` are SSA-emitted; the pair
corpus cannot cover it because append needs a runtime context, which a
standalone pair program does not load).

**Free leaves the header alone.** The SSA `free` lowering zeroed the
slice/dynamic header after freeing the payload, but the official runtime's
`delete_*` procedures take the header by value and never clear the caller's
copy: a `len` read after `delete` printed 0 under SSA where the direct emitter
and the oracle print the old length (the `stdlib_enum_arrays_nested_generics_
and_abi_edges` e2e case caught it).

**Indirect-call stack-aggregate quarantine removed.** With the allocator
soundness fixes in place, the sort-network comparator call (an indirect call
passing two stack aggregates) no longer produces a null callee: the SSA
self-host chain g1 -> g2 -> g3 reaches its fixed point with **g2 == g3
byte-identical** with the quarantine removed. The `indirect_call_stack_
aggregates` pair case covers the shape (and `run` is really SSA-emitted).

**Also re-checked:** `internal_variadic_procedures` (the M8.11 variadic
segfault) and the KDF suite (`test_argon2id`) both pass under `-backend:ssa`
now.

**Append lowering is strict-IR-verifier clean.** The two documented complaints
are gone: the staging slots are typed allocas of the element type instead of raw
`^u8` byte slots (a zero-sized element keeps the raw one-byte slot - it is only
ever blitted, never stored through), and the append copy loops address through
`elem_ptr` (base + index*stride, with a `^u8` result type) instead of `add`ing a
`rawptr` and an `int` - the verifier requires an `Add`'s operands to be its
result type. The grow-copy loop loads/stores bytes through `^u8` pointers, and
the staged-element fill uses `elem_ptr` on the header data pointer instead of a
manual multiply-add. No behavior change: the pointer sums are identical, only
the IR types are. The `ssa_append_ptr` e2e case now runs with
`ODINC_DEBUG_IR_VERIFY=1`, so a verifier rejection (which silently falls back) fails
its emission assertion.

**Strict IR verifier sweep.** With append clean, the rest of the lowering was
swept with `ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1` over the e2e suite, bst and
the whole SSA self-host build. Every complaint means a procedure whose IR the
verifier rejects: it silently falls back under the flag, and without the flag
it is emitted as ill-typed IR. The groups and their fixes (no verifier rule
changed):

- *Ternary arms (`Phi`).* An arm keeps its own expression type (an untyped
  rune constant merged into a byte-typed result, an int constant into a u64
  one) while the join phi takes the ternary's contextually converted type.
  Each arm is now coerced to the ternary type in its own block: a bitcast when
  size and value class agree, a trunc/ext otherwise.
- *Operands of `Neg`, `Mul`, `Add`, `ICmp`.* The frontend leaves some
  operands at their default type (`int`) while the instruction's type is the
  contextual one (`i64`, `u64`, `u8`, a pointer), and compares a typed pointer
  against a rawptr `nil`. Operands are coerced to the instruction's type
  (shift counts stay exempt: they are deliberately wider than the operand).
- *`Const_Int` of a 2-word type.* `abs` of an `i128` compared against a
  `const_int` zero instead of `zero_value` (a pair).
- *Bool bit-field reads (`Trunc`).* The masked bits are 0/1: a nonzero `icmp`
  is the conversion, not a trunc to bool.
- *Aggregate-address values (`Phi`, `Store`).* An sret call buffer was a raw
  `^u8` alloca (now a typed `^T` object); struct-literal fields stored
  pointers into `rawptr` slots without coercion; a union type-switch reference
  binding stored a pointer to the payload into a local already typed as that
  pointer.
- *`raw_data` of a dynamic array* loaded `[^]T` through a `^T` pointer; the
  data word is read as its own type now.
- *Local loads and `coerce_value_type`* bitcast across different widths; a
  width change is a trunc/ext.
- *`Vec_Shuffle` pshufd form.* The operand may carry a distinct vector type:
  it is retyped to the result type first (a no-op move at machine level).
- *complex128 add/sub* is lowered component-wise (a pair of f64), not as an
  integer add on the pair.
- *f16 arithmetic and conversions* now fail lowering cleanly: a half's
  arithmetic is float arithmetic on a 16-bit IEEE bit pattern, which the IR
  subset does not model (the selector rejects f16 arithmetic as well). No
  coverage change - those procedures already fell back.

The selector also rejects 2-word arithmetic and unary operations for
`Pair_Float` now, not just `Pair_Int`: it used to emit a one-word operation on
a pair vreg.

Evidence: `src/ir` 35/35 and `src/backend/x64` 77/77 with the built compiler
(and with `ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1`); fuzz 300/0 (seed 42) with
`ODINC_DEBUG_IR_VERIFY=1`; SSA e2e 928 passed / 14 failed (13 incremental, emit-
replay, interface-cache and session tests, bypassed under SSA, plus the
load-flaky bst timing gate at 171 ms under load) with zero IR-verifier
failures; the SSA self-host chain g1 -> g2 -> g3 with g2 == g3 byte-identical,
g1 built with both verifiers and zero verifier failures over the whole
self-build (gen2 passes `src/ir` 35/35); the KDF suite (`test_argon2id`'s RFC
9106 vector) under `-backend:ssa`.

### M8.99 evidence

**Aggregate hashing: `type_hasher_proc(T)` procedure values in SSA procedures.**

`intrinsics.type_hasher_proc(T)` (the intrinsic behind `core:diff`'s value
hashing) is a `Proc_Value` with `callee == -3` and the type id in `or_index`: a
sentinel for a per-type hasher helper that only exists after the module builder
generates it. `ensure_type_hasher` emits a context-free
`proc "contextless" (data: rawptr, seed: uintptr) -> uintptr` that chains the
fields' / elements' hashers and the shared byte-hash helpers, and the direct
emitter materializes the sentinel as a `lea rax, [rip+disp]` patched from
`hasher_value_fixups` after procedure emission. The SSA lowering rejected the
sentinel ("type hasher procedure value"), so every procedure hashing a
composite value stayed on the direct emitter.

**What changed.**

- `ir.Hasher_Addr` is a first-class IR address instruction (`ir.hasher_addr`,
  payload = the type id). It lowers to the new MIR `Hasher_Addr` op, encoded as
  `lea reg, [rip+disp]` with a `Hasher_Fixup` appended to the module's existing
  `hasher_value_fixups` list. `finish_module` generates the helper
  (`ensure_type_hasher`) and patches every fixup, so an SSA procedure and a
  direct one share one helper per type, and the `hasher_offsets` memo makes a
  second reference free.
- No call-graph change is needed: the helper address is only ever called
  indirectly (through a register), so the procedure still calls nothing the
  plan must see. The helper itself is context-free and calls only other
  helpers, exactly the mixed-module rule the call-graph fixpoint applies to
  direct-emitted callees.
- Caching needs no new format: the fixups live in the same per-procedure spans
  as the direct emitter's, so emit replay / `Emit_Cache` re-base and
  re-patch them identically.

**Verified.** A generic `hash_of(x: $T)` over a struct with padding, an array,
a string and a float, plus `hasher(&k, seed)` with changed fields and seeds and
a hasher passed to another procedure: odinc's direct and SSA builds agree, and
the official compiler passes the same property checks. A `map[K]V` with a
struct key (insert / lookup / overwrite / delete, string and float fields)
behaves identically under both backends and the official compiler. Hash
*values* are the direct emitter's FNV-based algorithm, which predates this
milestone and is not bit-identical to the official compiler's
`default_hasher_fixed`; the map is self-consistent because the hasher and the
map runtime agree within one binary, and map-visible behavior matches the
oracle.

Tests: new `PAIR_CASES` entries `struct_map_keys` (struct-keyed map plus a
direct hasher call) and `type_hasher` (a hasher probe with a changed field, a
changed seed and a hasher passed as a value), each built and compared against
the direct emitter with the linear-scan and all-spilled allocators; new e2e
case `ssa_hasher_modes`, which asserts `ssa emit: hash_probe` and
`ssa emit: apply` under `ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1
ODINC_DEBUG_IR_VERIFY=1` and runs the binary, with a struct-keyed map in the
same program. The unit-test checker has no import loader, so `type_hasher_proc`
(`base:intrinsics`) cannot appear in an `INTERP_CASES` program; the PAIR
differential is the corpus coverage. Validation: `src/ir` 38/38,
`src/backend/x64` 89/89.

## M8.137 fallback census and the scalar sqrt op

**Census method.** The direct-built `bin/odinc` (rebuilt at `707b857` + this
milestone's commits) compiled five programs with `-backend:ssa` and
`ODINC_DEBUG_SSA=1`, `ODINC_NO_CACHE=1`, one flock-serialized run each
(wall 0-2 s per program on a quiet machine, load average ~0.5):
`tests/src/bst.odin` plus four synthetic programs exercising text
(fmt/strings/strconv/bytes/slice/utf8/filepath), data
(encoding/json+hex+base64, hash, math/big, math/rand, time), sys
(sync/thread/reflect/small_array) and language shapes (struct-keyed maps,
unions, bit sets, complex/quaternion, linalg, simd, #soa, generics) - all
first verified to check and run identically under the direct emitter. A
sixth run repeated bst with `ODINC_DEBUG_IR_VERIFY=1
ODINC_DEBUG_SSA_VERIFY=1`. The tally joins each emitted fallback
(`ssa fallback: <proc> (plan)`) to its own `ssa lower failed` /
`ssa select failed` reason, so dead checked procedures (which the plan
attempts but nothing emits) do not inflate the counts; raw plan-attempt
counts are noted where they differ materially.

**Headline numbers (pre-fix).** 3046 emitted procedure instances across the
five programs: 2215 SSA-emitted (72.7%), 831 direct fallbacks (27.3%). The
plan attempted 11092 procedure instances; 5729 failed lowering/selection,
of which 5671 were the single gate below (most never emitted).

| fallback reason (emitted-joined) | count | example procs |
| --- | --- | --- |
| `unsupported procedure kind` (lower gate: foreign/asm/stub/builtin-wrapper) | 775 | `default_logger_proc`, `default_context`, `_startup_runtime`, `exit`, `signal` |
| select: unary op on a 2-word value (UIToFP/FPToSI/FPToUI) | 16 | `parse_float`, `unmarshal_scalar`, `assign_int`, `integer_fits` (all encoding/json) |
| `complex32 values` (lower guard) | 9 | `_fmt_arg` (every program), `_marshal_to_writer`, `assign_float` |
| select: call to unsupported procedure kind (intrinsics wrappers) | 6 emitted (12 raw) | `crc32_fold_128`, `_mm_clmulepi64_si128`, `adler32_simd` |
| 128-bit shift by a 2-word count | 4 | `internal_small_pow`, `_private_int_mul_comba` (math/big) |
| **unsupported unary operator: Sqrt** | **3** | **`dist_sum`, `sqrt_f32`, `sqrt_f64`** |
| select: atomic RMW of unsupported type | 3 | `_start`, `_join`, unix thread entry (core:thread) |
| unsupported expression: Alloca | 2 | `scan_duplicate_keys`, `unmarshal_struct` (encoding/json) |
| singles: multi-return type mismatches (3 json procs), `adler32` Bytes->Lanes conversion, p4 `main` int->complex128 conversion, select comparison of unsupported type, cstring16 comparison (owned elsewhere) | 1 each | `decode`, `unmarshal_array_storage`, `enum_name_from_value_any` |
| no own failure (call-graph/context demotion) | 5 | `get_args` (once per program) |

`AGG_STAGE_MAX`/staging-cap failures: zero occurrences in this corpus
(grep-verified). Verifier run (bst, both verify knobs): exactly one
verifier-invalid procedure, `tracking_allocator_proc` (pre-pass input:
`Phi: incoming value type 15 does not match phi type 17`); it falls back
via `IR passes produced invalid IR` (bst emits 315 with verify vs 316
without). No other verifier failures in any program.

**Per-reason decline analysis** (everything above the fix, in frequency
order):

- *775x procedure kind* is structural, not a lowering gap: foreign, asm,
  stub and builtin-wrapper procedures have no Odin body to lower (the
  direct emitter implements them by name/linkage). An SSA caller may still
  call a contextless one; only the leaf itself falls back.
- *16x 2-word conversions* declined: the direct emitter converts i128/u128
  to and from floats with branched, exactly-rounded sequences
  (`emit_i128_mag_to_f64` normalizes with a shift loop; the reverse
  direction has its own multi-step sequence). The selector emits blocks
  linearly and has no block-splitting machinery for this; a branchless
  `hi*2^64 + lo` composition double-rounds and disagrees with the direct
  emitter on edge values. Mirroring the exact algorithms at IR level is a
  dedicated numerics milestone, not a census fix.
- *9x complex32* declined: the blanket guard at `lower_expr` entry is the
  only thing keeping f16-component values out of paths that assume
  f32/f64 components. Narrowing it to "movement only" needs an audit of
  every path that can touch a complex32-typed value ensuring component
  and arithmetic uses still fail precisely; the win is one `_fmt_arg`
  instance per program.
- *6x intrinsics-wrapper calls* declined: each needs its own asm-template
  emission in the selector (pclmulqdq and friends); narrow and crc32-only
  in this corpus.
- *4x shift by a 2-word count* declined: correct lowering needs the
  >=128-count guard plus masked-count semantics at IR level; the count is
  small and math/big-internal here.
- *3x atomic RMW type* and *2x Alloca* declined: the first needs a
  selector/direct-emitter width audit for the thread state's atomic type;
  the second is frame-layout work (excluded from this milestone).
- *tracking_allocator Phi types* (verifier, 1 proc) not fixed: the shape
  is diagnosed only to "incoming phi operands carry a different type id
  than the phi" (types 15 vs 17); coercing phi operands in the lowering
  for this one shape without the others is not yet justified.

**Fix: scalar sqrt.** The highest-frequency *tractable* reason:
`sqrt(x)` for scalar f32/f64 (and int operands, which sema types as f64)
now lowers through a new `Sqrt` IR op, selected to `sqrtss`/`sqrtsd` -
bit-exact with the direct emitter by construction (same hardware
instruction). Changes: `ir.Sqrt` kind + verifier rule (f32/f64 result,
operand type must match), dump text, constant folding (correctly rounded
via the host sqrt + `round_to_type`, mirroring FNeg), CSE eligibility,
the IR interpreter (`math.sqrt`), the lowering case (precise failures
kept for f16 and per-lane aggregate operands: `sqrt of unsupported type
%s`), the MIR op and its name, selection via `sel_un`, encode
(`sqrtss_xmm_xmm`/`sqrtsd_xmm_xmm`, with the FNeg register-clobber
profile), and a precise decline case in the paused LLVM backend. No
staging-cap, cstring16, regalloc-split or frame-layout code touched.

**Evidence.** Post-fix with both verify knobs: p1 emits 403 SSA procs
(was 402; `dist_sum` now SSA-emitted) and p4 emits 296 (was 294;
`sqrt_f32` and `sqrt_f64` now SSA-emitted), zero `Sqrt` failures, zero
new verifier failures (bst keeps its one pre-existing
tracking_allocator failure), and p1/p4 outputs byte-identical to their
direct builds. f16 and `#simd` sqrt still fall back with the precise
reasons above and run correctly. Regression coverage: `sqrt_scalar`
INTERP case (parameters keep the sqrt runtime in the interpreter) and
`sqrt_scalar_pair` PAIR case (bit-exact f32/f64 patterns for 2.0, +-0,
+inf, subnormal minimum and NaN-from-negative, plus int operands).
Suites under flock: `src/ir` 43/43, `src/backend/x64` 102/102. The
`src/backend/llvm` failure (`unsigned_shift`/`signed_shift`/`u8_shift`
type mismatches) is pre-existing at `707b857` - reproduced identically
with this milestone's LLVM diff stashed - and unrelated.
## M8.138 two-word loop-carried splits

**2-word values split inside loops, restoring both words at the latch.**

Known gap 5's 2-word decline is closed. `ra_loop_split_plan` now approves a
Pair_Int/Pair_Float victim (a pair head without a second register is still
declined): the head keeps its register pair, the tail takes its 16-byte
slot pair (`ra_vreg_bytes`, colored in the 16-byte size class), and the
existing restore boundary in `ra_rewrite` already carries `words=2`, so
both registers are restored from the slot pair (word 1 from slot-8) in the
same parallel batch before every unconditional latch jump. The one piece
the single-word shape did not need is the header reservation: the split
site now appends one `Ra_Reservation` per word register (the blocked set
copied), so no header-live-in value can sit in the second register either.
The at-def stores keep both slot words canonical at every definition, so
post-loop slot reads need no move - but a post-loop read still declines
the split in `ra_split_victim` (the split store does not dominate the
header-exit path to it), exactly as for 1-word values since M8.129.
Still declined, unchanged: Vec128 values (one register, 16-byte slot - the
per-word boundary machinery does not cover them), rematerializable values,
values not live-in to a spanned header, latches without an unconditional
jump, and conditional tail->head edges.

Repro (before/after on the same program: a `#force_no_inline` u128
accumulator phi, both words read at the body top and rewritten after the
pressure of 20 body values, not read after the loop): before, the phi was
one whole-spilled segment; after, it is a head segment in a register pair
plus a spilled tail, the body reuses both freed registers, and the latch
restores both words. In the compiled program below the dump shows the acc
phi as head `[42,173)` in GP 3/12 plus tail `[173,391)` spilled (slot 80).

Evidence:

- `src/backend/x64` 103/103: `test_loop_carried_pair_splits_inside_loop`
  (the flipped decline test: loop_split head register pair, spilled tail,
  both slot words in rewritten operands, both freed registers reused, both
  restore moves immediately before the latch jump; verifier on) and its
  Pair_Float twin in the XMM bank, with the conditional-latch,
  rematerializable-constant and store/reload dominance declines unchanged.
- `src/ir` 43/43 plain and 43/43 with `ODINC_BIN` set (the compiled
  differentials run), including the new PAIR case
  `loop_carried_split_pair` (the repro shape as a whole program, checked
  under the direct emitter, linear scan with passes on/off and the
  all-spilled reference). It is a PAIR case rather than an INTERP case
  because the interpreter computes whole-pair u128 arithmetic on the low
  word only.
- Oracle: `probe(3) = 87577`, `probe(0) = 68114`, `probe(7) = 113492` agree
  across the official compiler, odinc's direct emitter and both SSA
  allocators; `ODINC_DEBUG_SSA_VERIFY=1` passes on the program.
## M8.139 atomic RMW/CAS on bit_set and f16 in SSA selection

**Atomic RMW/CAS on one-word bit sets (and f16) in SSA selection.**
The M8.137 fallback census counted 3 emitted fallbacks of
`select: atomic RMW of unsupported type` — `_start`, `_join`, and the unix
thread entry in core:thread. All three are `atomic_or` on
`Thread.flags: bit_set[Thread_State; u8]` (1-byte storage,
`sync.atomic_or`/`intrinsics.atomic_or`). Lowering already accepted the
shape (one-word bit sets are `.Int` class), but selection gated both RMW
and CAS on `sel_arith_type_ok`, which rejects every `.Bit_Set` (range
masking is the arithmetic gate's concern) and every `.F16` (float
legalization). The audit against the direct emitter (`module_emit.odin`
`.Atomic` case, dispatching on `size_of(elem_of(ptr))` into the shared
`emit_lock_xadd_rcx` / `emit_lock_xchg_mem_rcx` /
`emit_lock_cmpxchg_mem_rcx` helpers, widths 1/2/4/8):

| type (storage) | ops | direct | SSA before | SSA after |
|---|---|---|---|---|
| bool (1) | xchg/CAS/RMW | byte lock ops | emitted | emitted |
| u8/i8 (1), u16/i16 (2), u32/i32 (4), int/u64 (8), pointers (8) | all | lock ops at width | emitted | emitted |
| enum over u8/u32 | xchg/CAS | lock ops at underlying width | emitted | emitted |
| bit_set, backing u8/u16/u32/u64 or implicit (1/2/4/8) | all RMW + CAS pair | lock ops at storage width | **declined (selector)** | emitted |
| bit_set, distinct wrapper of the above | or/CAS | lock ops at storage width | **declined (selector)** | emitted |
| f16 (2) | RMW/CAS/load/store | lock ops on the bits (add is bitwise xadd, not float add) | **declined (selector)** | emitted |
| f32/f64 | RMW/CAS | size-dispatched GP lock ops (bitwise) | declined at lowering (`atomic of unsupported type <t>`, value_class gate) | declined at lowering (unchanged) |
| bit_set 16 bytes (implicit 128-member / pair), i128/u128 | RMW/CAS | helpers truncate to the low 8 bytes (no correct width) | declined (lowering class / pair guard) | declined (unchanged, precise type-named message) |
| complex128/simd/wide aggregates | — | sema rejects as atomic types | — | — |

Fix:

- `sel_atomic_type_ok` (new, `ssa_select.odin`) gates only
  `Atomic_RMW`/`Atomic_CAS`: one-word bit sets at sizes 1/2/4/8 and f16
  at size 2 are admitted; everything else keeps the
  `sel_arith_type_ok` verdict, and wider bit sets stay declined. Both
  fail messages now name the type (`atomic read-modify-write of
  unsupported type (%s)`), matching the load/store messages.
- Encoder (`ssa_encode.odin`): the And/Or/Xor CAS loop now loads a
  bit_set at its storage width via `enc_load_bitset_raw`
  (zero-extended 1/2/4/8-byte load) instead of the 8-byte read
  `emit_load_int_from_mem_to_reg`'s fallback made for `.Bit_Set` — the
  bytes after a narrow set are a neighbouring field and must not enter
  the compare or leak into the result. (The direct emitter's loop
  still reads a full word; its compare/write widths already match
  asz, so memory semantics agree — only the leaked high bytes in an
  inline result differ, and SSA masks them away, next bullet.)
- RMW and CAS results for bit_sets are masked to the member bits with
  `emit_mask_bits` after the lock operation, the same invariant every
  SSA bit-set load maintains (the int-scalar normalize does not apply
  to `.Bit_Set` kind). The CAS-loop compare itself is deliberately not
  masked: expected must match memory bit-for-bit or the loop would
  never converge on out-of-range bits written by other means.
- `lower_atomic_pair` (`ir/lower.odin`) now computes the CAS `ok` flag
  by bit equality through the same helpers user equality uses —
  `bit_set_eq` word comparison for bit sets, a u16 bitcast comparison
  for f16 — instead of a bare icmp on the bit_set/f16 operand types,
  which selection rejects. (That icmp was the second gate the repros
  hit once RMW selection passed; user-level bit_set equality already
  went through `bit_set_eq`.)
- f16 needs no encoder change: values are GP bit patterns, the lock
  helpers take the 2-byte forms, and `emit_normalize_rax(.F16)` already
  zero-extends the result to 16 bits.

Semantics notes: atomic_and/or/xor on a bit_set are bitwise on the
storage word in both emitters; atomic_add/sub are integer add/sub of
the storage word (xadd, with a negated operand for sub), so e.g.
`atomic_add(&flags, {.Started})` on `{.Started, .Joined}` carries into
`.Done` — identical in direct, SSA, and the IR interpreter, and covered
by the new u8 test case. Narrow signed results: SSA sign/zero-extends
per kind (`emit_normalize_rax`) where the direct emitter leaves the
operand's high bytes in RAX for inline use (assignment through a sized
local store cleans both) — pre-existing for the integer kinds,
unchanged here.

Evidence:

- Minimized repro (core:thread shape: `bit_set[enum u8; u8]` flags with
  a sentinel neighbour byte, atomic_or/and/xor/add/sub/exchange/
  load/store/CAS-pair): direct exit 42; SSA before this change logged
  `ssa select failed: main (atomic read-modify-write of unsupported
  type)` and fell back (still 42 via direct); SSA after: `ssa emit:
  main`, exit 42. Same for a distinct bit_set wrapper, and for explicit
  u16/u32/u64 backings plus the implicit 2-byte form (sentinels intact
  at every width).
- f16 probe: direct `atomic_add` on f16 is bitwise (old bits returned,
  summed as u16); SSA after matches (exit 128 = low byte of the old
  f16 bits, identical direct/SSA, no selector failure).
- core:thread package demo (create/start/join/destroy): SSA build logs
  `ssa emit: __pkg31$_start` and `ssa emit: __pkg31$_join` and zero
  `atomic read-modify-write` failures in the whole build; the unix
  thread entry still falls back, now precisely for an unrelated plan
  demotion (its callee `_maybe_destroy_default_temp_allocator` needs a
  context the contextless entry cannot pass). Program runs identically
  (`worker ran` / `done 42`).
- `src/ir` 43/43 with `ODINC_BIN` set (direct + three SSA configurations
  per case): new INTERP cases `atomic_bit_set_u8_thread` (all RMW ops +
  load/store/CAS pair on the u8 thread shape, sentinel byte) and
  `atomic_bit_set_widths` (u16/u32/u64 backings + implicit 2-byte, CAS
  on the 4-byte form, exchange on the 8-byte form, sentinels at every
  width), each interpreted and compiled with zero fallbacks asserted.
- `src/backend/x64` 103/103 on the merged tree (102/102 at this
  milestone's base).

Remaining precise declines: bit_sets wider than one word (9–16 byte
pairs and memory sets) and i128/u128 atomics — declined in lowering
(`atomic of unsupported type`) or by the pair guard with the type
named; f32/f64 RMW/CAS declined in lowering as before. Load/store
were already emitted at every width above via `sel_mem_kind_ok`.

### M8.144 evidence

**Loop-carried splits on conditional latch edges, via an edge trampoline.**

Known gap 5's conditional-edge decline is closed. `ra_loop_split_plan` no
longer declines a Jcc in the tail region that targets a head-region block,
and a spanned loop's latch block now only needs an edge (Jmp or Jcc) to its
header. The mechanism is option (a) of the design survey - split the edge
in the rewrite: `ra_rewrite` redirects the Jcc to a fresh trampoline block
appended at the end of the rewritten function holding the slot->register
restore moves (both words of a 2-word value, collected per Jcc over every
split value whose tail covers it) followed by a jump to the Jcc's original
target. The alternatives were rejected for the shapes they cannot cover:

- Restoring before the Jcc (the unconditional-latch boundary moved to the
  branch) executes on the fallthrough exit too. The restore itself is
  flag-preserving, and post-loop reads of the split value come from the
  canonical slot, but it would clobber whatever live-out value the freed
  head register holds for the exit path - exactly the reuse the split
  exists to enable.
- A latch flag checked at the header adds state and a branch on every
  iteration, and still has to distinguish first entry from loop-carried
  entry.
- Store-through alone (option (c)) is already true - the at-def stores
  keep the slot canonical - but it only makes slot reads correct. The
  header reads come from the head register, which body values reuse after
  the split point, so a taken back edge without a restore reads a stale
  or foreign register.

Soundness, per edge case: first iteration entry reads the head register
filled by the initial definition (its at-def store also seeds the slot
before the header) before any body reuse; a taken conditional edge runs
the trampoline restore (slot is canonical: every definition reaching the
edge stored to it right after executing, including preheader phi copies
and entry parameters) and then the original target; the fallthrough exit
never enters the trampoline, reads the split value from the slot where
its position maps to the tail, and keeps any live-out value in the freed
register; exits through other branches are unchanged (slot reads,
dominance still gated by `ra_split_victim`); multiple split values on one
edge share one trampoline as one parallel batch (their head registers are
distinct - both heads cover the spanned header position); nested loops
take the per-value predicate (segment at the edge is the tail, target
before the split point), so an inner conditional edge to an outer header
restores for the outer loop too. The selector's own phi trampolines are
unchanged: a Cond_Br to a phi-bearing header already targets a trampoline
block after the split point, whose unconditional latch jump keeps the
existing restore after its phi copies - the new trampolines only take the
bare Jcc-to-head-region edges.

Remaining precise declines in `ra_loop_split_plan` (whole-segment spill
fallback retained): rematerializable values, Vec128 values, a value not
live-in to every spanned header, no tail segment, a latch block with no
edge to its header, and a conditional tail->head edge whose trampoline
cannot be placed safely - the function's last instruction can fall
through (appended blocks would be entered on that path; selector output
always ends in Ret/Ud2/Jmp, so this is hand-built MIR only), the Jcc sits
in a parallel group, or the target block opens with parallel phi copies
the restore would precede. The fallthrough-end shape is pinned by
`test_loop_carried_value_never_splits_on_fallthrough_conditional_latch`.

Evidence:

- `src/backend/x64` 109/109: the former decline test flipped to
  `test_loop_carried_value_splits_inside_loop`'s conditional twin
  `test_loop_carried_value_splits_on_conditional_latch` (head `loop_split`,
  tail spilled, freed register reused, Jcc redirected, Test still feeding
  it, trampoline after the fallthrough Ret holding slot->head restore then
  Jmp to the header) plus `test_loop_carried_pair_splits_on_conditional_latch`
  (both words restored in the trampoline, word 1 from slot-8). All run
  with the machine verifier (`verify=true`, pre- and post-rewrite).
- `src/ir` 43/43 with the new PAIR case `loop_carried_split_pair_cond_latch`
  (u128 accumulator under the 20-value pressure shape, infinite loop with
  a conditional `continue` at the tail and `break` otherwise): direct and
  SSA (linear/spill x passes on/off) agree on exit 42; constants
  probe(3)=87577, probe(0)=68114, probe(7)=113492 oracle-checked
  (the oracle rejects `proc() -> int` mains, so the oracle check used an
  os.exit wrapper). Linear/basic reports 10 splits for the build and the
  slot->register restores on the continue edge; `ODINC_DEBUG_SSA_VERIFY=1`
  passes on the case. Note the source shape reaches its header through
  the selector's phi trampoline (the unconditional restore after the phi
  copies); the appended-trampoline path itself is pinned by the hand-built
  MIR unit tests above, since selection trampolines every phi-bearing
  conditional edge before the allocator sees it.
- Before this change the flipped unit shape kept one segment (no
  `loop_split` mark, whole-register or whole-slot placement); after, it
  splits with the restore on the taken edge only.

## M8.150 Vec128 loop-carried splits

**Vec128 values split inside loops, restoring the whole vector at the latch.**

Known gap 5's Vec128 decline is closed. The decline in `ra_loop_split_plan`
(`fn.vregs[v].class == .Vec128`, justified by "the per-word boundary
machinery does not cover it") turned out to be the only Vec128-specific
assumption in the split path; every piece the plan relies on already treats
a Vec128 as the 1-word shape it is:

- Words/head register: `ra_vreg_words` returns 2 only for
  Pair_Int/Pair_Float, so a Vec128 head is one XMM register from
  `ra_pick_regs` (no partner search) and `loc.reg2` stays the 0
  no-partner sentinel the verifier requires of 1-word Active segments.
- Tail slot: `ra_vreg_bytes` is 16 for Vec128, so `ra_spill_seg` requests a
  16-byte slot and `ra_color_slots` colors it in the 16-byte class - the
  same heap the pair tails use. The layout is the one whole-value Vec128
  spills already use (one unaligned 16-byte movups at the slot distance).
- Header reservation: the split site appends a second `Ra_Reservation`
  only when `ra_vreg_words == 2`, so a Vec128 gets exactly one reservation
  - its head XMM register - which is also the only register the restore
  writes. No second-word reservation is needed because there is no second
  word register.
- Boundaries: at-def stores, segment-change moves and both latch restores
  carry `words = ra_vreg_words = 1` and the value's SIMD `type_id`;
  `ra_boundary_moves` emits one move and `ra_boundary_word`'s
  `words <= 1` path returns the whole locations (no slot-8 word). The
  encoder's `enc_vec_mov` emits that move as one 16-byte movups
  (Frame -> XMM restore and XMM -> Frame at-def store alike).
- Rewrite/trampolines: Vec128 operands are word 0, so `ra_map_operand`
  yields the XMM register or the Frame slot distance directly. The
  conditional-latch trampoline (M8.144) needs no Vec128 case: it collects
  the same boundaries per Jcc. Parallel batches go through
  `resolve_moves`, whose frame scratch temp is already sized 16 bytes in
  any function with a Vec128 vreg (`ra_layout_frame`).
- Verifier: already Vec128-aware from the whole-spill path
  (`vr_slot_words`/`vr_prov_words` count the 16-byte slot as two words;
  the Active bank check requires XMM with `reg2 == 0`).
- Rematerialization: `ra_remat_kind` never classifies a Vec128 (no
  materializable immediate form), so the plan's rematerializable decline
  is unaffected.

The change is the removal of the Vec128 clause from `ra_loop_split_plan`'s
decline (with the comment updated); conditional latches fall out of the
M8.144 trampoline design unchanged.

Repro (before/after on the same program: a `#force_no_inline` `#simd[4]f32`
accumulator phi, both lane extracts read at the body top and the vector
rewritten after the pressure of 20 float body values, not read after the
loop): before, the acc phi (v21 in the dump) was one whole-spilled segment
`[48,473)` at slot 88; after, it is a head segment `[48,179)` in XMM3 plus
a spilled tail `[179,473)` at slot 88, and the post-alloc latch block reads
`vec_add xmm2, [rbp-88], xmm2`, stores the updated vector back to
`[rbp-88]`, restores `mov xmm3, [rbp-88]` and only then jumps to the
header.

Evidence:

- `src/backend/x64` 111/111: new
  `test_loop_carried_vec128_splits_inside_loop` (loop_split head in one
  XMM with reg2 == 0, spilled 16-byte tail, freed XMM reused by a body
  value, one Vec128-typed slot->XMM restore immediately before the latch
  jump) and `test_loop_carried_vec128_splits_on_conditional_latch` (the
  same single 16-byte restore in the appended trampoline after the
  fallthrough Ret), both with the machine verifier on. Before the change
  both failed at the `loop_split` mark (109 pass / 2 fail) - the decline
  kept one whole segment.
- `src/ir` 45/45 with `ODINC_BIN` set, including the new PAIR case
  `loop_carried_split_vec128` (the repro shape as a whole program:
  direct, linear with passes on/off, and the all-spilled reference agree
  on exit 42). Constants probe(3)=172166, probe(0)=141520,
  probe(7)=191364 oracle-checked.
- `ODINC_DEBUG_SSA_VERIFY=1` passes on the probe program.

Remaining precise declines in `ra_loop_split_plan` (unchanged):
rematerializable values, a value not live-in to every spanned header, no
tail segment, a latch block with no edge to its header, a conditional
tail->head edge whose trampoline cannot be placed safely, and tails
`ra_split_victim`'s dominance check rejects.

## Known gaps / next

1. Aggregate coverage is partial: Blit/Mem_Zero
   are 16-byte-unrolled up to 512/1024 bytes (larger copies use `rep
   movsb`/`rep stosb`, M8.134, with the measured thresholds), runtime-size
   copies are dynamic rep ops, and stack-passed aggregate arguments stage
   through the same `sel_blit` copy at every size (M8.135; the old
   256-byte staging cap is gone). The callee-side incoming-stack copy
   still word-loops (no cap). Bit sets of every width are covered: up to 16 bytes
   they are one/two integer words, wider ones are memory objects with
   word-loop operations (M8.84), and `or_*` results of any memory class,
   wide sets included, lower too (M8.125).
2. ~~String/slice ordering/content compare is an IR loop per site; a shared
   emitted helper (like the direct emitter's ensure_type_equal helpers) would
   reduce IR size on large programs.~~ Closed by M8.131: `Mem_Cmp` lowers
   to one helper call per site (one emitted helper per unit/mode class).
3. The dynamic type info base unwrap (`type_info_base` of a runtime typeid)
   is lowered too (M8.119), including the `type_info_base`/`type_info_core`/
   `typeid_base`/`typeid_core` helpers. Everything on the old list -
   or-else (all operand forms), runtime type info lookup, `append` growth
   through the allocator, atomics, scalar sqrt (M8.137), `for` over
   strings, `component`, the C-varargs family and the machine-state
   builtins - is lowered and covered by SSA e2e cases.
4. The SSA-built compiler needs about twice the default stack to compile
   itself (segfaults at 8 MB, passes at 16 MB): SSA frames are larger and the
   compiler recurses deeply. (M8.130 widened alloca sharing slightly - probe
   frame sum -2.24%. M8.140 closed the compiler-generated half of the
   remaining call-argument escapes: sequential sret result buffers share
   slots, probe frame sum -15.4% / allocas -20.4% at HEAD. The rest are
   genuine user pointer arguments, which stay unshareable.)
5. Splitting inside loops for loop-carried values is supported for the
   unconditional-latch shapes, for 1-word and 2-word values alike (M8.129:
   per-range locations - register at the header, spill slot in the body -
   with a restore move at the latch; M8.137: a Pair_Int/Pair_Float head
   keeps both registers, its tail is the 16-byte slot pair and both words
   are restored), and for conditional tail->head edges since M8.144: the
   rewrite redirects the Jcc to a trampoline appended at the end of the
   function that restores the head register(s) from the slot and jumps to
   the original target, so only the taken edge restores. Vec128 values
   split with the 1-word shape since M8.150: one XMM head register (one
   header reservation), a 16-byte slot tail, and a single 16-byte restore
   move. Rematerializable heads split since M8.151: a `Const` head's tail
   is the rematerialized segment (uses are immediates, no slot), an
   `Addr` head's tail is its spill slot, and both restore by re-emitting
   the operand-free defining instruction into the head register at the
   latch or on the conditional-edge trampoline instead of loading the
   slot. Still declined,
   with precise reasons in `ra_loop_split_plan`: conditional edges whose
   trampoline cannot be placed safely (the function's last instruction
   can fall through into the appended blocks, the Jcc is in a parallel
   group, or the target block opens with parallel phi copies),
   rematerializable values that are not their interval's head segment,
   values not live-in to a spanned
   header, and splits whose tail reads `ra_split_victim`'s dominance check
   rejects (for example a post-loop read reachable through the header
   exit).
6. GVN, LICM or other global passes only behind measurements; the current
   list is deliberately minimal. Measured in M8.134: hand-hoisted
   variants of realistic loops (core:slice sort, single-invariant-op and
   invariant-load loops) show 0-7% headroom and sort's hot loops contain
   no invariant arithmetic, so no LICM was added.
7. Fallback census (M8.137): of 831 emitted fallbacks across five
   programs, 775 are structural procedure-kind leaves (foreign/asm/stub/
   builtin-wrapper). The remaining tractable-shaped declines, in order:
   2-word float conversions (16 emitted; needs the direct emitter's exact
   branched algorithms mirrored at IR level), complex32 (9; narrowing the
   blanket guard needs a full value-path audit), intrinsics-wrapper calls
   (6 emitted), 128-bit shifts by 2-word counts (4), atomic RMW operand
   type in core:thread (3), the alloca builtin (2; closed by M8.146 below).
   The one bst verifier failure (`tracking_allocator_proc` phi operands
   carry type 15 into type-17 phis) is closed by M8.143 below.

## M8.143 tracking_allocator_proc phi types (15 vs 17) closed

**Root cause.** Type 15 is `u64` and type 17 is `rawptr` (builtin ids).
`core:mem`'s `tracking_allocator_proc` takes `&m[k]` on its allocation
maps; `lower_map_lookup_run` computes the cell address purely as a `u64`
word (`data + (hash & ~63) + (1 << (hash & 63)) + cell offsets`, all
`Add`/`Mul`/`Shl` in `types.U64`), and `lower_map_index_addr` joined the
found/missing arms with `phi(types.RAWPTR, [cell_word, const_int U64 0])`:
both operands were `u64`, the phi was `rawptr`, and the strict verifier
(`mem_type_match`: a non-`Mem` phi type must match exactly) rejected the
pre-pass IR, so the procedure fell back via "IR passes produced invalid
IR" (bst: 315 emitted with verify vs 316 without; failing phis at
@b50/@b59/@b71/@b77, two incoming `u64` values each). The sibling
insert-retry site (`lower_map_index_addr_insert`, the multi-assign
`m[k1], m[k2] = ...` form) had the same latent shape through a `Select`:
`select_value(RAWPTR, found, cell_word, const RAWPTR 0)` - "arms must
match the result type" under verification (masked in the census because
no verified corpus program emitted through it).

**Why not the verifier, and why not `phi()` coercion.** The IR's other
instructions already require exact operand/result type equality; `Copy`
and `Bitcast` are the retagging ops, and the lowering's established idiom
for "same word, different type id" is `coerce_operand` (same class and
size -> `Bitcast`), which every other phi site already applies to its
operands (the allocator-error phis, the #soa gather phi via `as_type`).
Coercing inside the `phi()` builder is not sound: it runs in the join
block, the incoming blocks are already terminated, and a bitcast emitted
in the join does not dominate the incoming edge. The two `&m[k]` sites
were simply the ones that skipped the idiom. The fix therefore keeps the
verifier strict and retags at the source, in each incoming block.

**Fix.** Both sites now join at the contextual address type
`^elem` (`types.add_pointer(tt, e.type)` for the index expression)
instead of `rawptr`, with the cell word retagged by `coerce_operand` in
the hit/done block and the missing arm a `const_int` of `^elem`. `^elem`
(not `rawptr`) is required by the typed consumers the census shape also
exercised once the phi itself matched: a `^int` return
(`Ret: returned value has type rawptr, expected ^int`) and the
multi-assign stores through the address (`Store: operand is not a
pointer`). A first iteration joining at `rawptr` fixed bst (whose
consumer is a `rawptr` call argument, unchecked by the verifier) but
left that minimized shape invalid; joining at `^elem` fixes both.
Changes are confined to `lower_map_index_addr` and
`lower_map_index_addr_insert` in `src/ir/lower.odin`; no verifier,
regalloc or frame-layout code touched, and no procedure name is
special-cased - the rule is the general one the sibling sites already
follow.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`):

- Minimized repro (pre-fix): `get_ptr` (`return &m[k]`) failed with two
  `Phi: incoming value type 15 does not match phi type 17` errors and
  `put_two` (`m[1], m[2] = a, b`) with two `Select: arms must match`
  errors; post-fix both are SSA-emitted under
  `ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1` and the program
  exits 42, matching its direct build.
- bst (`-backend:ssa`, both verify knobs): 316 SSA-emitted procedures,
  identical to the no-verify run (was 315 vs 316), zero verifier
  failures, `__pkg16$tracking_allocator_proc` SSA-emitted (with a
  `ssa verify:` line), and the verify/no-verify program outputs are
  byte-identical.
- Regression coverage in `src/ir/lower_test.odin`: new
  `test_map_index_addr_ssa_verify` (the minimized program compiled with
  the real compiler under both verifiers; asserts `get_ptr` and
  `put_two` SSA-emit and the binary exits 42 - the in-memory
  `lower_and_verify` harness cannot lower maps, lacking the core:mem
  helpers, verified empirically: no procedure lowers there) and a
  `map_index_addr` PAIR case (direct-vs-SSA differential under both
  allocators and pass modes).
- Suites: `src/ir` 44/44 (`ODINC_BIN` set, so the compiled
  differentials run), `src/backend/x64` 103/103. No new verifier
  failures anywhere in these runs.
## M8.145 interpreter word-wise pair scalar ops

**Scalar IR ops on 2-word values execute both words in the IR interpreter.**

This closes the interpreter limitation recorded in the M8.138 and M8.141
sections above (append-only correction: their "the interpreter computes
whole-pair u128 arithmetic on the low word only" notes no longer hold for
the ops below; the M8.138 `loop_carried_split_pair` case stays a PAIR case
because it pins compiled allocator split behavior, and `pair_i128_arith`
stays PAIR as compiled coverage on top of the new INTERP case). Before,
`interp_eval` ran every scalar binary/unary op through `reg_int` on the low
word and zeroed the high word; `pair_scalar_ops` interpreted exit 1 (the
first add check), `pair_andnot` and `pair_float_conv` likewise, and the
count builtins failed with "unsupported instruction Clz" at every width.

Survey (what lowering actually emits on pairs, and what selection does with
it - the interpreter now mirrors the direct/oracle semantics in each row):

| IR op on a pair operand | emitted by lowering? | selection | interpreter now |
|---|---|---|---|
| Add/Sub, Pair_Int (non-bit-set) | yes, `lower_binary` fallthrough (negation is Sub-from-zero, abs a scalar Neg) | `sel_pair_addsub` 128-bit | 128-bit add/sub |
| Add/Sub, Bit_Set pair | no (word loops) | word-wise Or / AndNot | word-wise Or / AndNot |
| Mul, Pair_Int | no (`lower_mul_pair`) | `sel_pair_mul` | low-128 product (defensive) |
| Mul, Pair_Float (complex128 `*`) | yes, scalar Mul fallthrough | declines ("complex multiply") | declines precisely |
| And/Or/Xor | yes, fallthrough | `sel_pair_bin` word-wise | word-wise (Pair_Float on bit patterns) |
| AndNot (Not + And) | yes, fallthrough | declines the Not (`sel_un`) -> fallback | Not complements both words, so `&~` interprets |
| Shl/Shr/Sar | no for i128/u128 (`lower_shift_pair`; scalar form defensive) | `sel_pair_shift`, 1-word count, >=128 saturates | mirrors `sel_pair_shift` (count = low word) |
| SDiv/UDiv/SRem/URem | no (`lower_divmod_pair`) | declines (`sel_bin`) | declines precisely |
| Neg, Pair_Int / Pair_Float | yes (abs path / `-complex128`) | `sel_pair_neg` (~x+1 / components) | 128-bit negate / component FNeg |
| Not, Pair_Int | only via AndNot | declines | word-wise complement |
| FAdd/FSub/FMul/FDiv, Sqrt, FCmp on a pair | no | declines | declines precisely |
| FNeg, Pair_Float | no (Neg is emitted) | declines | component-wise (defensive) |
| ICmp | yes | `sel_pair_icmp` | pre-existing pair compare; Pair_Float added as bit-pattern word compare |
| Clz/Ctz/Popcount | scalar widths yes; u128 only via odinc-accepted builtins (the oracle rejects count builtins on u128) | declines pairs | implemented at every width (was unsupported for Clz/Ctz), 128-bit for pairs |
| Byte_Swap, Pair_Int | yes (builtin on u128) | `sel_pair_byte_swap` expands | byte-reverse across both words |
| Ext to Pair_Int / Trunc from Pair_Int | internal coercions only (user casts divert to Make_Pair/Pair_Lo) | declines both | Ext sign/zero-extends the high word; Trunc is the low word (unchanged); Pair_Float sources decline |
| SIToFP/UIToFP from Pair_Int; FPToSI/FPToUI to Pair_Int | yes (user casts) | declines (`sel_un`) | host 128-bit casts at the destination/source precision; NaN float->pair declines (below) |
| FPExt/FPTrunc on a pair | no | declines | declines precisely |
| Atomic_RMW/CAS on a pair | no (lowering declines, M8.139) | declines | declines precisely (was low-word) |

Float conversion evidence (three-way probes, direct vs oracle vs Python):
int->f32/f64 on u128/i128 (including the 2^64 tie-to-even values and
2^127/2^128 maxima) is correctly rounded and identical in both compilers;
float->pair is identical including saturating overflow and infinities.
NaN is the one divergence: the direct emitter keeps the cvttsd2si sentinel
bits (positive NaN -> 2^63 with a zero high word, negative NaN -> 0 for
unsigned / INT128_MIN for signed) while the oracle saturates, so the
interpreter declines NaN->pair conversions precisely instead of picking a
side. Count probes: odinc direct computes 128-bit
clz/ctz/count_ones on u128 (0 -> 128, pattern popcount 64) and SSA falls
back for those helpers ("ssa fallback: f (plan)"), as it does for u128 `&~`.

New coverage: INTERP cases `pair_scalar_ops` (u128/i128 add/sub/or/and/xor
with carry and borrow into the high word, negation incl. INT128_MIN, abs,
signed/unsigned compares across both words, the M8.141 natural shape
`(t << 64) | 5` as a runtime shift count incl. saturating counts via
`0 - 1`, complex128 negation, u128 byte_swap; zero SSA fallbacks asserted
by the compiled-differential harness) and `count_zeros_interp` (scalar
clz/ctz/count_ones at u64/u32/u16/u8 widths); standalone interp-only
`test_interp_pair_scalar_ops` for the shapes selection declines (`&~` on
u128/i128, u128 count builtins, float<->pair conversions incl. the
saturating and tie cases).

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`): interp-only `odin test src/ir` 44/44;
after `ODIN=/home/yuzer/code/Odin/odin ./build.sh`, the same with
`ODINC_BIN=$PWD/bin/odinc` 44/44 (15.3 s), including the
direct-vs-interpreted and SSA (linear/passes, linear/no-passes, spill)
exits matching on the new cases with zero fallbacks. `src/backend/x64`
untouched. Still open, unchanged: pair->pair Bitcast word handling in the
interpreter (concurrent work), Vec128 scalar arithmetic interpreting on
the low word, and the selection declines above (compiled u128 `&~`, pair
counts and float<->pair conversions still fall back to the direct emitter;
the interpreter is now ahead of selection on those shapes).

## M8.146 pclmulqdq intrinsics wrappers select in SSA (crc32 fold path)

The M8.137 census counted the intrinsics-wrapper family as emitted
fallbacks (`select: call to unsupported procedure kind`) at
`crc32_fold_128`, `_mm_clmulepi64_si128` and `adler32_simd`. Audit
(repro program calling `_mm_clmulepi64_si128` directly, a local
`crc32_fold_128` clone, and `hash.crc32`/`hash.adler32` over 520 bytes,
built `-backend:ssa ODINC_DEBUG_SSA=1`): the rejection is
`sel_call`'s stub-runtime-foreign gate. The wrappers are
`#force_inline` procs over the foreign `llvm.x86.pclmulqdq` declaration
(`llvm_pclmulqdq(a, b: __m128i, imm8: u8) -> __m128i`); the direct
emitter lowers that intrinsic at the call site (`emit_pclmulqdq` in
`intrinsics.odin`, constant or runtime-dispatched imm8) while the SSA
selector rejected every call to it, so each wrapper proc and caller
fell back whole.

Fix (selection only, no IR/lowering/interpreter change):
`sel_llvm_pclmulqdq` in `ssa_select.odin` intercepts a direct call to
the stub-runtime foreign callee whose `foreign_link_name` is exactly
`llvm.x86.pclmulqdq` before the generic rejection. It validates the
shape (no hidden result buffer, no context argument, three arguments,
all operands 128-bit Vec128 values) and resolves the imm8 as a
compile-time byte through the Copy/Ext/Trunc chain around
`cast(u8)IMM8` (`sel_const_u8`); anything else fails selection with a
precise reason. The call selects to a new MIR op `Vec_Pclmulqdq`
(appended at the end of `M_Op` in `ssa_mir.odin` so existing op values
do not move), encoded through `enc_vec_alu` (second operand staged in
the declared XMM1 scratch, first accumulated in the destination or
XMM0) with the existing `pclmulqdq_xmm_xmm` encoder. The generic
stub-foreign decline now names the LLVM intrinsic
(`call to unsupported LLVM intrinsic (llvm.x86.pclmulqdq.256, ...)`
instead of the bare procedure kind) for the wrappers that stay
declined.

Audit table (wrapper x before/after; select-failed lines in the repro
program: 14 before, 7 after):

| wrapper | before | after |
|---|---|---|
| `_mm_clmulepi64_si128` (128-bit) | select failed at `llvm_pclmulqdq` in the wrapper specializations and in direct callers (`fold`, `clmul00`) | SSA-emitted; imm8 `0x00/0x01/0x10/0x11` (and `0x22`, whose unused bits the instruction ignores) match a software carry-less multiply on zero, ones, mixed-sign and high-bit operands |
| `crc32_fold_128` (core:hash) | select failed (`llvm_pclmulqdq`) | SSA-emitted |
| `crc32_reduce_128` (direct `_mm_clmulepi64_si128` calls) | select failed | SSA-emitted |
| `hash.crc32` / `crc32_copy` hardware path (`crc32_hw_128`) | fell back with the fold procs | SSA-emitted; known vector `crc32("123456789") = 0xCBF43926`, seeded-split consistency and copy form identical to direct |
| `_mm256_clmulepi64_epi128` / `crc32_hw_256` fold | select failed (generic procedure-kind message) | still declined, precisely: `llvm.x86.pclmulqdq.256` (256-bit values are memory objects, not Vec128; the wide path stays direct) |
| `adler32_simd` (`_mm256_sad_epu8`, `_mm256_maddubs_epi16`, `_mm256_madd_epi16`) | select failed (generic) | still declined, precisely: `llvm.x86.avx2.psad.bw` / `pmadd.ub.sw` / `pmadd.wd` (256-bit forms; unchanged fallback) |
| runtime-imm8 `llvm.x86.pclmulqdq` foreign call | select failed (generic) | declined precisely (`pclmulqdq with a non-constant immediate`); the direct emitter's 4-way runtime dispatch still handles it via fallback |
| other direct-lowered intrinsics (SSE4.2 crc32 scalar, AES-NI, SHA-NI, `pshufb`, `cvtsd2ss`) | select failed (generic procedure-kind message) | unchanged fallback, decline now names the intrinsic (e.g. `llvm.x86.sse42.crc32.32.16`) |

Coverage: new PAIR case `pclmulqdq_crc32_fold` in
`src/ir/lower_test.odin` (PAIR only - the interpreter does not execute
the instruction): every imm8 half selection and the fold xor against a
software reference inside a `#force_no_inline` probe, plus the
`hash.crc32` known vector, seeded split and `crc32_copy` round-trip;
direct and SSA exits agree under linear/basic, linear/off and
spill/basic. The extracted existing e2e cases
`crc32_hw_matches_bitwise`, `crc32c_instruction`,
`pclmul_runtime_immediate`, `sse2_cvtsd2ss_intrinsic` and `vec128_ssa`
all build and run identically (exit 0) under both backends, and the
`vec128_ssa` emission pins still hold under `ODINC_DEBUG_SSA_VERIFY=1`
and `ODINC_DEBUG_IR_VERIFY=1`.

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`): after
`ODIN=/home/yuzer/code/Odin/odin ./build.sh` (exit 0, binary renewed),
`odin test src/backend/x64` 109/109 and `odin test src/ir` 46/46
(including the new PAIR case). Remaining in this family, unchanged:
the 256/512-bit pclmulqdq forms and the 256-bit AVX2 intrinsics behind
`adler32_simd` (precise declines above), a runtime imm8 operand
(precise decline, direct dispatch by fallback), and the scalar
SSE4.2/AES/SHA intrinsics the direct emitter lowers at call sites
(the same selector-intercept shape can take them one by one).

## M8.147 128-bit int <-> float conversions lowered exactly in SSA

**Problem.** `SIToFP`/`UIToFP`/`FPToSI`/`FPToUI` on a 128-bit integer
were declined by selection ("unary op on a 2-word value": 16 census
sites in `core:encoding/json` - `parse_float`, `unmarshal_scalar`,
`assign_int`, `integer_fits`). The direct emitter's sequences are
branched (`emit_i128_mag_to_f64`, `emit_f64x_to_i128`), so they could
not be mirrored as single MIR ops; a branchless `hi*2^64 + lo`
composition through f64 double-rounds. At IR level, though, the
algorithms can be mirrored as branchless `Select` sequences over the
two 64-bit words, needing no new IR or MIR ops.

**Fix** (`src/ir/lower_i128conv.odin`, wired into `lower_conversion`,
`convert_value` and `lower_f16_conversion` in `src/ir/lower.odin`):

- i128/u128 -> f64: conditional two's-complement negate for signed
  values, then the magnitude conversion of `emit_i128_mag_to_f64`:
  `hb = 63 - clz(hi)`, `s = hb + 12`, mantissa `mag >> s` split across
  the words at `s >= 64`, guard bit at position `s-1`, sticky = OR of
  the discarded low bits, round ties to even, mantissa overflow to
  2^53 renormalizes with exponent +1; `hi == 0` selects the plain
  u64->f64 conversion. The guard/sticky split is at `s > 64` (at
  `s == 64` the guard is lo's top bit). f32 truncates that f64, exactly
  as the direct emitter's `cvtsd2ss`.
- f32/f64 -> i128/u128: widen to f64, split the sign, saturate
  (|f| >= 2^127 signed, sign or |f| >= 2^128 unsigned), reconstruct
  the magnitude as `lo = trunc(rem)`, `hi = trunc(|f| * 2^-64)` with
  `rem = |f| - f64(hi) * 2^64` (the split at 2^64 goes through an
  exact subtract-2^63 u64 truncator mirroring `emit_f64x_to_u64`),
  then conditionally negate. `hi` is exact because it derives from a
  53-bit mantissa (`f64(hi)` never rounds) and the subtraction is
  exact because both terms are multiples of 2^(E-52). Every selected
  shift amount stays below 64, so selection's checked shifts and the
  interpreter's masked shifts agree on every selected value.
- f16 edges reuse the same sequences (i128 -> f64 -> f32 -> f16 bits;
  f16 -> f32 -> f64 -> i128), matching the direct emitter.

**Bit-exactness evidence** (flock-serialized builds, `ODINC_NO_CACHE=1`):

- Python simulation of `emit_f64x_to_i128` against exact truncation:
  0 mismatches over 600k random finite f64s. The i128->f32 via-f64
  double-rounding candidate `2^100 + 2^77 + 2^76 - 1` (just below an
  f32 tie that rounds up) rounds *up* through f64 and *down* in exact
  single rounding; the oracle also rounds up, i.e. oracle == direct on
  f32 as well (verified on the compiled binaries).
- Three-way compiled differential (oracle / odinc-direct / odinc-SSA,
  outputs as bit patterns): a curated corpus (42 u128 patterns incl.
  2^127, 2^127-1, 2^64±1, -2^127, ties at the guard bit, mantissa
  overflow `2^117-1`/`2^65-1`, and the f32 double-rounding candidates;
  32 f64 + 13 f32 patterns incl. ±inf, NaN, saturation thresholds) and
  a randomized corpus (2577 u128 + 70 negative + 2520 f64 + 505 f32 +
  205 f16 patterns, 5877 lines): SSA output is byte-identical to
  direct on all 6,452 lines (an `s == 64` guard-split bug found by the
  randomized corpus was fixed and is covered by `2^117-1`).
- A `core:encoding/json` + `core:strconv` probe (parse/format,
  unmarshal into i128/u128/f64, the census procedures): oracle ==
  direct == SSA byte-identical.
- Regression coverage in `src/ir/lower_test.odin`: an INTERP case
  (ties, overflow, saturation, truncation, infinities, f32 widening,
  direct NaN semantics) and a PAIR case (same edges plus f16, under
  both allocators and pass modes). Two localized interp fixes were
  needed: the interpreter had no `.Clz` case (added, operand-width
  masked like selection's), and its pair `Bitcast` dropped the high
  word (both words now preserved/reinterpreted).
- Suites: `src/ir` 45/45 (`ODINC_BIN` set), `src/backend/x64` 109/109.

**Declined / divergences.** None of the four directions is declined:
i128/u128 -> f32/f64 and f32/f64 -> i128/u128 (plus the f16 edges) all
lower. One pre-existing direct-vs-oracle divergence is inherited
deliberately: float -> i128/u128 of NaN leaks `cvttsd2si`'s indefinite
value through the direct emitter's unordered-compare saturation path
(+NaN -> 2^63 in magnitude, -NaN signed -> -(2^63)), while the oracle
saturates NaN by sign like an overflow. The SSA expansion mirrors the
direct emitter bit-for-bit here (backend policy: direct is the
reference); matching the oracle instead would be a one-line saturation
condition (`sat_c |= is_nan`) if the direct backend is ever fixed.
## M8.148 cyclic deep equality: Deep_Eq helper cut-over

**Cyclic type graphs no longer overflow the compiler stack in SSA lowering;
they cut over to the per-type equality helper and SSA-emit natively.**

Before, building a cyclic-type equality program with `-backend:ssa`
segfaulted the compiler (exit 139) in `lower_deep_eq`'s recursion: struct
fields, union variants and slice elements expand the comparison inline per
type, and a graph like `Cyc -> Agg -> []Cyc2 -> Cyc2 -> Cyc` (the e2e
`cyclic_union_deep_equal` case, and OLS's `SymbolValue` shape) has no
compile-time base case. This is the SSA twin of the direct emitter's fix
(3c97971, `emit_deep_eq_depth`).

How it works now:

- `lower_eq_addr_check` tracks the distinct-resolved types on its current
  expansion path (`Lowerer.eq_stack[64]`/`eq_depth`, pushed/popped around
  the inner expansion). A repeat — or the depth cap — emits one `Deep_Eq`
  IR instruction instead of recursing. Sibling fields/variants/elements
  pop back, so shared (non-cyclic) subtypes still expand inline.
- `Deep_Eq` (new IR op, `int_value` = compared type, two address operands,
  INT 1/0 result, Mem_Cmp-shaped) selects to a `Helper_Call` with a
  negative `deep_eq_key(tid)` immediate: parallel moves into RDI/RSI, and
  the encoder records a `Deep_Eq_Pending` fixup for `finish_module`, which
  materializes the direct emitter's `ensure_type_equal` helper there —
  the same conversion the direct cut-over uses, so the existing
  cache guards (`helpers_empty_now`, pkg-emit rejection) cover SSA calls
  too. Helper ABI is `(lhs_addr, rhs_addr) -> bool`.
- Dynamic-array fields (`lower_eq_mem_check`'s `.Dynamic` case) take the
  same cut-over instead of declining: the helper lengths-checks and walks
  elements, so a `[dynamic]Cyc` field compares by contents, not header
  words. (A top-level `[dynamic]T == [dynamic]T` stays a sema error, as
  in the reference.)
- The interpreter mirrors the helper (`interp_deep_eq_at`): field-wise
  structs (raw bytes for `#simple`/bit-fields), tag + active variant for
  unions, length + element-wise slices/dynamics, content strings/cstrings,
  IEEE f32/f64, raw bytes for scalar kinds (pointers by identity).

Evidence: the e2e `cyclic_union_deep_equal` program went from segfault
(139, after sema) to building and exiting 42 under `-backend:ssa` in all
three configurations (linear/passes, linear/no-passes, spill/passes);
its `main` still falls back for an unrelated pre-existing reason
("append without an available context allocator"), exactly as before.
A `#force_no_inline` probe doing the same comparison SSA-emits with zero
fallbacks (2 emitted / 0 fell back; the dynamic-field variant's probe
emits too), in the interpreter and in compiled binaries alike. New
coverage: INTERP case `cyclic_union_deep_equal` (zero-fallback compiled
differential) and PAIR case `cyclic_union_deep_equal_dyn`.

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`): `odin test src/ir` interp-only 46/46;
with `ODINC_BIN=$PWD/bin/odinc` 46/46 (15.9 s), including the new cases in
all SSA configurations; `odin test src/backend/x64` 109/109. Cache-enabled
repeat builds of the repro (SSA) also stay green (the pending cut-overs
keep the emit-for-caching guards honest).
## M8.151 rematerializable loop-carried splits

**Rematerializable values now split inside loops they are live-in to,
with the latch restore re-emitting the definition instead of loading a
slot.** `ra_loop_split_plan` previously declined every rematerializable
victim (`iv.remat != .None`), so a loop-carried constant or address under
pressure fell back to a whole-segment spill. The plan now approves a
rematerializable victim exactly when it is the head of its interval
(first segment, segment start == interval start, template present);
`ra_split_victim` gains a `loop_remat` mode for that first split, and
`ra_rewrite` carries `remat_inst` on the latch/trampoline restore
boundary (unconditional edges through `ra_emit_boundaries`, conditional
edges through the M8.144 trampoline emission, which now emits the
templates after the parallel moves exactly like `ra_emit_boundaries`).
The template destination follows the head location's bank (GP or XMM),
and the per-batch remat list is unbounded (a latch may restore several
rematerialized splits; the old fixed cap of four would have dropped the
rest).

Kinds (`ra_remat_kind` is the only classifier, and it guarantees exactly
one definition and an operand-free template for both):

| Kind | Template | Tail | Restore |
|---|---|---|---|
| `Const` (`Mov_Imm`, imm <= 0xffff_ffff) | `imm` only | the rematerialized segment (every tail use is the immediate; no slot written, no store-dominance check needed) | re-emit `Mov_Imm` into the head register |
| `Addr` (`Alloca`/`Global_Addr`/`Proc_Addr`) | `imm` only (laid-out frame offset, global/procedure index) | plain spill slot (the at-def store feeds tail uses; a `.Remat` tail cannot serve Addr uses, which need a register, not an immediate) | re-emit the address definition into the head register, ignoring the slot |

Both templates are operand-free, so re-emission at the latch/trampoline
needs no operand to still hold its value there and no domination of the
latch by the definition - the constraints a hypothetical `Mov reg,reg`
copy kind would have faced. No such kind exists in `ra_remat_kind`, so
there is nothing further to support. Declined precisely, on top of all
the pre-existing plan declines (not live-in to a spanned header, no
latch edge, unsafe trampoline placement, tail dominance for slot tails):
a rematerializable value that is not its interval's head segment (a
second-split `Const` tail is already rematerialized and has no head
register to restore into), and one with no template instruction.
2-word and Vec128 values are unchanged (`ra_remat_kind` returns `.None`
for them; they split through the slot shapes of M8.137/M8.150).

Evidence (flock-serialized, `ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`):

- `src/backend/x64` 114/114 (was 111/111): new
  `test_loop_carried_const_splits_inside_loop` (head register + remat
  tail, freed register reused, `Mov_Imm 9` restore immediately before
  the latch jump), `test_loop_carried_const_splits_on_conditional_latch`
  (restore only in the trampoline after the fallthrough `Ret`), and
  `test_loop_carried_addr_splits_inside_loop` (slot tail, re-emitted
  `Alloca` restore); all run the machine verifier (`verify=true`). The
  old single-use decline test
  (`test_loop_carried_const_never_splits_inside_loop`) now pins the
  precise remaining behavior: a single-use const is rematerialized as a
  whole (`state == Remat`, one segment, no split needed).
- `src/ir` 46/46 with `ODINC_BIN` set, including the new PAIR case
  `loop_carried_split_remat` (a `k := 9` constant proc on an
  unconditional latch and a `p := &g_val` address proc on a conditional
  `continue` latch, both under the 20-value pressure shape; direct,
  linear/passes, linear/no-passes and spill exits agree, values
  oracle-checked: const 44040/34320/57000, addr 43560/33600/56840 for
  seeds 3/0/7).

## M8.149 the user's intrinsics.alloca lowered (dynamic stack blocks)

**Shape found.** The M8.137 census sites (`scan_duplicate_keys`,
`unmarshal_struct` in core:encoding/json) are not constant-size: sizes are
`len(fields)*size_of(string)+1`, `(len(fields)+7)/8+1`, `(using_count+7)/8+1`
at alignments 8/1. Sema produced a checked `.Alloca` with only `args[0]`
(the size) - the alignment operand was checked and discarded - and the
direct emitter rounds the size to 16, subtracts from rsp, and ignores the
requested alignment entirely.

**Design.** A runtime size becomes the dynamic IR form (`size == -1` with
the byte count as the single operand; verifier, dump and interpreter
handle it, mem2reg/GVN/DCE already exclude or handle it safely). A
constant size up to 1 MiB becomes a static frame slot; larger constants
take the dynamic form with a constant operand. Sema now keeps the
alignment expression as `args[1]` (the direct emitter ignores it; checked
content hashing and inline substitution walk `args` generically). The
lowering honors a constant power-of-two alignment (minimum 16, matching
the direct emitter's guarantee) and declines a non-constant or
non-power-of-two alignment precisely. The encoder lowers rsp by the
aligned size plus a reserve of the procedure's outgoing-stack area, aligns
rsp itself, and returns `rsp + reserve` as the block: with rsp lowered,
the next call stages stack arguments at `[rsp+off]` and the callee reads
them there, so the reserve keeps that staging (and the callee frame below
rsp) out of every live block; older blocks' reserves are dead gaps. The
shared epilogue (`mov rsp, rbp`, or the over-aligned save slot) reclaims
all blocks at once, exactly like the direct emitter. No stack probing -
the direct emitter probes nothing either, so a huge sparse alloca faults
the same way in both backends. Static allocas, the frame layout and
alloca sharing are untouched for the dynamic form (regalloc skips
`size < 0` in layout, max-alignment and rematerialization; the machine
verifier's frame checks skip it too).

Two wrong turns were measured and discarded on the json repro: restoring
rsp to the frame bottom around stack-argument calls (the callee frame
then overwrites the dynamic blocks below it) and rbp-relative outgoing
addressing (the callee still reads stack arguments relative to the
actual rsp at the call). The reserve formulation is the one that keeps
both the staging and the callee frame out of the blocks.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`):

- Before: a program using const + dynamic + align-32 allocas fell back
  (`ssa fallback: main (plan)`, `unsupported expression: Alloca`) and the
  align-32 result was address-dependent (`aligned false` on one run).
  After: `main` is SSA-emitted under both allocators
  (`const 1720 dyn 820 aligned true vals 7 8`, matching direct except the
  alignment, which the direct emitter does not guarantee).
- A loop-carried dynamic alloca followed by a 10-argument call (stack
  staging plus a 32-byte by-value aggregate) with the block re-read after
  every call: exit 42 under both allocators, matching direct; developed
  against an argument-echo variant that exposed both discarded designs.
- core:encoding/json unmarshal of a struct: `scan_duplicate_keys` and
  `unmarshal_struct` are SSA-emitted (no fallback lines under
  `ODINC_DEBUG_SSA=1`), output identical to direct under both allocators,
  clean under `ODINC_DEBUG_SSA_VERIFY=1`.
- Regression coverage in `src/ir/lower_test.odin`: `alloca_scratch`
  INTERP case (const + two dynamic blocks, one filled through a
  `#force_no_inline` callee and re-read after a second allocation; the
  harness pins zero fallbacks), `alloca_dynamic_stack_args_pair` PAIR
  case (loop dynamic alloca + stack-argument call + Wide aggregate,
  block re-verified after the call), and `alloca_over_aligned` ALIGN case
  (32-byte constant and 64-byte dynamic alignment, SSA-only since the
  direct emitter guarantees only 16).
- Suites: `src/ir` 45/45, `src/backend/x64` 109/109 (`ODINC_BIN` set).

## M8.152 Vec128 lane arithmetic in the IR interpreter

The interpreter held a Vec128 value as two machine words (`Reg.i`/`Reg.i2`)
but dispatched the scalar IR ops on it through the one-word paths:
`Add`/`Sub`/`Mul`/`And`/`Or`/`Xor`/shifts/`Neg`/`Not` computed on the low
word and dropped the high word, `FAdd`..`FDiv` read the unused float fields
(zero), integer div/rem divided the low words, `Vec_Shuffle` was not
implemented at all ("unsupported instruction"), and `ICmp`/`FCmp`/
conversions/counts compared or converted the low word only. Selection
(`sel_vec_bin`) lowers the same scalar IR ops on a Vec128 class to the
packed MIR forms (`Vec_Add` .. `Vec_Xor`, packed shifts), so the
interpreter now executes them lane-wise (`interp_vec_bin` /
`interp_vec_neg` / `interp_vec_shuffle` in `src/ir/interp.odin`), mirroring
the packed forms where selection emits them and the direct emitter's lane
loop where selection declines the shape (the procedure then falls back to
the direct emitter when compiled, so compiled results are the direct
ones). Facts that pin the semantics:

- Float lanes arrive as the integer IR ops: lowering emits `Add`/`Sub`/
  `Mul`/`UDiv` (not `FAdd`..) on a float Vec128, and selection maps them to
  `Vec_Add`/`Vec_Sub`/`Vec_Mul`/`Vec_Div` packed float forms. The
  interpreter therefore computes float lanes for those ops (and for the
  `F*` spellings, should they ever appear), rounding f32 lanes per lane.
- Shifts follow the encoder's scalar fallback, which is also the direct
  emitter's lane loop: the lane widens to 64 bits (zero-extended, or
  sign-extended for `Sar`), the count - a scalar U64 or a per-lane count
  vector, read as the lane's bit pattern - is masked to 6 bits, and the
  result truncates to the lane width. Probed on the direct emitter (and
  identical under `-backend:ssa`): counts 32/33/63/64/65/127/128/255 on
  u8/u16/i32/u64 lanes wrap through the mask (e.g. `1 << 64 == 1`,
  `-8 >> 65 == -4`), and an f32 count lane shifts by its bit pattern
  (`1.1f` shifts by 13).
- f16 arithmetic (`+ - * /`, min/max, negation) never reaches the
  interpreter as a scalar op: lowering diverts it to the memory lane loop.
  A scalar op on f16 lanes that did reach it is declined with selection's
  "f16 vector operation" message; f16 bitwise/shift shapes stay on the
  integer bit-pattern paths (whole-word bitwise, 16-bit pattern shifts).

Op table (scalar IR ops on Vec128 operands):

| IR op | lanes | interpreter | selection |
|-------|-------|-------------|-----------|
| Add, Sub | int (wrap), f32/f64 | lane-wise | Vec_Add/Vec_Sub packed |
| Mul | f32/f64 | lane-wise | Vec_Mul packed |
| Mul | int | lane-wise (standalone test) | declines ("unsupported integer vector operation") |
| SDiv/UDiv (float `/`) | f32/f64 | lane-wise float div | Vec_Div packed |
| SDiv/UDiv/SRem/URem | int | lane-wise (unreachable from checker-legal source: int simd `/`/`%` are rejected) | declines |
| FAdd/FSub/FMul/FDiv | f32/f64 | lane-wise (not emitted by lowering today) | Vec_* via sel_bin |
| And, Or, Xor | any (incl. f16 patterns) | whole-word bitwise | Vec_And/Or/Xor (declines f16) |
| Shl, Shr, Sar | int lanes, scalar or vector counts | 64-bit widen + count&63 + truncate | Vec_Shl/Shr/Shr_A |
| Shl, Shr, Sar | float/f16 lane patterns | bit-pattern shifts (standalone test) | declines |
| Neg | int wrap, float/f16 sign flip | lane-wise (standalone test) | declines ("unsupported vector unary operation") |
| Not (`~`, `&~` half) | any | whole-word complement (standalone test) | declines |
| Add/Sub/Mul/div/rem | f16 lanes | declined: "f16 vector operation" | declines (lowering diverts) |
| Rem/Mod | float lanes | declined: "unsupported float vector operation" | declines |
| Vec_Shuffle | packed pshufd + general lane form | implemented | Vec_Shuffle / memory expansion |
| Vec_Cmp, Vec_Select, Vec_Reduce | - | already lane-wise; non-vector operands now declined precisely | matching declines |
| ICmp, FCmp | - | declined: "vector comparison" (lane compares are Vec_Cmp) | declines |
| Ext, Trunc | - | declined: "extend/truncate of a vector value" | declines |
| SIToFP/UIToFP/FPToSI/FPToUI/FPExt/FPTrunc | - | declined: "conversion of a vector value" | declines |
| Clz/Ctz/Popcount, Byte_Swap, Sqrt | - | declined: "unsupported vector unary operation" | declines |
| Bitcast | Vec128 <-> Vec128 | whole-word move (already) | whole-XMM move |
| Bitcast | Vec128 <-> non-vector | declined: "bitcast between a vector and a non-vector value" | declines |
| Const_Int | non-zero Vec128 | declined: "non-zero vector constant" | declines |
| Make_Pair/Pair_Lo/Pair_Hi, Select, Copy, calls | - | unchanged (whole Reg passes through) | whole-value moves |

A scalar (non-Vec128) operand to a non-shift vector op is declined with
selection's "scalar operand to a vector operation"; per-lane integer
division by zero errors with the lane index. Nothing computes on the low
word any more.

Regression coverage in `src/ir/lower_test.odin`: three INTERP cases
(selection-supported shapes, so the compiled-differential harness asserts
zero SSA fallbacks under linear/passes, linear/no-passes and spill/passes
and compares against the direct emitter) - `vec128_int_arith` (i32/u8/u16/
i64/u64 add/sub/bitwise plus scalar and vector shift counts past the lane
width), `vec128_float_arith` (f32/f64 add/sub/mul/div, per-lane f32
rounding, infinities and NaN lanes) and `vec128_shuffle` (pshufd swizzle,
mixed-source and narrow-lane general shuffles, lane extract/replace) - and
`test_interp_vec128_scalar_ops` for the selection-declined shapes the
interpreter still executes (integer multiply, negation/complement/`&~`,
float/f16 bit-pattern shifts), following the M8.145 pair pattern.

Before/after (new cases against the pre-change interpreter, stashed):
`vec128_int_arith` interpreted 1, `vec128_float_arith` interpreted 1,
`vec128_shuffle` failed with "unsupported instruction Vec_Shuffle", and
all four standalone cases returned their early failure codes (1/2). After:
every lane check returns 42.

Suites: `src/ir` 47/47 (`ODINC_BIN` set), `src/backend/x64` 111/111.
## M8.153 adler256 sad/madd intrinsics select in SSA (256-bit lane decomposition)

The four remaining census declines from M8.148 were the 256-bit
intrinsics behind `core:hash` `adler32_simd`
(`core/hash/adler32_amd64.odin`): `_mm256_sad_epu8`, `_mm256_maddubs_epi16`
and `_mm256_madd_epi16` (plus its `_mm256_add_epi64`/`set*`/`loadu`
companions, which are ordinary SIMD ops, not foreign intrinsics), the
runtime-imm8 form of `llvm.x86.pclmulqdq`, and `llvm.x86.pclmulqdq.256`
behind `crc32_hw_256`. Audit repro (one `#force_no_inline` wrapper per
intrinsic plus `hash.adler32` over 600 bytes, `-backend:ssa
ODINC_DEBUG_SSA=1`): 15 `select failed` lines before, each wrapper
rejected at `sel_call`'s stub-runtime-foreign gate naming
`llvm.x86.avx2.psad.bw` / `pmadd.ub.sw` / `pmadd.wd` /
`llvm.x86.pclmulqdq.256` and the 128-bit `llvm.x86.sse2.psad.bw` /
`pmadd.wd` / `llvm.x86.ssse3.pmadd.ub.sw.128` forms. The direct emitter
stubbed all of them to zero/garbage (the AVX2 CPUID bit stays masked
in `intrinsics.odin`, so stdlib runtime-detected paths never execute
them; only explicit `enable_target_feature` callers saw the stub).

Fix (selection + encoding, no IR/lowering change): new MIR ops
`Vec_Psadbw`, `Vec_Pmaddwd`, `Vec_Pmaddubsw` appended after
`Vec_Pclmulqdq` in `ssa_mir.odin`, encoded in `enc_vec_alu` through new
`psadbw_xmm_xmm` / `pmaddwd_xmm_xmm` / `pmaddubsw_xmm_xmm` helpers in
`encoder.odin` (66 0F F6, 66 0F F5, 66 0F38 04). `sel_llvm_adler_intrinsic`
in `ssa_select.odin` intercepts the exact foreign link names before the
generic rejection, following the M8.146 pclmulqdq pattern:

- 128-bit forms validate the pclmulqdq shape (no hidden buffer, no
  context, two Vec128 operands, Vec128 result) and select to one MIR op.
- 256-bit forms validate the wide shape instead: hidden result buffer
  (op 1, no SSA result), the callee signature is two 32-byte vector
  parameters (plus a 1-byte imm8 for `pclmulqdq.256`) returning 32
  bytes, and out/a/b are single-word addresses (Mem values or their
  staged pointers; the lowering passes ^u8 after the wrappers'
  transmutes, so the 32-byte shape is checked on the signature).
  Each form then selects as two lane-wise applications of the 128-bit
  op - load lane from [addr+16*lane], operate, store to the result
  buffer lane - which matches the lane-local AVX2 semantics, is
  alias-safe per lane (read-before-write), and handles `pclmulqdq.256`
  through the existing `Vec_Pclmulqdq` with a constant imm8 resolved by
  `sel_const_u8`. Anything else fails selection with a precise reason.

The direct emitter lowers the same link names in `intrinsics.odin`
(`emit_sse_binop` for the 128-bit forms; new `emit_sse_binop256` /
`emit_pclmulqdq256` computing both lanes into xmm0/xmm1, the caller's
>16-byte SIMD return convention), so direct and SSA now agree with the
oracle instead of the stub. `pclmulqdq.256` with a runtime imm8 declines
in both (direct returns false before emitting, leaving the pre-existing
stub call; SSA declines precisely) - unchanged behavior.

Audit table (wrapper x before/after; select-failed lines in the repro
program: 15 before, 0 after):

| wrapper | before | after |
|---|---|---|
| `_mm256_sad_epu8` (`llvm.x86.avx2.psad.bw`) | select failed; direct stub zero/garbage | SSA-emitted (2 lane ops through the hidden buffer); direct == oracle |
| `_mm256_maddubs_epi16` (`llvm.x86.avx2.pmadd.ub.sw`) | select failed; direct stub | SSA-emitted; saturation matches scalar reference |
| `_mm256_madd_epi16` (`llvm.x86.avx2.pmadd.wd`) | select failed; direct stub | SSA-emitted; direct == oracle |
| `_mm256_clmulepi64_epi128` (`llvm.x86.pclmulqdq.256`, imm8 0x00/0x11) | select failed (`pclmulqdq.256` decline) | SSA-emitted lane-wise via `Vec_Pclmulqdq`; direct == oracle |
| `_mm_sad_epu8` / `_mm_madd_epi16` / `_mm_maddubs_epi16` (128-bit) | select failed; direct stub | SSA-emitted (1 MIR op); direct == oracle |
| `adler32_simd` (whole proc) | select failed at `psad.bw` | SSA-emitted (and `_mm256_add_epi64`); still not executed under odinc since the CPUID AVX2 mask routes `hash.adler32` to its scalar path |
| `hash.adler32` (entry proc) | lower failed (Bytes->Lanes conversion), direct fallback | unchanged fallback for that unrelated conversion; result identical |
| runtime-imm8 `llvm.x86.pclmulqdq` / `.256` | precise decline (128) / stub (256) | unchanged precise declines; 128-bit direct dispatch by fallback still runs the extracted e2e case |
| `llvm.x86.pclmulqdq.512`, `mpsadbw` forms | precise/generic decline | unchanged precise declines naming the intrinsic |

Coverage: new PAIR case `adler256_intrinsics` in `src/ir/lower_test.odin`
(PAIR only - the interpreter does not execute these instructions):
all three 256-bit and three 128-bit wrappers plus both pclmulqdq.256
imm8 selections against scalar references inside a
`#force_no_inline` probe (including pmaddubsw saturation and the
sign-mixed patterns), plus `hash.adler32` over 600 bytes against a
scalar Adler loop; direct, SSA and oracle exits agree (verified
standalone under linear, spill and the oracle). The extracted existing
e2e cases `crc32_hw_matches_bitwise`, `crc32c_instruction`,
`pclmul_runtime_immediate`, `sse2_cvtsd2ss_intrinsic` and `vec128_ssa`
build and run exit 0 under both backends; the repro and pair programs
are clean under `ODINC_DEBUG_SSA_VERIFY=1` + `ODINC_DEBUG_IR_VERIFY=1`.

Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): after
`ODIN=/home/$USER/code/Odin/odin ./build.sh` (exit 0, binary renewed),
`odin test src/backend/x64` 111/111 and `odin test src/ir` 46/46
(including the new PAIR case, confirmed in-suite by a temporary
syntax-break mutation naming `adler256_intrinsics`). Remaining in this
family: runtime-imm8 pclmulqdq (128 and 256 forms, precise declines,
direct 128-bit dispatch by fallback), `pclmulqdq.512`, the `mpsadbw`
forms, and lifting the CPUID AVX2 mask only when the rest of the AVX2
intrinsic surface is lowered.

## M8.154 full OLS build under -backend:ssa: crash fixed, build completes

**Outcome.** A full build of OLS (`/home/yuzer/code/ols/src/main.odin`,
`-collection:src=/home/yuzer/code/ols/src -no-bounds-check -o:speed
-define:VERSION=dev -backend:ssa`, `ODINC_NO_CACHE=1`, `ODINC_DEBUG_SSA=1`)
now completes: exit 0 in 6.1 s wall, max RSS 3,085,344 KB (~3.1 GB, well
under the 8 GB stop line), binary 8,764,240 bytes. It prints
`ols version dev` for `version` and emits the `Starting Odin Language
Server dev` logMessage on stdin, like the direct build. Before the fix
the same build died after ~3.4 s with exit 132 (bounds trap):
`src/ir/simplify.odin(375:13) Bounds check failed: 4294967295 is out of
range 0..<148` — `uf_find` in copy propagation, indexing the union-find
parent by `INVALID_VALUE`. The failing procedure was
`__pkg41$collect_fake_methods$file11` (OLS `server/collector.odin`).

**Root cause.** `lower_or_expr` had no map-Index case. For
`sym := pkg.symbols[name] or_continue` (a memory-class map value used for
its value) the generic tail evaluated the guarded-load phi, checked *the
value itself* as an aggregate error (proceed iff its first two words are
zero — the wrong condition, inverted for found entries and taken for
missing keys), and returned `INVALID_VALUE`. The Init_Locals generic path
then blitted the local from that invalid operand
(`blit %10, %4294967295, 520` in the verifier dump). The same
return-INVALID pattern sat in the single-result-call and generic tails
for any or_* used for its value.

**Fix** (`src/ir/lower.odin`, `lower_or_expr`): a map-Index case mirroring
`lower_or_else` (one lookup, `lower_or_check` on the found flag, payload
address for memory-class values / a load otherwise), and the
single-result-call and generic tails now return the evaluated value when
the or_* expression has a value type. No direct-emitter or
`module_emit.odin` change; OLS sources untouched (read-only input).

**Safety net** (`src/ir/passes.odin`): `run_passes` now scans operand
ranges (`operands_in_range`) before mem2reg when `verify_each` is off and
declines the procedure (`IR passes produced invalid IR` -> direct
fallback) if any non-block operand is out of range. The passes index the
value table by operand throughout; an unchecked sub-lowering failure must
fall back, never crash the compiler. OLS counts are identical with the
guard (3127 emitted / 388 fallback both runs), so it has no false
positives on this program; the full verifier stays a debug/test aid.

**Minimized repro evidence.** A small program with the OLS shape
(`sym := pkg.symbols[name] or_continue` into a 360-byte struct local,
then `#partial switch _ in sym.value` passing `sym` by value): before,
`-backend:ssa` exits 132 at `simplify.odin(375)` (`0..<103`) and, under
`ODINC_DEBUG_IR_VERIFY=1`, reports `blit %7, %4294967295, 360` at the
pipeline input; after, it builds and SSA-emits `collect` in both modes
and prints 198, identical to the direct emitter and the oracle. New
corpus coverage: PAIR case `map_index_or_continue_value` (memory-class
and scalar `m[k] or_continue` values, missing keys skipped).

**OLS fallback census (M8.137 method).** Plan attempts 5931 procedures;
1828 failed lowering, 1 failed selection. Emitted instances: 3515, of
which 3127 SSA-emitted (89.0%) and 388 direct fallbacks, joined to their
own plan-failure reason:

| fallback reason (emitted-joined) | count | example procs |
| --- | --- | --- |
| `unsupported procedure kind` (lower gate: foreign/asm/stub/builtin-wrapper runtime leaves) | 339 | `default_context`, `map_lookup_dynamic`, `new_aligned$N` specializations |
| `unsupported multi-result expression` | 22 | `_reader_proc`, `resolve_hover_information`, `_marshal_into_encoder` |
| `unsupported expression: Unaligned_Store` | 7 | `_encode_u16_exact`, `_encode_u32_exact`, `_encode_f16` |
| no own failure (call-graph/context demotion) | 5 | `get_args$file21`, `tag_register_type` |
| `multi-return assignment type mismatch` | 3 | `_encode_bytes`, `decode` |
| `comparison of map[..].. values` | 3 | `get_full_symbol_from_selector`, `unmarshal` |
| `complex32 component access` | 2 | `marshal_to_writer` |
| `unsupported expression: Alloca` | 2 | `scan_duplicate_keys`, `unmarshal_struct` |
| singles: `slice of unsupported type`, `unsupported global '__pkg17$environ'`, selection `comparison of unsupported type`, `unsupported lvalue: Type_Assert`, `multi-return value type mismatch (Type_Info_Of)` | 1 each | `_copy_buffer`, `export_cstring_environment`, `_maybe_destroy_default_temp_allocator`, `resolve_poly_union`, `unmarshal_array_storage` |

**Remaining verifier-invalid inputs (not crashes).** With
`ODINC_DEBUG_IR_VERIFY=1` the OLS build still completes (3123 emitted);
4 procedures are verifier-invalid at pipeline input, all type-only
mismatches that emit fine in production (pointer-width compatible) and
decline precisely under verify: `visit_function` (Load result type),
`parse_file` (Phi incoming type), `float_of_size` (Ret `rawptr` vs
`^Type_Info`), `internal_int_bitfield_extract` (Phi incoming type).
Pre-fix there were 7 — the three `INVALID_VALUE` blit procedures
(`collect_fake_methods`, `add_variable_type_hints`, `get_local`) are
fixed by the or_* change. The type-only four are left as-is: no crash,
correct emission, and declining them in production would need the full
verifier on the hot path.

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`): after `./build.sh` (exit 0, binary
renewed), `odin test src/ir` with `ODINC_BIN=$PWD/bin/odinc` 46/46
(16.6 s, including the new PAIR case in all SSA configurations);
`odin test src/backend/x64` 111/111.
## M8.155 scalar SSE4.2/AES/SHA/pshufb/cvtsd2ss intrinsics select in SSA

The M8.146 report left the scalar intrinsics the direct emitter lowers
at call sites (`intrinsics.odin`: `emit_crc32`, `emit_sse_binop` for
AES-NI/`pshufb`/SHA-NI, `emit_aesimc`, `emit_aeskeygenassist`,
`emit_sha1rnds4`, `emit_sha256rnds2`, `emit_cvtsd2ss`) as precise
fallbacks. Audit (repro program with a `#force_no_inline` probe per
family calling `_mm_crc32_u8/u16/u32/u64`, `_mm_aesenc/aesenclast/
aesdec/aesdeclast/aesimc/aeskeygenassist_si128`, `_mm_shuffle_epi8`,
`_mm_cvtsd_ss`, and the `_mm_sha1msg1/msg2/nexte/rnds4` +
`_mm_sha256msg1/msg2/rnds2_epu32` wrappers, built `-backend:ssa
ODINC_DEBUG_SSA=1`): 24 select-failed lines at the wrapper procs and
the probes, all `call to unsupported LLVM intrinsic
(llvm.x86.sse42.crc32.* / llvm.x86.aesni.* / llvm.x86.ssse3.pshuf.b.128
/ llvm.x86.sse2.cvtsd2ss / llvm.x86.sha*)`.

Fix (selection + encoding only, following the M8.146 intercept):
`sel_llvm_scalar_intrinsics` in `ssa_select.odin` intercepts direct
calls to those exact stub-runtime foreign link names before the
generic rejection and validates the shape precisely (no hidden result
buffer, no context argument, exact argument count, 128-bit Vec128
operands for the vector forms, `u32`/`u64` accumulator with matching
source byte size 1/2/4/8 for crc32, constant imm8 via `sel_const_u8`
for `aeskeygenassist`/`sha1rnds4`). New MIR ops appended at the end of
`M_Op` (`Vec_Aesenc/aesenclast/aesdec/aesdeclast/aesimc/
aeskeygenassist/pshufb/sha1nexte/sha1msg1/sha1msg2/sha256msg1/
sha256msg2/sha1rnds4/sha256rnds2/cvtsd2ss`, `Crc32` with imm = source
size) encode through `enc_vec_alu` (binary forms), a unary helper
(`aesimc`/`aeskeygenassist` in place), a ternary helper for
`sha256rnds2` (k staged in xmm0, a in xmm1, b in xmm2, result in xmm1,
mirroring `emit_sha256rnds2`), and `crc32_reg_reg` with the
accumulator in rax and the source in rcx - all reusing the existing
`encoder.odin` helpers, unconditionally like the direct emitter (the
programmer opted in by calling the intrinsic; no cpuid gate). Scratch
clobbers are declared per shape in `m_instr_scratch` (RAX/RCX for
crc32; XMM0/XMM1/XMM2 minus an explicit XMM destination for
sha256rnds2). One encode fix was needed: an inlined wrapper leaves a
dead `Proc_Addr` for the stub callee, whose external-symbol encoding
(`foreign_symbol_name(link)` = `x86.aesni`) never resolves; the
`Proc_Addr` encoder now treats stub-runtime foreign callees as
internal procs (proc-value fixup to the emitted stub), matching the
direct emitter.

Audit table (repro x before/after; select-failed lines: 24 before, 0
after):

| intrinsic (link name) | before | after |
|---|---|---|
| `_mm_crc32_u8/u16/u32` (`llvm.x86.sse42.crc32.32.8/.16/.32`), `_mm_crc32_u64` (`.64.64`) | select failed at wrappers and probe | SSA-emitted; all widths match a bitwise CRC32C reference and the `0xE3069283` check value |
| `_mm_aesenc/aesenclast/aesdec/aesdeclast_si128` | select failed | SSA-emitted; fixed-operand vectors match direct, and FIPS-197 AES-128 encrypt+decrypt through `core:crypto/aes` matches the known answers under direct, SSA linear and SSA spill |
| `_mm_aesimc_si128` | select failed | SSA-emitted (unary) |
| `_mm_aeskeygenassist_si128` (imm8 `0x00/0x01/0x1b/0xff`) | select failed | SSA-emitted with constant imm8; a runtime imm8 declines precisely and falls back (direct traps with `ud2`, unchanged) |
| `_mm_shuffle_epi8` (runtime index operand) | select failed | SSA-emitted; matches a byte-wise software shuffle including `0x80` zeroing |
| `_mm_cvtsd_ss` (`llvm.x86.sse2.cvtsd2ss`) | select failed | SSA-emitted; low-lane conversion and lane preservation match the `f32(f64)` cast and direct on 0.5/-0.0/inf/NaN/subnormal inputs |
| `_mm_sha1msg1/msg2/nexte_epu32`, `_mm_sha256msg1/msg2_epu32` | select failed | SSA-emitted; fixed-operand vectors match direct |
| `_mm_sha1rnds4_epu32` (func 0..3) | select failed | SSA-emitted with constant imm8 (masked `& 3` like direct); runtime imm declines precisely (`intrinsic with a non-constant immediate (llvm.x86.sha1rnds4)`), direct 4-way dispatch by fallback |
| `_mm_sha256rnds2_epu32(a, b, k)` | select failed | SSA-emitted (ternary, k in xmm0); both operand orders match direct; SHA-256("abc") and SHA-1("abc") known answers pass through `core:crypto/sha2` / `core:crypto/legacy/sha1` |
| `_mm256_aesenc_epi128` and other `.256`/`.512` forms | select failed (generic names the intrinsic) | unchanged precise decline (`llvm.x86.aesni.aesenc.256`; wider vectors are memory objects) |

Coverage: new PAIR cases `scalar_crc32_pshufb_cvtsd2ss` (crc32 vs the
bitwise reference at every width over seeded data plus the known
check value, pshufb vs the software shuffle over three index vectors,
cvtsd2ss over eight bit patterns) and `aes_sha_intrinsics` (every
AES-NI and SHA-NI instruction on fixed operands against vectors
generated from the direct emitter, both `sha256rnds2` orders, plus
the FIPS-197 AES-128 and SHA-256("abc") stdlib known answers) in
`src/ir/lower_test.odin` (PAIR only - the interpreter does not execute
these instructions); direct and SSA exits agree under linear/basic,
linear/off and spill/basic. Standalone known-answer checks (FIPS
AES-128 plus the all-zero vector, SHA-1/SHA-256 digests) exit 0 under
direct, SSA linear and SSA spill.

Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, binary rebuilt via
`./build.sh`): `odin test src/backend/x64` 114/114 and `odin test
src/ir` 46/46 (with the two new PAIR cases). Remaining in this family,
unchanged: the 256/512-bit AES (VAES) and pclmulqdq forms (precise
declines), and runtime imm8 operands for `aeskeygenassist` (declined;
direct traps) and `sha1rnds4` (declined; direct runtime dispatch by
fallback).

## M8.156 census singles: SIMD lane casts, bit-set deep equality, multi-return retypes

The M8.137 census (see the table there) left four single-occurrence emitted
fallbacks. All four are closed here except where noted; each was reproduced
with a bounded single-file program under `-backend:ssa ODINC_DEBUG_SSA=1`
before the fix and emits under SSA after it.

**1. `adler32` Bytes->Lanes conversion.** Site: `lower_conversion`
(`src/ir/lower.odin`): `unsupported conversion (__pkg1$Bytes -> __pkg1$Lanes)`
in core:hash `adler32`, `cast(Lanes)intrinsics.unaligned_load((^Bytes)(...))`.
Root cause: the SIMD-to-SIMD lane-conversion path required both operands to
be `.Mem` memory objects, but `Bytes` is `#simd[16]u8` (16 bytes, `.Vec128`)
while `Lanes` is `#simd[16]u32` (64 bytes, `.Mem`), so the cast fell through
to the generic unsupported-conversion decline. Fix: the lane loop now runs
for any two SIMD types with equal lane counts regardless of value class - a
Vec128 source is staged into a memory temp for the lane loads, a wider
target stays a memory object, and a Vec128 target is reloaded from its temp;
same-lane casts retype/stage without the loop. Lane-count-mismatched casts
keep the precise "SIMD conversion of unsupported shapes" decline: the
oracle rejects them outright (`Cannot cast ... from '#simd[4]u32'`), so
there is no legal program to emit. (odinc's direct emitter accepts that
shape with reinterpret-like results - a pre-existing sema/direct divergence
outside this milestone.)

**2. "comparison of unsupported type" (selection).** Site: `sel_arith_type_ok`
in the selector's `.ICmp` case (`src/backend/x64/ssa_select.odin`), which
declines every `.Bit_Set` (and `.F16`) operand. Minimized repros: a struct
with a one-word `bit_set[..., u8]` field compared with `==`, and a
`[3]bit_set` array compared with `==`, both failed selection with exactly
that message. Root cause: deep equality (`lower_eq_value_check`'s `.Int`
case) emitted a raw `ICmp` on the bit-set-typed loaded values. Fix at the
lowering layer (the selector gate stays): one-word set fields compare
through `bit_set_eq` (the masked storage word, exactly the scalar `==`
semantics and the direct emitter's mask-on-load deep equality), in both
`lower_eq_value_check` and `lower_eq_scalar_check`. The same site carried
an adjacent lowering decline: f16 fields failed deep equality with
"comparison of f16 values" even though the direct emitter widens halves to
f32 and compares IEEE-style; the value check now does the same widening
(+0 equals -0.0, NaN equals nothing), matching the existing lane check.
2-word (pair) sets already compared through the pair path and are unchanged.

**3. Multi-return type mismatches (json `decode`/`unmarshal_array_storage`/
`enum_name_from_value_any`).** Three distinct sites, one per proc:
`enum_name_from_value_any` (core:reflect, reached from json enum
marshalling) already emits at the parent commit - it no longer reproduces
and needed no change. The other two share one root cause pattern - a
statically-approved assignment whose lowered value type differs from the
slot type - at two sites:
- `unmarshal_array_storage` (core:encoding/json): generic return path,
  `multi-return value type mismatch (rawptr vs ^Type_Info, expr
  Type_Info_Of)`. A static `type_info_of(f16)` lowers to a `rawptr`-typed
  value, but the result slot is `^runtime.Type_Info`.
- `decode` (core:encoding/base64): assignment path, `multi-return assignment
  type mismatch`. `decoded, err = decode_impl(...)` assigns a `Decode_Error`
  enum result into the `Error` union named result - a union boxing the
  assignment path never performed (only `lower_store_multi_slot` boxed).
Fix (`multi_slot_types_compatible` plus boxing at the three strict-equality
sites - generic return, initialization, assignment - and in
`lower_store_multi_slot`): when the types differ but the representation is
the same (equal sizes and equal value classes, or memory objects compared
by sized blit), the value is retyped by bitcast (`as_type`) before the
store; a union target additionally boxes the variant via
`lower_union_construct`, including memory-class variants. Anything else
keeps the precise decline with the original message.

Evidence (all under flock, `ODINC_NO_CACHE=1`; outputs byte-identical
across oracle, direct and SSA in every repro):

- `hash.adler32` over empty/short/65-byte inputs: `adler32` now SSA-emits
  (was "unsupported conversion (Bytes -> Lanes)"); the AVX2 `adler32_simd`
  helper still declines precisely on its `llvm.x86.avx2.*` intrinsics
  (unchanged, owned by the intrinsics work).
- Probe matrix (`#force_no_inline` helpers): all four SIMD cast directions
  (Vec128<->Mem and Vec128<->Vec128, including u32 300 truncating to u8 44),
  struct/array one-word bit-set equality and struct f16 equality (incl.
  +0/-0 and NaN) now SSA-emit and match direct/oracle outputs exactly;
  scalar f16/bit-set comparisons were already emitted. The pair-bit-set
  struct case already emitted and is unchanged.
- `core:encoding/json` unmarshal into array/slice/dynamic/enum targets and
  enum marshalling: `unmarshal_array_storage` and
  `enum_name_from_value_any` both SSA-emit; `_marshal_to_writer` still
  declines on its pre-existing complex32 component access (unchanged).
- `core:encoding/base64`/`hex` decode: `base64.decode` now SSA-emits
  (was the assignment mismatch above); outputs identical.
- Verifier pass: the probe, hash, decode and `tests/src/bst.odin` programs
  build clean with `ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1`.
- Regression coverage in `src/ir/lower_test.odin`: INTERP cases
  `simd_cast_lanes`, `deep_eq_bitset_f16` and `multi_return_union_assign`
  (interpreted and compiled-differential with zero SSA fallbacks), and the
  PAIR case `multi_return_type_info` (the rawptr -> ^Type_Info slot retype
  as a whole program).
- Suites: `src/ir` 47/47 with `ODINC_BIN` set, `src/backend/x64` 114/114.

## M8.158 Unaligned_Store lowers to Store/Blit (OLS census 7 -&gt; 0)

**Outcome.** `intrinsics.unaligned_store` (and the `volatile_store` /
`non_temporal_store` aliases sema folds into the same checked kind)
now SSA-emits instead of declining with `unsupported expression:
Unaligned_Store`. The OLS fallback census count for that reason goes
7 -&gt; 0: the M8.154 build now SSA-emits `_encode_u16_exact`,
`_encode_u32_exact` and `_encode_f16` (core:encoding/cbor via
core:encoding/endian), the full OLS build still completes under
`-backend:ssa`, and the binary prints `ols version dev`.

**Root cause.** The checked `.Unaligned_Store` node had no case in
`lower_expr` (and no IR op exists for it), so every procedure using
the intrinsic declined at lowering, before selection ever saw it.

**Fix** (`src/ir/lower.odin`, `lower_unaligned_store`). The direct
emitter (`module_emit.odin` `.Unaligned_Store`) evaluates the
destination, evaluates the value into a temp object (with the usual
endian/float/bit-set stores), then copies `size_of(value)` bytes with
`emit_copy_bytes`: 16-byte movups chunks, 8-byte plain word moves, a
byte tail. An audit of the SSA encoder showed its Store/Blit forms
are already exactly those moves and never assume alignment: Vec128
stores are `movups_m128_xmm` (`ssa_encode.odin` .Store), scalars are
plain `mov`/`movss`/`movsd`, pairs are two word stores via
`sel_pair_store`, and `sel_blit` expands to movups chunks + word/byte
tail (one `rep movsb` above 512 B), byte-identical in structure to
`emit_copy_bytes`. So no new IR or MIR op is needed - a new op would
only churn verify/simplify/mem2reg/interp/dump for no semantic gain.
Lowering therefore maps to the existing forms, preserving the direct
emitter's evaluation order (destination, then value):

- non-memory values: a plain `store` at the value's type (endian
  distinct types keep their byte swap in the encoder, exactly like a
  plain assignment);
- memory-class values: `alloca` temp + two blits, mirroring the
  direct emitter's staging so a destination aliasing the source
  object snapshots the value instead of smearing a forward copy;
- the destination is bitcast to `^value_type` when needed (the
  verifier requires pointee == stored type; the direct emitter
  copies `size_of(value)` bytes regardless of the destination's
  element type).

Widths covered: 1/2/4/8-byte integers (including endian-distinct
u16le/u32be), bool, f16/f32/f64, pointer/typeid words, complex64,
Vec128 (movups at any offset), 2-word pairs (complex128, wide bit
sets), and memory-class aggregates of any size including odd sizes
([3]u8 byte tail, [2]u64, 32-byte wide SIMD). Declined precisely
(falls back to direct): zero-size or Invalid-class value types.

**Direct-emitter divergence found (not fixed here).** For u128/i128
values the direct emitter's unaligned-store path drops the high
word (high 8 bytes store as ~0); the oracle and the SSA pair store
agree on the correct bytes. SSA keeps the (oracle-correct) pair
handling; the direct bug is left for its owner. The PAIR case below
uses complex128 (Pair_Float) to stay a true direct==SSA comparison.

**Evidence.** Minimized repro (u32 at offset 1, #simd[16]u8 at
offset 3, [3]u8 at offset 21): before, all three probes declined
with `unsupported expression: Unaligned_Store`; after, all emit and
direct/SSA/oracle outputs are identical. New PAIR case
`unaligned_store_widths` in `src/ir/lower_test.odin`: a 16-byte
vector store at every offset 1..15, scalar widths 1/2/4/8 at odd
offsets, f32/f64 bit patterns, u32be/u16le through a mismatched
pointer, complex128 + complex64 pairs, [3]u8 / [2]u64 / 32-byte SIMD
aggregates, a one-word bit set, and an aliasing aggregate snapshot;
all six probes verified SSA-emitted (non-vacuous) and exit 42 under
direct, SSA linear/spill and passes on/off. OLS rebuild census:
`Unaligned_Store` failures 7 -&gt; 0, named procs SSA-emitted.
Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`): `odin test src/ir`
with `ODINC_BIN=$PWD/bin/odinc` 47/47; `odin test src/backend/x64`
114/114. No selection/encoding change was needed (see audit above);
the diff is the lowering case, the PAIR case and this entry.

## M8.157 multi-result call spreads lower through a shared result buffer

**Outcome.** The `unsupported multi-result expression` fallback (22
emitted-joined in the M8.154 OLS census) is gone: a full OLS build under
`-backend:ssa` now has zero raw plan failures with that reason, emitted
fallbacks drop 388 -> 365 and SSA-emitted instances rise 3127 -> 3150 of
3515 (89.0% -> 89.6%). `__pkg26$_reader_proc` (bytes) and
`__pkg41$resolve_hover_information` SSA-emit now;
`__pkg52$_marshal_into_encoder` declines later at its masked next reason
(`complex32 component access`, still 1 fallback, another family).

**Shape bisect.** Sema expands a multi-result call used as a subexpression
into one `Multi_Result` extract per result, all sharing the call node:
call-argument spread (`use2(pair())`), mixed arguments
(`use3(1, pair())`), return forwarding through another call
(`return conv(pair())`), struct/array literal fields, and variadic-pack
entries. Minimized probes (global call counter proving exactly one call)
before the fix, all with `unsupported multi-result expression`: direct
spread, mixed-args spread, indirect (procedure-value) spread, and
return-forwarding. Already working before: assignment
(`a, b := pair()`), direct return forwarding (`return pair()`), `or_*`
forms, overflow-intrinsic spread, and the comma-ok statement forms (map
index, type assertion, atomic compare-exchange, address-of, alloc family,
safe pop) through their dedicated single-expression pair branches.
Not producible (sema rejects, matching the oracle): a multi-result call as
a single-value operand (index/field/binary base, one-argument call), and
spreads of the map/atomic/address-of/alloc forms into call arguments
(arg-count errors). Those keep precise declines; the generic slot failure
now names the left kind (`unsupported multi-result expression: %v`).

**Fix** (`src/ir/lower.odin` only). `lower_multi_result_slot` gains a
Call/Pop case (via `is_multi_call_expr`, covering direct, indirect,
foreign-multi and safe-pop calls): the call is materialized once through
`lower_multi_call` into its result buffer, cached in a new
`Lowerer.multi_buffers` map keyed by the shared call node (the direct
emitter's `get_multi_call_buffer` discipline), and each extract reads its
slot with `slot_value`/`multi_return_slot_offset`, coercing or
union-boxing when the extract type differs (the overflow case's pattern).
The cache is cleared at every statement boundary: a spread's extracts all
live in one statement tree, and clearing there keeps a replayed defer
re-evaluating its call in its own block instead of reusing a buffer value
defined on another path. No `ssa_select`/regalloc change.

**OLS census (M8.154 method, identical flags).** Build of
`/home/yuzer/code/ols/src/main.odin` (`-collection:src=...`,
`-no-bounds-check -o:speed -define:VERSION=dev -backend:ssa`,
`ODINC_NO_CACHE=1`, `ODINC_DEBUG_SSA=1`): exit 0 in 6.28 s wall, max RSS
3,178,672 KB, binary 8,657,808 bytes; `version` prints `ols version dev`
and the stdin banner matches the direct build. Plan attempts 5936,
1768 raw lower failures + 1 select failure; emitted-joined fallbacks 365
(345 call-graph/context demotions of gate procedures, 7
`Unaligned_Store`, 3 `complex32 component access` including
`_marshal_into_encoder`, 3 multi-return assignment type mismatch, 2 map
comparison, singles as before) - the multi-result row is absent. Raw
`ssa lower failed` lines containing `multi-result`: 0 (was the 22-count
row's source).

**Corpus.** INTERP `multi_result_spread_args` (direct/mixed/indirect
spreads, return forwarding, call-once counters) and
`multi_result_spread_literal` (struct/array literal fields, memory-class
struct and slice results), PAIR `multi_result_spread_pair` (string/slice
pair results and a variadic-pack spread; PAIR-only for the pack form,
which the interpreter does not execute - verified natively). Mutation
check: stash `src/ir/lower.odin`, rebuild, and the INTERP cases fail with
`cannot lower probe: unsupported multi-result expression`; restored.
Note: the first slice probes returned a slice literal, which the oracle
rejects (`unsafe to return ... stack memory`); the corpus cases return a
slice over a global backing array instead.

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): after `./build.sh`
(exit 0, binary renewed), `odin test src/ir` 47/47 (19.3 s, including
the new INTERP/PAIR cases in all SSA configurations);
`odin test src/backend/x64` 114/114. Remaining in this family:
`simd_deinterleave` in statement position (separate
`multi-value initialization` decline, untouched), and the masked
`complex32 component access` decline now exposed in
`_marshal_into_encoder`.
the diff is the lowering case, the PAIR case and this entry.

## M8.159 VAES 256-bit AES intrinsics select in SSA (lane-wise)

The M8.155 report left the 256-bit VAES forms as precise declines
(`llvm.x86.aesni.aesenc.256` etc.; `pclmulqdq.256` itself was already
taken by M8.153). Audit repro (one `#force_no_inline` wrapper per
`_mm256_aesenc/aesenclast/aesdec/aesdeclast_epi128`, each checked
against the per-lane 128-bit reference, `-backend:ssa
ODINC_DEBUG_SSA=1`): before, 10 select-failed lines - the four
wrappers and the four inlined `_mm256_*` bodies naming
`llvm.x86.aesni.aesenc.256` / `aesenclast.256` / `aesdec.256` /
`aesdeclast.256`, plus an `_mm512_aesenc_epi128` probe naming
`aesenc.512` - and the SSA binary fell back to the direct emitter,
exiting 11 (first lane check). The oracle exits 42 on the same
program (per-lane 128-bit semantics). After: all four wrappers
SSA-emit, run exit 42, clean under `ODINC_DEBUG_SSA_VERIFY=1` +
`ODINC_DEBUG_IR_VERIFY=1`; the `.512` probe still declines precisely.

Fix (selection only, no new MIR op or encoding): `sel_llvm_adler_intrinsic`
is renamed `sel_llvm_wide_intrinsic` and gains the four VAES cases,
mapping each `.256` link name to the existing M8.155 128-bit op
(`Vec_Aesenc` / `Vec_Aesenclast` / `Vec_Aesdec` / `Vec_Aesdeclast`,
already encoded in `enc_vec_alu`). They reuse the M8.153 wide path
unchanged: hidden result buffer (op 1, no SSA result), no context,
callee signature validated as two 32-byte vector parameters returning
32 bytes, operands single-word addresses, then load lane ->
128-bit op -> store result lane for each 16-byte lane
(read-before-write per lane, alias-safe). No immediate is involved:
core:simd/x86 declares no `aesimc.256`/`aeskeygenassist.256` forms
(the unary AES intrinsics exist only at 128 bits there), so the four
binary ops are the whole `.256` AES surface. Stale "`.256` stays
unsupported" comments on the pclmulqdq/scalar intercepts are corrected
to match.

Direct-emitter divergence (found, not fixed here - read-only for this
milestone): `intrinsics.odin` `lowered_intrinsic` has no `.256` AES
case (only the 128-bit forms, `pclmulqdq.256` and the AVX2 sad/madd
forms), so `emit_lowered_intrinsic` returns false and the stub call
stands, returning zero for the whole `__m256i` - direct exits 11 on
the repro where the oracle and SSA exit 42. The VAES CPUID bit (leaf
7 subleaf 0 ECX bit 9, with the AVX/AVX2 bits) also stays masked in
`CPU_FEATURE_CLEARS`, applied by both backends
(`emit_cpuid_feature_filter` / `enc_cpuid_feature_filter`), so
runtime-detected stdlib VAES paths (`core:crypto/_aes/hw`
`is_vaes_supported`, `aes_ctr_vaes`) are still not selected under
odinc; only explicit `enable_target_feature="vaes"` callers reach
these intrinsics. The direct fix is the `emit_sse_binop256` shape
with `aesenc_xmm_xmm` & friends per lane; flagged for its owner.

Audit table (wrapper x before/after):

| wrapper | before | after |
|---|---|---|
| `_mm256_aesenc_epi128` (`llvm.x86.aesni.aesenc.256`) | select failed; direct stub zero (exit 11) | SSA-emitted (2 lane ops through the hidden buffer); == oracle |
| `_mm256_aesenclast_epi128` (`aesenclast.256`) | select failed; direct stub zero | SSA-emitted; == oracle |
| `_mm256_aesdec_epi128` (`aesdec.256`) | select failed; direct stub zero | SSA-emitted; == oracle |
| `_mm256_aesdeclast_epi128` (`aesdeclast.256`) | select failed; direct stub zero | SSA-emitted; == oracle |
| `_mm_aesenc/aesenclast/aesdec/aesdeclast_si128` (128-bit) | SSA-emitted since M8.155 | unchanged; used as the lane reference |
| `_mm512_aesenc_epi128` (`aesenc.512`) and the other `.512` forms | select failed naming the intrinsic | unchanged precise decline (64-byte shape not validated; host has no AVX-512F) |
| `aesimc.256` / `aeskeygenassist.256` | do not exist in core:simd/x86 | nothing to lower; 128-bit unary forms unchanged (M8.155) |

Coverage: new PAIR case `vaes256_intrinsics` in
`src/ir/lower_test.odin` - all four `.256` wrappers against the
per-lane 128-bit reference (distinct data per lane plus a lane-swap
case), plus a full AES round-trip with arbitrary round keys
(xor K0, enc K1..K9, enclast K10, xor K10, dec imc(K9)..imc(K1),
declast K0 - the `core:crypto/aes` `decrypt_block_hw` sequence, first
validated at 128 bits under oracle/direct/SSA) whose ciphertext also
matches the 128-bit lane encryption; PAIR only (the interpreter does
not execute these). Because the direct reference stubs these names
to zero, the case is in the new `PAIR_SSA_ONLY` list: the PAIR
harness asserts SSA exit 42 in all three configs (linear-passes,
linear-no-passes, spill-passes) instead of direct equality - remove
the name when direct lowers `.256`. Non-vacuous in-suite, mutation
evidence: with the `PAIR_SSA_ONLY` entry renamed away, all three
configs fail naming `vaes256_intrinsics` (SSA 42 != direct 11).

Suites under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): after `./build.sh`
(exit 0, binary renewed), `odin test src/ir` 47/47 and
`odin test src/backend/x64` 114/114. Remaining in this family: the
direct-emitter `.256` lowering and the CPUID VAES unmasking above,
the `.512` VAES/pclmulqdq forms (precise declines; the lane pattern
would generalize to a validated 64-byte signature), and runtime-imm8
`pclmulqdq.256` (precise decline, unchanged since M8.153).
## M8.162 (tentative) endian-correct SSA pair/float stores (Unaligned_Store follow-up)

The M8.158 follow-up noted "SSA stores u128be host-order — a pre-existing
divergence". Byte probes (odd offsets, oracle vs direct vs SSA, runtime
values) localized three drops: (1) `sel_pair_store`/`sel_pair_load` split
BE pairs (u128be/i128be, 16-byte BE bit sets) into host-order INT word
ops — no byte swap and no word exchange, so regular pair stores were
wrong too, not just `unaligned_store`; (2) the SSA encoder's F32/F64
Store/Load never swapped f32be/f64be (regular stores included);
(3) the interpreter swapped each pair word in place without exchanging
them and never swapped BE floats; BE bit sets also needed the effective
(key-element) endianness the direct emitter uses.

Fixes: selection emits Bswap word ops in exchanged order for BE pairs;
the encoder float Load/Store byte-swaps via the integer register
(the direct emitter's typed-float sequences); the interpreter exchanges
BE pair words (16-byte), swaps BE floats, and uses effective endianness
(including global images). No lowering change was needed:
`lower_unaligned_store`'s plain store/blit inherit the corrected forms,
and memory-class aggregates were already byte-correct once their pair
fields store correctly. LE forms were already host-order-correct
everywhere; BE SIMD lanes are rejected by the oracle; 9..15-byte BE bit
sets are unreachable (endian underlying types are 1/2/4/8/16 bytes), so
nothing is declined.

Direct-emitter divergence found and fixed in passing: the direct
`.Unaligned_Store` float branch stored host-order (f32be/f64be wrong vs
the oracle; regular stores were correct); it now uses
`emit_store_typed_float`. Left pre-existing: the direct typed BE bit-set
*load* returns wrong bits (stored bytes are correct in all backends);
the PAIR case asserts raw bytes only for BE bit sets.

**Evidence.** Probes (u16be..u64be/i32be, u128be/i128be/u128le/i128le,
f32be/f64be/f32le/f64le, endian-field aggregates and arrays, regular
stores/loads, BE bit sets) at odd offsets: before, SSA diverged on
u128be/i128be and f32be/f64be (and the direct emitter on f32be/f64be
unaligned stores); after, SSA == oracle == direct on every section
except the direct BE bit-set typed load noted above. Extended PAIR case
`unaligned_store_widths` (runtime endian scalars, BE pairs with regular
store + load readback, BE/LE floats with readback, BE aggregates/arrays,
BE bit-set raw bytes). Suites under flock: `odin test src/ir` with
ODINC_BIN 47/47, `odin test src/backend/x64` 114/114.

## M8.163 simd_deinterleave lowers in statement position

**Outcome.** The `simd_deinterleave` statement decline left open by
M8.157 is gone: `a, b := simd_deinterleave(x, 2)` and the assignment
form now SSA-emit. Before, the minimized repro's `main` failed with
`multi-value initialization (1 expr(s), first Simd_Deinterleave, 2
local(s))` under `-backend:ssa`; after, `main` SSA-emits and the
program's output is byte-identical under the direct emitter, SSA, and
the oracle (on every shape the oracle admits).

**Semantics** (direct emitter's `emit_deinterleave_multi`): the stride
`n` (`or_index`) is the output count, each output has `lanes / n`
lanes, and output `g` lane `j` is input lane `g + j * n`. Forms probed
against both checkers: declaration and assignment statement forms
(lower now); a single-target use, which odinc admits and reads slot 0
of the direct emitter's result buffer (the oracle rejects the count
mismatch; SSA mirrors the direct emitter); `or_return`/`or_else` on a
deinterleave, rejected by both semas because the last result is a
vector, not an error-like value (the new branches decline precisely
if such a form ever reaches lowering); a discarded deinterleave
statement, rejected by both. Spreads into call arguments and struct
literals and return forwarding are accepted by the oracle but
rejected by odinc's sema today (pre-existing sema gaps, both probed):
the slot lowering is wired into `lower_multi_result_slot` so a
future sema change needs no backend work, while return forwarding
still hits the generic multi-return count decline, unreachable
through the current checker.

**Fix** (`src/ir/lower.odin` only; no selection change - lane
loads/stores into a fresh object select as-is). `lower_deinterleave_slot`
builds one output lane by lane, exactly like `lower_lane_shuffle`:
the operand is evaluated once per statement (cached in
`multi_buffers`, the M8.157 spread discipline, so a call operand runs
exactly once however many slots bind) and snapshotted when it is a
memory-class vector, so an aliased store through an overlay pointer
cannot clobber a later slot's source - probed against the direct
emitter (`r` came out `<3, 7, 6, 8>` before the snapshot, `<2, 4, 6,
8>` matching direct after). Memory-class results return the object
address; Vec128 results load back. Statement branches mirror the
Soa_Unzip ones in Init_Locals and Assign (bit-field and multi-lane
swizzle targets decline precisely), `lower_expr` takes slot 0 for
single-value uses, and `lower_multi_result_slot` routes extracts to
the same helper.

**Shapes verified** (direct == SSA everywhere; == oracle where the
oracle admits the form): 2-way f32 (memory-class outputs), 3-way on
`#simd[6]i32` (odinc admits the lane count, the oracle's power-of-two
rule rejects it - direct/SSA only), 4-way u8/i8/bool, f16 lanes, u64
lanes (Vec128 outputs), 256-bit inputs splitting to both Vec128
(stride 2) and memory-class (stride 4) outputs, stride 1, stride ==
lanes, a distinct result type (odinc-only; the oracle rejects
`distinct #simd`), the `core:image/jpeg` shape (`#simd[64]u8` split 4
ways, last output discarded), and call operands evaluated exactly
once in both statement forms.

**OLS census.** Identical-flags build (`-collection:src=...`,
`-no-bounds-check -o:speed -define:VERSION=dev -backend:ssa`,
`ODINC_NO_CACHE=1`, `ODINC_DEBUG_SSA=1`) with `src/ir/lower.odin`
stashed vs applied: exit 0 both, 3162 `ssa emit` lines and 3541 emit
instances both, no `deinterleave` or `multi-value initialization`
lines in either log, and the two binaries are byte-identical - no
reachable deinterleave sits in the OLS graph, so the delta is proven
by the minimized repro and corpus instead.

**Corpus.** INTERP `simd_deinterleave_stmt` (f32 declaration and
assignment forms, call-once counter, stride 1, stride == lanes) and
`simd_deinterleave_wide` (3-way, 4-way u8, 256-bit inputs, the jpeg
shape), PAIR `simd_deinterleave_pair` (f16, u64, bool lanes, distinct
result type, single-target slot 0, the aliasing overlay). Suites
under flock (`ODIN_ROOT=/home/yuzer/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): after `./build.sh`
(exit 0, binary renewed), `odin test src/ir` 47/47 (20.5 s, including
the new cases in all SSA configurations);
`odin test src/backend/x64` 114/114. Remaining declines in this
family: the sema-gated spreads/return forwarding above, and `or_*`
forms (rejected by both checkers before lowering).
## M8.160 the four verifier-invalid OLS procedures lower valid IR

**Outcome.** The M8.154 quartet - `visit_function` (Load result
type), `parse_file` (Phi incoming type), `float_of_size` (Ret
`rawptr` vs `^Type_Info`), `internal_int_bitfield_extract` (Phi
incoming type) - now lower verifier-valid IR. OLS under
`ODINC_DEBUG_IR_VERIFY=1`: 3141 emitted / 374 fell back, identical
to the no-verify run (was 3137 / 378), zero "verifier failed after
the pass pipeline's input" lines, and all four procs SSA-emit. The
verifier gained no relaxations and no proc name is special-cased;
each fix retags at the lowering site that produced the ill-typed
value (the M8.143 idiom). All changes are in `src/ir/lower.odin`.

**Root causes and sites.**

1. `float_of_size` (core:encoding/cbor): a static `type_info_of`
   lowered to a `rawptr`-typed `Type_Info` inst, but the procedure
   returns `^runtime.Type_Info` straight (`return type_info_of(f16)`),
   so every Ret operand mismatched. Fix at construction: the static
   producer now carries the expression's own type (`e.type`, like the
   dynamic form already did; sema-retyped rawptr contexts keep
   `rawptr`). Selection ignores the inst type and the named-result /
   assignment paths already coerced, so nothing downstream changes.
2. `internal_int_bitfield_extract` (core:math/big): `return 1 if
   cond else 0, nil` with result `_WORD` (distinct u128). The ternary
   arms are untyped int constants and `coerce_operand` silently
   returned them unchanged for a `.Pair_Int` target (its bail-out
   precedes the scalar conversion path), so int consts fed a
   pair-typed phi. This also **miscompiled** without verification:
   the pair phi's incoming scalar vregs left the high word garbage
   (a minimized `extract_single(true) != 1` panics under plain
   `-backend:ssa`, passes under direct and the oracle). Fix in
   `coerce_operand`: `.Int` -> `.Pair_Int` extends the high word
   exactly like the user cast in `lower_conversion` (`Make_Pair`
   with a Sar sign fill / constant 0), and `.Pair_Int` -> `.Int`
   takes the low word (`Pair_Lo`), mirroring the same table.
3. `parse_file` (core:odin/parser): `maybe.? or_else p.curr_tok`.
   The Type_Assert arm of `lower_or_else` returned the payload
   address typed `^Maybe(Token)` into a `^Token` (memory-class) phi;
   the map arm next to it already retyped via `payload_ptr`. Fix:
   the memory-class hot arm is `payload_ptr(r.payload, value_type)`,
   and the identical latent shape in `lower_type_assert_abort`
   (single-value `v.(T)` with a memory-class `T`) gets the same
   retype.
4. `visit_function` (OLS): `for &arg in v.args` passing each `^Expr`
   element where `^ast.Node` is expected. Sema's ref-local probe
   builds a Deref typed at the element type, then the using-chain
   coercion retypes that Deref in place to the wanted `^Node`
   (offset 0), leaving a Deref whose operand points at `^Expr`.
   Lowering loaded `^Node` through it. Fix in the `.Deref` case,
   mirroring the existing `.Local` compensation: when the operand
   is pointer-typed, its pointee differs from the result type, and
   the sizes agree, load the operand's pointee and retag with
   `coerce_operand` (a bitcast here). This also miscompiled under
   plain `-backend:ssa` (it loaded the element's first word as the
   argument); after the fix SSA matches direct on the repro.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`). Minimized
single-file repros per shape, built `-backend:ssa` plain and with
`ODINC_DEBUG_IR_VERIFY=1 ODINC_DEBUG_SSA_VERIFY=1`: before, each
showed its verifier error (and shapes 2/4 also exited 1 at runtime
under plain SSA); after, zero verifier failures, all procs
SSA-emitted, exits match the direct builds (shape 4's repro
expectations corrected against direct: SSA and direct outputs are
identical). OLS full build (`-collection:src=.../ols/src
-no-bounds-check -o:speed -define:VERSION=dev -backend:ssa
-show-timings`): no-verify 3141/374 before and after;
IR-verify 3137/378 before, 3141/374 after (bit-identical timings
line), binary prints `ols version dev`. bst under both verifiers:
317 emitted, binary byte-identical to the no-verify build.

**Coverage.** `src/ir/lower_test.odin`: strict-verifier in-memory
shapes `ternary_pair_arms` and `for_ref_using_convert` in
`test_strict_verifier_shapes`, and
`test_verifier_quartet_ssa_verify` (the M8.143 compiled-emission
pattern: all four shapes in one program under both verifiers,
asserting `float_of_size`/`extract_bits`/`pick_tok`/`loop_ref_sum`
SSA-emit and exit 42; the signed-negative ternary arm's
sign-extended high word is pinned there too). The in-memory harness
cannot check the two `base:runtime` shapes (Type_Info return,
`runtime.Maybe`), verified empirically, hence the compiled test.

**Not closed here (pre-existing, outside src/ir).** (a) OLS with
`ODINC_DEBUG_SSA_VERIFY=1` (machine verifier) still aborts on
`add_return_hints` ("v8 use at 352 is not dominated by its last
boundary at 299", `ssa_regalloc.odin:1179` panic): reproduced at
the base commit 3d7ac47 with the machine verifier alone, before
any of these changes, and unchanged after - a regalloc
live-range/remat issue, not a lowering type error; the IR verifier
failure count under both knobs is 0. (b) odinc's direct emitter
mishandles the multi-return distinct-u128 ternary and its
signed-negative i128 arm (returns wrong values where SSA and the
oracle agree); left for the direct-emitter owner, which is why the
ternary shape is pinned by the compiled SSA test instead of a
direct-compared INTERP case.

Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, binary rebuilt
via `./build.sh`): `odin test src/ir` with `ODINC_BIN` 48/48,
`odin test src/backend/x64` 114/114.

## M8.164 complex32 arithmetic, negation and component access in SSA

`lower_complex32_binary` (new, beside `complex_component_op`) widens
both f16 halves of both operands to f32 - the widening/narrowing IR
ops select to the direct emitter's own f16<->f32 bit helpers
(`F16_To_F32_Bits` / `F32_To_F16_Bits`), so subnormals, signed zeros,
NaN payloads and overflow-to-infinity ride the same conversions -
and runs `emit_complex_binary`'s complex64 formulas:

- add/sub: component-wise f32 op, one final narrowing (identical in
  the oracle and the direct emitter).
- div: the naive formula `((ar*br + ai*bi)/d, (ai*br - ar*bi)/d)`,
  `d = br*br + bi*bi`, all f32 with one final narrowing (not a scaled
  algorithm). SSA == direct on the whole fuzz corpus below; the
  oracle diverges on 53 cases where the imag component is an exact
  zero: the oracle returns -0, direct/SSA +0. Documented divergence,
  SSA keeps the direct formula.
- mul: `(ar*br - ai*bi, ar*bi + ai*br)` with every product, sum and
  difference narrowed to f16 (`complex_component_op` per step) - the
  oracle's scalar-f16-op semantics. The direct emitter instead keeps
  the products at f32 precision (`emit_complex_binary`'s f16 path
  widens once, computes as complex64, narrows once), so mul diverges
  from the oracle whenever an intermediate product overflows f16 or
  loses low bits that later cancel: `(65504,65504)*(2,2)` is
  `(NaN, inf)` in the oracle (`inf - inf`) and `(0, inf)` in direct;
  `(1+2^-10, 1+2^-9)*(1+2^-10, 1)` has real `0` in the oracle and
  `2^-20` (min subnormal 0x0010) in direct. SSA matches the oracle
  (VAES precedent: direct divergence documented, not mirrored).
  Fuzz: oracle-vs-direct mul differs on 1880/13924 pair/op lines;
  oracle-vs-SSA on 20 (below).

Negation flips both f16 sign bits (`f16_flip_sign` per component,
NaN payloads preserved) - the oracle's behaviour. The direct
emitter's complex negation path loads the packed word as two f32
parts and flips only bit 31, i.e. only the imag sign (and reads 4
bytes past the 4-byte value): `-a` keeps the real sign there. SSA
matches the oracle on all 13924 fuzz negations; direct differs on
all of them. `real()`/`imag()` drop the M8.140 decline and reuse
the packed-half unpack the complex64 case already had (half width).

Still declined precisely: `abs(complex32)` ("complex32 abs" - the
direct emitter's scaled-hypot branch sequence), comparisons
("comparison of complex32 values", as for complex64), literals,
min/max, atomics, overflow/fused ops, and scalar<->complex32
conversions (the M8.140 gate's existing reasons). Compound assigns
(`c += b`) never reach lowering: odinc's shared sema rejects them
for every complex type ("compound assignment requires 'int'
operands") where the oracle accepts - a pre-existing sema
divergence, both backends; `lower_binary` handles the shape if
sema ever admits it.

Exactness evidence: a generated bit-pattern program (118 half
patterns: f16 min/max/subnormals, signed zeros, infinities, quiet
and signaling NaNs with payloads, plus a seeded random tail; all
118x118 operand pairs x add/sub/mul/div/neg/real/imag = 83,544
lines, checked by transmute in main) run under oracle, direct and
SSA. Oracle vs SSA: 93 differing lines - 53 div signed-zero imag
(above; SSA == direct there) and 40 add/mul lines where both
operands are NaN: the SSA encoder commutes FAdd/FMul when the
result register is allocated to the second operand, flipping which
NaN payload `addss`/`mulss` propagates. That commutation is
pre-existing for scalar float adds under register pressure
(reproduced with plain f32/f16 adds at base 66634d2) and is not
introduced here; the IR operand order matches the direct emitter.
Two further pre-existing base bugs bound the compiled shapes and
are untouched: passing a complex32 argument from an SSA-emitted
caller to an SSA-emitted callee can arrive as zero in the callee
(reproduced at base with no arithmetic involved), and the same
class of result-register home mismatch for complex64 conversion
results. The tests below stay inside shapes proven at base
(in-main transmutes; the movement case's construct/convert style).

Tests: INTERP case `complex32_arith` (add/sub/mul/div/real/imag
edge values incl. subnormal doubling, overflow-to-inf, 0/0,
signed-zero add/sub, sNaN quieting - all values where oracle ==
direct == SSA, zero SSA fallbacks asserted by the harness);
interp-only `test_interp_complex32_ops` (oracle negation and
oracle mul narrowing, which direct gets wrong);
PAIR case `complex32_arith_pair` in `PAIR_SSA_ONLY` (direct
known-wrong on neg/mul: SSA exit 42 asserted in all three configs);
decline cases updated (`complex32_abs` added; add/neg/component
cases removed). No interp.odin change was needed: the lowered
shapes (bitcast/shift/trunc extract, FPExt, f32 FAdd/FSub/FMul/FDiv,
FPTrunc to f16, U16 xor for negation) already execute there, with
f32 results rounded through f64 exactly (53 >= 2*24+2 keeps the
double rounding innocuous) and f16 narrowing via the same
`f32_bits_to_f16_bits` algorithm as the direct helper.

Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set):
`odin test src/ir` 48/48 and `odin test src/backend/x64` 114/114,
including the compiled differentials
(`test_interp_matches_direct_emitter`,
`test_pair_values_differential`) at full width.

## M8.165 undominated rematerialized tails decline the split

**Outcome.** The M8.160 leftover (a) is closed: OLS under
`ODINC_DEBUG_SSA_VERIFY=1` (machine verifier) now builds to
completion - 3165 procs verified, zero verifier errors, binary
prints `ols version dev` (was: abort on `add_return_hints`, "v8 use
at 352 is not dominated by its last boundary at 299",
`ssa_regalloc.odin:1179` panic). No verifier relaxation and no proc
name special-cased; the fix is in `ra_split_victim`
(`src/backend/x64/ssa_regalloc.odin`).

**Root cause.** `v8` in `add_return_hints` is the named bool result
(`Mov_Imm 0` at entry, normalized at every naked return). Under
register pressure inside the nested result-name loops it was
evicted by the M8.151 loop-carried rematerialized split: head
segment in a register, tail a `.Remat` segment starting at the split
point. Four tail uses sit in naked-return blocks laid out after the
loops but reached by branches from the switch at the top, so the
split point's block does not dominate them - exactly the use the
machine verifier's boundary-dominance check
(`vr_check_boundary_dominance`, `ssa_verify.odin`) names: the tail
start is the last location boundary before those uses.

**Miscompile verdict for the minimized shape: no.** A `.Remat`
tail reads no store and emits no boundary move (`ra_rewrite` skips
boundaries into `.Remat`, and `ra_map_operand` folds every tail use
to the immediate), and the head register is restored by re-emitting
the operand-free `Mov_Imm` at the latch, so production output was
correct - the pre-fix production OLS build (verifier off) links and
prints `ols version dev`, and the minimized MIR shape rewrites the
undominated exit use to the immediate. The abort was an
allocator/verifier invariant mismatch, not an observed miscompile.
Per correct-or-decline the allocator now declines instead of
relying on that argument where it cannot prove it cheaply:
`ra_split_victim` requires the tail-start block (`p` for a
loop-carried split, the first tail use otherwise) to dominate every
tail use of a rematerialized tail, via the existing
`ra_tail_dominated`; on decline the caller spills the whole
segment, whose at-def store dominates every read. Dominated
rematerialized tails (the M8.151 shapes) are unchanged.

**Evidence.** Minimized MIR repro
(`test_loop_carried_const_undominated_tail_use_declines_remat_split`,
`ssa_regalloc_test.odin`): a loop-carried constant with a use in an
early-exit block laid out after the loop; pre-fix it panics under
the verifier-on allocation ("v1 use at 109 is not dominated by its
last boundary at 31"), post-fix it allocates verifier-clean with
the value as one whole spilled segment (no `.Remat` tail, no
loop-split marking), and the M8.151 dominated-split tests still
pass. A program-level shape (named-result switch + unrolled
pressure loop + sink calls) was attempted for a PAIR case but did
not produce an undominated rematerialized tail (the result stayed
whole/rematerialized), so no PAIR case is pinned; the MIR test is
the pin. OLS SSA machine-verifier build: pre-fix aborts at
`add_return_hints` (1064 insts, 526 vregs), post-fix completes
(`-collection:src=.../ols/src -no-bounds-check -o:speed
-define:VERSION=dev -backend:ssa`, exit 0, `ols version dev`).

Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set,
binary rebuilt via `./build.sh`): `odin test src/backend/x64`
115/115, `odin test src/ir` 49/49.
## M8.166 constant complex32 arguments no longer arrive as zero

**Outcome.** The "passing a complex32 argument from an SSA-emitted
caller to an SSA-emitted callee can arrive as zero" base bug noted
under M8.164 is fixed. It was not the argument staging or the
callee's parameter moves (both were correct, M8.142): the argument
value itself was materialized as zero in the caller, in both the
linear and spill allocators, for register- and stack-passed forms
alike.

**Root cause.** The simplification pipeline's int->float Bitcast
fold stores a 4-byte Float-class constant widened to f64
(`to_const_float(f64(transmute(f32)u32(bits)))` in
`src/ir/simplify.odin`), so a constant complex32 is a Const_Float
whose float_value is the f64 widening of its packed f32 pattern.
The selector's Const_Float materialization only special-cased the
F32 kind and otherwise took the f64 bit pattern; the encoder's
narrow (4-byte) Mov_Imm then kept the low 32 bits of the f64 bits,
which are zero for a widened f32. The interpreter had the same
home mismatch: its Const_Float result for a Complex64 type left
the integer field (where packed complex words travel) at zero.
Passes-off SSA builds were correct, which isolated the fold's
encoding rather than the lowering. (The fold itself is unchanged
and matches the verifier's Float-class = Const_Float invariant;
its Float->Int recovery already reinterpreted through f32.)

**Fix.** Materialize a Const_Float of Complex64 kind at 4 bytes by
the f32 pattern of its stored value (`ssa_select.odin`), and seed
the interpreter's integer field for Complex64 constants (f32
pattern at 4 bytes, f64 bits at 8) in `interp.odin`. No staging,
classification, or regalloc change was needed; f16 (integer-class
Const_Int) and complex64 (8-byte) constant arguments were already
correct controls.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`). Minimized
repro (SSA-emitted caller proven by a negation result that only
SSA computes oracle-correctly): before, `id32(a)` and the
9-argument stack form with `a = (2, 1)` both returned bit pattern
0x00000000 under `-backend:ssa` (linear and spill); after, both
return 0x3c004000, matching direct and the oracle in all three
configs, as do an arithmetic-result argument `id32(a + b)`, the
`f16` control (0x3e00) and the `complex64` control
(0x3f8000003f800000).

**Tests:** INTERP case `complex32_const_arg` and PAIR case
`complex32_const_arg_pair` in `src/ir/lower_test.odin` (register
form, stack form, folded arithmetic result, f16/complex64
controls, an inf-half pattern), each asserting exit 42 / probe 0
in every SSA configuration.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set):
`odin test src/ir` 49/49 and `odin test src/backend/x64` 114/114.

## M8.168 contextless callers with their own context no longer demote

**Outcome.** The last "no own failure (call-graph/context demotion)"
class in the OLS census is closed: plan demotions go 5 -> 0, OLS SSA
emission 3165 -> 3170 emitted / 350 -> 345 fallbacks. The demotion
rule was sound but keyed on the wrong caller field.

**The five demoted procedures** (OLS build at 53e5101,
`-backend:ssa ODINC_DEBUG_SSA=1`, emitted-joined; each lowers and
selects cleanly, then demotes at plan):

| caller | demoting callee | shape |
| --- | --- | --- |
| `core:os` `get_args$file21` | `runtime.mem_alloc_non_zeroed` | `proc "contextless"`, `context = runtime.default_context()` |
| `core:encoding/cbor` `tag_register_type` | `runtime.__dynamic_map_set_without_hash` | same |
| `core:encoding/cbor` `tag_register_number` | same | same |
| `core:thread` `__unix_thread_entry_proc` | `runtime.run_thread_local_cleaners` | nested `proc "c"`, `context = _select_context_for_thread(..)`, deferred cleaner call |
| `__odinc_global_init` | `runtime.__dynamic_map_set_without_hash` | synthetic (context local 0 by construction) |

**Root cause.** The plan fixpoint in `src/backend/x64/ssa_emit.odin`
demoted a caller when `callee.has_context && !caller.has_context`.
`has_context` means "receives an incoming context", but handing one
to a callee needs only a *local*: every one of the five materializes
its own context local (sema gives a contextless procedure a local
when its body uses `context`; `__odinc_global_init` always has one),
and the SSA lowering initializes it exactly like the direct emitter
(`lower.odin` context prologue vs `module_emit.odin`'s: copy the
incoming register for receivers, `default_context` init or zero for
the rest). Every lowering call path already fails precisely when no
local exists - direct (`lower_call`), multi-result, `call_helper`
(map helpers) and deferred calls all route through `context_value`
and decline with "call needs a context this procedure has none for" -
and the selector re-checks the argument count. So a procedure that
reaches the fixpoint with `.Ok` has a valid context argument at
every context-taking call; the demotion only discarded coverage.

**Fix.** The fixpoint now demotes on
`callee.has_context && caller.context_local < 0` (kept as a guard for
any future call shape lowering might not check). No lowering,
selection or allocator change. Negative control: a contextless
procedure with no context local calling a contextful helper still
lower-fails precisely and falls back whole (the oracle rejects the
shape outright).

**Evidence (flock-serialized, `ODINC_NO_CACHE=1`).** Minimized repro
(contextless `context = default_context()` caller -> direct
`runtime.mem_alloc_non_zeroed`; contextless map assignment and
deferred map assignment -> `__dynamic_map_set_without_hash`; a
`proc "c"` entry with a deferred contextful call; a global map
literal driving `__odinc_global_init`): pre-fix all four demote
(`ssa plan: demote ... needs a context`, `ssa fallback: ... (plan)`);
post-fix all SSA-emit and exit 42 under linear, spill, passes-off and
both verifiers, matching direct. Callers observe the installed
allocator sentinel (`context.allocator.data` = 0x12340/0x23450/
0x45670/0x56780 per shape), so a zeroed/default context would fail.

**OLS census (M8.154 method, identical flags, fresh process,
`ODINC_NO_INCREMENTAL=1`).** Pre-fix at 53e5101: 3165 SSA-emitted /
350 direct fallbacks / 5 plan demotions. Post-fix: 3170 / 345 / 0;
the fallback diff is exactly the five procedures above. Build exit
0 (~3.27 GB max RSS), `ols version dev` runs.

**Tests:** `test_contextless_own_context_ssa` in
`src/ir/lower_test.odin` (builds the repro with the real compiler
under both verifiers, asserts SSA emission and no demotion for every
shape including `__odinc_global_init`, runs exit 42).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set,
binary rebuilt via `./build.sh`): `odin test src/ir` 50/50 and
## M8.167 complex32 division runs the oracle's scaled formula in both backends

**Outcome.** The 53 signed-zero imag divergences documented under
M8.164 are closed: complex32 division in the direct emitter and in
SSA lowering now runs the oracle's scaled division instead of the
naive formula both used to share. SSA no longer merely mirrors the
direct emitter here; both mirror `quo_complex32`.

**Oracle algorithm (inferred, then verified against the runtime
source).** The oracle does not divide complex values inline: its
`lb_emit_arith` calls `quo_complex32` (base/runtime/internal.odin)
for complex32 `Token_Quo`. That proc widens both operands to f32
and branches on magnitudes:

    if abs(mr) >= abs(mi) {
        ratio := mi / mr
        denom := mr + ratio*mi
        e = (nr + ni*ratio) / denom
        f = (ni - nr*ratio) / denom
    } else {
        ratio := mr / mi
        denom := mi + ratio*mr
        e = (nr*ratio + ni) / denom
        f = (ni*ratio - nr) / denom
    }
    return complex(f16(e), f16(f))

(the complex64/128 procs are the same shape at f32/f64; this change
is confined to complex32.) A numpy f32 model over a 456,976-case
runtime corpus (below) showed this is the only candidate with zero
non-NaN differences from the oracle: the shared naive formula
differed on 83,888 lines (1,096 real and 1,096 imag signed-zero
components, plus 27,440 lines per component where an infinite
denominator made the naive form return NaN where the scaled form
returns a finite signed zero), and a per-step-f16-narrowing naive
variant differed far more (151,814 lines against the same probe's
oracle). At f32 precision the scaled and naive forms agree after
the final f16 narrowing almost everywhere, which is why M8.164
saw only the signed-zero cases on its sparser corpus.

**Fix.** Direct: `emit_complex32_div_scaled` in module_emit.odin
runs both arms on the already-widened f32 frame temps (abs compare
via sign-bit clear + ucomiss, unordered falling to the second arm),
writing the un-narrowed f32 pair for the existing f16 narrowing
loop; the `.Quo` case of the f16 branch no longer recurses into the
fake complex64 naive sequence. SSA: `lower_complex32_div_scaled`
in lower.odin evaluates both arms as f32 IR ops and selects on an
ordered `FCmp Ge` of the sign-cleared divisor halves (unordered
selects the second arm, exactly as the runtime proc's `>=` does;
the discarded arm is pure values, so branchless selection is
bit-identical to branching), then the existing single FPTrunc to
f16. No interp.odin change: bitcast/and/fcmp/select/fdiv shapes
already execute there.

**Evidence.** Runtime-value probe (operand halves passed via argv,
so neither the oracle's nor SSA's constant folding can rewrite the
corpus; 26 half patterns - signed zeros, subnormals incl. min/max,
±0.5/1/2, max, ±inf, quiet/signaling NaNs with payloads - all
26^4 operand-component combinations = 456,976 divisions, by bit
pattern): pre-fix direct differed from the oracle on 83,888 lines;
post-fix direct differs on 51,820 lines, every differing component
an oracle NaN payload/sign (31,140 real / 25,112 imag component
incidences - the pre-existing competing-NaN operand-order class
from M8.164, where an add/mul feeding the division has NaN inputs
on both sides and each backend propagates its destination
operand's payload), with zero signed-zero, zero other-value and
zero infinity differences. Post-fix SSA matched the runtime oracle
on all 456,976 lines in this shape. A seeded randomized sweep
(32 half patterns: edges plus a fixed-seed random tail with
finite/inf halves only, no NaN inputs) gives oracle == direct ==
SSA bit-exact on all 1,048,576 cases.

**Tests:** INTERP case `complex32_arith` gains both-arms signed-zero
divisions (nonzero numerators reaching an exact -0 imag in each
arm, zero numerators reaching -0 real/imag, and signed zeros from
an infinite divisor) and PAIR case `complex32_arith_pair` gains the
two nonzero-numerator arm cases; the stale "division keeps the
shared naive formula" note in `test_interp_complex32_ops` is
updated. The minimized program was also run standalone under
oracle, direct and SSA (all exit 42-equivalent).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set to
the rebuilt binary): `odin test src/ir` 49/49 and
`odin test src/backend/x64` 115/115.
## M8.169 SSA BE bit-set images: array-backed loads/stores, wide sets, stack params

Follow-up to M8.162 (SSA endian stores) and the direct BE bit-set
load fix (303d0f4). Root cause: global/TLS images were already
correct in SSA builds - both backends share `emit_module_full`'s
permute - but SSA typed loads/stores keyed the byte swap off
`effective_endian`, which is zero for array-backed BE bit sets (the
BE flag lives on the array element type, not the array):

- word sets (ssa_encode): the swap was a no-op, so stores wrote
  host-order bytes and loads read the BE image little-endianly.
- pair sets (ssa_select): 9..15-byte sets never swapped; 16-byte
  sets swapped only for scalar backings.
- wide memory sets (lower): literals were built at LE byte offsets
  and membership read byte `idx/8`, so SSA-stored objects were
  host-order (self-consistent) while membership on BE-image
  globals (struct/array fields, hand-built buffers) was all-false
  - coincidentally the oracle's own array-backed membership quirk.
- stack parameters: a scalar BE word argument was swapped by the
  caller's Store_Stack but loaded raw by both callee prologues;
  pair stack words travelled host-order on both sides (consistent
  SSA-to-SSA, wrong against a direct-emitted counterpart).

Fix: a layout-aware per-element chunk swap (`bitset_be_elem_size`:
scalar backing swaps the whole value, array backing swaps each
element) at every typed boundary - encode word load/store/stack
store (`enc_bitset_word_swap`; the address is reloaded after the
swap because it clobbers R10/R11, and BE bit-set loads/stores now
take MASK_ALL scratch), select pair load/store and stack-arg
staging (MIR Bswap for 8-byte elements, shift/and/or for 2/4-byte;
the load range mask now runs after the swap), both prologues'
stack-parameter loads (linear and spill; register parameters
arrive host-order and are unchanged), and the lowering's wide-set
literal/membership byte offsets (mirrored within the element) +
permuted complement named mask. Word-wise wide binary/eq/subset
ops are permutation-invariant and unchanged. The interpreter
chunk-swaps typed loads/stores and permutes global aggregate
images to the BE layout at init (it previously copied sema's LE
logical image).

One deliberate divergence from the direct emitter's helper: the
SSA chunk swap clears each chunk before OR-ing the swapped bytes
back, including a full-width chunk, where
`emit_bitset_swap_chunks` ORs the swap into the unmodified
register. The direct emitter therefore corrupts 8-byte scalar-BE
words and [2]u64be pair words with host|BE duplicates on
store/load round trips (its BS8BE equality answers false; oracle
and SSA answer true, with clean BE raw bytes matching the
oracle). That direct bug is untouched here (out of scope); the
PAIR case excludes the affected equality/raw-local assertions.

Evidence (minimized repros, direct vs SSA byte dumps via
transmute): before, array-backed globals had correct raw images
but all-false membership, and SSA stores to locals/globals wrote
host-order bytes (e.g. wide local `01 02 00 ...` vs direct
`00 00 ... 02 01`); after, direct and SSA outputs are identical
except the direct full-width-chunk shapes above, where SSA
matches the oracle. Scalar BE globals, struct/array/union fields,
distinct sets, TLS assignments, wide complements and stack-passed
parameters (word/pair/wide) all agree.

Residuals (pre-existing, untouched): atomic RMW/CAS on BE bit
sets still operate on the raw memory image with host operands in
both backends (the oracle rejects BE atomic RMW outright; odinc's
sema rejects only the array-backed forms), and wide memory-class
`unaligned_store` staging is unreliable in the direct emitter
(also for LE sets).

Tests: PAIR case `be_bitset_globals` and interp-only
`test_interp_be_bitset_globals` in src/ir/lower_test.odin.
Suites under flock (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN`
set): `odin test src/ir` 50/50 and `odin test src/backend/x64`
114/114, PAIR differential at full width (linear/spill x
passes/off).

## M8.170 (tentative) the remaining intrinsics.alloca alignment shapes

**Census correction.** The M8.154 OLS table lists
`unsupported expression: Alloca` x2 (`scan_duplicate_keys`,
`unmarshal_struct`), but that census predates M8.149 reaching the
measured tree: a fresh OLS build at the pre-change HEAD
(`ODINC_DEBUG_SSA=1`, M8.154 flags) already SSA-emits both
procedures and shows zero Alloca-reason declines (3170 emitted /
345 fallbacks). A 21-shape probe program (`#force_no_inline`
wrapper per shape, `-backend:ssa ODINC_DEBUG_SSA=1`) found the
shapes M8.149 still declined: a runtime alignment operand, a
non-power-of-two constant alignment (24), a constant 0 alignment,
and a negative constant alignment (-32, a unary expression rather
than an `Int_Literal`). Every other constant form (named/local
constants, `1 << 5`, `align_of(...)`, `size_of(...)`, casts,
`8 + 8`, a polymorphic `$A`) folds to `Int_Literal` in sema and
already emitted; constant sizes above 1 MiB take the dynamic form.

**Oracle semantics** (probed): the alignment "must be constant",
"must be a power of 2 or 0", "must not exceed 1<<29", and "must be
non-negative"; the size must be non-negative. Align 0 passes sema
but crashes the oracle's own codegen (LLVM align 2^63). odinc's
sema accepts these shapes and the direct emitter ignores the
alignment operand, so each is a legal odinc program that SSA
declined to the direct fallback.

**Fix** (`lower_alloca` + selection/encode/interp, M8.149
invariants preserved): a constant 0 alignment takes the default
16 immediate form (previously declined: `a <= 0`); a constant
power-of-two alignment within the oracle's 1<<29 cap takes the
immediate form as before, and above the cap declines precisely
(`alloca alignment exceeds 1<<29` - the imm32 masks also break
there); everything else odinc's sema accepts takes a new dynamic
IR form (`size == -1`, operands {size, align}, immediate align
field 0) whose encoder clamps the runtime alignment to at least
16 (signed), rounds it up to a power of two by bit smear, and
runs the M8.149 arithmetic in registers (rax/rcx/rdx/r10 declared
as scratch for the instruction): `rsp -= align_up(size) +
align_up(outgoing)`, `rsp &= -align`, block = `rsp + reserve`.
Rounding up is a stronger alignment than requested - sound - and
the reserve stays a multiple of the effective alignment, so
stack-argument staging and older blocks stay out of the callee
frame exactly as in M8.149. The verifier accepts the second
operand (integer-typed, immediate field 0), the dump prints it,
and the interpreter applies the same clamp/ceil.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`): the probe
program's four declined wrappers (`ssa lower failed: w3/w8/w9/w10`)
all SSA-emit after the fix with the alignment results expected
(runtime-32 aligned, 24/0/-32 checksum-correct); direct and SSA
exits agree on every entry (the const-size wrappers read
uninitialized bytes, so their sums are noise in both). OLS
re-tally after the fix is identical to before: exit 0, 3170
SSA-emitted / 345 fallbacks, zero Alloca-reason declines,
`scan_duplicate_keys`/`unmarshal_struct` emitted at the same
offsets, `ols version dev` runs.

**Regression coverage** (`src/ir/lower_test.odin`):
`alloca_align_forms` INTERP case (align 0 const + dynamic,
runtime alignments 32/0/-8/24, constant 24; checksums plus
16-byte alignment only, since the direct emitter ignores the
operand; zero fallbacks pinned), `alloca_runtime_align_pair`
PAIR case (loop dynamic alloca at runtime alignments 32/64/96
followed by a 10-argument call plus a Wide aggregate, block
re-verified after the call - the M8.149 corruption pattern), and
`alloca_runtime_align_aligned` SSA-only ALIGN case (runtime 64,
runtime 24 and constant 24 rounded to 32, 0 taking the default
16).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set):
`odin test src/ir` 50/50 and `odin test src/backend/x64` 115/115.
Remaining alloca divergences are sema-level, not SSA: odinc
accepts the one-argument form and types the result `rawptr`
where the oracle requires both operands and returns `[^]u8`;
the direct emitter still ignores the alignment operand (16 only).

## M8.171 (tentative) map identity equality and pair truncation in SSA

**Census rebuilt first** (M8.137/M8.154 method, this worktree at `f0e5f03`,
`ODINC_NO_CACHE=1 ODINC_DEBUG_SSA=1`): `tests/src/bst.odin`; one synthetic
program importing fmt/strings/strconv/encoding-json/hash/math-big/math-rand/
time/sync/reflect/math-linalg and exercising bit sets (one-word and 128-bit),
unions, struct-valued maps, multi-returns, complex/quaternion, matrices,
`#simd`, `#soa` arrays and generics; and the full OLS build with the M8.154
flags. Each emitted `ssa fallback: <proc> (...)` line is joined to the same
procedure's `ssa lower failed` / `ssa select failed` reason (dead planned
procedures do not inflate counts).

| census | SSA-emitted / emitted | fallbacks | non-procedure-kind reasons |
| --- | --- | --- | --- |
| bst | 318 / 473 | 155 | none (all foreign/asm/stub leaves) |
| synthetic | 912 / 1091 | 179 | 1x `unsupported conversion (int -> complex128)`; 1 select failure |
| OLS (M8.154 flags) | 3170 / 3515 | 345 | 3x `comparison of map[..] values`, 1x `slice of unsupported type`, 1x `unsupported global '__pkg17$environ'`, 1x `unsupported lvalue: Type_Assert` |

The two picks are the top tractable reasons not owned by another milestone:
**map-value comparison** (3 OLS instances, the most frequent non-structural
reason) and **`truncate of a 2-word value`** (the only select decline left in
the synthetic census).

**1. Map identity equality.** Sites: `get_full_symbol_from_selector` /
`get_full_symbol_from_identifier` (`symbol.value != nil`) and `unmarshal`
(`Value` union), all `comparison of map[int]^__pkg36$Expr values` /
`comparison of map[string]__pkg44$Value values`. Root cause:
`lower_eq_mem_check` (`src/ir/lower.odin`) has cases for structs, arrays,
matrices/SIMD, quaternions, bit sets, unions and dynamic arrays, but a Map
value fell into the final `case:` decline. The direct emitter's deep equality
(`emit_deep_eq_depth_inner`, `.Map`) loads the map data pointer - word 0 of
the header - from each operand and compares those words: a map compares by
identity. The reference rejects comparing two maps directly, so the shape
only arrives through union/aggregate equality. Fix: a `.Map` case loading word
0 of each address as `u64` through a `^u64` field pointer and branching to the
fail block on `ICmp Ne`. Probed against the oracle on `union{int,map} == nil`
for a zero union, an int variant, a non-empty map and an empty-but-assigned
map: oracle, direct and SSA agree on all four.

**2. Pair truncation.** Site: `math/big.int_itoa_raw` indexes `RADIX_TABLE`
with a `_WORD` (`distinct u128`) expression; the checked index conversion to
`int` lowers (`convert_value` in the array/pointer/slice/dynamic index paths)
to a `.Trunc` whose operand is a 2-word value, which selection declined
(`truncate of a 2-word value`, `ssa_select.odin`). The IR was already legal
and understood: the verifier accepts an integer pair source with a one-word
integer result, and the interpreter computes exactly the low word
(`interp.odin`, `.Ext, .Trunc`: "Truncating a pair to one word is its low
word"). Fix (selection only): a `Pair_Int` operand with a one-word result
emits `Mov` of the operand's word 0 at the result type - two's complement
truncation is the low word for both signednesses. A 2-word *result* and a
`Pair_Float` operand (complex128) keep the precise decline, matching the
interpreter's rejection of a float-pair truncate.

**Census delta after both fixes.**

| census | SSA-emitted | fallbacks | map comparisons | trunc select failures |
| --- | --- | --- | --- | --- |
| synthetic | 912 -> **913** | 179 -> **178** | 0 | 1 -> **0** |
| OLS | 3170 -> **3173** | 345 -> **342** | 3 -> **0** | 0 |
| bst | 318 | 155 | 0 | 0 |

The OLS build still exits 0 and `ols version dev` runs; bst is byte-for-byte
the same tally. Remaining non-structural reasons: the one
`int -> complex128` conversion (left: complex conversion family),
`slice of unsupported type`, `unsupported global '__pkg17$environ'` and
`unsupported lvalue: Type_Assert`.

**Regression coverage** (`src/ir/lower_test.odin`, PAIR cases): 
`map_union_equality` (union holding a map compared with nil and with another
union over the same map, plus an int variant; the probe must SSA-emit) and
`pair_trunc_index` (array indexing with `u128 % 16` and `i128 & 15` indices -
the implicit index Trunc - plus explicit `int`/`u64`/narrow pair casts, with
known answers for a high-word-set u128 and a negative i128).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): `odin test src/ir` 51/51 and
`odin test src/backend/x64` 115/115.
## M8.173 matrix-of-complex32 arithmetic lowers natively in SSA

**Root cause.** `lower_matrix_binary` gates on the matrix element type
(`is_float_scalar` or an integer representation of at most 8 bytes). A
complex32 lane is `Complex64` at 4 bytes - neither - so every matrix
expression over complex32 lanes declined whole with `matrix operation on
unsupported element type complex32`, even though scalar complex32
arithmetic has lowered since M8.164. The scalar operand of `M * 2` also
declined earlier: the checker coerces the literal to the element type as a
`Conversion` to complex32, and the complex32 entry gate only accepted
complex sources (`conversion to complex32 from int`).

**Fix** (`src/ir/lower.odin`, matrix/complex32 regions only):

- The element gate accepts complex32 lanes; `matrix_element_op` routes
  their Add/Sub/Mul through `lower_complex32_binary` (M8.164), so
  elementwise add/sub, hadamard and outer products reuse the same
  per-half widen/op/narrow sequence as the direct emitter's
  `emit_c32_addsub_widened` / `emit_c32_mul_widened`.
- Matmul keeps the direct emitter's accumulation order: each product is
  f16-narrowed per step and `acc = prod + acc` (the product is the first
  addend, which decides the NaN payload when both are NaN).
- `M * 2` with an untyped numeric literal (conversions peeled, exactly
  like the direct emitter's `c32_diag_scalar`) is a diagonal-matrix
  product: nested r/c/k loops with the off-diagonal terms zero and the
  running sum read back each step. A typed scalar stays elementwise, and
  `2 * M`, `M * 2.0` and `M *= 2` follow the same distinction.
- Aggregate negation is `0 - a` per f16 half (signed zeros become +0,
  signaling NaNs quiet), not a sign flip: a matrix is an aggregate and the
  reference's aggregate path negates arithmetically. Scalar complex32
  negation keeps its M8.164 sign flip.
- `conj` on a complex32 matrix flips each lane's imaginary sign bit (the
  reference copies the aggregate and flips the same bit).
- Integer/float -> complex32 conversions now lower (real part through the
  ordinary half conversion, imaginary part +0), which is how the checker
  represents matrix scalar operands and explicit `complex32(x)`.

**Encoder fix** (`src/backend/x64/ssa_encode.odin`, float ALU): the
commutative memory-fold used to swap a spilled first operand with the
second (`addss b, [a]`), which flips the NaN payload when both operands
are NaN. FAdd/FMul are value-commutative but not payload-commutative, so
only the second operand is folded now. This is backend-wide, not
matrix-specific, and it is what makes the merged NaN-payload cases match
the direct emitter under every allocator.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`): the merged e2e
programs `complex32_matrix_neg`, `complex32_matrix_arith` and
`complex32_matrix_scalar` (oracle-checked bit patterns, extracted from
`tests/e2e.sh`) now log `ssa emit: main` and exit 42 under both
`-ssa-regalloc:linear` and `-ssa-regalloc:spill`; before the change all
three fell back at the element gate (arith also needed the conj case).
A full element dump (2x2/3x3/2x3/3x2/vector/1x1 products, row-major and
distinct element types, add/sub/neg/scalar literal both sides/float
literal/typed scalar/hadamard/outer/transpose/conj/compound ops) is
byte-identical between direct and SSA under both allocators. All 42
SSA e2e cases extracted from `tests/e2e.sh` pass.

**Regression coverage** (`src/ir/lower_test.odin`):
`complex32_matrix_pair` PAIR case (all shapes above with the direct
emitter's expected patterns, probe `#force_no_inline`; direct == SSA for
linear/spill x passes on/off) and `test_matrix_complex32_emitted` (builds
with `ODINC_DEBUG_SSA=1` and asserts `matrix32_probe` and `main` are
really SSA-emitted under both allocators, exit 42).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set):
`odin test src/ir` 52/52 and `odin test src/backend/x64` 115/115.

**Remaining declines** (unchanged): matrix lanes whose element is an
8-byte complex64/complex128 still decline at the element gate; `conj` is
modelled only for complex32 matrices; scalar complex32 abs/min/max/
literals/atomics and conversions FROM complex32 keep their M8.164
precise declines.

## M8.175 (tentative) scalar -> complex conversions, asserted-address lvalues and foreign data globals in SSA

**Census rebuilt first** (M8.137/M8.154/M8.171 method, this worktree at `f567535`,
`ODINC_NO_CACHE=1 ODINC_DEBUG_SSA=1`, each `ssa fallback: <proc> (plan)` line
joined to the same procedure's `ssa lower failed` / `ssa select failed` reason):
`tests/src/bst.odin` and one synthetic program importing
fmt/strings/strconv/encoding-json/hash/math-big/math-rand/time/sync/reflect/
math-linalg/sys-posix and exercising bit sets, unions, struct-valued maps,
multi-returns, complex/quaternion, matrices, `#simd`, `#soa` arrays, generics,
a scalar -> complex conversion, `&u.(T)` and `posix.environ`.

| census | SSA-emitted / fallbacks before | after | non-procedure-kind reasons before |
| --- | --- | --- | --- |
| bst | 318 / 155 | 318 / 155 | none (all foreign/asm/stub leaves) |
| synthetic | 906 / 179 | **910 / 175** | 1x `unsupported conversion (int -> complex128)`, 1x `unsupported float conversion`, 1x `unsupported global '__pkg17$environ'`, 1x `unsupported lvalue: Type_Assert` |

After the fixes the synthetic census has no non-procedure-kind reason left; bst
is byte-for-byte the same tally and its output is unchanged.

**1. Scalar -> complex conversion.** Site: `lower_conversion`
(`src/ir/lower.odin`). Complex -> complex was modelled (component-wise convert
and repack) but a non-complex source had no case: an integer source fell to
`unsupported conversion (int -> complex128)`, a float source to
`unsupported float conversion`. Root cause: the direct emitter's
numeric -> complex path (`module_emit.odin`, `types.is_complex(expr.type)`)
converts the source into the component register and stores `+0` as the second
component; the SSA lowering never built that shape. Fix: a `types.is_complex(dst)`
case (complex32 is still declined by the gate above) that converts the source
to the component type - `SIToFP`/`UIToFP` for integers (`UIToFP` on u64 goes
through the selector's unsigned helper, the direct emitter's
`emit_u64_to_float`), `convert_value` for f32/f64 (FPExt/FPTrunc) - and packs
it with `+0` through `complex_pack`. f16 sources and 2-word integer sources
(i128/u128) deliberately stay with the direct emitter: it feeds their raw low
word to `cvtsi2sd` (f16 bits are not a number), which this IR cannot mirror.

**2. `&u.(T)` lvalue.** Site: `lower_addr` has no `.Type_Assert` case, although
the direct emitter's `.Address_Of` explicitly handles it (`emit_type_assert_addr`:
tag check, abort on mismatch, then the payload address). Fix: check the tag with
the existing `lower_type_assert`, trap on mismatch (the same
`odinc: type assertion failed` abort as the value form), and return
`payload_ptr(payload, T)` as the address.

**3. Foreign data global.** Sites: `.Global` in `lower_expr` and `lower_addr`
declined every `g.is_foreign` global (`unsupported global '__pkg17$environ'`),
even though the direct emitter addresses one through its GOT slot. Fix: lower
it as a plain `Global_Addr`; selection skips the emit-slot requirement for
foreign globals; the encoder emits `mov reg, [rip+disp32]` with the same
`GOTPCREL` relocation to the foreign symbol name the direct path uses
(`mov_r64_rip_m64` + `foreign_symbol_name`). First hit in the wild:
`posix.environ` (`[^]cstring`, libc data).

**Bit-exactness** (direct vs SSA, same source, both binaries run and their full
output diffed): complex128 from int (0, -1, min, max, 1<<53, (1<<53)+1,
-((1<<53)+1), 12345), from u64 (0, 1, max, (1<<63)+3), from f64 (0, -0.0, 1.5,
min, max, 1/3) and from f32 (1.5, -2.25, max, 0.1); complex64 from the same int
and f32 values. Every `transmute(u128)`/`transmute(u64)` bit pattern is
identical, including the sign of a `-0.0` real component and the `+0`
imaginary component. The asserted-address probe mutates the payload through
`&u.(int)` and reads it back, and a tag mismatch aborts with the identical
message and exit status in both backends. `posix.environ[0]` prints the same
string.

**Regression coverage** (`src/ir/lower_test.odin`): INTERP case
`complex_scalar_conversions` (int/u64/f32/f64 -> complex128, int -> complex64,
`&u.(int)` and `&u.(f64)` payload mutation) and PAIR case
`scalar_complex_and_foreign_global` (the edge-value bit patterns above asserted
inside the program, plus a locally declared `foreign libc { environ: [^]cstring }`
read at runtime).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): `odin test src/ir` 51/51 and
`odin test src/backend/x64` 115/115.

## M8.176 complex32 multiply NaN payload order; constant-scalar matrix quirk

**Multiply NaN payloads.** The oracle's `lb_emit_arith` complex multiply
(`src/llvm_backend_expr.cpp`, `is_type_complex`) is a fixed sequence of
scalar f16 ops in source order: `x = ar*br`, `y = ai*bi`, `re = x - y`,
`z = ai*br`, `w = ar*bi`, `im = z + w`. Each f16 op lowers to
`__extendhfsf2` / `mulss|addss|subss` / `__truncsfhf2`, and SSE keeps the
*destination* operand's payload when both operands are NaN. The direct
emitter's complex32 mul computed the imaginary sum as `w + z`, so a pair
whose two products are both NaN selected the wrong payload (real part and
all four products were already ordered correctly). Fix: the imag sum uses
`z` first in `emit_complex_binary` and `emit_c32_mul_widened`
(`src/backend/x64/module_emit.odin`), and `lower_complex32_binary`
computes `im_t2 + re_t2` (`src/ir/lower.odin`). Example: `(7e01,7e02) *
(7e03,7e04)` is `0x7e027e01` in the oracle; it was `0x7e017e01`.

Fuzz before/after (deterministic xorshift, NaN-heavy halves; direct vs
oracle): scalar complex mul 6/1500 diverging before, 0/1500 after, and
0/20000 on the extended run; 2x2 matrix set (matmul, hadamard, outer, +, -,
neg) 0/400 and 0/3000 after (the earlier matrix fuzz had 47/576 before the
narrowing fix and inherited the imag order). SSA matches the same oracle
outputs on both corpora.

**Constant-scalar x matrix.** With `K :: complex32(2); K*A` the oracle
returns `diag(K)` and ignores `A` completely (also for `complex32(2)*A`,
`K*B` with NaN entries, and `K*Z` for a zero matrix). The mechanism is
`lb_const_value`'s scalar-to-matrix materialization
(`llvm_backend_const.cpp`: the scalar goes on the diagonal and it
`GB_ASSERT(row == column)`s), so a non-square matrix aborts the compiler.
The same diag result appears for f16 and complex64 matrices; for f32 the
oracle instead computes the diagonal-matrix product (a NaN off-diagonal
contaminates the result: `2*[1,NaN;1,4]` is `[2,NaN;2,NaN]`, not the
elementwise `[2,NaN;2,8]`), and a runtime scalar x matrix is elementwise in
every type. odinc gives the elementwise product for a typed scalar and the
diagonal-matrix product for a literal scalar, for all element types.

Decision: NOT matched. It is a proven oracle bug (A ignored, non-square
asserts, inconsistent with the oracle's own runtime-scalar and f32
behaviour), and matching it would deliberately break a currently sane
operation. The existing literal-scalar diagonal-product emulation is kept.
## M8.177 matrix-of-complex64/128 arithmetic and conjugate lower natively in SSA

**Root cause.** `lower_matrix_binary`'s element gate accepted float scalars,
<=8-byte integer representations and complex32 only. A complex64/complex128
lane is neither (`is_int_rep` excludes `Complex64`/`Complex128`), so every
matrix expression over those lanes declined whole with `matrix operation on
unsupported element type complex64`, although the direct emitter handles them
through its per-component complex paths (`emit_matrix_binary`'s
`is_cplx_elem` arms and `emit_elem_mul`). `conj` had the same shape:
`lower_matrix_conj` was modelled for complex32 lanes only and declined
complex64/128 with `conjugate of matrix with unsupported element type`.

**Fix** (`src/ir/lower.odin`, matrix/complex regions only):

- The element gate accepts 8-byte complex lanes (`is_cplx64`).
  `matrix_element_op` routes them through `matrix_complex64_op`: add/sub are
  per-component f32/f64 adds, mul is the direct emitter's product order
  (`re = a_re*b_re - a_im*b_im`, `im = a_re*b_im + a_im*b_re`) - the shared
  sequence of hadamard/outer products and the scalar-product path.
- Matmul accumulates exactly like the direct emitter's buffer loop: one
  helper (`matrix_complex64_matmul_step`) computes the product and does
  `acc = acc + prod` per component, the accumulator being the first addend,
  with the imaginary product order `(a_im*b_re) + (a_re*b_im)` - different
  from the elementwise product above. The accumulator starts at `+0`/`+0`
  (the direct emitter zeroes its result buffer), so a `-0` product picks up
  the reference's `+0 + -0 = +0` first step; the packed round trip the direct
  emitter does through that buffer is exact bit movement.
- Scalar products read the matrix lane as the first product operand
  whichever side the scalar is written on (the direct emitter loads the
  matrix into `t0/t1` and the scalar into `t2/t3` before the mul), while
  add/sub keep the written order (`1 - M` is scalar-minus-matrix).
- `conj` flips the imaginary component's sign bit per lane at f32/f64 width
  (`flip_component_sign`), the reference aggregate conjugate.
- `complex_component_op` applies the operation at the component type (f64 for
  complex128) instead of a hardcoded f32.

**Shapes** (all fell back whole before, all SSA-emitted after; the direct
emitter is the reference): 2x2/3x3/2x3x2 matmul, matrix*vector and
vector*matrix, elementwise add/sub (both operand orders), scalar add/sub/mul
on either side (untyped int and float literals, typed complex and float
constructor scalars), hadamard and outer products, compound `*= += -=`,
`#row_major` operands and results, distinct complex element types, 1x1
products, transpose (already generic), and `conj`. complex32 keeps every
M8.173 path unchanged.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`): a 66-value element dump
(2x2/3x3/2x3x2 products, vectors, row-major and distinct types, scalar ops
both sides, hadamard/outer, compound, conjugate, NaN/inf lanes with distinct
NaN payloads in every part so a swapped operand shows up) is byte-identical
between the direct emitter and SSA under `-ssa-regalloc:linear|spill` x
passes on/off. The direct-vs-`ssa emit` transition for the merged main is
`matrix operation on unsupported element type complex64` (then
`conjugate ... complex64` for the conj-only variant) before, `ssa emit: main`
after. Two new merged e2e programs (`complex64_matrix_arith`,
`complex128_matrix_arith`, each with its `_ssa` twin) assert oracle-checked
bit patterns for the shapes above; the oracle, the direct emitter and SSA all
exit 42.

**Direct-vs-reference divergences found while extending the e2e** (all
pre-existing in the direct emitter, unchanged here, excluded from the e2e
patterns and pinned against the direct emitter in the PAIR case instead):

1. `M * untyped-literal` for 8-byte complex lanes: the reference treats the
   literal scalar as a diagonal matrix (`M * 2` is a matmul), the direct
   emitter does an elementwise product. complex32 has the diagonal rule
   (M8.173); complex64/128 do not.
2. Aggregate negation `-A`: the reference negates as `0 - a` per component
   (complex32 matches since M8.173); the direct emitter sign-flips every
   4-byte chunk, which is wrong for complex128 (it flips the low mantissa
   word) and turns `-0` into `+0` differently for complex64. SSA keeps
   `negation of matrix with unsupported element type complex64` as a precise
   decline.
3. NaN payload selection of complex products/adds differs between the direct
   emitter and the reference (operand-order dependent); SSA reproduces the
   direct emitter exactly, and the PAIR case pins it.

**Regression coverage** (`src/ir/lower_test.odin`): PAIR case
`complex64_matrix_pair` (62 asserted bit patterns over the shapes above,
including the literal-scalar products and NaN payloads; probe
`#force_no_inline`) and `test_matrix_complex64_emitted` (builds with
`ODINC_DEBUG_SSA=1` and asserts `matrix64_probe`, `matrix128_probe` and
`main` are really SSA-emitted under both allocators, exit 42).

**(c) conversions FROM complex32.** Probed against both compilers: the only
casts from complex32 the checker accepts are complex32 -> complex64,
complex32 -> complex128 and complex32 -> distinct complex32; complex32 -> f32,
f64, f16, i32, u32 and i64 are rejected by the reference and by odinc's
checker alike, so there is no direct-emitter behaviour to mirror for them.
The legal ones already lower natively in SSA (the complex<->complex
conversion branch) and are bit-identical to the direct emitter and the
reference (`c32->c64 402000003fc00000`, `c32->c128 (1.5, 2.5)` from
`0x41003e00`). The `conversion involving complex32` decline in
`lower_conversion` therefore stays as an unreachable-shape precise reason.
`real`/`imag` of complex32 were already handled by the generic `.Component`
path (they are f16-typed, so the complex32 entry gate does not apply).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin
ODINC_NO_CACHE=1`, `-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set):
`odin test src/ir` 53/53 and `odin test src/backend/x64` 115/115.
## M8.178 (tentative) OLS at SSA scale: capped map make and map-index free fixed

**Outcome.** Validating the backend on OLS (`/home/yuzer/code/ols`, Odin
`2666f9c85`) by building its full test binary under `-backend:ssa` and running
OLS's own 1113 tests surfaced two miscompiles, both now fixed. The direct
baseline of the same tree is 1113 tests with the 2 known hover failures; the
full SSA suite no longer crashes at startup but still hangs on a further bug
(below).

**OLS build census and footprint.** OLS server (`src/`, `-no-bounds-check
-o:speed -define:VERSION=dev -backend:ssa`, `ODINC_NO_CACHE=1`,
`ODINC_DEBUG_SSA=1`): exit 0 in 6.9 s wall, max RSS 3,352,616 KB (~3.35 GB),
binary prints `ols version dev`. 5931 plan attempts, 3175 emitted instances:
2835 SSA-emitted (89.3%) and 340 direct fallbacks (339 runtime leaves such as
foreign/asm/builtin wrappers - `default_context`, `map_lookup_dynamic`,
`new_aligned$N` - and 1 `slice of unsupported type` for `core:bytes`
`_copy_buffer`). The tests binary (`tests/`, `-build-mode:test` with
`ODIN_TEST_FAIL_ON_BAD_MEMORY` and 2 threads): exit 0 in 8.3 s, max RSS
4,079,904 KB (~4.08 GB), 4484 emitted / 358 fallbacks (92.0% SSA).

**Bug 1 - `make(map[K]V, cap)` always reported `Invalid_Argument`.** Minimal
repro: `m, err = make(map[int]string, 64)` under SSA returns
`.Invalid_Argument` and the map is never reserved (direct returns nil).
`lower_make_map` builds the reserve error as a phi of the reserve result and
the negative-capacity constant, but passed the incoming values in the order
`[ret, neg_err]` with preds `[call_bb, entry_bb]` while the target block's
predecessor list is `[entry_bb, call_bb]` (the cond_br edge is created before
the call edge). It also materialized `neg_err` in the join block, where it
does not dominate the entry edge. `simplify_terminators` then dropped the
dead edge's phi incoming *by preds index*, which removed the reserve result
instead of the constant, so every capped make stored `3`. Fix
(`src/ir/lower.odin`): materialize `neg_err` in the entry block and pass
`[neg_err, ret]` with `[entry_bb, call_bb]`.

**Hardening (`src/ir/simplify.odin`).** `remove_terminator_edge` now locates
the phi incoming to drop by predecessor identity
(`edge_occurrence(phi_preds, from, which)`) instead of reusing the preds
index. A phi whose incoming order does not mirror the preds list is rejected
by the verifier but not by production, and silently dropping the wrong value
is a miscompile. Verified with the OLS test binary: the verifier
(`ODINC_DEBUG_IR_VERIFY=1`, all procs) reports no IR errors.

**Bug 2 - `free`/`delete` of a map index value read through a null address.**
Minimal repro:
```odin
main :: proc() {
	m: map[string]string
	key := "k"
	delete(m[key])
}
```
`delete(m[k])` resolves to `delete_string` on the map value. The map index
address is null when the key is missing (`lower_map_index_addr`), and
`lower_free`'s string/slice/dynamic branch loaded the header through it: the
direct emitter loads a zeroed header instead (`emit_map_index_value` picks a
zero temp when the entry pointer is null), so the payload is nothing to free.
The SSA build segfaulted; this was also the first crash of the OLS test
binary (collecting its `builtin.odin`: `delete(file_pkg.doc[uri_key],
collection.allocator)` on a missing key). Fix (`src/ir/lower.odin`): new
`lower_nonnull_addr` helper (addr if non-null, else the address of a zeroed
temp of the header type, phi incoming ordered by predecessor order) used when
the freed operand is a map index.

**Regression coverage** (`src/ir/lower_test.odin`): PAIR cases
`map_make_with_capacity` (capped make of 0/1/64/1000 must return no error and
be usable) and `map_free_missing_key` (`delete` of a missing string, slice and
dynamic map value is a no-op, no crash).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): `odin test src/ir` 52/52 and
`odin test src/backend/x64` 115/115.

**Remaining declines.** The full SSA OLS test binary still hangs after
startup: two worker threads hit a bounds failure and exit only their own
thread (`odinc: index out of bounds`), leaving the runner waiting (10 min
timeout, 0 tests finished). Bisecting with `ODINC_DEBUG_SSA_ONLY` over the OLS
server package (`__pkg48`) converges on `get_completion_list`: with only that
proc SSA, `completion_insert_replace_edit` completes with the correct
completion but fails the leak check (25 bytes leaked; valgrind sees the block
as still reachable, no stack). `collect_symbols` was the first OLS proc
bisected this way and now passes its test under SSA-only. `-ssa-passes:off`
and `-ssa-regalloc:spill` do not change the remaining failure, so it is in
lowering/selection/encoding, not in the pass pipeline or the linear-scan
allocator.
## M8.180 (tentative) Scalar complex64/128 mul/div and rawptr slicing lower natively in SSA

**Outcome.** The two remaining declines from M8.177/M8.178 are closed: scalar
complex64/128 multiply and divide, and the `slice of unsupported type` in
`_copy_buffer` (in the current Odin tree it lives in `core:io`; the M8.178
census saw it under `core:bytes`). The full SSA OLS server build now reports
zero non-structural declines (below).

### (a) rawptr slicing (`_copy_buffer`)

**Root cause.** `_copy_buffer` builds its staging buffer with
`buf = intrinsics.alloca(size, 2*align_of(rawptr))[:size]`. odinc's sema types
`intrinsics.alloca` as `rawptr` (the oracle's is `[^]u8`), so the checked slice
expression's base is a rawptr. `lower_slice_expr` accepted string, slice,
dynamic array, array, pointer-to-array and multi-pointer bases only, so the
whole procedure fell back with `slice of unsupported type`. The direct emitter
already has a Rawptr arm: an unknown length (the high-bound check uses the
maximum int) and a stride from the result slice's element type.

**Fix** (`src/ir/lower.odin`, `lower_slice_expr`): a Rawptr base is accepted and
lowered exactly like the direct emitter's arm (data = the pointer value,
length = `0x7fff...`, element = `elem_of(result type)`). Regression:
INTERP case `rawptr_slice` (`probe(p: rawptr, n) -> []byte { s: []byte = p[:n] }`,
bounds, element access and slicing the result).

**Evidence.** An `io.copy` repro (bytes reader into a bytes buffer): before
`ssa lower failed: __pkg1$_copy_buffer (slice of unsupported type)`, after
`ssa emit: __pkg1$_copy_buffer @1814` and the program still exits 5
(5 bytes copied, no error) under both backends. The full OLS server build
(`/home/yuzer/code/ols`, `-no-bounds-check -o:speed -backend:ssa`, flocked)
exits 0 and now reports 3176 SSA-emitted procedures with 339 fallbacks, every
one of them a structural `unsupported procedure kind` runtime leaf
(`default_context`, `map_lookup_dynamic`, `new_aligned$N`, foreign/asm
wrappers); the M8.178 census still listed one `slice of unsupported type` for
`_copy_buffer`. The binary prints `ols version dev`.

### (b) Scalar complex64/128 multiply and divide

**Root cause.** `lower_binary` handled only Add/Sub for complex64/128. A
complex128 multiply fell into `sel_pair_mul`, which declines
`complex multiply`; a complex128 divide fell into the integer pair division
(`arithmetic on a 2-word value (UDiv: complex128, complex128)`); a complex64
multiply/divide reached the generic integer ops on the packed word and
panicked the encoder (`ssa_encode.odin: ssa: invalid GP operand`) instead of
declining. The direct emitter computed both naively, which diverges from the
oracle: its division `((ar*br + ai*bi)/d, (ai*br - ar*bi)/d)` overflows to NaN
whenever the component squares overflow (e.g. `(1e308+1e308i)/(1e308-1e308i)`
was `NaN+NaNi` vs the oracle's `0+NaNi`) and rounds differently in the last
place even for ordinary values, and its imaginary product added the two
products in the opposite order (`(ar*bi) + (ai*br)` vs `(ai*br) + (ar*bi)`),
which decides the NaN payload when both are NaN.

**Fix** (`src/ir/lower.odin`, `src/backend/x64/module_emit.odin`):

- `lower_complex_binary` decomposes the packed complex64 word / complex128 pair
  into f32/f64 components (`complex_component`), computes and repacks
  (`complex_pack`). Multiply is the oracle's `lb_emit_arith` order -
  `real = a*c - b*d`, `imag = b*c + a*d` - and divide is
  `lower_complex_div_scaled`, the runtime's Smith formula
  (`quo_complex64`/`quo_complex128`) with both arms evaluated and selected on
  `abs(br) >= abs(bi)` (unordered selects the second arm, like the ordered
  `>=`). `lower_complex32_div_scaled` is generalized to an element type
  (`lower_complex_div_scaled`, complex32 passes f32) instead of being
  duplicated.
- The direct emitter's complex multiply now adds `z + w` with `z = ai*br` as
  the destination (same payload selection), and its naive division is replaced
  by `emit_complex_div_scaled`, the same scaled arms in the runtime's source
  order (branching there; both arms are pure values in SSA).

**Exactness.** A corpus program takes raw bit patterns through
`#force_no_inline` probes and prints the raw result bits: 13 curated operand
pairs per size (zeros, signed zeros, infinities, distinct NaN payloads in every
part, huge and subnormal magnitudes, a zero-component denominator) plus 300
LCG-random pairs each - 1252 result lines. All three compilers (oracle,
direct, SSA) print byte-identical output; before the direct-emitter fix 18 of
the 52 curated lines differed from the oracle. The SSA build of the corpus has
zero fallbacks for the four probes (`mul64`, `div64`, `mul128`, `div128` all
`ssa emit`).

**Regression coverage** (`src/ir/lower_test.odin`): PAIR case
`complex64_128_arith_pair` (26 operand pairs - the curated corpus - asserting
the oracle's exact bit patterns for the product and the quotient, so a wrong
formula, operand order or arm shows up as a distinct exit code) and INTERP
case `complex64_128_arith` (the same formulas through the interpreter,
including the huge and subnormal divisions the naive formula NaN'd).

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`-define:ODIN_TEST_THREADS=2`, `ODINC_BIN` set): `odin test src/ir` 53/53 and
`odin test src/backend/x64` 115/115.

**Remaining declines.** Scalar complex64 negation still panics the encoder
(`-z` on a packed complex64 word reaches the integer Neg path; the direct
emitter and the oracle negate both components), and complex64 `==`/`!=` still
declines `comparison of complex64 values` while the direct emitter compares
components. Both are outside the mul/div shapes of this milestone.
## M8.181 (tentative) f16 -> complex/quaternion conversions; the direct complex path fixed

**Census first** (M8.137/M8.175 method: `ODINC_NO_CACHE=1 ODINC_DEBUG_SSA=1`,
`ssa emit` / `ssa fallback` lines joined to their `ssa lower failed` /
`ssa select failed` reasons, this worktree at `05bf046`):

| census | SSA-emitted / fallbacks | non-procedure-kind reasons |
| --- | --- | --- |
| `tests/src/bst.odin` | 318 / 155 | none (every fallback is a `(plan)` demotion rooted in `unsupported procedure kind` runtime leaves) |
| json synthetic (fmt/strings/strconv/encoding-json/hash/math-big/..., u128/i128/f16/complex/quaternion struct fields unmarshalled, parsed and marshalled) | 799 / 158 | none |

So the M8.137 census's 16 `UIToFP/FPToSI/FPToUI` 2-word sites
(`parse_float`, `unmarshal_scalar`, `assign_int`, `integer_fits`) are already
gone: 150 instances of those four procedure families SSA-emit since M8.147,
and no i128/u128 <-> f32/f64 shape declines any more. i128/u128 -> complex is
**unreachable**: the checker rejects `complex128(i128_val)`,
`quaternion128(i128_val)` and the implicit assignment forms, also in generic
instantiations ("Cannot cast ... from 'i128'"), so the `is_complex` branch's
2-word guard is defensive only.

What did remain were the f16 and aggregate-float conversion edges, found with
focused probes:

- f16 -> complex64/complex128 (`unsupported f16 conversion`), while
  f16 -> complex32 already lowered (its component is a half: a bitcast);
- f16/f32/f64 -> quaternion64/128/256 (`unsupported f16 conversion`,
  `unsupported float conversion`);
- complex64/complex128 -> quaternion64/128/256 (`unsupported conversion`).

**SSA fix** (`src/ir/lower_2wordconv.odin`, wired into `lower_conversion`):
`conv2w_f16_to_complex` widens the half through f32 (`lower_f16_conversion`)
to the complex component and packs it with +0; `conv2w_scalar_to_quaternion`
and `conv2w_complex_to_quaternion` fill a zeroed `[i, j, k, real]` object with
the converted source at the real slot (and the imaginary part at slot i for a
complex source). All components reuse `convert_component`, so the f16 edges go
through the same F16_To_F32_Bits/F32_To_F16_Bits helpers as the rest of the
backend.

**Direct fix** (`src/backend/x64/module_emit.odin`, `emit_conversion`). The
numeric -> complex path handed an f16's raw bits to `cvtsi2ss`/`cvtsi2sd`:
`complex128(f16(1.5))` was `15872+0i` (the bit pattern read as an integer) and
`complex64(f16(1.5))` was `f32(15872)`, for every non-zero half. A half now
widens through f32 like every other f16 -> f32 conversion. Its quaternion path
already converted halves correctly.

**Bit-exactness** (three-way compiled differential oracle/direct/SSA, bit
patterns printed by `transmute`). Two corpora:

- f16 sources: 16 half patterns (0, -0, min/max subnormal, min normal, 0.333,
  1, 1.5, -1, max finite, +/-inf, qNaN, qNaN with payload, sNaN, all-ones NaN)
  through complex32/64/128 and quaternion64/128/256, plus f32/f64 ->
  quaternion128/256: 22 lines. Before, SSA fell back on all of them and direct
  differed from the oracle on all 32 complex64/128 component words. After, the
  oracle and SSA agree on all 22 lines; direct agrees with them except
  quaternion64/quaternion128 from the signaling NaN 0x7c01, where direct keeps
  the signaling bit while the oracle (and SSA) quiet it - a pre-existing
  direct quaternion quirk, untouched.
- complex sources: complex128 and complex64 through quaternion64/128/256
  (finite, signed zero, huge/tiny, NaN/inf components), 6 lines: oracle ==
  direct == SSA on every line.
- The json synthetic program itself prints identically under oracle, direct
  and SSA.

**Regression coverage** (`src/ir/lower_test.odin`): INTERP case
`f16_complex_quaternion_conversions` (exact bit patterns for the f16 edges,
including subnormals, infinities, NaN payloads, -0, and complex -> quaternion)
and the PAIR case of the same name (a loop over the pattern table comparing the
packed bit patterns against the scalar f16 -> f32/f64 conversion, plus f32/f64
-> quaternion, f16 quaternion slots and complex -> quaternion).

**E2E harness race.** The full-suite run exposed a pre-existing race:
`build_and_run` and `build_and_run_ssa` cases of the same name run
concurrently (`E2E_JOBS`) and shared `$TMP/$name` as source, binary and error
path, so the SSA build could fail with `ETXTBSY` while the direct binary was
executing (`make_map_capacity_non_nil` hit it). The SSA helper now uses
`$TMP/${name}_ssa`.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set): `odin test src/ir` 53/53, `odin test src/backend/x64`
115/115, and `tests/run.sh` with every package and e2e case green except the
paused LLVM backend's `llvm.test_emit_llvm_scalar_corpus`, which fails
identically at the clean base checkout (dde11a1) when the unit packages run
concurrently and passes standalone - a pre-existing concurrency flake,
unrelated to this change.

## M8.179 OLS SSA suite completes: multi-return result conversion in the return path

**Root cause (the OLS bounds failure).** The full OLS test binary under
`-backend:ssa` hung: every test-runner thread died in `fmt_union` with
`odinc: index out of bounds`, and odinc's bounds helper ends the *thread*
(`SYS_exit`), not the process, so the runner waited forever. The failing
check was `info.variants[tag-1]` on an `os.Error` union with four variants
while `tag` was `0x7fff`. OLS reaches it through
`os.get_executable_directory` logged by `get_executable_path`:
`_get_executable_path` returns `(string, Allocator_Error)` (a 1-byte enum
error), and `get_executable_directory` declares `(string, os.Error)` (an
8-byte union whose tag sits at offset 4) and returns the call directly.

`lower_multi_return`'s multi-call branch iterated the DESTINATION returns and
read each slot of the callee's result buffer with the destination type and
offset (`load(src, r.type)`, or a blit of `size_of(r.type)` for memory-class
results). The buffer is laid out by the CALLEE's result types, so the 1-byte
enum slot was read as an 8-byte union: the union tag came from whatever
followed the enum in the buffer (here a pointer's high half), the union
compared non-nil, and `fmt_union` indexed `variants[tag-1]` out of bounds.

**Fix** (`src/ir/lower.odin`, `lower_multi_return`): resolve the call's result
types with the existing `multi_call_result_types`, walk the SOURCE slots with
a source cursor, and convert each slot into its destination slot with
`lower_store_multi_slot` - the helper the allocation, atomic and overflow
branches already use (it boxes into a union, blits aggregates, and retypes
representation-compatible scalars). A result-count guard keeps a call with
fewer results than the declared returns a precise decline instead of reading
past the buffer.

**Minimal repro.**
```odin
package main

import "core:fmt"
import "core:os"

main :: proc() {
	dir, err := os.get_executable_directory(context.temp_allocator)
	fmt.println("dir:", dir, "err:", err, "isnil:", err == nil)
}
```
Pre-fix the SSA build printed a garbage `err` union and then died in
`fmt_union`; the direct build prints `dir: /tmp/opencode err: nil isnil: true`.
Post-fix SSA matches direct. The regression is PAIR case
`multi_return_slot_conversion` in `src/ir/lower_test.odin` (an enum error
returned as a union; the case returns 2 when the union comes out nil and 42
otherwise).

**OLS after the fix.** The full SSA OLS test binary no longer hangs and runs
all 1113 tests to completion. What remains are per-test memory reports
(below), not wrong completion results.

**The 25-byte leak (open).** With `ODIN_TEST_FAIL_ON_BAD_MEMORY`, many tests
report `1 leak and 0 bad frees`: one 25-byte allocation. A single-test binary
(`ODIN_TEST_NAMES=tests.ast_assign_to_global_function`) reproduces it - SSA
reports `< 25B/ 42.12MiB> ... (12139/12140)` with one leak, direct reports
`(11161/11161)` clean. Bisecting `ODINC_DEBUG_SSA_SKIP` over the program's
7410 procedures converges on `__pkg48$get_completion_list`: skipping it makes
the leak disappear, skipping any other final candidate keeps it (the same
procedure the M8.178 bisection found). `-ssa-passes:off` and
`-ssa-regalloc:spill` do not change it. Classification so far: one tracked
sub-allocation inside OLS's arenas never returns to the tracking allocator;
valgrind only sees the arena chunks (as `possibly lost`), so it cannot say
whether the 25 bytes are still live. It is a bookkeeping leak in
`get_completion_list`'s SSA code, not a crash and not a wrong result; more
bisection inside that procedure is needed to find the missed free.
## M8.184 (tentative) complex64 negation (encoder panic), complex64 equality, matrix negation over complex lanes

**Shapes before -> after** (this worktree, `ODINC_DEBUG_SSA=1`):

| shape | before | after |
| --- | --- | --- |
| `-z` complex64 scalar | **PANIC**: `ssa: invalid GP operand` (encoder) | SSA-emitted (packed sign flip) |
| `-z` complex128 scalar | SSA-emitted (pair `FNeg` per word) | unchanged |
| `z == w`, `z != w` complex64 | `ssa lower failed: main (comparison of complex64 values)` | SSA-emitted (component IEEE compare) |
| complex64 field in a struct/array compared with `==` | same decline through the deep-equality walk | SSA-emitted |
| `-M` matrix[.,.]complex64 | `negation of matrix with unsupported element type complex64` | SSA-emitted (`0 - a` per component) |
| `-M` matrix[.,.]complex128 | `negation of matrix with unsupported element type complex128` | SSA-emitted |
| `-M` matrix complex64/128, direct emitter | wrong (complex64 sign-flips every lane; complex128 flips only the low f32 half of each f64) | oracle-matching |

**Root causes.**

1. *The panic.* `lower_unary`'s `.Neg` had no complex64 arm, so a complex64
   (value class `.Float`: one packed XMM word) fell through to the integer
   `Neg` IR op. The MIR `.Neg` encoder is GP-only (`enc_load_gp` / `neg_r64`);
   given an XMM-class operand it hit the `panic("ssa: invalid GP operand")`
   arm. A hard bug: the encoder must never be handed an unencodable shape.
2. *complex64 equality* had no lowering at all: the `Complex64` comparison
   case in `lower_binary` declined, and the deep-equality walkers declined a
   complex64 field before loading it.
3. *Matrix negation*: `lower_matrix_neg`'s element gate had no 8-byte complex
   arm. The direct emitter's aggregate negation loop is typed on
   `elem_kind == .F64`, so complex lanes fell into the raw 4-byte f32 chunk
   loop - a sign flip per packed half for complex64 (diverging from the
   reference on signed zeros and signaling NaNs) and plain corruption for
   complex128 (the low mantissa half of every f64 flipped).

**Reference semantics probed first** (oracle, bit patterns printed by
`transmute`):

- Scalar `-z` is a **sign flip** of both components: `-(+0,+0)` is `(-0,-0)`,
  the sNaN `(0x7fa00001, 0x7fa00002)` negates to `(0xffa00001, 0xffa00002)`
  (payload kept, sign toggled). The direct emitter already matched.
- A **matrix lane** negates as `0 - a` per component, for every float lane
  type: a `+0` lane becomes `+0`, `-0` becomes `+0`, and a sNaN lane quiets to
  `0x7fe0...` (payload and sign of the NaN kept). Arrays are not part of this
  path - the checker expands `-array` into scalar element negations (the SSA
  dump shows no aggregate decline for them and the result is a sign flip) -
  so scalar, array and matrix negation genuinely differ in the reference.
- Equality compares components as IEEE floats: NaN never equals (even with
  equal payloads), `+0` equals `-0`, and either component mismatching makes
  the values unequal. Probe corpus: `nan==nan` false, `+0==-0` true,
  equal/differing components, NaN in one component only.

**Fix.**

- `src/ir/lower.odin`, `lower_unary` `.Neg`: a 8-byte complex64 (complex32 is
  handled above) lowers to a packed sign flip - `bitcast u64`, `xor
  0x8000_0000_8000_0000`, `bitcast` back - matching the oracle and the direct
  emitter, and keeping signed zeros and NaN payloads. complex128 already went
  through the pair `FNeg` path (a sign flip per f64 word).
- `lower_complex_eq_value`: component-wise `FCmp Eq` on both halves and an
  `And`; complex32's f16 halves keep the precise M8.164 decline. Wired into
  `lower_binary`'s `Complex64` comparison case, `lower_eq_value_check` (fields
  of aggregates) and `lower_eq_scalar_check`; `lower_eq_addr_check_inner` no
  longer declines complex64 before loading, so the generic load-and-compare
  path handles it.
- `lower_matrix_neg`: 8-byte complex lanes negate through `lower_complex_neg`
  (`0 - a` per component, the zero as the subtraction's first operand, exactly
  like the M8.173 complex32 arm).
- Direct emitter (`module_emit.odin`): a Matrix-only complex64/128 arm in the
  aggregate negation loop does `0 - a` per f32/f64 component; the complex32
  arm above is unchanged, and array negation does not reach this code.
- Defensive selector guard (`ssa_select.odin`, `sel_un`): the GP-only unary
  ops (`.Neg`, `.Not`, `.Clz`, `.Ctz`, `.Popcnt`, `.Bswap`) decline a
  Float-class operand with `integer unary operation on a float value (...)`
  instead of reaching the encoder. Correct-or-decline, never panic.

**Bit-exactness** (three-way oracle/direct/SSA differential on the compiled
binaries, plus the PAIR case under `-ssa-regalloc:linear|spill` x passes
on/off): scalar negation of both widths over `+0`/`-0` combinations, `inf`,
sNaN and qNaN payloads with both signs, normals; matrix negation over
complex64/complex128 with signed zeros, sNaN lanes and a distinct element
type; equality over NaN/NaN, `+0`/`-0`, equal and differing components, a
real-only match with different NaN payloads in the imaginary part, for both
widths, plus struct and array deep equality. Before the change, direct
diverged on every matrix complex128 lane and on signed-zero/sNaN complex64
lanes, and SSA panicked or declined; after, oracle == direct == SSA on every
line.

**Regression coverage** (`src/ir/lower_test.odin`): INTERP case
`complex64_neg_eq` (scalar sign-flip patterns and the equality edges through
the interpreter); PAIR case `complex64_neg_eq_pair` (17 negation assertions -
scalar both widths, matrix both widths, distinct element type, and array
discriminators pinning that arrays keep sign-flipping while matrix lanes use
`0 - a` - and 11 equality assertions); `test_complex64_neg_eq_emitted` builds
with `ODINC_DEBUG_SSA=1` and asserts `neg64_probe`, `eq64_probe`,
`neg128_probe`, `eq128_probe`, `mat64_probe` and `mat128_probe` are really
SSA-emitted under both allocators, exit 42.

**Remaining declines.** complex32 equality keeps its precise decline
(unchanged). Follow-up (merged after this section): matrix negation of
*f16/f32/f64* lanes now also uses `0 - a` in both backends - the direct
emitter widen/subtracts/narrows for f16 and uses `subss`/`subsd` from zero
for f32/f64 (distinct matrices resolve their wrapped element type first),
and SSA lowers `FSub(0, v)` (f16 via the f16 binary path, previously a
fallback). Probe output is byte-identical to the oracle for
+0/-0/sNaN/qNaN/inf/subnormal lanes in direct and SSA; e2e bit-pattern
cases `f32_matrix_neg`, `f16_matrix_neg`, `f64_matrix_neg`,
`int_matrix_neg` (+ SSA twins) pin it.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 and
`odin test src/backend/x64` 115/115.

## M8.185 (tentative) OLS 25-byte leak: SSA string concat used the context allocator

**Symptom.** The OLS test binary under `-backend:ssa` with
`ODIN_TEST_FAIL_ON_BAD_MEMORY` reported `1 leak and 0 bad frees` for
essentially every test. A single-test build
(`ODIN_TEST_NAMES=tests.ast_assign_to_global_function`) reproduced it: SSA
`< 25B/ 42.12MiB> (12139/12140)`, direct `(11161/11161)` clean. M8.178/179
`ODINC_DEBUG_SSA_SKIP` bisection had converged on
`__pkg48$get_completion_list`.

**Locating the unpaired allocation.** Built the single-test binary with
`ODINC_DEBUG_SYM_MAP`, then under gdb (ASLR off, so the leaked address is
stable) watched the address the harness printed as leaked
(`0x7FFFF6E33367`). Its first access came from
`tracking_allocator_proc <- rollback_stack_allocator_proc <- rb_alloc_bytes`
with the return chain through `__pkg48$get_completion_list +0xe20`.
Correlating that code offset with `ODINC_DEBUG_SSA_DUMP_OFFSETS` put it on
the indirect allocator call of `lower_string_concat`; the MIR size operand
is `len(a)+len(b)+1` for the two `const_str`s `"get_completion_list"` and
`" self"`, i.e. the OLS line `spall.trace(#procedure + " self", ...)`. The
allocation is 25 bytes, unaligned, and never freed - OLS passes the
temporary straight to `spall.trace`, which does not take ownership.

**Root cause.** The backends disagreed on where concatenation buffers come
from. The direct emitter (`emit_string_concat`) allocates them with
`SYS_mmap` (anonymous, never unmapped; the OS reclaims them at exit), so the
tracking allocator never sees them. `lower_string_concat` in the SSA
lowering instead called the *context* allocator and returned the empty
string on failure. In a test harness whose context allocator is a tracking
allocator, every un-freed concatenation temporary is reported as a leak.
The reference compiler does not have the problem either: it only permits
concatenation of constant strings (it folds them at compile time), so the
OLS expression is a static string there.

**Fix** (`src/ir/lower.odin`, `lower_string_concat`): allocate with the same
anonymous `mmap` the direct emitter uses, through the existing `Syscall` IR
op (`mmap(NULL, len(a)+len(b)+1, PROT_READ|PROT_WRITE,
MAP_PRIVATE|MAP_ANONYMOUS, -1, 0)`), copy both operands, NUL-terminate and
yield the `{data, len}` pair. No context is needed any more, so concatenation
also lowers in contextless procedures.

**Evidence** (flock-serialized, `ODINC_NO_CACHE=1`):

- Single-test OLS repro, SSA after the fix:
  `<        0B/  42.12MiB> <  41.85MiB> (12139/12139) :: tests.ast_assign_to_global_function`,
  "The test was successful." Direct stays
  `(11161/11161)` clean.
- Full OLS SSA suite: 1113 tests in 13.8 s, 3 failed - the 2 known hover
  failures plus `completion_insert_replace_with_additional_edits`
  ("expected ok to be true"), which also fails with this fix reverted (a
  pre-existing SSA completion divergence, not an allocator issue; direct
  fails only the 2 hover tests). No memory failures remain.
- A failing context allocator no longer empties `s + t`: a probe with a
  `fail_alloc` context allocator still returns the full concatenation under
  SSA (it returned `""` before), matching direct.
- Regression in `src/ir/lower_test.odin`: PAIR case
  `string_concat_allocator` - a concatenation of two parameters under a
  failing context allocator must yield `"hello world"` (the SSA backend
  returned the empty string before the fix).
## M8.186 (tentative) forced-SSA e2e sweep round 5: twelve real failures fixed, two open

**Sweep.** `ODIN_ROOT=<official checkout> ODINC_BACKEND=ssa ODINC_NO_CACHE=1
./tests/e2e.sh` after `./build.sh`, same methodology as the M8.104 round-4
sweep (`ODINC_BACKEND=ssa` makes SSA the default for every build without an
explicit `-backend:` flag). Before this round: **1431 passed, 30 failed** of
1461 cases. After: **1443 passed, 18 failed**. The 18 remaining are the 16
direct-only incremental/interface/session cases and the 2 open test-mode
hangs below; every backend-semantics failure from the sweep is fixed.

**Triage (30 -> 18).** (a) direct-only by design, (b) load-flaky timing gate,
(c) real SSA bug.

| case | category | reason |
| --- | --- | --- |
| `abi_stack_layout` | (c) fixed | packed struct return is MEMORY: the SSA caller read a register result from a callee writing through the hidden pointer |
| `packed_struct_abi` | (c) fixed | same |
| `matrix_layout_conversion` | (c) fixed | `#row_major` <-> column-major conversion was a plain aggregate retag (transposed storage) |
| `type_info_dynamic_out_of_range` | (c) fixed | dynamic `type_info_of` indexed the type table by the raw id without the `type_table[0]` range fallback (segfault) |
| `type_table_zero_variant_nil` | (c) fixed | same |
| `static_union_string_pointer` | (c) fixed | SSA rodata literals were not interned: one literal had two addresses, so a `@(static)` union and a local union differed byte-wise |
| `simd_select_bool_mask` | (c) fixed | the packed select is a bitwise blend; a non-canonical mask lane (`b32` true = 1, `i32` 7) mixed both operands |
| `multi_assign_any_target` | (c) fixed | an `any` target boxes the source's address in a parallel assignment; the direct emitter boxes a copy there |
| `multi_assign_map_target` | (c) fixed | right-hand sides were snapshotted only after all were evaluated, so a later RHS mutating its source changed an earlier target |
| `global_map_slice_value_lifetime` | (c) fixed | the global-init procedure was SSA-emitted; literal backing arrays that escape its frame must be static (declined now) |
| `bounds_error_location_initialized` | (c) fixed | SSA traps used the crude shared helper instead of the runtime bounds error call, losing the location and range diagnostic |
| `bounds_location_initialized` | (c) fixed | same |
| `odinc_test_mode_expect_assert` | (c) OPEN | SSA-built test runner deadlocks in the stop-test-gate futex handoff (racy; direct finishes in 0.5 s) |
| `odinc_test_mode_simultaneous_traps` | (c) OPEN | same |
| `incremental_*` (3 cases) | (a) | interface pruning, package-emit cache and emission replay are gated on `backend == .Direct` (driver.odin) |
| `emit_replay_*` (5 cases) | (a) | same |
| `build_iface_*` (7 cases, 3 rounds + retry) | (a) | same |
| `session_resume_after_daemon_restart` | (a) | same |

No case was load-flaky in this round (`check_bst_under_150ms` passed).

**Fixes.**

1. *One SysV return classifier* (`src/types/abi.odin`; `module_emit.odin`
   delegates; `lower.odin` `proc_type_uses_sret`). IR lowering decided the
   hidden result pointer from `size > 16` alone, while the emitters use
   `return_uses_memory` (also MEMORY for aggregates with unaligned fields,
   and vectors up to 64 bytes stay in XMM registers). A 9-byte packed
   `{u8, f64}` return got a register-return call from the SSA caller and an
   sret callee. The predicate now lives once in `src/types` and all three
   consumers call it. Wide (`> 16` byte) vectors deliberately keep the hidden
   buffer in the IR: the SSA value model carries one 16-byte XMM word, so the
   multi-XMM return is not representable (a mixed caller/callee convention
   there remains a known limitation).
2. *Dynamic type-info range clamp* (`ssa_select.odin`). `ti_table[id]` now
   checks `id < len` and falls back to `type_table[0]` for an unknown id and
   for a nil entry, exactly the direct emitter's sequence.
3. *Interned rodata literals* (`ssa_encode.odin`). `Rodata_Addr` appended the
   bytes directly; it now interns through the module's shared
   `rodata_string` map like the direct emitter.
4. *SIMD select mask canonicalization* (`lower.odin`). The packed path now
   compares the mask against zero first (`lane != 0` -> all ones), so the
   bitwise blend matches the direct emitter's whole-lane selection for any
   mask value; half mask lanes stay on the lane loop (their compare is not a
   packed integer compare).
5. *Parallel-assignment snapshots* (`lower.odin`). Each right-hand side is
   copied to a temporary as it is evaluated (the direct emitter's result
   buffer), and an `any` target boxes a copy - a later RHS or store can no
   longer change an earlier target's source.
6. *Global initializer declined* (`lower.odin`). `__odinc_global_init` runs
   once at startup; the direct emitter allocates static storage for its
   aggregate literals (`is_global_init`), which the SSA frame cannot. It now
   falls back with `global initializer (...)`.
7. *Runtime bounds diagnostics* (`lower.odin` `bounds_fail`). A failed index
   bounds check now calls `bounds_check_error_with_context` (or the
   contextless variant, the with_context/contextless preference order of the
   direct emitter) with a zero location and the checked index/count when the
   procedure is part of the program, then terminates unreachable; without the
   runtime procedure it keeps the plain trap. The implicit context is the
   last call argument, like `lower_call`. Array, dynamic-array, 2-word and
   #soa index checks use it; matrix and slice-range checks keep their traps
   (different runtime entry points).
8. *Matrix layout conversion* (`lower.odin` `lower_conversion`). A matrix ->
   matrix conversion with the same element type and dimensions but a
   different majorness moves every element to its logical position in the
   destination layout instead of retagging the storage.

**Open.** The two test-mode cases build a test binary whose runner deadlocks:
three worker threads and the main thread sit in futex waits while the signal
thread is parked in `pause()`. The pre-existing hang is racy (an earlier
binary of the same test finished once), and the runner, its signal callbacks,
`sync` mutexes and `_should_stop_test`'s `@(deferred_out)` unlock are all
SSA-emitted, so the exact miscompiled procedure is not isolated. Both e2e
cases report `build or first run timed out`.

**Regression coverage** (`src/ir/lower_test.odin`, PAIR cases):
`sret_unaligned_return`, `simd_select_mask`, `multi_assign_rhs_snapshot`,
`type_info_dynamic_range`, `static_union_string_literal`,
`global_map_slice_value` and `matrix_layout_conversion`.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 and
`odin test src/backend/x64` 115/115.
## M8.190 (tentative) Unified frame pool: spill slots and Alloca objects packed together

**Summary.** The SSA frame layout placed the two kinds of storage it manages -
colored spill slots and Alloca objects - in two separate pools, one after the
other, so the smaller kind could never fill the other's gaps. `ra_layout_frame`
now also builds both kinds as one request list and packs it with a best-fit
free list, keeping the unified layout only when it is strictly smaller than the
separate layout, so no procedure's frame can grow. Alloca layout was split into
`ra_alloca_plan` / `ra_alloca_place` / `ra_alloca_commit` so the plan is
reusable by both layouts.

**Measurement.** `ODINC_DEBUG_FRAME=1` already printed one line per emitted
procedure; this milestone extended it to bind the layout's own debug lines to a
procedure (`frame-begin: <name>` before allocation), to print every Alloca item
of 128 bytes or more with its type name (so an aggregate temporary is
distinguishable from a genuine local), and to print the unified pool's area next
to the separate layout's (`pool=... base=...`). Corpus: `tests/src/bst.odin`,
the `src/ir` test binary, and the official `tests/core/math` suite, all built
with `-backend:ssa`, `ODINC_NO_CACHE=1` (a cached build replays procedures and
prints no frame lines).

**Where the bytes are** (before, SSA builds): the Alloca area dominates every
corpus - 25.0 KB of 54.8 KB total on bst, 636 KB of 969 KB on the `src/ir`
tests, 173 KB of 268 KB on `tests/core/math` - followed by spill slots (12.6 /
160 / 36 KB), the outgoing call area, and the fixed prologue parts
(callee-saved saves, the parallel-move scratch temp, 16-byte rounding). The
largest frames are large *long-lived* objects, not layout waste:

| frame | type of the largest alloca | what it is |
| --- | --- | --- |
| `asm_check_outputs_assigned` 34,288 B | `[4096]u64` | a genuine 32 KB local bit set, live for the whole procedure |
| `asm_report_unknown_mnemonic` 21,328 B | `[1241]string` | array-value iteration copy (`for m, idx in asm_amd64_mnemonics`) |
| `asm_is_known_mnemonic` 19,904 B | `[1241]string` | same iteration copy in a 27-vreg procedure |
| `hodgepodge_cold_sort$32` 16,560 B | - | genuine 16 KB test local in `tests/core/math` |

The `[1241]string` copies come from sema's range desugar binding an array
collection by value (`__iter_ := collection`); the reference backend takes the
address of an addressable array for iteration instead. That is a frontend fix
(shared by both backends, observable only when the loop body mutates the
iterated array), not a frame-layout one, and is left open here.

**Change.** Requests are `(span, size, align, share)`: a colored spill slot uses
its slot span (already doubled positions, already widened to whole blocks), an
Alloca item uses its class span doubled. `ra_frame_pack` processes requests by
span start (larger first on ties), expires regions at `end <= start`, and
allocates from the smallest free block that fits with the request's alignment,
splitting the block; a request that finds no block extends the area and keeps
the alignment gap as a free block. Unshareable requests (escaped address
classes) may take already-free bytes but their own region is never returned,
matching the coloring's rule that an escaped address may outlive every local
use. Mixed alignments and mixed sizes coexist in one pool, so an 8-byte spill
can take half of a freed 16-byte XMM slot or the tail of a freed 64-byte object.
Under `ODINC_DEBUG_SSA_VERIFY` the chosen packing is checked pairwise
(`ra_frame_pack_verify`): overlapping spans never overlap in memory, and a
region is only reused by a later request when its earlier occupant was
shareable and already ended.

**Evidence** (frame bytes per corpus, SSA builds; "wins/ties/losses" compares
each procedure's final frame with the same procedure's frame at the base
commit):

| corpus | procs | before | after | delta | wins/ties/losses | procs >= 4 KB |
| --- | --- | --- | --- | --- | --- | --- |
| `tests/src/bst.odin` | 318 | 56,160 B | 54,720 B | -1,440 (-2.56%) | 46/272/0 | 0 -> 0 |
| `src/ir` tests | 2,276 | 992,592 B | 930,896 B | -61,696 (-6.22%) | 658/1,618/0 | 30 -> 27 |
| `tests/core/math` | 980 | 273,936 B | 266,368 B | -7,568 (-2.76%) | 107/873/0 | 6 -> 6 |

On bst the unified pool's summed area is 37,199 B against 38,419 B for the
separate layout (56 of 318 procedures choose it; the 25 procedures where it is
larger keep the separate layout and are included in the "ties"). The largest
single win is `tracking_allocator_proc` 896 -> 624 B. Medians are unchanged
(88 B bst, 176 B `src/ir`, 96 B math) and the largest frames barely move
(bst 1,856 -> 1,840 B, `src/ir` 34,384 -> 34,288 B; math's 16,560 B is one
long-lived test local) because the biggest frames are dominated by objects
that are live for the whole procedure, which no layout can share.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/backend/x64` 120/120
(5 new packer tests: cross-kind sharing, overlap exclusion, unshareable
non-reuse, alignment, and a 2,000-request randomized invariant), `odin test
src/ir` 54/54, and the full `tests/e2e.sh` 1,465 cases, 0 failures. A
`-backend:ssa` build of bst with `ODINC_DEBUG_SSA_VERIFY=1` verifies every
procedure and runs.

**Remaining big frames.** They are long-lived large locals and frontend
temporaries, not layout waste: the 32 KB bit set above, the 19.8 KB array
iteration copies (a sema fix, see above), and 16 KB test locals. The same
`src/ir` test build has a pre-existing SSA compile crash at the end
(`ra_build_liveness`, invalid slice indices) that predates and is unrelated to
this layout work.
## M8.191 (tentative) Assertion failures report through context.assertion_failure_proc

**Summary.** The SSA lowering of a failed `assert` always terminated the block
with its own diagnostic write and `exit(1)` (the `.Trap` op). The direct
emitter instead calls the runtime's `assert` procedure, which reports through
`context.assertion_failure_proc`. A program that installs its own failure
procedure never saw the call under the SSA backend - and the test runner does
install one (`test_assertion_failure_proc`, which records the assertion and
calls `runtime.trap()` so the worker's signal handler can hand the failure to
the runner). With the worker thread exiting instead of trapping, the runner
kept waiting for its task forever: this was the deadlock behind the two open
test-mode e2e cases `odinc_test_mode_expect_assert` and
`odinc_test_mode_simultaneous_traps` from M8.186.

**Wait graph** (the `expect_assert` test binary, 16-thread default runner,
hung 5/5 runs before the fix; `simultaneous_traps` also 5/5):

- three pool workers had left the process through the raw per-thread `exit`
  syscall (status 1) right after writing their assertion diagnostics
  (`odinc: assertion failed`, the user message, and the rollback-stack
  allocator's "Size must be positive or zero."); their pool slots still
  carried tasks 0, 1 and 2 (`num_in_processing=3`, `num_outstanding=3`,
  `num_done=0`), so the runner's `for !pool_is_empty(&pool)` main loop spun
  forever on its 1 us sleep;
- two pool threads (replacements) idled in `sema_wait` on the pool's
  `sem_available` futex;
- one abandoned thread was parked in `pause()`, but its stop *had* been
  consumed and `stop_test_gate` was unlocked (`index=3`, `signal=SIGILL`,
  `passed=1`, `alert=0`, gate state 0) - the stop-test-gate handoff was not
  the failure, although it looked like it from the outside.

**Root cause.** `lower_expr`'s `.Assert` case lowered to `lower_abort`
unconditionally. The direct emitter's `emit_assert_fail` stages a false
condition, the message and the caller location and calls the runtime proc
`assert` (or `assert_contextless`), whose body dispatches to
`context.assertion_failure_proc` and falls back to
`default_assertion_failure_proc`. The SSA backend cannot emit the runtime proc
itself (it is a builtin, direct-emitted), but it can call it like any other
procedure - the same pattern `bounds_fail` already uses for
`bounds_check_error_with_context`.

**Fix** (`src/ir/lower.odin`, new `lower_assert_fail`). It mirrors the direct
emitter: look up `assert` when the procedure has a context local, else
`assert_contextless`; push a false condition, the message (the literal bytes,
the generic "assertion failed" for no message, or the lowered expression) and
the location (`lower_caller_location`, or a zeroed temp of the parameter type
when the checked expression has none); append the implicit context last when
the callee takes one; call and mark the block unreachable. Every failure mode
(runtime proc missing, context unavailable, inner lowering failure) falls back
to the previous abort trap, so no program loses the old behavior. The checked
shapes were also verified by hand against the direct emitter, all identical
(output and exit code): `assert(false)`, a literal message, a runtime string
message, and an assert inside a `contextless` procedure.

**Regression coverage.** New PAIR case `assert_failure_proc` in
`src/ir/lower_test.odin`: a `#force_no_inline` procedure asserts false with a
message while `context.assertion_failure_proc` is a custom procedure that exits
with code 7. The direct reference exits 7; before the fix the SSA build exited
1 from its abort path, so the pair mismatch is the regression signal. The two
test-mode e2e cases stay the end-to-end check.

**Suites under flock** (`ODIN_ROOT=/home/$USER/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 and
`odin test src/backend/x64` 121/121. Full forced-SSA e2e sweep
(`ODINC_BACKEND=ssa`, `E2E_JOBS=3`): 1,447 ok, both test-mode cases pass
(`odinc_test_mode_expect_assert` 5/5 and `odinc_test_mode_simultaneous_traps`
10/10 clean runs); the remaining failures are the known direct-only
incremental/interface/session cases (backend-gated in the driver) and the
load-flaky `check_bst_under_150ms` timing gate (162 ms under the sweep's load).
The two target binaries were also re-run by hand: 5/5 and 10/10 clean after the
fix against 5/5 hangs each before.

## M8.202 (tentative) The whole-module SSA build no longer runs out of memory

**Summary.** Building the `src/ir` test binary with `-backend:ssa` crashed with
`Invalid slice indices: 0:815 is out of range 0..<0` in `ra_build_liveness`
(or a bounds check at a different site, such as `ssa_select` or
`ra_allocate_linear`, depending on where the allocation failed). It is not a
liveness shape bug: it is memory exhaustion. `compile_and_link` swaps
`context.allocator` for a `src/arena` Arena for the whole build, and that arena
is a one-shot bump allocator whose `Free` is a no-op - every byte the build ever
requests stays resident until exit. For this program the SSA path requests more
than 8 GB. When a block `mmap` fails, `make` returns an empty slice (the
allocator error of `#optional_allocator_error` is not checked) and the first
index or slice on it traps at an arbitrary later site; `ra_build_liveness`'s
`use_sets[b*lv.words:][:lv.words]` is just the first place the documented run
hit it.

**Repro.** `ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1 ./bin/odinc build src/ir
-build-mode:test -backend:ssa` under `ulimit -v 8000000` crashes within a
minute; under `ulimit -v 12582912` it still crashes (8.9 GB RSS), so no small
tweak to the cap can hide it. The direct backend builds the same program in
2 s at a 1.06 GB peak.

**Profile.** With the arena's allocation counter instrumented per phase, after
the frontend (0.9 GB) the planning pass alone allocated 1.9 GB for the 5,453
procedures of the module (it lowers every procedure to IR and selects each to
MIR to build the call graph), and emission then added ~1.6 MB per procedure on
average - dominated by the linear allocator's working set (liveness bit sets,
intervals, segment chains and the rewritten instruction list), by the IR kept
alive for procedures that are never emitted, and by the biggest procedures
(`const_eval_expr` alone lowers to 0.8 GB of IR).

**Fix** (SSA path only; the direct backend is unchanged):
- `src/arena/arena.odin`: a `Scoped` child arena over a parent allocator.
  Allocations come from its own mmap blocks and `scoped_destroy` returns them
  all at once; frees and resizes of memory it does not own are forwarded to the
  parent unchanged, so pre-existing parent allocations keep their lifetime.
  The arena also keeps a byte counter (`total_allocated` / `total_reclaimed`).
- `ra_allocate_linear` runs under a scope (`emit_procedure_ssa`): the allocator's
  whole working set is reclaimed per procedure instead of living until exit.
  Its escaping result - the rewritten `M_Function.insts` and every `M_Alloc`
  slice - is copied into the parent first (`ra_scope_promote`); all of it is
  plain data, so the copy is sound.
- `ssa_plan` releases the IR of procedures the SSA backend will never emit
  (declined, or unreachable): the direct emitter never reads IR, and nothing
  reads a released procedure again (`lower_module_proc_release`).
- A memory budget bounds what is left: `ODINC_SSA_MEM_BUDGET_MB` overrides it,
  and by default, when the process runs under an address-space limit
  (`ulimit -v`, a container limit), half of that limit is the budget. Past it
  the planner stops planning and every remaining procedure is emitted by the
  direct emitter - a mixed module is supported by design - so the compiler
  degrades in code quality instead of dying. Without a limit there is no
  budget.

**Evidence.** The repro command now completes under `ulimit -v 8000000` in
23 s at a 4.0 GB peak RSS. It is codegen-neutral below the budget: the SSA test
binaries of `src/parser2`, `src/lexer2`, `src/object/elf` and `src/linker` are
byte-identical to the base compiler's.

**Suites under flock** (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/backend/x64` 130/130
(including the new `test_linear_alloc_scope_promotes_and_reclaims`, which pins
that the allocator's result is promoted out of the scope and that the scope's
memory is accounted as reclaimed) and `odin test src/ir` 54/54.

**Known remaining.** The SSA-built `src/ir` test binary has a pre-existing
runtime segfault (in a test that drives `__pkg52$const_eval_expr`) that is a
separate SSA codegen bug, not this memory crash: it reproduces with the new
memory changes disabled, and test binaries of `src/ir` built with
`-backend:ssa` are flaky even when the budget sends everything to the direct
emitter (the base compiler shows the same 3-of-5 failures). The direct test
binary passes 54/54 deterministically; fixing SSA codegen is out of scope here.

## M8.206 (tentative) Forced-SSA e2e sweep round 6: no semantic failures, 22 direct-only cache cases

**Sweep.** `ODIN_ROOT=$HOME/code/Odin ODINC_BACKEND=ssa ODINC_NO_CACHE=1
ODIN_TEST_THREADS=2 ./tests/e2e.sh` after `./build.sh`, under `flock`,
`ulimit -v 8000000` and a 2 h timeout, run twice. Both runs: **1449 passed,
22 failed** (identical failure sets) of 1471 result lines. Round 5 (M8.186) was
1443/18 of 1461. The two test-mode runner deadlocks open then now pass under
forced SSA - `odinc_test_mode_expect_assert` 5/5 clean runs and
`odinc_test_mode_simultaneous_traps` 10/10 - from M8.191's runtime-assert
lowering. The bst timing gate passed in both runs (126 ms, 120 ms), so there
was no load-flaky case either.

**Triage: 22 failures, all (a) direct-only by design.** Every one is in the
four cache sections of the suite and asserts that a Direct-only driver feature
engaged; interface pruning, package emission, emission replay, session
persistence and the daemon's link cache are all gated on `backend == .Direct`
(`src/driver/driver.odin`). The SSA builds inside these cases still compile and
run correctly - each failure is a "feature not reported" assertion, never a
wrong result. A direct-backend run of the same suite in the same tree has
**0 failures**, and the one result line the SSA run lacks is
`session_corrupt_entry_recovers`, which is nested under a seed build that never
writes a session entry under SSA (skipped, not failed).

| group | cases | category | why |
| --- | --- | --- | --- |
| incremental cache | `incremental_main_edit_reuses_semantic_state`, `incremental_dependency_body_edit`, `incremental_emit_replay_matches_full_build`, `incremental_const_edit_matches_full_build` | (a) | each asserts the daemon path (`timings: incremental`, dependency re-parse, replay), gated |
| link cache | `incremental_link_cache_patches` | (a) | the link cache is only reachable through the incremental daemon |
| emission replay | `emit_replay_reuses_unchanged_procs`, `emit_replay_dep_edit_replays_changed_procs`, `emit_replay_partial_with_helpers`, `emit_replay_folded_fixup_spans`, `emit_replay_daemon_refreshes_entry`, `emit_replay_comment_edit_replays_all`, `emit_replay_on_by_default` | (a) | each greps for `timings: emit replay (`, gated |
| interface pruning | `build_iface_prunes_and_matches` (3 rounds), `build_iface_retries_on_replay_miss` (3 rounds), `build_iface_incomplete_decl_retries` | (a) | pruning and its replay retry are gated |
| package emit | `pkg_emit_rodata_string_reference_replays` | (a) | the package emission store is gated |
| session persistence | `session_resume_after_daemon_restart`, `session_structural_edit_prunes` | (a) | the seed builds require a saved session entry, gated |

The count moved from round 5's 16 to 22 because the cache sections have grown
with the cache work since M8.186 (suite 1461 -> 1471 cases): link cache,
package-emit rodata replay, session structural-edit pruning and the replay
daemon-refresh/comment-edit/on-by-default cases are all newer than round 5.
No category (b) or (c) case appeared, so no fix or new INTERP/PAIR regression
case was needed in this round.

**Suites under flock** (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 (1 m 35 s) and
`odin test src/backend/x64` 133/133.

## M8.212 (tentative) The full OLS test suite is green under SSA: 1115/1115

**Outcome.** The whole OLS test suite passes under `-backend:ssa`: **1115/1115,
8 consecutive runs** (the runner picks a new random seed each run; the fixed
seeds were 73263664631828, 73419386639018, 73473302076050, ...), and a
direct-backend run of the same tree is also 1115/1115, so SSA matches direct
test-for-test. The suite binary is genuinely SSA-lowered, not silently sent to
the direct emitter: the `-show-timings` census of the test build is **4551
proc(s) emitted, 357 fell back to direct** (587522 vregs, 31360 spilled, 452969
in registers, 30675 2-word values).

**Command** (run on an exact copy of the read-only checkout,
`/var/tmp/ols_ssa`, with a private cache; OLS itself was not touched):

```
cd /var/tmp/ols_ssa/tests
ODIN_ROOT=/home/yuzer/code/Odin OLS_BUILTIN_FOLDER=/var/tmp/ols_ssa/builtin \
ODINC_CACHE_DIR=/var/tmp/ols_ssa_cache ODINC_NO_CACHE=1 \
odinc test ../tests -collection:src=../src \
  -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -backend:ssa
```

under `ulimit -v 8000000` and a 30 min timeout (the run needs ~10 s to build and
~7 s to execute once the compiler is built).

**Triage: no failures.** The three failures known from earlier rounds are all
gone at this commit:
- `ast_hover_proc_type_assert_directive` and
  `ast_hover_proc_no_type_assert_directive`: fixed upstream - the Odin checkout
  (dev-2026-12:fbea30ba6) has the parser fix and OLS is updated;
- `completion_insert_replace_with_additional_edits` ("expected ok to be true"),
  the one pre-existing SSA completion divergence: no longer reproduces, likely
  closed by the recent SSA fixes (multi-return slots, assertion failure proc,
  memory scoping, encoding).

All three were also re-run alone with `-define:ODIN_TEST_NAMES=...` under SSA:
3/3 pass. There is no real miscompile, crash or memory failure to minimize, so
no INTERP/PAIR regression case was added in this round (there is no failing
shape to pin).

**Suites under flock** (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1`,
`ODINC_BIN` set, `ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 (1 m 30 s) and
`odin test src/backend/x64` 133/133.

## M8.214 (tentative) Range loops iterate fixed arrays in place; aggregate literals initialize in place

**Summary.** Two fixes, one in sema and one in SSA lowering, both aimed at the
large long-lived frame objects M8.190 left open:

1. A range loop over a fixed array bound the whole array to a local
   (`__iter_ := collection`) even when the collection was a place: a loop
   over a large array paid a full array copy on the stack (a `[1241]string`
   global cost 19.8 KB per loop), and body writes to the array were invisible
   to later iterations. The reference iterates an addressable array in place.
2. An aggregate literal used to initialize a local was always materialized in
   a temporary object and then blitted into the local, so a procedure with
   `r := Big_Struct{...}` held two copies of the struct on the stack. The
   literal now initializes the destination in place (recursively for nested
   aggregate literals).

**Oracle check for the range fix** (official odin, dev-2026-12:fbea30ba6),
observed through a mutation in the loop body: a local array, a global, a
struct field through a pointer, a deref and a parameter are iterated in place
(a write in iteration 0 is visible in iteration 1); a call result, a constant
array and a field of a call result are copied. odinc now matches all of these
exactly (same stdout). Two pre-existing differences were found and left
alone: odinc keeps a plain slice's 16-byte header copy where the oracle
re-reads the header (visible only when the body reassigns the slice
variable), and `for &v in arr` binds `v` as `^T` in odinc where the oracle's
`type_of(v)` is `T` (both write through; no frame impact).

**Change 1** (`04eff112`, `src/sema/sema.odin`, general range desugar): after
the existing "dynamic arrays are always read by address" rule, a fixed array
(`.Array`, which includes enumerated arrays) whose checked expression is a
place (`is_place`) is also read by address; value expressions still bind to a
temporary first. This is a frontend fix, shared by both backends.

**Change 2** (`1fda98bb`, `src/ir/lower.odin`): `lower_literal` is split into
buffer creation and a new `lower_literal_into(l, e, dst)` that fills an
existing object (zero, then field/element stores, recursing into nested
aggregate literals). `lower_stmt`'s `.Init_Local` for a memory-class local
calls it directly when the initializer is a struct/array literal of exactly
the local's type: a fresh local is not in scope in its own initializer, so
nothing the literal evaluates can alias it. Other shapes (assignment to an
existing variable, conversions, `any`/`#soa` literals, call results) keep the
temporary path.

**SSA-side check.** `.Len` of a fixed array is a constant, and `.Index`,
`.Field`, `.Slice_Expr` and aggregate `.Local`/`.Global` all lower through
`lower_addr` (an address), never a materialized copy: a large local with many
uses gets exactly one Alloca item (the 32 KB bit set in
`asm_check_outputs_assigned` is one `[4096]u64` item with span 0..2793). The
Alloca pool already reuses storage between disjoint lifetimes
(`const_eval_expr`: 135,672 B of items placed in 19,544 B; `check_text`:
13,024 B in 9,096 B), and spans are first/last-use extended by block liveness
so a value live across a back edge never shares.

**Measurement.** `ODINC_DEBUG_FRAME=1`, SSA builds (`-backend:ssa`),
`ODINC_NO_CACHE=1`, `ODINC_SSA_MEM_BUDGET_MB=6000` (the default budget is half
of `ulimit -v`, and the frontend's live arenas exceed that for this corpus)
and `ODINC_DEBUG_SSA_SKIP=check_expr_impl`. That procedure cannot be
allocated under the 8 GB address-space cap: it has 216,278 MIR instructions,
106,015 vregs and 19,247 blocks, so its four liveness bitsets alone are
19,247 x 1,657 x 8 B = 255 MB each (~1 GB). The arena allocation fails and
Odin's `make` returns an empty slice on allocator failure (verified with a
standalone program under `ulimit -v`), after which the bounds check traps:
the pre-existing `ra_build_liveness` crash of M8.190/M8.202 is an
address-space OOM, not a liveness logic bug. Excluding it removes that
procedure and any caller the plan cannot hand it a context from; the run then
completes and its test binary passes (exit 0), with 3,288 SSA procedures in
the census.

**Evidence** (frame bytes per corpus, SSA builds, base commit `4791c3b2`;
"wins/ties/losses" compares each procedure with the same procedure at the
base):

| corpus | procs | before | after | delta | wins/ties/losses | >= 4 KB | >= 8 KB | >= 16 KB | >= 32 KB | >= 64 KB | max |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| `tests/src/bst.odin` | 326 | 55,104 B | 55,104 B | 0 | 0/326/0 | 0 -> 0 | 0 -> 0 | 0 -> 0 | 0 -> 0 | 0 -> 0 | 1,888 B |
| `src/ir` tests | 3,288 | 1,524,624 B | 1,429,264 B | -95,360 (-6.25%) | 80/3,171/37 | 46 -> 43 | 15 -> 12 | 10 -> 8 | 3 -> 3 | 1 -> 0 | 85,056 -> 43,008 B |

Per fix, on the same corpus:

| fix | corpus | procs | before | after | delta | wins/ties/losses |
| --- | --- | --- | --- | --- | --- | --- |
| range (1) | `src/ir` prefix before `check_expr_impl` | 2,686 | 1,122,336 B | 1,081,280 B | -41,056 (-3.66%) | 7/2,679/0 |
| literal (2) | `src/ir` | 3,287 | 1,478,496 B | 1,428,848 B | -49,648 (-3.36%) | 74/3,176/37 |

Largest single wins over both fixes: `compute_ast_reachable` 85,056 ->
43,008, `asm_report_unknown_mnemonic` 21,200 -> 1,440, `asm_is_known_mnemonic`
19,936 -> 80, `hodgepodge_radix_sort$224` 8,416 -> 4,256, `const_eval_expr`
19,856 -> 18,752, `seed_const_env` 1,568 -> 816. The 37 losses are packing
reshuffles after removing items: 16-80 B each, 816 B in total.

**Suites** (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1`, `ODINC_BIN` set,
`ODIN_TEST_THREADS=2`): `odin test src/ir` 54/54 (1 m 30 s), `odin test
src/backend/x64` 135/135, `odin test src/sema` 57/57, and the full
`tests/e2e.sh`: 1,477 cases passed, 0 failed (exit 0). The `src/ir` test
binary built with `-backend:ssa` (the census build above) also passes its
whole suite.

**Remaining big frames** (after both fixes, `src/ir` SSA):

| frame | largest item | what it is |
| --- | --- | --- |
| `compute_ast_reachable` 43,008 B | `^Ast_Reach` 41,848 B | the reachability state itself (bloom filters, 512-entry head cache) |
| `check_impl` 35,872 B | many small items | 2,992 B `Program` return temps (5-instruction spans, packed), two whole-proc `Checker` values (1,360 B each), the result `Program` |
| `asm_check_outputs_assigned` 33,904 B | `^[4096]u64` 32,768 B | a genuine 32 KB local bit set, live for the whole procedure |
| `const_eval_expr` 18,752 B | `^[24]Builtin_Const_Def` 960 B | 2,927 items packed from 135,672 B of unshared objects |
| `hodgepodge_*_sort` 16.5 KB | - | genuine 16 KB test locals |

The 32 KB bit set is the one large object inherent to its source
(`instr_defs: [4096]u64` in `asm_check_outputs_assigned`); making it a heap
slice in the checker would take it off the stack if that ever matters.

**Stack.** bst builds with both backends under a 1.5 MB stack (1 MB fails),
so small programs do not separate the backends. The 256 MB self-build figure
is attributed to `check_expr_impl`'s recursion (310,224 B per level under the
direct emitter); that procedure is exactly the one unmeasurable case under
SSA here, so no exact SSA figure exists for it, while every other procedure
in the compiler-sized `src/ir` corpus now maxes at 43,008 B with a 176 B
median. An exact self-build requirement needs a self-host build, which this
work does not run.

## M8.215 (tentative) Generated-code quality: vector moves in chosen registers, alloca address folding, epilogue trim

**Outcome.** The SSA backend now emits fewer instructions than the direct
emitter on the OLS test binary (1,542,327 vs 1,774,836, -13.1%) and 10.0%
less text (6,553,600 vs 7,282,688 bytes), where before this round it emitted
11.7% more instructions and 9.0% more text. Three fixes, all in the SSA
encoder/allocator:

1. **Vec128 moves use the registers the allocator chose** (`ssa_encode.odin`).
   The 16-byte load/store paths staged the address through RAX/R10 and the
   value through XMM0 regardless of the assigned registers, so one aggregate
   move could cost three instructions (`mov r9, r10; movups xmm2, xmm0;
   movups xmm0, (r10)`) where one suffices. They now encode the address and
   value operands directly, and a Vec128 zero constant is `pxor d, d` in the
   destination register instead of `pxor xmm0, xmm0` + a move.
2. **A spilled static alloca address folds into the memory operand**
   (`ssa_mir.odin`, `ssa_encode.odin`, `ssa_regalloc.odin`). An alloca address
   that the allocator spills provably still holds that constant address (the
   slot is written only by that value's spill code), so a Load/Store through
   it needs no reload: the new `M_Operand_Kind.Frame_Addr` turns
   `mov -0x138(%rbp), %r10; movups %xmm2, (%r10)` into
   `movups %xmm2, -0x130(%rbp)`. `enc_addr` resolves an address operand to
   base + displacement in one place, and the fold happens in `ra_rewrite`
   (`alloc.alloca_off` is the alloca's final frame distance).
3. **Epilogue trim** (`ssa_encode.odin`): `leave` replaces `mov rsp, rbp;
   pop rbp`, and a trailing `Ret` no longer emits its jump to the epilogue
   that is bound right after it.

**Census method.** OLS test package built with `-build-mode:test` (private
cache, `ODINC_NO_CACHE=1`, `ulimit -v 8000000`), direct vs SSA. The produced
ELF has no section headers, so the executable PT_LOAD segment is extracted and
disassembled (`objdump -D -b binary -m i386:x86-64`); instructions are counted
per procedure from the `ODINC_DEBUG_EMIT_DUMP` text + symbol table, which also
gives the per-procedure text totals (`ODINC_DEBUG_EMIT_SIZES=all`).

**OLS test binary** (4,943 procedures):

| build | text bytes | instructions | vs direct |
| --- | --- | --- | --- |
| direct | 7,282,688 | 1,774,836 | - |
| SSA baseline | 7,938,048 | 1,983,360 | +9.0% text, +11.7% insns |
| + fix 1 | 6,848,512 | 1,618,287 | -6.0%, -8.8% |
| + fix 2 | 6,565,888 | 1,549,368 | -9.8%, -12.7% |
| + fix 3 | 6,553,600 | 1,542,327 | -10.0%, -13.1% |

Per-procedure text total: direct 7,188,764 B, SSA baseline 7,842,806 B
(+9.10%), final 6,450,278 B (-10.27%). Per-fix instruction/byte deltas
(cumulative): fix 1 -365,073 insns / -1,089,536 B, fix 2 -68,919 / -282,624,
fix 3 -7,041 / -12,288.

**Small programs** (same method; SSA already won there before this round):

| program | direct text/insns | SSA baseline | SSA final |
| --- | --- | --- | --- |
| `hello` (fmt, loop) | 393,216 / 101,910 | 380,928 / 97,742 | 364,544 / 92,242 |
| `tests/src/bst.odin` | 442,368 / 114,496 | 425,984 / 110,131 | 405,504 / 103,431 |

Both programs print identical output under both backends.

**Mnemonic census** (per procedure, SSA minus direct, OLS): the baseline's
top excesses were `movups` +278,273, `mov` +259,778, `jmp` +28,066, `pxor`
+12,571, `shl` +5,994; after fix 1 `movups` +69,502 and `mov` +110,958; after
fix 2 `mov` +58,636; final `movups` +69,502, `mov` +54,364, `jmp` +25,287,
`pxor` +12,571, `shl` +5,994. The SSA backend is now below the direct emitter
by 246,965 instructions in total, mostly in `pop` (-76,806), `push`
(-63,384), `lea` (-55,298), `add` (-43,945), `xor` (-42,055) and `test`
(-26,557).

**Negative result: the blit unroll threshold stays at 512.** Lowering
`BLIT_MAX_UNROLL` from 512 to the direct emitter's 48 shrinks OLS text by
another 270,336 B (-4.1%) and 46,061 instructions, but on a blit
micro-benchmark (20M iterations of 512/128/64-byte struct copies and a 256-byte
zero fill) the 48-byte threshold costs ~25% more cycles (3.42B vs 2.73B,
`perf stat cycles:u` under `flock`, my machine is shared). The M8.130
measurement stands: rep movsb wins on size, the unroll wins on time.

**Correctness.** `odin test src/backend/x64` 136/136 and `odin test src/ir`
54/54 with `ODINC_BIN` set to this build. The OLS suite is **not green under
SSA at this base commit in this environment**: `tests.semantic_token*s`
segfault under the SSA backend with the unmodified compiler at the branch
base (`cacf4dc5`) as well - 6 tests of the family abort the runner - while the
direct backend passes the same test. This round neither introduces nor fixes
that pre-existing miscompile: the failure set is the same with and without the
changes. The full `tests/e2e.sh` passes (1,480 cases, 0 failures, exit 0).

**Remaining categories** (final census): `movups` +69,502 (aggregate copy and
zero stores the direct emitter compresses into `rep movs`/`rep stos`, plus
2-word spill traffic), `mov` +54,364 (ABI argument/result shuffles around calls
- the allocator does not hint values toward fixed call registers), `jmp`
+25,287 (block layout: 19.5K conditional-diamond jumps and 19.5K loop-latch
back edges), `pxor` +12,571 and `shl` +5,994.

## M8.222 (tentative) In-place aggregate literals zero exactly their object (OLS semantic-token SSA crash)

**Outcome.** The OLS test suite is green under `-backend:ssa` again:
all 25 `semantic_tokens*` tests pass and the full suite is
**1115/1115** (7.6 s run, exit 0). Before the fix six of the family
abort the runner with a SIGSEGV, the failure M8.215 reported as
pre-existing. The bug is odinc's, not OLS's, and it is not specific to
semantic tokens: any in-place aggregate literal whose element/field size
is not a multiple of 8 can write past its object.

**Crash site.** `core:odin/tokenizer.read_rune`, at `movzbl (%r8)` with
`r8 = t.src.ptr + (t.read_offset + byte_offset)` and `t.src.ptr == 0`
while `t.src.len == 67` - a string with a nil data pointer and a nonzero
length, so the bounds check passes and the byte load faults at address 0.
The call chain (recovered from return addresses on the stack, since the
emitted binary carries no unwind info): `read_rune <- advance_rune <-
tokenizer.init <- parser.parse_file <- OLS server parse_file <-
parse_document <- testing setup <- expect_semantic_tokens <- the test`.
`tokenizer.init` received the corrupted string as its `src` argument
(`file.src`), so the corruption happened before the tokenizer touched it.

**Root cause.** `lower_literal_into` (src/ir/lower.odin) zeroes the
object it is about to fill with `mem_zero(dst, (size + 7) &~ 7)`. That
rounding is right only for the standalone temporary alloca (which is
itself allocated rounded); when the function fills a *sub-object* in
place - an array element, a struct field, or an `Init_Local` local - the
rounded zero runs past the object into its neighbour. In the OLS test the
expected-token array is `[6]SemanticToken` with 20-byte elements: the
last element zeroed 24 bytes (16-byte vector store + an 8-byte GP store)
and the extra 4 bytes landed on the adjacent `test.Source` local,
zeroing the low half of its `main` string data pointer while the length
(67) survived.

**Diagnosis trail.** `ODINC_DEBUG_EMIT_DUMP` + `ODINC_DEBUG_SYM_MAP`
symbolize the stripped output (the crash VA matched a 64-byte window in
the text image exactly); a gdb hardware watchpoint on the `Source`
alloca caught the clobbering write at the `mov %rax,0x10(%rbx)` of the
last element's zero store; OLS-side debug prints then showed `src.main`
already arrived in `setup` as `(nil, 67)`, and the MIR pre/post-alloc
dumps showed the 24-byte zero for the 20-byte element.

**Fix** (src/ir/lower.odin, `lower_literal_into`): zero exactly
`types.size_of` bytes. `mem_zero` already lowers any size exactly
(16-byte chunks, then 8-byte words, then bytes), so the padded alloca
path is unchanged and the sub-object path can no longer overflow.

**Regression.** New PAIR case `literal_in_place_element_zero`
(src/ir/lower_test.odin): a `[6]Tok` array literal (20-byte elements)
followed by a `guard: u64` kept in memory through `sink(&guard)`. Under
`-ssa-regalloc:spill` the frame places `guard` exactly at the array's
end, so the pre-fix 8-byte tail store zeroed it: the case exits 1 before
the fix and 42 after (checked by reverting the fix locally and
rebuilding).

**Suites.** `odin test src/ir` 54/54 (`ODINC_BIN` set, all PAIR/INTERP
differentials), `odin test src/backend/x64` 137/137, OLS under SSA
1115/1115, `tests/e2e.sh` 1486 cases, exit 0.

## M8.225 (tentative) Generated-code quality 2: block layout and ABI move hints

**Outcome.** The OLS test binary loses another **13,927 instructions
(-0.93%)** and **19,977 text bytes (-0.31%)** against the M8.215 final
baseline: `jmp` -10,155, `mov` -4,650, `lea` +878 (the rest are branch
polarity swaps from inverted conditions, same counts). Two changes, both in
the SSA backend after allocation:

1. **Block layout** (`ssa_layout.odin`, `m_layout_blocks`). The selector
   emits blocks in IR order, so join blocks that sit early are entered by
   backward jumps from every arm - in `clone_node`, five join labels take
   90, 90, 89, 89 and 64 backward branches. The pass reorders whole blocks
   with a greedy trace from the entry, following the successor that makes
   the trailing branch redundant (the original fallthrough first, or, when
   both are unplaced, the successor with fewer predecessors: a block can
   only be the fallthrough of one predecessor, so chaining into a rare
   target wastes fewer edges). Each block's tail is then restated: a `Jmp`
   to the next block is dropped, a `Jcc` whose taken target is next is
   inverted, a bare `Jcc` keeps its fallthrough. Everything else in a block
   stays verbatim and in order, so phi copies and parallel groups are
   untouched. The post-allocation peepholes run afterwards and clean up the
   newly adjacent branches.
   - The `cmp_jcc` peephole now also matches an inverted `Jcc Eq` branch
     (layout inverts conditions), not just `Jcc Ne`; without it 963
     `Test`s survived.
   - Placement matters: layout runs *after* allocation. Before allocation
     it removed the same jumps but changed allocation decisions for the
     worse (mov +6,902, text +47,779).
   - Following the taken target instead of the fallthrough loses:
     -4,305 instructions but +4,008 text bytes (rejected).

2. **ABI move hints** (`ssa_regalloc.odin`). A `Mov` between a vreg and a
   fixed ABI register - call argument or result, hidden result buffer,
   context pointer - makes that register a preferred location for the vreg
   (tried before the vreg-to-vreg coalescing hint, when the segment covers
   the move's position). The move becomes a self-move and the parallel-copy
   resolution drops it. 2-word values hint the partner register of the
   second word as well (`ra_find_partner`'s `prefer`). Against the layout
   tree: `mov` -4,650, `lea` +878, net -3,651 instructions, -14,914 bytes.

**Census.** Same method as M8.215 (`ODINC_DEBUG_EMIT_DUMP` text image +
symbol table, `objdump -D -b binary -m i386:x86-64`, per-procedure
attribution). The OLS working copy in this environment is not the one
M8.215 used - 4,907 procedures and 7,217,641 direct text bytes here vs
4,943 / 7,282,688 there - so absolute counts differ slightly while the
ratios match (baseline excesses here: `movups` +70,069, `mov` +62,305,
`jmp` +25,305, `pxor` +12,571, `shl` +5,994; M8.215 recorded
+69,502/+54,364/+25,287/+12,571/+5,994).

| build | text bytes | instructions | vs direct |
| --- | --- | --- | --- |
| direct | 7,217,641 | 1,718,412 | - |
| SSA baseline (64d4e6a1) | 6,541,176 | 1,494,811 | -9.4% text, -13.0% insns |
| + layout | 6,535,692 | 1,485,562 | -9.4%, -13.5% |
| + ABI hints | 6,520,778 | 1,481,911 | -9.7%, -13.8% |
| + predecessor-count tie-break | 6,521,199 | 1,480,884 | -9.7%, -13.8% |

Per-procedure text total: direct 7,128,301 B, baseline 6,451,175 B,
final 6,431,198 B. The direct binary is byte-identical before and after
the round (the direct emitter is not on these paths).

**Where the mov excess is not.** Classifying the disassembly's `mov`
operands: against direct, SSA has far *less* memory traffic
(`mem->reg` -55,226, `reg->mem` -125,140) and more register traffic
(`reg->reg` +203,564, `imm->reg` +35,386). Moves that touch an ABI register
are only +9,477 of it, so the ABI hint addresses a small slice: the bulk is
the one-value-per-vreg MIR style (every intermediate gets its own vreg and
copies chain them), which needs destructive-operand or two-address work in
the selector, not allocator hints.

**Remaining categories** (final census, SSA minus direct): `movups`
+70,069 (aggregate copy and zero stores the direct emitter compresses into
`rep movs`/`rep stos`, plus 2-word spill traffic; the unroll threshold
trade-off from M8.215 is unchanged - 48 bytes saves 46,061 instructions but
costs ~25% blit cycles), `mov` +57,655 (mostly non-ABI reg-reg copies),
`jmp` +15,150 (loop latches and join blocks with many predecessors - the
layout matching is at its structural ceiling, one fallthrough per block),
`pxor` +12,571 and `shl` +5,994.

**Correctness.** `odin test src/backend/x64` 140/140 (137 existing + 3 new
layout tests: diamond chaining, inversion with CFG preservation, loop and
dead block), `odin test src/ir` 54 tests with the single pre-existing
`union_map_key_deep_equal` PAIR failure (identical with a compiler built
from the branch base), `tools/ssa_fuzz.py --count 300` 0 failures (direct vs
SSA, both allocators, `ODINC_DEBUG_SSA_VERIFY=1`), `tests/e2e.sh` 1,485
cases, exit 0. OLS under SSA: this copy runs 1,113 tests with 2 failures
(`ast_hover_proc_no_type_assert_directive`, `ast_hover_proc_type_assert_directive`)
that fail identically with the baseline binary - the 1,115/1,115 record was
a different OLS revision.

**Commits.** `9482f214` layout, `9548cc8d` predecessor-count tie-break,
`79da6e67` ABI hints.
## M8.224 (tentative) The merged internal suite under SSA: the mod, deferred, tuple and named-argument groups

**Outcome.** With the merged official `tests/internal` program (112 files,
385 tests) built under `-backend:ssa`, 12 of the remaining failing groups now
pass. The only group left is `test_type_info_subtype_records`, the
package-name merge artifact the direct backend fails too (and the reference in
the merged harness). Before this round the SSA run failed 14 groups, with
`modmod_i8_exhaustive` at 31231 mismatches, `modmod_i32` at 28860,
`modmod_const_divisors` at 14894, `pow_test` at 2025, `modmod_i16_boundaries`
69, `modmod_const_fold` 4, the swizzle self assignment 2 and the deferred/
evaluation-order groups 1 each. Every group also reproduced standalone (the
minimized programs below) and was compared against the direct backend there.

| group | root cause | fix |
| --- | --- | --- |
| `modmod_i8_exhaustive`, `modmod_i32`, `modmod_const_divisors`, `modmod_const_fold`, `modmod_i16_boundaries` | `%%` (`.Mod`) on signed integers lowered to a plain `SRem`, i.e. the truncated remainder; the direct emitter adjusts it to the floor modulo (add the divisor when the remainder is nonzero and its sign differs from the divisor's) |
| `test_deferred_in_args`, `test_deferred_in_args_written_by_call`, `test_deferred_in_out_args`, `test_volatile_load_deferred_in` | `capture_deferred_args` decided its call-site copy from the *IR value* type; an aggregate is represented by a `^T` address whose class is `Int`, so no copy was staged and the deferred call replayed the source object at scope exit | decide from the checked argument type (`capture_deferred_args` now takes `exprs` like the by-pointer capture) |
| `test_evaluation_order_values_read_where_evaluated` | a multi-valued return lowered every operand first and copied memory-class results into the result buffer afterwards, so `return g_big, mutate()` returned the mutated object | resolve the slot offsets first, then store each memory-class result at the moment it is evaluated |
| `test_evaluation_order_left_to_right` | named arguments were evaluated in parameter (slot) order; `e.arg_order` (source order per slot) was ignored | `arg_eval_order` mirrors the direct emitter's evaluation order in both call lowering sites (named first in source order, defaulted slots last) |
| `test_swizzle_assign_large_self` | a multi-lane swizzle assignment scattered lane by lane straight out of the source, so `swizzle(a, ...) = a` read lanes the scatter had already overwritten | always stage the source in a temporary of the target type, like the direct emitter |
| `pow_test` | `llvm.*.f16` intrinsics link to the f32 libm function (`llvm.pow.f16` -> `powf`); the direct emitter widens f16 arguments to f32 and narrows the result, while the selector classified and captured the call f16-shaped, so powf read raw f16 bit patterns (every in-range power came back 0) | decline `llvm.*.f16` intrinsic calls to the direct emitter (`ssa_select.odin`); the lowering itself is correct |

**Regression cases.** INTERP (`lower_test.odin`): `mod_floor_signs` (exhaustive
i8, i16/i32/i64 boundaries and constant divisors against the trunc-division
floor reference), `deferred_arg_snapshot`, `return_tuple_eval_order`,
`named_arg_eval_order`, `swizzle_assign_self`. PAIR: `pow_f16_libm` (the
declined intrinsic still produces correct results under SSA).

**Also observed: nondeterministic compiler output.** Identical builds of the
same source with the same compiler produce different binaries (6 distinct
hashes in 6 runs at main `94196dc8`; 4 distinct in 6 runs here). The SSA plan
(which procedures are SSA-emitted) is identical across runs, so the variation
is downstream - procedure order or code layout from the parallel frontend
phases. One consequence is an intermittent `test_wide_simd_target_features`
failure in the merged internal program under SSA: it fails in some builds and
passes in others, both with this branch's compiler (3 of 11 builds) and with
the base compiler at `64d4e6a1` (1 of 6 builds), so it is a pre-existing
layout-sensitive latent bug, not a regression of this round; it is not
addressed here. The direct backend never failed it in any build checked.

**Suites.** `odin test src/ir`: 54 tests, 1 pre-existing failure
(`test_pair_values_differential`, `union_map_key_deep_equal`: direct 2 vs SSA
42, unchanged from the base commit). `odin test src/backend/x64`: 137/137. OLS
under `-backend:ssa` (the M8.212 command on a fresh copy of the checkout):
1115/1115. Merged `tests/internal` under SSA: only the merge artifact (plus the
intermittent wide-SIMD group above); under the direct backend: only the merge
artifact.
## M8.226 (tentative) Deterministic output: address-seeded map iteration

**Outcome.** The M8.224 report's nondeterministic output has a concrete,
reproducible root cause: Odin's map iteration order is seeded by the map's
backing-array address, and a checker fallback returned the first match of a map
scan. The repro below produced 3 distinct binaries in 12 runs; after the fix it
is 20/20 identical and agrees with the reference compiler.

**Repro.**

```odin
package main

import "core:fmt"

A :: enum { X = 1 }
B :: enum { X = 2 }

main :: proc() {
	a: [A.X]int
	fmt.println("len =", len(a))
}
```

Before the fix, 12 builds gave 3 distinct sha256 values (6x `00af0ab0...`,
2x `8241f024...`, 4x `d6ab964d...`) and the binary printed `len = 4`; the
reference prints `len = 1` (`A.X`).

**Root cause.** `types.Table.enum_member_values` is a `map[string]u64`, and
Odin's runtime seeds map hashing from the map's own data pointer
(`map_seed_from_map_data` in `base/runtime/dynamic_map_internal.odin`), so the
iteration order changes from process to process. The last-resort
`[Enum.Member]T` resolution in `resolve_array_len` scanned that map and
returned the *first* key ending in `".Member"`. The qualifier had already been
dropped: `packages.rewrite_type` clears `te.pkg` for every array-length
selector, including `[A.X]` where `A` is a local type rather than an imported
package alias, so the checker only saw a bare `X` and could match any enum
member named `X` in the whole program (`Hardware_Breakpoint_Type.X` is 4, for
example).

**Fix.**
- `src/packages/packages.odin` `rewrite_type`: clear the qualifier only when it
  was an imported-package alias (the member name is then the package-local
  symbol); a local type qualifier is kept for the checker. The later
  symbol-table rewrite of the length name only runs when no qualifier remains.
- `src/sema/sema.odin` `resolve_array_len`: collect the enum-member candidates,
  rank an exact qualifier match first, then a package-suffix match, then sort
  by key and take the first non-negative value. The result no longer depends on
  map order.

**Related order fixes found in the same audit.** `types.memo_nominal` chose the
first alias name seen in map order when a type had no declared name; the
lexicographically smallest now wins, like the declared-name pass. The dynamic
linker's GOT initialization (shared-library output) iterated `got_slots` (a
map) while appending `R_X86_64_RELATIVE` entries; it now walks the slots in slot
order, so the relocation table bytes are stable.

**Also observed, not changed.**
- The SSA memory-budget boundary is a live-arena threshold
  (`ssa_mem_budget`), so which procedures still get SSA-emitted at the boundary
  depends on the process's heap layout, not on the program alone: with
  `ODINC_PARSE_WORKERS=0` the budget is exhausted one procedure earlier
  (`unroll_c_style$file0$294`, dumped MIR present vs absent) and the binary
  differs (`c8df26ea...` vs `1eccf74d...`) while the printed SSA plan is
  identical for a given configuration. The budget is a deliberate safety valve
  under an address-space limit; making the plan content-deterministic would
  mean budgeting from IR size rather than measured memory. **Fixed in
  M8.235**: the budget now charges only SSA-attributable arena bytes,
  accumulated per procedure, so the split is a deterministic function of the
  program (the measured delta is itself content-determined - no IR size model
  was needed).
- With the disk cache enabled the checked-tree inliner is skipped (session
  checks, see `docs/inliner.md`), so a cache-on build and an
  `ODINC_NO_CACHE=1` build of the same source differ (`hello`: `472619ba...`
  vs `cee241fe...`). Each configuration is deterministic; this is the
  documented incremental trade-off, not a map-order leak.

**Verification (after the fix).** `hello` and `bst.odin`: 20/20 identical per
backend (direct and `-backend:ssa`). OLS: 5/5 direct and 5/5 SSA. The repro:
20/20. Warm incremental cache: a no-op is served from the image cache, and a
reverted body edit resumes the session and replays 526 procedures to the exact
original bytes. Unit suites: `src/backend/x64` 140/140, `src/sema` 57/57,
`src/types` 21/21, `src/linker` 6/6, `src/driver` 7/7, `src/ir` 57 with the one
pre-existing `test_pair_values_differential` failure (`union_map_key_deep_equal`:
direct 2 vs SSA 42). Full `tests/run.sh`: e2e all cases ok in both runs (1487 and 1488 ok lines,
0 FAIL; the second run includes the new regression case). The run's exit was
nonzero only because of an LLVM backend corpus test failure that does not
reproduce standalone (38 reruns passed) - it is the paused LLVM backend's own
test, and under concurrency it collides on fixed `/tmp` file names with other
instances, untouched by this round.

## M8.231 (tentative) Where-clause polymorphic names and nested-generic shadowing

**Outcome.** Two polymorphic-inference fixes that close the merged official
`io` test suite build and a nested generic procedure call:

1. A where clause's `size_of(T)`/`type_is_integer(T)` now resolve `T` to the
   declaration's own polymorphic parameter instead of a same-named type in the
   calling package.
2. A nested generic procedure's own `$T` no longer inherits an enclosing
   procedure's `T` binding.

**Repro 1 (where clauses).**

```odin
package main
import "core:fmt"
T :: ^int
main :: proc() {
	a := [3]u16{65, 66, 67}
	fmt.printf("%s\n", a)
}
```

Oracle: `ABC`. Before the fix: `error: cannot infer polymorphic type
arguments for '__odinc_nested_..._print_utf16'` (the merged official `io`
suite failed to build the same way). The struct form diverges too:
`S :: struct($T: typeid) where size_of(T) == 2 { x: T }` rejects `S(u16)`
with `'where' clause evaluated to false` when the calling package declares
`T :: ^int`.

**Root cause 1.** The parser turns `size_of(T)` into a call whose argument is
an `Int_Literal` carrying the type expression. Constant evaluation resolves
it through `resolve_type_expr`, which for a `Named` node prefers a concrete
named type (`find_named_exact`) over an active polymorphic substitution. The
type table is program-wide, so a `T` declared in the main package captured
`fmt`'s where-clause `T`. Where clauses were lowered without the polymorphic
fixup that parameter and return types get, so the name stayed `Named` instead
of becoming `Polymorphic`.

**Fix 1.** `parser2.fixup_bare_poly_where` runs `fixup_bare_poly_expr` over
the where clauses of procedures, structs and unions with the enclosing and
the declaration's own polymorphic names in scope, so a bare `T` in a where
clause is a `Polymorphic` node like everywhere else in a signature. The
official `io` suite then builds and runs with output identical to the
oracle (`tools/official_chunks.sh`, 1/1 chunks match).

**Repro 2 (own vs enclosing).**

```odin
package main
import "core:fmt"
outer :: proc(x: $T) -> int {
	inner :: proc(s: []$T) -> int { return size_of(T) }
	return inner([]u16{1, 2})
}
main :: proc() { fmt.println(outer(u64(5))) }
```

Oracle: `2`. Before the fix: `argument 1 to '__odinc_nested_1_inner$17' has
type []u16, expected []u64`.

**Root cause 2.** Two inference sites seeded an unbound template parameter
from the active substitution table by name, ignoring shadowing: the
generic-procedure-as-value path in `check_expr_impl` and the candidate
loop's post-inference fill. The nested procedure's own `$T` inherited the
enclosing instantiation's `T = u64`.

**Fix 2.** `poly_name_is_own`/`type_expr_declares_poly` recognize a written
`$T` (`poly_ident_pos` is set; the parser leaves it 0 for the bare references
it rewrites). An own name is never resolved from an enclosing substitution:
it stays partial and is inferred from the call site. The value path keeps
the enclosing fallback only when adapting to an expected procedure type,
whose adaptation is incomplete for variadic poly parameters (the ABI
conformance procedure values rely on it).

**Regressions.** e2e `nested_generic_poly_shadowing` and
`where_sizeof_poly_shadowed_by_package_type`.

**Also verified, not changed: `union_map_key_deep_equal`.** The PAIR case no
longer diverges at this base: direct 42, SSA 42 (all three allocator/pass
configurations), oracle 42, 15 identical rebuilds; `odin test src/ir` passes
54/54. The documented `direct 2 vs SSA 42` failure is stale.

**Suites.** `src/parser2` 25/25, `src/sema` 57/57, `src/backend/x64` 140/140,
`src/ir` 54/54, full `tests/e2e.sh` 1503 cases exit 0, official `io` chunked
pass, official `fmt` suite pass, merged `tests/internal` builds.

**Commits.** `9578a328` parser2 where clauses, `11d411dc` sema nested-own shadowing.

## M8.235 (tentative) The SSA memory budget is a deterministic function of the program

**Summary.** The SSA memory budget (M8.202) stopped planning past a
process-wide live-arena threshold, so the SSA/direct split followed the
process's heap layout, not the program: the frontend's footprint was charged
against a budget meant for codegen. The budget now charges only memory the SSA
backend itself requests, accumulated per procedure, so the same program always
gets the same split and the same output bytes.

**Repro (before).** Build the `src/ir` test binary under an 8 GB address-space
limit with a budget that still leaves room for SSA emission:

```sh
ulimit -v 8000000
ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1 ODINC_SSA_MEM_BUDGET_MB=5000 \
  ./bin/odinc build src/ir -build-mode:test -backend:ssa
```

- `ODINC_PARSE_WORKERS=7`: 229 procedures SSA-emitted, sha256 `5d2221cf...`;
- `ODINC_PARSE_WORKERS=0`: 225 procedures, sha256 `306c9ea1...`.

The SSA plan is identical in both - the difference is the emission-time budget
check, which sees a frontend footprint 1,528,353 bytes larger with the parse
pool disabled (measured at plan start on the compiler self build: 1,365,952,085
vs 1,367,480,438 live arena bytes). On the compiler self build at
`ODINC_SSA_MEM_BUDGET_MB=3593` the plan itself stopped at different procedures
(`__pkg46$cq_scalar_prepare` vs `__pkg46$select_parent_statics`).

**Root cause.** `ssa_mem_used` returned
`arena.total_allocated - arena.total_reclaimed`, the live footprint of *every*
arena in the process: the frontend's AST and checked tree, the packages, and
the SSA backend's own IR/MIR. The budget is half of RLIMIT_AS, so the check
effectively decided how much SSA work fits *after* the frontend - a quantity
that depends on allocator state (block rounding, capacity growth, parse worker
interleaving), not on the program. Configurations that differ only in frontend
allocation crossed the threshold at different procedures.

**Fix** (`src/backend/x64/ssa_emit.odin`). `SSA_State` gains `owned`, a running
total of bytes the SSA backend has requested. `ssa_mem_mark` records the two
arena counters and `ssa_mem_account` adds the delta (allocated minus reclaimed)
after each bracketed SSA unit of work: every procedure in the plan loop
(lowering, passes, selection, MIR) and every procedure emission (including the
scoped register allocator, whose reclaimed blocks subtract out). Both budget
checks compare `owned` to `mem_budget`; no decision reads the process-wide
footprint any more. The budget itself is unchanged (`ODINC_SSA_MEM_BUDGET_MB`,
default half of RLIMIT_AS): it is still the same safety valve - SSA work is
bounded to half the address space and the other half stays reserved for the
frontend, the temp arena and the runtime - but the bound is enforced on
SSA-attributable bytes. The arena counters are sums of requested sizes (no
addresses), so `owned` is content-determined.

**Evidence (after).**

- `src/ir` test binary at `ODINC_SSA_MEM_BUDGET_MB=5000` under
  `ulimit -v 8000000`: `ODINC_PARSE_WORKERS=7` and `=0` both SSA-emit 2,573
  procedures and produce sha256 `65b481c5...`; two more runs of each are
  identical. The mixed test binary passes 54/54.
- Compiler self build under `ulimit -v 8000000` at the default budget: both
  worker counts produce `4d99a125...` at a 5.7 GB peak RSS (before:
  `137cfd25...` with every procedure direct). The mixed compiler builds and
  runs `hello`.
- Compiler self build at `ODINC_SSA_MEM_BUDGET_MB=3593`: both configurations
  stop at `__pkg46$reset_checked_procedure_body` and produce `19d99a8d...`.

**Regression.** `src/backend/x64/ssa_budget_test.odin`
(`test_ssa_plan_is_independent_of_heap_layout`): the real frontend checks a
small program, the plan runs once under a tight budget, unrelated arena bytes
are then allocated (a different heap layout), and a second plan must make
identical decisions. It fails on the old code (the second plan breaks
immediately) and passes now.

**Suites** (`ODIN_ROOT=$HOME/code/Odin ODINC_NO_CACHE=1`, `ODIN_TEST_THREADS=2`,
`ODINC_BIN` set). `odin test src/backend/x64` 143/143 (the 142 plus the new
budget test), `odin test src/ir` 54/54. Full direct e2e: 1,528 cases, 0
failures. Forced-SSA sweep (`ODINC_BACKEND=ssa E2E_JOBS=4`): 1,495 ok, 31
failed - all of them the known direct-only incremental/emit-replay/session/
build_iface cases the driver gates on the direct backend, no semantic
failures. `tests/src/bst.odin` under SSA at budgets 4/8/16/32/64/128/256 MB:
`ODINC_PARSE_WORKERS=7` and `=0` byte-identical at every budget (and three
identical repeats at 64 MB).
