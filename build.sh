#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ODIN="${ODIN:-odin}"

# Default to the minimal build the perf gate measures. `./build.sh speed` (or
# `minimal`) picks an optimization level, and an explicit `-o:` flag passed
# through wins over the default.
OPT=(-o:minimal)
ARGS=()
for arg in "$@"; do
	case "$arg" in
		speed) OPT=(-o:speed) ;;
		minimal) OPT=(-o:minimal) ;;
		-o:*) OPT=(); ARGS+=("$arg") ;;
		*) ARGS+=("$arg") ;;
	esac
done

mkdir -p "$ROOT/bin"
"$ODIN" build "$ROOT/cmd/odinc" -out:"$ROOT/bin/odinc" "${OPT[@]}" "${ARGS[@]+"${ARGS[@]}"}"
