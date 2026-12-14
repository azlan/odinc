package elf

import "core:testing"

@(private)
get_u16 :: proc(buf: []u8, off: int) -> u16 {
	return u16(buf[off]) | (u16(buf[off + 1]) << 8)
}

@(private)
get_u32 :: proc(buf: []u8, off: int) -> u32 {
	return u32(buf[off]) | (u32(buf[off + 1]) << 8) | (u32(buf[off + 2]) << 16) | (u32(buf[off + 3]) << 24)
}

@(private)
get_u64 :: proc(buf: []u8, off: int) -> u64 {
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(buf[off + i]) << (8 * u32(i))
	}
	return v
}

@(test)
test_build_executable_layout :: proc(t: ^testing.T) {
	code := []u8{0xC3}
	data := []u8{'h', 'i'}

	segments := []Executable_Segment{
		{vaddr = 0x400000, data = code, flags = PF_Read | PF_Execute},
		{vaddr = 0x401000, data = data, flags = PF_Read},
	}

	file, err := build_executable(0x400000, segments)
	defer delete(file)

	testing.expect_value(t, err, Error.None)
	if err != .None {
		return
	}

	testing.expect_value(t, file[0], u8(0x7F))
	testing.expect_value(t, file[1], u8('E'))
	testing.expect_value(t, file[2], u8('L'))
	testing.expect_value(t, file[3], u8('F'))
	testing.expect_value(t, file[4], u8(2))
	testing.expect_value(t, get_u16(file, 16), ET_EXEC)
	testing.expect_value(t, get_u16(file, 18), EM_X86_64)
	testing.expect_value(t, get_u64(file, 24), u64(0x400000))
	testing.expect_value(t, get_u64(file, 32), u64(64))
	testing.expect_value(t, get_u16(file, 54), u16(56))
	testing.expect_value(t, get_u16(file, 56), u16(2))

	ph0 := 64
	testing.expect_value(t, get_u32(file, ph0 + 0), PT_LOAD)
	testing.expect_value(t, get_u32(file, ph0 + 4), PF_Read | PF_Execute)
	testing.expect_value(t, get_u64(file, ph0 + 8), u64(0x1000))
	testing.expect_value(t, get_u64(file, ph0 + 16), u64(0x400000))
	testing.expect_value(t, get_u64(file, ph0 + 32), u64(1))
	testing.expect_value(t, get_u64(file, ph0 + 40), u64(1))
	testing.expect_value(t, get_u64(file, ph0 + 48), PAGE_SIZE)

	ph1 := 64 + 56
	testing.expect_value(t, get_u32(file, ph1 + 4), PF_Read)
	testing.expect_value(t, get_u64(file, ph1 + 8), u64(0x2000))
	testing.expect_value(t, get_u64(file, ph1 + 16), u64(0x401000))
	testing.expect_value(t, get_u64(file, ph1 + 32), u64(2))

	testing.expect_value(t, len(file), 0x2002)
	testing.expect_value(t, file[0x1000], u8(0xC3))
	testing.expect_value(t, file[0x2000], u8('h'))
	testing.expect_value(t, file[0x2001], u8('i'))
}

@(test)
test_build_executable_rejects_bad_input :: proc(t: ^testing.T) {
	code := []u8{0xC3}

	_, err_empty := build_executable(0x400000, nil)
	testing.expect_value(t, err_empty, Error.No_Segments)

	unaligned := []Executable_Segment{
		{vaddr = 0x400100, data = code, flags = PF_Read | PF_Execute},
	}
	_, err_unaligned := build_executable(0x400100, unaligned)
	testing.expect_value(t, err_unaligned, Error.Unaligned_Vaddr)

	no_exec := []Executable_Segment{
		{vaddr = 0x400000, data = code, flags = PF_Read | PF_Write},
	}
	_, err_entry := build_executable(0x400000, no_exec)
	testing.expect_value(t, err_entry, Error.Entry_Outside_Executable)

	invalid := []Executable_Segment{
		{vaddr = 0x400000, data = code, flags = PF_Read | PF_Execute, mem_size = 1},
		{vaddr = 0x401000, data = []u8{1, 2}, flags = PF_Read, mem_size = 1},
	}
	_, err_invalid := build_executable(0x400000, invalid)
	testing.expect_value(t, err_invalid, Error.Invalid_Mem_Size)
}
