#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN="${ODIN:-odin}"
ODIN_BIN="$ROOT/bin/odinc"
# Mark every process this run starts (unit-test compiler children, their
# daemons, the spike) so the exit sweep can kill exactly those and nothing
# else: e2e.sh overrides the marker for its own subtree, and a concurrent
# suite or another session on the same box keeps its own.
ODINC_SUITE_TOKEN="run-$$-${RANDOM}${RANDOM}"
export ODINC_SUITE_TOKEN
. "$ROOT/tests/sweep.sh"
# Keep the test suite from populating the user's incremental cache; the cache
# itself is exercised explicitly below with a temporary cache directory.
# ODINC_CACHE from the caller's shell would change which features those tests
# see, so start from the default (all).
export ODINC_NO_CACHE=1
unset ODINC_CACHE

# Bound every child: a hung compiler or test binary must fail the run, not
# wedge the machine. The CPU-time limit also kills a spinning process; the wall
# timeouts cover ones blocked forever on a futex.
UNIT_TIMEOUT="${UNIT_TIMEOUT:-1800}"
E2E_TIMEOUT="${E2E_TIMEOUT:-3600}"
ulimit -t "${CPU_LIMIT:-3600}" 2>/dev/null || true

"$ROOT/build.sh" "$@"

TMP="$(mktemp -d)"
# Sweep our own leftovers on exit: a timed-out case can leave its produced
# binary (or a stuck compiler) orphaned, spinning a core forever.
sweep_leftovers() {
	sweep_odinc TERM
	if [[ -n "${e2e_pid:-}" ]]; then
		kill -TERM -- "-$e2e_pid" 2>/dev/null || true
	fi
	rm -rf "$TMP"
}
trap sweep_leftovers EXIT
mkdir -p "$TMP/logs"

# Unit packages, the native spike, and e2e all only read the built compiler and
# their own temporary directories, so run them concurrently.
echo "== unit tests =="
packages=(src/backend/x64 src/backend/llvm src/object/elf src/linker src/lexer2 src/parser2 src/packages src/sema src/ir src/types src/driver)
unit_pids=()
unit_logs=()
for pkg in "${packages[@]}"; do
	log="$TMP/logs/unit_${pkg//\//_}.log"
	echo "-- $pkg" > "$log"
	( ODINC_BIN="$ROOT/bin/odinc" timeout --kill-after=10 "$UNIT_TIMEOUT" "$ODIN" test "$ROOT/$pkg" ) >>"$log" 2>&1 &
	unit_pids+=("$!")
	unit_logs+=("$log")
done

# setsid: the e2e run becomes a process group we can sweep as a whole.
setsid timeout --kill-after=10 "$E2E_TIMEOUT" "$ROOT/tests/e2e.sh" >"$TMP/logs/e2e.log" 2>&1 &
e2e_pid=$!

(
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
) >"$TMP/logs/spike.log" 2>&1 &
spike_pid=$!

unit_failed=0
for i in "${!unit_pids[@]}"; do
	rc=0
	wait "${unit_pids[$i]}" || rc=$?
	cat "${unit_logs[$i]}"
	if (( rc != 0 )); then
		unit_failed=1
	fi
done

echo "== native spike =="
spike_rc=0
wait "$spike_pid" || spike_rc=$?
cat "$TMP/logs/spike.log"
if (( spike_rc != 0 )); then
	echo "native spike: failed" >&2
fi

echo "== end-to-end compile and run =="
e2e_rc=0
wait "$e2e_pid" || e2e_rc=$?
# The run may have timed out mid-case; nothing from its group may survive.
kill -TERM -- "-$e2e_pid" 2>/dev/null || true
cat "$TMP/logs/e2e.log"

echo "== export data differential =="
if [[ -n "${ODIN_ROOT:-}" ]]; then
	"$ODIN" build "$ROOT/tools/export_diff" -out:"$TMP/export_diff" -o:minimal
	"$TMP/export_diff"
else
	echo "skipped (ODIN_ROOT not set)"
fi

if (( unit_failed != 0 || spike_rc != 0 || e2e_rc != 0 )); then
	exit 1
fi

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
if [[ -n "${ODIN_ROOT:-}" ]]; then
	echo "== package interface store =="
	IFACE_CACHE="$CACHE_TMP/iface-cache"
	mkdir -p "$IFACE_CACHE"
	cat > "$CACHE_TMP/imp.odin" <<'EOF2'
package main
import "core:encoding/hex"
main :: proc() -> int {
	b, _ := hex.decode_sequence("41")
	return int(b)
}
EOF2
	for run in 1 2; do
		iface_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IFACE_CACHE" "$ROOT/bin/odinc" check "$CACHE_TMP/imp.odin" -show-timings 2>&1)"
	done
	# The store is on by default for check (ODINC_CACHE unset): the
	# second check must be served from it.
	if ! grep -Eq 'interface load [0-9.]+ ms \(([1-9][0-9]*) hit\)' <<<"$iface_out"; then
		echo "interface cache test: second check had no interface hit" >&2
		echo "$iface_out" >&2
		exit 1
	fi
	if ! find "$IFACE_CACHE/iface" -name '*.bin' 2>/dev/null | grep -q .; then
		echo "interface cache test: store is empty" >&2
		exit 1
	fi
	# ODINC_CACHE=all,-iface opts out: nothing is written to the store.
	IFACE_OFF="$CACHE_TMP/iface-off"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IFACE_OFF" ODINC_CACHE=all,-iface "$ROOT/bin/odinc" check "$CACHE_TMP/imp.odin"
	if find "$IFACE_OFF/iface" -name '*.bin' 2>/dev/null | grep -q .; then
		echo "interface cache test: ODINC_CACHE=all,-iface wrote the store" >&2
		exit 1
	fi
	# A local package with generic procedures and a generic struct: the stored
	# specializations must let the second check serve the package from its
	# interface, resolve the calls from them and not fall back to parsing.
	mkdir -p "$CACHE_TMP/genpkg"
	cat > "$CACHE_TMP/genpkg/gen.odin" <<'EOF3'
package genpkg

Pair :: struct {
	a, b: int,
}

Box :: struct($T: typeid) {
	v: T,
}

add :: proc(a, b: $T) -> T {
	return a + b
}

scale :: proc(v: $T, by: int) -> T {
	return v * T(by)
}
EOF3
	cat > "$CACHE_TMP/gen_main.odin" <<'EOF4'
package main

import "genpkg"

main :: proc() -> int {
	b: genpkg.Box(int) = {7}
	return genpkg.add(1, 2) + genpkg.scale(3, 4) + b.v
}
EOF4
	for run in 1 2; do
		gen_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IFACE_CACHE" "$ROOT/bin/odinc" check "$CACHE_TMP/gen_main.odin" -show-timings 2>&1)"
		if [[ "$run" == 2 ]]; then
			attempts="$(grep -c 'packages discover' <<<"$gen_out" || true)"
			if [[ "$attempts" != 1 ]]; then
				echo "generic interface test: expected one attempt, got $attempts (retry)" >&2
				echo "$gen_out" >&2
				exit 1
			fi
		fi
	done
	if ! find "$IFACE_CACHE/iface/m" -name '*.man' 2>/dev/null | grep -q .; then
		echo "generic interface test: no manifest for the generic package" >&2
		exit 1
	fi
	echo "interface cache: ok"

	echo "== package emission cache =="
	EMIT_SEED="$CACHE_TMP/emit-seed"
	cat > "$CACHE_TMP/emit_main.odin" <<'EOF5'
package main

import "core:encoding/hex"

main :: proc() -> int {
	b, _ := hex.decode_sequence("41")
	return int(b)
}
EOF5
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EMIT_SEED" \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_main.odin" -o "$CACHE_TMP/emit_seed_bin"
	if ! find "$EMIT_SEED/pkgobj" -name '*.bin' 2>/dev/null | grep -q .; then
		echo "package emission cache: store is empty" >&2
		exit 1
	fi
	# An edit keeps the package keys: build the edited program normally
	# (fresh dir) and with the store seeded into a fresh dir. The second
	# build must replay package procedures and produce the same bytes.
	sed -i 's/return int(b)/return int(b) + 1/' "$CACHE_TMP/emit_main.odin"
	mkdir -p "$CACHE_TMP/emit-on" "$CACHE_TMP/emit-off"
	cp -r "$EMIT_SEED/pkgobj" "$CACHE_TMP/emit-on/"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/emit-off" \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_main.odin" -o "$CACHE_TMP/emit_off"
	replay_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/emit-on" ODINC_DEBUG_PKG_EMIT=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_main.odin" -o "$CACHE_TMP/emit_on" 2>&1)"
	if ! grep -qE '[1-9][0-9]* proc\(s\) replayed' <<<"$replay_out"; then
		echo "package emission cache: nothing replayed: $replay_out" >&2
		exit 1
	fi
	if ! cmp -s "$CACHE_TMP/emit_off" "$CACHE_TMP/emit_on"; then
		echo "package emission cache: replayed output differs from a normal build" >&2
		exit 1
	fi
	# A corrupt entry must be rejected, fall back to the emitter and still match.
	mkdir -p "$CACHE_TMP/emit-bad"
	cp -r "$EMIT_SEED/pkgobj" "$CACHE_TMP/emit-bad/"
	for f in "$CACHE_TMP/emit-bad/pkgobj"/*.bin; do
		printf 'corrupt' > "$f"
		break
	done
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/emit-bad" \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_main.odin" -o "$CACHE_TMP/emit_corrupt"
	if ! cmp -s "$CACHE_TMP/emit_off" "$CACHE_TMP/emit_corrupt"; then
		echo "package emission cache: corrupt entry changed the output" >&2
		exit 1
	fi
	# Cross-program reuse: the same package at the same flattened index in a
	# different program (different procedures, globals and types) must replay
	# from the same store and still match a normal build byte for byte.
	cat > "$CACHE_TMP/emit_other.odin" <<'EOF7'
package main

import "core:encoding/hex"

OTHER: int = 5

other_helper :: proc(v: int) -> int {
	return v + OTHER
}

main :: proc() -> int {
	data := []u8{9, 8, 7}
	s := hex.encode(data)
	d, _ := hex.decode(s)
	return len(d) + other_helper(len(s))
}
EOF7
	mkdir -p "$CACHE_TMP/emit-cross-on" "$CACHE_TMP/emit-cross-off"
	cp -r "$EMIT_SEED/pkgobj" "$CACHE_TMP/emit-cross-on/"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/emit-cross-off" \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_other.odin" -o "$CACHE_TMP/emit_other_off"
	cross_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/emit-cross-on" ODINC_DEBUG_PKG_EMIT=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/emit_other.odin" -o "$CACHE_TMP/emit_other_on" 2>&1)"
	if ! grep -qE '[1-9][0-9]* proc\(s\) replayed' <<<"$cross_out"; then
		echo "package emission cache: no cross-program replay: $cross_out" >&2
		exit 1
	fi
	if ! cmp -s "$CACHE_TMP/emit_other_off" "$CACHE_TMP/emit_other_on"; then
		echo "package emission cache: cross-program replay differs from a normal build" >&2
		exit 1
	fi
	# Index-free keying: a record names every package by resolved path, so a
	# store written by a program that placed a package at one flattened index
	# must replay into a program that places it at another. The entry key used
	# to fold the discovery-order index in, so a copied store could miss.
	mkdir -p "$CACHE_TMP/shiftpkg"
	cat > "$CACHE_TMP/shiftpkg/shift.odin" <<'EOF12'
package shiftpkg

one :: proc() -> int { return 1 }
EOF12
	cat > "$CACHE_TMP/shift_main.odin" <<'EOF13'
package main

import "shiftpkg"
import "core:encoding/hex"

main :: proc() -> int {
	_ = shiftpkg.one()
	b, _ := hex.decode_sequence("41")
	return int(b)
}
EOF13
	cat > "$CACHE_TMP/shift_other.odin" <<'EOF14'
package main

import "core:encoding/hex"

main :: proc() -> int {
	b, _ := hex.decode_sequence("41")
	return int(b)
}
EOF14
	SHIFT_SEED="$CACHE_TMP/shift-seed"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SHIFT_SEED" ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/shift_main.odin" -o "$CACHE_TMP/shift_seed_bin"
	# shift_other drops the extra import: hex moves from index 2 to index 1.
	mkdir -p "$CACHE_TMP/shift-on" "$CACHE_TMP/shift-off"
	cp -r "$SHIFT_SEED/pkgobj" "$CACHE_TMP/shift-on/"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/shift-off" ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/shift_other.odin" -o "$CACHE_TMP/shift_off"
	shift_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/shift-on" ODINC_DEBUG_PKG_EMIT=1 ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/shift_other.odin" -o "$CACHE_TMP/shift_on" 2>&1)"
	if ! grep -qE '[1-9][0-9]* proc\(s\) replayed' <<<"$shift_out"; then
		echo "package emission cache: no replay after a package index shift: $shift_out" >&2
		exit 1
	fi
	if ! cmp -s "$CACHE_TMP/shift_off" "$CACHE_TMP/shift_on"; then
		echo "package emission cache: index-shift replay differs from a normal build" >&2
		exit 1
	fi
	# Generic specializations are stored and replayed by their portable
	# instantiation key (the serial suffix in their name is not portable).
	mkdir -p "$CACHE_TMP/genpkg"
	cat > "$CACHE_TMP/genpkg/gen.odin" <<'EOF8'
package genpkg

id :: proc(x: $T) -> T {
	return x
}
EOF8
	cat > "$CACHE_TMP/spec_main.odin" <<'EOF9'
package main

import "genpkg"
import "core:fmt"

main :: proc() -> int {
	fmt.println(genpkg.id(3))
	return genpkg.id(3)
}
EOF9
	SPEC_SEED="$CACHE_TMP/spec-seed"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SPEC_SEED" ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/spec_main.odin" -o "$CACHE_TMP/spec_seed_bin"
	# Edit the main body: the image cache misses and the package keys stay.
	sed -i 's/return genpkg.id(3)$/return genpkg.id(3) + 1/' "$CACHE_TMP/spec_main.odin"
	mkdir -p "$CACHE_TMP/spec-on" "$CACHE_TMP/spec-off"
	cp -r "$SPEC_SEED/pkgobj" "$CACHE_TMP/spec-on/"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/spec-off" ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/spec_main.odin" -o "$CACHE_TMP/spec_off"
	spec_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/spec-on" ODINC_DEBUG_PKG_EMIT=1 ODINC_CACHE=all,-emit_replay ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/spec_main.odin" -o "$CACHE_TMP/spec_on" 2>&1)"
	# Specialization replay is best effort: the closure proof refuses a
	# record whose machine code has a call it cannot re-base, so a
	# specialization may be re-emitted. What must hold is that the store was
	# used and the program is right (checked below).
	if ! grep -qE '[1-9][0-9]* proc\(s\) replayed' <<<"$spec_out"; then
		echo "package emission cache: nothing replayed: $spec_out" >&2
		exit 1
	fi
	# Replaying a specialization must not emit text outside a captured
	# procedure (the coverage check in emit_module_full): such text is
	# invisible to the replay cache and shifts every later procedure.
	if grep -qF 'emitted outside any procedure' <<<"$spec_out"; then
		echo "package emission cache: specialization replay emitted text outside a procedure: $spec_out" >&2
		exit 1
	fi
	# The replayed program may order the same procedures differently, so
	# compare behavior rather than bytes.
	spec_off_rc=0
	"$CACHE_TMP/spec_off" >/dev/null 2>&1 || spec_off_rc=$?
	spec_on_rc=0
	"$CACHE_TMP/spec_on" >/dev/null 2>&1 || spec_on_rc=$?
	if [[ "$spec_off_rc" != "$spec_on_rc" ]]; then
		echo "package emission cache: specialization replay behaves differently ($spec_on_rc vs $spec_off_rc)" >&2
		exit 1
	fi
	# A procedure that emitted shared helper code inside its own range (map
	# operations) must not be stored: the helper is patched immediately and is
	# not visible as a fixup, so replaying the procedure would drop it and
	# silently miscompile the map access.
	#
	# This is a test of the package emission store, not of interface pruning:
	# pruning reorders the materialized procedures (its own section compares
	# behavior and the procedure set, not bytes), which would make the byte
	# comparison below meaningless. Disable it - and the persistent emission
	# replay, which otherwise serves the build before the package store is
	# consulted - so the store is the mechanism under test.
	mkdir -p "$CACHE_TMP/mappkg"
	cat > "$CACHE_TMP/mappkg/map.odin" <<'EOF10'
package mappkg

lookup :: proc(k: int) -> int {
	m := map[int]int{1 = 2, 3 = 4}
	return m[k]
}
EOF10
	cat > "$CACHE_TMP/map_main.odin" <<'EOF11'
package main

import "mappkg"
import "core:fmt"

main :: proc() -> int {
	fmt.println(mappkg.lookup(3))
	return mappkg.lookup(3)
}
EOF11
	MAP_SEED="$CACHE_TMP/map-seed"
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$MAP_SEED" ODINC_CACHE=all,-build_iface,-emit_replay ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/map_main.odin" -o "$CACHE_TMP/map_seed_bin"
	sed -i 's/return mappkg.lookup(3)$/return mappkg.lookup(3) + 1/' "$CACHE_TMP/map_main.odin"
	map_out="$(env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$MAP_SEED" ODINC_CACHE=all,-build_iface,-emit_replay ODINC_DEBUG_PKG_EMIT=1 ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/map_main.odin" -o "$CACHE_TMP/map_bin" 2>&1)"
	if grep -qE 'replayed "__pkg[0-9]+\$lookup"' <<<"$map_out"; then
		echo "package emission cache: replayed a procedure with in-range helper code: $map_out" >&2
		exit 1
	fi
	# Replay must never emit text outside a captured procedure. A record that
	# names a shared helper used to make the backend materialize it before the
	# emit loop, leaving its text between the entry stub and the first
	# procedure (and shifting every later one).
	if grep -qF 'emitted outside any procedure' <<<"$map_out"; then
		echo "package emission cache: replay emitted text outside a procedure: $map_out" >&2
		exit 1
	fi
	map_status=0
	"$CACHE_TMP/map_bin" >/dev/null 2>&1 || map_status=$?
	if [[ $map_status -ne 5 ]]; then
		echo "package emission cache: map-using procedure miscompiled after replay" >&2
		exit 1
	fi
	# The replayed binary must also be byte-identical to a normal build.
	env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CACHE_TMP/map-off" ODINC_CACHE=all,-build_iface,-emit_replay ODINC_NO_INCREMENTAL=1 \
		"$ROOT/bin/odinc" build "$CACHE_TMP/map_main.odin" -o "$CACHE_TMP/map_off"
	if ! cmp -s "$CACHE_TMP/map_off" "$CACHE_TMP/map_bin"; then
		echo "package emission cache: map-using replay differs from a normal build" >&2
		exit 1
	fi
	echo "package emission cache: ok"
fi

rm -rf "$CACHE_TMP"
echo "cache: ok"
