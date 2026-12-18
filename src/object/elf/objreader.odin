package elf

// ELF64 relocatable-object (ET_REL) reader used for archive members and other
// foreign object files. It exposes the sections the linker merges, the symbol
// table and the RELA relocations with raw ELF types; mapping relocations to
// the linker's own sections and symbols is the caller's job.

Obj_Error :: enum {
	None,
	Not_Elf,
	Truncated,
	Not_Relocatable,
	Unsupported_Machine,
	Unsupported_Class,
	Bad_Section_Table,
	Bad_Symbol_Table,
	Unsupported_Section,
}

Obj_Section_Kind :: enum {
	Unused,
	Text,
	Rodata,
	Data,
	Bss,
	// Thread-local storage (SHF_TLS): offset is into the merged TLS block.
	// SHT_NOBITS marks the zero-initialized (.tbss) part.
	Tls,
}

Obj_Section :: struct {
	index:   u32,
	name:    string,
	kind:    Obj_Section_Kind,
	align:   u64,
	// Raw section contents (nil for SHT_NOBITS).
	data:    []u8,
	offset:  u64,
	size:    u64,
	flags:   u64,
	sh_type: u32,
	link:    u32,
	info:    u32,
	entsize: u64,
}

Obj_Symbol :: struct {
	name:  string,
	shndx: u16,
	value: u64,
	size:  u64,
	bind:  u8, // STB_*
	stype: u8, // STT_*
}

Obj_Reloc :: struct {
	target: u32, // section index the relocation applies to
	offset: u64,
	rtype:  u32,
	sym:    u32,
	addend: i64,
}

Obj_File :: struct {
	sections:     []Obj_Section, // full section table; unmerged sections have kind .Unused
	symbols:      []Obj_Symbol,
	relocations:  []Obj_Reloc,
	symtab_index: u32,
}

OBJ_SHT_SYMTAB :: u32(2)
OBJ_SHT_STRTAB :: u32(3)
OBJ_SHT_RELA   :: u32(4)
OBJ_SHT_NOTE   :: u32(7)
OBJ_SHT_NOBITS :: u32(8)

OBJ_SHF_WRITE     :: u64(0x1)
OBJ_SHF_ALLOC     :: u64(0x2)
OBJ_SHF_EXECINSTR :: u64(0x4)
OBJ_SHF_TLS       :: u64(0x400)

OBJ_EM_X86_64 :: u16(62)
OBJ_ET_REL    :: u16(1)

OBJ_SHN_UNDEF  :: u16(0)
OBJ_SHN_ABS    :: u16(0xfff1)
OBJ_SHN_COMMON :: u16(0xfff2)

OBJ_STB_LOCAL   :: u8(0)
OBJ_STB_GLOBAL  :: u8(1)
OBJ_STB_WEAK    :: u8(2)
OBJ_STT_SECTION :: u8(3)
OBJ_STT_FILE    :: u8(4)

@(private)
obj_u16 :: proc(b: []u8, off: int) -> u16 {
	return u16(b[off]) | u16(b[off + 1]) << 8
}

@(private)
obj_u32 :: proc(b: []u8, off: int) -> u32 {
	return u32(b[off]) | u32(b[off + 1]) << 8 | u32(b[off + 2]) << 16 | u32(b[off + 3]) << 24
}

@(private)
obj_u64 :: proc(b: []u8, off: int) -> u64 {
	v := u64(0)
	for i := 7; i >= 0; i -= 1 {
		v = v << 8 | u64(b[off + i])
	}
	return v
}

@(private)
obj_i64 :: proc(b: []u8, off: int) -> i64 {
	return i64(obj_u64(b, off))
}

@(private)
obj_cstr :: proc(b: []u8, off: int) -> string {
	if off < 0 || off >= len(b) {
		return ""
	}
	end := off
	for end < len(b) && b[end] != 0 {
		end += 1
	}
	return string(b[off:end])
}

@(private)
obj_sh_at :: proc(data: []u8, shoff, shentsize, i: int) -> []u8 {
	off := shoff + i * shentsize
	return data[off:off + 64]
}

obj_destroy :: proc(f: ^Obj_File) {
	delete(f.sections)
	delete(f.symbols)
	delete(f.relocations)
	f.sections = nil
	f.symbols = nil
	f.relocations = nil
}

// obj_parse reads an ELF64 x86-64 relocatable object. All slices and strings
// point into `data`, which must outlive the returned Obj_File.
obj_parse :: proc(data: []u8) -> (f: Obj_File, err: Obj_Error) {
	if len(data) < 64 {
		return f, .Truncated
	}
	if data[0] != 0x7F || data[1] != 'E' || data[2] != 'L' || data[3] != 'F' {
		return f, .Not_Elf
	}
	if data[4] != 2 {
		return f, .Unsupported_Class
	}
	if obj_u16(data, 18) != OBJ_EM_X86_64 {
		return f, .Unsupported_Machine
	}
	if obj_u16(data, 16) != OBJ_ET_REL {
		return f, .Not_Relocatable
	}
	shoff := int(obj_u64(data, 40))
	shentsize := int(obj_u16(data, 58))
	shnum := int(obj_u16(data, 60))
	shstrndx := int(obj_u16(data, 62))
	if shentsize != 64 || shoff < 0 || shnum <= 0 || shoff + shnum * shentsize > len(data) || shstrndx < 0 || shstrndx >= shnum {
		return f, .Bad_Section_Table
	}
	strtab_sec := obj_sh_at(data, shoff, shentsize, shstrndx)
	shstr_off := int(obj_u64(strtab_sec, 24))
	shstr_size := int(obj_u64(strtab_sec, 32))
	if shstr_off < 0 || shstr_size < 0 || shstr_off + shstr_size > len(data) {
		return f, .Bad_Section_Table
	}
	shstr := data[shstr_off:shstr_off + shstr_size]

	f.sections = make([]Obj_Section, shnum)
	symtab_index := u32(0)
	found_symtab := false

	for i in 0 ..< shnum {
		h := obj_sh_at(data, shoff, shentsize, i)
		name := obj_cstr(shstr, int(obj_u32(h, 0)))
		sh_type := obj_u32(h, 4)
		flags := obj_u64(h, 8)
		off := int(obj_u64(h, 24))
		size := int(obj_u64(h, 32))
		link := obj_u32(h, 40)
		info := obj_u32(h, 44)
		align := obj_u64(h, 48)
		entsize := obj_u64(h, 56)
		if sh_type != OBJ_SHT_NOBITS {
			if off < 0 || size < 0 || off + size > len(data) {
				obj_destroy(&f)
				return f, .Bad_Section_Table
			}
		}

		kind := Obj_Section_Kind.Unused
		if sh_type == OBJ_SHT_SYMTAB && !found_symtab {
			symtab_index = u32(i)
			found_symtab = true
		}
		if flags & OBJ_SHF_ALLOC != 0 && sh_type != OBJ_SHT_NOTE {
			if flags & OBJ_SHF_TLS != 0 {
				// Thread-local sections are merged into the image's TLS block.
				kind = .Tls
			} else if sh_type == OBJ_SHT_NOBITS {
				if flags & OBJ_SHF_WRITE != 0 {
					kind = .Bss
				}
			} else if flags & OBJ_SHF_EXECINSTR != 0 {
				kind = .Text
			} else if flags & OBJ_SHF_WRITE != 0 {
				kind = .Data
			} else {
				kind = .Rodata
			}
		}
		sec_data: []u8 = nil
		if sh_type != OBJ_SHT_NOBITS && size > 0 {
			sec_data = data[off:off + size]
		}
		f.sections[i] = Obj_Section{
			index = u32(i),
			name = name,
			kind = kind,
			align = align,
			data = sec_data,
			offset = u64(off),
			size = u64(size),
			flags = flags,
			sh_type = sh_type,
			link = link,
			info = info,
			entsize = entsize,
		}
	}

	if !found_symtab {
		return f, .Bad_Symbol_Table
	}
	f.symtab_index = symtab_index

	// Symbol table.
	st := f.sections[symtab_index]
	if st.link >= u32(len(f.sections)) || st.data == nil && st.size > 0 || st.size % 24 != 0 {
		return f, .Bad_Symbol_Table
	}
	strtab := f.sections[st.link]
	if strtab.sh_type != OBJ_SHT_STRTAB {
		return f, .Bad_Symbol_Table
	}
	sym_count := int(st.size / 24)
	f.symbols = make([]Obj_Symbol, sym_count)
	for i in 0 ..< sym_count {
		off := i * 24
		info := st.data[off + 4]
		f.symbols[i] = Obj_Symbol{
			name = obj_cstr(strtab.data, int(obj_u32(st.data, off))),
			shndx = obj_u16(st.data, off + 6),
			value = obj_u64(st.data, off + 8),
			size = obj_u64(st.data, off + 16),
			bind = info >> 4,
			stype = info & 0xf,
		}
	}

	// RELA relocations applying to sections we care about.
	relocs: [dynamic]Obj_Reloc
	for s in f.sections {
		if s.sh_type != OBJ_SHT_RELA || s.info >= u32(len(f.sections)) {
			continue
		}
		if f.sections[s.info].kind == .Unused {
			continue
		}
		if s.link != symtab_index || s.data == nil || s.size % 24 != 0 {
			continue
		}
		for i in 0 ..< int(s.size / 24) {
			off := i * 24
			info64 := obj_u64(s.data, off + 8)
			append(&relocs, Obj_Reloc{
				target = s.info,
				offset = obj_u64(s.data, off),
				rtype = u32(info64 & 0xffffffff),
				sym = u32(info64 >> 32),
				addend = obj_i64(s.data, off + 16),
			})
		}
	}
	f.relocations = relocs[:]
	return f, .None
}
