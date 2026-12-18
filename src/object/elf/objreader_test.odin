package elf

import "core:testing"

@(test)
test_obj_reader_roundtrip :: proc(t: ^testing.T) {
	object, w_err := write_object(Object_Input{
		text = []u8{0x90, 0xC3},
		rodata = []u8{'h', 'i', 0},
		data = []u8{7, 8, 9, 10},
		bss_size = 16,
		symbols = []Symbol{
			{name = "obj_fn", section = .Text, value = 0, size = 2, binding = .Global, sym_type = .Func},
			{name = "obj_data", section = .Data, value = 0, size = 4, binding = .Global, sym_type = .Object},
		},
		relocations = []Relocation{
			{offset = 1, kind = .PC32, target = .Rodata, addend = -4},
			{offset = 5, kind = .PLT32, target = .Symbol, symbol = "external_fn", addend = -4},
		},
	})
	defer delete(object)
	testing.expect_value(t, w_err, Object_Error.None)

	obj, r_err := obj_parse(object)
	defer obj_destroy(&obj)
	testing.expect_value(t, r_err, Obj_Error.None)

	text_ok := false
	rodata_ok := false
	data_ok := false
	bss_ok := false
	for sec in obj.sections {
		switch sec.kind {
		case .Text:
			text_ok = text_ok || (len(sec.data) == 2 && sec.data[0] == 0x90)
		case .Rodata:
			rodata_ok = rodata_ok || (len(sec.data) == 3 && sec.data[0] == 'h')
		case .Data:
			data_ok = data_ok || (len(sec.data) == 4 && sec.data[3] == 10)
		case .Bss:
			bss_ok = bss_ok || sec.size == 16
		case .Tls, .Unused:
		}
	}
	testing.expect(t, text_ok)
	testing.expect(t, rodata_ok)
	testing.expect(t, data_ok)
	testing.expect(t, bss_ok)

	found_fn := false
	found_external := false
	for sym in obj.symbols {
		if sym.name == "obj_fn" && sym.bind == OBJ_STB_GLOBAL {
			found_fn = true
		}
		if sym.name == "external_fn" && sym.shndx == OBJ_SHN_UNDEF {
			found_external = true
		}
	}
	testing.expect(t, found_fn)
	testing.expect(t, found_external)
	testing.expect_value(t, len(obj.relocations), 2)
}

