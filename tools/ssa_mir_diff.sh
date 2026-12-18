#!/usr/bin/env bash
# Compare one procedure's MIR between the linear-scan and all-spilled
# allocators.
#
# Usage: tools/ssa_mir_diff.sh <source.odin> <proc-name-substring> [odinc flags...]
#
# Both dumps come from the same selection, so their *skeleton* - labels,
# branches, calls and outgoing stack-argument stores - must be identical; only
# register/slot locations (and the boundary moves the linear scan inserts)
# may differ. Any skeleton difference is an allocator bug: a dropped or moved
# store, a retargeted branch, or a stack argument stored at another offset.
#
# ODIN_ROOT must be set for programs that import core.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODINC="${ODINC_BIN:-$ROOT/bin/odinc}"
SRC="${1:?usage: ssa_mir_diff.sh <source.odin> <proc> [flags...]}"
PROC="${2:?usage: ssa_mir_diff.sh <source.odin> <proc> [flags...]}"
shift 2

TMP="${TMPDIR:-/tmp}/ssa_mir_diff.$$"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

skeleton() {
	# "<op>" plus the structural payload: stack offsets of outgoing stores,
	# branch/call targets. Everything location-specific is dropped.
	awk -v want="$PROC" '
		/^--- MIR (post-alloc|pre-alloc)/ { inblk = index($0, want) > 0; next }
		/^--- / { inblk = 0 }
		inblk && /^ *[0-9]+ / {
			op = $2
			line = $0
			imm = ""
			if (match(line, /imm=[-0-9]+/)) imm = substr(line, RSTART + 4, RLENGTH - 4)
			if (op == "store_stack") {
				# the destination operand names the outgoing offset
				if (match(line, /\[rsp\+[0-9]+\]/)) {
					off = substr(line, RSTART + 5, RLENGTH - 6)
					printf "store_stack [rsp+%s]\n", off
				} else {
					printf "store_stack ?\n"
				}
				next
			}
			if (op == "label" || op == "jmp" || op == "jcc" || op == "call") {
				printf "%s %s\n", op, imm
			}
		}'
}

for ra in linear spill; do
	ODINC_SSA_DUMP_ALLOC=1 ODINC_SSA_DUMP_PROC="$PROC" \
		"$ODINC" build "$SRC" -backend:ssa "-ssa-regalloc:$ra" -o "$TMP/out_$ra" \
		"$@" > /dev/null 2> "$TMP/$ra.log"
	skeleton < "$TMP/$ra.log" > "$TMP/$ra.skel"
done

n="$(wc -l < "$TMP/spill.skel")"
if (( n == 0 )); then
	echo "ssa_mir_diff: $PROC: not SSA-emitted in this program (empty skeleton)" >&2
	exit 2
fi
if diff -u "$TMP/spill.skel" "$TMP/linear.skel" > "$TMP/diff.txt"; then
	echo "ssa_mir_diff: $PROC: skeletons identical ($n instructions)"
else
	echo "ssa_mir_diff: $PROC: SKELETON DIFFERS (spill vs linear)"
	cat "$TMP/diff.txt"
	exit 1
fi
