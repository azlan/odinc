package linker

import "../object/elf"

// Built-in static linker for self-contained Linux x86-64 images (no external
// symbols, no libc). Dynamic/libc linking still uses the system linker fallback.

TEXT_VADDR   :: u64(0x400000)
RODATA_VADDR :: u64(0x401000)
DATA_VADDR   :: u64(0x402000)

Static_Image :: struct {
	text: []u8,
	rodata: []u8,
	data: []u8,
	entry_offset: int,
	relocations: []elf.Relocation,
}

Link_Error :: enum {
	None,
	Empty_Text,
	External_Symbol_Unsupported,
	Unsupported_Relocation,
	Image_Layout_Failed,
}

@(private)
link_put_u32 :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

// link_static resolves PC32 references against fixed section virtual addresses,
// then writes a statically laid-out ELF executable. It mutates image.text in place.
link_static :: proc(image: Static_Image) -> (file: []u8, err: Link_Error) {
	if len(image.text) == 0 {
		return nil, .Empty_Text
	}

	for rel in image.relocations {
		base := u64(0)
		#partial switch rel.target {
		case .Text:
			base = TEXT_VADDR
		case .Rodata:
			base = RODATA_VADDR
		case .Data:
			base = DATA_VADDR
		case .Bss, .Symbol:
			return nil, .External_Symbol_Unsupported
		}

		#partial switch rel.kind {
		case .PC32:
			if rel.offset + 4 > u64(len(image.text)) {
				return nil, .Unsupported_Relocation
			}
			p := i64(TEXT_VADDR) + i64(rel.offset)
			s := i64(base)
			value := s + rel.addend - p
			link_put_u32(image.text, int(rel.offset), u32(i32(value)))
		case .PLT32:
			return nil, .Unsupported_Relocation
		}
	}

	entry := TEXT_VADDR + u64(image.entry_offset)

	segments: [3]elf.Executable_Segment
	count := 0
	segments[count] = elf.Executable_Segment{
		vaddr = TEXT_VADDR,
		data = image.text,
		flags = elf.PF_Read | elf.PF_Execute,
	}
	count += 1
	if len(image.rodata) > 0 {
		segments[count] = elf.Executable_Segment{
			vaddr = RODATA_VADDR,
			data = image.rodata,
			flags = elf.PF_Read,
		}
		count += 1
	}
	if len(image.data) > 0 {
		segments[count] = elf.Executable_Segment{
			vaddr = DATA_VADDR,
			data = image.data,
			flags = elf.PF_Read | elf.PF_Write,
		}
		count += 1
	}

	out, elf_err := elf.build_executable(entry, segments[:count])
	if elf_err != .None {
		return nil, .Image_Layout_Failed
	}
	return out, .None
}
