#!/usr/bin/env bash
# Deterministic reproducer for the interface-pruned build crash in the
# package emission store (docs/emit_replay.md S8.3).
#
# usage: ODIN_ROOT=<odin tree> tools/repro_iface_store_crash.sh <source.odin> [cache-dir]
#
# The store state that triggers the crash is produced by exactly one seeding
# sequence: a `check` (writes the package interfaces and their manifests), one
# plain `build` (writes the package emission records), and then one pruned
# build. A second plain build grows the store and hides the crash, so the
# cache is frozen (copied) right after seeding, before the pruned build.
#
# The run is deterministic: a fixed environment (env -i) and ASLR disabled
# (setarch -R) make the compiler's map iteration order - and therefore the
# produced binaries - reproducible.
#
# Exit status: 0 when the frozen fixture no longer crashes (the regression
# passes), 1 when it crashes (the bug is present), 2 on setup errors.
# A crashing fixture is kept at <cache-dir>.fixture for debugging together
# with the compiler hash that produced it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN_BIN="${ODIN_BIN:-$ROOT/bin/odinc}"
SRC="${1:-}"
CACHE="${2:-/var/tmp/odinc-iface-crash}"

if [[ -z "$SRC" || ! -f "$SRC" ]]; then
	echo "usage: $0 <source.odin> [cache-dir]" >&2
	exit 2
fi
if [[ -z "${ODIN_ROOT:-}" ]]; then
	echo "repro: ODIN_ROOT must point at an Odin source tree" >&2
	exit 2
fi
if [[ ! -x "$ODIN_BIN" ]]; then
	echo "repro: no compiler at $ODIN_BIN (build first)" >&2
	exit 2
fi

# One fixed environment for every step; ASLR off for determinism.
run () {
	env -i HOME="$HOME" PATH="$PATH" ODIN_ROOT="$ODIN_ROOT" ODINC_NO_INCREMENTAL=1 \
		ODINC_CACHE_DIR="$CACHE" setarch -R "$@"
}

rm -rf "$CACHE" "$CACHE.fixture"
mkdir -p "$CACHE"

echo "repro: seeding interfaces (check)"
run "$ODIN_BIN" check "$SRC" >/dev/null 2>&1 || true
echo "repro: seeding emission store (plain build)"
run "$ODIN_BIN" build "$SRC" -o "$CACHE.seed" >/dev/null 2>&1 || {
	echo "repro: seeding build failed" >&2
	exit 2
}

# Freeze before the pruned build can touch the store.
cp -r "$CACHE" "$CACHE.fixture"
sha256sum "$ODIN_BIN" | awk '{print "repro: compiler " $1}'

echo "repro: pruned build"
rm -f "$CACHE"/*.bin "$CACHE"/*.man
run env ODINC_BUILD_IFACE=1 ODINC_PKG_EMIT_CACHE=1 "$ODIN_BIN" build "$SRC" -o "$CACHE.pruned" >/dev/null 2>&1

if [[ ! -x "$CACHE.pruned" ]]; then
	echo "repro: pruned build failed (not a crash repro)" >&2
	exit 2
fi
"$CACHE.pruned" >/dev/null 2>&1
rc=$?
echo "repro: pruned binary exit status $rc"
if [[ $rc -ne 0 ]]; then
	echo "repro: CRASH present; fixture kept at $CACHE.fixture" >&2
	exit 1
fi
echo "repro: no crash"
exit 0
