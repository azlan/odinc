// parser2 micro-benchmark: lexer2, parser2, and parsing+lowering a large file.
//
// Usage: parser2_bench [file] [--iters N] [--mode lex|parse|lower|full]
//
// The default corpus is src/sema/sema.odin (~1 MB). Run from the repository
// root (or pass a path). Times are the calling thread's CPU time, best and
// median of N iterations, so the numbers stay stable on a loaded machine.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:time"
import "core:sys/posix"

import "../../src/ast"
import "../../src/diag"
import "../../src/lexer2"
import "../../src/packages"
import "../../src/parser2"
import "../../src/source"

DEFAULT_FILE :: "src/sema/sema.odin"

// Allocation accounting: a thin wrapper over the ambient allocator used only
// by the --count mode, so a phase can be attributed its allocation traffic.
Alloc_Counts :: struct {
	allocs: int,
	bytes:  int,
	frees:  int,
	resizes: int,
	buckets: [16]int,
	base:   mem.Allocator,
}

count_allocator_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	c := cast(^Alloc_Counts)data
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		c.allocs += 1
		c.bytes += size
		b := 0
		for (1 << uint(b)) < size && b < len(c.buckets) - 1 {
			b += 1
		}
		c.buckets[b] += 1
	case .Free, .Free_All:
		c.frees += 1
	case .Resize, .Resize_Non_Zeroed:
		c.resizes += 1
		if size > old_size {
			c.bytes += size - old_size
		}
	case .Query_Features, .Query_Info:
	}
	return c.base.procedure(c.base.data, mode, size, alignment, old_memory, old_size, location)
}
DEFAULT_ITERS :: 20

// When set, lowered ASTs are not destroyed: separates lowering from teardown.
keep_ast: bool

// The parsed file reused by the lower-only mode.
p2_lower: ^parser2.File

Mode :: enum {
	Lex,
	Parse,
	Lower,
	Lower_Only,
	Full,
}

mode_name :: proc(m: Mode) -> string {
	switch m {
	case .Lex:
		return "lexer2"
	case .Parse:
		return "parse"
	case .Lower:
		return "parse+lower"
	case .Lower_Only:
		return "lower only"
	case .Full:
		return "parse+lower+meta"
	}
	return "?"
}

cpu_now :: proc() -> time.Duration {
	ts: posix.timespec
	posix.clock_gettime(.THREAD_CPUTIME_ID, &ts)
	return time.Duration(ts.tv_sec) * time.Second + time.Duration(ts.tv_nsec)
}

// defined_names mirrors the driver's per-file name environment for lowering.
Name_Env :: struct {
	defined: map[string]bool,
	types:   map[string]bool,
	values:  map[string]bool,
}

name_env_make :: proc(text: string) -> Name_Env {
	env: Name_Env
	env.defined = make(map[string]bool)
	env.types = make(map[string]bool)
	env.values = make(map[string]bool)
	names := make([dynamic]string)
	tnames := make([dynamic]string)
	vnames := make([dynamic]string)
	imports := make([dynamic]packages.Scanned_Import)
	packages.scan_source_meta(text, &names, &tnames, &vnames, &imports)
	for n in names {
		env.defined[n] = true
	}
	for n in tnames {
		env.types[n] = true
	}
	for n in vnames {
		env.values[n] = true
	}
	delete(names)
	delete(tnames)
	delete(vnames)
	delete(imports)
	return env
}

name_env_destroy :: proc(env: ^Name_Env) {
	delete(env.defined)
	delete(env.types)
	delete(env.values)
	env^ = {}
}

// run_once executes one iteration of the selected mode. Tokens are reused
// across iterations for .Parse; every other mode is self-contained.
run_once :: proc(m: Mode, file: ^source.File, tokens: ^[]lexer2.Token, env: ^Name_Env) {
	diags: diag.List
	defer diag.destroy(&diags)
	switch m {
	case .Lex:
		ts := lexer2.lex_all(file, &diags)
		delete(ts)
	case .Parse:
		p2, ok := parser2.parse_official(file, tokens^, &diags)
		if ok {
			parser2.destroy_file(&p2)
		}
	case .Lower_Only:
		ast_file, lower_ok := parser2.lower_file(&p2_lower^, file, &diags, env.defined, 0, env.types, env.values)
		if !lower_ok {
			fmt.eprintln("lower failed")
		}
		if lower_ok && ast_file != nil && !keep_ast {
			ast.destroy_file(ast_file)
		}
	case .Lower, .Full:
		ts := lexer2.lex_all(file, &diags)
		defer delete(ts)
		p2, ok := parser2.parse_official(file, ts, &diags)
		if !ok {
			return
		}
		ast_file, lower_ok := parser2.lower_file(&p2, file, &diags, env.defined, 0, env.types, env.values)
		if lower_ok && ast_file != nil && !keep_ast {
			ast.destroy_file(ast_file)
		}
		parser2.destroy_file(&p2)
	}
}

bench :: proc(m: Mode, file: ^source.File, tokens: ^[]lexer2.Token, env: ^Name_Env, iters: int) {
	samples := make([]time.Duration, iters)
	defer delete(samples)
	for i in 0 ..< iters {
		start := cpu_now()
		run_once(m, file, tokens, env)
		samples[i] = cpu_now() - start
	}
	slice.sort(samples)
	best := samples[0]
	median := samples[len(samples) / 2]
	fmt.printf("%-16s best %8.3f ms   median %8.3f ms\n", mode_name(m), f64(best) / f64(time.Millisecond), f64(median) / f64(time.Millisecond))
}

main :: proc() {
	path := DEFAULT_FILE
	iters := DEFAULT_ITERS
	mode := Mode.Full
	count := false
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch a {
		case "--iters":
			i += 1
			if i < len(args) {
				if n, ok := parse_int(args[i]); ok {
					iters = n
				}
			}
		case "--count":
			count = true
		case "--keep-ast":
			keep_ast = true
		case "--mode":
			i += 1
			if i < len(args) {
				switch args[i] {
				case "lex":
					mode = .Lex
				case "parse":
					mode = .Parse
				case "lower":
					mode = .Lower
				case "loweronly":
					mode = .Lower_Only
				case "full":
					mode = .Full
				}
			}
		case:
			path = a
		}
	}

	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {
		fmt.eprintfln("cannot read %s", path)
		os.exit(1)
	}
	defer delete(data)

	file: source.File
	source.file_init(&file, path, string(data))
	defer source.file_destroy(&file)

	env := name_env_make(file.text)
	defer name_env_destroy(&env)

	// For .Parse, lex once and reuse the token stream across iterations.
	token_holder := new([]lexer2.Token)
	defer {
		if token_holder^ != nil {
			delete(token_holder^)
		}
		free(token_holder)
	}
	if mode == .Parse {
		diags: diag.List
		defer diag.destroy(&diags)
		token_holder^ = lexer2.lex_all(&file, &diags)
	}

	// One warm-up parse also yields the token/node counts for the header.
	diags: diag.List
	tokens := lexer2.lex_all(&file, &diags)
	p2, p2_ok := parser2.parse_official(&file, tokens, &diags)
	nodes := 0
	if p2_ok {
		for chunk in p2.node_chunks {
			nodes += len(chunk)
		}
		parser2.destroy_file(&p2)
	}
	delete(tokens)
	diag.destroy(&diags)

	fmt.printf("%s (%d bytes, %d nodes of %d bytes), %d iterations\n", path, len(data), nodes, size_of(parser2.Node), iters)
	if mode == .Lower_Only {
		diags: diag.List
		tokens := lexer2.lex_all(&file, &diags)
		parsed, ok := parser2.parse_official(&file, tokens, &diags)
		delete(tokens)
		diag.destroy(&diags)
		if !ok {
			fmt.eprintln("parse failed")
			os.exit(1)
		}
		p2_lower = new(parser2.File)
		p2_lower^ = parsed
	}
	if count {
		counts: Alloc_Counts
		counts.base = context.allocator
		context.allocator = mem.Allocator{procedure = count_allocator_proc, data = &counts}
		run_once(mode, &file, token_holder, &env)
		context.allocator = counts.base
		fmt.printf("allocs %d (%d KiB), frees %d, resizes %d\n", counts.allocs, counts.bytes / 1024, counts.frees, counts.resizes)
		for n, b in counts.buckets {
			if n > 0 {
				fmt.printf("  <=%d B: %d\n", 1 << uint(b), n)
			}
		}
		return
	}
	bench(mode, &file, token_holder, &env, iters)
}

// parse_int is a small decimal parser: the bench runs before any package
// helper could be trusted to exist.
parse_int :: proc(s: string) -> (int, bool) {
	n := 0
	if len(s) == 0 {
		return 0, false
	}
	for c in s {
		if c < '0' || c > '9' {
			return 0, false
		}
		n = n * 10 + int(c - '0')
	}
	return n, true
}
