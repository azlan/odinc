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

bench :: proc(m: Mode, file: ^source.File, iters: int) -> time.Duration {
	best := time.Duration(max(i64))
	for _ in 0 ..< iters {
		diags: diag.List
		start := time.tick_now()
		run_once(m, file, &diags)
		elapsed := time.tick_diff(start, time.tick_now())
		if elapsed < best {
			best = elapsed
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
	fmt.printf("%-14s %10s %10s %10s\n", "pipeline", "ms", "MB/s", "tokens")
	mb := f64(len(data)) / (1024.0 * 1024.0)

	modes := []Mode{.Lexer, .Lexer2, .Lexer_Adapter}
	results := make([]time.Duration, len(modes))
	defer delete(results)
	counts := make([]int, len(modes))
	defer delete(counts)
	for m, i in modes {
		diags: diag.List
		counts[i] = run_once(m, &file, &diags)
		diag.destroy(&diags)
		results[i] = bench(m, &file, iters)
	}

	// Report lexer2 relative to the other two, plus the adapter overhead.
	for m, i in modes {
		d := results[i]
		ms := time.duration_milliseconds(d)
		mbs := 0.0
		if d > 0 {
			mbs = mb / (f64(time.duration_nanoseconds(d)) / 1e9)
		}
		fmt.printf("%-14s %10.3f %10.1f %10d\n", mode_name(m), ms, mbs, counts[i])
	}
	base := results[0]
	for m, i in modes {
		if i == 0 {
			continue
		}
		rel := f64(results[i]) / f64(base) * 100.0
		fmt.printf("%-14s %.1f%% of lexer time\n", mode_name(m), rel)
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
