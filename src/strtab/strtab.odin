// Package strtab: open-addressing string-keyed table for the compiler's hot
// name indexes.
//
// The official runtime map (core) is a Swiss table whose insert path copies
// keys and values through several layers of indirection; for the compiler's
// short string keys that costs ~500 instructions per insert and ~85 per
// lookup. This table stores the hash next to the key so a probe is one
// compare, and inserts write the three fields directly.
package strtab

import "base:runtime"

// Hash of a string, tuned for short keys: 8-byte folds with a final mix so
// the low bits (used for slot selection) are well distributed.
str_hash :: #force_inline proc(s: string) -> u64 #no_bounds_check {
	n := len(s)
	p := uintptr(raw_data(s))
	h := u64(n) * 0x9E3779B97F4A7C15
	i := 0
	for ; i + 8 <= n; i += 8 {
		w := (cast(^u64)(p + uintptr(i)))^
		h = (h ~ w) * 0xBF58476D1CE4E5B9
		h ~= h >> 31
	}
	if i < n {
		t: u64
		for ; i < n; i += 1 {
			t = (t << 8) | u64(s[i])
		}
		h = (h ~ t) * 0x94D049BB133111EB
	}
	h ~= h >> 32
	h *= 0xD6E8FEB86659FD93
	return h ~ (h >> 32)
}

// Empty slot marker; stored hashes always have bit 0 set, so 0 is free for it.
EMPTY :: u64(0)

Str_Table :: struct($V: typeid) {
	hashes: []u64,
	keys:   []string,
	vals:   []V,
	count:  int,
	// Allocator of hashes/keys/vals (and the one destroy returns them to).
	// A table that outlives the context it was created in (the checker's
	// tables live under per-request arenas in the daemon) must pin its own.
	allocator: runtime.Allocator,
}

@(private)
grow :: proc(t: ^Str_Table($V), min_cap: int) #no_bounds_check {
	if t.allocator.procedure == nil {
		t.allocator = context.allocator
	}
	al := t.allocator
	old_h := t.hashes
	old_k := t.keys
	old_v := t.vals
	cap := 16
	for cap < min_cap * 2 {
		cap <<= 1
	}
	t.hashes = make([]u64, cap, al)
	t.keys = make([]string, cap, al)
	t.vals = make([]V, cap, al)
	mask := cap - 1
	for i in 0 ..< len(old_h) {
		h := old_h[i]
		if h == EMPTY {
			continue
		}
		slot := int(h) & mask
		for t.hashes[slot] != EMPTY {
			slot = (slot + 1) & mask
		}
		t.hashes[slot] = h
		t.keys[slot] = old_k[i]
		t.vals[slot] = old_v[i]
	}
	if old_h != nil {
		delete(old_h, al)
		delete(old_k, al)
		delete(old_v, al)
	}
}

init :: proc(t: ^Str_Table($V), hint: int = 16, allocator := context.allocator) {
	t^ = {}
	t.allocator = allocator
	grow(t, hint if hint > 0 else 16)
}

destroy :: proc(t: ^Str_Table($V)) {
	if t == nil {
		return
	}
	al := t.allocator
	if al.procedure == nil {
		al = context.allocator
	}
	delete(t.hashes, al)
	delete(t.keys, al)
	delete(t.vals, al)
	t^ = {}
}

get :: #force_inline proc(t: ^Str_Table($V), key: string) -> (V, bool) #no_bounds_check {
	if len(t.hashes) == 0 {
		return {}, false
	}
	h := str_hash(key) | 1
	mask := len(t.hashes) - 1
	for slot := int(h) & mask; ; slot = (slot + 1) & mask {
		hs := t.hashes[slot]
		if hs == EMPTY {
			return {}, false
		}
		if hs == h && len(t.keys[slot]) == len(key) && t.keys[slot] == key {
			return t.vals[slot], true
		}
	}
}

// get_ptr returns a pointer to the stored value, or nil. Valid until the next
// insert.
get_ptr :: proc(t: ^Str_Table($V), key: string) -> ^V #no_bounds_check {
	if len(t.hashes) == 0 {
		return nil
	}
	h := str_hash(key) | 1
	mask := len(t.hashes) - 1
	for slot := int(h) & mask; ; slot = (slot + 1) & mask {
		hs := t.hashes[slot]
		if hs == EMPTY {
			return nil
		}
		if hs == h && len(t.keys[slot]) == len(key) && t.keys[slot] == key {
			return &t.vals[slot]
		}
	}
}

set :: proc(t: ^Str_Table($V), key: string, val: V) -> (old: V, existed: bool) #no_bounds_check {
	if len(t.hashes) == 0 || t.count * 2 >= len(t.hashes) {
		grow(t, t.count + 1)
	}
	h := str_hash(key) | 1
	mask := len(t.hashes) - 1
	for slot := int(h) & mask; ; slot = (slot + 1) & mask {
		hs := t.hashes[slot]
		if hs == EMPTY {
			t.hashes[slot] = h
			t.keys[slot] = key
			t.vals[slot] = val
			t.count += 1
			return {}, false
		}
		if hs == h && len(t.keys[slot]) == len(key) && t.keys[slot] == key {
			old = t.vals[slot]
			t.vals[slot] = val
			return old, true
		}
	}
}

// set_if_absent inserts key->val only when key is not present yet. One probe
// serves both the get and the set of the common `if _, exists := ...;
// !exists { ... }` pattern, which otherwise hashes the key twice.
set_if_absent :: proc(t: ^Str_Table($V), key: string, val: V) -> (old: V, existed: bool) #no_bounds_check {
	if len(t.hashes) == 0 || t.count * 2 >= len(t.hashes) {
		grow(t, t.count + 1)
	}
	h := str_hash(key) | 1
	mask := len(t.hashes) - 1
	for slot := int(h) & mask; ; slot = (slot + 1) & mask {
		hs := t.hashes[slot]
		if hs == EMPTY {
			t.hashes[slot] = h
			t.keys[slot] = key
			t.vals[slot] = val
			t.count += 1
			return {}, false
		}
		if hs == h && len(t.keys[slot]) == len(key) && t.keys[slot] == key {
			return t.vals[slot], true
		}
	}
}
