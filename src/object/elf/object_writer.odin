package elf

// Minimal ELF64 relocatable-object writer for Linux x86-64.
// Emits .text, .rodata, .data, .bss, .rela.text, .symtab, .strtab,
// .shstrtab, and a non-executable .note.GNU-stack marker.

Section_Kind :: enum { Undefined, Text, Rodata, Data, Bss }
Reloc_Target :: enum { Text, Rodata, Data, Bss, Symbol, Tls }
// Values are the ELF x86-64 relocation types the relocation is applied as.
Reloc_Kind :: enum u32 { Abs64 = 1, PC32 = 2, PLT32 = 4, GOTPCREL = 9, Tpoff32 = 23 }
Symbol_Binding :: enum u8 { Local = 0, Global = 1 }
Symbol_Type :: enum u8 { NoType = 0, Object = 1, Func = 2, Section = 3 }

Symbol :: struct {
	name: string,
	section: Section_Kind,
	value: u64,
	size: u64,
	binding: Symbol_Binding,
	sym_type: Symbol_Type,
}

// Semantics follow ELF x86-64 RELA: S + A - P. For PC-relative references the
// caller normally supplies an addend that includes the -4 for the next-instruction
// base. Relocations with target == .Symbol reference a defined or external symbol
// by name; unresolved names are added as undefined global symbols automatically.
Relocation :: struct {
	offset: u64,
	kind: Reloc_Kind,
	target: Reloc_Target,
	symbol: string,
	addend: i64,
	// Section holding the field to patch. Undefined is treated as .Text
	// (the historical default for code relocations).
	reloc_section: Section_Kind,
}

Object_Input :: struct {
	text: []u8,
	rodata: []u8,
	data: []u8,
	bss_size: u64,
	symbols: []Symbol,
	relocations: []Relocation,
}

Object_Error :: enum { None }

@(private)
String_Table :: struct {
	bytes: [dynamic]u8,
}

@(private)
st_init :: proc(t: ^String_Table) {
	append(&t.bytes, 0)
}

@(private)
st_add :: proc(t: ^String_Table, s: string) -> u32 {
	if len(s) == 0 {
		return 0
	}
	off := len(t.bytes)
	for i in 0 ..< len(s) {
		append(&t.bytes, s[i])
	}
	append(&t.bytes, 0)
	return u32(off)
}

@(private)
ow_append_bytes :: proc(dst: ^[dynamic]u8, src: []u8) {
	for b in src {
		append(dst, b)
	}
}

@(private)
ow_append_u64 :: proc(dst: ^[dynamic]u8, v: u64) {
	for i in 0 ..< 8 {
		append(dst, u8(v >> (8 * u32(i))))
	}
}

@(private)
ow_align :: proc(buf: ^[dynamic]u8, alignment: int) {
	for len(buf^) % alignment != 0 {
		append(buf, 0)
	}
}

@(private)
ow_put_u16 :: proc(buf: []u8, off: int, v: u16) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
}

@(private)
ow_put_u32 :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

@(private)
ow_put_u64 :: proc(buf: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> (8 * u32(i)))
	}
}

@(private)
section_index_of :: proc(kind: Section_Kind) -> u16 {
	switch kind {
	case .Undefined: return 0
	case .Text:      return 1
	case .Rodata:    return 2
	case .Data:      return 3
	case .Bss:       return 4
	}
	return 0
}

@(private)
sym_info :: proc(binding: Symbol_Binding, sym_type: Symbol_Type) -> u8 {
	return (u8(binding) << 4) | u8(sym_type)
}

@(private)
write_shdr :: proc(buf: []u8, base: int, name, sh_type: u32, flags: u64,
                   offset, size: u64, link, info: u32, align, entsize: u64) {
	ow_put_u32(buf, base + 0, name)
	ow_put_u32(buf, base + 4, sh_type)
	ow_put_u64(buf, base + 8, flags)
	ow_put_u64(buf, base + 16, 0) // sh_addr
	ow_put_u64(buf, base + 24, offset)
	ow_put_u64(buf, base + 32, size)
	ow_put_u32(buf, base + 40, link)
	ow_put_u32(buf, base + 44, info)
	ow_put_u64(buf, base + 48, align)
	ow_put_u64(buf, base + 56, entsize)
}

write_object :: proc(input: Object_Input) -> (file: []u8, err: Object_Error) {
	SHT_PROGBITS :: u32(1)
	SHT_SYMTAB   :: u32(2)
	SHT_STRTAB   :: u32(3)
	SHT_RELA     :: u32(4)
	SHT_NOBITS   :: u32(8)

	SHF_WRITE     :: u64(1)
	SHF_ALLOC     :: u64(2)
	SHF_EXECINSTR :: u64(4)

	// Section indices:
	// 0 null, 1 .text, 2 .rodata, 3 .data, 4 .bss, 5 .rela.text,
	// 6 .symtab, 7 .strtab, 8 .shstrtab, 9 .note.GNU-stack
	SECTION_COUNT :: 10

	strtab: String_Table
	defer delete(strtab.bytes)
	st_init(&strtab)

	sym_names := make([dynamic]u32)
	defer delete(sym_names)
	sym_infos := make([dynamic]u8)
	defer delete(sym_infos)
	sym_shndx := make([dynamic]u16)
	defer delete(sym_shndx)
	sym_values := make([dynamic]u64)
	defer delete(sym_values)
	sym_sizes := make([dynamic]u64)
	defer delete(sym_sizes)

	add_sym :: proc(names: ^[dynamic]u32, infos: ^[dynamic]u8, shndx: ^[dynamic]u16,
	                values: ^[dynamic]u64, sizes: ^[dynamic]u64,
	                name: u32, info: u8, section: u16, value, size: u64) {
		append(names, name)
		append(infos, info)
		append(shndx, section)
		append(values, value)
		append(sizes, size)
	}

	// 0: null symbol; 1..4: section symbols for .text/.rodata/.data/.bss.
	add_sym(&sym_names, &sym_infos, &sym_shndx, &sym_values, &sym_sizes, 0, 0, 0, 0, 0)
	for si in 1 ..= 4 {
		add_sym(&sym_names, &sym_infos, &sym_shndx, &sym_values, &sym_sizes,
			0, sym_info(.Local, .Section), u16(si), 0, 0)
	}

	user_final := make([]u32, len(input.symbols))
	defer delete(user_final)

	// Local user symbols first, then globals (ELF requires local symbols before
	// the symbol table's sh_info boundary).
	for sym, i in input.symbols {
		if sym.binding != .Local {
			continue
		}
		name_off := st_add(&strtab, sym.name)
		user_final[i] = u32(len(sym_names))
		add_sym(&sym_names, &sym_infos, &sym_shndx, &sym_values, &sym_sizes,
			name_off, sym_info(sym.binding, sym.sym_type),
			section_index_of(sym.section), sym.value, sym.size)
	}

	first_global := len(sym_names)

	for sym, i in input.symbols {
		if sym.binding == .Local {
			continue
		}
		name_off := st_add(&strtab, sym.name)
		user_final[i] = u32(len(sym_names))
		add_sym(&sym_names, &sym_infos, &sym_shndx, &sym_values, &sym_sizes,
			name_off, sym_info(sym.binding, sym.sym_type),
			section_index_of(sym.section), sym.value, sym.size)
	}

	ext_names := make([dynamic]string)
	defer delete(ext_names)
	ext_indices := make([dynamic]u32)
	defer delete(ext_indices)

	rela := make([dynamic]u8, 0, len(input.relocations) * 24)
	defer delete(rela)

	for rel in input.relocations {
		sym_idx := u32(0)
		#partial switch rel.target {
		case .Text:
			sym_idx = 1
		case .Rodata:
			sym_idx = 2
		case .Data:
			sym_idx = 3
		case .Bss:
			sym_idx = 4
		case .Symbol:
			found := false
			for sym, i in input.symbols {
				if sym.name == rel.symbol {
					sym_idx = user_final[i]
					found = true
					break
				}
			}
			if !found {
				for name, j in ext_names {
					if name == rel.symbol {
						sym_idx = ext_indices[j]
						found = true
						break
					}
				}
			}
			if !found {
				sym_idx = u32(len(sym_names))
				append(&ext_names, rel.symbol)
				append(&ext_indices, sym_idx)
				name_off := st_add(&strtab, rel.symbol)
				add_sym(&sym_names, &sym_infos, &sym_shndx, &sym_values, &sym_sizes,
					name_off, sym_info(.Global, .NoType), 0, 0, 0)
			}
		}

		r_info := (u64(sym_idx) << 32) | u64(u32(rel.kind))
		ow_append_u64(&rela, rel.offset)
		ow_append_u64(&rela, r_info)
		ow_append_u64(&rela, u64(rel.addend))
	}

	// Encode .symtab.
	symtab := make([]u8, len(sym_names) * 24)
	defer delete(symtab)
	for i in 0 ..< len(sym_names) {
		base := i * 24
		ow_put_u32(symtab, base + 0, sym_names[i])
		symtab[base + 4] = sym_infos[i]
		symtab[base + 5] = 0 // st_other
		ow_put_u16(symtab, base + 6, sym_shndx[i])
		ow_put_u64(symtab, base + 8, sym_values[i])
		ow_put_u64(symtab, base + 16, sym_sizes[i])
	}

	// Section header string table.
	shstrtab: String_Table
	defer delete(shstrtab.bytes)
	st_init(&shstrtab)
	sh_names: [SECTION_COUNT]u32
	sh_names[0] = st_add(&shstrtab, ".text")
	sh_names[1] = st_add(&shstrtab, ".rodata")
	sh_names[2] = st_add(&shstrtab, ".data")
	sh_names[3] = st_add(&shstrtab, ".bss")
	sh_names[4] = st_add(&shstrtab, ".rela.text")
	sh_names[5] = st_add(&shstrtab, ".symtab")
	sh_names[6] = st_add(&shstrtab, ".strtab")
	sh_names[7] = st_add(&shstrtab, ".shstrtab")
	sh_names[8] = st_add(&shstrtab, ".note.GNU-stack")

	file_buf := make([dynamic]u8, 0, 512 + len(input.text) + len(input.rodata) + len(input.data))
	defer delete(file_buf)

	// Reserve the ELF header.
	for _ in 0 ..< 64 {
		append(&file_buf, 0)
	}

	ow_align(&file_buf, 16)
	text_off := len(file_buf)
	ow_append_bytes(&file_buf, input.text)

	ow_align(&file_buf, 16)
	rodata_off := len(file_buf)
	ow_append_bytes(&file_buf, input.rodata)

	ow_align(&file_buf, 8)
	data_off := len(file_buf)
	ow_append_bytes(&file_buf, input.data)

	ow_align(&file_buf, 8)
	bss_off := len(file_buf)

	ow_align(&file_buf, 8)
	rela_off := len(file_buf)
	ow_append_bytes(&file_buf, rela[:])

	ow_align(&file_buf, 8)
	symtab_off := len(file_buf)
	ow_append_bytes(&file_buf, symtab)

	ow_align(&file_buf, 1)
	strtab_off := len(file_buf)
	ow_append_bytes(&file_buf, strtab.bytes[:])

	ow_align(&file_buf, 1)
	shstrtab_off := len(file_buf)
	ow_append_bytes(&file_buf, shstrtab.bytes[:])

	ow_align(&file_buf, 1)
	note_off := len(file_buf)

	ow_align(&file_buf, 8)
	shoff := len(file_buf)
	for _ in 0 ..< SECTION_COUNT * 64 {
		append(&file_buf, 0)
	}

	buf := file_buf[:]

	// ELF header (ET_REL, no program headers).
	buf[0] = 0x7F
	buf[1] = 'E'
	buf[2] = 'L'
	buf[3] = 'F'
	buf[4] = 2 // ELFCLASS64
	buf[5] = 1 // ELFDATA2LSB
	buf[6] = 1 // EV_CURRENT
	buf[7] = 0 // ELFOSABI_SYSV

	ow_put_u16(buf, 16, 1)  // ET_REL
	ow_put_u16(buf, 18, 62) // EM_X86_64
	ow_put_u32(buf, 20, 1)  // EV_CURRENT
	ow_put_u64(buf, 24, 0)  // e_entry
	ow_put_u64(buf, 32, 0)  // e_phoff
	ow_put_u64(buf, 40, u64(shoff))
	ow_put_u32(buf, 48, 0)  // e_flags
	ow_put_u16(buf, 52, 64) // e_ehsize
	ow_put_u16(buf, 54, 0)  // e_phentsize
	ow_put_u16(buf, 56, 0)  // e_phnum
	ow_put_u16(buf, 58, 64) // e_shentsize
	ow_put_u16(buf, 60, SECTION_COUNT)
	ow_put_u16(buf, 62, 8)  // e_shstrndx

	write_shdr(buf, shoff + 0 * 64, 0, 0, 0, 0, 0, 0, 0, 0, 0)

	write_shdr(buf, shoff + 1 * 64, sh_names[0], SHT_PROGBITS, SHF_ALLOC | SHF_EXECINSTR,
		u64(text_off), u64(len(input.text)), 0, 0, 16, 0)
	write_shdr(buf, shoff + 2 * 64, sh_names[1], SHT_PROGBITS, SHF_ALLOC,
		u64(rodata_off), u64(len(input.rodata)), 0, 0, 16, 0)
	write_shdr(buf, shoff + 3 * 64, sh_names[2], SHT_PROGBITS, SHF_ALLOC | SHF_WRITE,
		u64(data_off), u64(len(input.data)), 0, 0, 8, 0)
	write_shdr(buf, shoff + 4 * 64, sh_names[3], SHT_NOBITS, SHF_ALLOC | SHF_WRITE,
		u64(bss_off), input.bss_size, 0, 0, 8, 0)
	write_shdr(buf, shoff + 5 * 64, sh_names[4], SHT_RELA, 0,
		u64(rela_off), u64(len(rela)), 6, 1, 8, 24)
	write_shdr(buf, shoff + 6 * 64, sh_names[5], SHT_SYMTAB, 0,
		u64(symtab_off), u64(len(symtab)), 7, u32(first_global), 8, 24)
	write_shdr(buf, shoff + 7 * 64, sh_names[6], SHT_STRTAB, 0,
		u64(strtab_off), u64(len(strtab.bytes)), 0, 0, 1, 0)
	write_shdr(buf, shoff + 8 * 64, sh_names[7], SHT_STRTAB, 0,
		u64(shstrtab_off), u64(len(shstrtab.bytes)), 0, 0, 1, 0)
	write_shdr(buf, shoff + 9 * 64, sh_names[8], SHT_PROGBITS, 0,
		u64(note_off), 0, 0, 0, 1, 0)

	out := make([]u8, len(buf))
	copy(out, buf)
	return out, .None
}
