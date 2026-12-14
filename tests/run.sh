#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN="${ODIN:-odin}"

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
