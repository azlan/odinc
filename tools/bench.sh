#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODINC="${ODINC:-$ROOT/bin/odinc}"
# Benchmarks measure cold non-cached compilation by default.
export ODINC_NO_CACHE="${ODINC_NO_CACHE:-1}"
REPS="${REPS:-20}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [[ ! -x "$ODINC" ]]; then
	echo "bench: compiler binary not found at $ODINC; run ./build.sh" >&2
	exit 1
fi

cat > "$TMP/hello.odin" <<'EOF'
package main
main :: proc() -> int { return 0 }
EOF

total_ns=0
min_ns=""
for _ in $(seq 1 "$REPS"); do
	start=$(date +%s%N)
	"$ODINC" build "$TMP/hello.odin" -o "$TMP/hello" >/dev/null 2>&1
	end=$(date +%s%N)
	elapsed=$((end - start))
	total_ns=$((total_ns + elapsed))
	if [[ -z "$min_ns" || "$elapsed" -lt "$min_ns" ]]; then
		min_ns=$elapsed
	fi
done

avg_ns=$((total_ns / REPS))
printf 'odinc hello compile+link: %d reps, avg %.3f ms, min %.3f ms\n' \
	"$REPS" "$(awk "BEGIN { printf \"%.3f\", $avg_ns / 1000000 }")" \
	"$(awk "BEGIN { printf \"%.3f\", $min_ns / 1000000 }")"
