// Runtime benchmark: recursive fib(30).
//
// The result is returned as the process exit status (low 8 bits) so the
// harness can compare the direct and SSA builds for correctness while perf
// counts the retired instructions of the whole workload.
package main

fib :: proc(n: int) -> int {
	if n < 2 {
		return n
	}
	return fib(n - 1) + fib(n - 2)
}

main :: proc() -> int {
	return fib(30) & 0xff
}
