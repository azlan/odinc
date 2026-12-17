package arena

import "base:runtime"

foreign import libc "system:c"
foreign libc {
	mmap   :: proc(addr: rawptr, length: int, prot: i32, flags: i32, fd: i32, offset: i64) -> rawptr ---
	munmap :: proc(addr: rawptr, length: int) -> i32 ---
	memcpy :: proc(dst: rawptr, src: rawptr, size: int) -> rawptr ---
}

Block :: struct {
	next: ^Block,
	used: int,
	cap:  int,
}

Arena :: struct {
	head: ^Block,
}

BLOCK_DATA_OFFSET :: ((size_of(Block) + 15) / 16) * 16
BLOCK_MIN_CAP :: 1 * 1024 * 1024

make :: proc() -> Arena {
	return Arena{}
}

destroy :: proc(a: ^Arena) {
	if a == nil {
		return
	}
	b := a.head
	for b != nil {
		next := b.next
		munmap(rawptr(b), BLOCK_DATA_OFFSET + b.cap)
		b = next
	}
	a.head = nil
}

allocator :: proc(a: ^Arena) -> runtime.Allocator {
	return runtime.Allocator{procedure = arena_proc, data = rawptr(a)}
}

@(private)
arena_alloc :: #force_inline proc(a: ^Arena, size, alignment: int, zero: bool) -> rawptr #no_bounds_check {
	if size <= 0 {
		return nil
	}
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
	cap := BLOCK_MIN_CAP
	if size + al > cap {
		cap = size + al
	}
	nb := cast(^Block)mmap(nil, BLOCK_DATA_OFFSET + cap, 3, 0x22, -1, 0)
	if nb == nil || uintptr(nb) > ~uintptr(4095) {
		return nil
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
