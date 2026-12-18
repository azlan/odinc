package linker

import "../object/elf"
import "core:fmt"
import "core:os"

// Built-in dynamic ELF linker for Linux x86-64 using the system dynamic loader
// and libc. Produces an ET_EXEC image with PT_INTERP, PT_DYNAMIC, a SysV hash
// table, PLT/GOT slots with eager JUMP_SLOT relocations, and a _start stub that
// enters libc via __libc_start_main.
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
	case .Unused:
		return 0
	}
	return 0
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
	if len(image.text) == 0 {
		return nil, nil, .Empty_Text
	}
	if len(image.interpreter) == 0 {
		return nil, nil, .Missing_Interpreter
	}

	diags: [dynamic]string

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
		append(&diags, "unsupported section (TLS or .bss relocation) in archive member")
		return nil, diags[:], .Unsupported_Relocation
	}

	// ---- Shared-library symbol availability ----
	// Symbol names point into the library files' bytes, kept alive below.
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

	// ---- Classify references ----
	imports := make([dynamic]string)
	defer delete(imports)
	import_idx := make(map[string]int)
	defer delete(import_idx)
	import_idx["__libc_start_main"] = 0
	append(&imports, "__libc_start_main")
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

	dynsym_count := 1 + import_count + data_count
	dynsym_size := dynsym_count * 24
	nbucket := dynsym_count
	nchain := dynsym_count
	hash_size := (2 + nbucket + nchain) * 4
	rela_size := (import_count + data_count) * 24
	got_size := 24 + (import_count + data_count) * 8 // 3 reserved lazy-binding slots, then our slots
	dynamic_entries := needed_count + 16
	dynamic_size := dynamic_entries * 16
	plt_size := import_count * 16
	start_stub_size := 33

	// Layout: everything lives in one RWX PT_LOAD mapped at DYNAMIC_BASE.
	interp_off := 64 + 5 * 56 // ELF header + 5 program headers
	interp_len := len(image.interpreter) + 1
	dynstr_off := d_align(interp_off + interp_len, 8)
	dynsym_off := d_align(dynstr_off + len(dynstr), 8)
	hash_off := d_align(dynsym_off + dynsym_size, 8)
	rela_off := d_align(hash_off + hash_size, 8)
	got_off := d_align(rela_off + rela_size, 8)
	dynamic_off := d_align(got_off + got_size, 8)
	plt_off := d_align(dynamic_off + dynamic_size, 16)
	start_off := d_align(plt_off + plt_size, 16)
	text_off := d_align(start_off + start_stub_size, 16)
	text_len := len(text)
	rodata_off := d_align(text_off + text_len, 16)
	rodata_len := len(rodata)
	data_align := 16
	if image.tls_align > data_align {
		data_align = image.tls_align
	}
	data_off := d_align(rodata_off + rodata_len, data_align)
	total := data_off + data_len
	if total < int(PAGE_SIZE_U64) {
		total = int(PAGE_SIZE_U64) // ensure at least one page
	}
	bss_off := data_off + data_len
	mem_size := max(bss_off + bss_size, total)

	buf := make([]u8, total)

	// ---- ELF header ----
	buf[0] = 0x7F
	buf[1] = 'E'
	buf[2] = 'L'
	buf[3] = 'F'
	buf[4] = 2 // 64-bit
	buf[5] = 1 // little endian
	buf[6] = 1 // version
	d_put_u16(buf, 16, 2)  // ET_EXEC
	d_put_u16(buf, 18, 62) // EM_X86_64
	d_put_u32(buf, 20, 1)
	d_put_u64(buf, 24, dyn_vaddr(start_off))
	d_put_u64(buf, 32, 64) // e_phoff
	d_put_u64(buf, 40, 0)  // e_shoff
	d_put_u32(buf, 48, 0)
	d_put_u16(buf, 52, 64)
	d_put_u16(buf, 54, 56)
	d_put_u16(buf, 56, 5)
	d_put_u16(buf, 58, 0)
	d_put_u16(buf, 60, 0)
	d_put_u16(buf, 62, 0)

	// Program headers.
	ph := 64
	write_phdr(buf, ph, 1, 7, 0, DYNAMIC_BASE, u64(total), u64(mem_size), PAGE_SIZE_U64) // PT_LOAD RWX
	ph += 56
	write_phdr(buf, ph, 3, 4, u64(interp_off), dyn_vaddr(interp_off), u64(interp_len), u64(interp_len), 1) // PT_INTERP
	ph += 56
	write_phdr(buf, ph, 2, 6, u64(dynamic_off), dyn_vaddr(dynamic_off), u64(dynamic_size), u64(dynamic_size), 8) // PT_DYNAMIC
	ph += 56
	if image.tls_template_size > 0 {
		align := max(image.tls_align, 1)
		tls_off := data_off + image.tls_template_off
		tls_memsz := (image.tls_template_size + align - 1) / align * align
		write_phdr(buf, ph, 7, 4, u64(tls_off), dyn_vaddr(tls_off), u64(image.tls_template_size), u64(tls_memsz), u64(align)) // PT_TLS
	} else {
		write_phdr(buf, ph, 0, 0, 0, 0, 0, 0, 0) // PT_NULL
	}
	ph += 56
	write_phdr(buf, ph, 0x6474E551, 6, 0, 0, 0, 0, 0x10) // PT_GNU_STACK RW

	// Interpreter string.
	for i in 0 ..< len(image.interpreter) {
		buf[interp_off + i] = image.interpreter[i]
	}
	buf[interp_off + len(image.interpreter)] = 0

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

	// GOT slots + JUMP_SLOT relocations.
	for i in 0 ..< import_count {
		slot_vaddr := dyn_vaddr(got_off + 24 + i * 8)
		rela := rela_off + i * 24
		d_put_u64(buf, rela + 0, slot_vaddr)
		d_put_u64(buf, rela + 8, (u64(i + 1) << 32) | 7) // R_X86_64_JUMP_SLOT
		d_put_u64(buf, rela + 16, 0)
	}
	// GOT slots + GLOB_DAT relocations for imported data symbols.
	for j in 0 ..< data_count {
		slot_vaddr := dyn_vaddr(got_off + 24 + (import_count + j) * 8)
		rela := rela_off + (import_count + j) * 24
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
	dyn_add_entry(buf, dyn_off, &dyn_idx, 21, 0)                     // DT_DEBUG
	dyn_add_entry(buf, dyn_off, &dyn_idx, 23, dyn_vaddr(rela_off))   // DT_JMPREL
	dyn_add_entry(buf, dyn_off, &dyn_idx, 24, 0)                     // DT_BIND_NOW
	dyn_add_entry(buf, dyn_off, &dyn_idx, 30, 8)                     // DT_FLAGS = DF_BIND_NOW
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

	// Copy merged text/rodata/data.
	copy(buf[text_off:text_off + text_len], text)
	copy(buf[rodata_off:rodata_off + rodata_len], rodata)
	copy(buf[data_off:data_off + data_len], data)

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
	}

	// Initialize local GOT slots with final symbol addresses.
	for name, slot in got_slots {
		addr := u64(0)
		if def, has := merged.symbols[name]; has {
			addr = section_vaddr(&env, def.section) + def.offset
		} else if name == "_GLOBAL_OFFSET_TABLE_" {
			addr = dyn_vaddr(got_off)
		}
		patch_u64(buf, data_off + slot, addr)
	}

	// Resolve module and archive-member relocations.
	for rel in merged.relocs {
		length := 0
		switch rel.target {
		case .Text:
			length = text_len
		case .Rodata:
			length = rodata_len
		case .Data:
			length = data_len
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
		case .Bss, .Unused:
		}
		switch rel.rtype {
		case 1: // R_X86_64_64
			patch_u64(buf, field_off, s + u64(rel.addend))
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
	}

	return buf, nil, .None
}
