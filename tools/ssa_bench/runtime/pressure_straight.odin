// Runtime benchmark: 20 long-lived values in straight-line code.
//
// Each value depends on the previous ones and every value is used by the
// final sum, so all 20 are live at once without any loop phi: pure
// spill/reload pressure in a single basic block.
package main

// A global seed keeps the chain out of constant folding.
seed: int = 7

main :: proc() -> int {
	v0 := seed
	v1 := v0 * 3 + 1
	v2 := v1 ~ v0
	v3 := v2 + v1 * 5
	v4 := v3 * 7 - v2
	v5 := v4 ~ v3
	v6 := v5 * 3 + v4
	v7 := v6 - v5 * 11
	v8 := v7 ~ v6
	v9 := v8 * 13 + v7
	v10 := v9 * 5 - v8
	v11 := v10 ~ v9
	v12 := v11 * 7 + v10
	v13 := v12 - v11 * 3
	v14 := v13 ~ v12
	v15 := v14 * 17 + v13
	v16 := v15 * 3 - v14
	v17 := v16 ~ v15
	v18 := v17 * 19 + v16
	v19 := v18 - v17 * 5
	return (v0 + v1 + v2 + v3 + v4 + v5 + v6 + v7 + v8 + v9 +
		v10 + v11 + v12 + v13 + v14 + v15 + v16 + v17 + v18 + v19) & 0xff
}
