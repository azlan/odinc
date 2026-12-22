package linker

import "core:testing"
import "core:os"
import "../object/elf"

@(private)
test_interpreter :: proc() -> string {
	// The linker is Linux x86-64 only; tests skip when no loader is present.
	candidates := []string{
		"/lib64/ld-linux-x86-64.so.2",
		"/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2",
		"/usr/lib64/ld-linux-x86-64.so.2",
	}
	for c in candidates {
		fi, err := os.stat(c, context.temp_allocator)
		if err == nil {
			os.file_info_delete(fi, context.temp_allocator)
			return c
		}
	}
	return ""
}

@(private)
test_dyn_image :: proc(text, rodata, data: []u8, symbols: []elf.Symbol, relocs: []elf.Relocation, interp: string) -> Dynamic_Image {
	return Dynamic_Image{
		text = text,
		rodata = rodata,
		data = data,
		entry_offset = 0,
		relocations = relocs,
		symbols = symbols,
		interpreter = interp,
	}
}

@(test)
test_link_dynamic_cache_patch_matches_full_link :: proc(t: ^testing.T) {
	interp := test_interpreter()
	if interp == "" {
		return
	}
	text := []u8{0xE8, 0, 0, 0, 0, 0x90, 0x90, 0x90}
	rodata := []u8{'o', 'k'}
	data := []u8{0, 0, 0, 0, 0, 0, 0, 0}
	symbols := []elf.Symbol{
		{name = "main", section = .Text, value = 0, size = 8, binding = .Global, sym_type = .Func},
	}
	relocs := []elf.Relocation{
		{offset = 1, kind = .PC32, target = .Text, addend = -4},
		{offset = 0, kind = .Abs64, target = .Text, reloc_section = .Data},
	}
	cache: Link_Cache
	link_cache_init(&cache, context.allocator)
	defer link_cache_destroy(&cache)

	// First link: a miss that populates the cache. The returned image is a
	// fresh allocation (the cache keeps its own copy) and is not reused.
	out1, _, err1 := link_dynamic_cached(test_dyn_image(text, rodata, data, symbols, relocs, interp), &cache, context.allocator)
	defer delete(out1)
	testing.expect_value(t, err1, Dynamic_Error.None)
	testing.expect(t, cache.valid)

	// Second link: same skeleton (same lengths, symbols and relocation
	// shape), different section bytes and a different addend.
	text2 := []u8{0xE8, 0, 0, 0, 0, 0x91, 0x91, 0x91}
	relocs2 := []elf.Relocation{
		{offset = 1, kind = .PC32, target = .Text, addend = -8},
		{offset = 0, kind = .Abs64, target = .Text, reloc_section = .Data},
	}
	patches_before := cache.patches
	out2, _, err2 := link_dynamic_cached(test_dyn_image(text2, rodata, data, symbols, relocs2, interp), &cache, context.allocator)
	testing.expect_value(t, err2, Dynamic_Error.None)
	testing.expect_value(t, cache.patches, patches_before + 1)

	// The patched image must equal an independent full link byte for byte.
	full, _, err3 := link_dynamic(test_dyn_image(text2, rodata, data, symbols, relocs2, interp))
	defer delete(full)
	testing.expect_value(t, err3, Dynamic_Error.None)
	testing.expect_value(t, len(out2), len(full))
	equal := len(out2) == len(full)
	for i in 0 ..< min(len(out2), len(full)) {
		if out2[i] != full[i] {
			equal = false
			lo := max(i - 16, 0)
			hi := min(i + 16, len(full))
			testing.expectf(t, false, "first difference at %d: patched %x full %x (len %d/%d)\npatched %v\nfull    %v", i, out2[i], full[i], len(out2), len(full), out2[lo:hi], full[lo:hi])
			break
		}
	}
	testing.expect(t, equal)
}
