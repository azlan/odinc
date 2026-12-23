# Vendor test suite (`tests/vendor`) under odinc

The official `tests/vendor` suite checks each `vendor:` binding against its C
library. On Linux most of those libraries are not shipped prebuilt in the Odin
checkout (only Windows/macOS binaries are), so the bundled C sources have to be
built before the tests can link. This note records the exact recipe and what
passes.

Reference checkout: Odin `fbea30ba6` (2026-12-22). Machine: Linux x86-64 (Intel
i7-7820HQ, POPCNT available), gcc 15.2.

## Environment recipe

odinc is pointed at a *shadow* ODIN_ROOT so the official checkout is never
modified:

```sh
# 1. Shadow root (copy; the real checkout stays read-only)
SHADOW=/var/tmp/odin_shadow
rsync -a --exclude=.git /home/server/code/Odin/ "$SHADOW/"

# 2. Build the bundled C libraries inside the shadow
export ODIN_ROOT="$SHADOW"
sh "$SHADOW/vendor/stb/src/build_stb.sh" unix
# kb_text_shape: -mpopcnt keeps gcc from emitting the libgcc helper
# __popcountdi2, which the built-in linker does not provide (see below).
CC="cc -mpopcnt" sh "$SHADOW/vendor/kb_text_shape/src/build_unix.sh"

# 3. SDL2 needs the symlink that the libsdl2-dev package would install
#    (only the runtime library libSDL2-2.0.so.0 is present here). odinc reads
#    LD_LIBRARY_PATH; the oracle instead needs -extra-linker-flags:-L<dir>.
mkdir -p /var/tmp/vendor-suite/syslib
ln -sf /usr/lib/x86_64-linux-gnu/libSDL2-2.0.so.0 /var/tmp/vendor-suite/syslib/libSDL2.so

# 4. Run one test file at a time (odinc has no -all-packages)
cd "$SHADOW/tests/vendor"
ODIN_ROOT="$SHADOW" TMPDIR=/var/tmp LD_LIBRARY_PATH=/var/tmp/vendor-suite/syslib \
  /path/to/wt_vendor/bin/odinc test stb/test_vendor_stb_misc.odin -file
```

For a whole sweep:

```sh
for f in $(find . -name '*.odin' | sort); do
  echo "== $f"
  ODIN_ROOT="$SHADOW" TMPDIR=/var/tmp LD_LIBRARY_PATH=/var/tmp/vendor-suite/syslib \
    /path/to/wt_vendor/bin/odinc test "$f" -file
done
```

`-file` is single-file test mode. The official CI runs
`odin test tests/vendor -all-packages`; that whole-tree mode cannot pass in this
environment even with the oracle (missing `-lcurl`/SDL-satellite dev symlinks,
the lua archives are Git LFS pointers), and odinc does not implement
`-all-packages`. Each test file is run on its own instead.

## Results

| test | odinc | oracle | classification |
|---|---|---|---|
| curl/test_vendor_curl | PASS (1) | PASS with `-L` + `libcurl.so` | odinc resolves `libcurl.so.4` directly; the oracle's `-lcurl` needs the `-dev` symlink |
| kb_text_shape/test_vendor_kb_text_shape | PASS (27/27) | PASS (27/27) | needs `-mpopcnt` C build |
| sdl2/test-sdl | PASS (1) | PASS with `-L` + `libSDL2.so` | SDL2 `-dev` symlink in step 3 |
| stb/test_vendor_stb_image_resize | PASS (10) | PASS | shadow stb .a's |
| stb/test_vendor_stb_misc | PASS (6) | PASS | shadow stb .a's |
| stb/test_vendor_stb_truetype | PASS (5) | PASS | shadow stb .a's |
| sdl2/test-sdl-image | SKIP | SKIP | `libSDL2_image` not installed (`cannot find -lSDL2_image`) |
| sdl2/test-sdl-mixer | SKIP | SKIP | `libSDL2_mixer` not installed |
| sdl2/test-sdl-net | SKIP | SKIP | `libSDL2_net` not installed |
| sdl2/test-sdl-ttf | SKIP | SKIP | `libSDL2_ttf` not installed |
| sdl3/test-sdl{,-image,-image-34,-mixer,-net,-ttf} | SKIP | SKIP | `libSDL3` not installed (`cannot find -lSDL3`) |
| lua/5.4, lua/5.5 | SKIP | SKIP | `vendor/lua/*/linux/*.a` are Git LFS pointers, not archives (`bad ar format` / `file format not recognized`) |
| commonmark/test_vendor_commonmark | SKIP | SKIP | test is `#+build windows` only |
| glfw/test_vendor_glfw | SKIP | SKIP | test is `#+build darwin, windows` |
| lz4/test_vendor_lz4 | SKIP | SKIP | test is `#+build windows` |
| OpenEXRCore/test_vendor_openexr | SKIP | SKIP | test is `#+build windows, darwin` |
| all.odin, all_lua54.odin, all_lua55.odin | SKIP | SKIP | aggregation entries with no `@(test)` procs; both compilers exit 1 with "no procedures with @(test) attribute found" in single-file mode |

SKIP means the failure is environmental (missing Linux library or asset) or the
file runs no tests on this platform; the oracle fails the same way.

## Bugs found

- Repeated blank imports were rejected: a file with
  `import _ "core:fmt"` / `import _ "core:os"` / `import _ "core:fmt"`
  (as in `tests/vendor/all.odin`) made odinc report
  `duplicate import alias '_'`, while the oracle accepts it - `_` binds no name
  and each import still loads its package. Fixed in
  `src/packages/packages.odin` (the first `_` registration is kept, later ones
  are ignored), regression `package_blank_imports` in `tests/e2e.sh`.

## Known limitation: compiler runtime builtins

The oracle links through clang, which implicitly adds libgcc. odinc's built-in
linker does not provide libgcc/compiler-rt builtins beyond the ones the Odin
runtime itself defines (`__udivti3`, `__extendhfsf2`, ...). A C archive that
references another one (gcc emits `__popcountdi2` for
`__builtin_popcount` on 64-bit values without POPCNT) therefore fails to link:

```
odinc: link error: undefined reference to '__popcountdi2'
```

Building the bundled C sources for the host ISA (`-mpopcnt` here,
`-march=native` also works) avoids the helper and is part of the recipe above.
