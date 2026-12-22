package linker

import "../object/elf"
import "core:fmt"
import "core:os"
import "core:time"

// Archive resolution and section merging for the built-in dynamic linker.
//
// The program object (produced by our own emitter) is the first contribution
// to the image. Archive members are then pulled, in command-line order, while
// they define a symbol that is still undefined (the classic `ld` fixpoint).
// Pulled members contribute their allocatable .text/.rodata/.data/.bss
// sections, aligned per input section, and their global symbols join a flat
// symbol table. Relocations stay symbolic until the final image layout is
// known; `dynamic.odin` patches them afterwards.
//
// Still-undefined symbols after all archives are either satisfied by a
// DT_NEEDED shared library (turned into PLT/GOT imports) or reported as a link
// error - never silently emitted as a broken executable.

Archive_Input :: struct {
	path: string,
	data: []u8,
}

Merge_Error :: enum {
	None,
	Archive_Parse,
	Object_Parse,
	Duplicate_Symbol,
	Unsupported_Relocation,
	Unsupported_Section,
}

Sym_Def :: struct {
	section: elf.Obj_Section_Kind,
	offset:  u64,
	bind:    u8, // OBJ_STB_GLOBAL or OBJ_STB_WEAK
	size:    u64,
	// Tentative definition (SHN_COMMON), space reserved in .bss.
	is_common: bool,
}

// Pending_Reloc is an unresolved relocation: either against a named global
// symbol, or against a member-local address already folded into a section
// offset.
Pending_Reloc :: struct {
	target: elf.Obj_Section_Kind,
	offset: u64,
	rtype:  u32,
	addend: i64,
	// Global reference (name != "").
	name:   string,
	// Local reference, used when name == "".
	sym_sec: elf.Obj_Section_Kind,
	sym_off: u64,
	sym_abs: bool,
	abs_val: u64,
	// Weak undefined reference (resolves to 0 when nothing defines it).
	weak: bool,
	// TLS relocation from the program object itself: its offset is in the
	// executable's own template, not in the archive-members' block.
	tls_from_program: bool,
}

Merged :: struct {
	text:   [dynamic]u8,
	rodata: [dynamic]u8,
	data:   [dynamic]u8,
	// Static TLS block contributed by archive members (.tdata/.tbss), laid
	// out after the executable's own template by dynamic.odin.
	tls:       [dynamic]u8,
	tls_align: u64,
	bss_size: u64,
	bss_align: u64,
	// Maximum section alignment seen in archive/object .data and .rodata.
	data_align:   u64,
	rodata_align: u64,
	relocs: [dynamic]Pending_Reloc,
	symbols: map[string]Sym_Def,
	// Strong/weak references still undefined after all archives were scanned.
	undefined: [dynamic]string,
	weak_undefined: [dynamic]string,
	// Duplicate definition diagnostics ("symbol 'x'").
	duplicates: [dynamic]string,
	pulled: int,
	// Parsed archives; kept so thin-archive member payloads (and the symbol
	// names pointing into them) stay alive as long as the merged image.
	archives: []Archive,
}

merge_destroy :: proc(m: ^Merged) {
	delete(m.text)
	delete(m.rodata)
	delete(m.data)
	delete(m.tls)
	delete(m.relocs)
	delete(m.symbols)
	delete(m.undefined)
	delete(m.weak_undefined)
	delete(m.duplicates)
	for &a in m.archives {
		archive_destroy(&a)
	}
	delete(m.archives)
	m.archives = nil
	m.text = nil
	m.rodata = nil
	m.data = nil
	m.tls = nil
	m.relocs = nil
	m.symbols = nil
	m.undefined = nil
	m.weak_undefined = nil
	m.duplicates = nil
}

Merge_Input :: struct {
	text:        []u8,
	rodata:      []u8,
	data:        []u8,
	relocations: []elf.Relocation,
	symbols:     []elf.Symbol,
	archives:    []Archive_Input,
	// Plain object files, merged unconditionally like command-line .o inputs.
	objects:     []Archive_Input,
}

@(private)
Merge_State :: struct {
	m:        Merged,
	archives: []Archive,
	// Global member id (archive << 32 | member) -> pulled.
	pulled:   map[u64]bool,
	// Undefined references in discovery order, deduplicated.
	undef_names: [dynamic]string,
	undef_seen:  map[string]bool,
	undef_strong: map[string]bool,
}

@(private)
align_up_u64 :: proc(v, a: u64) -> u64 {
	if a <= 1 {
		return v
	}
	return (v + a - 1) & ~(a - 1)
}

@(private)
merge_align :: proc(buf: ^[dynamic]u8, alignment: u64) {
	a := alignment
	if a <= 1 {
		return
	}
	if a > 4096 {
		a = 4096
	}
	for u64(len(buf^)) % a != 0 {
		append(buf, 0)
	}
}

@(private)
add_undefined :: proc(s: ^Merge_State, name: string, strong: bool) {
	if name == "" {
		return
	}
	if !s.undef_seen[name] {
		s.undef_seen[name] = true
		append(&s.undef_names, name)
	}
	if strong {
		s.undef_strong[name] = true
	}
}

// define_symbol enters a global/weak definition, resolving weak-vs-strong and
// common-vs-regular collisions. Returns false on a duplicate strong symbol.
@(private)
define_symbol :: proc(s: ^Merge_State, name: string, def: Sym_Def) -> bool {
	if name == "" {
		return true
	}
	if existing, ok := s.m.symbols[name]; ok {
		if existing.is_common && !def.is_common {
			s.m.symbols[name] = def
			return true
		}
		if !existing.is_common && def.is_common {
			return true
		}
		if existing.is_common && def.is_common {
			// Tentative definitions merge: the largest one wins.
			if def.size > existing.size {
				s.m.symbols[name] = def
			}
			return true
		}
		if existing.bind == elf.OBJ_STB_WEAK && def.bind != elf.OBJ_STB_WEAK {
			s.m.symbols[name] = def
			return true
		}
		if existing.bind != elf.OBJ_STB_WEAK && def.bind == elf.OBJ_STB_WEAK {
			return true
		}
		// Two strong definitions (or two weak, or two common): keep the first
		// for weak/common, diagnose strong duplicates.
		if existing.bind != elf.OBJ_STB_WEAK && !existing.is_common {
			append(&s.m.duplicates, name)
			return false
		}
		return true
	}
	s.m.symbols[name] = def
	return true
}

@(private)
member_id :: proc(ai, mi: int) -> u64 {
	return u64(ai) << 32 | u64(mi)
}

// pull_object merges one ELF relocatable object into the image. Returns false
// when it could not be parsed or produced a duplicate strong symbol.
@(private)
pull_object :: proc(s: ^Merge_State, data: []u8) -> bool {
	obj, obj_err := elf.obj_parse(data)
	if obj_err != .None {
		return false
	}
	defer elf.obj_destroy(&obj)
	s.m.pulled += 1

	// Bases of this member's sections inside the merged image.
	sec_base := make([]u64, len(obj.sections))
	defer delete(sec_base)
	sec_out := make([]elf.Obj_Section_Kind, len(obj.sections))
	defer delete(sec_out)

	for sec, si in obj.sections {
		switch sec.kind {
		case .Text:
			merge_align(&s.m.text, sec.align)
			sec_base[si] = u64(len(s.m.text))
			for b in sec.data {
				append(&s.m.text, b)
			}
		case .Rodata:
			merge_align(&s.m.rodata, sec.align)
			sec_base[si] = u64(len(s.m.rodata))
			for b in sec.data {
				append(&s.m.rodata, b)
			}
			if sec.align > s.m.rodata_align {
				s.m.rodata_align = sec.align
			}
		case .Data:
			merge_align(&s.m.data, sec.align)
			sec_base[si] = u64(len(s.m.data))
			for b in sec.data {
				append(&s.m.data, b)
			}
			if sec.align > s.m.data_align {
				s.m.data_align = sec.align
			}
		case .Bss:
			off := align_up_u64(s.m.bss_size, max(sec.align, 1))
			sec_base[si] = off
			s.m.bss_size = off + sec.size
			if sec.align > s.m.bss_align {
				s.m.bss_align = sec.align
			}
		case .Tls:
			// .tdata and .tbss share one block; .tbss is merged as its exact
			// initial contents (zeros).
			merge_align(&s.m.tls, sec.align)
			sec_base[si] = u64(len(s.m.tls))
			if sec.sh_type == elf.OBJ_SHT_NOBITS {
				for _ in 0 ..< sec.size {
					append(&s.m.tls, 0)
				}
			} else {
				for b in sec.data {
					append(&s.m.tls, b)
				}
			}
			if sec.align > s.m.tls_align {
				s.m.tls_align = sec.align
			}
		case .Unused:
		}
		sec_out[si] = sec.kind
	}

	// Global and weak definitions from this member.
	for sym in obj.symbols {
		if sym.bind == elf.OBJ_STB_LOCAL || sym.shndx == elf.OBJ_SHN_UNDEF {
			continue
		}
		if sym.shndx == elf.OBJ_SHN_COMMON {
			align := max(sym.value, 1)
			off := align_up_u64(s.m.bss_size, align)
			s.m.bss_size = off + sym.size
			if align > s.m.bss_align {
				s.m.bss_align = align
			}
			if !define_symbol(s, sym.name, Sym_Def{section = .Bss, offset = off, bind = sym.bind, size = sym.size, is_common = true}) {
				return false
			}
			continue
		}
		if sym.shndx == elf.OBJ_SHN_ABS {
			// Absolute symbols have no section; relocate as local constants.
			continue
		}
		if int(sym.shndx) >= len(obj.sections) {
			continue
		}
		kind := sec_out[sym.shndx]
		if kind == .Unused {
			continue
		}
		def := Sym_Def{section = kind, offset = sec_base[sym.shndx] + sym.value, bind = sym.bind, size = sym.size}
		if !define_symbol(s, sym.name, def) {
			return false
		}
	}

	// Relocations of this member.
	for r in obj.relocations {
		if r.sym >= u32(len(obj.symbols)) {
			return false
		}
		sym := obj.symbols[r.sym]
		if int(r.target) >= len(obj.sections) {
			return false
		}
		target_kind := sec_out[r.target]
		if target_kind == .Unused {
			continue
		}
		if target_kind == .Bss {
			return false
		}
		// Relocations inside the TLS block are applied after its final
		// placement (dynamic.odin); keep them.

		rel := Pending_Reloc{
			target = target_kind,
			offset = sec_base[r.target] + r.offset,
			rtype = r.rtype,
			addend = r.addend,
		}
		if sym.bind == elf.OBJ_STB_LOCAL || sym.name == "" {
			if int(sym.shndx) >= len(obj.sections) {
				if sym.shndx == elf.OBJ_SHN_ABS {
					rel.sym_abs = true
					rel.abs_val = sym.value
				} else {
					continue
				}
			} else {
				kind := sec_out[sym.shndx]
				if kind == .Unused {
					continue
				}
				rel.sym_sec = kind
				rel.sym_off = sec_base[sym.shndx] + sym.value
			}
		} else if sym.shndx == elf.OBJ_SHN_UNDEF {
			rel.name = sym.name
			rel.weak = sym.bind == elf.OBJ_STB_WEAK
			add_undefined(s, sym.name, !rel.weak)
		} else {
			rel.name = sym.name
		}
		append(&s.m.relocs, rel)
	}
	return true
}

// archive_member_defines reports whether member `mi` defines `name`, according
// to the archive index. Archives without an index fall back to scanning the
// member symbol tables.
@(private)
archive_member_defines :: proc(a: ^Archive, mi: int, name: string) -> bool {
	if len(a.symbols) > 0 {
		for sym in a.symbols {
			if sym.member == mi && sym.name == name {
				return true
			}
		}
		return false
	}
	obj, err := elf.obj_parse(a.members[mi].data)
	if err != .None {
		return false
	}
	defer elf.obj_destroy(&obj)
	for sym in obj.symbols {
		if sym.name == name && sym.bind != elf.OBJ_STB_LOCAL && sym.shndx != elf.OBJ_SHN_UNDEF {
			return true
		}
	}
	return false
}

// merge_archives performs the whole merge: program object first, then archive
// members pulled to satisfy undefined references.
merge_archives :: proc(input: Merge_Input) -> (result: Merged, err: Merge_Error) {
	s: Merge_State
	t_phase := time.tick_now()
	timings := os.get_env("ODINC_DEBUG_LINK_TIMINGS", context.temp_allocator) != ""
	s.m.symbols = make(map[string]Sym_Def)
	s.pulled = make(map[u64]bool)
	s.undef_seen = make(map[string]bool)
	s.undef_strong = make(map[string]bool)

	// Reserve the program object's exact size first: the append then copies
	// once instead of growing through reallocations (text is megabytes).
	reserve(&s.m.text, len(input.text))
	reserve(&s.m.rodata, len(input.rodata))
	reserve(&s.m.data, len(input.data))
	append(&s.m.text, ..input.text)
	append(&s.m.rodata, ..input.rodata)
	append(&s.m.data, ..input.data)
	link_phase("  copy sections", &t_phase, timings)

	// Symbols defined by the program object.
	for sym in input.symbols {
		kind := elf.Obj_Section_Kind.Unused
		switch sym.section {
		case .Text:
			kind = .Text
		case .Rodata:
			kind = .Rodata
		case .Data:
			kind = .Data
		case .Bss:
			kind = .Bss
		case .Undefined:
		}
		if kind == .Unused {
			continue
		}
		bind := u8(elf.OBJ_STB_GLOBAL)
		if sym.binding == .Local {
			bind = elf.OBJ_STB_LOCAL
		}
		define_symbol(&s, sym.name, Sym_Def{section = kind, offset = sym.value, bind = bind, size = sym.size})
	}

	// Program-object relocations.
	link_phase("  symbol table", &t_phase, timings)
	reserve(&s.m.relocs, len(input.relocations))
	for rel in input.relocations {
		target := elf.Obj_Section_Kind.Text
		if rel.kind == .Abs64 {
			// A static initializer written into a data or read-only section
			// (the field being patched), rather than into code.
			if rel.reloc_section == .Data {
				target = .Data
			} else if rel.reloc_section == .Rodata {
				target = .Rodata
			}
		}
		p := Pending_Reloc{target = target, offset = rel.offset, rtype = u32(rel.kind), addend = rel.addend}
		switch rel.target {
		case .Text:
			p.sym_sec = .Text
		case .Rodata:
			p.sym_sec = .Rodata
		case .Data:
			p.sym_sec = .Data
		case .Bss:
			return s.m, .Unsupported_Section
		case .Tls:
			// Local TLS reference: the field is patched by a TLS relocation
			// whose addend carries the variable's offset in the template.
			p.sym_sec = .Tls
			p.tls_from_program = true
		case .Symbol:
			p.name = rel.symbol
			add_undefined(&s, rel.symbol, true)
		}
		append(&s.m.relocs, p)
	}

	// Plain object files are always included.
	link_phase("  program relocs copy", &t_phase, timings)
	if timings { fmt.eprintfln("link timings:   program: %d symbols, %d relocs", len(input.symbols), len(input.relocations)) }
	if timings { fmt.eprintfln("link timings:   merged: %d relocs, text %d rodata %d data %d", len(s.m.relocs), len(s.m.text), len(s.m.rodata), len(s.m.data)) }
	for obj in input.objects {
		if !pull_object(&s, obj.data) {
			if len(s.m.duplicates) > 0 {
				err = .Duplicate_Symbol
			} else {
				err = .Object_Parse
			}
			break
		}
	}

	// Parse archives.
	s.archives = make([]Archive, len(input.archives))
	for ai in 0 ..< len(input.archives) {
		a, a_err := archive_parse(input.archives[ai].path, input.archives[ai].data)
		if a_err != .None {
			err = .Archive_Parse
			break
		}
		s.archives[ai] = a
		if timings {
			fmt.eprintfln("link timings:   archive %s (%d bytes, %d members)", input.archives[ai].path, len(input.archives[ai].data), len(a.members))
		}
	}
	link_phase("  parse archives", &t_phase, timings)

	if err == .None {
		// Pull in command-line order; each archive is rescanned until it stops
		// contributing members, so intra-archive dependencies resolve.
		for ai in 0 ..< len(s.archives) {
			changed := true
			for changed {
				changed = false
				for ui := 0; ui < len(s.undef_names); ui += 1 {
					name := s.undef_names[ui]
					if !s.undef_strong[name] {
						continue
					}
					if _, defined := s.m.symbols[name]; defined {
						continue
					}
					for mi in 0 ..< len(s.archives[ai].members) {
						id := member_id(ai, mi)
						if s.pulled[id] {
							continue
						}
						if !archive_member_defines(&s.archives[ai], mi, name) {
							continue
						}
						s.pulled[id] = true
						if !pull_object(&s, s.archives[ai].members[mi].data) {
							if len(s.m.duplicates) > 0 {
								err = .Duplicate_Symbol
							} else {
								err = .Object_Parse
							}
							break
						}
						changed = true
						break
					}
					if err != .None {
						break
					}
				}
				if err != .None {
					break
				}
			}
			if err != .None {
				break
			}
		}
	}

	// Remaining undefined references after archive resolution.
	link_phase("  pull members", &t_phase, timings)
	for name in s.undef_names {
		if _, defined := s.m.symbols[name]; defined {
			continue
		}
		if s.undef_strong[name] {
			append(&s.m.undefined, name)
		} else {
			append(&s.m.weak_undefined, name)
		}
	}

	delete(s.pulled)
	delete(s.undef_seen)
	delete(s.undef_strong)
	delete(s.undef_names)
	s.m.archives = s.archives
	return s.m, err
}
