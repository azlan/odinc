package driver

import "core:fmt"
import "core:os"
import src "../source"
import "../diag"
import "../lexer"
import "../parser"
import "../ast"
import "../sema"
import "../checked"
import x64 "../backend/x64"
import elf "../object/elf"
import linker "../linker"

@(private)
report_diagnostics :: proc(file: ^src.File, diags: ^diag.List) {
	for item in diags.items {
		line, col := src.location(file, item.pos)
		fmt.eprintfln("%s:%d:%d: error: %s", file.path, line, col, item.message)
	}
}

// compile_and_link runs the frontend, chooses the built-in static linker for
// self-contained programs (no foreign declarations), and otherwise emits an
// ELF object and links it through the temporary system-ld path.
compile_and_link :: proc(src_path, text, out_path: string) -> bool {
	file: src.File
	src.file_init(&file, src_path, text)
	defer src.file_destroy(&file)

	diags: diag.List
	defer diag.destroy(&diags)

	tokens := lexer.lex_all(&file, &diags)
	defer delete(tokens)
	if len(diags.items) > 0 {
		report_diagnostics(&file, &diags)
		return false
	}

	ast_file, parsed := parser.parse(&file, tokens, &diags)
	if !parsed {
		report_diagnostics(&file, &diags)
		if len(diags.items) == 0 {
			fmt.eprintln("odinc: parse failed without a diagnostic")
		}
		return false
	}
	defer ast.destroy_file(ast_file)

	program, checked_ok := sema.check(ast_file, &diags)
	defer checked.destroy_program(&program)
	if !checked_ok {
		report_diagnostics(&file, &diags)
		if len(diags.items) == 0 {
			fmt.eprintln("odinc: semantic check failed without a diagnostic")
		}
		return false
	}

	has_foreign := false
	for &pd in program.procs {
		if pd.is_foreign {
			has_foreign = true
			break
		}
	}

	if !has_foreign {
		// Self-contained program: emit freestanding entry and use the built-in
		// static linker with no external tool invocation.
		module := x64.emit_module(&program, true)
		defer delete(module.text)
		defer delete(module.rodata)
		defer delete(module.data)
		defer delete(module.symbols)
		defer delete(module.relocations)

		image, link_err := linker.link_static(linker.Static_Image{
			text = module.text,
			rodata = module.rodata,
			data = module.data,
			entry_offset = module.entry_offset,
			relocations = module.relocations,
		})
		if link_err != .None {
			fmt.eprintfln("odinc: static link failed: %v", link_err)
			return false
		}
		defer delete(image)

		perms := os.Permissions_Read_All + os.Permissions_Write_All + os.Permissions_Execute_All
		if write_err := os.write_entire_file(out_path, image, perms); write_err != nil {
			fmt.eprintfln("odinc: could not write '%s': %v", out_path, write_err)
			return false
		}
		return true
	}

	// Program declares/uses foreign procedures: emit an ELF object and use the
	// temporary system linker path (CRT + libc).
	module := x64.emit_module(&program, false)
	defer delete(module.text)
	defer delete(module.rodata)
	defer delete(module.data)
	defer delete(module.symbols)
	defer delete(module.relocations)

	input := elf.Object_Input{
		text = module.text,
		rodata = module.rodata,
		data = module.data,
		bss_size = 0,
		symbols = module.symbols,
		relocations = module.relocations,
	}
	object, obj_err := elf.write_object(input)
	if obj_err != .None {
		fmt.eprintfln("odinc: could not write ELF object: %v", obj_err)
		return false
	}
	defer delete(object)

	object_path := fmt.aprintf("%s.odinc.o", out_path)
	defer delete(object_path)
	object_perms := os.Permissions_Read_All + os.Permissions_Write_All
	if write_err := os.write_entire_file(object_path, object, object_perms); write_err != nil {
		fmt.eprintfln("odinc: could not write '%s': %v", object_path, write_err)
		return false
	}

	link_ok := link_executable(object_path, out_path)
	os.remove(object_path)
	return link_ok
}

// link_executable links one odinc object with the system C runtime and libc using
// ld directly. This is the temporary link path until the built-in dynamic linker
// replaces it.
link_executable :: proc(object_path, out_path: string) -> bool {
	crt_dirs := [3]string{"/usr/lib64", "/usr/lib/x86_64-linux-gnu", "/usr/lib"}
	crt_dir := ""
	for dir in crt_dirs {
		p1 := fmt.aprintf("%s/crt1.o", dir)
		has1 := os.exists(p1)
		delete(p1)
		if !has1 {
			continue
		}
		p2 := fmt.aprintf("%s/crti.o", dir)
		has2 := os.exists(p2)
		delete(p2)
		p3 := fmt.aprintf("%s/crtn.o", dir)
		has3 := os.exists(p3)
		delete(p3)
		if has2 && has3 {
			crt_dir = dir
			break
		}
	}
	if crt_dir == "" {
		fmt.eprintln("odinc: could not locate crt1.o/crti.o/crtn.o for linking")
		return false
	}

	loader_candidates := [3]string{
		"/lib64/ld-linux-x86-64.so.2",
		"/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2",
		"/lib/ld-linux-x86-64.so.2",
	}
	loader := ""
	for candidate in loader_candidates {
		if os.exists(candidate) {
			loader = candidate
			break
		}
	}
	if loader == "" {
		fmt.eprintln("odinc: could not locate the x86-64 ELF dynamic loader")
		return false
	}

	crt1 := fmt.aprintf("%s/crt1.o", crt_dir)
	defer delete(crt1)
	crti := fmt.aprintf("%s/crti.o", crt_dir)
	defer delete(crti)
	crtn := fmt.aprintf("%s/crtn.o", crt_dir)
	defer delete(crtn)
	libdir := fmt.aprintf("-L%s", crt_dir)
	defer delete(libdir)

	command := []string{
		"ld", "-o", out_path,
		crt1, crti, object_path,
		libdir, "-lc", crtn,
		"--dynamic-linker", loader,
	}
	state, stdout, stderr, exec_err := os.process_exec(os.Process_Desc{command = command}, context.allocator)
	defer delete(stdout)
	defer delete(stderr)

	if exec_err != nil {
		fmt.eprintfln("odinc: could not run linker 'ld': %v", exec_err)
		return false
	}
	if !state.success || state.exit_code != 0 {
		fmt.eprintln("odinc: linking failed")
		if len(stderr) > 0 {
			fmt.eprintf("%s", string(stderr))
		}
		if len(stdout) > 0 {
			fmt.eprintf("%s", string(stdout))
		}
		return false
	}
	return true
}
