package elf

// Minimal reader for the dynamic symbol table of shared libraries. The linker
// uses it to verify that a symbol left undefined by the program and its
// archives is actually provided by one of the DT_NEEDED libraries (instead of
// silently producing an executable the dynamic loader will reject).

DT_NULL     :: i64(0)
DT_NEEDED   :: i64(1)
DT_HASH     :: i64(4)
DT_STRTAB   :: i64(5)
DT_SYMTAB   :: i64(6)
DT_SONAME   :: i64(14)
DT_GNU_HASH :: i64(0x6ffffef5)

SHARED_SHT_DYNAMIC :: u32(6)
SHARED_SHT_DYNSYM  :: u32(11)
SHARED_PT_LOAD    :: u32(1)
SHARED_PT_DYNAMIC :: u32(2)

Shared_Info :: struct {
	soname:  string,
	needed:  []string,
	symbols: []string, // defined global/weak dynamic symbol names
}

shared_info_destroy :: proc(s: ^Shared_Info) {
	delete(s.needed)
	delete(s.symbols)
	s.needed = nil
	s.symbols = nil
}

@(private)
shared_vaddr_to_off :: proc(data: []u8, phoff, phnum, phentsize: int, vaddr: u64) -> (int, bool) {
	for i in 0 ..< phnum {
		off := phoff + i * phentsize
		if obj_u32(data, off) != SHARED_PT_LOAD {
			continue
		}
		p_offset := obj_u64(data, off + 8)
		p_vaddr := obj_u64(data, off + 16)
		p_filesz := obj_u64(data, off + 32)
		if vaddr >= p_vaddr && vaddr < p_vaddr + p_filesz {
			return int(p_offset + (vaddr - p_vaddr)), true
		}
	}
	return 0, false
}

// shared_object_parse extracts the SONAME, DT_NEEDED names and defined dynamic
// symbols from an ELF64 x86-64 shared object or executable. Strings point into
// `data`, which must outlive the result.
shared_object_parse :: proc(data: []u8) -> (info: Shared_Info, err: Obj_Error) {
	if len(data) < 64 {
		return info, .Truncated
	}
	if data[0] != 0x7F || data[1] != 'E' || data[2] != 'L' || data[3] != 'F' {
		return info, .Not_Elf
	}
	if data[4] != 2 {
		return info, .Unsupported_Class
	}
	if obj_u16(data, 18) != OBJ_EM_X86_64 {
		return info, .Unsupported_Machine
	}
	shoff := int(obj_u64(data, 40))
	shentsize := int(obj_u16(data, 58))
	shnum := int(obj_u16(data, 60))

	// Preferred path: section headers give .dynsym/.dynstr/.dynamic directly.
	if shoff > 0 && shnum > 0 && shentsize == 64 && shoff + shnum * shentsize <= len(data) {
		dynsym_i := -1
		dynamic_i := -1
		for i in 0 ..< shnum {
			h := obj_sh_at(data, shoff, shentsize, i)
			t := obj_u32(h, 4)
			if t == SHARED_SHT_DYNSYM && dynsym_i < 0 {
				dynsym_i = i
			} else if t == SHARED_SHT_DYNAMIC && dynamic_i < 0 {
				dynamic_i = i
			}
		}
		if dynsym_i >= 0 {
			h := obj_sh_at(data, shoff, shentsize, dynsym_i)
			link := int(obj_u32(h, 40))
			size := int(obj_u64(h, 32))
			off := int(obj_u64(h, 24))
			if link >= shnum || size % 24 != 0 || off + size > len(data) {
				return info, .Bad_Symbol_Table
			}
			str_h := obj_sh_at(data, shoff, shentsize, link)
			str_off := int(obj_u64(str_h, 24))
			str_size := int(obj_u64(str_h, 32))
			if str_off + str_size > len(data) {
				return info, .Bad_Symbol_Table
			}
			strtab := data[str_off:str_off + str_size]
			syms: [dynamic]string
			for i in 0 ..< size / 24 {
				e := off + i * 24
				name := obj_cstr(strtab, int(obj_u32(data, e)))
				bind := data[e + 4] >> 4
				if name == "" || obj_u16(data, e + 6) == OBJ_SHN_UNDEF {
					continue
				}
				if bind != OBJ_STB_GLOBAL && bind != OBJ_STB_WEAK {
					continue
				}
				append(&syms, name)
			}
			info.symbols = syms[:]
			if dynamic_i >= 0 {
				dh := obj_sh_at(data, shoff, shentsize, dynamic_i)
				d_off := int(obj_u64(dh, 24))
				d_size := int(obj_u64(dh, 32))
				d_link := int(obj_u32(dh, 40))
				if d_link < shnum && d_off + d_size <= len(data) && d_size % 16 == 0 {
					sh := obj_sh_at(data, shoff, shentsize, d_link)
					s_off := int(obj_u64(sh, 24))
					s_size := int(obj_u64(sh, 32))
					if s_off + s_size <= len(data) {
						strtab2 := data[s_off:s_off + s_size]
						needed: [dynamic]string
						for j in 0 ..< d_size / 16 {
							e := d_off + j * 16
							tag := obj_i64(data, e)
							val := int(obj_u64(data, e + 8))
							if tag == DT_SONAME {
								info.soname = obj_cstr(strtab2, val)
							} else if tag == DT_NEEDED {
								append(&needed, obj_cstr(strtab2, val))
							} else if tag == DT_NULL {
								break
							}
						}
						info.needed = needed[:]
					}
				}
			}
			return info, .None
		}
	}

	// Fallback: program headers + PT_DYNAMIC (no section headers).
	phoff := int(obj_u64(data, 32))
	phnum := int(obj_u16(data, 56))
	phentsize := int(obj_u16(data, 54))
	if phoff <= 0 || phnum <= 0 || phentsize != 56 || phoff + phnum * phentsize > len(data) {
		return info, .Bad_Section_Table
	}
	dyn_off := -1
	for i in 0 ..< phnum {
		off := phoff + i * phentsize
		if obj_u32(data, off) == SHARED_PT_DYNAMIC {
			dyn_off = int(obj_u64(data, off + 8))
			break
		}
	}
	if dyn_off < 0 || dyn_off >= len(data) {
		return info, .Bad_Section_Table
	}
	strtab_vaddr := u64(0)
	symtab_vaddr := u64(0)
	hash_vaddr := u64(0)
	gnu_hash_vaddr := u64(0)
	soname_off := -1
	needed_offs: [dynamic]int
	for e := dyn_off; e + 16 <= len(data); e += 16 {
		tag := obj_i64(data, e)
		val := obj_u64(data, e + 8)
		if tag == DT_NULL {
			break
		}
		switch tag {
		case DT_STRTAB:
			strtab_vaddr = val
		case DT_SYMTAB:
			symtab_vaddr = val
		case DT_HASH:
			hash_vaddr = val
		case DT_GNU_HASH:
			gnu_hash_vaddr = val
		case DT_SONAME:
			soname_off = int(val)
		case DT_NEEDED:
			append(&needed_offs, int(val))
		}
	}
	str_off, ok := shared_vaddr_to_off(data, phoff, phnum, phentsize, strtab_vaddr)
	if !ok {
		return info, .Bad_Section_Table
	}
	sym_off, ok2 := shared_vaddr_to_off(data, phoff, phnum, phentsize, symtab_vaddr)
	if !ok2 {
		return info, .Bad_Section_Table
	}
	if soname_off >= 0 {
		info.soname = obj_cstr(data, str_off + soname_off)
	}
	if len(needed_offs) > 0 {
		needed: [dynamic]string
		for n in needed_offs {
			append(&needed, obj_cstr(data, str_off + n))
		}
		info.needed = needed[:]
	}

	// Dynamic symbol count from DT_HASH (nchain) or GNU hash buckets.
	sym_count := 0
	if hash_vaddr != 0 {
		if h_off, hok := shared_vaddr_to_off(data, phoff, phnum, phentsize, hash_vaddr); hok && h_off + 8 <= len(data) {
			sym_count = int(obj_u32(data, h_off + 4))
		}
	}
	if sym_count == 0 && gnu_hash_vaddr != 0 {
		if g_off, gok := shared_vaddr_to_off(data, phoff, phnum, phentsize, gnu_hash_vaddr); gok && g_off + 16 <= len(data) {
			nbuckets := int(obj_u32(data, g_off))
			symoffset := int(obj_u32(data, g_off + 4))
			bloom_size := int(obj_u32(data, g_off + 8))
			buckets_off := g_off + 16 + bloom_size * 8
			chains_off := buckets_off + nbuckets * 4
			max_sym := symoffset
			for b in 0 ..< nbuckets {
				if buckets_off + b * 4 + 4 > len(data) {
					break
				}
				idx := int(obj_u32(data, buckets_off + b * 4))
				for idx != 0 {
					if idx > max_sym {
						max_sym = idx
					}
					c_off := chains_off + (idx - symoffset) * 4
					if c_off + 4 > len(data) {
						break
					}
					chain := obj_u32(data, c_off)
					if chain & 1 != 0 {
						break
					}
					idx += 1
				}
			}
			sym_count = max_sym + 1
		}
	}
	if sym_count > 0 && sym_off + sym_count * 24 <= len(data) {
		syms: [dynamic]string
		for i in 0 ..< sym_count {
			e := sym_off + i * 24
			name := obj_cstr(data, str_off + int(obj_u32(data, e)))
			bind := data[e + 4] >> 4
			if name == "" || obj_u16(data, e + 6) == OBJ_SHN_UNDEF {
				continue
			}
			if bind != OBJ_STB_GLOBAL && bind != OBJ_STB_WEAK {
				continue
			}
			append(&syms, name)
		}
		info.symbols = syms[:]
	}
	return info, .None
}
