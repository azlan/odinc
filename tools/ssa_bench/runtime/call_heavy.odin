// Runtime benchmark: a call-heavy integer loop.
//
// #force_no_inline keeps `step` a real call so the loop measures call
// sequences (argument setup, prologue/epilogue, return) rather than an
// inlined arithmetic chain.
package main

#force_no_inline
step :: proc(a, b: int) -> int {
	return (a + b * 3) & 0xffff
}

main :: proc() -> int {
	s := 0
	for i := 0; i < 10_000_000; i += 1 {
		s = step(s, i)
	}
	return s & 0xff
}
