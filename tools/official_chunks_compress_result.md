# compress: full chunked differential run

Demonstration of `tools/official_chunks.sh` on the official compress suite
(41 files, 284 tests), which is too long for the single-run harness timeout.
The suite was split into 16 count-balanced chunks (round-robin over the test
order, no timings), each built and run with the official compiler and with
odinc, then the per-chunk output was concatenated and diffed.

## Command

```sh
tools/official_chunks.sh --chunks 16 --jobs 2 \
    /home/server/code/Odin/tests/core/compress
```

Environment: oracle `odin dev-2026-12:210bf08f5` from
`/home/server/code/Odin`, odinc built from this worktree at `cd81e7b`
(`./build.sh`), Linux x86-64, 8 cores, two chunks at a time.

## Per-chunk result

`build` is the compiler exit status (cached = reused binary), `run` is the
test binary exit status (1 means some test in the chunk failed), and `match`
compares that chunk's stdout between the two compilers.

| chunk | oracle build/run | oracle | odinc build/run | odinc | match |
|-------|------------------|--------|-----------------|-------|-------|
| 1/16  | cached / 1       | 35 s   | ok / 1          | 71 s  | match |
| 2/16  | ok / 1           | 7 s    | ok / 1          | 14 s  | match |
| 3/16  | ok / 1           | 39 s   | ok / 1          | 67 s  | match |
| 4/16  | ok / 1           | 110 s  | ok / 1          | 166 s | match |
| 5/16  | ok / 0           | 65 s   | ok / 0          | 125 s | match |
| 6/16  | ok / 0           | 30 s   | ok / 0          | 55 s  | match |
| 7/16  | ok / 1           | 43 s   | ok / 1          | 88 s  | match |
| 8/16  | ok / 0           | 74 s   | ok / 0          | 149 s | match |
| 9/16  | ok / 1           | 37 s   | ok / 1          | 84 s  | match |
| 10/16 | ok / 1           | 13 s   | ok / 1          | 21 s  | match |
| 11/16 | ok / 1           | 22 s   | ok / 1          | 64 s  | match |
| 12/16 | ok / 1           | 11 s   | ok / 1          | 20 s  | match |
| 13/16 | ok / 1           | 11 s   | ok / 1          | 41 s  | match |
| 14/16 | ok / 1           | 88 s   | ok / 1          | 175 s | match |
| 15/16 | ok / 1           | 66 s   | ok / 1          | 91 s  | match |
| 16/16 | ok / 1           | 40 s   | ok / 1          | 75 s  | match |

## Diff summary

```
oracle: 16 chunks, 691 s wall, 20 failing tests
odinc:  16 chunks, 1306 s wall, 20 failing tests
diff: outputs identical across all chunks (0 diff lines)
compress CHUNKED PASS (16/16 chunks, total 1054 s)
```

- All 16 oracle chunk builds and all 16 odinc chunk builds succeeded.
- No chunk timed out (limit 2400 s each) and no binary crashed.
- `cmp oracle.all.out odinc.all.out` is byte-identical: every `FAILED n of m`
  and `FAILTEST` line agrees.
- The 20 failing tests are the same on both sides (the official suite itself
  does not fully pass in this environment): `test_which`, the xz tests
  (`test_xz_corpus`, `test_xz_concatenation`, `test_xz_encode_empty_matches_xz`,
  `test_xz_find_block`, `test_xz_index_agrees_with_decode`,
  `test_xz_index_matches_xz`, `test_xz_index_random_reads`, `test_xz_limits`,
  `test_xz_stream_corpus`, `test_xz_stream_limits`, `test_xz_truncated`,
  `test_xz_validates_before_allocating`), `deflate64_7zip_vector`,
  `implode_test_reference`, `legacy_stream_test_damaged`,
  `legacy_stream_test_reference`, `reduce_test_reference`,
  `shrink_test_reference`, `zip_deflate_test_reference`.
- odinc is ~1.9x the oracle's wall time over the same chunks (1306 s vs 691 s).

Artifacts (chunk sources, cached binaries, per-chunk out/err and `diff.txt`)
are in `/var/tmp/official_chunks/compress`; it is a scratch directory and is
not committed.
