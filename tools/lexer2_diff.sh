#!/usr/bin/env bash
# Differential token-stream comparison: lexer2 (official tokenizer port) vs
# the production lexer + adapt_tokens.
#
# Usage: tools/lexer2_diff.sh [--no-official] [--odin-root PATH]
#
# Compares every .odin file in this repo's src/ and tests/src, plus (unless
# --no-official) the whole official Odin core/ and tests/ corpus. Exit status is
# the tool's: non-zero only on unexpected mismatches (known old-lexer
# divergences are counted but do not fail).
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
ODIN=${ODIN:-odin}
ODIN_ROOT_DIR=${ODIN_ROOT:-}
USE_OFFICIAL=1

while [ $# -gt 0 ]; do
	case "$1" in
	--no-official) USE_OFFICIAL=0 ;;
	--odin-root) ODIN_ROOT_DIR="$2"; shift ;;
	-h | --help)
		awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
		exit 0
		;;
	*) echo "lexer2_diff: unknown option '$1'" >&2; exit 2 ;;
	esac
	shift
done

TMP=$(mktemp -d "${TMPDIR:-/tmp}/lexer2_diff.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

"$ODIN" build "$ROOT/tools/lexer2_diff" -out:"$TMP/lexer2_diff" -o:minimal

run() {
	find "$@" -name '*.odin' -type f 2>/dev/null | sort | xargs -r "$TMP/lexer2_diff"
}

echo "== repo corpus =="
run "$ROOT/src" "$ROOT/tests/src"

if [ "$USE_OFFICIAL" = 1 ] && [ -n "$ODIN_ROOT_DIR" ]; then
	echo "== official corpus ($ODIN_ROOT_DIR) =="
	run "$ODIN_ROOT_DIR/core" "$ODIN_ROOT_DIR/tests"
fi
