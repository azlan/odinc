// Package persist: bounds-checked little-endian binary writer/reader used by
// the on-disk compiler caches (session snapshots, emission replay, ...).
//
// Every read is validated against the remaining input before it is served, so
// a corrupt or truncated entry can only make the reader report failure - it
// can never make the caller allocate or index out of bounds.
package persist

import "core:mem"
import "base:intrinsics"
import "base:runtime"

Writer :: struct {
	buf: [dynamic]u8,
}

writer_make :: proc() -> Writer {
	return Writer{buf = make([dynamic]u8, 0, 256)}
}

writer_destroy :: proc(w: ^Writer) {
	delete(w.buf)
	w^ = {}
}

writer_bytes :: proc(w: ^Writer) -> []u8 {
	return w.buf[:]
}

// w_raw reserves n bytes at the end of the buffer and returns them. The
// length is bumped through the runtime's Raw_Dynamic_Array view (the cast
// core:runtime itself uses in its dynamic-array builtins) instead of
// resize(&buf, need): the generic resize wrapper costs ~80 instructions on
// every put even when the capacity suffices, and serializing the checker
// session writes tens of millions of small values through here.
@(private)
w_raw :: #force_inline proc(w: ^Writer, n: int) -> []u8 {
	raw := (^runtime.Raw_Dynamic_Array)(&w.buf)
	start := raw.len
	need := start + n
	if need > raw.cap {
		new_cap := raw.cap * 2
		if new_cap < 256 {
			new_cap = 256
		}
		for new_cap < need {
			new_cap *= 2
		}
		reserve(&w.buf, new_cap)
	}
	raw.len = need
	return ([^]u8)(raw.data)[start:need]
}

// The scalar writers/readers store the wire format's little-endian values with
// one unaligned machine access instead of a per-byte shift loop: the loops are
// not unrolled or hoisted by the direct backend, and serialization is hot
// enough (session save/restore) that the difference dominates the profile.
// The byte-wise path is kept for big-endian targets.
put_u8 :: #force_inline proc(w: ^Writer, v: u8) {
	b := w_raw(w, 1)
	b[0] = v
}

put_bool :: #force_inline proc(w: ^Writer, v: bool) {
	put_u8(w, 1 if v else 0)
}

put_u16 :: #force_inline proc(w: ^Writer, v: u16) {
	b := w_raw(w, 2)
	when ODIN_ENDIAN == .Little {
		intrinsics.unaligned_store((^u16)(&b[0]), v)
	} else {
		b[0] = u8(v)
		b[1] = u8(v >> 8)
	}
}

put_u32 :: #force_inline proc(w: ^Writer, v: u32) {
	b := w_raw(w, 4)
	when ODIN_ENDIAN == .Little {
		intrinsics.unaligned_store((^u32)(&b[0]), v)
	} else {
		for i in 0 ..< 4 {
			b[i] = u8(v >> uint(8 * i))
		}
	}
}

put_u64 :: #force_inline proc(w: ^Writer, v: u64) {
	b := w_raw(w, 8)
	when ODIN_ENDIAN == .Little {
		intrinsics.unaligned_store((^u64)(&b[0]), v)
	} else {
		for i in 0 ..< 8 {
			b[i] = u8(v >> uint(8 * i))
		}
	}
}

put_i64 :: #force_inline proc(w: ^Writer, v: i64) {
	put_u64(w, u64(v))
}

put_int :: #force_inline proc(w: ^Writer, v: int) {
	put_i64(w, i64(v))
}

put_f64 :: #force_inline proc(w: ^Writer, v: f64) {
	put_u64(w, transmute(u64)v)
}

put_str :: proc(w: ^Writer, s: string) {
	put_u32(w, u32(len(s)))
	if len(s) > 0 {
		b := w_raw(w, len(s))
		copy(b, s)
	}
}

put_bytes :: proc(w: ^Writer, s: []u8) {
	put_u32(w, u32(len(s)))
	if len(s) > 0 {
		b := w_raw(w, len(s))
		copy(b, s)
	}
}

// put_raw appends bytes verbatim (no length prefix): used to copy
// previously serialized records into a new payload without re-serializing.
put_raw :: proc(w: ^Writer, s: []u8) {
	if len(s) == 0 {
		return
	}
	b := w_raw(w, len(s))
	copy(b, s)
}

put_pod_slice :: proc(w: ^Writer, s: []$T) {
	put_u32(w, u32(len(s)))
	if len(s) > 0 {
		n := len(s) * size_of(T)
		b := w_raw(w, n)
		mem.copy(&b[0], raw_data(s), n)
	}
}

Reader :: struct {
	data: []u8,
	off:  int,
	ok:   bool,
}

reader_make :: proc(data: []u8) -> Reader {
	return Reader{data = data, ok = true}
}

@(private)
r_raw :: #force_inline proc(r: ^Reader, n: int) -> []u8 {
	if !r.ok || n < 0 || r.off + n > len(r.data) {
		r.ok = false
		return nil
	}
	s := r.data[r.off:r.off + n]
	r.off += n
	return s
}

get_u8 :: #force_inline proc(r: ^Reader) -> u8 {
	if !r.ok || r.off >= len(r.data) {
		r.ok = false
		return 0
	}
	v := r.data[r.off]
	r.off += 1
	return v
}

get_bool :: #force_inline proc(r: ^Reader) -> bool {
	return get_u8(r) != 0
}

get_u16 :: #force_inline proc(r: ^Reader) -> u16 {
	if !r.ok || r.off + 2 > len(r.data) {
		r.ok = false
		return 0
	}
	v := intrinsics.unaligned_load((^u16)(&r.data[r.off]))
	r.off += 2
	when ODIN_ENDIAN == .Big {
		v = intrinsics.byte_swap(v)
	}
	return v
}

get_u32 :: #force_inline proc(r: ^Reader) -> u32 {
	if !r.ok || r.off + 4 > len(r.data) {
		r.ok = false
		return 0
	}
	v := intrinsics.unaligned_load((^u32)(&r.data[r.off]))
	r.off += 4
	when ODIN_ENDIAN == .Big {
		v = intrinsics.byte_swap(v)
	}
	return v
}

get_u64 :: #force_inline proc(r: ^Reader) -> u64 {
	if !r.ok || r.off + 8 > len(r.data) {
		r.ok = false
		return 0
	}
	v := intrinsics.unaligned_load((^u64)(&r.data[r.off]))
	r.off += 8
	when ODIN_ENDIAN == .Big {
		v = intrinsics.byte_swap(v)
	}
	return v
}

get_i64 :: #force_inline proc(r: ^Reader) -> i64 {
	return i64(get_u64(r))
}

get_int :: #force_inline proc(r: ^Reader) -> int {
	return int(i64(get_u64(r)))
}

get_f64 :: #force_inline proc(r: ^Reader) -> f64 {
	return transmute(f64)get_u64(r)
}

// get_str copies the string out of the payload: the reader's backing buffer may
// be reused or freed while the imported value keeps living.
get_str :: proc(r: ^Reader, allocator := context.allocator) -> string {
	n := int(get_u32(r))
	b := r_raw(r, n)
	if b == nil {
		return ""
	}
	if n == 0 {
		return ""
	}
	out := make([]u8, n, allocator)
	copy(out, b)
	return string(out)
}

// get_block returns the next n bytes as a view into the reader's buffer
// (no copy), for callers that decode a fixed-layout block themselves. The
// view is only valid while the buffer lives, like get_str_view.
get_block :: #force_inline proc(r: ^Reader, n: int) -> []u8 {
	return r_raw(r, n)
}

// get_str_view does not copy: the returned string aliases the input buffer and
// is only valid while that buffer lives.
get_str_view :: proc(r: ^Reader) -> string {
	n := int(get_u32(r))
	b := r_raw(r, n)
	if b == nil {
		return ""
	}
	return string(b)
}

get_bytes :: proc(r: ^Reader, allocator := context.allocator) -> []u8 {
	n := int(get_u32(r))
	b := r_raw(r, n)
	if b == nil {
		return nil
	}
	if n == 0 {
		return nil
	}
	out := make([]u8, n, allocator)
	copy(out, b)
	return out
}

get_pod_slice :: proc(r: ^Reader, $T: typeid, allocator := context.allocator) -> []T {
	n := int(get_u32(r))
	if n * size_of(T) < 0 {
		r.ok = false
		return nil
	}
	b := r_raw(r, n * size_of(T))
	if b == nil {
		r.ok = false
		return nil
	}
	if n == 0 {
		return nil
	}
	out := make([]T, n, allocator)
	mem.copy(raw_data(out), &b[0], n * size_of(T))
	return out
}

// skip advances past n bytes, for unknown trailing sections.
skip :: proc(r: ^Reader, n: int) {
	_ = r_raw(r, n)
}
