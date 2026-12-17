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
ensure_line_starts :: proc(f: ^File) {
	if len(f.line_starts) > 0 || len(f.text) == 0 {
		return
	}
	append(&f.line_starts, 0)
	for i in 0 ..< len(f.text) {
		if f.text[i] == '\n' {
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
