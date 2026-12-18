// Runtime benchmark: 20 simultaneously live values updated in a loop.
//
// Every accumulator reads its neighbour, so all 20 are live across the back
// edge: a register-pressure case for the allocator (spill/reload cost).
package main

main :: proc() -> int {
	a0, a1, a2, a3, a4, a5, a6, a7, a8, a9: int
	a10, a11, a12, a13, a14, a15, a16, a17, a18, a19: int
	a0 = 1
	a1 = 2
	a2 = 3
	a3 = 4
	a4 = 5
	a5 = 6
	a6 = 7
	a7 = 8
	a8 = 9
	a9 = 10
	a10 = 11
	a11 = 12
	a12 = 13
	a13 = 14
	a14 = 15
	a15 = 16
	a16 = 17
	a17 = 18
	a18 = 19
	a19 = 20
	for i := 0; i < 1_000_000; i += 1 {
		a0 = (a0 * 3 + a1 + i) & 0xffff
		a1 = (a1 * 3 + a2 + i) & 0xffff
		a2 = (a2 * 3 + a3 + i) & 0xffff
		a3 = (a3 * 3 + a4 + i) & 0xffff
		a4 = (a4 * 3 + a5 + i) & 0xffff
		a5 = (a5 * 3 + a6 + i) & 0xffff
		a6 = (a6 * 3 + a7 + i) & 0xffff
		a7 = (a7 * 3 + a8 + i) & 0xffff
		a8 = (a8 * 3 + a9 + i) & 0xffff
		a9 = (a9 * 3 + a10 + i) & 0xffff
		a10 = (a10 * 3 + a11 + i) & 0xffff
		a11 = (a11 * 3 + a12 + i) & 0xffff
		a12 = (a12 * 3 + a13 + i) & 0xffff
		a13 = (a13 * 3 + a14 + i) & 0xffff
		a14 = (a14 * 3 + a15 + i) & 0xffff
		a15 = (a15 * 3 + a16 + i) & 0xffff
		a16 = (a16 * 3 + a17 + i) & 0xffff
		a17 = (a17 * 3 + a18 + i) & 0xffff
		a18 = (a18 * 3 + a19 + i) & 0xffff
		a19 = (a19 * 3 + a0 + i) & 0xffff
	}
	return (a0 + a1 + a2 + a3 + a4 + a5 + a6 + a7 + a8 + a9 +
		a10 + a11 + a12 + a13 + a14 + a15 + a16 + a17 + a18 + a19) & 0xff
}
