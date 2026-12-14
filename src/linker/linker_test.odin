package linker

import "core:testing"
import "../object/elf"

@(test)
test_link_static_resolves_pc32 :: proc(t: ^testing.T) {
	text := []u8{0xE8, 0, 0, 0, 0}
	relocs := []elf.Relocation{
		{offset = 1, kind = .PC32, target = .Text, addend = -4},
	}
	image, err := link_static(Static_Image{
		text = text,
		rodata = nil,
		data = nil,
		entry_offset = 0,
		relocations = relocs,
	})
	defer delete(image)
	testing.expect_value(t, err, Link_Error.None)
	if err != .None {
		return
	}
	testing.expect_value(t, image[0], u8(0x7F))
	testing.expect_value(t, image[1], u8('E'))
	testing.expect_value(t, image[2], u8('L'))
	testing.expect_value(t, image[3], u8('F'))
	// Text is placed at the first page-aligned file offset (0x1000).
	testing.expect(t, len(image) >= 0x1005)
	testing.expect_value(t, image[0x1001], u8(0xFB))
	testing.expect_value(t, image[0x1002], u8(0xFF))
	testing.expect_value(t, image[0x1003], u8(0xFF))
	testing.expect_value(t, image[0x1004], u8(0xFF))
}

@(test)
test_link_static_rejects_external_symbols :: proc(t: ^testing.T) {
	text := []u8{0xE8, 0, 0, 0, 0}
	relocs := []elf.Relocation{
		{offset = 1, kind = .PLT32, target = .Symbol, symbol = "puts", addend = -4},
	}
	_, err := link_static(Static_Image{
		text = text, rodata = nil, data = nil, entry_offset = 0, relocations = relocs,
	})
	testing.expect_value(t, err, Link_Error.External_Symbol_Unsupported)
}
