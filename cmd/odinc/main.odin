package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:sys/linux"
import "../../src/driver"
import ir "../../src/ir"
import "core:strings"
import "../../src/packages"
import "../../src/sandbox"
import "../../src/spike"
import x64 "../../src/backend/x64"

VERSION :: "0.0.0-dev"

foreign import libc "system:c"
foreign libc {
	system :: proc(cmd: cstring) -> i32 ---
}

// default_out_name mirrors Odin's default output naming: a single-file build is
// named after the file stem (hello.odin -> hello) in the current directory, a
// directory entry after the package directory (the official build_project_name),
// and ".bin" is appended when that name is already a directory.
default_out_name :: proc(src_path: string) -> string {
	name := filepath.base(src_path)
	if os.is_directory(src_path) {
		// ".", ".." and trailing separators: base of the resolved directory.
		if abs, abs_err := os.get_absolute_path(src_path, context.allocator); abs_err == nil && abs != "" {
			name = filepath.base(abs)
		}
		if os.is_directory(name) {
			return strings.concatenate({name, ".bin"}, context.allocator)
		}
		return strings.clone(name, context.allocator)
	}
	if strings.has_suffix(name, ".odin") {
		name = name[:len(name)-5]
	}
	if !strings.contains_rune(name, '.') && os.is_directory(name) {
		return strings.concatenate({name, ".bin"}, context.allocator)
	}
	return name
}

// apply_lazy_bodies_arg consumes "-lazy-bodies:on|off": defer procedure bodies
// the checker may never reach to on-demand parsing (both frontends).
apply_lazy_bodies_arg :: proc(arg: string) -> bool {
	if !strings.has_prefix(arg, "-lazy-bodies:") {
		return false
	}
	name := arg[len("-lazy-bodies:"):]
	switch name {
	case "on", "true", "yes":
		driver.set_lazy_bodies(true)
	case "off", "false", "no":
		driver.set_lazy_bodies(false)
	case:
		fmt.eprintfln("odinc: unknown lazy-bodies value %q (expected on or off)", name)
		os.exit(2)
	}
	return true
}

// apply_define_arg consumes "-define:NAME=VALUE": the value stays textual and
// is interpreted against each `#config(NAME, default)` default's type. Bool,
// integer and string values are all supported.
apply_define_arg :: proc(arg: string) -> bool {
	if !strings.has_prefix(arg, "-define:") {
		return false
	}
	rest := arg[len("-define:"):]
	eq := strings.index_byte(rest, '=')
	if eq <= 0 {
		fmt.eprintfln("odinc: expected -define:NAME=VALUE, got %q", arg)
		os.exit(2)
	}
	driver.add_define(rest[:eq], rest[eq + 1:])
	return true
}

// apply_int_div_zero_arg consumes
// "-integer-division-by-zero:trap|zero|self|all-bits": the defined result of
// an integer division or modulo by zero (see checked.Int_Div_Zero_Mode).
apply_int_div_zero_arg :: proc(arg: string) -> bool {
	prefix :: "-integer-division-by-zero:"
	if !strings.has_prefix(arg, prefix) {
		return false
	}
	if !driver.set_int_div_zero_mode(arg[len(prefix):]) {
		fmt.eprintln("odinc: -integer-division-by-zero options are 'trap', 'zero', 'self', and 'all-bits'")
		os.exit(2)
	}
	return true
}

// apply_noop_arg accepts official CLI flags that do not change what odinc
// produces: style diagnostics it does not model, the unused-defineables
// warning (odinc never warns about them), microarchitecture selection (odinc
// targets the host x86-64 baseline), and -use-separate-modules (odinc always
// compiles one program whose non-exported symbols stay private to each module;
// see docs/shared_library_output.md). -no-bounds-check is functional (every
// procedure is marked #no_bounds_check); -debug and -o:<level> are accepted
// and ignored (odinc emits no debug info and has no optimization levels).
// -vet is no-op except for the deprecated core: import spelling, the one vet
// check the package loader models (it becomes an error like the official).
apply_noop_arg :: proc(arg: string) -> bool {
	switch arg {
	case "-vet":
		packages.set_vet_deprecated(true)
		return true
	case "-strict-style", "-ignore-unused-defineables", "-use-separate-modules", "-debug":
		return true
	case "-no-rpath":
		driver.set_no_rpath(true)
		return true
	case "-no-bounds-check":
		driver.set_no_bounds_check(true)
		return true
	}
	if strings.has_prefix(arg, "-microarch:") || strings.has_prefix(arg, "-o:") {
		return true
	}
	return false
}

// apply_build_mode_arg consumes "-build-mode:<mode>": the official "dll",
// "shared" and "dynamic" spellings all select shared-library output, and
// "test" selects test-mode compilation (ODIN_TEST plus the testing runner as
// entry point; `odin test` additionally runs the result). test_mode is sticky:
// the `test` command is already in test mode and stays there.
apply_build_mode_arg :: proc(arg: string, test_mode: ^bool) -> bool {
	prefix :: "-build-mode:"
	if !strings.has_prefix(arg, prefix) {
		return false
	}
	switch arg[len(prefix):] {
	case "exe", "executable":
		driver.set_build_mode(.Executable)
	case "dll", "shared", "dynamic":
		driver.set_build_mode(.Dynamic_Library)
	case "test":
		driver.set_build_mode(.Executable)
		test_mode^ = true
	case:
		fmt.eprintfln("odinc: unsupported build mode %q (supported: exe, dll, test)", arg[len(prefix):])
		os.exit(2)
	}
	return true
}

// apply_sandbox_arg consumes the path-confinement flags:
// -sandbox-root:<dir> (repeatable) and -collection:<name>=<dir> (repeatable).
// -no-entry-point only tells the official driver not to require a main
// procedure; odinc's check never requires one, so it is a no-op.
apply_sandbox_arg :: proc(arg: string) -> bool {
	if strings.has_prefix(arg, "-sandbox-root:") {
		dir := arg[len("-sandbox-root:"):]
		if dir == "" {
			fmt.eprintln("-sandbox-root expects a directory")
			os.exit(2)
		}
		if !sandbox.add_sandbox_root(dir) {
			fmt.eprintfln("-sandbox-root must be a directory, got '%s'", dir)
			os.exit(2)
		}
		return true
	}
	if strings.has_prefix(arg, "-collection:") {
		rest := arg[len("-collection:"):]
		eq := strings.index_byte(rest, '=')
		if eq <= 0 {
			fmt.eprintln("-collection expects name=directory")
			os.exit(2)
		}
		name := rest[:eq]
		dir := rest[eq + 1:]
		if !sandbox.add_collection(name, dir) {
			fmt.eprintfln("Library collection '%s' path must be a directory, got '%s'", name, dir)
			os.exit(2)
		}
		return true
	}
	if arg == "-no-entry-point" {
		driver.set_no_entry_point(true)
		return true
	}
	return false
}

apply_env :: proc() {
	if v, ok := os.lookup_env("ODINC_LAZY_BODIES", context.allocator); ok && v != "" {
		switch v {
		case "on", "1", "true", "yes":
			driver.set_lazy_bodies(true)
		case "off", "0", "false", "no":
			driver.set_lazy_bodies(false)
		}
	}
}

print_usage :: proc() {
	fmt.println("odinc", VERSION)
	fmt.println("usage:")
	fmt.println("  odinc version")
	fmt.println("  odinc help")
	fmt.println("  odinc build <file.odin|package-dir> [-o <path>] [-build-mode:exe|dll|test] [-show-timings] [-no-cache] [-backend:ssa|direct|llvm] [-emit-llvm] [-ssa-regalloc:linear|spill] [-ssa-passes:basic|off] [-lazy-bodies:on|off]")
	fmt.println("  odinc check <file.odin|package-dir> [-show-timings]")
	fmt.println("  odinc test <file.odin|package-dir> [-o <path>] [-show-timings] [-no-cache] [-backend:ssa|direct|llvm] [-emit-llvm] [-ssa-regalloc:linear|spill] [-ssa-passes:basic|off]")
	fmt.println("  odinc _spike -o <path>    build the temporary raw-syscall backend spike")
}

// parse_backend consumes "-backend:direct" / "-backend:ssa" and reports
// whether the argument was one of them.
parse_backend :: proc(arg: string, backend: ^x64.Backend) -> bool {
	if arg == "-backend:ssa" {
		backend^ = .SSA
		return true
	}
	if arg == "-backend:direct" {
		backend^ = .Direct
		return true
	}
	return false
}

// default_backend lets the e2e runner select a backend through the
// environment (ODINC_BACKEND=ssa); the CLI flag overrides it.
default_backend :: proc() -> x64.Backend {
	value, ok := os.lookup_env("ODINC_BACKEND", context.allocator)
	if ok && value == "ssa" {
		return .SSA
	}
	return .Direct
}

// parse_regalloc consumes "-ssa-regalloc:linear" / "-ssa-regalloc:spill".
parse_regalloc :: proc(arg: string, mode: ^x64.Regalloc_Mode) -> bool {
	if arg == "-ssa-regalloc:linear" {
		mode^ = .Linear
		return true
	}
	if arg == "-ssa-regalloc:spill" {
		mode^ = .Spill
		return true
	}
	return false
}

// parse_passes consumes "-ssa-passes:basic" / "-ssa-passes:off": the IR
// optimization pipeline (mem2reg + simplification) or the pre-pass reference
// mode used for differential testing.
parse_passes :: proc(arg: string, mode: ^ir.Pass_Mode) -> bool {
	if arg == "-ssa-passes:basic" {
		mode^ = .Basic
		return true
	}
	if arg == "-ssa-passes:off" {
		mode^ = .Off
		return true
	}
	return false
}

// default_passes lets the test runner disable the IR passes through the
// environment (ODINC_SSA_PASSES=off); the CLI flag overrides it.
default_passes :: proc() -> ir.Pass_Mode {
	value, ok := os.lookup_env("ODINC_SSA_PASSES", context.allocator)
	if ok && value == "off" {
		return .Off
	}
	return .Basic
}

// default_regalloc lets the test runner choose the allocator through the
// environment (ODINC_SSA_REGALLOC=spill); the CLI flag overrides it.
default_regalloc :: proc() -> x64.Regalloc_Mode {
	value, ok := os.lookup_env("ODINC_SSA_REGALLOC", context.allocator)
	if ok && value == "spill" {
		return .Spill
	}
	return .Linear
}

main :: proc() {
	// The checker's call/instantiation recursion uses very large frames;
	// give the process a deep stack so self-hosting large sources is safe.
	when ODIN_OS == .Linux {
		rl := linux.RLimit{cur = 256 * 1024 * 1024, max = 256 * 1024 * 1024}
		_ = linux.setrlimit(.STACK, &rl)
	}
	args := os.args
	// Deferred procedure bodies are on by default: the checker only needs the
	// bodies of reachable procedures, and parsing the rest up front is the
	// largest remaining cost of a check. ODINC_LAZY_BODIES=off or
	// -lazy-bodies:off restores the eager parse.
	driver.set_lazy_bodies(true)
	apply_env()
	if len(args) < 2 {
		print_usage()
		os.exit(2)
	}

	switch args[1] {
	case "version", "--version":
		fmt.println("odinc", VERSION)

	case "help", "-h", "--help":
		print_usage()

	case "build":
		src_path := ""
		out_path := ""
		show_timings := false
		no_cache := false
		test_mode := false
		backend := default_backend()
		regalloc := default_regalloc()
		passes := default_passes()
		llvm_mode := driver.Llvm_Mode.Off
		i := 2
		for i < len(args) {
			arg := args[i]
			if arg == "-o" {
				if i + 1 >= len(args) {
					fmt.eprintln("odinc: expected a path after '-o'")
					os.exit(2)
				}
				out_path = args[i + 1]
				i += 2
			} else if strings.has_prefix(arg, "-out:") {
				out_path = arg[len("-out:"):]
				i += 1
			} else if arg == "-show-timings" {
				show_timings = true
				i += 1
			} else if arg == "-no-cache" {
				no_cache = true
				i += 1
			} else if arg == "-emit-llvm" {
				llvm_mode = .Dump
				i += 1
			} else if arg == "-backend:llvm" {
				llvm_mode = .Compile
				i += 1
			} else if parse_backend(arg, &backend) {
				llvm_mode = .Off
				i += 1
			} else if parse_regalloc(arg, &regalloc) {
				i += 1
			} else if parse_passes(arg, &passes) {
				i += 1
			} else if apply_lazy_bodies_arg(arg) {
				i += 1
			} else if apply_define_arg(arg) {
				i += 1
			} else if apply_int_div_zero_arg(arg) {
				i += 1
			} else if apply_noop_arg(arg) {
				i += 1
			} else if apply_build_mode_arg(arg, &test_mode) {
				i += 1
			} else if apply_sandbox_arg(arg) {
				i += 1
			} else if arg == "-file" {
				// A file argument is always a self-contained package in odinc,
				// so the official flag is accepted as a no-op.
				i += 1
			} else if len(arg) > 0 && arg[0] == '-' {
				fmt.eprintfln("odinc: unknown option %q", arg)
				os.exit(2)
			} else {
				if src_path != "" {
					fmt.eprintln("odinc: multiple input files are not supported yet")
					os.exit(2)
				}
				src_path = arg
				i += 1
			}
		}
		sandbox.register_collection_roots()
		if src_path == "" {
			fmt.eprintln("odinc: no input file")
			os.exit(2)
		}
		if out_path == "" {
			out_path = default_out_name(src_path)
		}

		if !driver.compile_and_link(src_path, out_path, test_mode, show_timings, !no_cache, backend, regalloc, passes, llvm_mode) {
			os.exit(1)
		}

	case "test":
		src_path := ""
		out_path := ""
		keep_exec := false
		show_timings := false
		no_cache := false
		test_mode := true
		backend := default_backend()
		regalloc := default_regalloc()
		passes := default_passes()
		llvm_mode := driver.Llvm_Mode.Off
		i := 2
		for i < len(args) {
			arg := args[i]
			if arg == "-o" {
				if i + 1 >= len(args) {
					fmt.eprintln("odinc: expected a path after '-o'")
					os.exit(2)
				}
				out_path = args[i + 1]
				i += 2
			} else if strings.has_prefix(arg, "-out:") {
				out_path = arg[len("-out:"):]
				i += 1
			} else if arg == "-show-timings" {
				show_timings = true
				i += 1
			} else if arg == "-no-cache" {
				no_cache = true
				i += 1
			} else if arg == "-emit-llvm" {
				llvm_mode = .Dump
				i += 1
			} else if arg == "-backend:llvm" {
				llvm_mode = .Compile
				i += 1
			} else if parse_backend(arg, &backend) {
				llvm_mode = .Off
				i += 1
			} else if parse_regalloc(arg, &regalloc) {
				i += 1
			} else if parse_passes(arg, &passes) {
				i += 1
			} else if apply_lazy_bodies_arg(arg) {
				i += 1
			} else if apply_define_arg(arg) {
				i += 1
			} else if apply_int_div_zero_arg(arg) {
				i += 1
			} else if apply_noop_arg(arg) {
				i += 1
			} else if apply_sandbox_arg(arg) {
				i += 1
			} else if apply_build_mode_arg(arg, &test_mode) {
				i += 1
			} else if arg == "-keep-executable" {
				keep_exec = true
				i += 1
			} else if arg == "-file" {
				// A file argument is always a self-contained package in odinc,
				// so the official flag is accepted as a no-op.
				i += 1
			} else if len(arg) > 0 && arg[0] == '-' {
				fmt.eprintfln("odinc: unknown option %q", arg)
				os.exit(2)
			} else {
				if src_path != "" {
					fmt.eprintln("odinc: multiple input files are not supported yet")
					os.exit(2)
				}
				src_path = arg
				i += 1
			}
		}
		sandbox.register_collection_roots()
		if src_path == "" {
			fmt.eprintln("odinc: no input file")
			os.exit(2)
		}
		if out_path == "" {
			out_path = default_out_name(src_path)
		}
		if !driver.compile_and_link(src_path, out_path, test_mode, show_timings, !no_cache, backend, regalloc, passes, llvm_mode) {
			os.exit(1)
		}
		{
			// A bare relative output name has no slash, so `sh -c "name"` would
			// search PATH instead of the current directory (exit 127). Anchor it
			// with "./" so the freshly built binary is actually launched.
			cmd_text: string
			if strings.contains_rune(out_path, '/') {
				cmd_text = fmt.aprintf("\"%s\"", out_path)
			} else {
				cmd_text = fmt.aprintf("\"./%s\"", out_path)
			}
			defer delete(cmd_text)
			c_cmd := strings.clone_to_cstring(cmd_text)
			status := system(c_cmd)
			if !keep_exec {
				_ = os.remove(out_path)
			}
			if status != 0 {
				// system() returns a raw wait status, not an exit code: a
				// signal death (the test binary crashes and the shell
				// re-raises the signal) has the signal in the low 7 bits and
				// a zero high byte, so `status >> 8` alone would report 0.
				wait_status := u32(status)
				if linux.WIFSIGNALED(wait_status) {
					sig := linux.WTERMSIG(wait_status)
					fmt.eprintfln("odinc: test binary terminated by signal %d (%v)", sig, linux.Signal(sig))
					// Shells report a signal death as 128+signal; do the same.
					os.exit(128 + int(sig))
				}
				if linux.WIFEXITED(wait_status) {
					os.exit(int(linux.WEXITSTATUS(wait_status)))
				}
				os.exit(1)
			}
		}

	case "check":
		src_path := ""
		show_timings := false
		test_mode := false
		i := 2
		for i < len(args) {
			arg := args[i]
			if arg == "-show-timings" {
				show_timings = true
				i += 1
			} else if apply_lazy_bodies_arg(arg) {
				i += 1
			} else if apply_define_arg(arg) {
				i += 1
			} else if apply_int_div_zero_arg(arg) {
				i += 1
			} else if apply_noop_arg(arg) {
				i += 1
			} else if apply_sandbox_arg(arg) {
				i += 1
			} else if apply_build_mode_arg(arg, &test_mode) {
				i += 1
			} else if arg == "-file" {
				// A file argument is always a self-contained package in odinc,
				// so the official flag is accepted as a no-op.
				i += 1
			} else if len(arg) > 0 && arg[0] == '-' {
				fmt.eprintfln("odinc: unknown option %q", arg)
				os.exit(2)
			} else if src_path == "" {
				src_path = arg
				i += 1
			} else {
				fmt.eprintln("odinc: multiple input files are not supported yet")
				os.exit(2)
			}
		}
		sandbox.register_collection_roots()
		if src_path == "" {
			fmt.eprintln("odinc: usage: odinc check <file.odin>")
			os.exit(2)
		}
		if !driver.check_file(src_path, show_timings) {
			os.exit(1)
		}

	case "_spike":
		if len(args) != 4 || args[2] != "-o" {
			fmt.eprintln("odinc: usage: odinc _spike -o <path>")
			os.exit(2)
		}
		out_path := args[3]

		data, err := spike.build_ok_and_exit()
		if err != .None {
			fmt.eprintfln("odinc: failed to build spike image: %v", err)
			os.exit(1)
		}
		defer delete(data)

		perms := os.Permissions_Read_All + os.Permissions_Write_All + os.Permissions_Execute_All
		write_err := os.write_entire_file(out_path, data, perms)
		if write_err != nil {
			fmt.eprintfln("odinc: could not write '%s': %v", out_path, write_err)
			os.exit(1)
		}

	case:
		fmt.eprintfln("odinc: unknown command %q", args[1])
		print_usage()
		os.exit(2)
	}
}
