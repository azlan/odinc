package strtab

import "core:testing"

@(test)
test_basic :: proc(t: ^testing.T) {
	m: Str_Table(int)
	init(&m, 4)
	defer destroy(&m)

	for i in 0 ..< 1000 {
		_ = i
	}
	// Distinct keys with a shared prefix exercise collision handling.
	key_bufs: [200][8]u8
	keys: [200]string
	for i in 0 ..< 200 {
		buf := &key_bufs[i]
		v := i
		n := 0
		for {
			buf[n] = u8('a' + v % 26)
			n += 1
			v /= 26
			if v == 0 { break }
		}
		keys[i] = string(buf[:n])
		old, existed := set(&m, keys[i], i)
		testing.expect(t, !existed, "fresh key must not exist")
		testing.expect_value(t, old, 0)
	}
	testing.expect_value(t, m.count, 200)
	for i in 0 ..< 200 {
		v, ok := get(&m, keys[i])
		testing.expect(t, ok, "inserted key must be found")
		testing.expect_value(t, v, i)
	}
	_, missing := get(&m, "zzzzzzzzz")
	testing.expect(t, !missing, "absent key must miss")

	// Overwrite keeps one entry.
	_, existed := set(&m, keys[3], 999)
	testing.expect(t, existed, "overwrite reports existence")
	testing.expect_value(t, m.count, 200)
	v3, _ := get(&m, keys[3])
	testing.expect_value(t, v3, 999)

	p := get_ptr(&m, keys[5])
	testing.expect(t, p != nil)
	testing.expect_value(t, p^, 5)
}

@(test)
test_empty_string_and_long :: proc(t: ^testing.T) {
	m: Str_Table(string)
	init(&m)
	defer destroy(&m)
	set(&m, "", "empty")
	set(&m, "a", "one")
	set(&m, "this/is/a/longer__pkg$mangled_name$nested12", "long")
	v0, ok0 := get(&m, "")
	testing.expect(t, ok0)
	testing.expect_value(t, v0, "empty")
	vl, okl := get(&m, "this/is/a/longer__pkg$mangled_name$nested12")
	testing.expect(t, okl)
	testing.expect_value(t, vl, "long")
}
