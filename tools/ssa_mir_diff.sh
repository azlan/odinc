#!/usr/bin/env bash
# Compare one procedure's MIR between the linear-scan and all-spilled
# allocators.
#
# Usage: tools/ssa_mir_diff.sh <source.odin> <proc-name-substring> [odinc flags...]
#
# Both dumps come from the same selection, so they differ only in the
# allocator's work: locations, and the boundary moves the linear scan inserts.
# The comparison is done in two layers:
#
#   skeleton  labels, branch/call targets and every outgoing stack-argument
#             store offset - must be identical;
#   shape     per instruction (after aligning the two op sequences and
#             dropping the linear scan's inserted moves), each operand
#             normalized to (kind, word) with kind in {reg, slot, stack, imm} -
#             a mismatch is a wrong assignment or boundary move.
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

for ra in linear spill; do
	ODINC_DEBUG_SSA_DUMP_ALLOC=1 ODINC_DEBUG_SSA_DUMP_PROC="$PROC" \
		"$ODINC" build "$SRC" -backend:ssa "-ssa-regalloc:$ra" -o "$TMP/out_$ra" \
		"$@" > /dev/null 2> "$TMP/$ra.log"
done

PROC="$PROC" python3 - "$TMP/spill.log" "$TMP/linear.log" <<'PY'
import os, re, sys

want = os.environ["PROC"]

def block(path):
    """The MIR instructions of the first post-alloc block naming `want`."""
    out, inside = [], False
    for ln in open(path, errors="replace"):
        if ln.startswith("--- MIR "):
            inside = want in ln and "post-alloc" in ln
            continue
        if ln.startswith("--- "):
            inside = False
            continue
        m = re.match(r"\s+(\d+) (\w+)\s*(.*)$", ln)
        if inside and m:
            out.append((m.group(2), m.group(3)))
    return out

def shape(tok):
    tok = tok.strip().rstrip(",")
    if tok in ("", "-"):
        return "-"
    word = ""
    if tok.endswith(".1"):
        word, tok = "w1", tok[:-2]
    if tok in ("imm",) or re.fullmatch(r"-?(0x[0-9a-f]+|\d+)", tok):
        return "I" + word
    if tok.startswith("gp") or tok.startswith("xmm"):
        return "R" + word
    if tok.startswith("[rbp"):
        return "S" + word
    if tok.startswith("[rsp"):
        return "ST" + word
    if tok.startswith("v"):
        return "V" + word
    return "?" + word

def operands(rest):
    rest = re.sub(r"\b(imm|op2|size|par)=\S+", "", rest)
    toks = [t for t in rest.split() if t != ","]
    return tuple(shape(t) for t in toks[:3]) + ("-",) * (3 - len(toks[:3]))

def seq(path):
    return [(op, operands(rest)) for op, rest in block(path)]

sp, li = seq(sys.argv[1]), seq(sys.argv[2])
if not sp:
    print(f"ssa_mir_diff: {want}: not SSA-emitted in this program (empty dump)", file=sys.stderr)
    sys.exit(2)

# Skeleton: labels, branches, calls, outgoing stack stores.
def skel(s):
    out = []
    for op, sh in s:
        if op in ("label", "jmp", "jcc", "call"):
            out.append((op,))
        elif op == "store_stack":
            out.append((op, sh[0]))
    return out

if skel(sp) != skel(li):
    print(f"ssa_mir_diff: {want}: SKELETON DIFFERS")
    a, b = skel(sp), skel(li)
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            print(f"  first difference at {i}: spill {a[i]} vs linear {b[i]}")
            break
    sys.exit(1)

# Shape: align the op sequences with an LCS, then compare matched operands.
# The linear dump has extra boundary moves, so the LCS keeps the shared ones.
def lcs(a, b):
    n, m = len(a), len(b)
    dp = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            dp[i][j] = dp[i + 1][j + 1] + 1 if a[i] == b[j] else max(dp[i + 1][j], dp[i][j + 1])
    pairs, i, j = [], 0, 0
    while i < n and j < m:
        if a[i] == b[j]:
            pairs.append((i, j)); i += 1; j += 1
        elif dp[i + 1][j] >= dp[i][j + 1]:
            i += 1
        else:
            j += 1
    return pairs

ops_sp = [op for op, _ in sp]
ops_li = [op for op, _ in li]
mism = []
for i, j in lcs(ops_sp, ops_li):
    if sp[i][1] != li[j][1]:
        mism.append((i, j, sp[i], li[j]))

if mism:
    print(f"ssa_mir_diff: {want}: SHAPE MISMATCH in {len(mism)} aligned instruction(s)")
    for i, j, a, b in mism[:20]:
        print(f"  spill  #{i}: {a[0]} {a[1]}")
        print(f"  linear #{j}: {b[0]} {b[1]}")
    sys.exit(1)

print(f"ssa_mir_diff: {want}: identical ({len(sp)} MIR instructions, "
      f"{len(li)} linear after {len(li) - len(sp)} inserted moves)")
PY
