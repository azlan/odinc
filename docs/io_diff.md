# io/os file-operation differential sweep (`tools/io_diff_gen.py`)

A deterministic program generator plus differential harness for file and
stream operations in core:os, core:io and core:bufio. Each seed produces
exactly one Odin program (a local splitmix64 PRNG, independent of Python's
`random`) that runs inside a private directory passed as `argv[1]` and prints
only deterministic results: byte dumps, lengths, offsets, error names and
masked permission bits - never a path, inode or timestamp. Every run of a
program gets a fresh directory, so runs are independent.

## Usage

```sh
python3 tools/io_diff_gen.py --seed 7                        # print one program
python3 tools/io_diff_gen.py --seed 7 --out p.odin
python3 tools/io_diff_gen.py --sweep 0 --count 400 --jobs 2 \
    --odin-root /home/server/code/Odin \
    --oracle /home/server/code/Odin/odin                     # differential sweep
python3 tools/io_diff_gen.py --minimize p.odin               # ddmin a divergence
```

The sweep builds every program with `-backend:direct` and `-backend:ssa`
(`ODINC_NO_CACHE=1`, `-no-cache`, one build/run timeout each) and with
`--oracle` also with the official compiler; exit code and stdout of every
variant that builds must agree. A program no compiler accepts is reported
INVALID, never clean; a program odinc accepts but the oracle rejects is
reported REJECT. `--minimize` drops whole `// op` blocks while the direct/SSA
divergence persists.

## Shapes

Each program runs 6-9 operations chosen from:

- `write_entire_file` / `read_entire_file` on bytes and strings, with the
  default truncating write, `truncate=false` over a longer previous file, and
  an empty file;
- `open`/`create`/`close` plus `read` into fixed buffers with EOF;
- positional I/O: `write_at`, `read_at`, `file_size`;
- `seek` sequences mixing `.Start`, `.Current` and `.End`, negative offsets,
  seeks past the end, each followed by a small read;
- `truncate` shrinking and growing a file (read back both times);
- `stat`/`fstat` on files and directories: base name, size, type, mode masked
  to `0o777` after a fixed `change_mode`;
- `rename`/`remove` including removing a missing file;
- `make_directory`, `make_directory_all`, `make_directory` on an existing
  directory and on a regular file, `exists`/`is_dir`/`is_file`;
- `read_directory` (entries sorted by name; name, type and size printed) and
  `read_directory` on a regular file;
- error paths: open/stat/remove of a missing path, `create` inside a missing
  directory, `read` from a directory handle, `read_entire_file` of a
  directory, opening a `0o400` file for writing, `chmod` back;
- buffered readers (`read_string`, `read_byte`, `peek`, `discard`) and
  writers (`wprintln`, `wprintf`, raw `io.write`, explicit flushes) over
  files;
- scanners over files and strings, scanning lines and words;
- read loops with random short buffer sizes: every `(n, error)` step and the
  post-EOF read;
- `fmt.fprintln` of mixed values to a file handle, read back as bytes;
- `io.copy` between file streams;
- `io.read_full` / `io.read_at_least` over a file stream and over an
  `io.Limited_Reader`, including the `Unexpected_EOF` short case;
- append-mode handles (`seek(.End)` then write, position afterwards);
- `read` into `[]u8` (dynamic) and `[N]u8` arrays, `os.read_full`.

Errors are classified by variant, not message: `general:<member>`,
`io:<member>`, `alloc:<member>`, `platform:<errno>`, or `nil`.

## Notes on the core version

- This checkout's core:io has no `io.read_all`; the whole-stream helpers it
  provides are covered instead: `io.read_full`, `io.read_at_least`,
  `io.read_ptr`/`read_slice` through `os.read_full`, and `io.copy`.
- Generated programs never assign to a procedure parameter
  (`p = p[0:3]`): the reference rejects that ("Cannot assign to 'p' which is
  a procedure parameter"), odinc accepts it. That accept-direction gap is a
  front-end conformance item unrelated to file operations; the generator
  uses the portable `q := p[0:3]` form.
- A `cast(union)member` used to be rejected by odinc while the reference
  accepts it; it is fixed (sema constructs the union like an implicit
  conversion) and covered by the e2e twins `union_cast` / `union_cast_ssa`,
  so the error-name helper can go through the union directly.


## Results

The final sweep is **500 seeds (`0..499`), jobs 2, oracle `fbea30ba6`:
500 clean, 0 diverged, 0 invalid** (2026-12-24) - direct, SSA and the
reference agree on exit code and stdout for every seed. An earlier 430-seed
sweep (`0..29`, `30..429`) on the same generator revision family was also
fully clean.

| seed | minimized shape | root cause | fix |
|------|-----------------|------------|-----|
| probe (`read_full` through a `Limited_Reader`) | `io.read_full(lim, buf[:])` gave `[6, 5, 7]` instead of `[9, 8, 7]` on SSA | sema desugars a spread multi-return call into one statement per bound slot sharing the call node; the SSA lowering cleared its multi-result buffer cache at every statement boundary, so the second extract re-ran the call (the second read landed in the buffer again) | `src/ir/lower.odin`; e2e twins `spread_multi_call_once` |
| defer replay | `defer { v := use(inc()) }` reached from two exit paths re-used the first path's buffer under the direct backend | the direct emitter caches multi-result buffers per procedure and re-emits the same checked nodes for each replay | `src/backend/x64/module_emit.odin` `execute_defer` (fresh cache per replay); covered by the same e2e twins |
| `cast(os.Error)io_err` | odinc rejected a cast of an enum to a union having it as a variant | the cast path had no union construction (only `cast(any)` had one) | `src/sema/sema.odin`; e2e twins `union_cast` |

Not fixed (documented): the reference rejects assigning to a procedure
parameter (`p = p[0:3]`), odinc accepts it - an accept-direction front-end
conformance gap, unrelated to file operations; the generator emits the
portable shadowed-local form.
