package linker

import "../object/elf"

// Built-in dynamic ELF linker for Linux x86-64 using the system dynamic loader
// and libc. Produces an ET_EXEC image with PT_INTERP, PT_DYNAMIC, a SysV hash
// table, PLT/GOT slots with eager JUMP_SLOT relocations, and a _start stub that
// enters libc via __libc_start_main.

DYNAMIC_BASE :: u64(0x400000)
PAGE_SIZE_U64 :: u64(0x1000)

Dynamic_Image :: struct {
	text: []u8,
	rodata: []u8,
	data: []u8,
	entry_offset: int,
	relocations: []elf.Relocation,
	interpreter: string,
	libraries: []string,
	// Thread-local storage initialization image, laid out inside `data`.
	tls_template_off:  int,
	tls_template_size: int,
	tls_align:         int,
}

Dynamic_Error :: enum {
	None,
	Empty_Text,
	Missing_Interpreter,
	Unsupported_Relocation,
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

link_dynamic :: proc(image: Dynamic_Image) -> (file: []u8, err: Dynamic_Error) {
	if len(image.text) == 0 {
		return nil, .Empty_Text
	}
	if len(image.interpreter) == 0 {
		return nil, .Missing_Interpreter
	}

	base := DYNAMIC_BASE

	// Imported symbols: index 0 is always __libc_start_main for the entry stub.
	imports := make([dynamic]string)
	defer delete(imports)
	import_idx := make(map[string]int)
	defer delete(import_idx)
	import_idx["__libc_start_main"] = 0
	append(&imports, "__libc_start_main")
	for rel in image.relocations {
		if rel.target != .Symbol {
			continue
		}
		if _, found := import_idx[rel.symbol]; !found {
			import_idx[rel.symbol] = len(imports)
			append(&imports, rel.symbol)
		}
	}
	import_count := len(imports)

	// Imported data symbols (foreign variables), accessed via GOT slots.
	data_imports := make([dynamic]string)
	defer delete(data_imports)
	data_import_idx := make(map[string]int)
	defer delete(data_import_idx)
	for rel in image.relocations {
		if rel.target != .Symbol || rel.kind != .GOTPCREL {
			continue
		}
		if _, found := data_import_idx[rel.symbol]; !found {
			data_import_idx[rel.symbol] = len(data_imports)
			append(&data_imports, rel.symbol)
		}
	}
	data_count := len(data_imports)

	// Needed libraries: libc first, then additional libraries in order, deduped.
	needed := make([dynamic]string)
	defer delete(needed)
	const_libc := "libc.so.6"
	append(&needed, const_libc)
	for lib in image.libraries {
		if len(lib) == 0 {
			continue
		}
		found := false
		for name in needed {
			if name == lib {
				found = true
				break
			}
		}
		if !found {
			append(&needed, lib)
		}
	}
	needed_count := len(needed)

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
	text_len := len(image.text)
	rodata_off := d_align(text_off + text_len, 16)
	rodata_len := len(image.rodata)
	data_align := 16
	if image.tls_align > data_align {
		data_align = image.tls_align
	}
	data_off := d_align(rodata_off + rodata_len, data_align)
	data_len := len(image.data)
	total := data_off + data_len
	if total < int(PAGE_SIZE_U64) {
		total = int(PAGE_SIZE_U64) // ensure at least one page
	}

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
	write_phdr(buf, ph, 1, 7, 0, base, u64(total), u64(total), PAGE_SIZE_U64) // PT_LOAD RWX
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
		dyn_add_entry(buf, dyn_off, &dyn_idx, 1, u64(name_off))              // DT_NEEDED
	}
	dyn_add_entry(buf, dyn_off, &dyn_idx, 2, u64(import_count * 24))          // DT_PLTRELSZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 3, dyn_vaddr(got_off))              // DT_PLTGOT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 4, dyn_vaddr(hash_off))             // DT_HASH
	dyn_add_entry(buf, dyn_off, &dyn_idx, 5, dyn_vaddr(dynstr_off))           // DT_STRTAB
	dyn_add_entry(buf, dyn_off, &dyn_idx, 6, dyn_vaddr(dynsym_off))           // DT_SYMTAB
	dyn_add_entry(buf, dyn_off, &dyn_idx, 7, dyn_vaddr(rela_off))             // DT_RELA
	dyn_add_entry(buf, dyn_off, &dyn_idx, 8, u64(rela_size))                 // DT_RELASZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 9, 24)                             // DT_RELAENT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 10, u64(len(dynstr)))              // DT_STRSZ
	dyn_add_entry(buf, dyn_off, &dyn_idx, 11, 24)                            // DT_SYMENT
	dyn_add_entry(buf, dyn_off, &dyn_idx, 20, 7)                             // DT_PLTREL = DT_RELA
	dyn_add_entry(buf, dyn_off, &dyn_idx, 21, 0)                             // DT_DEBUG
	dyn_add_entry(buf, dyn_off, &dyn_idx, 23, dyn_vaddr(rela_off))            // DT_JMPREL
	dyn_add_entry(buf, dyn_off, &dyn_idx, 24, 0)                             // DT_BIND_NOW
	dyn_add_entry(buf, dyn_off, &dyn_idx, 30, 8)                             // DT_FLAGS = DF_BIND_NOW
	dyn_add_entry(buf, dyn_off, &dyn_idx, 0, 0)                              // DT_NULL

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

	// Copy module text/rodata/data.
	copy(buf[text_off:text_off + text_len], image.text)
	copy(buf[rodata_off:rodata_off + rodata_len], image.rodata)
	copy(buf[data_off:data_off + data_len], image.data)

	// Resolve module relocations into the text/data copies.
	for rel in image.relocations {
		in_data := rel.reloc_section == .Data
		if rel.kind == .Abs64 {
			if in_data {
				if rel.offset + 8 > u64(data_len) {
					delete(buf)
					return nil, .Unsupported_Relocation
				}
			} else if rel.offset + 8 > u64(text_len) {
				delete(buf)
				return nil, .Unsupported_Relocation
			}
		} else if rel.offset + 4 > u64(text_len) {
			delete(buf)
			return nil, .Unsupported_Relocation
		}
		p := i64(dyn_vaddr(text_off + int(rel.offset)))
		s := i64(0)
		if rel.kind == .GOTPCREL && rel.target == .Symbol {
			data_idx, found_di := data_import_idx[rel.symbol]
			if !found_di {
				data_idx = -1
			}
			if data_idx < 0 {
				delete(buf)
				return nil, .Unsupported_Relocation
			}
			s = i64(dyn_vaddr(got_off + 24 + (import_count + data_idx) * 8))
			value := s + rel.addend - p
			d_put_u32(buf, text_off + int(rel.offset), u32(i32(value)))
			continue
		}
		#partial switch rel.target {
		case .Text:
			s = i64(dyn_vaddr(text_off))
		case .Rodata:
			s = i64(dyn_vaddr(rodata_off))
		case .Data:
			s = i64(dyn_vaddr(data_off))
		case .Symbol:
			imp_pos, found_imp := import_idx[rel.symbol]
			if !found_imp {
				imp_pos = -1
			}
			if imp_pos < 0 {
				delete(buf)
				return nil, .Unsupported_Relocation
			}
			s = i64(dyn_vaddr(plt_off + imp_pos * 16))
		case .Bss:
			delete(buf)
			return nil, .Unsupported_Relocation
		}
		if rel.kind == .Abs64 {
			value64 := u64(s + rel.addend)
			if in_data {
				d_put_u64(buf, data_off + int(rel.offset), value64)
			} else {
				d_put_u64(buf, text_off + int(rel.offset), value64)
			}
		} else {
			value := s + rel.addend - p
			d_put_u32(buf, text_off + int(rel.offset), u32(i32(value)))
		}
	}

	return buf, .None
}

