package linker

import "core:testing"
import "../object/elf"

// Tests for the `ar` reader, the ELF object reader and the archive merge. The
// fixtures are real ELF objects built by the project's own object writer, so
// the reader is checked against an independent implementation of the format.

@(private)
Test_Member :: struct {
	name: string,
	data: []u8,
}

@(private)
t_u32_be :: proc(buf: []u8, off: int, v: u32) {
	buf[off + 0] = u8(v >> 24)
	buf[off + 1] = u8(v >> 16)
	buf[off + 2] = u8(v >> 8)
	buf[off + 3] = u8(v)
}

@(private)
t_pad_field :: proc(buf: []u8, off, width: int, s: string) {
	for i in 0 ..< width {
		buf[off + i] = ' '
	}
	for i in 0 ..< min(len(s), width) {
		buf[off + i] = s[i]
	}
}

@(private)
t_pad_int :: proc(buf: []u8, off, width, v: int) {
	for i in 0 ..< width {
		buf[off + i] = ' '
	}
	digits: [24]u8
	n := 0
	vv := v
	if vv == 0 {
		digits[0] = '0'
		n = 1
	}
	for vv > 0 {
		digits[n] = u8('0' + vv % 10)
		n += 1
		vv /= 10
	}
	for i in 0 ..< n {
		buf[off + n - 1 - i] = digits[i]
	}
}

// ar_build writes a GNU ar archive with a symbol index (like `ar rcs`).
@(private)
ar_build :: proc(members: []Test_Member) -> []u8 {
	// Symbol index: count, member header offsets, NUL-terminated names.
	sym_count := 0
	for m in members {
		sym_count += 1
	}
	index_size := 4 + 4 * sym_count
	for m in members {
		index_size += len(m.name) // one exported symbol per member: its name
		index_size += 1
	}
	total := 8 + 60 + index_size
	if (60 + index_size) % 2 != 0 {
		total += 1
	}
	for m in members {
		total += 60 + len(m.data)
		if len(m.data) % 2 != 0 {
			total += 1
		}
	}
	buf := make([]u8, total)
	copy(buf[0:8], "!<arch>\n")

	// Index member header.
	off := 8
	hdr := buf[off:off + 60]
	t_pad_field(hdr, 0, 16, "/")
	t_pad_int(hdr, 48, 10, index_size)
	hdr[58] = '`'
	hdr[59] = '\n'
	off += 60
	t_u32_be(buf, off, u32(sym_count))
	member_hdr_offsets := make([]int, len(members))
	defer delete(member_hdr_offsets)
	cursor := off + index_size
	if cursor % 2 != 0 { cursor += 1 }
	for m, i in members {
		member_hdr_offsets[i] = cursor
		cursor += 60 + len(m.data)
		if len(m.data) % 2 != 0 {
			cursor += 1
		}
	}
	for m, i in members {
		t_u32_be(buf, off + 4 + i * 4, u32(member_hdr_offsets[i]))
	}
	name_cursor := off + 4 + sym_count * 4
	for m in members {
		copy(buf[name_cursor:name_cursor + len(m.name)], m.name)
		name_cursor += len(m.name) + 1
	}
	off += index_size
	if off % 2 != 0 {
		off += 1
	}

	for m in members {
		h := buf[off:off + 60]
		t_pad_field(h, 0, 16, m.name)
		h[len(m.name)] = '/' if len(m.name) < 16 else h[len(m.name)]
		t_pad_int(h, 48, 10, len(m.data))
		h[58] = '`'
		h[59] = '\n'
		off += 60
		copy(buf[off:off + len(m.data)], m.data)
		off += len(m.data)
		if off % 2 != 0 {
			off += 1
		}
	}
	return buf
}

@(test)
test_archive_parse_index_and_members :: proc(t: ^testing.T) {
	first := []u8{1, 2, 3, 4}
	second := []u8{5, 6, 7}
	archive_bytes := ar_build([]Test_Member{
		{name = "first_fn", data = first},
		{name = "second_fn", data = second},
	})
	defer delete(archive_bytes)

	a, err := archive_parse("test.a", archive_bytes)
	defer archive_destroy(&a)
	testing.expect_value(t, err, Archive_Error.None)
	testing.expect_value(t, len(a.members), 2)
	testing.expect_value(t, a.members[0].name, "first_fn")
	testing.expect_value(t, len(a.members[0].data), 4)
	testing.expect_value(t, a.members[1].name, "second_fn")
	testing.expect_value(t, len(a.symbols), 2)
	testing.expect_value(t, a.symbols[0].name, "first_fn")
	testing.expect_value(t, a.symbols[0].member, 0)
	testing.expect_value(t, a.symbols[1].name, "second_fn")
	testing.expect_value(t, a.symbols[1].member, 1)
}

@(test)
test_merge_pulls_archive_member :: proc(t: ^testing.T) {
	// Member defines arch_fn and references external_fn (satisfied by libc
	// at the dynamic-link stage).
	object, w_err := elf.write_object(elf.Object_Input{
		text = []u8{0xC3},
		bss_size = 8,
		symbols = []elf.Symbol{
			{name = "arch_fn", section = .Text, value = 0, size = 1, binding = .Global, sym_type = .Func},
			{name = "arch_bss", section = .Bss, value = 0, size = 8, binding = .Global, sym_type = .Object},
		},
		relocations = []elf.Relocation{
			{offset = 0, kind = .PLT32, target = .Symbol, symbol = "external_fn", addend = -4},
		},
	})
	defer delete(object)
	testing.expect_value(t, w_err, elf.Object_Error.None)

	archive_bytes := ar_build([]Test_Member{{name = "arch_fn", data = object}})
	defer delete(archive_bytes)

	// Program object: 5-byte call to arch_fn.
	text := []u8{0xE8, 0, 0, 0, 0}
	merged, m_err := merge_archives(Merge_Input{
		text = text,
		relocations = []elf.Relocation{
			{offset = 1, kind = .PLT32, target = .Symbol, symbol = "arch_fn", addend = -4},
		},
		symbols = []elf.Symbol{
			{name = "main", section = .Text, value = 0, binding = .Global, sym_type = .Func},
		},
		archives = []Archive_Input{{path = "test.a", data = archive_bytes}},
	})
	defer merge_destroy(&merged)
	testing.expect_value(t, m_err, Merge_Error.None)
	testing.expect_value(t, merged.pulled, 1)
	// The member's .text is 16-byte aligned after the 5-byte program stub.
	testing.expect_value(t, len(merged.text), 17)
	def, defined := merged.symbols["arch_fn"]
	testing.expect(t, defined)
	if defined {
		testing.expect_value(t, def.section, elf.Obj_Section_Kind.Text)
		testing.expect_value(t, def.offset, u64(16))
	}
	_, bss_defined := merged.symbols["arch_bss"]
	testing.expect(t, bss_defined)
	testing.expect(t, merged.bss_size >= 8)
	testing.expect_value(t, len(merged.undefined), 1)
	if len(merged.undefined) == 1 {
		testing.expect_value(t, merged.undefined[0], "external_fn")
	}
}
