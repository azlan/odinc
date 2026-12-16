#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ODIN="${ODIN:-odin}"

mkdir -p "$ROOT/bin"
"$ODIN" build "$ROOT/cmd/odinc" -out:"$ROOT/bin/odinc" -o:minimal "$@"
