package elf

import "core:testing"

@(private)
ot_u16 :: proc(buf: []u8, off: int) -> u16 {
	return u16(buf[off]) | (u16(buf[off + 1]) << 8)
}

@(private)
ot_u32 :: proc(buf: []u8, off: int) -> u32 {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

@(private)
ot_u64 :: proc(buf: []u8, off: int) -> u64 {
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(buf[off + i]) << (8 * u32(i))
	}
	return v
}

@(test)
test_write_object_layout :: proc(t: ^testing.T) {
	text := []u8{0x90, 0xC3}
	rodata := []u8{'h', 'i', 0}
	symbols := []Symbol{
		{name = "main", section = .Text, value = 0, size = 2, binding = .Global, sym_type = .Func},
	}
	relocs := []Relocation{
		{offset = 1, kind = .PC32, target = .Rodata, addend = -4},
		{offset = 3, kind = .PLT32, target = .Symbol, symbol = "puts", addend = -4},
	}

	obj, err := write_object(Object_Input{
		text = text,
		rodata = rodata,
		data = nil,
		bss_size = 0,
		symbols = symbols,
		relocations = relocs,
	})
	defer delete(obj)

	testing.expect_value(t, err, Object_Error.None)
	testing.expect_value(t, obj[0], u8(0x7F))
	testing.expect_value(t, obj[1], u8('E'))
	testing.expect_value(t, obj[2], u8('L'))
	testing.expect_value(t, obj[3], u8('F'))
	testing.expect_value(t, ot_u16(obj, 16), u16(1))  // ET_REL
	testing.expect_value(t, ot_u16(obj, 18), u16(62)) // EM_X86_64
	testing.expect_value(t, ot_u64(obj, 32), u64(0))  // e_phoff
	testing.expect_value(t, ot_u16(obj, 54), u16(0))  // e_phentsize
	testing.expect_value(t, ot_u16(obj, 58), u16(64)) // e_shentsize
	testing.expect_value(t, ot_u16(obj, 60), u16(10)) // e_shnum
	testing.expect_value(t, ot_u16(obj, 62), u16(8))  // e_shstrndx

	shoff := int(ot_u64(obj, 40))
	testing.expect(t, shoff > 0 && shoff + 10 * 64 <= len(obj))

	// .text
	sh1 := shoff + 64
	testing.expect_value(t, ot_u32(obj, sh1 + 4), u32(1)) // PROGBITS
	testing.expect_value(t, ot_u64(obj, sh1 + 8), u64(6)) // ALLOC|EXEC
	testing.expect_value(t, ot_u64(obj, sh1 + 32), u64(2))
	text_off := int(ot_u64(obj, sh1 + 24))
	testing.expect_value(t, obj[text_off], u8(0x90))
	testing.expect_value(t, obj[text_off + 1], u8(0xC3))

	// .rela.text
	sh5 := shoff + 5 * 64
	testing.expect_value(t, ot_u32(obj, sh5 + 4), u32(4)) // RELA
	testing.expect_value(t, ot_u64(obj, sh5 + 32), u64(48))
	testing.expect_value(t, ot_u32(obj, sh5 + 40), u32(6)) // link to .symtab
	testing.expect_value(t, ot_u32(obj, sh5 + 44), u32(1)) // info: .text

	// .symtab: null + 4 section symbols + main + auto-added puts = 7 entries.
	sh6 := shoff + 6 * 64
	testing.expect_value(t, ot_u32(obj, sh6 + 4), u32(2)) // SYMTAB
	testing.expect_value(t, ot_u64(obj, sh6 + 32), u64(7 * 24))
	testing.expect_value(t, ot_u32(obj, sh6 + 40), u32(7)) // link to .strtab
	testing.expect_value(t, ot_u32(obj, sh6 + 44), u32(5)) // first global index
	sym_off := int(ot_u64(obj, sh6 + 24))

	// main symbol
	main_sym := sym_off + 5 * 24
	testing.expect_value(t, obj[main_sym + 4], u8(0x12)) // GLOBAL FUNC
	testing.expect_value(t, ot_u16(obj, main_sym + 6), u16(1))
	testing.expect_value(t, ot_u64(obj, main_sym + 16), u64(2))

	// puts auto-added undefined global NOTYPE
	puts_sym := sym_off + 6 * 24
	testing.expect_value(t, obj[puts_sym + 4], u8(0x10)) // GLOBAL NOTYPE
	testing.expect_value(t, ot_u16(obj, puts_sym + 6), u16(0))
	testing.expect(t, ot_u32(obj, puts_sym + 0) != 0)
}
