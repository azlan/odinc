// Lexer micro-benchmark: production lexer vs lexer2 vs lexer+adapter.
//
// Usage: lexer_bench [file] [--iters N]
//
// The default corpus is src/sema/sema.odin (~1 MB), lexed as-is: all three
// pipelines run over the same file.text. Best-of-N wall time is reported, along
// with MB/s. Run from the repository root (or pass a path).
package main

import "core:fmt"
import "core:os"
import "core:time"
import "core:sys/posix"

import "../../src/diag"
import "../../src/lexer"
import "../../src/lexer2"
import "../../src/parser2"
import "../../src/source"

DEFAULT_FILE :: "src/sema/sema.odin"
DEFAULT_ITERS :: 20

Mode :: enum {
	Lexer,
	Lexer2,
	Lexer_Adapter,
}

mode_name :: proc(m: Mode) -> string {
	switch m {
	case .Lexer:
		return "lexer"
	case .Lexer2:
		return "lexer2"
	case .Lexer_Adapter:
		return "lexer+adapter"
	}
	return "?"
}

run_once :: proc(m: Mode, file: ^source.File, diags: ^diag.List) -> int {
	switch m {
	case .Lexer:
		tokens := lexer.lex_all(file, diags)
		n := len(tokens)
		delete(tokens)
		return n
	case .Lexer2:
		tokens := lexer2.lex_all(file, diags)
		n := len(tokens)
		delete(tokens)
		return n
	case .Lexer_Adapter:
		tokens := lexer.lex_all(file, diags)
		adapted := parser2.adapt_tokens(file, tokens)
		n := len(adapted)
		delete(adapted)
		delete(tokens)
		return n
	}
	return 0
}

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

bench :: proc(m: Mode, file: ^source.File, iters: int) -> Run_Time {
	best := Run_Time{wall = time.Duration(max(i64)), cpu = time.Duration(max(i64))}
	for _ in 0 ..< iters {
		diags: diag.List
		c0 := cpu_now()
		w0 := time.tick_now()
		run_once(m, file, &diags)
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
	return best
}

main :: proc() {
	path := DEFAULT_FILE
	iters := DEFAULT_ITERS
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "--iters":
			if i + 1 >= len(args) {
				fmt.eprintln("lexer_bench: --iters needs a value")
				os.exit(2)
			}
			i += 1
			v, ok := parse_int(args[i])
			if !ok || v <= 0 {
				fmt.eprintln("lexer_bench: invalid --iters value")
				os.exit(2)
			}
			iters = v
		case:
			path = args[i]
		}
	}

	data, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		fmt.eprintfln("lexer_bench: cannot read %s", path)
		os.exit(1)
	}
	defer delete(data)

	file: source.File
	source.file_init(&file, path, string(data))
	defer source.file_destroy(&file)

	fmt.printf("corpus: %s (%d bytes), best of %d\n", path, len(data), iters)
	fmt.printf("%-14s %10s %10s %10s %10s\n", "pipeline", "wall ms", "cpu ms", "MB/s", "tokens")
	mb := f64(len(data)) / (1024.0 * 1024.0)

	modes := []Mode{.Lexer, .Lexer2, .Lexer_Adapter}
	results := make([]Run_Time, len(modes))
	defer delete(results)
	counts := make([]int, len(modes))
	defer delete(counts)
	for m, i in modes {
		diags: diag.List
		counts[i] = run_once(m, &file, &diags)
		diag.destroy(&diags)
		results[i] = bench(m, &file, iters)
	}

	// MB/s is based on CPU time: this machine is shared, so wall clock varies.
	for m, i in modes {
		d := results[i]
		mbs := 0.0
		if d.cpu > 0 {
			mbs = mb / (f64(time.duration_nanoseconds(d.cpu)) / 1e9)
		}
		fmt.printf("%-14s %10.3f %10.3f %10.1f %10d\n",
			mode_name(m), time.duration_milliseconds(d.wall),
			time.duration_milliseconds(d.cpu), mbs, counts[i])
	}
	base := results[0].cpu
	for m, i in modes {
		if i == 0 {
			continue
		}
		rel := f64(results[i].cpu) / f64(base) * 100.0
		fmt.printf("%-14s %.1f%% of lexer CPU time\n", mode_name(m), rel)
	}
}

// parse_int is a tiny decimal parser so the benchmark has no strconv import.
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
