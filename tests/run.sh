#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN="${ODIN:-odin}"
# Keep the test suite from populating the user's incremental cache; the cache
# itself is exercised explicitly below with a temporary cache directory.
export ODINC_NO_CACHE=1

"$ROOT/build.sh" "$@"

echo "== unit tests =="
for pkg in src/backend/x64 src/object/elf src/linker src/lexer src/parser src/sema; do
	echo "-- $pkg"
	"$ODIN" test "$ROOT/$pkg"
done

echo "== native spike =="
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

"$ROOT/bin/odinc" _spike -o "$TMP/spike"
if OUT="$("$TMP/spike")"; then STATUS=0; else STATUS=$?; fi
if [[ "$OUT" != "ok" ]]; then
	echo "expected spike stdout 'ok', got '$OUT'" >&2
	exit 1
fi
if [[ "$STATUS" -ne 0 ]]; then
	echo "expected spike exit status 0, got $STATUS" >&2
	exit 1
fi
echo "native spike: ok"

echo "== end-to-end compile and run =="
"$ROOT/tests/e2e.sh"

echo "== incremental cache =="
CACHE_TMP="$(mktemp -d)"
cat > "$CACHE_TMP/prog.odin" <<'EOF'
package main
main :: proc() -> int { return 7 }
EOF
env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/cache" "$ROOT/bin/odinc" build "$CACHE_TMP/prog.odin" -o "$CACHE_TMP/prog"
if OUT="$("$CACHE_TMP/prog")"; then STATUS=0; else STATUS=$?; fi
if [[ "$STATUS" -ne 7 ]]; then
	echo "cache test: expected exit 7, got $STATUS" >&2
	exit 1
fi
cp "$CACHE_TMP/prog" "$CACHE_TMP/prog.first"
env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/cache" "$ROOT/bin/odinc" build "$CACHE_TMP/prog.odin" -o "$CACHE_TMP/prog"
cmp -s "$CACHE_TMP/prog" "$CACHE_TMP/prog.first"
cat > "$CACHE_TMP/prog.odin" <<'EOF'
package main
main :: proc() -> int { return 9 }
EOF
env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/cache" "$ROOT/bin/odinc" build "$CACHE_TMP/prog.odin" -o "$CACHE_TMP/prog"
if OUT="$("$CACHE_TMP/prog")"; then STATUS=0; else STATUS=$?; fi
if [[ "$STATUS" -ne 9 ]]; then
	echo "cache test: stale cache after edit, got exit $STATUS" >&2
	exit 1
fi
rm -rf "$CACHE_TMP"
echo "cache: ok"
