package driver

import "core:fmt"
import "core:os"
import "core:time"
import "../packages"

@(private)
CACHE_FORMAT_VERSION :: "odinc-cache-v1"

@(private)
CACHE_HEADER_SIZE :: 32

@(private)
Cache_Context :: struct {
	out_path:     string,
	show_timings: bool,
	key:          packages.Fingerprint,
	hit:          bool,
}

@(private)
cache_disabled :: proc() -> bool {
	if v, ok := os.lookup_env("ODINC_NO_CACHE", context.allocator); ok && v != "" && v != "0" {
		return true
	}
	return false
}

@(private)
cache_dir :: proc() -> string {
	if v, ok := os.lookup_env("ODINC_CACHE_DIR", context.allocator); ok && v != "" {
		return v
	}
	if xdg, ok := os.lookup_env("XDG_CACHE_HOME", context.allocator); ok && xdg != "" {
		joined, err := os.join_path({xdg, "odinc"}, context.allocator)
		if err == nil {
			return joined
		}
	}
	if home, ok := os.lookup_env("HOME", context.allocator); ok && home != "" {
		joined, err := os.join_path({home, ".cache", "odinc"}, context.allocator)
		if err == nil {
			return joined
		}
	}
	return "/tmp/odinc-cache"
}

@(private)
hex_digit :: proc(v: u8) -> u8 {
	if v < 10 {
		return '0' + v
	}
	return 'a' + (v - 10)
}

@(private)
cache_path :: proc(dir: string, key: packages.Fingerprint) -> string {
	// dir + '/' + 32 hex chars + ".bin"
	n := len(dir) + 1 + 32 + 4
	buf := make([]u8, n)
	copy(buf[:len(dir)], dir)
	off := len(dir)
	buf[off] = '/'
	off += 1
	for hi in 0 ..< 2 {
		v := key.a if hi == 0 else key.b
		for i_hex in 0 ..< 16 {
			shift := uint((15 - i_hex) * 4)
			buf[off + i_hex] = hex_digit(u8((v >> shift) & 0xf))
		}
		off += 16
	}
	buf[off] = '.'
	buf[off + 1] = 'b'
	buf[off + 2] = 'i'
	buf[off + 3] = 'n'
	return string(buf)
}

@(private)
write_u64_le :: proc(buf: []u8, off: int, v: u64) #no_bounds_check {
	for i in 0 ..< 8 {
		buf[off + i] = u8(v >> uint(i * 8))
	}
}

@(private)
read_u64_le :: proc(buf: []u8, off: int) -> u64 #no_bounds_check {
	v := u64(0)
	for i in 0 ..< 8 {
		v |= u64(buf[off + i]) << uint(i * 8)
	}
	return v
}

@(private)
cache_seed_fingerprint :: proc(src_path, text: string, test_mode: bool) -> packages.Fingerprint {
	fp := packages.fingerprint_new()
	packages.fingerprint_add_string(&fp, CACHE_FORMAT_VERSION)
	// Include the compiler executable identity so rebuilding odinc invalidates cache.
	if fi, stat_err := os.stat("/proc/self/exe", context.allocator); stat_err == nil {
		packages.fingerprint_add_u64(&fp, u64(fi.size))
		packages.fingerprint_add_u64(&fp, u64(time.time_to_unix_nano(fi.modification_time)))
		packages.fingerprint_add_string(&fp, fi.fullpath)
		os.file_info_delete(fi, context.allocator)
	} else {
		packages.fingerprint_add_string(&fp, "no-exe-stat")
		if len(os.args) > 0 {
			packages.fingerprint_add_string(&fp, os.args[0])
		}
	}
	flag: [1]u8
	flag[0] = 1 if test_mode else 0
	packages.fingerprint_add_bytes(&fp, flag[:])
	packages.fingerprint_add_string(&fp, src_path)
	packages.fingerprint_add_string(&fp, text)
	return fp
}

@(private)
cache_try_load :: proc(cc: ^Cache_Context, key: packages.Fingerprint) -> ([]u8, bool) {
	dir := cache_dir()
	path := cache_path(dir, key)
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {
		return nil, false
	}
	if len(bytes) < CACHE_HEADER_SIZE {
		os.remove(path)
		return nil, false
	}
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'C', '0', '1'}
	for i in 0 ..< 8 {
		if bytes[i] != magic[i] {
			os.remove(path)
			return nil, false
		}
	}
	a := read_u64_le(bytes, 8)
	b := read_u64_le(bytes, 16)
	plen := read_u64_le(bytes, 24)
	if a != key.a || b != key.b || plen != u64(len(bytes) - CACHE_HEADER_SIZE) {
		os.remove(path)
		return nil, false
	}
	if len(bytes) == CACHE_HEADER_SIZE {
		return nil, false
	}
	return bytes[CACHE_HEADER_SIZE:], true
}

@(private)
cache_store :: proc(key: packages.Fingerprint, image: []u8) {
	if len(image) == 0 {
		return
	}
	dir := cache_dir()
	os.make_directory_all(dir)
	path := cache_path(dir, key)
	tmp := fmt.aprintf("%s.tmp.%d", path, os.get_pid())
	buf := make([]u8, CACHE_HEADER_SIZE + len(image))
	magic := [8]u8{'O', 'D', 'I', 'N', 'C', 'C', '0', '1'}
	for i in 0 ..< 8 {
		buf[i] = magic[i]
	}
	write_u64_le(buf, 8, key.a)
	write_u64_le(buf, 16, key.b)
	write_u64_le(buf, 24, u64(len(image)))
	copy(buf[CACHE_HEADER_SIZE:], image)
	err := os.write_entire_file(tmp, buf, os.Permissions_Read_All + {.Write_User})
	if err == nil {
		err = os.rename(tmp, path)
	}
	if err != nil {
		os.remove(tmp)
	}
}

@(private)
cache_precheck :: proc(user_data: rawptr, fp: packages.Fingerprint) -> bool {
	cc := cast(^Cache_Context)user_data
	cc.key = fp
	data, ok := cache_try_load(cc, fp)
	if !ok {
		return false
	}
	perms := os.Permissions_Read_All + os.Permissions_Write_All + os.Permissions_Execute_All
	if err := os.write_entire_file(cc.out_path, data, perms); err != nil {
		return false
	}
	cc.hit = true
	return true
}
