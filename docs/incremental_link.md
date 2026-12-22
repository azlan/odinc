# Incremental linking (in-memory link reuse)

Status: **implemented for the incremental daemon path**, on by default when
the disk cache is enabled (`ODINC_CACHE=all,-link_cache` opts out; the
`link_cache` feature). Any doubt falls back to a full link; a patched image is
byte-identical to a full link of the same inputs (verify mode, unit test and
e2e). Related: `docs/emit_replay.md`, `docs/session_persist.md`,
`src/linker/link_cache.odin`, `src/linker/dynamic.odin`.

## 1. Why

An incremental rebuild still paid a complete dynamic link: the emission
replay reproduces the unchanged procedures' bytes, and then the linker
re-merges the archives, rescans the shared libraries, re-lays out the image
and re-applies every relocation from scratch. On OLS (9.5 MB of text, 19,126
relocations, 19 program symbols) the link was **104 ms** of a one-proc edit.

Instrumenting the phases (`ODINC_DEBUG_LINK_TIMINGS=1`) split it as follows
(median of OLS builds):

| phase | before |
| --- | ---: |
| merge archives | 95.8 |
| - section copy into the merged image | 95.0 |
| - archive parse + member pull | 0.03 |
| TLS block | 0.9 |
| shared library symbol scan | 3.3 |
| classify references | 0.5 |
| layout | 0.0 |
| write headers and tables (+ copy sections) | 4.1 |
| resolve relocations | 1.1 |
| **total link** | **104.2** |

The dominant term was not linking at all: `merge_archives` appended the
program's 9.5 MB text into a `[dynamic]u8` **one byte at a time**
(`for b in input.text { append(&s.m.text, b) }`), which grows the array
through repeated reallocations. Copying in bulk with a reserved capacity, and
reserving the relocation array, brings the same phases to:

| phase | before | after |
| --- | ---: | ---: |
| merge archives | 95.8 | 5.8 |
| - section copy | 95.0 | 4.6 |
| - relocation copy | 2.4 | 1.1 |
| TLS block | 0.9 | 0.9 |
| shared library symbol scan | 3.3 | 3.6 |
| classify references | 0.5 | 0.5 |
| layout | 0.0 | 0.0 |
| write headers and tables | 4.1 | 4.5 |
| resolve relocations | 1.1 | 1.3 |
| **total link** | **104.2** | **~16** |

What remains is inherently per-link work (the section copy, the 9.8 MB output
buffer, the table writes, the relocation pass) plus two reusable terms: the
shared library scan (3.6 ms: reading and indexing libc.so.6, libm and the
interpreter on every link) and the archive/merge work. The link cache below
removes the repeated part of the link after an edit.

## 2. The link is a pure function

`link_dynamic` has no hidden state: its output is a function of the
`Dynamic_Image` (sections, symbols, relocations, archives, objects, libraries,
interpreter, TLS and alignment fields, `shared`, `rpath`) and of the shared
library and interpreter files it reads. Two links with equal inputs produce
equal bytes. An incremental edit changes very little of that input:

- emission replay keeps every unchanged procedure at its cached range, so
  the text differs only inside the changed procedures - at identical offsets
  as long as their sizes did not change;
- the symbol table, the archive set and the libraries are unchanged;
- only the addends of the changed procedures' relocations can move.

## 3. Design

`Link_Cache` (in `src/linker/link_cache.odin`) keeps, from the last link of a
program:

- a **skeleton fingerprint** of every input that decides the image *layout*:
  section lengths, the symbol table (name, section, value, size, binding,
  type), each relocation's shape (offset, kind, target, symbol,
  field section - **not** its addend), the archives and objects (path and
  bytes), the libraries and interpreter (name, path, stat key and content
  hash), the TLS fields and the TLS template bytes, `entry_offset`,
  `init_offset`, `rpath`, `shared`, and the alignment fields;
- the linked **output image** and the section offsets inside it;
- for every relocation of the program object, the **field it wrote, its
  width, and the field value without the addend** (`base`);
- for archive-member relocations (merged after the program object's), the
  final field values.

On the next link:

1. the skeleton is recomputed (library files are only re-read when their stat
   key changed) and compared;
2. on equality the cached image is patched: the new `.text`/`.rodata`/`.data`
   are copied over it and every program relocation field is rewritten as
   `base + addend` (the same width, at the same offset), then the
   archive-member fields are rewritten verbatim;
3. on any mismatch - a procedure changed size, a symbol moved, a library or
   archive changed, `shared`, a thin archive - the full link runs and replaces
   the entry.

Why the patch is exact: for every relocation the written field is
`f(symbol, field position) + addend` (modulo the field width), and
`f(...)` depends only on the skeleton - symbol addresses, GOT/PLT slots,
section bases, TLS offsets - never on the addend. The recorded `base` is the
field read back after the full link minus the addend, so `base + addend'`
reproduces the full link's value for the new addend by construction. The one
field that ignores its addend (`R_X86_64_DTPMOD64`, always 1) is flagged.
Everything else in the file (headers, hash table, dynamic tables, PLT, GOT
slot initial values, the start stub) is a function of the skeleton alone, so
it is reused untouched.

Conservative exclusions: `shared` output is never patched (its
`R_X86_64_RELATIVE` table stores addend-derived values), and an input with a
**thin archive** is never cached (its members are read from disk during the
merge, so their bytes are not part of the archive input).

## 4. Where it lives

The cache is in-memory and belongs to the incremental daemon
(`Incremental_State.link_cache`, storage in its own arena that is swapped on
each refresh, so memory stays at one image). It is passed down
`emit_and_link_cached -> emit_and_link_impl -> link_dynamic_cached`. The
returned image may alias the cache and is valid until the next cached link;
the daemon writes it to disk (and copies it into the image cache) before the
next request.

A fresh process cannot reuse it: the only persistent state after an edit
would be the previous image (~10 MB) plus the patch records, and loading
that costs as much as the link it saves. The persistent win for fresh
processes is section 1's bulk copy, which applies to every link.

Not implemented: when the layout *shifts* (a procedure changed size), the
link falls back completely instead of reusing the dynamic-link results
(import/PLT/GOT tables, `DT_NEEDED` set, shared symbol scan) and redoing only
the layout and relocations. The measured headroom is the shared library scan
plus table construction (~4-5 ms) in the daemon only, which is why the
conservative fallback is where this stops.

Enabling:

```
ODINC_CACHE=all,-link_cache   # opt out (on by default with the disk cache)
ODINC_DEBUG_LINK_TIMINGS=1    # per-phase link timings on stderr
ODINC_DEBUG_LINK_CACHE=verify # run the full link too and compare it with the patch
```

## 5. Measurements

OLS, private cache, file entry through the daemon, one-proc code edit (an
immediate in `main`), 5 interleaved rounds, medians; before = the parent
commit, after = this change:

| build | before | after (no link cache) | after (link cache) |
| --- | ---: | ---: | ---: |
| link (full) | 106.8 | 15.4 | - |
| link (patched) | - | - | 2.0 |
| daemon emit+link | 471-503 | 381-406 | 381-406 |

The link itself is 104-107 ms before and 15-16 ms after; with the cache a
same-size edit patches in ~2 ms instead of linking in ~15 ms. The daemon
emit+link total is dominated by the emit (~370 ms, which does not replay on
this edit today), so the link share is small there; the patch removes
~13 ms from it.

Fresh-process builds (directory entry, one-proc code edit; no daemon):

| | before | after |
| --- | ---: | ---: |
| link | 116.4 | 15.7 |
| total build | 1312 | 1223 |

## 6. Tests

- `src/linker/link_cache_test.odin`: a first link populates the cache, a
  second link with the same skeleton but different section bytes and a
  different relocation addend takes the patch path (`patches` counter) and is
  compared byte for byte with an independent full link.
- e2e `incremental_link_cache_patches`: through the daemon, a same-size edit
  reports `(link patched)` and the patched binary runs with the new value.
- `ODINC_DEBUG_LINK_CACHE=verify` on OLS (4-round daemon edit run): every
  patched link also ran the full link and compared equal, 0 mismatches.
- The 53-suite `tools/incr_diff.py` differential covers the full-link changes
  (`ODINC_NO_INCREMENTAL=1` there): `strings`, `slice` and `sort` agree.
