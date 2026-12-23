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

@(test)
test_link_static_large_text_does_not_overlap_rodata :: proc(t: ^testing.T) {
	text := make([]u8, 5 + 0x1200)
	defer delete(text)
	text[0] = 0x48 // mov rax, [rip+disp32]
	text[1] = 0x8B
	text[2] = 0x05
	relocs := []elf.Relocation{
		{offset = 3, kind = .PC32, target = .Rodata, addend = -4},
	}
	rodata := []u8{'o', 'k'}
	image, err := link_static(Static_Image{
		text = text,
		rodata = rodata,
		data = nil,
		entry_offset = 0,
		relocations = relocs,
	})
	defer delete(image)
	testing.expect_value(t, err, Link_Error.None)
	if err != .None {
		return
	}
	// Text spans > 0x1000 bytes, so rodata must be placed at 0x402000, not 0x401000.
	disp := i32(u32(image[0x1003]) | (u32(image[0x1004]) << 8) | (u32(image[0x1005]) << 16) | (u32(image[0x1006]) << 24))
	// rip after instruction is text_vaddr + 7; target should be 0x402000.
	testing.expect_value(t, i64(0x400000) + 7 + i64(disp), i64(0x402000))
}

@(test)
test_tlsdesc_relax_lea_to_local_exec :: proc(t: ^testing.T) {
	// `lea descriptor(%rip), %rax` (48 8d 05 disp32) followed by a nop.
	buf := []u8{0x48, 0x8d, 0x05, 0x00, 0x00, 0x00, 0x00, 0x90}
	ok := tlsdesc_relax_lea(buf, 3, -16)
	testing.expect(t, ok)
	// `mov $tpoff, %eax` with the offset sign-extended from imm32.
	testing.expect_value(t, buf[0], u8(0x48))
	testing.expect_value(t, buf[1], u8(0xc7))
	testing.expect_value(t, buf[2], u8(0xc0))
	testing.expect_value(t, i32(u32(buf[3]) | (u32(buf[4]) << 8) | (u32(buf[5]) << 16) | (u32(buf[6]) << 24)), i32(-16))

	// A different instruction at the field is rejected and left untouched.
	bad := []u8{0x48, 0x8b, 0x05, 0x11, 0x22, 0x33, 0x44}
	testing.expect(t, !tlsdesc_relax_lea(bad, 3, 0))
	testing.expect_value(t, bad[1], u8(0x8b))
	testing.expect_value(t, bad[3], u8(0x11))

	// A field too close to the buffer edges is rejected.
	short := []u8{0x8d, 0x05, 0, 0}
	testing.expect(t, !tlsdesc_relax_lea(short, 1, 0))
}
