#!/usr/bin/env bash
# Differential harness for interface-pruned builds.
#
# Builds one single-file Odin program twice from the same cache:
#   pruned   interface pruning enabled (the default cache features)
#   full     interfaces disabled (ODINC_CACHE=all,-iface,-session_persist,
#            -emit_replay), so the program is checked from source
# and reports where the two checked programs diverge:
#   - the produced binaries (byte identity),
#   - the canonical checked-program dump (types by key, procedures, globals),
#   - the .data global layout (offset, size, reachable, name),
#   - the type-info closure (type id and canonical key per needed type).
#
# Pruning only kicks in on a populated cache, so the first build of $SRC
# fills $CACHE and the second path (a copy of the source) is the pruned one.
# A build whose interface is incomplete retries from source; the harness
# detects the retry, and the dump then describes the retried (full) program.
#
# Usage: tools/pruned_diff.sh <file.odin> [work-dir] [--keep] [--force]
#   The work dir defaults to a fresh directory under /tmp/opencode (or $TMPDIR).
#   --keep leaves it in place; otherwise it is removed on exit.
#   --force lets the pruned attempt complete even when the incomplete-interface
#   marker would retry it (ODINC_DEBUG_PRUNE_NO_RETRY=1), so the raw pruned
#   program can be diffed. Without it the harness reports the retry and the
#   comparison is against the retried (full) program.
#
# Environment: ODIN_ROOT (required for stdlib imports), ODINC_BIN (default
# bin/odinc in the repo root), ODIN (not used - only odinc is exercised).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODINC_BIN="${ODINC_BIN:-$ROOT/bin/odinc}"
KEEP=0
FORCE=0
ARGS=()
for a in "$@"; do
	case "$a" in
		--keep) KEEP=1 ;;
		--force) FORCE=1 ;;
		*) ARGS+=("$a") ;;
	esac
done
SRC="${ARGS[0]:?usage: pruned_diff.sh <file.odin> [work-dir]}"
WORK="${ARGS[1]:-}"
if [[ -z "$WORK" ]]; then
	BASE="${TMPDIR:-/tmp/opencode}"
	mkdir -p "$BASE"
	WORK="$(mktemp -d "$BASE/pruned_diff.XXXXXX")"
else
	mkdir -p "$WORK"
	WORK="$(cd "$WORK" && pwd)"
fi
if [[ $KEEP -eq 0 ]]; then
	trap 'rm -rf "$WORK"' EXIT
fi
CACHE="$WORK/cache"
A="$WORK/a"
B="$WORK/b"
rm -rf "$CACHE" "$A" "$B"
mkdir -p "$A" "$B" "$CACHE"
cp "$SRC" "$A/main.odin"
cp "$SRC" "$B/main.odin"

ODIN_ROOT="${ODIN_ROOT:-$HOME/code/Odin}"
export ODIN_ROOT
export ODINC_CACHE_DIR="$CACHE"
export ODINC_NO_INCREMENTAL=1

if [[ ! -x "$ODINC_BIN" ]]; then
	echo "pruned_diff: no odinc binary at $ODINC_BIN (build with ./build.sh)" >&2
	exit 2
fi

echo "pruned_diff: $SRC"
echo "  work $WORK"

# 1. Populate the cache (interfaces, manifests, package emission store).
if ! "$ODINC_BIN" build "$A/main.odin" -o "$A/prog" >"$WORK/a.log" 2>&1; then
	echo "  first build failed:" >&2
	tail -20 "$WORK/a.log" >&2
	exit 1
fi

# 2. Pruned build of the same source under a fresh main path.
FORCE_ENV=()
if [[ $FORCE -eq 1 ]]; then
	FORCE_ENV=(ODINC_DEBUG_PRUNE_NO_RETRY=1)
fi
set +e
env "${FORCE_ENV[@]+"${FORCE_ENV[@]}"}" \
ODINC_DEBUG_DUMP_PROGRAM="$WORK/pruned.dump" \
ODINC_DEBUG_EMIT_DUMP="$WORK/p" \
ODINC_DEBUG_EMIT_REPLAY=1 \
	"$ODINC_BIN" build "$B/main.odin" -o "$WORK/prog_pruned" >"$WORK/b.log" 2>&1
B_OK=$?
set -e
if [[ $B_OK -ne 0 ]]; then
	echo "  pruned build failed:" >&2
	tail -20 "$WORK/b.log" >&2
	exit 1
fi
RETRIED=no
if grep -q "retrying" "$WORK/b.log"; then
	RETRIED=yes
fi

# 3. Full build of the same source (no interfaces, no replay). Its own cache
# directory: the identical source under $A may already have a cached image,
# which would skip the emission the dumps come from.
ODINC_CACHE_DIR="$WORK/cache_full" \
ODINC_CACHE=all,-iface,-session_persist,-emit_replay \
ODINC_DEBUG_DUMP_PROGRAM="$WORK/full.dump" \
ODINC_DEBUG_EMIT_DUMP="$WORK/f" \
	"$ODINC_BIN" build "$B/main.odin" -o "$WORK/prog_full" >"$WORK/f.log" 2>&1 || {
	echo "  full build failed:" >&2
	tail -20 "$WORK/f.log" >&2
	exit 1
}

if [[ $FORCE -eq 1 ]]; then
	echo "  pruned build retried: no (forced past the incomplete marker)"
else
	echo "  pruned build retried: $RETRIED"
fi
if cmp -s "$WORK/prog_pruned" "$WORK/prog_full"; then
	echo "  binary: IDENTICAL"
else
	echo "  binary: DIFFERS ($(stat -c%s "$WORK/prog_pruned") vs $(stat -c%s "$WORK/prog_full") bytes)"
fi

# 4. Canonical checked-program delta.
if [[ -f "$WORK/pruned.dump" && -f "$WORK/full.dump" ]]; then
	diff <(sort "$WORK/full.dump") <(sort "$WORK/pruned.dump") >"$WORK/prog.diff" || true
	summary="$(grep '^[<>]' "$WORK/prog.diff" | awk '{print ($1 == "<" ? "-" : "+") $2}' | sort | uniq -c | awk '{printf "%s%s %s", sep, $2, $1; sep = ", "}')"
	echo "  program dump delta (full -> pruned): ${summary:-none}"
else
	echo "  program dump: missing (build path did not write one)"
fi

# 5. Global layout delta, compared by name.
if [[ -f "$WORK/p.globals" && -f "$WORK/f.globals" ]]; then
	join -t $'\t' -1 4 -2 4 \
		<(sort -t $'\t' -k4 "$WORK/f.globals") \
		<(sort -t $'\t' -k4 "$WORK/p.globals") >"$WORK/globals.join" || true
	LAYOUT_DIFF="$(awk -F'\t' '$2 != $5 || $3 != $6 || $4 != $7' "$WORK/globals.join" | wc -l)"
	echo "  global layout: $LAYOUT_DIFF of $(wc -l <"$WORK/globals.join") globals differ in offset/size/reach"
else
	echo "  global layout: not dumped"
fi

# 6. Type-info closure delta: the ids embedded in Type_Info blobs are
# process-local, so a presence delta anywhere in the type table can shift
# them even when the needed set (by canonical key) is identical.
if [[ -f "$WORK/p.ti" && -f "$WORK/f.ti" ]]; then
	join -t $'\t' -1 2 -2 2 \
		<(sort -t $'\t' -k2 "$WORK/f.ti") \
		<(sort -t $'\t' -k2 "$WORK/p.ti") >"$WORK/ti.join" || true
	TI_COMMON="$(wc -l <"$WORK/ti.join")"
	TI_ID_DIFF="$(awk -F'\t' '$2 != $3' "$WORK/ti.join" | wc -l)"
	TI_MAX_SHIFT="$(awk -F'\t' '{d=$2-$3; if (d<0) d=-d; if (d>m) m=d} END{print m+0}' "$WORK/ti.join")"
	echo "  type-info: $TI_COMMON common needed keys, $TI_ID_DIFF with a different id (max shift $TI_MAX_SHIFT)"
else
	echo "  type-info: not dumped"
fi
