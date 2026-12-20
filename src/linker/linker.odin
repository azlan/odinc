package linker

import "../object/elf"

// Built-in static linker for self-contained Linux x86-64 images (no external
// symbols, no libc). Dynamic/libc linking still uses the system linker fallback.

TEXT_VADDR :: u64(0x400000)

@(private)
link_align_page :: proc(v: u64) -> u64 {
	p := elf.PAGE_SIZE
	return (v + p - 1) & ~(p - 1)
}

// link_align_section aligns a segment's virtual address to both the page size
// and the largest declared global alignment in it.
@(private)
link_align_section :: proc(v: u64, alignment: int) -> u64 {
	a := u64(elf.PAGE_SIZE)
	if alignment > 0 && u64(alignment) > a {
		a = u64(alignment)
	}
	return (v + a - 1) & ~(a - 1)
}

Static_Image :: struct {
	text: []u8,
	rodata: []u8,
	data: []u8,
	entry_offset: int,
	relocations: []elf.Relocation,
	// Maximum storage alignment of .rodata and .data globals (an
	// `@(align=N)` declaration). Each segment gets its own page-aligned
	// file offset, so raising the virtual address alignment costs nothing.
	rodata_align: int,
	data_align: int,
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

@(private)
link_put_u64 :: proc(buf: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> (8 * u32(i)))
	}
}

// link_static resolves PC32 references against fixed section virtual addresses,
// then writes a statically laid-out ELF executable. It mutates image.text in place.
link_static :: proc(image: Static_Image) -> (file: []u8, err: Link_Error) {
	if len(image.text) == 0 {
		return nil, .Empty_Text
	}

	// Lay out each segment on a fresh page after the previous segment's bytes so
	// arbitrarily large text/rodata/data images never overlap.
	text_vaddr := TEXT_VADDR
	rodata_vaddr := link_align_section(text_vaddr + u64(len(image.text)), image.rodata_align)
	data_vaddr := link_align_section(rodata_vaddr + u64(len(image.rodata)), image.data_align)

	for rel in image.relocations {
		base := u64(0)
		#partial switch rel.target {
		case .Text:
			base = text_vaddr
		case .Rodata:
			base = rodata_vaddr
		case .Data:
			base = data_vaddr
		case .Bss, .Symbol:
			return nil, .External_Symbol_Unsupported
		}

		#partial switch rel.kind {
		case .PC32:
			if rel.offset + 4 > u64(len(image.text)) {
				return nil, .Unsupported_Relocation
			}
			p := i64(text_vaddr) + i64(rel.offset)
			s := i64(base)
			value := s + rel.addend - p
			link_put_u32(image.text, int(rel.offset), u32(i32(value)))
		case .Abs64:
			value := u64(i64(base) + rel.addend)
			#partial switch rel.reloc_section {
			case .Data:
				if rel.offset + 8 > u64(len(image.data)) {
					return nil, .Unsupported_Relocation
				}
				link_put_u64(image.data, int(rel.offset), value)
			case .Rodata:
				if rel.offset + 8 > u64(len(image.rodata)) {
					return nil, .Unsupported_Relocation
				}
				link_put_u64(image.rodata, int(rel.offset), value)
			case:
				if rel.offset + 8 > u64(len(image.text)) {
					return nil, .Unsupported_Relocation
				}
				link_put_u64(image.text, int(rel.offset), value)
			}
		case .PLT32:
			return nil, .Unsupported_Relocation
		}
	}

	entry := text_vaddr + u64(image.entry_offset)

	segments: [3]elf.Executable_Segment
	count := 0
	segments[count] = elf.Executable_Segment{
		vaddr = text_vaddr,
		data = image.text,
		flags = elf.PF_Read | elf.PF_Execute,
	}
	count += 1
	if len(image.rodata) > 0 {
		segments[count] = elf.Executable_Segment{
			vaddr = rodata_vaddr,
			data = image.rodata,
			flags = elf.PF_Read,
		}
		count += 1
	}
	if len(image.data) > 0 {
		segments[count] = elf.Executable_Segment{
			vaddr = data_vaddr,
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
