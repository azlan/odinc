// Mapped_File is a read-only mapping of a cache entry file. The persistence
// readers work on a byte slice anyway, so mapping the file lets a 58 MB
// session entry be parsed straight out of the page cache instead of being
// copied into the heap first (the read was ~20 ms of an entry load).
//
// The mapping keeps the file's inode alive: entries are replaced atomically
// (write temp file + rename, never truncated in place), so the mapped bytes
// stay stable even when a daemon saves a new entry for the same slot while a
// client is reading the old one.
package driver

import "core:os"
import "core:sys/posix"

Mapped_File :: struct {
	data: []u8,
}

// mapped_file_open maps the whole file read-only. The returned data is valid
// until mapped_file_close.
mapped_file_open :: proc(path: string) -> (m: Mapped_File, ok: bool) {
	f, err := os.open(path)
	if err != nil {
		return m, false
	}
	defer os.close(f)
	size, serr := os.file_size(f)
	if serr != nil || size <= 0 {
		return m, false
	}
	addr := posix.mmap(nil, uint(size), {.READ}, {.PRIVATE}, posix.FD(os.fd(f)), 0)
	if addr == nil || uintptr(addr) == ~uintptr(0) {
		return m, false
	}
	m.data = ([^]u8)(addr)[:int(size)]
	return m, true
}

mapped_file_close :: proc(m: ^Mapped_File) {
	if m.data != nil {
		posix.munmap(raw_data(m.data), uint(len(m.data)))
	}
	m^ = {}
}
