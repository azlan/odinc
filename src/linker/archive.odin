package linker

import "core:os"
import "core:strings"
import "core:time"

// Reader for `ar` archives (GNU and BSD variants, including thin archives).
//
// The linker uses archives to resolve otherwise-undefined symbols: a member is
// pulled into the image when it defines a symbol nothing has defined yet. This
// file only parses the container; ELF members are parsed by `../object/elf`.

AR_MAGIC      :: "!<arch>\n"
AR_THIN_MAGIC :: "!<thin>\n"
AR_HEADER_SIZE :: 60

Archive_Error :: enum {
	None,
	Bad_Magic,
	Truncated,
	Bad_Header,
	Bad_Symbol_Index,
	Member_Read_Failed,
}

Archive_Member :: struct {
	// Resolved name (long-name table / BSD "#1/" names applied).
	name:   string,
	// Member contents. For thin archives this is read from disk and owned by
	// the Archive (`owned` below).
	data:   []u8,
	// Offset of the member header inside the archive; symbol indexes refer to
	// this value.
	offset: int,
	size:   int,
}

Archive_Symbol :: struct {
	name:   string,
	member: int,
}

Archive :: struct {
	path:    string,
	data:    []u8,
	thin:    bool,
	members: []Archive_Member,
	// Index from the archive symbol table (GNU `/` or `/SYM64/`, BSD
	// `__.SYMDEF`). Empty when the archive has no index.
	symbols: []Archive_Symbol,
	// Thin archives store members as separate files; these are the payloads
	// read from disk, freed by archive_destroy.
	owned:   [][]u8,
}

archive_destroy :: proc(a: ^Archive) {
	delete(a.members)
	delete(a.symbols)
	for payload in a.owned {
		delete(payload)
	}
	delete(a.owned)
	a.members = nil
	a.symbols = nil
	a.owned = nil
}

@(private)
ar_u32_be :: proc(b: []u8) -> u32 {
	return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
}

@(private)
ar_u64_be :: proc(b: []u8) -> u64 {
	v := u64(0)
	for i in 0 ..< 8 {
		v = v << 8 | u64(b[i])
	}
	return v
}

// ar_field trims the space padding of a fixed-width header field.
@(private)
ar_field :: proc(b: []u8) -> string {
	n := len(b)
	for n > 0 && (b[n - 1] == ' ' || b[n - 1] == 0) {
		n -= 1
	}
	return string(b[:n])
}

@(private)
ar_parse_decimal :: proc(s: string) -> (int, bool) {
	if len(s) == 0 {
		return 0, false
	}
	v := 0
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		v = v * 10 + int(s[i] - '0')
	}
	return v, true
}

// ar_long_name returns the entry starting at `off` in the `//` long-name
// table. GNU terminates entries with "/\n" (a plain "\n" is also accepted).
@(private)
ar_long_name :: proc(table: []u8, off: int) -> string {
	if off < 0 || off >= len(table) {
		return ""
	}
	end := off
	for end < len(table) && table[end] != '\n' {
		end += 1
	}
	if end > off && table[end - 1] == '/' {
		end -= 1
	}
	return string(table[off:end])
}

@(private)
ar_add_symbols :: proc(symbols: ^[dynamic]Archive_Symbol, members: []Archive_Member, index: []u8, is_64: bool, is_bsd: bool) -> bool {
	if is_bsd {
		if len(index) < 8 {
			return false
		}
		ranlib_size := int(ar_u32_be(index[0:]))
		str_size := int(ar_u32_be(index[4:]))
		if ranlib_size % 8 != 0 || 8 + ranlib_size + str_size > len(index) {
			return false
		}
		entries := index[8:8 + ranlib_size]
		strtab := index[8 + ranlib_size:8 + ranlib_size + str_size]
		for i := 0; i + 8 <= len(entries); i += 8 {
			strx := int(ar_u32_be(entries[i:]))
			member_off := int(ar_u32_be(entries[i + 4:]))
			if strx < 0 || strx >= len(strtab) {
				continue
			}
			end := strx
			for end < len(strtab) && strtab[end] != 0 {
				end += 1
			}
			name := string(strtab[strx:end])
			for m, mi in members {
				if m.offset == member_off {
					append(symbols, Archive_Symbol{name = name, member = mi})
					break
				}
			}
		}
		return true
	}

	word := 4
	if is_64 {
		word = 8
	}
	if len(index) < word {
		return false
	}
	count := 0
	if is_64 {
		count = int(ar_u64_be(index[0:]))
	} else {
		count = int(ar_u32_be(index[0:]))
	}
	if count < 0 || word + count * word > len(index) {
		return false
	}
	names := word + count * word
	for i in 0 ..< count {
		off := 0
		if is_64 {
			off = int(ar_u64_be(index[word + i * word:]))
		} else {
			off = int(ar_u32_be(index[word + i * word:]))
		}
		start := names
		for start < len(index) && index[start] != 0 {
			start += 1
		}
		if start >= len(index) {
			return false
		}
		name := string(index[names:start])
		names = start + 1
		for m, mi in members {
			if m.offset == off {
				append(symbols, Archive_Symbol{name = name, member = mi})
				break
			}
		}
	}
	return true
}

@(private)
Raw_Member :: struct {
	name_field: string,
	data_start: int,
	size:       int,
	offset:     int,
}

// archive_parse reads an in-memory archive. `path` is only used to resolve
// thin-archive members and for diagnostics; `data` must stay alive while the
// Archive is used.
archive_parse :: proc(path: string, data: []u8) -> (a: Archive, err: Archive_Error) {
	t_phase := time.tick_now()
	timings := os.get_env("ODINC_DEBUG_LINK_TIMINGS", context.temp_allocator) != ""
	link_phase("    ar: begin", &t_phase, timings)
	a.path = path
	a.data = data
	if len(data) < 8 {
		return a, .Truncated
	}
	magic := string(data[:8])
	if magic == AR_THIN_MAGIC {
		a.thin = true
	} else if magic != AR_MAGIC {
		return a, .Bad_Magic
	}

	raw: [dynamic]Raw_Member
	defer delete(raw)
	longnames: []u8 = nil
	index_data: []u8 = nil
	index_is_64 := false
	index_is_bsd := false

	off := 8
	for off + AR_HEADER_SIZE <= len(data) {
		hdr := data[off:off + AR_HEADER_SIZE]
		if hdr[58] != '`' || hdr[59] != '\n' {
			return a, .Bad_Header
		}
		size, size_ok := ar_parse_decimal(ar_field(hdr[48:58]))
		if !size_ok || size < 0 {
			return a, .Bad_Header
		}
		name_field := ar_field(hdr[0:16])
		data_start := off + AR_HEADER_SIZE
		// Thin archives do not embed member contents.
		has_payload := !a.thin
		if name_field == "/" {
			has_payload = true
			if data_start + size > len(data) {
				return a, .Truncated
			}
			index_data = data[data_start:data_start + size]
		} else if name_field == "/SYM64/" {
			has_payload = true
			if data_start + size > len(data) {
				return a, .Truncated
			}
			index_data = data[data_start:data_start + size]
			index_is_64 = true
		} else if name_field == "//" {
			has_payload = true
			if data_start + size > len(data) {
				return a, .Truncated
			}
			longnames = data[data_start:data_start + size]
		} else if name_field == "__.SYMDEF" || name_field == "__.SYMDEF SORTED" || name_field == "__.SYMDEF_64" {
			has_payload = true
			if data_start + size > len(data) {
				return a, .Truncated
			}
			index_data = data[data_start:data_start + size]
			index_is_bsd = true
		} else {
			if has_payload && data_start + size > len(data) {
				return a, .Truncated
			}
			append(&raw, Raw_Member{name_field = name_field, data_start = data_start, size = size, offset = off})
		}
		if has_payload {
			off = data_start + size
			if off % 2 != 0 {
				off += 1
			}
		} else {
			off = data_start
		}
	}

	link_phase("    ar: header loop", &t_phase, timings)
	members := make([dynamic]Archive_Member, 0, len(raw))
	owned := make([dynamic][]u8)
	for r in raw {
		name := r.name_field
		payload_start := r.data_start
		payload_size := r.size
		if len(name) >= 3 && name[:3] == "#1/" {
			n, ok := ar_parse_decimal(name[3:])
			if !ok || n < 0 || payload_start + n > payload_start + payload_size {
				delete(members)
				delete(owned)
				return a, .Bad_Header
			}
			raw_name := data[payload_start:payload_start + n]
			end := len(raw_name)
			for end > 0 && raw_name[end - 1] == 0 {
				end -= 1
			}
			name = string(raw_name[:end])
			payload_start += n
			payload_size -= n
		} else if len(name) > 1 && name[0] == '/' {
			noff, ok := ar_parse_decimal(name[1:])
			if !ok {
				delete(members)
				delete(owned)
				return a, .Bad_Symbol_Index
			}
			name = ar_long_name(longnames, noff)
		} else if len(name) > 0 && name[len(name) - 1] == '/' {
			name = name[:len(name) - 1]
		}

		payload: []u8
		if a.thin {
			full := name
			joined := false
			if !path_is_abs(full) {
				full = path_join(path_dir(path), name)
				joined = true
			}
			bytes, read_err := os.read_entire_file(full, context.allocator)
			if joined {
				delete(full)
			}
			if read_err != nil {
				delete(members)
				delete(owned)
				return a, .Member_Read_Failed
			}
			append(&owned, bytes)
			payload = bytes
		} else {
			payload = data[payload_start:payload_start + payload_size]
		}
		append(&members, Archive_Member{name = name, data = payload, offset = r.offset, size = len(payload)})
	}

	link_phase("    ar: member loop", &t_phase, timings)
	a.members = members[:]
	a.owned = owned[:]

	if index_data != nil {
		syms: [dynamic]Archive_Symbol
		if !ar_add_symbols(&syms, a.members, index_data, index_is_64, index_is_bsd) {
			delete(syms)
			return a, .Bad_Symbol_Index
		}
		a.symbols = syms[:]
	}
	link_phase("    ar: symbol index", &t_phase, timings)
	return a, .None
}

@(private)
path_is_abs :: proc(p: string) -> bool {
	return len(p) > 0 && p[0] == '/'
}

@(private)
path_dir :: proc(path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' {
			return path[:i]
		}
	}
	return "."
}

@(private)
path_join :: proc(dir, name: string) -> string {
	if len(dir) == 0 || dir == "." {
		return strings.clone(name)
	}
	if dir[len(dir) - 1] == '/' {
		return strings.concatenate({dir, name})
	}
	return strings.concatenate({dir, "/", name})
}

// archive_members_for returns the member indices the archive index associates
// with `name` (empty when the symbol is not indexed). The result is owned by
// the caller.
archive_members_for :: proc(a: ^Archive, name: string) -> []int {
	result: [dynamic]int
	for s in a.symbols {
		if s.name == name {
			append(&result, s.member)
		}
	}
	return result[:]
}
