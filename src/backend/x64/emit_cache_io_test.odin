package x64

import "core:testing"
import types "../../types"
import elf "../../object/elf"

// Round trip of the persisted replay state through emit_cache_export /
// emit_cache_import: every field group that the replay reads is compared after
// re-import.
@(test)
test_emit_cache_export_round_trip :: proc(t: ^testing.T) {
	hashes := []Proc_Hash{{a = 11, b = 22}, {a = 33, b = 44}}
	names := []string{"main", "__pkg1$foo"}
	src: Emit_Cache
	src.valid = true
	src.freestanding = false
	src.backend = .Direct
	src.proc_count = 2
	src.global_count = 1
	src.type_count = 7
	src.types_fp = 0xdeadbeef
	src.helpers_empty = true
	src.reach = []bool{true, false}
	src.reach_globals = []bool{true}
	src.proc_ti_needs = []Ti_Need{{proc_index = 1, tid = 3}}
	src.other_ti_needs = []types.ID{5}
	src.text = []u8{1, 2, 3, 4}
	src.rodata = []u8{9}
	src.data = []u8{7, 7}
	src.relocations = []elf.Relocation{{offset = 4, kind = .PC32, target = .Text, reloc_section = .Text, addend = -8, symbol = "puts"}}
	src.offsets = []int{0, 12}
	src.entry = Proc_Emit_Range{valid = true, start = 0, end = 6, call_fixups = Span{0, 1}, rodata = Span{0, 1}}
	src.proc_ranges = []Proc_Emit_Range{{valid = true, start = 6, end = 12, data = Span{0, 2}, deep_eq_fixups = Span{0, 1}, rodata_proc_fixups = Span{0, 1}}, {}}
	src.call_fixups = []Call_Fixup{{disp_offset = 2, callee = 1}}
	src.proc_value_fixups = []Call_Fixup{{disp_offset = 3, callee = 0}}
	src.hasher_value_fixups = []Hasher_Fixup{{disp_offset = 5, tid = 3}}
	src.bounds_fixups = []Bounds_Fixup{{disp_offset = 7}}
	src.ti_fixups = []Ti_Fixup{{reloc_index = 0, tid = 5}}
	src.ti_table_relocs = []int{0}
	src.map_info_fixups = []Data_Reloc_Fixup{{reloc_index = 0, tid = 5}}
	src.map_cell_fixups = []Data_Reloc_Fixup{{reloc_index = 0, tid = 5}}
	src.static_temp_fixups = []Static_Temp_Fixup{{reloc_index = 0, slot_off = 16}}
	src.deep_eq_fixups = []Deep_Eq_Pending{{disp_offset = 9, tid = 3}}
	src.rodata_proc_fixups = []Rodata_Proc_Fixup{{reloc_index = 0, callee = 2}}
	src.ti_data_start = 2
	src.ti_addends = []i64{-4}
	src.ti_table_addend = 8
	src.ti_region = Proc_Emit_Range{valid = true, start = 12, end = 14, relocations = Span{0, 1}}
	src.hasher_entries = []Map_Entry{{key = 3, val = 100}}
	src.equal_entries = []Map_Entry{{key = 5, val = 200}}
	src.map_info_entries = []Map_Entry{{key = 3, val = 300}}
	src.map_cell_entries = []Map_Entry{{key = 5, val = 400}}
	src.rodata_strings = []Rodata_String_Entry{{owner = 1, off = 8, key = "abc"}, {owner = 2, off = 12, key = "de"}}
	src.hash_bytes_off = -1
	src.eq_bytes_off = 5
	src.hash_cstr_off = -1
	src.eq_cstr_off = 6
	src.global_offsets = []int{0}
	src.tls_offsets = []int{-1}
	src.tls_template_off = 1
	src.tls_template_size = 2
	src.tls_block_size = 3
	src.tls_align = 4
	src.tls_registry_off = 5
	src.tls_lock_off = 6
	src.tls_addr_off = 7

	blob := emit_cache_export(&src, hashes, names)
	defer delete(blob)
	dst: Emit_Cache
	dst_hashes: []Proc_Hash
	dst_names: []string
	defer {
		delete(dst_hashes)
		delete(dst_names)
	}
	if !testing.expect(t, emit_cache_import(blob, &dst, &dst_hashes, &dst_names)) {
		return
	}
	testing.expect_value(t, dst.valid, true)
	testing.expect_value(t, dst.backend, Backend.Direct)
	testing.expect_value(t, dst.proc_count, 2)
	testing.expect_value(t, dst.types_fp, u64(0xdeadbeef))
	testing.expect_value(t, dst.helpers_empty, true)
	testing.expect_value(t, len(dst.reach), 2)
	testing.expect_value(t, dst.reach[1], false)
	testing.expect_value(t, len(dst.proc_ti_needs), 1)
	testing.expect_value(t, dst.proc_ti_needs[0].proc_index, 1)
	testing.expect_value(t, dst.proc_ti_needs[0].tid, types.ID(3))
	testing.expect_value(t, dst.other_ti_needs[0], types.ID(5))
	testing.expect_value(t, len(dst.needed_ti_keys), 2)
	testing.expect_value(t, dst.needed_ti_keys[0], types.ID(3))
	testing.expect_value(t, dst.needed_ti_keys[1], types.ID(5))
	testing.expect_value(t, len(dst.text), 4)
	testing.expect_value(t, dst.text[3], u8(4))
	testing.expect_value(t, len(dst.relocations), 1)
	testing.expect_value(t, dst.relocations[0].symbol, "puts")
	testing.expect_value(t, dst.relocations[0].addend, i64(-8))
	testing.expect_value(t, dst.entry.call_fixups.hi, 1)
	testing.expect_value(t, dst.proc_ranges[0].data.hi, 2)
	testing.expect_value(t, dst.proc_ranges[1].valid, false)
	testing.expect_value(t, dst.call_fixups[0].callee, 1)
	testing.expect_value(t, dst.ti_fixups[0].tid, types.ID(5))
	testing.expect_value(t, dst.hasher_entries[0].val, 100)
	testing.expect_value(t, dst.map_cell_entries[0].val, 400)
	testing.expect_value(t, len(dst.rodata_strings), 2)
	testing.expect_value(t, dst.rodata_strings[0].owner, 1)
	testing.expect_value(t, dst.rodata_strings[1].off, 12)
	testing.expect_value(t, dst.rodata_strings[1].key, "de")
	testing.expect_value(t, len(dst.static_temp_fixups), 1)
	testing.expect_value(t, dst.static_temp_fixups[0].slot_off, 16)
	testing.expect_value(t, dst.proc_ranges[0].deep_eq_fixups.hi, 1)
	testing.expect_value(t, dst.deep_eq_fixups[0].disp_offset, 9)
	testing.expect_value(t, dst.deep_eq_fixups[0].tid, types.ID(3))
	testing.expect_value(t, dst.proc_ranges[0].rodata_proc_fixups.hi, 1)
	testing.expect_value(t, dst.rodata_proc_fixups[0].callee, 2)
	testing.expect_value(t, dst.ti_addends[0], i64(-4))
	testing.expect_value(t, dst.eq_cstr_off, 6)
	testing.expect_value(t, dst.tls_offsets[0], -1)
	testing.expect_value(t, dst.tls_addr_off, 7)
	testing.expect_value(t, len(dst_hashes), 2)
	testing.expect_value(t, dst_hashes[1].a, u64(33))
	testing.expect_value(t, len(dst_names), 2)
	testing.expect_value(t, dst_names[1], "__pkg1$foo")

	// A re-export is byte-identical (the format is deterministic).
	again := emit_cache_export(&dst, dst_hashes, dst_names)
	defer delete(again)
	testing.expect_value(t, string(again), string(blob))
}

@(test)
test_emit_cache_import_rejects_bad_input :: proc(t: ^testing.T) {
	cache: Emit_Cache
	hashes: []Proc_Hash
	names: []string
	testing.expect(t, !emit_cache_import([]u8{1, 2, 3}, &cache, &hashes, &names))
	bad := make([]u8, len(EMIT_CACHE_MAGIC) + 4)
	defer delete(bad)
	magic := EMIT_CACHE_MAGIC
	copy(bad, magic[:])
	testing.expect(t, !emit_cache_import(bad, &cache, &hashes, &names))
	good := emit_cache_export(&Emit_Cache{valid = true}, nil, nil)
	defer delete(good)
	trunc := good[:len(good) - 3]
	testing.expect(t, !emit_cache_import(trunc, &cache, &hashes, &names))
}
