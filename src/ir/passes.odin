package ir

import "../types"
import "core:fmt"
import "core:os"

// The fixed SSA pass pipeline (M8.4), from docs/qbe_backend_design.md section 5:
//
//   mem2reg (SSA construction), then bounded rounds of
//   const_fold -> copy_prop -> block_cleanup -> dce
//
// There is no pass manager: run_passes is one function with a fixed list.
// Passes are optional so the pre-pass IR stays available as a reference mode
// for differential testing (`-ssa-passes:off`).

Pass_Mode :: enum u8 {
	Off,
	Basic,
}

MAX_SIMPLIFY_ROUNDS :: 3

Pass_Stats :: struct {
	mem2reg_promoted: int,
	folded:           int,
	unified:          int,
	cse:              int,
	forwarded:        int,
	dce_removed:      int,
	blocks_removed:   int,
	rounds:           int,
}

@(private)
name_contains :: proc(haystack, needle: string) -> bool {
	if len(needle) > len(haystack) {
		return false
	}
	for i in 0 ..= len(haystack) - len(needle) {
		match := true
		for j in 0 ..< len(needle) {
			if haystack[i + j] != needle[j] {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// maybe_dump prints the textual IR after a pass when ODINC_DEBUG_IR_DUMP is set
// (the IR-level counterpart of ODINC_DEBUG_SSA_DUMP).
@(private)
maybe_dump :: proc(fn: ^Function, tt: ^types.Table, tag: string) {
	value, ok := os.lookup_env("ODINC_DEBUG_IR_DUMP", context.temp_allocator)
	if !ok || value == "" {
		return
	}
	if filter, fok := os.lookup_env("ODINC_DEBUG_IR_DUMP_PROC", context.temp_allocator); fok && filter != "" {
		if !name_contains(fn.name, filter) {
			return
		}
	}
	text := dump_function(fn, tt)
	defer delete(text)
	fmt.eprintf("--- IR %s ---\n%s", tag, text)
}

// verify_ok runs the IR verifier and frees its diagnostics. On failure the
// errors are printed to stderr so a broken pass names itself.
verify_ok :: proc(fn: ^Function, tt: ^types.Table, tag: string) -> bool {
	errs := verify(fn, tt)
	ok := len(errs) == 0
	if !ok {
		fmt.eprintfln("ir: verifier failed after %s (%s):", tag, fn.name)
		for e in errs {
			fmt.eprintfln("  %s", e)
		}
		text := dump_function(fn, tt)
		defer delete(text)
		fmt.eprintf("%s", text)
	}
	for e in errs {
		delete(e)
	}
	delete(errs)
	return ok
}

// run_passes applies the fixed pipeline to one function. With verify_each the
// verifier runs before and after every pass (tests and debug runs); production
// runs it only through ODINC_DEBUG_IR_VERIFY in the driver. ok is false when a pass
// produced invalid IR.
run_passes :: proc(fn: ^Function, tt: ^types.Table, mode: Pass_Mode = .Basic, verify_each := false) -> (stats: Pass_Stats, ok: bool) {
	if mode == .Off {
		return stats, true
	}
	if verify_each && !verify_ok(fn, tt, "the pass pipeline's input") {
		return stats, false
	}
	promoted, _ := mem2reg(fn, tt)
	stats.mem2reg_promoted = promoted
	maybe_dump(fn, tt, "mem2reg")
	if verify_each && !verify_ok(fn, tt, "mem2reg") {
		return stats, false
	}
	for _ in 0 ..< MAX_SIMPLIFY_ROUNDS {
		stats.rounds += 1
		changed := false
		if n := fold_constants(fn, tt); n > 0 {
			stats.folded += n
			changed = true
		}
		maybe_dump(fn, tt, "const fold")
		if verify_each && !verify_ok(fn, tt, "constant folding") {
			return stats, false
		}
		if n := copy_prop(fn); n > 0 {
			stats.unified += n
			changed = true
		}
		maybe_dump(fn, tt, "copy prop")
		if verify_each && !verify_ok(fn, tt, "copy propagation") {
			return stats, false
		}
		if n := gvn(fn); n > 0 {
			stats.cse += n
			changed = true
		}
		maybe_dump(fn, tt, "gvn")
		if verify_each && !verify_ok(fn, tt, "GVN") {
			return stats, false
		}
		if n := store_load_forward(fn, tt); n > 0 {
			stats.forwarded += n
			changed = true
		}
		maybe_dump(fn, tt, "store forwarding")
		if verify_each && !verify_ok(fn, tt, "store-to-load forwarding") {
			return stats, false
		}
		before := len(fn.blocks)
		if block_cleanup(fn) {
			changed = true
			stats.blocks_removed += before - len(fn.blocks)
		}
		maybe_dump(fn, tt, "block cleanup")
		if verify_each && !verify_ok(fn, tt, "block cleanup") {
			return stats, false
		}
		if n := dce(fn); n > 0 {
			stats.dce_removed += n
			changed = true
		}
		maybe_dump(fn, tt, "dce")
		if verify_each && !verify_ok(fn, tt, "dead code elimination") {
			return stats, false
		}
		if !changed {
			break
		}
	}
	return stats, true
}
