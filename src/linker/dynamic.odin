package linker

import "../object/elf"
import "core:fmt"
import "core:os"
import "base:runtime"
import "core:slice"
import "core:time"

// Built-in dynamic ELF linker for Linux x86-64 using the system dynamic loader
// and libc. Produces an ET_EXEC image with PT_INTERP, PT_DYNAMIC, a SysV hash
// table, PLT/GOT slots with eager JUMP_SLOT relocations, and a _start stub that
// enters libc via __libc_start_main.
//
// With `shared = true` it produces an ET_DYN shared library instead
// (-build-mode:dll): no interpreter or start stub, DT_INIT pointing at the
// library initializer, the program's @(export) symbols in .dynsym, and
// R_X86_64_RELATIVE relocations for every absolute address the image stores
// (the loader adds its load bias). See docs/shared_library_output.md.
//
// Archive members are merged first (see merge.odin); their relocations are
// resolved against the merged symbol table, the program's own sections, or -
// when the symbol comes from a DT_NEEDED shared library - PLT/GOT imports.
// Any symbol that nothing defines is a link error instead of an undefined
// dynamic symbol that only fails at load time.

DYNAMIC_BASE :: u64(0x400000)
PAGE_SIZE_U64 :: u64(0x1000)

Library_Input :: struct {
	// DT_NEEDED name (soname); empty entries are ignored.
	name: string,
	// Resolved file on disk, used to verify that imported symbols exist. Empty
	// when the library could not be found.
	path: string,
}

Dynamic_Image :: struct {
	text: []u8,
	rodata: []u8,
	data: []u8,
	entry_offset: int,
	relocations: []elf.Relocation,
	// Symbols defined by the program object (at least `main`).
	symbols: []elf.Symbol,
	// Archives (.a) in command-line order and plain object files (.o).
	archives: []Archive_Input,
	objects: []Archive_Input,
	libraries: []Library_Input,
	interpreter: string,
	// Thread-local storage initialization image, laid out inside `data`.
	tls_template_off: int,
	tls_template_size: int,
	tls_align: int,
	// Maximum storage alignment required by the program's .rodata and .data
	// (an `@(align=N)` declaration raises it above the type's natural one).
	rodata_align: int,
	data_align: int,
	// Shared-library output: ET_DYN with no interpreter, exported symbols and
	// dynamic R_X86_64_RELATIVE relocations (see the file comment).
	shared: bool,
	// Shared: text offset of the library initializer, published as DT_INIT.
	init_offset: int,
	// DT_RUNPATH value (e.g. "$ORIGIN"); empty emits no runpath.
	rpath: string,
}

Dynamic_Error :: enum {
	None,
	Empty_Text,
	Missing_Interpreter,
	Unsupported_Relocation,
	Archive_Error,
	Undefined_Symbol,
	Duplicate_Symbol,
}

@(private)
d_put_u16 :: proc(buf: []u8, off: int, v: u16) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
}

@(private)
d_put_u32 :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

@(private)
d_put_u64 :: proc(buf: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> (8 * u32(i)))
	}
}

@(private)
d_align :: proc(n: int, alignment: int) -> int {
	return ((n + alignment - 1) / alignment) * alignment
}

// link_phase prints the time spent since the previous phase when
// ODINC_DEBUG_LINK_TIMINGS is set, and re-arms the timer.
@(private)
link_phase :: proc(label: string, t: ^time.Tick, enabled: bool) {
	if !enabled {
		return
	}
	now := time.tick_now()
	fmt.eprintfln("link timings: %-24s %7.2f ms", label, time.duration_milliseconds(time.tick_diff(t^, now)))
	t^ = now
}

// d_align_congruent rounds n up so that `base + n` is a multiple of alignment.
// The image base is 4 MiB aligned, so alignments above that cannot be
// satisfied exactly and are capped there.
@(private)
d_align_congruent :: proc(n: int, alignment: int, base: u64) -> int {
	a := alignment
	if a <= 1 {
		return n
	}
	if a > int(DYNAMIC_BASE) {
		a = int(DYNAMIC_BASE)
	}
	rem := int((base + u64(n)) % u64(a))
	if rem == 0 {
		return n
	}
	return n + (a - rem)
}

@(private)
elf_hash :: proc(name: string) -> u32 {
	h := u32(0)
	for i in 0 ..< len(name) {
		h = (h << 4) + u32(name[i])
		g := h & 0xF0000000
		if g != 0 {
			h ~= g >> 24
		}
		h &= ~g
	}
	return h
}

@(private)
dynstr_add :: proc(buf: ^[dynamic]u8, s: string) -> u32 {
	off := len(buf^)
	for i in 0 ..< len(s) {
		append(buf, s[i])
	}
	append(buf, 0)
	return u32(off)
}

@(private)
write_shdr :: proc(buf: []u8, base: int, sh_name, sh_type: u32, sh_flags, sh_addr, sh_offset, sh_size: u64, sh_link, sh_info: u32, sh_addralign, sh_entsize: u64) {
	d_put_u32(buf, base + 0, sh_name)
	d_put_u32(buf, base + 4, sh_type)
	d_put_u64(buf, base + 8, sh_flags)
	d_put_u64(buf, base + 16, sh_addr)
	d_put_u64(buf, base + 24, sh_offset)
	d_put_u64(buf, base + 32, sh_size)
	d_put_u32(buf, base + 40, sh_link)
	d_put_u32(buf, base + 44, sh_info)
	d_put_u64(buf, base + 48, sh_addralign)
	d_put_u64(buf, base + 56, sh_entsize)
}

@(private)
write_phdr :: proc(buf: []u8, base: int, p_type, p_flags: u32, p_offset, p_vaddr, p_filesz, p_memsz, p_align: u64) {
	d_put_u32(buf, base + 0, p_type)
	d_put_u32(buf, base + 4, p_flags)
	d_put_u64(buf, base + 8, p_offset)
	d_put_u64(buf, base + 16, p_vaddr)
	d_put_u64(buf, base + 24, p_vaddr)
	d_put_u64(buf, base + 32, p_filesz)
	d_put_u64(buf, base + 40, p_memsz)
	d_put_u64(buf, base + 48, p_align)
}

@(private)
dyn_vaddr :: proc(off: int) -> u64 {
	return DYNAMIC_BASE + u64(off)
}

@(private)
dyn_add_entry :: proc(buf: []u8, base: int, idx: ^int, tag, val: u64) {
	off := base + idx^ * 16
	d_put_u64(buf, off, tag)
	d_put_u64(buf, off + 8, val)
	idx^ += 1
}

@(private)
is_got_reloc :: proc(rtype: u32) -> bool {
	return rtype == 9 || rtype == 41 || rtype == 42 // GOTPCREL, GOTPCRELX, REX_GOTPCRELX
}

// Link_Env carries the final layout so symbol addresses can be resolved while
// patching relocations.
@(private)
Link_Env :: struct {
	merged:          ^Merged,
	import_idx:      map[string]int,
	data_import_idx: map[string]int,
	got_slots:       map[string]int,
	import_count:    int,
	text_off:        int,
	rodata_off:      int,
	data_off:        int,
	data_len:        int,
	got_off:         int,
	plt_off:         int,
	// Static TLS block (see link_dynamic): final template offset within
	// .data, the offset of the archive-members' part inside it, its size and
	// the aligned size the thread pointer is offset by.
	tls_template:  int,
	tls_arch_base: int,
	tls_size:      int,
	tls_base:      int,
}

@(private)
section_vaddr :: proc(env: ^Link_Env, kind: elf.Obj_Section_Kind) -> u64 {
	switch kind {
	case .Text:
		return dyn_vaddr(env.text_off)
	case .Rodata:
		return dyn_vaddr(env.rodata_off)
	case .Data:
		return dyn_vaddr(env.data_off)
	case .Bss:
		return dyn_vaddr(env.data_off + env.data_len)
	case .Tls, .Unused:
		return 0
	}
	return 0
}

@(private)
align_up_int :: proc(v, a: int) -> int {
	if a <= 1 {
		return v
	}
	return (v + a - 1) / a * a
}

// TLS relocation types (x86-64 ELF). Local-exec and initial-exec need no
// runtime resolver; the general/local-dynamic forms go through a link-time
// tls_index pair and __tls_get_addr. TLSDESC is the descriptor-based model:
// GOTPC32_TLSDESC loads the descriptor address, TLSDESC_CALL calls its
// resolver and TLSDESC fills the {resolver, argument} pair. An executable
// knows every static offset at link time, so its call sites are relaxed to
// local-exec exactly like ld does (see the patch loop).
@(private)
is_tls_reloc :: proc(rtype: u32) -> bool {
	switch rtype {
	case 16, 17, 18, 19, 20, 21, 22, 23: // DTPMOD64, DTPOFF64, TPOFF64, TLSGD, TLSLD, DTPOFF32, GOTTPOFF, TPOFF32
		return true
	case 34, 35, 36: // GOTPC32_TLSDESC, TLSDESC_CALL, TLSDESC
		return true
	}
	return false
}

// tlsdesc_relax_lea rewrites the `lea descriptor(%rip), %rax` of a TLSDESC
// access (its disp32 relocation field at `field_off`) into the local-exec
// `mov $tpoff, %eax` ld emits in an executable, and reports whether the
// instruction had that expected form. The 2-byte `call *(%rax)` that follows
// is a separate TLSDESC_CALL relocation, nopped by the caller.
@(private)
tlsdesc_relax_lea :: proc(buf: []u8, field_off: int, tpoff: i64) -> bool {
	if field_off < 2 || field_off + 4 > len(buf) {
		return false
	}
	if buf[field_off - 2] != 0x8d || buf[field_off - 1] != 0x05 { // lea %rax, [rip+disp32]
		return false
	}
	buf[field_off - 2] = 0xc7 // mov %rax, imm32
	buf[field_off - 1] = 0xc0
	patch_u32(buf, field_off, u32(i32(tpoff)))
	return true
}

// tls_symbol_offset is a TLS relocation symbol's offset within the final TLS
// template (the executable's own template first, archive members after).
@(private)
tls_symbol_offset :: proc(env: ^Link_Env, rel: Pending_Reloc) -> (u64, bool) {
	if rel.name != "" {
		if def, has := env.merged.symbols[rel.name]; has && def.section == .Tls {
			return def.offset, true
		}
		return 0, false
	}
	if rel.sym_sec == .Tls {
		return rel.sym_off, true
	}
	return 0, false
}

// symbol_address resolves a relocation's symbol to its final virtual address.
// For GOT relocations the address is the GOT slot, not the symbol itself.
@(private)
symbol_address :: proc(env: ^Link_Env, rel: Pending_Reloc) -> (addr: u64, ok: bool) {
	if rel.name == "" {
		if rel.sym_abs {
			return rel.abs_val, true
		}
		return section_vaddr(env, rel.sym_sec) + rel.sym_off, true
	}
	name := rel.name
	got := is_got_reloc(rel.rtype)
	if name == "_GLOBAL_OFFSET_TABLE_" {
		if got {
			if slot, has := env.got_slots[name]; has {
				return dyn_vaddr(env.data_off + slot), true
			}
		}
		return dyn_vaddr(env.got_off), true
	}
	if def, has := env.merged.symbols[name]; has {
		if got {
			if slot, has_slot := env.got_slots[name]; has_slot {
				return dyn_vaddr(env.data_off + slot), true
			}
		}
		return section_vaddr(env, def.section) + def.offset, true
	}
	if got {
		if slot, has_slot := env.got_slots[name]; has_slot {
			return dyn_vaddr(env.data_off + slot), true
		}
		if idx, has_imp := env.data_import_idx[name]; has_imp {
			return dyn_vaddr(env.got_off + 24 + (env.import_count + idx) * 8), true
		}
		return 0, false
	}
	if idx, has_imp := env.import_idx[name]; has_imp {
		return dyn_vaddr(env.plt_off + idx * 16), true
	}
	return 0, false
}

@(private)
patch_u32 :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

@(private)
patch_u64 :: proc(buf: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> (8 * u32(i)))
	}
}

link_dynamic :: proc(image: Dynamic_Image) -> (file: []u8, diagnostics: []string, err: Dynamic_Error) {
	return link_dynamic_cached(image, nil, context.allocator)
}

// link_inputs_cacheable rejects inputs whose contribution cannot be
// fingerprinted from the image alone: a thin archive's members are read from
// disk by the merge, so their content is not in `archive.data`.
@(private)
link_inputs_cacheable :: proc(image: Dynamic_Image) -> bool {
	for a in image.archives {
		if len(a.data) >= 8 && string(a.data[:8]) == AR_THIN_MAGIC {
			return false
		}
	}
	return true
}

// link_dynamic_cached is link_dynamic with an optional in-memory link cache
// (docs/incremental_link.md): when the cached image's skeleton still matches
// the inputs, the previous output is patched instead of rebuilt. `alloc` owns
// the cache's retained data. A returned image may alias the cache and is valid
// until the next cached link.
link_dynamic_cached :: proc(image: Dynamic_Image, cache: ^Link_Cache, alloc: runtime.Allocator) -> (file: []u8, diagnostics: []string, err: Dynamic_Error) {
	t_start := time.tick_now()
	defer if cache != nil {
		cache.last_ms = time.duration_milliseconds(time.tick_diff(t_start, time.tick_now()))
	}
	if len(image.text) == 0 {
		return nil, nil, .Empty_Text
	}
	shared := image.shared
	if !shared && len(image.interpreter) == 0 {
		return nil, nil, .Missing_Interpreter
	}

	// Reuse the previous link when every layout-affecting input is unchanged.
	// `resolved_libs` carries the library identities the skeleton used: on a
	// miss they are adopted by the refreshed cache entry.
	skeleton := u64(0)
	patchable := false
	verify := false
	cacheable := false
	resolved_libs: [dynamic]Lib_Identity
	defer delete(resolved_libs)
	if cache != nil {
		cacheable = !shared && link_inputs_cacheable(image)
		skeleton = link_skeleton(image, cache.libs, &resolved_libs)
		patchable = cacheable && cache.valid && cache.skeleton == skeleton
		verify = os.get_env("ODINC_DEBUG_LINK_CACHE", context.temp_allocator) == "verify"
		if patchable && !verify {
			if out, hit := link_cache_patch(image, cache); hit {
				return out, nil, .None
			}
		}
	}

	diags: [dynamic]string

	t_phase := time.tick_now()
	timings := os.get_env("ODINC_DEBUG_LINK_TIMINGS", context.temp_allocator) != ""
	link_phase("begin", &t_phase, timings)

	// ---- Merge the program object with archives/objects ----
	merged, merge_err := merge_archives(Merge_Input{
		text = image.text,
		rodata = image.rodata,
		data = image.data,
		relocations = image.relocations,
		symbols = image.symbols,
		archives = image.archives,
		objects = image.objects,
	})
	link_phase("merge archives", &t_phase, timings)
	defer merge_destroy(&merged)
	switch merge_err {
	case .None:
	case .Duplicate_Symbol:
		for name in merged.duplicates {
			append(&diags, fmt.aprintf("duplicate symbol '%s'", name))
		}
		return nil, diags[:], .Duplicate_Symbol
	case .Archive_Parse:
		append(&diags, "could not parse an archive (bad ar format)")
		return nil, diags[:], .Archive_Error
	case .Object_Parse:
		append(&diags, "could not parse an archive member or object file (bad ELF object)")
		return nil, diags[:], .Archive_Error
	case .Unsupported_Relocation:
		append(&diags, "unsupported relocation in archive member")
		return nil, diags[:], .Unsupported_Relocation
	case .Unsupported_Section:
		append(&diags, "unsupported section (.bss relocation) in archive member")
		return nil, diags[:], .Unsupported_Relocation
	}

	// ---- Static TLS block ----
	// The executable's own template keeps offset 0: its thread-local accesses
	// are emitted relative to it. Archive members' TLS follows, aligned for
	// their own maximum alignment. Everything lives in one PT_TLS block the
	// loader allocates below the thread pointer, so a symbol at template
	// offset `o` has `tpoff = o - tls_base`.
	//
	// A shared library cannot know its TLS module offset at link time: its own
	// thread-local globals are served by the module's mmap-based registry
	// helper (the template stays ordinary .data), so no PT_TLS is emitted for
	// them. TLS from archive members is not supported in a shared library yet.
	tls_own_size := image.tls_template_size
	if shared {
		tls_own_size = 0
		if len(merged.tls) > 0 {
			append(&diags, "thread-local storage from archive members is not supported in a shared library")
			return nil, diags[:], .Unsupported_Relocation
		}
	}
	tls_arch_size := len(merged.tls)
	tls_align := max(max(image.tls_align, int(merged.tls_align)), 1)
	tls_arch_base := align_up_int(tls_own_size, max(int(merged.tls_align), 1))
	tls_size := tls_arch_base + tls_arch_size
	tls_base := align_up_int(tls_size, tls_align)
	tls_template := 0
	if tls_size > 0 {
		for len(merged.data) % tls_align != 0 {
			append(&merged.data, 0)
		}
		tls_template = len(merged.data)
		if tls_own_size > 0 {
			for i in 0 ..< tls_own_size {
				append(&merged.data, image.data[image.tls_template_off + i])
			}
		}
		for len(merged.data) - tls_template < tls_arch_base {
			append(&merged.data, 0)
		}
		for b in merged.tls {
			append(&merged.data, b)
		}
	}

	// Link-time known TLS slots: a GOT entry holding the thread-pointer
	// offset for initial-exec sequences, and tls_index pairs {module = 1,
	// offset} for the general/local-dynamic sequences (the main executable is
	// dynamic module 1).
	tls_got := make(map[string]int)
	defer delete(tls_got)
	tls_index_slots := make(map[string]int)
	defer delete(tls_index_slots)
	if tls_size > 0 {
		for rel in merged.relocs {
			sym_off: u64
			have_sym := false
			if rel.name != "" {
				if def, has := merged.symbols[rel.name]; has && def.section == .Tls {
					sym_off = def.offset
					have_sym = true
				}
			} else if rel.sym_sec == .Tls {
				sym_off = rel.sym_off
				have_sym = true
			}
			switch rel.rtype {
			case 22: // GOTTPOFF
				if !have_sym {
					continue
				}
				if _, has := tls_got[rel.name]; has {
					continue
				}
				for len(merged.data) % 8 != 0 {
					append(&merged.data, 0)
				}
				slot := len(merged.data)
				for _ in 0 ..< 8 {
					append(&merged.data, 0)
				}
				tls_got[rel.name] = slot
				patch_u64(merged.data[:], slot, u64(i64(tls_arch_base + int(sym_off)) - i64(tls_base)))
			case 19: // TLSGD
				if !have_sym {
					continue
				}
				if _, has := tls_index_slots[rel.name]; has {
					continue
				}
				for len(merged.data) % 16 != 0 {
					append(&merged.data, 0)
				}
				slot := len(merged.data)
				for _ in 0 ..< 16 {
					append(&merged.data, 0)
				}
				tls_index_slots[rel.name] = slot
				patch_u64(merged.data[:], slot, 1) // module id
				patch_u64(merged.data[:], slot + 8, u64(tls_arch_base) + sym_off)
			case 20: // TLSLD
				if _, has := tls_index_slots["__tlsld"]; has {
					continue
				}
				for len(merged.data) % 16 != 0 {
					append(&merged.data, 0)
				}
				slot := len(merged.data)
				for _ in 0 ..< 16 {
					append(&merged.data, 0)
				}
				tls_index_slots["__tlsld"] = slot
				patch_u64(merged.data[:], slot, 1)
			}
		}
	}

	// ---- Shared-library symbol availability ----
	// Symbol names point into the library files' bytes, kept alive below.
	link_phase("tls block", &t_phase, timings)
	lib_data: [dynamic][]u8
	defer {
		for bytes in lib_data {
			delete(bytes)
		}
		delete(lib_data)
	}
	shared_syms := make(map[string]bool)
	defer delete(shared_syms)
	for lib in image.libraries {
		if lib.path == "" {
			continue
		}
		bytes, read_err := os.read_entire_file(lib.path, context.allocator)
		if read_err != nil {
			continue
		}
		append(&lib_data, bytes)
		info, info_err := elf.shared_object_parse(bytes)
		if info_err == .None {
			for name in info.symbols {
				shared_syms[name] = true
			}
		}
		elf.shared_info_destroy(&info)
	}
	// The interpreter (ld.so) is part of the global symbol scope: dynamic TLS
	// calls resolve __tls_get_addr there.
	if len(image.interpreter) > 0 {
		if bytes, read_err := os.read_entire_file(image.interpreter, context.allocator); read_err == nil {
			append(&lib_data, bytes)
			info, info_err := elf.shared_object_parse(bytes)
			if info_err == .None {
				for name in info.symbols {
					shared_syms[name] = true
				}
			}
			elf.shared_info_destroy(&info)
		}
	}

	// ---- Classify references ----
	// crtbegin normally defines __dso_handle, which the libc_nonshared archive
	// members (atexit, at_quick_exit) reference; the built-in linker has no CRT
	// startup objects, so give it a data slot of its own.
	link_phase("shared lib scan", &t_phase, timings)
	if _, has_dso := merged.symbols["__dso_handle"]; !has_dso {
		needs_dso := false
		for rel_dso in merged.relocs {
			if rel_dso.name == "__dso_handle" {
				needs_dso = true
				break
			}
		}
		if needs_dso {
			dso_off := len(merged.data)
			for _ in 0 ..< 8 {
				append(&merged.data, 0)
			}
			merged.symbols["__dso_handle"] = Sym_Def{section = .Data, offset = u64(dso_off), bind = elf.OBJ_STB_GLOBAL, size = 8}
		}
	}
	imports := make([dynamic]string)
	defer delete(imports)
	import_idx := make(map[string]int)
	defer delete(import_idx)
	if !shared {
		// The executable's _start stub enters libc through __libc_start_main.
		// A shared library has no start stub: the loader calls its DT_INIT.
		import_idx["__libc_start_main"] = 0
		append(&imports, "__libc_start_main")
	}
	data_imports := make([dynamic]string)
	defer delete(data_imports)
	data_import_idx := make(map[string]int)
	defer delete(data_import_idx)
	got_slots := make(map[string]int)
	defer delete(got_slots)
	reported := make(map[string]bool)
	defer delete(reported)
	have_undefined := false

	for rel in merged.relocs {
		if rel.name == "" {
			continue
		}
		name := rel.name
		got := is_got_reloc(rel.rtype)
		_, defined := merged.symbols[name]
		available := defined || name == "_GLOBAL_OFFSET_TABLE_" || shared_syms[name]
		if !available && !rel.weak {
			if !reported[name] {
				reported[name] = true
				append(&diags, fmt.aprintf("undefined reference to '%s'", name))
			}
			have_undefined = true
			continue
		}
		if !available {
			// Weak undefined: resolves to zero. GOT references still need a
			// zero-initialized slot.
			if got {
				if _, has := got_slots[name]; !has {
					got_slots[name] = len(merged.data)
					for _ in 0 ..< 8 {
						append(&merged.data, 0)
					}
				}
			}
			continue
		}
		if got {
			if defined || name == "_GLOBAL_OFFSET_TABLE_" {
				if _, has := got_slots[name]; !has {
					got_slots[name] = len(merged.data)
					for _ in 0 ..< 8 {
						append(&merged.data, 0)
					}
				}
			} else if _, has := data_import_idx[name]; !has {
				data_import_idx[name] = len(data_imports)
				append(&data_imports, name)
			}
		} else if !defined && name != "_GLOBAL_OFFSET_TABLE_" {
			if _, has := import_idx[name]; !has {
				import_idx[name] = len(imports)
				append(&imports, name)
			}
		}
	}
	if have_undefined {
		return nil, diags[:], .Undefined_Symbol
	}
	link_phase("classify refs", &t_phase, timings)

	text := merged.text[:]
	rodata := merged.rodata[:]
	data := merged.data[:]

	import_count := len(imports)
	data_count := len(data_imports)

	// ---- Needed libraries: libc first, then the resolved foreign ones ----
	needed := make([dynamic]string)
	defer delete(needed)
	append(&needed, "libc.so.6")
	for lib in image.libraries {
		if len(lib.name) == 0 || lib.path == "" {
			continue
		}
		found := false
		for name in needed {
			if name == lib.name {
				found = true
				break
			}
		}
		if !found {
			append(&needed, lib.name)
		}
	}
	needed_count := len(needed)

	// ---- Shared-library exports and load-time relocations ----
	// A shared object is mapped anywhere, so every absolute address stored in
	// the image needs an R_X86_64_RELATIVE entry: the loader writes
	// `load_bias + addend`. The program's @(export) symbols are the only
	// defined names published in .dynsym (everything else stays private, which
	// is also what keeps one module's runtime symbols from replacing another's).
	export_buf: [dynamic]elf.Symbol
	defer delete(export_buf)
	export_syms: []elf.Symbol
	export_count := 0
	relative_count := 0
	has_textrel := false
	if shared {
		syms_buf := &export_buf
		for sym in image.symbols {
			if sym.name == "" || sym.binding != .Global || sym.section == .Undefined {
				continue
			}
			append(syms_buf, sym)
		}
		export_syms = syms_buf[:]
		export_count = len(export_syms)
		for rel in merged.relocs {
			if rel.rtype == 1 { // R_X86_64_64
				relative_count += 1
				if rel.target == .Text {
					has_textrel = true
				}
			}
		}
		// Local GOT slots hold absolute addresses of defined symbols.
		relative_count += len(got_slots)
	}

	// Keep .bss aligned: pad data so the bss base is aligned for every member.
	bss_align := int(max(merged.bss_align, 16))
	for len(merged.data) % bss_align != 0 {
		append(&merged.data, 0)
	}
	data = merged.data[:]
	data_len := len(data)
	bss_size := int(merged.bss_size)

	// Dynamic string table: NUL, library names, imported symbol names.
	dynstr := make([dynamic]u8)
	defer delete(dynstr)
	append(&dynstr, 0)
	needed_name_offs := make([]u32, needed_count)
	defer delete(needed_name_offs)
	for name, i in needed {
		needed_name_offs[i] = dynstr_add(&dynstr, name)
	}
	import_name_offs := make([]u32, import_count + data_count)
	defer delete(import_name_offs)
	for name, i in imports {
		import_name_offs[i] = dynstr_add(&dynstr, name)
	}
	for name, i in data_imports {
		import_name_offs[import_count + i] = dynstr_add(&dynstr, name)
	}
	export_name_offs := make([]u32, export_count)
	defer delete(export_name_offs)
	for sym, i in export_syms {
		export_name_offs[i] = dynstr_add(&dynstr, sym.name)
	}
	rpath_off := u32(0)
	if len(image.rpath) > 0 {
		rpath_off = dynstr_add(&dynstr, image.rpath)
	}

	dynsym_count := 1 + import_count + data_count + export_count
	dynsym_size := dynsym_count * 24
	nbucket := dynsym_count
	nchain := dynsym_count
	hash_size := (2 + nbucket + nchain) * 4
	rela_size := (relative_count + import_count + data_count) * 24
	got_size := 24 + (import_count + data_count) * 8 // 3 reserved lazy-binding slots, then our slots
	// 14 common entries plus DT_DEBUG (executable) or DT_INIT (shared), the
	// terminator, and the optional DT_RUNPATH / DT_TEXTREL.
	dynamic_entries := needed_count + 16
	if len(image.rpath) > 0 {
		dynamic_entries += 1
	}
	if shared && has_textrel {
		dynamic_entries += 1
	}
	dynamic_size := dynamic_entries * 16
	plt_size := import_count * 16
	start_stub_size := 0 if shared else 33

	// Layout: three PT_LOADs mapped at DYNAMIC_BASE, so a write to .rodata
	// faults like the reference compiler's output. Headers, interpreter
	// string, symbol tables, PLT, start stub and text are read-only and
	// executable; .rodata is read-only; the GOT (the dynamic loader writes
	// it), the dynamic table, data and bss are writable. Each PT_LOAD starts
	// on a page.
	rodata_len := len(rodata)
	// A shared object keeps .rodata in the writable segment (see below).
	n_load := 3 if rodata_len > 0 && !shared else 2
	n_phdr := n_load + 4 // PT_INTERP, PT_DYNAMIC, PT_TLS (or PT_NULL), PT_GNU_STACK
	if shared {
		n_phdr = n_load + 3 // PT_DYNAMIC, PT_TLS (or PT_NULL), PT_GNU_STACK
	}
	page := int(PAGE_SIZE_U64)
	interp_off := 64 + n_phdr * 56 // ELF header + program headers
	interp_len := 0
	if !shared {
		interp_len = len(image.interpreter) + 1
	}
	dynstr_off := d_align(interp_off + interp_len, 8)
	dynsym_off := d_align(dynstr_off + len(dynstr), 8)
	hash_off := d_align(dynsym_off + dynsym_size, 8)
	rela_off := d_align(hash_off + hash_size, 8)
	plt_off := d_align(rela_off + rela_size, 16)
	start_off := d_align(plt_off + plt_size, 16)
	text_off := d_align(start_off + start_stub_size, 16)
	if os.get_env("ODINC_DEBUG_SSA", context.temp_allocator) != "" {
		// The exact base for symbolizing emitted code: module offset 0 is at
		// this virtual address. The ELF entry points at the start stub before
		// the text, so the entry address is not the text base.
		fmt.eprintfln("link layout: text starts at vaddr 0x%x (module offset 0)", dyn_vaddr(text_off))
	}
	text_len := len(text)
	// A section base honors the largest `@(align=N)` of its globals; the
	// identity offset/vaddr mapping means the padding is real file bytes, so
	// the placement alignment is capped at the 4 MiB-aligned image base.
	ro_align := page
	if int(image.rodata_align) > ro_align {
		ro_align = int(image.rodata_align)
	}
	if int(merged.rodata_align) > ro_align {
		ro_align = int(merged.rodata_align)
	}
	rodata_off := d_align(text_off + text_len, ro_align)
	rw_start := d_align(rodata_off + rodata_len, page)
	if shared {
		// .rodata also holds load-time relocations (type-info tables and
		// static initializers that store absolute addresses), and the loader
		// cannot write a read-only mapping: keep it in the writable segment.
		rw_start = rodata_off
	}
	got_off := d_align(max(rw_start, rodata_off + rodata_len), 8)
	dynamic_off := d_align(got_off + got_size, 8)
	data_align := 16
	if tls_align > data_align {
		data_align = tls_align
	}
	if int(image.data_align) > data_align {
		data_align = int(image.data_align)
	}
	if int(merged.data_align) > data_align {
		data_align = int(merged.data_align)
	}
	data_off := d_align_congruent(dynamic_off + dynamic_size, data_align, DYNAMIC_BASE)
	total := data_off + data_len
	if total < int(PAGE_SIZE_U64) {
		total = int(PAGE_SIZE_U64) // ensure at least one page
	}
	bss_off := data_off + data_len
	mem_size := max(bss_off + bss_size, total)

	// A shared object carries a section header table: the loader needs the
	// exported symbols' st_shndx to be a real section index (it adds the load
	// bias to st_value unless the index is SHN_ABS), and tools (readelf
	// --dyn-syms, the issue recipes' export check) read .dynsym/.dynstr
	// through it. Nothing is loaded from it.
	shnum := 0
	shoff := 0
	shstr_off := 0
	shstr: [dynamic]u8
	defer delete(shstr)
	shname: [10]u32
	file_total := total
	if shared {
		shnum = 10
		append(&shstr, 0)
		shname[1] = dynstr_add(&shstr, ".text")
		shname[2] = dynstr_add(&shstr, ".rodata")
		shname[3] = dynstr_add(&shstr, ".data")
		shname[4] = dynstr_add(&shstr, ".dynsym")
		shname[5] = dynstr_add(&shstr, ".dynstr")
		shname[6] = dynstr_add(&shstr, ".hash")
		shname[7] = dynstr_add(&shstr, ".rela.dyn")
		shname[8] = dynstr_add(&shstr, ".dynamic")
		shname[9] = dynstr_add(&shstr, ".shstrtab")
		shoff = d_align(total, 8)
		shstr_off = shoff + shnum * 64
		file_total = shstr_off + len(shstr)
	}
	buf := make([]u8, file_total)
	link_phase("buffer alloc", &t_phase, timings)

	// ---- ELF header ----
	buf[0] = 0x7F
	buf[1] = 'E'
	buf[2] = 'L'
	buf[3] = 'F'
	buf[4] = 2 // 64-bit
	buf[5] = 1 // little endian
	buf[6] = 1 // version
	d_put_u16(buf, 16, 3 if shared else 2) // ET_DYN (shared object) / ET_EXEC
	d_put_u16(buf, 18, 62)                 // EM_X86_64
	d_put_u32(buf, 20, 1)
	d_put_u64(buf, 24, u64(0) if shared else dyn_vaddr(start_off))
	d_put_u64(buf, 32, 64)          // e_phoff
	d_put_u64(buf, 40, u64(shoff))  // e_shoff
	d_put_u32(buf, 48, 0)
	d_put_u16(buf, 52, 64)
	d_put_u16(buf, 54, 56)
	d_put_u16(buf, 56, u16(n_phdr))
	d_put_u16(buf, 58, 64 if shared else 0) // e_shentsize
	d_put_u16(buf, 60, u16(shnum))
	d_put_u16(buf, 62, 9 if shared else 0) // e_shstrndx

	// Program headers.
	ph := 64
	// Read-only, executable: everything up to .rodata.
	write_phdr(buf, ph, 1, 5, 0, DYNAMIC_BASE, u64(rodata_off), u64(rodata_off), PAGE_SIZE_U64)
	ph += 56
	if n_load == 3 {
		// Read-only: .rodata.
		write_phdr(buf, ph, 1, 4, u64(rodata_off), dyn_vaddr(rodata_off), u64(rw_start - rodata_off), u64(rw_start - rodata_off), PAGE_SIZE_U64)
		ph += 56
	}
	// Read-write: GOT, dynamic table, data and bss.
	write_phdr(buf, ph, 1, 6, u64(rw_start), dyn_vaddr(rw_start), u64(total - rw_start), u64(mem_size - rw_start), PAGE_SIZE_U64)
	ph += 56
	if !shared {
		write_phdr(buf, ph, 3, 4, u64(interp_off), dyn_vaddr(interp_off), u64(interp_len), u64(interp_len), 1) // PT_INTERP
		ph += 56
	}
	write_phdr(buf, ph, 2, 6, u64(dynamic_off), dyn_vaddr(dynamic_off), u64(dynamic_size), u64(dynamic_size), 8) // PT_DYNAMIC
	ph += 56
	if tls_size > 0 {
		tls_off := data_off + tls_template
		write_phdr(buf, ph, 7, 4, u64(tls_off), dyn_vaddr(tls_off), u64(tls_size), u64(tls_base), u64(tls_align)) // PT_TLS
	} else {
		write_phdr(buf, ph, 0, 0, 0, 0, 0, 0, 0) // PT_NULL
	}
	ph += 56
	write_phdr(buf, ph, 0x6474E551, 6, 0, 0, 0, 0, 0x10) // PT_GNU_STACK RW

	// Interpreter string.
	if !shared {
		for i in 0 ..< len(image.interpreter) {
			buf[interp_off + i] = image.interpreter[i]
		}
		buf[interp_off + len(image.interpreter)] = 0
	}

	// Dynamic string table.
	for i in 0 ..< len(dynstr) {
		buf[dynstr_off + i] = dynstr[i]
	}

	// Dynamic symbol table.
	for i in 0 ..< import_count {
		entry := dynsym_off + (i + 1) * 24
		d_put_u32(buf, entry + 0, import_name_offs[i])
		buf[entry + 4] = 0x12 // STB_GLOBAL | STT_FUNC
		buf[entry + 5] = 0
		d_put_u16(buf, entry + 6, 0) // SHN_UNDEF
		d_put_u64(buf, entry + 8, 0)
		d_put_u64(buf, entry + 16, 0)
	}
	for j in 0 ..< data_count {
		entry := dynsym_off + (1 + import_count + j) * 24
		d_put_u32(buf, entry + 0, import_name_offs[import_count + j])
		buf[entry + 4] = 0x11 // STB_GLOBAL | STT_OBJECT
		buf[entry + 5] = 0
		d_put_u16(buf, entry + 6, 0) // SHN_UNDEF
		d_put_u64(buf, entry + 8, 0)
		d_put_u64(buf, entry + 16, 0)
	}
	// Exported definitions. The section indices refer to the minimal section
	// table emitted at the end of a shared object; the loader adds the load
	// bias to st_value unless st_shndx is SHN_ABS, so the index (not SHN_ABS)
	// matters even though the sections themselves are never read.
	for sym, k in export_syms {
		entry := dynsym_off + (1 + import_count + data_count + k) * 24
		d_put_u32(buf, entry + 0, export_name_offs[k])
		buf[entry + 4] = 0x12 if sym.sym_type == .Func else 0x11 // STB_GLOBAL | STT_FUNC/OBJECT
		buf[entry + 5] = 0
		shndx: u16 = 1
		base: u64 = 0
		switch sym.section {
		case .Text:
			shndx = 1
			base = dyn_vaddr(text_off)
		case .Rodata:
			shndx = 2
			base = dyn_vaddr(rodata_off)
		case .Data, .Bss:
			shndx = 3
			base = dyn_vaddr(data_off)
		case .Undefined:
		}
		d_put_u16(buf, entry + 6, shndx)
		d_put_u64(buf, entry + 8, base + sym.value)
		d_put_u64(buf, entry + 16, sym.size)
	}

	// SysV hash table.
	d_put_u32(buf, hash_off + 0, u32(nbucket))
	d_put_u32(buf, hash_off + 4, u32(nchain))
	buckets_off := hash_off + 8
	chains_off := buckets_off + nbucket * 4
	for i in 0 ..< nbucket {
		d_put_u32(buf, buckets_off + i * 4, 0)
		d_put_u32(buf, chains_off + i * 4, 0)
	}
	for name, i in imports {
		symidx := i + 1
		b := int(elf_hash(name) % u32(nbucket))
		bucket_off := buckets_off + b * 4
		cur := int(u32(buf[bucket_off + 0]) | (u32(buf[bucket_off + 1]) << 8) | (u32(buf[bucket_off + 2]) << 16) | (u32(buf[bucket_off + 3]) << 24))
		d_put_u32(buf, chains_off + symidx * 4, u32(cur))
		d_put_u32(buf, bucket_off, u32(symidx))
	}
	for name, j in data_imports {
		symidx := 1 + import_count + j
		b := int(elf_hash(name) % u32(nbucket))
		bucket_off := buckets_off + b * 4
		cur := int(u32(buf[bucket_off + 0]) | (u32(buf[bucket_off + 1]) << 8) | (u32(buf[bucket_off + 2]) << 16) | (u32(buf[bucket_off + 3]) << 24))
		d_put_u32(buf, chains_off + symidx * 4, u32(cur))
		d_put_u32(buf, bucket_off, u32(symidx))
	}
	for sym, k in export_syms {
		symidx := 1 + import_count + data_count + k
		b := int(elf_hash(sym.name) % u32(nbucket))
		bucket_off := buckets_off + b * 4
		cur := int(u32(buf[bucket_off + 0]) | (u32(buf[bucket_off + 1]) << 8) | (u32(buf[bucket_off + 2]) << 16) | (u32(buf[bucket_off + 3]) << 24))
		d_put_u32(buf, chains_off + symidx * 4, u32(cur))
		d_put_u32(buf, bucket_off, u32(symidx))
	}

	// GOT slots + JUMP_SLOT relocations (after the shared object's RELATIVE
	// entries, which are filled in while patching below).
	for i in 0 ..< import_count {
		slot_vaddr := dyn_vaddr(got_off + 24 + i * 8)
		rela := rela_off + (relative_count + i) * 24
		d_put_u64(buf, rela + 0, slot_vaddr)
		d_put_u64(buf, rela + 8, (u64(i + 1) << 32) | 7) // R_X86_64_JUMP_SLOT
		d_put_u64(buf, rela + 16, 0)
	}
	// GOT slots + GLOB_DAT relocations for imported data symbols.
	for j in 0 ..< data_count {
		slot_vaddr := dyn_vaddr(got_off + 24 + (import_count + j) * 8)
		rela := rela_off + (relative_count + import_count + j) * 24
		d_put_u64(buf, rela + 0, slot_vaddr)
		d_put_u64(buf, rela + 8, (u64(1 + import_count + j) << 32) | 6) // R_X86_64_GLOB_DAT
		d_put_u64(buf, rela + 16, 0)
	}

	// Dynamic section.
	dyn_off := dynamic_off
	dyn_idx := 0
	for name_off in needed_name_offs {
		dyn_add_entry(buf, dyn_off, &dyn_idx, 1, u64(name_off)) // DT_NEEDED
	}
	dyn_add_entry(buf, dyn_off, &dyn_idx, 2, u64(import_count * 24)) // DT_PLTRELSZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 3, dyn_vaddr(got_off))     // DT_PLTGOT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 4, dyn_vaddr(hash_off))    // DT_HASH
	dyn_add_entry(buf, dyn_off, &dyn_idx, 5, dyn_vaddr(dynstr_off))  // DT_STRTAB
	dyn_add_entry(buf, dyn_off, &dyn_idx, 6, dyn_vaddr(dynsym_off))  // DT_SYMTAB
	dyn_add_entry(buf, dyn_off, &dyn_idx, 7, dyn_vaddr(rela_off))    // DT_RELA
	dyn_add_entry(buf, dyn_off, &dyn_idx, 8, u64(rela_size))         // DT_RELASZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 9, 24)                     // DT_RELAENT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 10, u64(len(dynstr)))      // DT_STRSZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 11, 24)                    // DT_SYMENT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 20, 7)                     // DT_PLTREL = DT_RELA
	if shared {
		dyn_add_entry(buf, dyn_off, &dyn_idx, 12, dyn_vaddr(text_off + image.init_offset)) // DT_INIT
		if has_textrel {
			dyn_add_entry(buf, dyn_off, &dyn_idx, 22, 0)                  // DT_TEXTREL
		}
	} else {
		dyn_add_entry(buf, dyn_off, &dyn_idx, 21, 0)                     // DT_DEBUG
	}
	if len(image.rpath) > 0 {
		dyn_add_entry(buf, dyn_off, &dyn_idx, 29, u64(rpath_off))         // DT_RUNPATH
	}
	dyn_add_entry(buf, dyn_off, &dyn_idx, 23, dyn_vaddr(rela_off + relative_count * 24)) // DT_JMPREL
	dyn_add_entry(buf, dyn_off, &dyn_idx, 24, 0)                     // DT_BIND_NOW
	dyn_add_entry(buf, dyn_off, &dyn_idx, 30, 12 if has_textrel else 8) // DT_FLAGS = DF_BIND_NOW (+ DF_TEXTREL)
	dyn_add_entry(buf, dyn_off, &dyn_idx, 0, 0)                      // DT_NULL

	// PLT stubs: jmp qword ptr [rip + got_slot].
	for i in 0 ..< import_count {
		stub_off := plt_off + i * 16
		buf[stub_off + 0] = 0xFF
		buf[stub_off + 1] = 0x25
		next_ip := dyn_vaddr(stub_off + 6)
		slot := dyn_vaddr(got_off + 24 + i * 8)
		disp := i64(slot) - i64(next_ip)
		d_put_u32(buf, stub_off + 2, u32(i32(disp)))
		for j in 6 ..< 16 {
			buf[stub_off + j] = 0x90
		}
	}

	if !shared {
		// _start stub (mimics glibc crt1, calling __libc_start_main@PLT).
		// 0: xor ebp,ebp; 2: mov r9,rdx; 5: pop rsi; 6: mov rdx,rsp;
		// 9: and rsp,-16; 13: push rax; 14: push rsp; 15: xor r8d,r8d;
		// 18: xor ecx,ecx; 20: lea rdi,[rip+main]; 27: call plt0; 32: hlt
		start_bytes := [?]u8{
			0x31, 0xED,
			0x49, 0x89, 0xD1,
			0x5E,
			0x48, 0x89, 0xE2,
			0x48, 0x83, 0xE4, 0xF0,
			0x50,
			0x54,
			0x45, 0x31, 0xC0,
			0x31, 0xC9,
			0x48, 0x8D, 0x3D, 0, 0, 0, 0,
			0xE8, 0, 0, 0, 0,
			0xF4,
		}
		for b, i in start_bytes {
			buf[start_off + i] = b
		}
		main_vaddr := dyn_vaddr(text_off + image.entry_offset)
		lea_disp := i64(main_vaddr) - i64(dyn_vaddr(start_off + 27))
		d_put_u32(buf, start_off + 23, u32(i32(lea_disp)))
		plt0 := dyn_vaddr(plt_off)
		call_disp := i64(plt0) - i64(dyn_vaddr(start_off + 32))
		d_put_u32(buf, start_off + 28, u32(i32(call_disp)))
	}

	// Copy merged text/rodata/data.
	copy(buf[text_off:text_off + text_len], text)
	copy(buf[rodata_off:rodata_off + rodata_len], rodata)
	copy(buf[data_off:data_off + data_len], data)
	link_phase("write headers+tables", &t_phase, timings)

	env := Link_Env{
		merged = &merged,
		import_idx = import_idx,
		data_import_idx = data_import_idx,
		got_slots = got_slots,
		import_count = import_count,
		text_off = text_off,
		rodata_off = rodata_off,
		data_off = data_off,
		data_len = data_len,
		got_off = got_off,
		plt_off = plt_off,
		tls_template = tls_template,
		tls_arch_base = tls_arch_base,
		tls_size = tls_size,
		tls_base = tls_base,
	}

	// Initialize local GOT slots with final symbol addresses. In a shared
	// object the slot holds the link-time address and a RELATIVE entry lets
	// the loader add the load bias. got_slots is a map: iterate it in slot
	// order so the RELATIVE entries are emitted in the same order every run
	// (their order is part of the output bytes).
	relative_idx := 0
	Got_Init :: struct {
		name: string,
		slot: int,
	}
	got_init := make([]Got_Init, len(got_slots), context.temp_allocator)
	gi := 0
	for name, slot in got_slots {
		got_init[gi] = Got_Init{name = name, slot = slot}
		gi += 1
	}
	slice.sort_by(got_init, proc(a, b: Got_Init) -> bool { return a.slot < b.slot })
	for g in got_init {
		name := g.name
		slot := g.slot
		addr := u64(0)
		if def, has := merged.symbols[name]; has {
			addr = section_vaddr(&env, def.section) + def.offset
		} else if name == "_GLOBAL_OFFSET_TABLE_" {
			addr = dyn_vaddr(got_off)
		}
		patch_u64(buf, data_off + slot, addr)
		if shared {
			rela := rela_off + relative_idx * 24
			d_put_u64(buf, rela + 0, dyn_vaddr(data_off + slot))
			d_put_u64(buf, rela + 8, 8) // R_X86_64_RELATIVE
			d_put_u64(buf, rela + 16, addr)
			relative_idx += 1
		}
	}

	// Resolve module and archive-member relocations.
	// With a link cache, record what each field got so a later patch can
	// re-derive it: the addend-free value and the field's location/width.
	record_fields: []Field_Record
	program_reloc_count := 0
	if cacheable {
		record_fields = make([]Field_Record, len(merged.relocs))
		program_reloc_count = len(image.relocations)
	}
	defer if record_fields != nil {
		delete(record_fields)
	}
	for rel, rel_i in merged.relocs {
		if is_tls_reloc(rel.rtype) {
			if shared {
				delete(buf)
				append(&diags, "thread-local relocation in a shared library is not supported yet")
				return nil, diags[:], .Unsupported_Relocation
			}
			tls_off, tls_have := tls_symbol_offset(&env, rel)
			if !rel.tls_from_program {
				tls_off += u64(tls_arch_base)
			}
			field_off_tls := 0
			p_tls: u64 = 0
			switch rel.target {
			case .Text:
				field_off_tls = text_off + int(rel.offset)
				p_tls = dyn_vaddr(text_off) + rel.offset
			case .Rodata:
				field_off_tls = rodata_off + int(rel.offset)
				p_tls = dyn_vaddr(rodata_off) + rel.offset
			case .Data:
				field_off_tls = data_off + int(rel.offset)
				p_tls = dyn_vaddr(data_off) + rel.offset
			case .Tls:
				field_off_tls = data_off + tls_template + tls_arch_base + int(rel.offset)
				p_tls = dyn_vaddr(data_off + tls_template + tls_arch_base) + rel.offset
			case .Bss, .Unused:
				field_off_tls = -1
			}
			if field_off_tls < 0 {
				delete(buf)
				return nil, diags[:], .Unsupported_Relocation
			}
			switch rel.rtype {
			case 23: // R_X86_64_TPOFF32 (local-exec)
				if !tls_have {
					delete(buf)
					return nil, diags[:], .Undefined_Symbol
				}
				patch_u32(buf, field_off_tls, u32(i32(i64(tls_off) + rel.addend - i64(tls_base))))
			case 18: // R_X86_64_TPOFF64
				if !tls_have {
					delete(buf)
					return nil, diags[:], .Undefined_Symbol
				}
				patch_u64(buf, field_off_tls, u64(i64(tls_off) + rel.addend - i64(tls_base)))
			case 21: // R_X86_64_DTPOFF32
				if !tls_have {
					delete(buf)
					return nil, diags[:], .Undefined_Symbol
				}
				patch_u32(buf, field_off_tls, u32(i32(i64(tls_off) + rel.addend)))
			case 17: // R_X86_64_DTPOFF64
				if !tls_have {
					delete(buf)
					return nil, diags[:], .Undefined_Symbol
				}
				patch_u64(buf, field_off_tls, u64(i64(tls_off) + rel.addend))
			case 16: // R_X86_64_DTPMOD64
				patch_u64(buf, field_off_tls, 1)
			case 22: // R_X86_64_GOTTPOFF (initial-exec)
				slot, has := tls_got[rel.name]
				if !has {
					delete(buf)
					append(&diags, fmt.aprintf("cannot resolve initial-exec TLS symbol '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				patch_u32(buf, field_off_tls, u32(i32(i64(dyn_vaddr(data_off + slot)) + rel.addend - i64(p_tls))))
			case 19, 20: // R_X86_64_TLSGD, R_X86_64_TLSLD
				key := rel.name if rel.rtype == 19 else "__tlsld"
				slot, has := tls_index_slots[key]
				if !has {
					delete(buf)
					append(&diags, fmt.aprintf("cannot resolve dynamic TLS symbol '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				patch_u32(buf, field_off_tls, u32(i32(i64(dyn_vaddr(data_off + slot)) + rel.addend - i64(p_tls))))
			case 34: // R_X86_64_GOTPC32_TLSDESC
				if !tls_have {
					delete(buf)
					append(&diags, fmt.aprintf("cannot resolve TLSDESC TLS symbol '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				// The object has `lea descriptor(%rip), %rax` (48 8d 05
				// disp32) followed by `call *(%rax)`. An executable knows
				// the symbol's thread-pointer offset at link time, so relax
				// like ld: the lea becomes `mov $tpoff, %eax` and the call
				// (a TLSDESC_CALL) becomes a nop. The -4 addend only
				// compensates the lea's PC-relative displacement; it is not
				// part of the offset.
				tpoff := i64(tls_off) - i64(tls_base) + (rel.addend + 4)
				if !tlsdesc_relax_lea(buf, field_off_tls, tpoff) {
					delete(buf)
					append(&diags, fmt.aprintf("unsupported TLSDESC sequence for '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
			case 35: // R_X86_64_TLSDESC_CALL
				if !tls_have {
					delete(buf)
					append(&diags, fmt.aprintf("cannot resolve TLSDESC TLS symbol '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				// The resolver call after a relaxed descriptor load: the
				// offset is already in %rax, so nop the 2-byte call.
				if field_off_tls + 2 > len(buf) || buf[field_off_tls] != 0xff || buf[field_off_tls + 1] != 0x10 { // call *(%rax)
					delete(buf)
					append(&diags, fmt.aprintf("unsupported TLSDESC call sequence for '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				buf[field_off_tls] = 0x66
				buf[field_off_tls + 1] = 0x90
			case 36: // R_X86_64_TLSDESC
				if !tls_have {
					delete(buf)
					append(&diags, fmt.aprintf("cannot resolve TLSDESC TLS symbol '%s'", rel.name))
					return nil, diags[:], .Unsupported_Relocation
				}
				// The {resolver, argument} descriptor pair. A relaxed call
				// site never dereferences it; store a local-exec-style
				// descriptor: no resolver, the static offset as argument.
				if field_off_tls + 16 > len(buf) {
					delete(buf)
					return nil, diags[:], .Unsupported_Relocation
				}
				patch_u64(buf, field_off_tls, 0)
				patch_u64(buf, field_off_tls + 8, u64(i64(tls_off) + rel.addend))
			}
			if record_fields != nil {
				width := 0
				switch rel.rtype {
				case 18, 17, 16: // TPOFF64, DTPOFF64, DTPMOD64
					width = 8
				case 23, 21, 22, 19, 20: // TPOFF32, DTPOFF32, GOTTPOFF, TLSGD, TLSLD
					width = 4
				case 34: // GOTPC32_TLSDESC, relaxed to an immediate
					width = 4
				}
				link_record_field(buf, field_off_tls, width, rel.addend, rel.rtype != 16, &record_fields[rel_i])
			}
			continue
		}
		length := 0
		switch rel.target {
		case .Text:
			length = text_len
		case .Rodata:
			length = rodata_len
		case .Data:
			length = data_len
		case .Tls:
			// Non-TLS relocation against a TLS section (e.g. a 64-bit
			// address): not representable in the executable.
			delete(buf)
			append(&diags, "unsupported non-TLS relocation against thread-local data")
			return nil, diags[:], .Unsupported_Relocation
		case .Bss, .Unused:
			delete(buf)
			return nil, diags[:], .Unsupported_Relocation
		}
		width := 4
		if rel.rtype == 1 || rel.rtype == 24 { // R_X86_64_64, PC64
			width = 8
		}
		if int(rel.offset) + width > length {
			delete(buf)
			return nil, diags[:], .Unsupported_Relocation
		}
		s, sym_ok := symbol_address(&env, rel)
		if !sym_ok {
			// Weak undefined non-GOT reference: resolves to zero.
			s = 0
		}
		p := section_vaddr(&env, rel.target) + rel.offset
		field_off := int(u64(rel.offset))
		switch rel.target {
		case .Text:
			field_off = text_off + int(rel.offset)
		case .Rodata:
			field_off = rodata_off + int(rel.offset)
		case .Data:
			field_off = data_off + int(rel.offset)
		case .Tls, .Bss, .Unused:
			// TLS-typed relocations were resolved above; nothing else may
			// target the TLS block.
		}
		switch rel.rtype {
		case 1: // R_X86_64_64
			v := s + u64(rel.addend)
			patch_u64(buf, field_off, v)
			if shared {
				// A shared object must not bake in absolute addresses: store
				// the link-time value and let the loader add its bias. A weak
				// undefined symbol (s = 0 without a definition) keeps the
				// zeroed field and its reserved entry stays R_X86_64_NONE.
				if sym_ok {
					rela := rela_off + relative_idx * 24
					d_put_u64(buf, rela + 0, p)
					d_put_u64(buf, rela + 8, 8) // R_X86_64_RELATIVE
					d_put_u64(buf, rela + 16, v)
				}
				relative_idx += 1
			}
		case 2, 4: // PC32, PLT32
			patch_u32(buf, field_off, u32(i32(i64(s) + rel.addend - i64(p))))
		case 9, 41, 42: // GOTPCREL, GOTPCRELX, REX_GOTPCRELX
			patch_u32(buf, field_off, u32(i32(i64(s) + rel.addend - i64(p))))
		case 10: // R_X86_64_32
			patch_u32(buf, field_off, u32(s + u64(rel.addend)))
		case 11: // R_X86_64_32S
			patch_u32(buf, field_off, u32(i32(i64(s) + rel.addend)))
		case 24: // R_X86_64_PC64
			patch_u64(buf, field_off, s + u64(rel.addend) - p)
		case:
			delete(buf)
			append(&diags, fmt.aprintf("unsupported relocation type %d", rel.rtype))
			return nil, diags[:], .Unsupported_Relocation
		}
		if record_fields != nil {
			link_record_field(buf, field_off, width, rel.addend, true, &record_fields[rel_i])
		}
	}

	link_phase("resolve relocations", &t_phase, timings)

	if shared {
		// 0: null. 1-3: the loaded sections, referenced by exported symbols'
		// st_shndx. 4-8: the dynamic tables readelf and our own library reader
		// look up through the section table. 9: the section name table.
		write_shdr(buf, shoff + 1 * 64, shname[1], 1 /*PROGBITS*/, 0x6 /*ALLOC|EXEC*/, dyn_vaddr(text_off), u64(text_off), u64(text_len), 0, 0, 16, 0)
		write_shdr(buf, shoff + 2 * 64, shname[2], 1, 0x2 /*ALLOC*/, dyn_vaddr(rodata_off), u64(rodata_off), u64(rodata_len), 0, 0, 16, 0)
		write_shdr(buf, shoff + 3 * 64, shname[3], 1, 0x3 /*WRITE|ALLOC*/, dyn_vaddr(data_off), u64(data_off), u64(data_len), 0, 0, 16, 0)
		write_shdr(buf, shoff + 4 * 64, shname[4], 11 /*DYNSYM*/, 0x2, dyn_vaddr(dynsym_off), u64(dynsym_off), u64(dynsym_size), 5, 1, 8, 24)
		write_shdr(buf, shoff + 5 * 64, shname[5], 3 /*STRTAB*/, 0x2, dyn_vaddr(dynstr_off), u64(dynstr_off), u64(len(dynstr)), 0, 0, 1, 0)
		write_shdr(buf, shoff + 6 * 64, shname[6], 5 /*HASH*/, 0x2, dyn_vaddr(hash_off), u64(hash_off), u64(hash_size), 4, 0, 8, 4)
		write_shdr(buf, shoff + 7 * 64, shname[7], 4 /*RELA*/, 0x2, dyn_vaddr(rela_off), u64(rela_off), u64(rela_size), 4, 0, 8, 24)
		write_shdr(buf, shoff + 8 * 64, shname[8], 6 /*DYNAMIC*/, 0x3, dyn_vaddr(dynamic_off), u64(dynamic_off), u64(dynamic_size), 5, 0, 8, 16)
		write_shdr(buf, shoff + 9 * 64, shname[9], 3, 0, 0, u64(shstr_off), u64(len(shstr)), 0, 0, 1, 0)
		for b, i in shstr {
			buf[shstr_off + i] = b
		}
	}

	if cache != nil {
		if verify && patchable {
			// ODINC_DEBUG_LINK_CACHE=verify: the patch must reproduce the full
			// link exactly. The cache's previous entry is still intact here.
			patched, hit := link_cache_patch(image, cache)
			if hit && link_bytes_equal(patched, buf) {
				fmt.eprintln("odinc: link cache verify: patched image matches the full link")
			} else {
				cache.verify_mismatches += 1
				fmt.eprintln("odinc: link cache verify: MISMATCH between patched and full link")
			}
		}
		if cacheable {
			link_cache_store(cache, skeleton, buf, record_fields, program_reloc_count, text_off, rodata_off, data_off, resolved_libs[:], alloc)
		}
	}

	return buf, nil, .None
}
