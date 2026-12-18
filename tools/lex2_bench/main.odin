// lexer2-only micro-benchmark, for instruction-count profiling with perf.
//
// Usage: lex2_bench [file] [--iters N]
//
// Unlike tools/lexer_bench this runs only the lexer2 pipeline, so
// `perf stat -e instructions:u` over the whole process attributes (almost)
// everything to lexing. Best-of-N wall/CPU time is reported.
package main

import "core:fmt"
import "core:os"
import "core:time"
import "core:sys/posix"

import "../../src/diag"
import "../../src/lexer2"
import "../../src/source"

DEFAULT_FILE :: "src/sema/sema.odin"
DEFAULT_ITERS :: 20

// cpu_now is the calling thread's CPU time: stable under load from other
// processes, unlike wall clock.
cpu_now :: proc() -> time.Duration {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return time.Duration(ts.tv_sec) * time.Second + time.Duration(ts.tv_nsec)
}

Run_Time :: struct {
	wall: time.Duration,
	cpu:  time.Duration,
}

run_once :: proc(file: ^source.File, diags: ^diag.List) -> int {
	tokens := lexer2.lex_all(file, diags)
	n := len(tokens)
	delete(tokens)
	return n
}

bench :: proc(file: ^source.File, iters: int) -> (best: Run_Time, tokens: int) {
	best = Run_Time{wall = time.Duration(max(i64)), cpu = time.Duration(max(i64))}
	for _ in 0 ..< iters {
		diags: diag.List
		c0 := cpu_now()
		w0 := time.tick_now()
		tokens = run_once(file, &diags)
		w1 := time.tick_now()
		c1 := cpu_now()
		wall := time.tick_diff(w0, w1)
		cpu := c1 - c0
		if wall < best.wall {
			best.wall = wall
		}
		if cpu < best.cpu {
			best.cpu = cpu
		}
		diag.destroy(&diags)
	}
	return
}

parse_int :: proc(s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	v := 0
	for c in s {
		if c < '0' || c > '9' {
			return 0, false
		}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

main :: proc() {
	path := DEFAULT_FILE
	iters := DEFAULT_ITERS
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--iters":
			if i + 1 >= len(args) {
				fmt.eprintln("lex2_bench: --iters needs a value")
				os.exit(2)
			}
			i += 1
			v, ok := parse_int(args[i])
			if !ok || v <= 0 {
				fmt.eprintln("lex2_bench: invalid --iters value")
				os.exit(2)
			}
			iters = v
		case:
			path = args[i]
		}
	}

	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("lex2_bench: cannot read %s", path)
		os.exit(1)
	}
	defer delete(data)

	file: source.File
	source.file_init(&file, path, string(data))
	defer source.file_destroy(&file)

	res, tokens := bench(&file, iters)
	mb := f64(len(data)) / (1024.0 * 1024.0)
	mbs := mb / (f64(time.duration_nanoseconds(res.cpu)) / 1e9)
	fmt.printf("lexer2 %s (%d bytes, %d iters): wall %.3f ms cpu %.3f ms %.1f MB/s %d tokens\n",
		path, len(data), iters, time.duration_milliseconds(res.wall),
		time.duration_milliseconds(res.cpu), mbs, tokens)
}
