package source

// File_Tag is one `#+...` line consumed as trivia by the lexer. The text is a
// slice into File.text (no allocation); `pos` is its byte offset.
File_Tag :: struct {
	text: string,
	pos:  int,
	line: int,
}

// File holds source text and a line-start table for diagnostics.
File :: struct {
	path: string,
	text: string,
	line_starts: [dynamic]int,
	feature_dynamic_literals: bool,
	feature_using_stmt: bool,
	feature_private_file: bool,
	file_tags: [dynamic]File_Tag,
}

file_init :: proc(f: ^File, path, text: string) {
	f.path = path
	f.text = text
}

@(private)
ensure_line_starts :: proc(f: ^File) #no_bounds_check {
	if len(f.line_starts) > 0 || len(f.text) == 0 {
		return
	}
	append(&f.line_starts, 0)
	bytes := transmute([]u8)f.text
	n := len(bytes)
	i := 0
	// Scan eight bytes at a time: a zero byte in `word ~ 0x0A...` (haszero)
	// marks a newline, and newlines are rare, so the exact re-scan of the
	// eight-byte window is cheap. This runs over every source file once.
	for ; i + 8 <= n; i += 8 {
		word := (cast(^u64)&bytes[i])^ ~ 0x0A0A0A0A0A0A0A0A
		if ((word - 0x0101010101010101) & (~word) & 0x8080808080808080) != 0 {
			for j in 0 ..< 8 {
				if bytes[i + j] == '\n' {
					append(&f.line_starts, i + j + 1)
				}
			}
		}
	}
	for ; i < n; i += 1 {
		if bytes[i] == '\n' {
			append(&f.line_starts, i + 1)
		}
	}
}

file_destroy :: proc(f: ^File) {
	delete(f.line_starts)
	delete(f.file_tags)
}

// location converts a byte offset into 1-based line and column numbers.
location :: proc(f: ^File, offset: int) -> (line, col: int) {
	off := clamp(offset, 0, len(f.text))
	ensure_line_starts(f)
	if len(f.line_starts) == 0 {
		return 1, off + 1
	}
	lo, hi := 0, len(f.line_starts)
	for lo + 1 < hi {
		mid := (lo + hi) / 2
		if f.line_starts[mid] <= off {
			lo = mid
		} else {
			hi = mid
		}
	}
	return lo + 1, off - f.line_starts[lo] + 1
}

// Line_Index accelerates many offset -> line/column queries over one file: it
// samples the line of every LINE_INDEX_STRIDE-th byte once, so a lookup walks
// at most the few lines inside one stride instead of binary searching the whole
// line table. Lowering asks for a position on every call node, which makes the
// binary search a measurable part of the frontend.
LINE_INDEX_STRIDE :: 256

Line_Index :: struct {
	starts:   []int, // borrowed from File.line_starts
	table:    [dynamic]int,
	text_len: int,
}

// line_index_make builds the sampling table. The borrowed line table must
// outlive the index (the same File.text lifetime lowering already relies on).
line_index_make :: proc(f: ^File) -> Line_Index {
	ensure_line_starts(f)
	li: Line_Index
	li.starts = f.line_starts[:]
	li.text_len = len(f.text)
	n := (len(f.text) + LINE_INDEX_STRIDE - 1) / LINE_INDEX_STRIDE
	resize(&li.table, n)
	line := 0
	for j in 0 ..< n {
		pos := j * LINE_INDEX_STRIDE
		for line + 1 < len(li.starts) && li.starts[line + 1] <= pos {
			line += 1
		}
		li.table[j] = line
	}
	return li
}

line_index_destroy :: proc(li: ^Line_Index) {
	delete(li.table)
	li^ = {}
}

line_index_position :: proc(li: ^Line_Index, offset: int) -> (line, col: int) {
	n := len(li.starts)
	off := clamp(offset, 0, li.text_len)
	if n == 0 {
		return 1, off + 1
	}
	idx := 0
	if len(li.table) > 0 {
		idx = li.table[off / LINE_INDEX_STRIDE]
	}
	for idx + 1 < n && li.starts[idx + 1] <= off {
		idx += 1
	}
	return idx + 1, off - li.starts[idx] + 1
}
