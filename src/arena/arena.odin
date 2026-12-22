package arena

import "base:runtime"

foreign import libc "system:c"
foreign libc {
	mmap    :: proc(addr: rawptr, length: int, prot: i32, flags: i32, fd: i32, offset: i64) -> rawptr ---
	munmap  :: proc(addr: rawptr, length: int) -> i32 ---
	madvise :: proc(addr: rawptr, length: int, advice: i32) -> i32 ---
	memcpy  :: proc(dst: rawptr, src: rawptr, size: int) -> rawptr ---
}

MADV_HUGEPAGE :: 14

Block :: struct {
	next: ^Block,
	used: int,
	cap:  int,
}

Arena :: struct {
	head:  ^Block,
	// Bytes handed out by this arena (accounting only, see total_allocated).
	total: int,
}

// Accounting shared by every arena allocator: bytes handed out and bytes
// returned by destroys. A build arena never reuses memory, so their difference
// is the footprint live arenas hold, which is what a memory budget must watch.
total_allocated: int
total_reclaimed: int

BLOCK_DATA_OFFSET :: ((size_of(Block) + 15) / 16) * 16
BLOCK_MIN_CAP :: 1 * 1024 * 1024

make :: proc() -> Arena {
	return Arena{}
}

destroy :: proc(a: ^Arena) {
	if a == nil {
		return
	}
	total_reclaimed += a.total
	b := a.head
	for b != nil {
		next := b.next
		munmap(rawptr(b), BLOCK_DATA_OFFSET + b.cap)
		b = next
	}
	a.head = nil
	a.total = 0
}

allocator :: proc(a: ^Arena) -> runtime.Allocator {
	return runtime.Allocator{procedure = arena_proc, data = rawptr(a)}
}

@(private)
arena_alloc :: #force_inline proc(a: ^Arena, size, alignment: int, zero: bool) -> rawptr #no_bounds_check {
	if size <= 0 {
		return nil
	}
	a.total += size
	total_allocated += size
	_ = zero
	al := alignment
	if al < 16 {
		al = 16
	}
	b := a.head
	if b != nil {
		base := uintptr(b) + uintptr(BLOCK_DATA_OFFSET)
		cur := base + uintptr(b.used)
		aligned := (cur + uintptr(al) - 1) & ~(uintptr(al) - 1)
		off := int(aligned - base)
		if off + size <= b.cap {
			b.used = off + size
			return rawptr(aligned)
		}
	}
	// Grow later blocks (1, 2, 4, then 4 MiB): a long-lived arena spans
	// hundreds of 1 MiB blocks otherwise, and a block under 2 MiB can never
	// be backed by a huge page. The cap keeps the tail of a half-used last
	// block small - a huge page is faulted whole, used or not.
	n_blocks := 0
	for b0 := a.head; b0 != nil; b0 = b0.next {
		n_blocks += 1
	}
	cap := BLOCK_MIN_CAP
	if n_blocks > 0 {
		shift := n_blocks + 1 if n_blocks < 3 else 3
		cap = BLOCK_MIN_CAP << uint(shift - 1)
	}
	if size + al > cap {
		cap = size + al
	}
	nb := cast(^Block)mmap(nil, BLOCK_DATA_OFFSET + cap, 3, 0x22, -1, 0)
	if nb == nil || uintptr(nb) > ~uintptr(4095) {
		return nil
	}
	// One compiler run touches hundreds of MB of fresh arena memory; backing
	// it with huge pages (where the system allows it) removes most of the
	// per-4K page faults and the TLB pressure that come with it. The kernel
	// only uses huge pages on mappings that cover them, hence the growth
	// above; on a 1 MiB block this call is a no-op that still costs a syscall.
	if cap >= 2 * 1024 * 1024 {
		madvise(rawptr(nb), BLOCK_DATA_OFFSET + cap, MADV_HUGEPAGE)
	}
	nb.next = a.head
	nb.used = 0
	nb.cap = cap
	a.head = nb
	base := uintptr(nb) + uintptr(BLOCK_DATA_OFFSET)
	aligned := (base + uintptr(al) - 1) & ~(uintptr(al) - 1)
	off := int(aligned - base)
	nb.used = off + size
	return rawptr(aligned)
}

@(private)
arena_proc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode,
                   size, alignment: int,
                   old_memory: rawptr, old_size: int,
                   location: runtime.Source_Code_Location = #caller_location) -> ([]byte, runtime.Allocator_Error) #no_bounds_check {
	a := cast(^Arena)allocator_data
	switch mode {
	case .Alloc:
		p := arena_alloc(a, size, alignment, true)
		if p == nil {
			return nil, .Out_Of_Memory
		}
		return ([^]u8)(p)[:size], nil
	case .Alloc_Non_Zeroed:
		p := arena_alloc(a, size, alignment, false)
		if p == nil {
			return nil, .Out_Of_Memory
		}
		return ([^]u8)(p)[:size], nil
	case .Free:
		return nil, nil
	case .Free_All:
		return nil, nil
	case .Resize, .Resize_Non_Zeroed:
		_ = mode
		// Growing the most recent allocation extends in place: the bump
		// pointer sits exactly at old_memory+old_size, so a copy would move
		// the bytes onto themselves. Appending to a scratch dynamic array
		// (the checker's stack-like buffers) is usually this case.
		b := a.head
		if b != nil && old_memory != nil && old_size > 0 && size > old_size {
			base := uintptr(b) + uintptr(BLOCK_DATA_OFFSET)
			al := alignment
			if al < 16 { al = 16 }
			om := uintptr(old_memory)
			aligned := (om + uintptr(al) - 1) & ~(uintptr(al) - 1)
			if aligned == om && om + uintptr(old_size) == base + uintptr(b.used) {
				off := int(om - base)
				if off + size <= b.cap {
					b.used = off + size
					a.total += size - old_size
					total_allocated += size - old_size
					return ([^]u8)(old_memory)[:size], nil
				}
			}
		}
		np := arena_alloc(a, size, alignment, false)
		if np == nil {
			return nil, .Out_Of_Memory
		}
		if old_memory != nil && old_size > 0 {
			n := old_size
			if size < n {
				n = size
			}
			if n > 0 {
				memcpy(np, old_memory, n)
			}

		}
		return ([^]u8)(np)[:size], nil
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, nil
}

// --- Scoped child arena ---
//
// Scoped is a child arena over a parent allocator: allocations come from its
// own blocks, and scoped_destroy returns every one of them at once. Frees and
// resizes of memory it does not own are forwarded to the parent unchanged, so
// memory the parent handed out earlier keeps its own lifetime. It is meant for
// one bounded phase of work (one procedure's register allocation) whose
// escaping results are copied out into the parent before the scope ends -
// anything allocated here and kept past scoped_destroy would dangle.
Scoped :: struct {
	own:    Arena,
	parent: runtime.Allocator,
}

scoped_make :: proc(parent: runtime.Allocator) -> Scoped {
	return Scoped{parent = parent}
}

// scoped_destroy returns all of the child's blocks. Memory allocated through
// the scope that was already forwarded to the parent is unaffected.
scoped_destroy :: proc(s: ^Scoped) {
	destroy(&s.own)
	s^ = Scoped{}
}

scoped_allocator :: proc(s: ^Scoped) -> runtime.Allocator {
	return runtime.Allocator{procedure = scoped_proc, data = rawptr(s)}
}

// scoped_owns reports whether p was handed out by this scope's own arena. The
// block list is short (blocks are at least BLOCK_MIN_CAP bytes), so the linear
// scan is cheap.
scoped_owns :: proc(s: ^Scoped, p: rawptr) -> bool {
	if p == nil {
		return false
	}
	addr := uintptr(p)
	b := s.own.head
	for b != nil {
		base := uintptr(b)
		if addr >= base && addr < base + uintptr(BLOCK_DATA_OFFSET) + uintptr(b.cap) {
			return true
		}
		b = b.next
	}
	return false
}

@(private)
scoped_proc :: proc(allocator_data: rawptr, mode: runtime.Allocator_Mode,
                    size, alignment: int,
                    old_memory: rawptr, old_size: int,
                    location: runtime.Source_Code_Location = #caller_location) -> ([]byte, runtime.Allocator_Error) #no_bounds_check {
	s := cast(^Scoped)allocator_data
	own := runtime.Allocator{procedure = arena_proc, data = rawptr(&s.own)}
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		return own.procedure(own.data, mode, size, alignment, nil, 0, location)
	case .Free:
		if scoped_owns(s, old_memory) {
			return nil, nil
		}
		return s.parent.procedure(s.parent.data, mode, size, alignment, old_memory, old_size, location)
	case .Resize, .Resize_Non_Zeroed:
		// Growing an array that already lives in the scope stays in the
		// scope (its final contents are copied out before destroy); growing
		// one the parent owns must stay in the parent, where its lifetime
		// rules hold. Resizing from nil starts in the scope: a caller that
		// needs the result past the scope copies it out.
		if old_memory == nil || scoped_owns(s, old_memory) {
			return own.procedure(own.data, mode, size, alignment, old_memory, old_size, location)
		}
		return s.parent.procedure(s.parent.data, mode, size, alignment, old_memory, old_size, location)
	case .Free_All:
		// Free only the scope's own memory: the parent's allocations were
		// not made through this scope and must keep their lifetime.
		destroy(&s.own)
		return nil, nil
	case .Query_Features:
		set := (^runtime.Allocator_Mode_Set)(old_memory)
		if set != nil {
			set^ = {.Alloc, .Alloc_Non_Zeroed, .Free, .Resize, .Resize_Non_Zeroed, .Query_Features}
		}
		return nil, nil
	case .Query_Info:
		return nil, .Mode_Not_Implemented
	}
	return nil, nil
}
