package elf

// Minimal ELF64 writer for statically laid-out Linux x86-64 executables.
// Each segment must start on a page boundary. No section headers are emitted.

PAGE_SIZE :: u64(0x1000)
ELF_HEADER_SIZE :: 64
PROGRAM_HEADER_SIZE :: 56

PF_Execute :: u32(0x1)
PF_Write   :: u32(0x2)
PF_Read    :: u32(0x4)

EM_X86_64 :: u16(62)
ET_EXEC   :: u16(2)
PT_LOAD   :: u32(1)

Error :: enum {
	None,
	No_Segments,
	Unaligned_Vaddr,
	Invalid_Mem_Size,
	Entry_Outside_Executable,
}

Executable_Segment :: struct {
	vaddr: u64,
	data: []u8,
	flags: u32,
	// mem_size of 0 means len(data). Must be >= len(data).
	mem_size: u64,
}

@(private)
align_up :: proc(n, alignment: u64) -> u64 {
	return (n + alignment - 1) & ~(alignment - 1)
}

@(private)
put_u16 :: proc(buf: []u8, off: int, v: u16) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
}

@(private)
put_u32 :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v)
	buf[off + 1] = u8(v >> 8)
	buf[off + 2] = u8(v >> 16)
	buf[off + 3] = u8(v >> 24)
}

@(private)
put_u64 :: proc(buf: []u8, off: int, v: u64) {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> (8 * u32(i)))
	}
}

// build_executable lays out the given segments at page-aligned file offsets and
// returns a complete ET_EXEC image. The entry must lie inside an executable segment.
build_executable :: proc(entry: u64, segments: []Executable_Segment) -> (file: []u8, err: Error) {
	if len(segments) == 0 {
		return nil, .No_Segments
	}

	phnum := len(segments)
	headers_size := u64(ELF_HEADER_SIZE + PROGRAM_HEADER_SIZE * phnum)

	offsets := make([]u64, phnum)
	defer delete(offsets)
	mem_sizes := make([]u64, phnum)
	defer delete(mem_sizes)

	entry_ok := false
	cursor := headers_size
	total := headers_size

	for seg, i in segments {
		if seg.vaddr % PAGE_SIZE != 0 {
			return nil, .Unaligned_Vaddr
		}
		ms := seg.mem_size if seg.mem_size != 0 else u64(len(seg.data))
		if ms < u64(len(seg.data)) {
			return nil, .Invalid_Mem_Size
		}
		if (seg.flags & PF_Execute) != 0 && entry >= seg.vaddr && entry < seg.vaddr + ms {
			entry_ok = true
		}

		off := align_up(cursor, PAGE_SIZE)
		offsets[i] = off
		mem_sizes[i] = ms

		end := off + u64(len(seg.data))
		if end > total {
			total = end
		}
		// Advance at least one byte so a following zero-filesize segment cannot reuse
		// the same file offset.
		cursor = off + max(u64(len(seg.data)), 1)
	}

	if !entry_ok {
		return nil, .Entry_Outside_Executable
	}

	file = make([]u8, int(total))

	// ELF header
	file[0] = 0x7F
	file[1] = 'E'
	file[2] = 'L'
	file[3] = 'F'
	file[4] = 2 // ELFCLASS64
	file[5] = 1 // ELFDATA2LSB
	file[6] = 1 // EV_CURRENT
	file[7] = 0 // ELFOSABI_SYSV

	put_u16(file, 16, ET_EXEC)
	put_u16(file, 18, EM_X86_64)
	put_u32(file, 20, 1) // EV_CURRENT
	put_u64(file, 24, entry)
	put_u64(file, 32, u64(ELF_HEADER_SIZE)) // e_phoff
	put_u64(file, 40, 0)                    // e_shoff
	put_u32(file, 48, 0)                    // e_flags
	put_u16(file, 52, u16(ELF_HEADER_SIZE)) // e_ehsize
	put_u16(file, 54, u16(PROGRAM_HEADER_SIZE))
	put_u16(file, 56, u16(phnum))
	put_u16(file, 58, 0) // e_shentsize
	put_u16(file, 60, 0) // e_shnum
	put_u16(file, 62, 0) // e_shstrndx

	// Program headers and segment payloads
	for seg, i in segments {
		ph := ELF_HEADER_SIZE + PROGRAM_HEADER_SIZE * i
		put_u32(file, ph + 0, PT_LOAD)
		put_u32(file, ph + 4, seg.flags)
		put_u64(file, ph + 8, offsets[i])
		put_u64(file, ph + 16, seg.vaddr)
		put_u64(file, ph + 24, seg.vaddr) // p_paddr
		put_u64(file, ph + 32, u64(len(seg.data)))
		put_u64(file, ph + 40, mem_sizes[i])
		put_u64(file, ph + 48, PAGE_SIZE)

		if len(seg.data) > 0 {
			dst := int(offsets[i]) + len(seg.data)
			copy(file[int(offsets[i]):dst], seg.data)
		}
	}

	return file, .None
}
