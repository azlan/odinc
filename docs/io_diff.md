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

## Results

See the table below for divergences found and their status.
