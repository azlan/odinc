#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODIN_BIN="$ROOT/bin/odinc"
# Every process this suite starts inherits this marker (daemons are forks of a
# client, so they carry it too). The sweeps below signal only processes with
# this run's marker: `run.sh` runs the unit packages next to this suite, and
# other suites may run in parallel on the same box, all through the same
# compiler path - none of them may be killed by us.
ODINC_SUITE_TOKEN="e2e-$$-${RANDOM}${RANDOM}"
export ODINC_SUITE_TOKEN
. "$ROOT/tests/sweep.sh"
# Every compiler invocation and every produced binary is time-bounded: a
# compiler bug must fail one case, never hang the suite (or spin a core)
# forever. Override with E2E_CMD_TIMEOUT / E2E_RUN_TIMEOUT.
E2E_CMD_TIMEOUT="${E2E_CMD_TIMEOUT:-300}"
E2E_RUN_TIMEOUT="${E2E_RUN_TIMEOUT:-60}"
odinc_bin() { timeout --kill-after=5 "$E2E_CMD_TIMEOUT" "$ODIN_BIN" "$@"; }
run_bin() { timeout --kill-after=5 "$E2E_RUN_TIMEOUT" "$@"; }
TMP="$(mktemp -d)"
# Cache-on cases spawn incremental daemons that outlive their clients (five
# minutes of idle poll); kill this checkout's at exit so a following run starts
# from a clean slate instead of inheriting gigabytes of idle daemons.
trap 'sweep_odinc TERM; rm -rf "$TMP"' EXIT
# Regular e2e cases do not need persistent cache; incremental tests below
# opt in explicitly with a temporary cache directory.
export ODINC_NO_CACHE="${ODINC_NO_CACHE:-1}"

pass=0
fail=0
skipped=0

# Known failures are quarantined by name, never silently skipped: a
# quarantined case still runs, its FAIL is still printed, and the summary lists
# it - it just does not fail the run. Names come from
# tests/e2e_quarantine.txt (one per line, '#' comments) and/or
# E2E_QUARANTINE (whitespace or comma separated). Remove an entry once its case
# is fixed: a passing quarantine entry is reported as stale.
E2E_QUARANTINE_NAMES=()
if [[ -f "$ROOT/tests/e2e_quarantine.txt" ]]; then
	while IFS= read -r q_line || [[ -n "$q_line" ]]; do
		q_line="${q_line%%#*}"
		for q_name in $q_line; do
			E2E_QUARANTINE_NAMES+=("$q_name")
		done
	done < "$ROOT/tests/e2e_quarantine.txt"
fi
if [[ -n "${E2E_QUARANTINE:-}" ]]; then
	for q_name in ${E2E_QUARANTINE//,/ }; do
		E2E_QUARANTINE_NAMES+=("$q_name")
	done
fi
quarantine_hits=()
fail_labels=()

is_quarantined() {
	local name="$1" q
	if (( ${#E2E_QUARANTINE_NAMES[@]} == 0 )); then return 1; fi
	for q in "${E2E_QUARANTINE_NAMES[@]}"; do
		if [[ "$q" == "$name" ]]; then return 0; fi
	done
	return 1
}

# Every FAIL message goes through fail_echo (or, for concurrent cases, through
# flush_e2e_jobs): the case name is the first token after FAIL, so the summary
# can tell a quarantined known failure from a real one.
record_fail_line() {
	local line="$1" label
	label="${line#FAIL }"
	label="${label%% *}"
	label="${label%:}"
	fail_labels+=("$label")
	if is_quarantined "$label"; then
		quarantine_hits+=("$label")
	fi
}

fail_echo() {
	record_fail_line "$1"
	echo "$@"
}

# A skipped case is not a pass: it counts separately so the summary cannot
# hide a suite that silently stopped exercising something.
skip_case() {
	echo "ok   $1 (skipped: $2)"
	skipped=$((skipped + 1))
}

# Run independent inline e2e cases concurrently. Each case runs in its own
# $TMP/case-NNNNN subtree (helpers write $TMP/$name paths inside it), so no two
# concurrent cases can share a source, binary or error path; ordered results are
# printed and counted by flush_e2e_jobs.
DEFAULT_JOBS="$(nproc 2>/dev/null || echo 4)"
if (( DEFAULT_JOBS > 8 )); then DEFAULT_JOBS=8; fi
E2E_JOBS="${E2E_JOBS:-$DEFAULT_JOBS}"
if (( E2E_JOBS < 1 )); then E2E_JOBS=1; fi
E2E_PENDING=0
E2E_SEQ=0
E2E_LOG_FILES=()
mkdir -p "$TMP/.e2e_logs"

# --- cache-on daemon reaping -------------------------------------------------
# A cache-on run leaves one incremental daemon behind for every successful
# build; each holds a full checker session (tens of MB, hundreds for stdlib
# programs) and idles for five minutes. A full run accumulates hundreds of
# them, and the memory pressure OOM-kills compiles or fails timing cases.
# Keep the live set within a count and RSS budget by terminating the oldest
# idle daemons. A daemon serves one main path, so one killed between two
# builds of the same case only costs that build a fallback to the full path,
# never correctness: the concurrent cases assert outputs (the daemon-aware
# ones tolerate a fallback), and the synchronous sections that assert the
# daemon path (incremental cache, session persistence) run no concurrent
# cases, so no reaping happens while they depend on their daemons.
E2E_DAEMON_CAP="${E2E_DAEMON_CAP:-16}"
E2E_DAEMON_RSS_KB="${E2E_DAEMON_RSS_KB:-1048576}" # 1 GiB
E2E_DAEMON_MIN_AGE="${E2E_DAEMON_MIN_AGE:-2}"
E2E_DAEMON_REAP_MAX="${E2E_DAEMON_REAP_MAX:-32}"

# reap_daemons: terminate idle daemons of this checkout while over the count
# or RSS budget, oldest first. A daemon is idle when it is reparented to init,
# sleeping, and holds only its listening socket - a serving one also holds the
# accepted connection.
reap_daemons() {
	# A regular (cache-off) run spawns no daemons in the concurrent phase;
	# keep it free of the /proc scan.
	if [[ "$ODINC_NO_CACHE" == "1" ]]; then return 0; fi
	local up hz d argv0 ppid st rss stat rest start age total count
	local line pid killed socks
	local -a f cand
	read -r up _ < /proc/uptime; up="${up%.*}"
	hz="$(getconf CLK_TCK 2>/dev/null || echo 100)"
	total=0; count=0; cand=()
	for d in /proc/[0-9]*; do
		[[ -r "$d/cmdline" ]] || continue
		IFS= read -r -d '' argv0 < "$d/cmdline" 2>/dev/null || continue
		[[ "$argv0" == "$ODIN_BIN" ]] || continue
		ppid=0; st=""; rss=0
		while read -r k v _; do
			case "$k" in
				PPid:) ppid="$v" ;;
				State:) st="$v" ;;
				VmRSS:) rss="$v" ;;
			esac
		done < "$d/status"
		[[ "$st" == "S" ]] || continue
		total=$((total + rss)); count=$((count + 1))
		[[ "$ppid" == "1" ]] || continue
		stat="$(< "$d/stat")"
		rest="${stat##*) }"
		f=($rest)
		start="${f[19]}"
		age=$((up - start / hz))
		(( age >= E2E_DAEMON_MIN_AGE )) || continue
		cand+=("$start $rss ${d#/proc/}")
	done
	(( ${#cand[@]} > 0 )) || return 0
	(( count > E2E_DAEMON_CAP || total > E2E_DAEMON_RSS_KB )) || return 0
	killed=0
	while read -r _ rss pid; do
		[[ -n "$pid" ]] || continue
		(( count > E2E_DAEMON_CAP || total > E2E_DAEMON_RSS_KB )) || break
		(( killed < E2E_DAEMON_REAP_MAX )) || break
		socks=0
		while IFS= read -r line; do
			[[ "$line" == *socket:* ]] && socks=$((socks + 1))
		done < <(ls -l "/proc/$pid/fd" 2>/dev/null)
		(( socks == 1 )) || continue
		if kill -TERM "$pid" 2>/dev/null; then
			killed=$((killed + 1))
			count=$((count - 1))
			total=$((total - rss))
		fi
	done < <(printf '%s\n' "${cand[@]}" | sort -n)
	return 0
}

e2e_run_async() {
	local id log
	id="$(printf '%05d' "$E2E_SEQ")"
	E2E_SEQ=$((E2E_SEQ + 1))
	log="$TMP/.e2e_logs/$id.log"
	E2E_LOG_FILES+=("$log")
	# Cases run concurrently and a name is not guaranteed to be unique (a
	# direct case and its SSA twin, or two cases reusing a name), so each case
	# gets its own $TMP subtree: writing a binary while another case executes
	# the same path fails with ETXTBSY.
	( TMP="$TMP/case-$id"; mkdir -p "$TMP"; "$@" ) >"$log" 2>&1 &
	E2E_PENDING=$((E2E_PENDING + 1))
	if (( E2E_PENDING >= E2E_JOBS )); then
		wait -n || true
		E2E_PENDING=$((E2E_PENDING - 1))
		reap_daemons
	fi
}


flush_e2e_jobs() {
	while (( E2E_PENDING > 0 )); do
		wait -n || true
		E2E_PENDING=$((E2E_PENDING - 1))
	done
	reap_daemons
	local log line saw_result
	for log in "${E2E_LOG_FILES[@]}"; do
		saw_result=0
		while IFS= read -r line || [[ -n "$line" ]]; do
			printf '%s\n' "$line"
			if [[ "$line" == "ok   "* ]]; then
				if [[ "$line" == *"(skipped:"* ]]; then
					skipped=$((skipped + 1))
				else
					pass=$((pass + 1))
				fi
				saw_result=1
			elif [[ "$line" == FAIL* ]]; then
				fail=$((fail + 1))
				record_fail_line "$line"
				saw_result=1
			fi
		done < "$log"
		if [[ "$saw_result" -eq 0 ]]; then
			fail_echo "FAIL $(basename "$log"): test process produced no result" >&2
			fail=$((fail + 1))
		fi
	done
	E2E_LOG_FILES=()
}

_e2e_build_and_run() {
	local name="$1" want="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name: expected exit $want, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (exit $got)"
	pass=$((pass + 1))
}

_e2e_build_and_run_ssa() {
	local name="$1" want="$2" text="$3"
	# The SSA twin of a case runs concurrently with the direct one (E2E_JOBS),
	# so it must not share its source, binary or error paths: writing the
	# binary while the direct run executes it fails with ETXTBSY.
	local ssa="${name}_ssa"
	printf '%s\n' "$text" > "$TMP/$ssa.odin"
	if ! odinc_bin build "$TMP/$ssa.odin" -backend:ssa -o "$TMP/$ssa" 2>"$TMP/$ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name (ssa): expected exit $want, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (ssa, exit $got)"
	pass=$((pass + 1))
}

# Type ids baked into the image are canonical (a hash of the canonical type
# key), never process-local table indices: registering extra types with
# ODINC_DEBUG_TYPE_ID_SHIFT must not change a single byte of the binary.
_e2e_type_id_shift_stable() {
	cat > "$TMP/id_shift.odin" <<'EOF'
package main

import "core:fmt"

A :: struct { t: typeid, xs: []typeid }
gt: typeid = typeid_of(int)
gs: A = {typeid_of(string), {typeid_of(int), typeid_of(bool)}}

main :: proc() {
	fmt.println(gt, gs)
	x: any = 5
	if v, ok := x.(int); ok { fmt.println(v) }
}
EOF
	local s
	for s in 0 37; do
		if ! timeout "$E2E_CMD_TIMEOUT" env ODINC_DEBUG_TYPE_ID_SHIFT=$s "$ODIN_BIN" build "$TMP/id_shift.odin" -o "$TMP/id_shift_$s" 2>"$TMP/id_shift_$s.err"; then
			fail_echo "FAIL type_id_shift_stable: compile failed (shift $s)" >&2
			cat "$TMP/id_shift_$s.err" >&2
			fail=$((fail + 1))
			return
		fi
	done
	if ! cmp -s "$TMP/id_shift_0" "$TMP/id_shift_37"; then
		fail_echo "FAIL type_id_shift_stable: binary changed with the type table layout" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   type_id_shift_stable"
	pass=$((pass + 1))
}

_e2e_expect_reject() {
	local name="$1" needle="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" >"$TMP/$name.out" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: expected compile failure" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q -- "$needle" "$TMP/$name.err"; then
		fail_echo "FAIL $name: missing diagnostic containing '$needle'" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (rejected)"
	pass=$((pass + 1))
}

_e2e_build_and_run_output() {
	local name="$1" want_status="$2" want_out="$3" text="$4"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	local output
	set +e
	output="$("$TMP/$name" 2>"$TMP/$name.runerr")"
	got=$?
	set -e
	if [[ "$got" -ne "$want_status" ]]; then
		fail_echo "FAIL $name: expected exit $want_status, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	if [[ "$output" != "$want_out" ]]; then
		fail_echo "FAIL $name: stdout mismatch" >&2
		printf '  expected: %q\n  got:      %q\n' "$want_out" "$output" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (stdout + exit $got)"
	pass=$((pass + 1))
}

_e2e_build_and_run_with_binary_needle() {
	local name="$1" want_status="$2" want_out="$3" needle="$4" text="$5"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	local output
	set +e
	output="$("$TMP/$name" 2>"$TMP/$name.runerr")"
	got=$?
	set -e
	if [[ "$got" -ne "$want_status" ]]; then
		fail_echo "FAIL $name: expected exit $want_status, got $got" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	if [[ "$output" != "$want_out" ]]; then
		fail_echo "FAIL $name: stdout mismatch" >&2
		printf '  expected: %q\n  got:      %q\n' "$want_out" "$output" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -aq -- "$needle" "$TMP/$name"; then
		fail_echo "FAIL $name: missing binary string '$needle'" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (stdout + exit $got + DT_NEEDED string)"
	pass=$((pass + 1))
}

_e2e_expect_dynamic_load_failure() {
	local name="$1" needle="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: expected build to succeed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	set +e
	"$TMP/$name" >"$TMP/$name.out" 2>"$TMP/$name.runerr"
	got=$?
	set -e
	if [[ "$got" -eq 0 ]]; then
		fail_echo "FAIL $name: expected dynamic loader failure" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q -- "$needle" "$TMP/$name.runerr"; then
		fail_echo "FAIL $name: missing loader diagnostic containing '$needle'" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (dynamic loader rejected unresolved symbol)"
	pass=$((pass + 1))
}


_e2e_expect_runtime_failure() {
	local name="$1" needle="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: expected build to succeed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	set +e
	"$TMP/$name" >"$TMP/$name.out" 2>"$TMP/$name.runerr"
	got=$?
	set -e
	if [[ "$got" -eq 0 ]]; then
		fail_echo "FAIL $name: expected runtime failure" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q -- "$needle" "$TMP/$name.runerr"; then
		fail_echo "FAIL $name: missing runtime diagnostic containing '$needle'" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (runtime failure, exit $got)"
	pass=$((pass + 1))
}

# The program must die on a signal (default SIGILL, i.e. bash's 128+4): the
# runtime's trap is a real illegal instruction, like the oracle.
_e2e_expect_trap() {
	local name="$1" want="$2" text="$3"
	printf '%s
' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: expected build to succeed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	set +e
	"$TMP/$name" >"$TMP/$name.out" 2>"$TMP/$name.runerr"
	got=$?
	set -e
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name: expected signal exit $want, got $got" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (trapped, exit $got)"
	pass=$((pass + 1))
}

# _e2e_expect_trap_flags is _e2e_expect_trap with extra compiler flags.
_e2e_expect_trap_flags() {
	local name="$1" want="$2" flags="$3" text="$4"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	# shellcheck disable=SC2086
	if ! odinc_bin build "$TMP/$name.odin" $flags -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: expected build to succeed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	set +e
	"$TMP/$name" >"$TMP/$name.out" 2>"$TMP/$name.runerr"
	got=$?
	set -e
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name: expected signal exit $want, got $got" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (flags $flags, trapped, exit $got)"
	pass=$((pass + 1))
}

# _e2e_build_and_run_flags is _e2e_build_and_run with extra compiler flags.
_e2e_build_and_run_flags() {
	local name="$1" want="$2" flags="$3" text="$4"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	# shellcheck disable=SC2086
	if ! odinc_bin build "$TMP/$name.odin" $flags -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name: expected exit $want, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (flags $flags, exit $got)"
	pass=$((pass + 1))
}

static_build_without_tools() {
	local name="static_no_external_tools"
	printf '%s\n' 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	p := Point{40, 2}
	return p.x + p.y
}' > "$TMP/$name.odin"
	# The built-in static path must not spawn ld/clang or any PATH tool.
	if ! timeout "$E2E_CMD_TIMEOUT" env PATH=/nonexistent "$ODIN_BIN" build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed without PATH tools" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 42 ]]; then
		fail_echo "FAIL $name: expected exit 42, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (built-in static linker, exit $got)"
	pass=$((pass + 1))
}


dynamic_build_without_tools() {
	local name="dynamic_no_external_tools"
	printf '%s\n' 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() { puts("dyn-no-tools") }' > "$TMP/$name.odin"
	if ! timeout "$E2E_CMD_TIMEOUT" env PATH=/nonexistent "$ODIN_BIN" build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: build failed without PATH tools" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	local output
	set +e
	output="$("$TMP/$name" 2>"$TMP/$name.runerr")"
	got=$?
	set -e
	if [[ "$got" -ne 0 || "$output" != "dyn-no-tools" ]]; then
		fail_echo "FAIL $name: expected 'dyn-no-tools' exit 0, got '$output' exit $got" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (built-in dynamic linker + libc, exit $got)"
	pass=$((pass + 1))
}

# C calls back into Odin code through @(export): the C object is linked by the
# built-in linker as a plain object, and the exported procedures (one plain, one
# @(link_name)-renamed) must be published as global symbols. Needs a C compiler;
# skipped without one, like the optional LLVM cases.
export_c_callback() {
	local name="export_c_callback"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
extern int odin_add(int a, int b);
extern int odin_renamed(int x);

int c_entry(void) {
	return odin_add(40, 2) + odin_renamed(0);
}
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

foreign import cobj "$name.o"

foreign cobj {
	c_entry :: proc() -> i32 ---
}

@(export)
odin_add :: proc "c" (a, b: i32) -> i32 {
	return a + b
}

@(export)
@(link_name="odin_renamed")
renamed :: proc "c" (x: i32) -> i32 {
	return x
}

main :: proc() {
	if c_entry() != 42 {
		panic("C callback did not reach the exported procedures")
	}
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (C object called @(export) and @(link_name) procedures)"
	pass=$((pass + 1))
}

# C reads and writes @(export) global variables (and one @(link_name) global):
# the data symbols must be in the program object's symbol table at their .data
# offsets.
export_c_data() {
	local name="export_c_data"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
extern int o_gvar;
extern unsigned char o_renamed;
extern int o_flag_on;

int c_touch(void) {
	o_gvar += 5;
	o_renamed += 1;
	return o_flag_on + o_gvar;
}
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

foreign import cobj "$name.o"

foreign cobj {
	c_touch :: proc() -> i32 ---
}

FLAG :: true

@(export) o_gvar: i32 = 10
@(export) @(link_name="o_renamed") renamed: u8 = 1
@(export=FLAG) o_flag_on: i32 = 7

main :: proc() {
	if c_touch() != 7 + 15 {
		panic("C did not read the exported data")
	}
	if o_gvar != 15 {
		panic("C did not write the exported data")
	}
	if renamed != 2 {
		panic("C did not write the link-named data")
	}
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (C object read and wrote @(export) globals)"
	pass=$((pass + 1))
}

# A C object using the TLSDESC TLS model (-mtls-dialect=gnu2, what modern
# -fPIC code gets): the descriptor call sites are relaxed to local-exec with
# the link-time offset, and C thread-locals coexist with Odin ones.
tlsdesc_archive_member() {
	local name="tlsdesc_archive_member"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
_Thread_local int c_a = 5;
_Thread_local char c_pad[64] __attribute__((aligned(64)));
_Thread_local long c_b; /* zero-initialized: .tbss */

int c_sum(void) { return c_a + c_pad[0] + (int)c_b; }
void c_set(int a, char p, long b) { c_a = a; c_pad[0] = p; c_b = b; }
long c_get_b(void) { return c_b; }
CEOF
	if ! cc -c -O2 -fPIC -mtls-dialect=gnu2 "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		skip_case "$name" "cc does not support -mtls-dialect=gnu2"
		return
	fi
	if command -v readelf >/dev/null 2>&1 && ! readelf -r "$TMP/$name.o" | grep -q TLSDESC; then
		skip_case "$name" "cc did not emit TLSDESC relocations"
		return
	fi
	local lib="$name.o"
	if command -v ar >/dev/null 2>&1; then
		ar rcs "$TMP/$name.a" "$TMP/$name.o"
		lib="$name.a"
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

foreign import cobj "$lib"

foreign cobj {
	c_sum   :: proc() -> i32 ---
	c_set   :: proc(a: i32, p: u8, b: i64) ---
	c_get_b :: proc() -> i64 ---
}

@(thread_local)
odin_tls: int = 100

main :: proc() {
	if c_sum() != 5 { panic("C thread-local initial value") }
	c_set(7, 3, 123456789)
	odin_tls = 200
	if c_sum() != 7 + 3 + 123456789 { panic("C thread-local read back") }
	if c_get_b() != 123456789 { panic("C .tbss thread-local") }
	if odin_tls != 200 { panic("Odin thread-local") }
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (TLSDESC C thread-locals linked and ran)"
	pass=$((pass + 1))
}

# Multiple results from a foreign (C ABI) procedure: the tuple of results is
# classified like a struct. Up to two eightbytes come back in RAX/RDX and
# XMM0/XMM1, larger tuples through a hidden result pointer in RDI. Each case
# checks the value a C function of the matching shape stored.
foreign_multi_return() {
	local name="foreign_multi_return"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
#include <stdint.h>

typedef struct { uint64_t a; uint32_t b; } S_u64_u32;
S_u64_u32 c_u64_u32(void) { S_u64_u32 s = {0x1122334455667788ull, 0xAABBCCDDu}; return s; }

typedef struct { uint32_t a; uint32_t b; } S_u32_u32;
S_u32_u32 c_u32_u32(void) { S_u32_u32 s = {0x11112222u, 0x33334444u}; return s; }

typedef struct { double a; double b; } S_f64_f64;
S_f64_f64 c_f64_f64(void) { S_f64_f64 s = {1.5, 2.5}; return s; }

typedef struct { float a; float b; } S_f32_f32;
S_f32_f32 c_f32_f32(void) { S_f32_f32 s = {3.5f, 4.5f}; return s; }

typedef struct { int32_t a; _Bool b; } S_i32_bool;
S_i32_bool c_i32_bool(void) { S_i32_bool s = {-7, 1}; return s; }

typedef struct { int64_t a; double b; } S_i64_f64;
S_i64_f64 c_i64_f64(void) { S_i64_f64 s = {1234567890123ll, 9.25}; return s; }

typedef struct { double a; int64_t b; } S_f64_i64;
S_f64_i64 c_f64_i64(void) { S_f64_i64 s = {6.75, -987654321ll}; return s; }

typedef struct { float a; int32_t b; } S_f32_i32;
S_f32_i32 c_f32_i32(void) { S_f32_i32 s = {1.25f, -99}; return s; }

typedef struct { uint8_t a; uint8_t b; } S_u8_u8;
S_u8_u8 c_u8_u8(void) { S_u8_u8 s = {0x11, 0x22}; return s; }

typedef struct { uint32_t a; uint32_t b; uint32_t c; } S_3xu32;
S_3xu32 c_3xu32(void) { S_3xu32 s = {0x01020304u, 0x05060708u, 0x090A0B0Cu}; return s; }

typedef struct { uint64_t a; uint64_t b; uint64_t c; } S_3xu64;
S_3xu64 c_3xu64(void) { S_3xu64 s = {11, 22, 33}; return s; }

typedef struct { uint64_t a; uint32_t b; uint32_t c; uint32_t d; uint32_t e; } S_big;
S_big c_big(void) { S_big s = {1, 2, 3, 4, 5}; return s; }

typedef struct { uint64_t a; float b; float c; } S_u64_f32_f32;
S_u64_f32_f32 c_u64_f32_f32(void) { S_u64_f32_f32 s = {0xDEADBEEFCAFEBABEull, 2.5f, 3.5f}; return s; }

typedef double v2d __attribute__((vector_size(16)));
typedef struct { v2d v; } SV2D;
typedef struct { v2d v; uint32_t b; } S_v_u32;
SV2D c_sv2d(void) { SV2D s; s.v[0] = 1.25; s.v[1] = 2.5; return s; }
S_v_u32 c_v_u32(void) { S_v_u32 s; s.v[0] = 1.25; s.v[1] = 2.5; s.b = 7; return s; }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<'ODIN_EOF'
package main

foreign import cobj "foreign_multi_return.o"

foreign cobj {
	c_u64_u32     :: proc() -> (u64, u32) ---
	c_u32_u32     :: proc() -> (u32, u32) ---
	c_f64_f64     :: proc() -> (f64, f64) ---
	c_f32_f32     :: proc() -> (f32, f32) ---
	c_i32_bool    :: proc() -> (i32, bool) ---
	c_i64_f64     :: proc() -> (i64, f64) ---
	c_f64_i64     :: proc() -> (f64, i64) ---
	c_f32_i32     :: proc() -> (f32, i32) ---
	c_u8_u8       :: proc() -> (u8, u8) ---
	c_3xu32       :: proc() -> (u32, u32, u32) ---
	c_3xu64       :: proc() -> (u64, u64, u64) ---
	c_big         :: proc() -> (u64, u32, u32, u32, u32) ---
	c_u64_f32_f32 :: proc() -> (u64, f32, f32) ---
	c_sv2d        :: proc() -> (V16, Empty) ---
	c_v_u32       :: proc() -> (V16, u32) ---
}

V16 :: struct { v: #simd[2]f64 }
Empty :: struct {}

main :: proc() -> int {
	a, b := c_u64_u32()
	if a != 0x1122334455667788 || b != 0xAABBCCDD { return 1 }
	c, d := c_u32_u32()
	if c != 0x11112222 || d != 0x33334444 { return 2 }
	e, f := c_f64_f64()
	if e != 1.5 || f != 2.5 { return 3 }
	g, h := c_f32_f32()
	if g != 3.5 || h != 4.5 { return 4 }
	i, j := c_i32_bool()
	if i != -7 || !j { return 5 }
	k, l := c_i64_f64()
	if k != 1234567890123 || l != 9.25 { return 6 }
	m, n := c_f64_i64()
	if m != 6.75 || n != -987654321 { return 7 }
	o, p := c_f32_i32()
	if o != 1.25 || p != -99 { return 8 }
	q, r := c_u8_u8()
	if q != 0x11 || r != 0x22 { return 9 }
	s, t, u := c_3xu32()
	if s != 0x01020304 || t != 0x05060708 || u != 0x090A0B0C { return 10 }
	v, w, x := c_3xu64()
	if v != 11 || w != 22 || x != 33 { return 11 }
	y, z, aa, bb, cc := c_big()
	if y != 1 || z != 2 || aa != 3 || bb != 4 || cc != 5 { return 12 }
	dd, ee, ff := c_u64_f32_f32()
	if dd != 0xDEADBEEFCAFEBABE || ee != 2.5 || ff != 3.5 { return 13 }
	// SSEUP in a register tuple: the 16-byte vector is SSE + SSEUP in XMM0
	// (the empty second result adds no eightbyte).
	gg, _ := c_sv2d()
	if simd_extract(gg.v, 0) != 1.25 || simd_extract(gg.v, 1) != 2.5 { return 14 }
	// SSEUP inside a MEMORY-class tuple: the callee writes the C image
	// through the hidden pointer and each result is scattered from it.
	hh, hb := c_v_u32()
	if simd_extract(hh.v, 0) != 1.25 || simd_extract(hh.v, 1) != 2.5 || hb != 7 { return 15 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	# The SSA backend lowers the C tuple return (registers, SSE/SSEUP and the
	# hidden pointer for MEMORY-class tuples) itself; main must really be
	# SSA-emitted, not silently fell back to the direct emitter.
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -no-cache -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q "ssa emit: main" "$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): main did not emit through the SSA backend" >&2
		grep -E "ssa (fallback|select failed|lower failed): main" "$TMP/$name-ssa.err" >&2 || true
		fail=$((fail + 1))
		return
	fi
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (C ABI multiple results: registers, SSE and hidden pointer)"
	pass=$((pass + 1))
}

# f16 across the C ABI: scalar and aggregate parameters/results, stack-passed
# arguments and an exported Odin f16 callback. The C bodies only pass values
# through (no _Float16 arithmetic), so no compiler-rt helpers are needed.
f16_c_abi() {
	local name="f16_c_abi"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef _Float16 h16;
struct pair16 { h16 a; h16 b; };
struct trio { h16 a; float b; h16 c; };

h16 c_id_half(h16 h) { return h; }
struct pair16 c_id_pair(struct pair16 p) { return p; }
struct trio c_id_trio(struct trio t) { return t; }
struct q64 { h16 x, y, z, w; };
struct q64 c_id_q64(struct q64 q) { return q; }
h16 c_arg9(h16 a, h16 b, h16 c, h16 d, h16 e, h16 f, h16 g, h16 h, h16 i) { return i; }
extern h16 o_twice(h16 h);
h16 c_call_back(h16 h) { return o_twice(h); }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

Pair16 :: struct { a: f16, b: f16 }
Trio :: struct { a: f16, b: f32, c: f16 }

foreign import cobj "$name.o"

foreign cobj {
	c_id_half :: proc(h: f16) -> f16 ---
	c_id_pair :: proc(p: Pair16) -> Pair16 ---
	c_id_trio :: proc(t: Trio) -> Trio ---
	c_id_q64 :: proc(q: quaternion64) -> quaternion64 ---
	c_arg9 :: proc(a, b, c, d, e, f, g, h, i: f16) -> f16 ---
	c_call_back :: proc(h: f16) -> f16 ---
}

@(export)
o_twice :: proc "c" (h: f16) -> f16 {
	return h * 2
}

main :: proc() -> int {
	if c_id_half(1.5) != 1.5 { return 1 }
	p := Pair16{a = 1.0, b = 2.0}
	q := c_id_pair(p)
	if q.a != 1.0 || q.b != 2.0 { return 2 }
	t := Trio{a = 1.0, b = 2.0, c = 3.0}
	u := c_id_trio(t)
	if u.a != 1.0 || u.b != 2.0 || u.c != 3.0 { return 3 }
	if c_arg9(1, 2, 3, 4, 5, 6, 7, 8, 9) != 9.0 { return 4 }
	if c_call_back(2.5) != 5.0 { return 5 }
	q64_arr := [4]f16{1.0, 2.0, 3.0, 4.0}
	q64 := transmute(quaternion64)q64_arr
	if c_id_q64(q64) != q64 { return 6 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (f16 scalar/aggregate ABI and exported callback)"
	pass=$((pass + 1))
	# The same ABI through the SSA backend: f16 values are integer-class there
	# but cross the ABI in XMM registers.
	if ! odinc_bin build "$TMP/$name.odin" -backend:ssa -o "$TMP/${name}_ssa" 2>"$TMP/${name}_ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/${name}_ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	if run_bin "$TMP/${name}_ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   ${name}_ssa (f16 C ABI through the SSA backend)"
	pass=$((pass + 1))
}

# By-value aggregates across the C ABI through the SSA backend: struct
# arguments and results in integer and SSE registers, mixed classes, pure
# padding eightbytes (NO_CLASS), stack-passed aggregates (register
# exhaustion and >16 bytes), the hidden result pointer for large returns and
# a 512-byte aggregate and a 300-byte odd-size aggregate through the stack
# copy (sel_blit Vec128 unroll / rep movsb, M8.135). Every check returns
# a distinct nonzero code on mismatch; the SSA variant additionally asserts
# that the procedure with the calls was really emitted by the SSA backend
# instead of silently falling back.
foreign_aggregate_abi() {
	local name="foreign_aggregate_abi"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
#include <stdint.h>
typedef struct { uint64_t a, b; } P2;
typedef struct { double x, y; } D2;
typedef struct { uint64_t a; double b; } UD;
typedef struct { uint32_t a, b, c; } U3;
typedef struct { uint64_t a, b, c; } U24;
typedef struct { int8_t a; int32_t b; } Pad;
typedef struct { uint64_t a, b, c, d, e, f; } U48;
typedef struct { uint64_t x[64]; } Big;
P2 c_make_p2(uint64_t a, uint64_t b) { P2 p = {a, b}; return p; }
uint64_t c_sum_p2(P2 p) { return p.a + p.b; }
D2 c_make_d2(double x, double y) { D2 d = {x, y}; return d; }
double c_sum_d2(D2 d) { return d.x + d.y; }
UD c_make_ud(uint64_t a, double b) { UD u = {a, b}; return u; }
double c_sum_ud(UD u) { return (double)u.a + u.b; }
U3 c_make_u3(uint32_t a, uint32_t b, uint32_t c) { U3 u = {a,b,c}; return u; }
uint32_t c_sum_u3(U3 u) { return u.a + u.b + u.c; }
U24 c_make_u24(uint64_t a, uint64_t b, uint64_t c) { U24 u = {a,b,c}; return u; }
uint64_t c_sum_u24(U24 u) { return u.a + u.b + u.c; }
Pad c_make_pad(int8_t a, int32_t b) { Pad p = {a,b}; return p; }
int32_t c_sum_pad(Pad p) { return p.a + p.b; }
U48 c_make_u48(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f) {
	U48 u = {a,b,c,d,e,f}; return u;
}
uint64_t c_sum_u48(U48 u) { return u.a+u.b+u.c+u.d+u.e+u.f; }
Big c_make_big(uint64_t seed) { Big b; for (int i = 0; i < 64; i++) b.x[i] = seed + (uint64_t)i; return b; }
uint64_t c_sum_big(Big b) { uint64_t s = 0; for (int i = 0; i < 64; i++) s += b.x[i]; return s; }
typedef struct { uint8_t b[300]; } Odd300;
Odd300 c_make_odd(uint8_t seed) { Odd300 o; for (int i = 0; i < 300; i++) o.b[i] = (uint8_t)(seed + i); return o; }
uint64_t c_sum_odd(Odd300 o) { uint64_t s = 0; for (int i = 0; i < 300; i++) s += o.b[i] * (uint64_t)(i % 7 + 1); return s; }
uint64_t c_many(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f, P2 p, D2 q) {
	return a+b+c+d+e+f + p.a + p.b + (uint64_t)(q.x + q.y);
}
uint64_t c_exhaust_int(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f, P2 p) {
	return a+b+c+d+e+f + p.a*100 + p.b;
}
double c_exhaust_sse(double a, double b, double c, double d, double e, double f, double g, double h, D2 q) {
	return a+b+c+d+e+f+g+h + q.x*100 + q.y;
}
typedef float v4f __attribute__((vector_size(16)));
v4f c_id_v4f(v4f v) { return v; }
typedef struct __attribute__((aligned(16))) { int64_t a; } A16;
A16 c_make_a16(int64_t a) { A16 s; s.a = a; return s; }
int64_t c_sum_a16(A16 s) { return s.a; }

/* SSEUP members: a 16-byte vector spans both eightbytes, so the second
   eightbyte is the upper half of the first one's XMM register. */
typedef double v2d __attribute__((vector_size(16)));
typedef struct { v2d v; } SV2D;
typedef struct { float a; v2d v; } FV2D;
typedef struct { v2d v; float a; } V2DF;
typedef struct { v2d a, b; } TwoV2D;
SV2D c_make_sv2d(double x, double y) { SV2D s; s.v[0] = x; s.v[1] = y; return s; }
double c_sum_sv2d(SV2D s) { return s.v[0] + s.v[1]; }
double c_sum_fv2d(FV2D s) { return (double)s.a + s.v[0] + s.v[1]; }
double c_sum_v2df(V2DF s) { return s.v[0] + s.v[1] + (double)s.a; }
double c_sum_twov2d(TwoV2D s) { return s.a[0] + s.a[1] + s.b[0] + s.b[1]; }
#include <stdarg.h>
uint64_t c_va_p2(int n, ...) {
	va_list ap; va_start(ap, n);
	P2 p = va_arg(ap, P2);
	double d = va_arg(ap, double);
	va_end(ap);
	return p.a + p.b + (uint64_t)d;
}
uint64_t c_va_d2(int n, ...) {
	va_list ap; va_start(ap, n);
	D2 q = va_arg(ap, D2);
	va_end(ap);
	return (uint64_t)(q.x * 10 + q.y);
}
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

P2  :: struct { a, b: u64 }
D2  :: struct { x, y: f64 }
UD  :: struct { a: u64, b: f64 }
U3  :: struct { a, b, c: u32 }
U24 :: struct { a, b, c: u64 }
Pad :: struct { a: i8, b: i32 }
U48 :: struct { a, b, c, d, e, f: u64 }
Big :: struct { x: [64]u64 }
Odd300 :: struct { b: [300]u8 }
A16 :: struct #align(16) { a: i64 }
V4F :: #simd[4]f32
SV2D :: struct { v: #simd[2]f64 }
FV2D :: struct { a: f32, v: #simd[2]f64 }
V2DF :: struct { v: #simd[2]f64, a: f32 }
TwoV2D :: struct { a, b: #simd[2]f64 }

foreign import cobj "$name.o"

foreign cobj {
	c_make_p2  :: proc(a, b: u64) -> P2 ---
	c_sum_p2   :: proc(p: P2) -> u64 ---
	c_make_d2  :: proc(x, y: f64) -> D2 ---
	c_sum_d2   :: proc(d: D2) -> f64 ---
	c_make_ud  :: proc(a: u64, b: f64) -> UD ---
	c_sum_ud   :: proc(u: UD) -> f64 ---
	c_make_u3  :: proc(a, b, c: u32) -> U3 ---
	c_sum_u3   :: proc(u: U3) -> u32 ---
	c_make_u24 :: proc(a, b, c: u64) -> U24 ---
	c_sum_u24  :: proc(u: U24) -> u64 ---
	c_make_pad :: proc(a: i8, b: i32) -> Pad ---
	c_sum_pad  :: proc(p: Pad) -> i32 ---
	c_make_u48 :: proc(a, b, c, d, e, f: u64) -> U48 ---
	c_sum_u48  :: proc(u: U48) -> u64 ---
	c_make_big :: proc(seed: u64) -> Big ---
	c_sum_big  :: proc(b: Big) -> u64 ---
	c_make_odd :: proc(seed: u8) -> Odd300 ---
	c_sum_odd  :: proc(o: Odd300) -> u64 ---
	c_many     :: proc(a, b, c, d, e, f: u64, p: P2, q: D2) -> u64 ---
	c_exhaust_int :: proc(a, b, c, d, e, f: u64, p: P2) -> u64 ---
	c_exhaust_sse :: proc(a, b, c, d, e, f, g, h: f64, q: D2) -> f64 ---
	c_id_v4f   :: proc(v: V4F) -> V4F ---
	c_make_a16 :: proc(a: i64) -> A16 ---
	c_sum_a16  :: proc(s: A16) -> i64 ---
	c_make_sv2d :: proc(x, y: f64) -> SV2D ---
	c_sum_sv2d :: proc(s: SV2D) -> f64 ---
	c_sum_fv2d :: proc(s: FV2D) -> f64 ---
	c_sum_v2df :: proc(s: V2DF) -> f64 ---
	c_sum_twov2d :: proc(s: TwoV2D) -> f64 ---
	c_va_p2    :: proc(n: int, #c_vararg args: ..any) -> u64 ---
	c_va_d2    :: proc(n: int, #c_vararg args: ..any) -> u64 ---
}

run_cases :: proc() -> int {
	p := c_make_p2(11, 22)
	if p.a != 11 || p.b != 22 { return 1 }
	if c_sum_p2(P2{3, 4}) != 7 { return 2 }
	d := c_make_d2(1.5, 2.5)
	if d.x != 1.5 || d.y != 2.5 { return 3 }
	if c_sum_d2(D2{0.25, 0.5}) != 0.75 { return 4 }
	u := c_make_ud(9, 0.5)
	if u.a != 9 || u.b != 0.5 { return 5 }
	if c_sum_ud(UD{9, 0.5}) != 9.5 { return 6 }
	u3 := c_make_u3(1, 2, 3)
	if u3.a != 1 || u3.b != 2 || u3.c != 3 { return 7 }
	if c_sum_u3(U3{4, 5, 6}) != 15 { return 8 }
	u24 := c_make_u24(1, 2, 3)
	if u24.a != 1 || u24.b != 2 || u24.c != 3 { return 9 }
	if c_sum_u24(U24{7, 8, 9}) != 24 { return 10 }
	pad := c_make_pad(-3, 100)
	if pad.a != -3 || pad.b != 100 { return 11 }
	if c_sum_pad(Pad{-3, 100}) != 97 { return 12 }
	u48 := c_make_u48(1, 2, 3, 4, 5, 6)
	if u48.a != 1 || u48.f != 6 { return 13 }
	if c_sum_u48(U48{1, 2, 3, 4, 5, 6}) != 21 { return 14 }
	big := c_make_big(1000)
	if big.x[0] != 1000 || big.x[63] != 1063 { return 15 }
	sum: u64
	for i in 0 ..< 64 { sum += 1000 + u64(i) }
	if c_sum_big(big) != sum { return 16 }
	if c_many(1, 2, 3, 4, 5, 6, P2{7, 8}, D2{0.5, 1.5}) != 38 { return 17 }
	if c_exhaust_int(1, 2, 3, 4, 5, 6, P2{7, 8}) != 729 { return 18 }
	if c_exhaust_sse(1, 2, 3, 4, 5, 6, 7, 8, D2{0.5, 0.25}) != 86.25 { return 19 }
	v := c_id_v4f(V4F{5, 6, 7, 8})
	if simd_extract(v, 2) != 7 { return 20 }
	a := c_make_a16(77)
	if a.a != 77 { return 21 }
	raw := transmute([16]u8)a
	if raw[8] != 0 || raw[9] != 0 || raw[10] != 0 || raw[11] != 0 ||
	   raw[12] != 0 || raw[13] != 0 || raw[14] != 0 || raw[15] != 0 { return 22 }
	if c_sum_a16(A16{77}) != 77 { return 23 }
	if c_va_p2(0, P2{3, 4}, f64(2.0)) != 9 { return 24 }
	if c_va_d2(0, D2{1.5, 0.25}) != 15 { return 25 }
	sv := c_make_sv2d(1.5, 2.5)
	if simd_extract(sv.v, 0) != 1.5 || simd_extract(sv.v, 1) != 2.5 { return 26 }
	if c_sum_sv2d(SV2D{{3.5, 4.5}}) != 8.0 { return 27 }
	if c_sum_fv2d(FV2D{1.0, {2.0, 3.0}}) != 6.0 { return 28 }
	if c_sum_v2df(V2DF{{1.0, 2.0}, 3.0}) != 6.0 { return 29 }
	if c_sum_twov2d(TwoV2D{{1, 2}, {3, 4}}) != 10.0 { return 30 }
	odd := c_make_odd(3)
	exp_odd: u64
	for i in 0 ..< 300 { exp_odd += u64(u8(3 + i)) * u64(i % 7 + 1) }
	if c_sum_odd(odd) != exp_odd { return 31 }
	if odd.b[0] != 3 || odd.b[299] != u8(3 + 299) { return 32 }
	return 0
}

main :: proc() -> int {
	return run_cases()
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (by-value aggregates across the C ABI)"
	pass=$((pass + 1))
	if ! ODINC_DEBUG_SSA=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -o "$TMP/${name}_ssa" 2>"$TMP/${name}_ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/${name}_ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q "ssa emit: run_cases" "$TMP/${name}_ssa.err"; then
		fail_echo "FAIL $name (ssa): run_cases did not emit through the SSA backend" >&2
		grep -E "ssa (fallback|select failed|lower failed): run_cases" "$TMP/${name}_ssa.err" >&2 || true
		fail=$((fail + 1))
		return
	fi
	if run_bin "$TMP/${name}_ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   ${name}_ssa (by-value aggregates across the C ABI through SSA)"
	pass=$((pass + 1))
}

# A C object may call the compiler-rt/libgcc helpers the runtime defines with
# "__" link names (__extendhfsf2 for a _Float16->float conversion, for
# example). The official compiler keeps those runtime procedures as external
# symbols, so the C object resolves them against the Odin program; odinc must
# emit them as linker roots even though no Odin code names them.
f16_runtime_helpers() {
	local name="f16_runtime_helpers"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef _Float16 h16;
float h_to_f(h16 h) { return (float)h; }
h16 f_to_h(float f) { return (h16)f; }
int h_eq(h16 a, h16 b) { return a == b; }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

foreign import cobj "$name.o"

foreign cobj {
	h_to_f :: proc(h: f16) -> f32 ---
	f_to_h :: proc(f: f32) -> f16 ---
	h_eq :: proc(a, b: f16) -> i32 ---
}

main :: proc() -> int {
	if h_to_f(1.5) != 1.5 { return 1 }
	if f_to_h(2.5) != 2.5 { return 2 }
	if h_eq(1.5, 1.5) != 1 { return 3 }
	if h_eq(1.5, 2.5) != 0 { return 4 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (runtime f16 helpers resolve for a C object)"
	pass=$((pass + 1))
}

# `proc "com"` is the Itanium C++ method ABI on Linux: `this` is an ordinary
# first argument and there is no implicit context parameter, so the procedure
# is directly callable as a C function pointer.
com_convention_callback() {
	local name="com_convention_callback"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef int (*com_cb)(int);
int c_call_com(com_cb f, int x) { return f(x); }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

foreign import cobj "$name.o"

foreign cobj {
	c_call_com :: proc(f: proc "com" (x: i32) -> i32, x: i32) -> i32 ---
}

plus_one :: proc "com" (x: i32) -> i32 {
	return x + 1
}

main :: proc() -> int {
	if c_call_com(plus_one, 41) != 42 { return 1 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (com convention has no context parameter)"
	pass=$((pass + 1))
}

# Stack-argument layout of the C ABI: each stack argument is aligned to its
# natural alignment (16 for an aggregate holding __int128, 64 for an
# over-aligned struct), and a 16-byte struct whose second eightbyte is pure
# padding consumes only one register. The C functions return the trailing
# f64 argument, so a wrong layout shows up as a wrong value.
abi_stack_layout() {
	local name="abi_stack_layout"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef struct { __int128 a[1]; } wide16;
typedef struct __attribute__((aligned(64))) { signed char a; int b; } aln64t;
typedef struct __attribute__((aligned(16))) { signed char a; int b; } aln16t;

double wide_ex(long a,long b,long c,long d,long e,long f,long o,
               double g,double h,double i,double j,double k,double l,double m,double n,
               wide16 s, double next) {
	(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;(void)o;
	(void)g;(void)h;(void)i;(void)j;(void)k;(void)l;(void)m;(void)n;(void)s;
	return next;
}
double aln64_ex(long a,long b,long c,long d,long e,long f,long o,
                double g,double h,double i,double j,double k,double l,double m,double n,
                aln64t s, double next) {
	(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;(void)o;
	(void)g;(void)h;(void)i;(void)j;(void)k;(void)l;(void)m;(void)n;(void)s;
	return next;
}
int aln16_chk(aln16t s) { return (s.a == 3 && s.b == 10) ? 0 : 1; }
typedef struct __attribute__((packed)) { signed char a; int b; long c; } pk13;
int pk13_chk(pk13 s) { return (s.a == 3 && s.b == 10 && s.c == 17) ? 0 : 1; }
pk13 pk13_ret(void) { pk13 s; s.a = 3; s.b = 10; s.c = 17; return s; }
extern pk13 o_pk13_ret(void);
int pk13_back(void) { pk13 r = o_pk13_ret(); return (r.a == 3 && r.b == 10 && r.c == 17) ? 0 : 1; }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

Wide16 :: struct { a: [1]i128 }
Aln64 :: struct #align(64) { a: i8, b: i32 }
Aln16 :: struct #align(16) { a: i8, b: i32 }
Pk13 :: struct #packed { a: i8, b: i32, c: i64 }

foreign import cobj "$name.o"

foreign cobj {
	wide_ex :: proc(a,b,c,d,e,f,o: i64, g,h,i,j,k,l,m,n: f64, s: Wide16, next: f64) -> f64 ---
	aln64_ex :: proc(a,b,c,d,e,f,o: i64, g,h,i,j,k,l,m,n: f64, s: Aln64, next: f64) -> f64 ---
	aln16_chk :: proc(s: Aln16) -> i32 ---
	pk13_chk :: proc(s: Pk13) -> i32 ---
	pk13_ret :: proc() -> Pk13 ---
	pk13_back :: proc() -> i32 ---
}

// A packed struct has unaligned fields, so the SysV classifier calls it
// MEMORY: on the stack as an argument and through a hidden pointer as a
// result. The C side and the Odin side must agree in both directions,
// including when C calls back into the exported procedure.
@(export)
o_pk13_ret :: proc() -> Pk13 {
	return Pk13{3, 10, 17}
}

main :: proc() -> int {
	if wide_ex(1,2,3,4,5,6,7, 1,2,3,4,5,6,7,8, Wide16{a = {3}}, 7) != 7 { return 1 }
	if aln64_ex(1,2,3,4,5,6,7, 1,2,3,4,5,6,7,8, Aln64{a = 3, b = 10}, 7) != 7 { return 2 }
	if aln16_chk(Aln16{a = 3, b = 10}) != 0 { return 3 }
	s13 := Pk13{3, 10, 17}
	if pk13_chk(s13) != 0 { return 4 }
	r13 := pk13_ret()
	if r13.a != 3 || r13.b != 10 || r13.c != 17 { return 5 }
	if pk13_back() != 0 { return 6 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (stack argument alignment, NO_CLASS eightbytes, MEMORY-class packed structs)"
	pass=$((pass + 1))
}

# SysV SSEUP packing: the upper eightbyte of a vector shares the XMM register
# of the lower one (it is not the next XMM register), while two independent
# 8-byte vectors in one struct do use two registers.
abi_vector_packing() {
	local name="abi_vector_packing"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef float v4f __attribute__((vector_size(16)));
typedef double v2d __attribute__((vector_size(16)));
typedef struct { v4f v; } sv4f;
typedef struct { float a; v4f v; long b; } mixedv;
typedef struct { v4f a; v4f b; } twovec;

v4f c_make_v4f(void) { v4f r = {1.5f, 2.5f, 3.5f, 4.5f}; return r; }
v2d c_make_v2d(void) { v2d r = {1.25, 2.75}; return r; }
sv4f c_id_sv4f(sv4f s) { return s; }
v4f c_take_sv4f(long a, long b, long c, long d, long e, long f, sv4f s, double next) {
	(void)a;(void)b;(void)c;(void)d;(void)e;(void)f;(void)next; return s.v;
}
double c_mixedv_sum(mixedv m) { return (double)m.a + (double)m.b + (double)m.v[3]; }
twovec c_id_twovec(twovec t) { return t; }
twovec c_make_twovec(void) { twovec t; t.a = (v4f){1, 2, 3, 4}; t.b = (v4f){5, 6, 7, 8}; return t; }
typedef short v2s __attribute__((vector_size(4)));
typedef int v8i __attribute__((vector_size(32)));
long c_v2s_sum(v2s s) { return (long)s[0] + (long)s[1]; }
v2s c_v2s_ret(void) { v2s s = {3, 10}; return s; }
long c_v8i_sum(v8i s) { long r = 0; for (int i = 0; i < 8; i++) r += s[i]; return r; }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

V4F :: #simd[4]f32
V2D :: #simd[2]f64
// A sub-eightbyte vector is INTEGER class (one GPR), not SSE.
V2S :: #simd[2]i16
// A 32-byte vector is MEMORY class as an argument.
V8I :: #simd[8]i32
SV4F :: struct { v: V4F }
MixedV :: struct { a: f32, v: V4F, b: i64 }
TwoVec :: struct { a: V4F, b: V4F }

foreign import cobj "$name.o"

foreign cobj {
	c_make_v4f :: proc() -> V4F ---
	c_make_v2d :: proc() -> V2D ---
	c_id_sv4f :: proc(s: SV4F) -> SV4F ---
	c_take_sv4f :: proc(a,b,c,d,e,f: i64, s: SV4F, next: f64) -> V4F ---
	c_mixedv_sum :: proc(m: MixedV) -> f64 ---
	c_id_twovec :: proc(t: TwoVec) -> TwoVec ---
	c_make_twovec :: proc() -> TwoVec ---
	c_v2s_sum :: proc(s: V2S) -> i64 ---
	c_v2s_ret :: proc() -> V2S ---
	c_v8i_sum :: proc(s: V8I) -> i64 ---
}

main :: proc() -> int {
	want := V4F{1.5, 2.5, 3.5, 4.5}
	if c_make_v4f() != want { return 1 }
	wantd := V2D{1.25, 2.75}
	if c_make_v2d() != wantd { return 2 }
	s := SV4F{v = V4F{10, 20, 30, 40}}
	if c_id_sv4f(s).v != s.v { return 3 }
	if c_take_sv4f(1,2,3,4,5,6, s, 7) != s.v { return 4 }
	m := MixedV{a = 1.5, v = V4F{1,2,3,4}, b = 40}
	if c_mixedv_sum(m) != 45.5 { return 5 }
	tv := TwoVec{a = V4F{1,2,3,4}, b = V4F{5,6,7,8}}
	rtv := c_id_twovec(tv)
	if rtv.a != tv.a || rtv.b != tv.b { return 6 }
	if c_v2s_sum(V2S{3, 10}) != 13 { return 7 }
	// Vector operands compare through their byte image (a compound literal is
	// not a valid comparison operand).
	got2 := transmute([2]i16)c_v2s_ret()
	want2 := [2]i16{3, 10}
	if got2 != want2 { return 8 }
	if c_v8i_sum(V8I{3, 10, 17, 24, 31, 38, 45, 52}) != 220 { return 9 }
	// A 32-byte, 16-aligned struct comes back through a hidden pointer: the
	// result buffer must be aligned for the vector stores the C side does.
	wa := V4F{1, 2, 3, 4}
	wb := V4F{5, 6, 7, 8}
	mt := c_make_twovec()
	if mt.a != wa || mt.b != wb { return 10 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (SSEUP shares the lower XMM register, small vectors are INTEGER, wide vectors are MEMORY)"
	pass=$((pass + 1))
	# The same program through the SSA backend: the SSEUP merge (Mov_High) and
	# capture (High_Out) paths must really be selected, not fell back.
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -no-cache -o "$TMP/${name}_ssa" 2>"$TMP/${name}_ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/${name}_ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q "ssa emit: main" "$TMP/${name}_ssa.err"; then
		fail_echo "FAIL $name (ssa): main did not emit through the SSA backend" >&2
		grep -E "ssa (fallback|select failed|lower failed): main" "$TMP/${name}_ssa.err" >&2 || true
		fail=$((fail + 1))
		return
	fi
	if run_bin "$TMP/${name}_ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   ${name}_ssa (SSEUP through the SSA backend)"
	pass=$((pass + 1))
}

# bit_field C ABI: the backing integer is one INTEGER eightbyte, in registers and
# on the stack, as an argument and as a result, alone and inside a struct.
bit_field_c_abi() {
	local name="bit_field_c_abi"
	if ! command -v cc >/dev/null 2>&1; then
		skip_case "$name" "cc not found"
		return
	fi
	cat > "$TMP/$name.c" <<'CEOF'
typedef struct { unsigned a : 3; unsigned b : 5; } bf35;
typedef struct { unsigned long a : 20; unsigned long b : 17; unsigned long c : 8; } bf64;
typedef struct { signed char tag; bf35 bits; float tail; } mixed_bf;

double bf35_arg(bf35 s, double next) { (void)s; return next; }
int bf35_chk(bf35 s) { return (s.a == 5 && s.b == 9) ? 0 : 1; }
bf35 bf35_ret(void) { bf35 s; s.a = 5; s.b = 9; return s; }
double bf64_arg(bf64 s, double next) { (void)s; return next; }
int bf64_chk(bf64 s) { return (s.a == 0xABCDE && s.b == 0x12345 && s.c == 0x5A) ? 0 : 1; }
bf64 bf64_ret(void) { bf64 s; s.a = 0xABCDE; s.b = 0x12345; s.c = 0x5A; return s; }
double mixed_arg(mixed_bf m, double next) { (void)m; return next; }
int mixed_chk(mixed_bf m) { return (m.tag == 1 && m.bits.a == 5 && m.bits.b == 9 && m.tail == 2.5f) ? 0 : 1; }
CEOF
	if ! cc -c "$TMP/$name.c" -o "$TMP/$name.o" 2>"$TMP/$name.ccerr"; then
		fail_echo "FAIL $name: C compile failed" >&2
		cat "$TMP/$name.ccerr" >&2
		fail=$((fail + 1))
		return
	fi
	cat > "$TMP/$name.odin" <<ODIN_EOF
package main

BF35 :: bit_field u32 { a: u32 | 3, b: u32 | 5 }
BF64 :: bit_field u64 { a: u64 | 20, b: u64 | 17, c: u64 | 8 }
Mixed :: struct { tag: i8, bits: BF35, tail: f32 }

foreign import cobj "$name.o"

foreign cobj {
	bf35_arg :: proc(s: BF35, next: f64) -> f64 ---
	bf35_chk :: proc(s: BF35) -> i32 ---
	bf35_ret :: proc() -> BF35 ---
	bf64_arg :: proc(s: BF64, next: f64) -> f64 ---
	bf64_chk :: proc(s: BF64) -> i32 ---
	bf64_ret :: proc() -> BF64 ---
	mixed_arg :: proc(m: Mixed, next: f64) -> f64 ---
	mixed_chk :: proc(m: Mixed) -> i32 ---
}

main :: proc() -> int {
	s: BF35
	s.a = 5
	s.b = 9
	if bf35_arg(s, 7) != 7 { return 1 }
	if bf35_chk(s) != 0 { return 2 }
	r := bf35_ret()
	if r.a != 5 || r.b != 9 { return 3 }
	w: BF64
	w.a = 0xABCDE
	w.b = 0x12345
	w.c = 0x5A
	if bf64_arg(w, 7) != 7 { return 4 }
	if bf64_chk(w) != 0 { return 5 }
	wr := bf64_ret()
	if wr.a != 0xABCDE || wr.b != 0x12345 || wr.c != 0x5A { return 6 }
	m := Mixed{tag = 1, bits = s, tail = 2.5}
	if mixed_arg(m, 7) != 7 { return 7 }
	if mixed_chk(m) != 0 { return 8 }
	return 0
}
ODIN_EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (bit_field register and stack ABI, argument and result)"
	pass=$((pass + 1))
}

build_and_run() { e2e_run_async _e2e_build_and_run "$@"; }
build_and_run_ssa() { e2e_run_async _e2e_build_and_run_ssa "$@"; }
type_id_shift_stable() { e2e_run_async _e2e_type_id_shift_stable; }

# Optional LLVM backend: build through -backend:llvm when clang is available.
# The case is skipped (not failed) without clang: LLVM is never a test
# dependency, only an exercised extra path.
_e2e_llvm_and_run() {
	local name="$1" want="$2" text="$3"
	if ! command -v clang >/dev/null 2>&1; then
		skip_case "$name" "clang not found"
		return
	fi
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" -backend:llvm 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: llvm compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne "$want" ]]; then
		fail_echo "FAIL $name: expected exit $want, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name"
}
llvm_and_run() { e2e_run_async _e2e_llvm_and_run "$@"; }
expect_reject() { e2e_run_async _e2e_expect_reject "$@"; }
build_and_run_output() { e2e_run_async _e2e_build_and_run_output "$@"; }
build_and_run_with_binary_needle() { e2e_run_async _e2e_build_and_run_with_binary_needle "$@"; }

# SSA backend on 16-byte SIMD (#simd[4]u32) values: the Vec128 slice. The
# program is self-checking (exit 0 = every lane matches a scalar reference);
# the SSA debug log must also show the vector procedures were really
# SSA-emitted, not silently fell back to the direct emitter.
_e2e_ssa_vec_and_direct() {
	local name="$1" text="$2"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	# ODINC_DEBUG_IR_VERIFY: the IR verifier runs before every SSA pass; a procedure
	# whose IR fails it silently falls back, so the emission check below also
	# proves the vector IR is verifier-clean, not just correct.
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in dq_round shift_checks shuffle_checks find_first find_last f16_checks; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	local got
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name-direct" 2>"$TMP/$name-direct.err"; then
		fail_echo "FAIL $name (direct): compile failed" >&2
		cat "$TMP/$name-direct.err" >&2
		fail=$((fail + 1))
		return
	fi
	if run_bin "$TMP/$name-direct"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (direct): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (Vec128 SSA and direct)"
	pass=$((pass + 1))
}
ssa_vec_and_direct() { e2e_run_async _e2e_ssa_vec_and_direct "$@"; }

# SSA backend on the append-through-pointer path: the append result must be
# the number of elements appended (not the allocator error) and the appending
# procedures must really be SSA-emitted, not silently fell back.
#
# ODINC_DEBUG_IR_VERIFY: the strict IR verifier runs before every SSA pass; a
# procedure whose IR fails it silently falls back, so the emission check below
# also proves the append lowering's IR is verifier-clean (typed staging slots,
# pointer math through Elem_Ptr), not just correct.
_e2e_ssa_append() {
	local name="$1" text="$2"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in grow_probe append_probe; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	local got
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (append through a pointer, SSA)"
	pass=$((pass + 1))
}
ssa_append() { e2e_run_async _e2e_ssa_append "$@"; }

# ssa_emit_and_run <name> <want_procs> <text>: the program is self-checking
# (exit 42 = every check passed). Each comma-separated procedure in want_procs
# must really be SSA-emitted, not silently fallen back to the direct emitter,
# and the program must run and exit 42.
#
# ODINC_DEBUG_IR_VERIFY / ODINC_DEBUG_SSA_VERIFY: the strict IR verifier runs
# before every SSA pass and the allocation verifier after regalloc; a procedure
# whose IR fails them silently falls back, so the emission check also proves
# the lowered IR is verifier-clean, not just correct.
_e2e_ssa_emit_and_run() {
	local name="$1" want_procs="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in ${want_procs//,/ }; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	local got
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 42 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 42, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (SSA)"
	pass=$((pass + 1))
}
ssa_emit_and_run() { e2e_run_async _e2e_ssa_emit_and_run "$@"; }
_e2e_ssa_c_vararg() {
	local name="$1" text="$2"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -no-cache -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in format sum; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	local got
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (C varargs, SSA)"
	pass=$((pass + 1))
}

ssa_c_vararg() { e2e_run_async _e2e_ssa_c_vararg "$@"; }

# Aggregate hashing under SSA: type_hasher_proc(K) is a Proc_Value sentinel the
# backend resolves to a generated per-type hasher helper (patched after
# procedure emission); the SSA backend must lower it to the helper's address
# instead of falling back. A struct-key map in the same program exercises the
# map info's hasher/equal helpers on the SSA path too.
_e2e_ssa_hasher() {
	local name="$1" text="$2"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -no-cache -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in hash_probe apply; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	local got
	if run_bin "$TMP/$name-ssa"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name (ssa): expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (aggregate hashing, SSA)"
	pass=$((pass + 1))
}
ssa_hasher() { e2e_run_async _e2e_ssa_hasher "$@"; }

# Machine-state builtins under SSA: stack_pointer, frame_address / return
# address (with frame levels), read_cycle_counter, debug_trap and the
# cpuid/xgetbv multi-result builtins must be lowered inline by the SSA backend
# instead of falling back to the direct emitter. The program is self-checking
# (exit 42) and both backends must print byte-identical output: cpuid results
# and the time-stamp counter are machine-specific, so parity is checked against
# the direct backend on the same machine rather than against literals.
_e2e_ssa_machine_builtins() {
	local name="$1" want_procs="$2" text="$3"
	printf '%s\n' "$text" > "$TMP/$name.odin"
	if ! ODINC_DEBUG_SSA=1 ODINC_DEBUG_SSA_VERIFY=1 ODINC_DEBUG_IR_VERIFY=1 odinc_bin build "$TMP/$name.odin" -backend:ssa -no-cache -o "$TMP/$name-ssa" 2>"$TMP/$name-ssa.err"; then
		fail_echo "FAIL $name (ssa): compile failed" >&2
		cat "$TMP/$name-ssa.err" >&2
		fail=$((fail + 1))
		return
	fi
	local want_proc
	for want_proc in ${want_procs//,/ }; do
		if ! grep -q "ssa emit: $want_proc" "$TMP/$name-ssa.err"; then
			fail_echo "FAIL $name: $want_proc was not SSA-emitted" >&2
			grep -E "ssa (fallback|lower failed|select failed): $want_proc" "$TMP/$name-ssa.err" >&2 || true
			fail=$((fail + 1))
			return
		fi
	done
	if ! odinc_bin build "$TMP/$name.odin" -no-cache -o "$TMP/$name-direct" 2>"$TMP/$name-direct.err"; then
		fail_echo "FAIL $name (direct): compile failed" >&2
		cat "$TMP/$name-direct.err" >&2
		fail=$((fail + 1))
		return
	fi
	local ssa_status=0 direct_status=0
	run_bin "$TMP/$name-ssa" > "$TMP/$name-ssa.out" || ssa_status=$?
	run_bin "$TMP/$name-direct" > "$TMP/$name-direct.out" || direct_status=$?
	if [[ "$ssa_status" -ne 42 || "$direct_status" -ne 42 ]]; then
		fail_echo "FAIL $name: expected exit 42, got ssa $ssa_status / direct $direct_status" >&2
		fail=$((fail + 1))
		return
	fi
	if ! diff -u "$TMP/$name-direct.out" "$TMP/$name-ssa.out" > "$TMP/$name.diff"; then
		fail_echo "FAIL $name: SSA output differs from the direct backend" >&2
		cat "$TMP/$name.diff" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (machine builtins, SSA matches direct)"
	pass=$((pass + 1))
}
ssa_machine_builtins() { e2e_run_async _e2e_ssa_machine_builtins "$@"; }
expect_dynamic_load_failure() { e2e_run_async _e2e_expect_dynamic_load_failure "$@"; }
expect_runtime_failure() { e2e_run_async _e2e_expect_runtime_failure "$@"; }
expect_trap() { e2e_run_async _e2e_expect_trap "$@"; }
expect_trap_flags() { e2e_run_async _e2e_expect_trap_flags "$@"; }
build_and_run_flags() { e2e_run_async _e2e_build_and_run_flags "$@"; }

build_and_run ret42 42 'package main
main :: proc() -> int {
	return 42
}'

build_and_run locals 46 'package main
main :: proc() -> int {
	x := 40
	y := 2
	return x + y * 3
}'

build_and_run parens 20 'package main
main :: proc() -> int {
	return (2 + 3) * 4
}'

build_and_run negative 253 'package main
main :: proc() -> int {
	x := 5
	y := 8
	return x - y
}'

build_and_run divmod 16 'package main
main :: proc() -> int {
	return 100 / 7 + 100 % 7
}'

build_and_run matrix_const_diagonal 42 'package main
M3 :: matrix[3, 3]f32
C :: M3(2)
main :: proc() -> int {
	// A scalar converts to the diagonal matrix, also in a constant.
	if C[0, 0] != 2 || C[1, 1] != 2 || C[2, 2] != 2 { return 1 }
	if C[0, 1] != 0 || C[1, 0] != 0 || C[2, 0] != 0 { return 2 }
	return 42
}'

build_and_run poly_named_literal 42 'package main
P :: [4]u8
f :: proc(a: [$N]$T) -> [N]T { return a }
main :: proc() -> int {
	// A named composite literal has a known type: it must drive the
	// polymorphic inference (T = u8), not its untyped elements (int).
	x := f(P{1, 2, 3, 4})
	if x != (P{1, 2, 3, 4}) { return 1 }
	return 42
}'
build_and_run typeid_constraint_group_pick 42 'package main
nz_slice :: proc($T: typeid/[]$E, n: int) -> (res: T) {
	res = make([]E, n)
	return
}
nz_dyn :: proc($T: typeid/[dynamic]$E, n: int) -> (res: T) {
	res = make([dynamic]E, n)
	return
}
nz_group :: proc {
	nz_slice,
	nz_dyn,
}
pick :: proc($E: typeid, n: int) -> int {
	// [dynamic]E must select the [dynamic] member: a []E value assigned
	// into a dynamic array keeps only data and len (cap and allocator are
	// lost), so later appends overflow the allocation.
	x := nz_group([dynamic]E, n)
	defer delete(x)
	if cap(x) != 1 { return 1 }
	return 0
}
main :: proc() -> int {
	if r := pick(int, 1); r != 0 { return r }
	return 42
}'

llvm_and_run llvm_scalar 29 'package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 10; i += 1 {
		x += i * i
	}
	return x
}'

build_and_run bitops 11 'package main
main :: proc() -> int {
	return (6 & 3) | (8 ~ 1)
}'

build_and_run const_operands 42 'package main
main :: proc() -> int {
	x := u64(0x1234_5678_9ABC_DEF0)
	y := i32(-1234567)
	u := u32(0xDEAD_BEEF)
	all := u64(0xFFFF_FFFF_FFFF_FFFF)
	big := u64(0x7FFF_FFFF)
	c128 := u64(128)
	c255 := u32(255)
	c7 := u32(7)

	// Each immediate-form expression must agree with the same operation
	// through the generic path (constant held in a runtime value).
	if (x + all) != (x + 0xFFFF_FFFF_FFFF_FFFF) { return 1 }
	if (x & 0xFF) != (x & u64(0xFF)) { return 2 }
	if (x | 0x7FFF_FFFF) != (x | big) { return 3 }
	if (x ~ 128) != (x ~ c128) { return 4 }
	if (x * 3) != (x * u64(3)) { return 5 }
	if (x >> 7) != (x >> u64(7)) { return 6 }
	if (x << 9) != (x << u64(9)) { return 7 }
	if (x < 0x7FFF_FFFF) != (x < big) { return 8 }
	if (x >= 128) != (x >= c128) { return 9 }
	if (y + 255) != (y + i32(255)) { return 10 }
	if (y >> 3) != (y >> u32(3)) { return 11 }
	if (u & 255) != (u & c255) { return 12 }
	if (u >> 7) != (u >> c7) { return 13 }
	z := u8(200)
	if (z + 55) != (z + u8(55)) { return 14 }
	if (z >> 3) != (z >> u8(3)) { return 15 }
	return 42
}'

build_and_run unary 5 'package main
main :: proc() -> int {
	return -5 + 10
}'

build_and_run assign 42 'package main
main :: proc() -> int {
	x: int = 7
	x = x * 6
	return x
}'

build_and_run i64_min 0 'package main
main :: proc() -> int {
	return -9223372036854775808
}'

build_and_run comments 7 'package main
// line comment
main :: proc() -> int {
	/* nested /* block */ comment */
	return 0b111
}'

build_and_run dead_after_return 9 'package main
main :: proc() -> int {
	return 9
	x := 100
}'

# Inlining: #force_inline is honored, #force_no_inline is not, and arguments
# with side effects still evaluate exactly once.
build_and_run inline_force 42 'package main
twice :: #force_inline proc(x: int) -> int {
	return x + x
}
main :: proc() -> int {
	return twice(21)
}'

build_and_run inline_side_effect_once 12 'package main
bump :: proc(c: ^int) -> int {
	c^ += 1
	return c^
}
twice :: #force_inline proc(x: int) -> int {
	return x + x
}
main :: proc() -> int {
	n := 0
	r := twice(bump(&n))
	return r + n * 10
}'

build_and_run inline_named_return 7 'package main
add1 :: #force_inline proc(x: int) -> (r: int) {
	r = x + 1
	return
}
main :: proc() -> int {
	return add1(6)
}'

build_and_run inline_no_inline 3 'package main
sub :: #force_no_inline proc(x: int) -> int {
	return x - 1
}
main :: proc() -> int {
	return sub(4)
}'

build_and_run inline_stmt_body 18 'package main
advance :: #force_inline proc(p: ^int) -> int {
	tok := p^
	if tok < 100 {
		p^ += 1
	}
	return tok
}
main :: proc() -> int {
	x := 5
	a := advance(&x)
	b := advance(&x)
	return a + b + x
}'

build_and_run inline_loop_return 100 'package main
first_big :: #force_inline proc(xs: []int) -> int {
	for x in xs {
		if x > 10 {
			return x
		}
	}
	return -1
}
main :: proc() -> int {
	xs := [4]int{1, 2, 100, 4}
	return first_big(xs[:])
}'

build_and_run inline_defer 7 'package main
f :: #force_inline proc(p: ^int) -> int {
	defer p^ += 1
	return p^ * 2
}
main :: proc() -> int {
	x := 2
	r := f(&x)
	return r + x
}'

# Evaluation order around inlined calls: calls in conditions, short-circuit
# left operands and arguments are evaluated once and in order; conditional
# operands and repeated conditions are never evaluated early. (Covers both the
# call fallback and any future hoisting.)
build_and_run inline_eval_order 42 'package main
next_gt :: #force_inline proc(p: ^int, n: int) -> bool {
	v := p^
	p^ += 1
	return v > n
}
always :: #force_inline proc(p: ^int) -> bool {
	p^ += 1
	return true
}
id2 :: #force_inline proc(x: int) -> int {
	y := x * 2
	return y
}
sum3 :: proc(a, b, c: int) -> int {
	return a + b + c
}
step :: #force_inline proc(p: ^int) -> int {
	p^ += 1
	return p^
}
main :: proc() -> int {
	x := 0
	if next_gt(&x, 3) && next_gt(&x, 3) {
		return 1
	}
	if x != 1 {
		return 2
	}
	if next_gt(&x, 0) && next_gt(&x, 0) {
		if x != 3 {
			return 3
		}
	} else {
		return 4
	}
	count := 0
	if false && always(&count) {
		return 5
	}
	if count != 0 {
		return 6
	}
	if sum3(id2(1), 2, 3) != 7 {
		return 8
	}
	i := 0
	iters := 0
	for step(&i) < 3 {
		iters += 1
	}
	if iters != 2 || i != 3 {
		return 9
	}
	return 42
}'

expect_reject undeclared "undeclared identifier" 'package main
main :: proc() -> int {
	return missing
}'

expect_reject syntax "expected an expression" 'package main
main :: proc() -> int {
	x := 1 +
}'

# A `when` body that starts with a file-scope block statement reports an error
# and consumes nothing; without a forward-progress guarantee the statement list
# retried the same token forever (a hang, not an error).
expect_reject when_block_no_progress "You cannot use a block statement in the file scope" 'package e
when i){'

expect_reject when_block_no_progress_nested "You cannot use a block statement in the file scope" 'package e
when true {
{
}
}'

# A foreign block body whose statement consumes nothing (`switch` at file
# scope) used to be retried forever by the block's statement loop.
expect_reject foreign_block_no_progress "You cannot use a switch statement in the file scope" 'package m
foreign{switch'

# A keyed argument whose name and value both failed to parse (`f:s(=`): the
# Field_Value node used to be built from the nil name - a segfault.
expect_reject field_value_nil_name "Expected an expression not =" 'package a
f:s(='

# Past MAX_NESTING_DEPTH the parser must stop descending: reporting the depth
# error but continuing to recurse overflowed the stack on deeply nested input.
deep_nesting_text='package main
main :: proc() { x := '
for ((deep_i = 0; deep_i < 100000; deep_i++)); do deep_nesting_text+='('; done
deep_nesting_text+='1'
for ((deep_i = 0; deep_i < 100000; deep_i++)); do deep_nesting_text+=')'; done
deep_nesting_text+=' }'
expect_reject deep_nesting "Code nested too deeply" "$deep_nesting_text"

expect_reject redeclaration "redeclaration" 'package main
main :: proc() -> int {
	x := 1
	x := 2
	return x
}'

expect_reject missing_return "missing return" 'package main
main :: proc() -> int {
	x := 1
}'

expect_reject bad_return_type "unsupported return type" 'package main
main :: proc() -> f128 {
	return 1
}'

expect_reject out_of_range "out of range" 'package main
main :: proc() -> int {
	return 9223372036854775808
}'


build_and_run if_else 42 'package main
main :: proc() -> int {
	x := 7
	if x == 7 {
		return 42
	} else {
		return 1
	}
}'

build_and_run else_if 2 'package main
main :: proc() -> int {
	x := 15
	if x < 10 {
		return 1
	} else if x < 20 {
		return 2
	} else {
		return 3
	}
}'

build_and_run comparisons 6 'package main
main :: proc() -> int {
	n := 0
	if 1 < 2 { n += 1 }
	if 2 <= 2 { n += 1 }
	if 3 > 2 { n += 1 }
	if 2 >= 2 { n += 1 }
	if 1 != 2 { n += 1 }
	if 2 == 2 { n += 1 }
	return n
}'

build_and_run logic 1 'package main
main :: proc() -> int {
	if !false && (true || false) && !(1 == 2) {
		return 1
	}
	return 0
}'

# A constant zero divisor is a check-time error even in a short-circuited
# branch (the reference checks both operands of && and ||), so the runtime
# short-circuit test uses a non-constant divisor.
build_and_run short_circuit 2 'package main
zero: int
main :: proc() -> int {
	if false && (1 / zero == 0) { return 1 }
	if true || (1 / zero == 0) { return 2 }
	return 3
}'

build_and_run for_sum 55 'package main
main :: proc() -> int {
	sum := 0
	for i := 1; i <= 10; i += 1 {
		sum += i
	}
	return sum
}'

build_and_run while_style_loop 5 'package main
main :: proc() -> int {
	x := 0
	for x < 5 {
		x += 1
	}
	return x
}'

build_and_run break_continue 25 'package main
main :: proc() -> int {
	sum := 0
	for i := 0; i < 100; i += 1 {
		if i >= 10 { break }
		if i % 2 == 0 { continue }
		sum += i
	}
	return sum
}'

build_and_run infinite_loop_break 7 'package main
main :: proc() -> int {
	x := 0
	for {
		x += 1
		if x == 7 { break }
	}
	return x
}'

build_and_run scoped_shadowing 3 'package main
main :: proc() -> int {
	x := 1
	{
		x := 100
		x += 2
	}
	x = x + 2
	return x
}'

build_and_run procedure_call 42 'package main
add :: proc(a, b: int) -> int {
	return a + b
}
main :: proc() -> int {
	return add(20, 22)
}'

build_and_run six_arguments 21 'package main
sum6 :: proc(a, b, c, d, e, f: int) -> int {
	return a + b + c + d + e + f
}
main :: proc() -> int {
	return sum6(1, 2, 3, 4, 5, 6)
}'

build_and_run recursion_factorial 120 'package main
fact :: proc(n: int) -> int {
	if n <= 1 { return 1 }
	return n * fact(n - 1)
}
main :: proc() -> int {
	return fact(5)
}'

build_and_run recursion_fibonacci 55 'package main
fib :: proc(n: int) -> int {
	if n < 2 { return n }
	return fib(n - 1) + fib(n - 2)
}
main :: proc() -> int {
	return fib(10)
}'

build_and_run mutual_recursion 1 'package main
is_even :: proc(n: int) -> bool {
	if n == 0 { return true }
	return is_odd(n - 1)
}
is_odd :: proc(n: int) -> bool {
	if n == 0 { return false }
	return is_even(n - 1)
}
main :: proc() -> int {
	if is_even(10) && !is_even(7) {
		return 1
	}
	return 0
}'

build_and_run nested_calls 9 'package main
add :: proc(a, b: int) -> int { return a + b }
main :: proc() -> int {
	return 1 + add(add(1, 2), add(3, 2))
}'

build_and_run void_call_statement 5 'package main
noop :: proc(x: int) {
	y := x + 1
}
main :: proc() -> int {
	noop(4)
	return 5
}'

build_and_run void_main 0 'package main
main :: proc() {
	x := 5
	if x > 0 {
		return
	}
}'

build_and_run bool_return 1 'package main
check :: proc(x: int) -> bool { return x > 10 }
main :: proc() -> int {
	if check(11) { return 1 }
	return 0
}'

expect_reject if_condition_type "if condition must be 'bool'" 'package main
main :: proc() -> int {
	if 1 { return 1 }
	return 0
}'

expect_reject operator_type "requires 'int' operands" 'package main
main :: proc() -> int {
	x := true + 1
	return 1
}'

expect_reject break_outside "only allowed inside a loop" 'package main
main :: proc() -> int {
	break
	return 1
}'

expect_reject continue_outside "only allowed inside a loop" 'package main
main :: proc() {
	continue
}'

expect_reject unknown_procedure "undeclared procedure" 'package main
main :: proc() -> int {
	return nope(1)
}'

expect_reject wrong_arg_count "expects 2 argument" 'package main
add :: proc(a, b: int) -> int { return a + b }
main :: proc() -> int {
	return add(1)
}'

expect_reject wrong_arg_type "has type bool, expected int" 'package main
add :: proc(a, b: int) -> int { return a + b }
main :: proc() -> int {
	return add(1, true)
}'

expect_reject value_from_void "cannot return a value" 'package main
f :: proc() {
	return 1
}
main :: proc() {
	f()
}'

expect_reject missing_return_value "missing return value" 'package main
f :: proc() -> int {
	return
}
main :: proc() -> int {
	return f()
}'

expect_reject assignment_type "cannot assign value of type bool" 'package main
main :: proc() -> int {
	x := 1
	x = false
	return x
}'

expect_reject missing_return_path "missing return" 'package main
f :: proc(x: int) -> int {
	if x > 0 {
		return 1
	}
}
main :: proc() -> int {
	return f(1)
}'

# A `for {}` loop left through `or_break` is not terminating: the procedure
# still needs a return after it.
expect_reject missing_return_or_break "missing return" 'package main
f :: proc() -> (int, bool) { return 42, false }
g :: proc() -> int {
	for {
		_ = f() or_else (f() or_break)
	}
}
main :: proc() { _ = g() }'

# A trailing call to a `-> !` (never-returning) procedure terminates the
# procedure: no return is required after it. fmt.panicf is declared `-> !`,
# and the call may be spelled through a procedure value.
build_and_run trailing_panicf 42 'package main
import "core:fmt"
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	fmt.panicf("bad %d", x)
}
main :: proc() -> int {
	if f(1) != 10 { return 1 }
	return 42
}'

build_and_run trailing_never_proc 42 'package main
die :: proc() -> ! { panic("boom") }
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	die()
}
main :: proc() -> int {
	if f(1) != 10 { return 1 }
	return 42
}'

build_and_run trailing_never_proc_value 42 'package main
die :: proc() -> ! { panic("boom") }
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	p := die
	p()
}
main :: proc() -> int {
	if f(1) != 10 { return 1 }
	return 42
}'

build_and_run_ssa trailing_never_proc_ssa 42 'package main
die :: proc() -> ! { panic("boom") }
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	die()
}
main :: proc() -> int {
	if f(1) != 10 { return 1 }
	return 42
}'

# The never marker is part of the procedure type identity: `proc()` and
# `proc() -> !` are different types, so neither direction assigns or passes.
expect_reject proc_never_assign_plain "cannot initialize" 'package main
f :: proc() {}
main :: proc() {
	x: proc() -> ! = f
	_ = x
}'

expect_reject proc_plain_assign_never "cannot initialize" 'package main
f :: proc() -> ! { panic("x") }
main :: proc() {
	x: proc() = f
	_ = x
}'

expect_reject proc_never_argument_plain "has type proc" 'package main
f :: proc() {}
take :: proc(p: proc() -> !) {}
main :: proc() { take(f) }'

# ... and the identity holds at runtime as well.
build_and_run proc_never_type_identity 42 'package main
main :: proc() -> int {
	p: proc() -> ! = nil
	q: proc() = nil
	if type_of(p) == type_of(q) { return 1 }
	if type_of(p) != type_of(p) { return 2 }
	return 42
}'

# A trailing call through a value whose DECLARED type is `proc() -> !` (a
# parameter here, the callee is not a direct procedure reference) terminates
# the procedure for the missing-return check.
build_and_run trailing_never_value_param 42 'package main
die :: proc() -> ! { panic("boom") }
check :: proc(x: int, p: proc() -> !) -> int {
	if x == 1 { return 10 }
	p()
}
main :: proc() -> int {
	if check(1, die) != 10 { return 1 }
	return 42
}'

# ... but a plain `proc()` value does not terminate it.
expect_reject missing_return_after_value_call "missing return" 'package main
check :: proc(x: int, p: proc()) -> int {
	if x == 1 { return 10 }
	p()
}
main :: proc() {}'

# The reference's procedure-group overload comparison ignores the diverging
# marker: `proc()` and `proc() -> !` are distinct types, yet a call can never
# tell the two members apart, so the group is rejected as a duplicate.
expect_reject proc_group_never_duplicate "has the same type as another procedure" 'package main
a :: proc() {}
b :: proc() -> ! { panic("x") }
group :: proc{a, b}
main :: proc() { group() }'

# A diverging member against one with results clashes on the results instead.
expect_reject proc_group_never_results "has the same parameters but different results" 'package main
a :: proc() -> int { return 1 }
b :: proc() -> ! { panic("x") }
group :: proc{a, b}
main :: proc() { group() }'

# Same parameters, different result types: also a results clash.
expect_reject proc_group_result_types "has the same parameters but different results" 'package main
a :: proc() -> int { return 1 }
b :: proc() -> bool { return true }
group :: proc{a, b}
main :: proc() { group() }'

# Members a call can tell apart by their parameters stay a valid group.
build_and_run proc_group_distinct_params 42 'package main
a :: proc(x: int) -> int { return x }
b :: proc(x: string) -> int { return len(x) }
group :: proc{a, b}
main :: proc() -> int {
	if group(1) != 1 { return 1 }
	if group("ab") != 2 { return 2 }
	return 42
}'
build_and_run_ssa proc_group_distinct_params 42 'package main
a :: proc(x: int) -> int { return x }
b :: proc(x: string) -> int { return len(x) }
group :: proc{a, b}
main :: proc() -> int {
	if group(1) != 1 { return 1 }
	if group("ab") != 2 { return 2 }
	return 42
}'

# ... but an ordinary call at the end does not terminate the procedure.
expect_reject missing_return_after_normal_call "missing return" 'package main
import "core:fmt"
f :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	}
	fmt.printfln("not diverging %d", x)
}
main :: proc() {}'

build_and_run stack_arguments_eight_ints 36 'package main
sum8 :: proc(a, b, c, d, e, f, g, h: int) -> int { return a + b + c + d + e + f + g + h }
main :: proc() -> int { return sum8(1, 2, 3, 4, 5, 6, 7, 8) }'

build_and_run stack_arguments_with_nested_expr 82 'package main
sum8 :: proc(a, b, c, d, e, f, g, h: int) -> int { return a + b + c + d + e + f + g + h }
main :: proc() -> int { return 10 + sum8(1, 2, 3, 4, 5, 6, 7, 8) * 2 }'

expect_reject bare_expression_statement "expected a statement" 'package main
main :: proc() -> int {
	1 + 2
	return 0
}'


build_and_run_output hello_puts 0 "hello from odinc" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() {
	puts("hello from odinc")
}'

build_and_run_output string_escapes 0 $'line1\nline2\t"q"\\' 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() {
	puts("line1\nline2\t\"q\"\\")
}'

build_and_run_output cstring_roundtrip 0 "len-ok" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
	strlen :: proc(s: cstring) -> int ---
}

main :: proc() {
	s: cstring = "abcdef"
	if strlen(s) == 6 {
		puts("len-ok")
	}
}'

build_and_run_output nil_cstring_len_and_conversion 0 "0 true 0 true" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() {
	s: cstring = nil
	n := len(s)
	str := string(s)
	if n == 0 && len(str) == 0 && str == "" {
		puts("0 true 0 true")
	}
}'

build_and_run cstring_map_nil_key 0 'package main

import "core:os"

main :: proc() {
	m: map[cstring]int
	m[nil] = 7
	v, ok := m[nil]
	if !ok { os.exit(1) }
	if v != 7 { os.exit(2) }
	if _, ok2 := m[cstring("missing")]; ok2 { os.exit(3) }
	k: cstring = nil
	delete_key(&m, k)
	if _, ok3 := m[k]; ok3 { os.exit(4) }
}'

build_and_run_output foreign_strcmp 0 "same" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
	strcmp :: proc(a, b: cstring) -> int ---
}

main :: proc() {
	if strcmp("abc", "abc") == 0 {
		puts("same")
	}
}'

build_and_run_output foreign_exit 7 "" 'package main

foreign import libc "system:c"
foreign libc {
	exit :: proc(code: int) ---
}

main :: proc() -> int {
	exit(7)
	return 0
}'

# An undefined symbol is a link error, not an executable that only fails at
# load time.
expect_reject unresolved_foreign_symbol "undefined reference to 'no_such_function'" 'package main

foreign import libc "system:c"
foreign libc {
	no_such_function :: proc() -> int ---
}

main :: proc() -> int {
	return no_such_function()
}'

# --- @(export) / @(link_name) -------------------------------------------------

# An exported procedure is a linker root: it is emitted even when no Odin code
# calls it. The marker string only exists in the binary if the body was emitted.
build_and_run_with_binary_needle export_uncalled 0 "" "odinc_export_marker_9101" 'package main

@(export)
never_called :: proc() -> cstring {
	return "odinc_export_marker_9101"
}

main :: proc() {}'

build_and_run_with_binary_needle export_link_name 0 "" "odinc_export_marker_9102" 'package main

@(export)
@(link_name="renamed_marker_proc")
never_called :: proc() -> cstring {
	return "odinc_export_marker_9102"
}

main :: proc() {}'

# The body of an exported procedure is checked even though nothing calls it.
expect_reject export_body_checked "undeclared identifier" 'package main

@(export)
bad :: proc() { _ = does_not_exist }

main :: proc() {}'

expect_reject export_foreign "foreign procedure cannot have" 'package main

foreign import libc "system:c"
foreign libc {
	@(export) puts :: proc(s: cstring) -> i32 ---
}

main :: proc() {}'

expect_reject export_no_body "must have a body" 'package main

@(export) nope :: proc() ---

main :: proc() {}'

expect_reject export_duplicate "Non-unique linking name" 'package main

@(export) a :: proc() {}
@(link_name="a") b :: proc() {}

main :: proc() {}'

expect_reject export_main_reserved "reserved for internal use" 'package main

@(export) main :: proc() {}'

expect_reject export_blank "blank identifier" 'package main

@(export) _ :: proc() {}

main :: proc() {}'

expect_reject export_bad_value "Expected either a boolean or no parameter" 'package main

@(export=1) a :: proc() {}

main :: proc() {}'

# `@(export=false)` is not an export: the marker is absent and no symbol is
# published (the build must simply succeed).
build_and_run export_false 0 'package main

@(export=false)
not_exported :: proc() {}

main :: proc() {}'

# A named constant is a valid @(export) value: true exports, and the procedure
# is a root (the marker string proves its body was emitted).
build_and_run_with_binary_needle export_const_true 0 "" "odinc_export_marker_9103" 'package main

FLAG :: true

@(export=FLAG)
never_called :: proc() -> cstring {
	return "odinc_export_marker_9103"
}

main :: proc() {}'

expect_reject export_const_undeclared "not a compile-time constant" 'package main

@(export=NOPE) a :: proc() {}

main :: proc() {}'

expect_reject export_const_non_bool "Expected either a boolean or no parameter" 'package main

S :: "hi"

@(export=S) a :: proc() {}

main :: proc() {}'

expect_reject export_var_thread_local "cannot be thread local" 'package main

@(export) @(thread_local) tls: i32

main :: proc() {}'

expect_reject export_var_const "Unknown attribute element name" 'package main

@(export) C: i32 : 1

main :: proc() {}'

expect_reject export_var_duplicate "Non-unique linking name for variable" 'package main

@(export) d: i32 = 1
@(export) @(link_name="d") d2: i32 = 2

main :: proc() {}'

# An exported procedure and a foreign declaration may share a link name only
# when their signatures agree.
expect_reject export_foreign_clash "Redeclaration of foreign procedure" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

@(export)
@(link_name="puts")
my_puts :: proc "c" (s: cstring, n: int) -> i32 {
	return 0
}

main :: proc() {}'

build_and_run export_foreign_same_signature 0 'package main

foreign import libc "system:c"
foreign libc {
	acos :: proc(x: f64) -> f64 ---
}

@(export)
@(link_name="acos")
my_acos :: proc "c" (x: f64) -> f64 {
	return x
}

main :: proc() {}'


build_and_run const_forward_reference 42 'package main
DOUBLE :: N * 2
N :: 21
main :: proc() -> int { return DOUBLE }'

build_and_run const_loop_and_expr 15 'package main
LIMIT :: 2 + 3
main :: proc() -> int {
	sum := 0
	for i := 0; i < LIMIT; i += 1 { sum += i }
	return sum + LIMIT
}'

build_and_run const_short_circuit 1 'package main
FLAG :: false && (1 / 0 == 0)
main :: proc() -> int {
	if !FLAG { return 1 }
	return 0
}'

build_and_run global_int_mutation 2 'package main
counter: int = 0
bump :: proc() { counter += 1 }
main :: proc() -> int {
	bump()
	bump()
	return counter
}'

build_and_run global_from_const 42 'package main
BASE :: 40
value: int = BASE + 2
main :: proc() -> int { return value }'

build_and_run global_bool_mutation 1 'package main
flag: bool = true
toggle :: proc() { flag = !flag }
main :: proc() -> int {
	if flag { toggle() }
	if flag { return 0 }
	return 1
}'

build_and_run local_shadows_global 6 'package main
x: int = 100
main :: proc() -> int {
	x := 5
	x += 1
	return x
}'

build_and_run_output const_cstring 0 "hi" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
GREETING :: "hi"
main :: proc() { puts(GREETING) }'

build_and_run_output global_cstring_init_and_assign 0 $'initial\nchanged' 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
msg: cstring = "initial"
set_msg :: proc() { msg = "changed" }
main :: proc() {
	puts(msg)
	set_msg()
	puts(msg)
}'

expect_reject duplicate_top_level_name "duplicate top-level name" 'package main
X :: 1
X :: 2
main :: proc() {}'

expect_reject const_cycle "depends on itself" 'package main
A :: B
B :: A
main :: proc() {}'

expect_reject const_div_zero "Division by zero not allowed" 'package main
X :: 1 / 0
main :: proc() {}'

expect_reject nonconstant_global_init "not allowed in constant expressions" 'package main
f :: proc() -> int { return 1 }
x: int = f()
main :: proc() {}'

expect_reject global_type_mismatch "cannot initialize global" 'package main
x: int = true
main :: proc() {}'

expect_reject unsupported_global_type "unsupported global type" 'package main
x: f128 = 1
main :: proc() {}'

expect_reject unknown_const_ident "not a compile-time constant" 'package main
Y :: missing + 1
main :: proc() {}'

# Unused local constants are still resolved in checked procedures (and
# rejected when invalid), matching the oracle.
expect_reject local_const_unused_undeclared "not a compile-time constant" 'package main
f :: proc() -> int {
	e4 :: undeclared_name_5
	return 1
}
main :: proc() { _ = f() }'

expect_reject local_const_unused_div_zero "Division by zero not allowed" 'package main
main :: proc() {
	c :: 1 / 0
	_ = 1
}'

expect_reject local_const_self_cycle "not a compile-time constant" 'package main
main :: proc() {
	c :: c + 1
	_ = 1
}'

expect_reject local_const_instantiated_generic "not a compile-time constant" 'package main
gen :: proc(x: $T) -> int {
	c :: undeclared_xyz
	return 1
}
main :: proc() { _ = gen(1) }'

# Valid unused local constants stay accepted: scalar values, a forward
# reference to a later local constant, type and procedure aliases, and a
# declaration in an inactive when branch.
build_and_run local_const_unused_valid 10 'package main
S :: struct { a: int }
helper :: proc() -> int { return 5 }
main :: proc() -> int {
	a :: b + 1
	b :: 2
	c :: 42
	A :: S
	p :: helper
	when false {
		d :: undeclared_xyz
	}
	_ = A{}
	return a + b + helper()
}'

# A local struct type of an instantiated generic body: a struct literal names
# it like a type position does (the nested generic template is instantiated
# with the in-scope substitutions), including forward references and alias
# chains through other local types.
build_and_run local_struct_literal_in_generic 42 'package main
outer :: proc($T: typeid, x: T) -> int {
	S :: struct { f: proc(v: T) -> T, v: T }
	s := S{v = x}
	s.f = proc(v: T) -> T { return v }
	if s.f(s.v) != x { return 1 }
	A :: S
	a: A
	a.f = s.f
	a.v = s.f(x)
	if a.v != x { return 2 }
	b := B{f = s.f, v = x}
	B :: struct { f: proc(v: T) -> T, v: T }
	if b.f(b.v) != x { return 3 }
	return 42
}
main :: proc() -> int { return outer(int, 7) }'

expect_reject local_struct_literal_in_generic_arity "expects 1 field" 'package main
outer :: proc($T: typeid, x: T) {
	S :: struct { v: T }
	s := S{x, x}
	_ = s
}
main :: proc() { outer(int, 1) }'

# A bare polymorphic name is only in scope after its `$T` declaration point in
# the same signature; the reference reports the earlier use as undeclared.
expect_reject poly_forward_ref_param "Undeclared name: T" 'package main
Box :: struct($T: typeid) { x: T }
f :: proc(x: Box(T), $T: typeid) -> T { return x.x }
main :: proc() { _ = f(Box(int){1}, int) }'

expect_reject poly_forward_ref_array_len "Undeclared name: N" 'package main
f :: proc(x: [N]int, $N: int) -> int { return len(x) }
main :: proc() { _ = f([2]int{1, 2}, 2) }'

# A polymorphic name declared by an enclosing generic stays in scope, and a
# concrete package-scope type of the same name wins over a later `$T`.
build_and_run poly_scope_order 42 'package main
T :: int
outer :: proc($E: typeid) -> int {
	g :: proc(x: E) -> E { return x }
	if g(int(1)) != 1 { return 1 }
	h :: proc(x: T, $T: typeid) -> int { return 1 }
	if h(T(2), int) != 1 { return 2 }
	return 42
}
main :: proc() -> int { return outer(int) }'

# size_of/align_of accept a value expression and use its type: in a local
# constant declaration the reference resolves parameters and package globals
# (local variables stay out of scope for constants).
build_and_run size_of_param_local_const 0 'package main

import "core:os"

f :: proc(x: u16) -> int {
	N :: size_of(x)
	M :: align_of(x)
	A :: [N]u8
	a: A
	if len(a) != 2 { os.exit(1) }
	if M != 2 { os.exit(2) }
	return N
}

main :: proc() {
	if f(1) != 2 { os.exit(3) }
}'

build_and_run size_of_global_local_const 0 'package main

import "core:os"

g: u32
N :: size_of(g)

main :: proc() {
	M :: size_of(g)
	if N != 4 || M != 4 { os.exit(1) }
}'

expect_reject size_of_local_var_const "unknown type 'v' in size_of" 'package main

main :: proc() {
	v: int
	N :: size_of(v)
	_ = N
}'

expect_reject size_of_context_call_const "expects a type name" 'package main

g :: proc() -> int { return 1 }

main :: proc() {
	N :: size_of(g())
	_ = N
}'

build_and_run local_const_forward_nested_proc 0 'package main

import "core:os"

main :: proc() {
	c :: f
	if c() != 7 { os.exit(1) }
	f :: proc() -> int { return 7 }
}'

build_and_run local_const_forward_nested_proc_chain 0 'package main

import "core:os"

main :: proc() {
	c :: f
	d :: c
	if d() != 3 { os.exit(1) }
	f :: proc() -> int { return 3 }
}'

expect_reject offset_of_value_const "unknown type 'v' in offset_of" 'package main

S :: struct { a: u8, b: int }

main :: proc() {
	v: S
	N :: offset_of(v, b)
	_ = N
}'

expect_reject assign_global_type "cannot assign value of type bool to target of type int" 'package main
g: int = 0
main :: proc() {
	g = true
}'


build_and_run pointer_local 42 'package main
main :: proc() -> int {
	x := 40
	p := &x
	p^ += 2
	return x
}'

build_and_run pointer_to_global 42 'package main
g: int = 5
main :: proc() -> int {
	p := &g
	p^ = 42
	return g
}'

build_and_run pointer_params_and_returns 42 'package main
set :: proc(p: ^int, v: int) { p^ = v }
get :: proc(p: ^int) -> int { return p^ }
main :: proc() -> int {
	x := 0
	set(&x, 42)
	return get(&x)
}'

build_and_run pointer_to_pointer 42 'package main
main :: proc() -> int {
	x := 0
	p := &x
	pp := &p
	pp^^ = 42
	return x
}'

build_and_run address_of_deref 42 'package main
main :: proc() -> int {
	x := 1
	p := &x
	q := &p^
	q^ = 42
	return x
}'

build_and_run pointer_equality 1 'package main
main :: proc() -> int {
	x := 0
	p := &x
	q := p
	if p == q { return 1 }
	return 0
}'

build_and_run pointer_bool 1 'package main
main :: proc() -> int {
	b := true
	pb := &b
	pb^ = false
	if !b { return 1 }
	return 0
}'

build_and_run pointer_typed_local 42 'package main
main :: proc() -> int {
	x := 42
	p: ^int = &x
	return p^
}'

build_and_run pointer_in_loop 10 'package main
main :: proc() -> int {
	x := 0
	p := &x
	for p^ < 10 {
		p^ += 1
	}
	return x
}'

expect_reject address_of_rvalue "Cannot take the pointer address" 'package main
main :: proc() -> int {
	p := &1
	return 0
}'

expect_reject deref_non_pointer "cannot dereference" 'package main
main :: proc() -> int {
	x := 1
	return x^
}'

expect_reject deref_assign_type "cannot assign value of type bool to target of type int" 'package main
main :: proc() -> int {
	x := 1
	p := &x
	p^ = true
	return 0
}'

expect_reject pointer_arithmetic_type "requires 'int' operands" 'package main
main :: proc() -> int {
	x := 0
	p := &x
	q := p + 1
	return 0
}'

expect_reject unsupported_pointer_base "unsupported local type" 'package main
main :: proc() -> int {
	x := 1
	p: ^f128 = &x
	return 0
}'

build_and_run pointer_global_init 42 'package main
p: ^int = &g
g: int = 5
main :: proc() -> int {
	p^ = 42
	return g
}'

build_and_run pointer_aggregate_globals 42 'package main
g: int = 1
P :: struct { p: ^int, n: int }
gp: P = P{&g, 7}
arr: [3]int = [3]int{10, 20, 30}
pe: ^int = &arr[1]
main :: proc() -> int {
	gp.p^ = 41
	g += 1
	if g != 42 || gp.n != 7 { return 1 }
	if pe^ != 20 || arr[0] != 10 { return 2 }
	return 42
}'

build_and_run slice_globals 42 'package main
a: [4]int = [4]int{10, 20, 30, 40}
s: []int = a[1:3]
s2 := a[:]
G :: struct { vals: []int }
gs: G = G{a[2:]}
main :: proc() -> int {
	if len(s) != 2 || s[0] != 20 || s[1] != 30 { return 1 }
	s[0] = 21
	if a[1] != 21 { return 2 }
	if len(s2) != 4 || s2[3] != 40 { return 3 }
	if len(gs.vals) != 2 || gs.vals[1] != 40 { return 4 }
	return 42
}'

build_and_run len_unsized_global_array 42 'package main
g := [?]int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12}
main :: proc() -> int {
	if len(g) != 12 { return 1 }
	if len(g)/3 != 4 { return 2 }
	n := len(g)/4
	if n != 3 { return 3 }
	if len(g) - 3 != 9 { return 4 }
	if len(g) + 3 != 15 { return 5 }
	return 42
}'

build_and_run_output aggregate_string_globals 0 $'hi\nb' 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
P :: struct { name: string, id: int }
G: P = P{"hi", 42}
A: [2]cstring = [2]cstring{"a", "b"}
main :: proc() {
	puts(cstring(G.name))
	puts(A[1])
}'


build_and_run struct_literal_fields 42 'package main
Point :: struct { x: int, y: int }
main :: proc() -> int {
	p := Point{40, 2}
	return p.x + p.y
}'

build_and_run struct_field_mutation 22 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	p := Point{1, 2}
	p.x += 10
	p.y = p.x * 2
	return p.y
}'

build_and_run struct_pointer_fields 42 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	p := Point{5, 6}
	q := &p
	q.x = 40
	q.x += 2
	return p.x
}'

build_and_run struct_pointer_parameter 42 'package main
Point :: struct { x, y: int }
sum :: proc(p: ^Point) -> int { return p.x + p.y }
main :: proc() -> int {
	p := Point{20, 22}
	return sum(&p)
}'

build_and_run nested_struct_fields 21 'package main
Point :: struct { x, y: int }
Line :: struct { a: Point, b: Point }
main :: proc() -> int {
	l := Line{Point{1, 2}, Point{10, 20}}
	return l.a.x + l.b.y
}'

build_and_run struct_copy_is_independent 101 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	p := Point{1, 2}
	q := p
	q.x = 100
	return p.x + q.x
}'

build_and_run struct_forward_by_value 42 'package main
A :: struct { b: B }
B :: struct { x: int }
main :: proc() -> int {
	v := A{B{42}}
	return v.b.x
}'

build_and_run struct_mixed_bool_fields 42 'package main
S :: struct { a: bool, x: int, b: bool }
main :: proc() -> int {
	s := S{true, 42, false}
	if s.a && !s.b { return s.x }
	return 0
}'

build_and_run struct_field_address 42 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	p := Point{1, 2}
	px := &p.x
	px^ = 42
	return p.x
}'

build_and_run struct_nested_field_and_array 42 'package main
Inner :: struct { x: int }
Outer :: struct { inner: Inner, arr: [2]int }
main :: proc() -> int {
	o := Outer{Inner{40}, [2]int{1, 2}}
	o.arr[1] = 2
	return o.inner.x + o.arr[1]
}'

build_and_run pointer_chain_field 42 'package main
Inner :: struct { x: int }
Outer :: struct { inner: Inner }
main :: proc() -> int {
	o := Outer{Inner{40}}
	p := &o
	p.inner.x += 2
	return o.inner.x
}'

build_and_run struct_literal_field_rvalue 42 'package main
P :: struct { x, y: int }
main :: proc() -> int {
	return P{40, 2}.x + P{0, 2}.y
}'

build_and_run array_literal_index 42 'package main
main :: proc() -> int {
	a := [3]int{10, 20, 12}
	return a[0] + a[1] + a[2]
}'

build_and_run array_len_loop_sum 15 'package main
main :: proc() -> int {
	a := [5]int{1, 2, 3, 4, 5}
	sum := 0
	for i := 0; i < len(a); i += 1 {
		sum += a[i]
	}
	return sum
}'

build_and_run array_dynamic_index 43 'package main
main :: proc() -> int {
	a := [4]int{10, 20, 30, 40}
	i := 1
	i += 2
	return a[i] + 3
}'

build_and_run array_copy_is_independent 1 'package main
main :: proc() -> int {
	a := [2]int{1, 2}
	b := a
	b[0] = 40
	if a[0] == 1 && b[0] == 40 { return 1 }
	return 0
}'

build_and_run array_element_address 42 'package main
main :: proc() -> int {
	a := [2]int{1, 2}
	pe := &a[1]
	pe^ = 42
	return a[1]
}'

build_and_run array_of_structs 42 'package main
Point :: struct { x, y: int }
main :: proc() -> int {
	a := [2]Point{Point{1, 1}, Point{2, 2}}
	a[0].x = 40
	p := &a[1]
	p.y = 2
	return a[0].x + a[1].y
}'

build_and_run nested_arrays 31 'package main
main :: proc() -> int {
	m := [2][2]int{[2]int{1, 2}, [2]int{10, 20}}
	return m[0][0] + m[1][0] + m[1][1]
}'

build_and_run array_of_bools 2 'package main
main :: proc() -> int {
	a := [3]bool{true, false, true}
	n := 0
	if a[0] { n += 1 }
	if a[1] { n += 1 }
	if a[2] { n += 1 }
	return n
}'

build_and_run array_rvalue_index 12 'package main
main :: proc() -> int {
	return [3]int{10, 20, 12}[2]
}'

expect_reject unknown_struct_type "unknown struct type" 'package main
main :: proc() { x := Nope{1, 2} }'

expect_reject struct_field_count "expects 2 field" 'package main
P :: struct { x, y: int }
main :: proc() { p := P{1} }'

expect_reject struct_field_type "field 1 of struct" 'package main
P :: struct { x: int, y: bool }
main :: proc() { p := P{true, 2} }'

expect_reject struct_no_field "has no field" 'package main
P :: struct { x: int }
main :: proc() { p := P{1}; x := p.y }'

expect_reject field_access_non_struct "field access requires a struct or pointer" 'package main
main :: proc() { x := 1; y := x.a }'

expect_reject index_non_array "indexing requires an array" 'package main
main :: proc() { x := 1; y := x[0] }'

expect_reject array_index_non_int "array index must be 'int'" 'package main
main :: proc() { a := [2]int{1, 2}; y := a[true] }'

expect_reject array_literal_count "expects 3 element" 'package main
main :: proc() { a := [3]int{1, 2} }'

expect_reject array_literal_element_type "array element 2 has type bool" 'package main
main :: proc() { a := [2]int{1, true} }'

build_and_run aggregate_globals 3 "package main
P :: struct { x, y: int }
G: P = P{40, 2}
A: [3]int = [3]int{1, 2, 3}
H := [2]u8{'h', 'i'}
main :: proc() -> int {
	G.x += 1
	A[2] = 4
	if G.x != 41 || G.y != 2 { return 1 }
	if A[0] + A[1] + A[2] != 7 { return 2 }
	if H[0] == 'h' && H[1] == 'i' { return 3 }
	return 0
}"

build_and_run aggregate_nested_global 9 'package main
E :: struct { a: [2]int, b: [2]int }
G: E = E{[2]int{1, 2}, [2]int{3, 4}}
main :: proc() -> int {
	G.a[1] = 5
	return G.a[1] + G.b[1]
}'

build_and_run aggregate_bool_global 42 'package main
P :: struct { f: bool, x: int }
G: P = P{true, 41}
main :: proc() -> int {
	if G.f { G.x += 1 }
	return G.x
}'

build_and_run aggregate_params_and_returns 6 'package main
P :: struct { x, y: int }
addp :: proc(p: P) -> P {
	p.x += 1
	return P{p.x + p.y, p.y}
}
modify :: proc(p: P) { p.x = 999 }
sumarr :: proc(a: [2]int) -> int { return a[0] + a[1] }
mkarr :: proc(x: int) -> [2]int { return [2]int{x, x + 1} }
main :: proc() -> int {
	p := P{40, 2}
	q := addp(p)
	if p.x != 40 || p.y != 2 { return 1 }
	if q.x != 43 || q.y != 2 { return 2 }
	modify(p)
	if p.x != 40 { return 3 }
	a := [2]int{10, 32}
	if sumarr(a) != 42 { return 4 }
	b := mkarr(20)
	if b[0] != 20 || b[1] != 21 { return 5 }
	return 6
}'

# Aggregates passed and returned BY VALUE through the Odin calling convention:
# mixed integer/SSE structs of 4, 8, 12, 16 and 40 bytes, an all-float struct,
# a nested struct, a raw union, an f16 + i128 + pointer struct, fixed arrays of
# structs, distinct types, multiple returns mixing aggregates and scalars, proc
# values, polymorphic procs and a named result mutated by defer. Every check
# returns a distinct nonzero code, and the SSA twin runs the same program
# through -backend:ssa.
aggregate_abi_by_value_src='package main
S_mix :: struct { a: i32, b: f32 }
S_two :: struct { a: i64, b: f64 }
S_pad :: struct { a: i8, b: i64 }
S_f4  :: struct { a, b, c, d: f32 }
S_arr :: struct { v: [3]i16, c: u8 }
S_big :: struct { a: [5]i64 }
S_nest :: struct { inner: S_mix, z: f64 }
U :: struct #raw_union { x: u32, y: [4]u8 }
S_uni :: struct { u: U, t: i8 }
S_wide :: struct { w: i128, h: f16, ok: bool, p: ^u32 }
D :: distinct S_two
A :: [3]S_mix
POOL: [4]u32 = {7, 11, 13, 17}
id_mix :: proc(x: S_mix) -> S_mix { return x }
mut_mix :: proc(x: S_mix) -> S_mix { y := x; y.a += 5; y.b *= 2; return y }
pair_two :: proc(a, b: S_two) -> (S_two, S_two) { return b, a }
mixret :: proc(a: S_mix, n: u64, b: S_pad) -> (u64, S_pad, S_mix, bool) {
	p := b
	p.b = p.b + i64(n)
	return n ~ 0x9e37, p, mut_mix(a), (n & 1) != 0
}
def_mix :: proc(x: S_mix) -> (r: S_mix) { r = x; defer r.a += 1; return }
poly_id :: proc(x: $X) -> X { return x }
poly_swap :: proc(a: $P, b: $Q) -> (Q, P) { return b, a }
id_arr :: proc(x: A) -> A { return x }
id_nest :: proc(x: S_nest) -> S_nest { return x }
id_wide :: proc(x: S_wide) -> S_wide { return x }
id_big :: proc(x: S_big) -> S_big { return x }
id_uni :: proc(x: S_uni) -> S_uni { return x }
id_D :: proc(x: D) -> D { return x }
id_f4 :: proc(x: S_f4) -> S_f4 { return x }
main :: proc() -> int {
	m := S_mix{a = -7, b = 1.5}
	if id_mix(m) != m { return 1 }
	pv := id_mix
	if pv(m) != m { return 2 }
	if mut_mix(m) != (S_mix{a = -2, b = 3.0}) { return 3 }
	t := S_two{a = 0x1122334455667788, b = 2.5}
	x, y := pair_two(t, S_two{a = -1, b = -0.5})
	if x != (S_two{a = -1, b = -0.5}) || y != t { return 4 }
	n, pad, mm, ok := mixret(m, 9, S_pad{a = -3, b = 0x100000002})
	if n != (9 ~ 0x9e37) || !ok { return 5 }
	if pad != (S_pad{a = -3, b = 0x100000002 + 9}) { return 6 }
	if mm != mut_mix(m) { return 7 }
	if poly_id(m) != m { return 8 }
	pa, pb := poly_swap(m, t)
	if pa != t || pb != m { return 9 }
	// a defer mutates the named result local, never the value that is returned
	if def_mix(m) != (S_mix{a = m.a, b = m.b}) { return 10 }
	arr := A{m, mut_mix(m), S_mix{a = 1, b = -0.5}}
	if id_arr(arr) != arr { return 11 }
	nst := S_nest{inner = m, z = -0.25}
	if id_nest(nst) != nst { return 12 }
	w := S_wide{w = 0x112233445566778899aabbccddeeff00, h = f16(2.5), ok = true, p = &POOL[1]}
	w2 := id_wide(w)
	if w2.w != w.w || w2.h != w.h || !w2.ok || w2.p != w.p || w2.p^ != 11 { return 13 }
	big := S_big{a = [5]i64{1, 2, 3, 4, 5}}
	if id_big(big) != big { return 14 }
	uni := S_uni{u = U{y = [4]u8{1, 2, 3, 4}}, t = -1}
	u2 := id_uni(uni)
	if u2.u.y != ([4]u8{1, 2, 3, 4}) || u2.t != -1 { return 15 }
	f4 := S_f4{a = 1.5, b = -2.25, c = 3.75, d = -4.5}
	if id_f4(f4) != f4 { return 16 }
	d := D(t)
	if S_two(id_D(d)) != t { return 17 }
	if id_mix(S_mix{a = 3, b = -1.5}) != (S_mix{a = 3, b = -1.5}) { return 18 }
	return 0
}'
build_and_run aggregate_abi_by_value 0 "$aggregate_abi_by_value_src"
build_and_run_ssa aggregate_abi_by_value 0 "$aggregate_abi_by_value_src"

# The named aggregate result is fixed at the return statement: a defer may
# mutate the local (and the multi-result buffer path syncs it back so defers
# can read it) but the value that is returned is the one from before the
# defers. The SSA lowering used to return the post-defer slot for
# register-class aggregates.
named_aggregate_result_defer_src='package main
S :: struct { a: i32, b: i64 }
f :: proc(x: S) -> (r: S) {
	r = x
	defer r.a += 1
	return
}
g :: proc(x: S) -> (r: S) {
	r = x
	defer r.a += 1
	return r
}
h :: proc() -> S {
	x := S{a = 5, b = 6}
	defer x.a += 1
	return x
}
main :: proc() -> int {
	m := S{a = 1, b = 2}
	if f(m) != m { return 1 }
	if g(m) != m { return 2 }
	if h() != (S{a = 5, b = 6}) { return 3 }
	return 4
}'
build_and_run named_aggregate_result_defer 4 "$named_aggregate_result_defer_src"
build_and_run_ssa named_aggregate_result_defer 4 "$named_aggregate_result_defer_src"

# A spread multi-return call as another call's argument is desugared into one
# statement per bound result, all sharing the call node: the call must run
# exactly once (the direct emitter's get_multi_call_buffer discipline). The
# SSA lowering cleared its multi-result buffer cache at every statement
# boundary, so the second extract re-evaluated the call - a doubled file read
# in `io.read_full` through a Limited_Reader, or a doubled side effect here.
# The defer replay still re-evaluates its own calls: each exit path lowers the
# deferred body again and must not read a buffer cached by another path.
spread_multi_call_once_src='package main
count: int
total: int
pair :: proc() -> (int, int) {
	count += 1
	return 10, 20
}
combine :: proc(a, b: int) -> int { return a*100 + b }
bump :: proc(p: []byte) -> (n: int, err: bool) {
	for v, i in p { p[i] = v + 1 }
	return len(p), false
}
convert :: proc(n: int, err: bool) -> (i64, bool) { return i64(n), err }
via_convert :: proc(p: []byte) -> (n: i64, err: bool) {
	q := p[0:3]
	n, err = convert(bump(q))
	return
}
defer_case :: proc(flag: bool) -> int {
	defer {
		v := combine(pair())
		total += v
	}
	if flag { return 1 }
	return 2
}
main :: proc() -> int {
	count = 0
	if combine(pair()) != 1020 { return 1 }
	if count != 1 { return 2 }
	a := [5]u8{1, 2, 3, 4, 5}
	n, err := via_convert(a[:])
	if n != 3 || err { return 3 }
	if a[0] != 2 || a[1] != 3 || a[2] != 4 { return 4 }
	if a[3] != 4 || a[4] != 5 { return 5 }
	count = 0
	total = 0
	defer_case(true)
	defer_case(false)
	if count != 2 { return 6 }
	if total != 2040 { return 7 }
	return 42
}'
build_and_run spread_multi_call_once 42 "$spread_multi_call_once_src"
build_and_run_ssa spread_multi_call_once 42 "$spread_multi_call_once_src"

build_and_run aggregate_param_two_structures 3 'package main
P :: struct { x, y: int }
big :: proc(p: P, q: P) -> int { return p.x + q.y }
main :: proc() -> int {
	p := P{1, 2}
	return big(p, p)
}'

build_and_run aggregate_mixed_string_args 7 'package main
P :: struct { x, y: int }
mix :: proc(p: P, s: string, n: int) -> int {
	return p.x + p.y + len(s) + n
}
main :: proc() -> int {
	p := P{10, 20}
	if mix(p, "abc", 9) == 42 { return 7 }
	return 0
}'

build_and_run aggregate_small_u8_struct 12 "package main
U :: struct { c: u8 }
f :: proc(u: U) -> U { return u }
main :: proc() -> int {
	u := U{'z'}
	v := f(u)
	if v.c == 'z' { return 12 }
	return 0
}"

build_and_run aggregate_nine_byte_struct 8 "package main
S :: struct { a: u8, b: u8, c: u8, d: u8, e: u8, f: u8, g: u8, h: u8, i: u8 }
f :: proc(s: S) -> u8 { return s.i }
main :: proc() -> int {
	s := S{'a', 'b', 'c', 'd', 'e', 'f', 'g', 'h', 'z'}
	if f(s) == 'z' { return 8 }
	return 0
}"

build_and_run aggregate_large_param_and_return 34 'package main
P :: struct { a, b, c: int }
mk :: proc(x: int) -> P { return P{x, x + 1, x + 2} }
sum :: proc(p: P) -> int { return p.a + p.b + p.c }
main :: proc() -> int {
	p := mk(10)
	q := p
	q.a = 100
	if p.a != 10 { return 1 }
	return sum(p) + (p.b - p.a)
}'

build_and_run aggregate_large_return_field 14 'package main
P :: struct { a, b, c: int }
mk :: proc(x: int) -> P { return P{x, x + 1, x + 2} }
main :: proc() -> int {
	return mk(10).b + [3]int{1, 2, 3}[2]
}'

build_and_run aggregate_large_param_copy 3 'package main
P :: struct { a, b, c: int }
mod :: proc(p: P) -> int { p.a = 999; return p.b }
main :: proc() -> int {
	p := P{1, 2, 3}
	if mod(p) != 2 { return 1 }
	if p.a != 1 { return 2 }
	return 3
}'

build_and_run aggregate_large_array_stack 42 'package main
sum5 :: proc(a: [5]int) -> int {
	return a[0] + a[1] + a[2] + a[3] + a[4]
}
mk5 :: proc() -> [5]int { return [5]int{1, 2, 3, 4, 30} }
main :: proc() -> int {
	return sum5(mk5()) + 2
}'

build_and_run aggregate_does_not_split_registers 42 'package main
P :: struct { x, y: int }
f :: proc(a, b, c, d, e: int, p: P) -> int {
	return a + b + c + d + e + p.x + p.y
}
main :: proc() -> int { return f(1, 2, 3, 4, 5, P{20, 7}) }'

# An over-aligned local realigns rbp down, so the frame reservation must include
# the alignment slack or late temps (staged by-value arguments) fall below rsp and
# self-overlap on the copy into the outgoing argument area. rbp % 64 at `work`
# varies with the call path and ASLR, so call it through 8 wrappers whose frame
# sizes differ by 16: together they cover every residue, making the corruption
# deterministic instead of rare.
build_and_run aligned_frame_staged_struct_arg 42 'package main
Aligned :: struct #align(64) { v: [8]u64 }
Big :: struct { a, b, c, d: u64 }
bad: int
check :: proc(x: Big) {
	if x.a != 0x11111111 || x.b != 0x22222222 || x.c != 0x33333333 || x.d != 0x44444444 {
		bad += 1
	}
}
work :: proc() {
	al: Aligned
	al.v[0] = 1
	x := Big{0x11111111, 0x22222222, 0x33333333, 0x44444444}
	defer check(x)
}
w0 :: proc() { work() }
w1 :: proc() { p: [1]u64; p[0] = 1; work() }
w2 :: proc() { p: [2]u64; p[0] = 1; work() }
w3 :: proc() { p: [3]u64; p[0] = 1; work() }
w4 :: proc() { p: [4]u64; p[0] = 1; work() }
w5 :: proc() { p: [5]u64; p[0] = 1; work() }
w6 :: proc() { p: [6]u64; p[0] = 1; work() }
w7 :: proc() { p: [7]u64; p[0] = 1; work() }
main :: proc() -> int {
	w0(); w1(); w2(); w3(); w4(); w5(); w6(); w7()
	return 1 if bad != 0 else 42
}'

# @(align=N) on a local declaration raises its stack slot's alignment (the
# slot is addressed at its top, so the end of the slot is aligned too), and
# the frame pointer is realigned for it. The expression may use poly params.
build_and_run local_align_attribute 0 'package main
Big :: struct { a, b, c, d: int, tag: u8 }
make_big :: #force_no_inline proc(n: int) -> Big { return {n, n+1, n+2, n+3, u8(n)} }
generic_local :: proc($T: typeid) -> uintptr {
	@(align=max(64, align_of(T))) x: T
	return uintptr(&x)
}
main :: proc() -> int {
	@(align=64) z := make_big(7)
	if uintptr(&z) % 64 != 0 { return 1 }
	if z != make_big(7) { return 2 }
	@(align=512) w: int
	if uintptr(&w) % 512 != 0 { return 3 }
	@(align=64) a1, b1 := 1, 2
	if uintptr(&a1) % 64 != 0 || uintptr(&b1) % 64 != 0 { return 4 }
	if a1 != 1 || b1 != 2 { return 5 }
	if generic_local(u8) % 64 != 0 { return 6 }
	if generic_local(#simd[32]f32) % 128 != 0 { return 7 }
	return 0
}'

# @(align=N) also applies to package-level variables, @(thread_local) globals,
# and @(static)/@(thread_local) locals (whose storage is a backing global): the
# global's storage alignment is the type's raised by the attribute, and the
# linker places each section base accordingly.
build_and_run global_align_attribute 0 'package main
@(align=4096) g_page: int
@(align=128) g_a: int
@(align=64) g_init := [4]int{1, 2, 3, 4}
@(align=32, thread_local) g_tls: int
@(rodata, align=1024) g_ro: int = 9
aligned :: proc(p: rawptr, n: uintptr) -> bool { return uintptr(p) % n == 0 }
main :: proc() -> int {
	if !aligned(&g_page, 4096) { return 1 }
	if !aligned(&g_a, 128) { return 2 }
	if !aligned(&g_init, 64) || g_init[2] != 3 { return 3 }
	if !aligned(&g_tls, 32) { return 4 }
	if !aligned(&g_ro, 1024) || g_ro != 9 { return 8 }
	@(static, align=256) s: int
	if !aligned(&s, 256) { return 5 }
	@(thread_local, align=128) tl: int
	if !aligned(&tl, 128) { return 6 }
	return 0
}'

# An @(align=N) that is not a power of two is rejected (the reference does the
# same), for globals and locals alike.
expect_reject global_align_not_power_of_two "must be a power of 2" 'package main
@(align=3) g: int
main :: proc() { _ = g }'
expect_reject local_align_not_power_of_two "must be a power of 2" 'package main
main :: proc() {
	@(align=3) x: int
	_ = x
}'

# The SSA backend's frame allocator reads the alloca alignment, so an
# @(align=N) local is honored there too (the direct emitter has its own slot
# layout).
build_and_run_ssa local_align_attribute_ssa 0 'package main
generic_local :: proc($T: typeid) -> uintptr {
	@(align=max(64, align_of(T))) x: T
	return uintptr(&x)
}
main :: proc() -> int {
	@(align=512) w: int
	if uintptr(&w) % 512 != 0 { return 1 }
	@(align=64) a1, b1 := 1, 2
	if uintptr(&a1) % 64 != 0 || uintptr(&b1) % 64 != 0 { return 2 }
	if generic_local(u8) % 64 != 0 { return 3 }
	if generic_local(#simd[32]f32) % 128 != 0 { return 4 }
	return 0
}'

build_and_run ternary_typed_branch_keeps_type 42 'package main
main :: proc() -> int {
	p: [dynamic]u8
	defer delete(p)
	append(&p, u8(1) if true else 0)
	append(&p, u8(2) if false else 0)
	if len(p) != 2 || p[0] != 1 || p[1] != 0 { return 1 }
	return 42
}'

build_and_run aggregate_between_register_args 20 'package main
P :: struct { a, b, c: int }
f :: proc(x: int, p: P, y: int) -> int { return x + p.a + p.b + p.c + y }
main :: proc() -> int { return f(10, P{1, 2, 3}, 4) }'

build_and_run aggregate_sret_with_registers 54 'package main
P :: struct { a, b, c: int }
f :: proc(a, b, c, d, e, f: int, p: P) -> int {
	return a + b + c + d + e + f + p.a + p.b + p.c
}
main :: proc() -> int { return f(1, 2, 3, 4, 5, 6, P{10, 11, 12}) }'

build_and_run string_falls_back_to_stack 20 'package main
f :: proc(a, b, c, d, e: int, s: string) -> int {
	return a + b + c + d + e + len(s)
}
main :: proc() -> int { return f(1, 2, 3, 4, 5, "hello") }'

expect_reject recursive_struct_by_value "contains itself by value" 'package main
Node :: struct { next: Node }
main :: proc() {}'

# A struct cycle hidden behind a generic instantiation is still a cycle: the
# instantiated field type is not visible in the type expression.
expect_reject recursive_struct_through_generic "contains itself by value" 'package main
Wrapper :: struct(T: typeid) { value: T }
A :: struct { value: Wrapper(B) }
B :: struct { value: A }
main :: proc() {}'

expect_reject struct_duplicate_field "duplicate field" 'package main
P :: struct { x: int, x: int }
main :: proc() {}'

expect_reject struct_using_promoted_redeclared "Redeclaration of 'x' in this scope" 'package main
A :: struct { x: int }
B :: struct { using a: A, x: int }
main :: proc() {}'

expect_reject struct_using_promoted_collision "is already declared in" 'package main
A :: struct { x: int }
B :: struct { x: int, using a: A }
main :: proc() {}'

# The same foreign symbol declared twice must agree on its procedure type ...
expect_reject foreign_redeclaration_mismatch "Redeclaration of foreign procedure" 'package main
foreign import libc "system:c"
foreign libc {
	@(link_name="puts") puts_a :: proc(s: cstring) -> i32 ---
	@(link_name="puts") puts_b :: proc(x: int) -> i32 ---
}
main :: proc() {}'

# ... while identical redeclarations are allowed (and link once).
build_and_run foreign_redeclaration_same 42 'package main
foreign import libc "system:c"
foreign libc {
	@(link_name="puts") puts_a :: proc(s: cstring) -> i32 ---
	@(link_name="puts") puts_b :: proc(s: cstring) -> i32 ---
}
main :: proc() -> int {
	puts_b("foreign redecl ok")
	return 42
}'

expect_reject len_non_container "'len' is only supported for arrays, strings, slices, and cstrings" 'package main
main :: proc() { x := len(1) }'


static_build_without_tools
dynamic_build_without_tools
export_c_callback
export_c_data
tlsdesc_archive_member
com_convention_callback
foreign_multi_return
f16_c_abi
foreign_aggregate_abi
f16_runtime_helpers
abi_stack_layout
abi_vector_packing
bit_field_c_abi
build_and_run field_align_layout 42 'package main
S1 :: struct #min_field_align(16) { a: i8, b: i32 }
S2 :: struct #max_field_align(2) { a: i8, b: i32, c: i64 }
S3 :: struct #align(32) #min_field_align(16) { a: i8, b: i32 }
S4 :: struct #min_field_align(8) { a: i8, arr: [3]i16 }
S5 :: struct #min_field_align(16) { }
R1 :: struct #raw_union #min_field_align(16) { a: i8, b: i32 }
G1 :: struct($T: typeid) #min_field_align(16) { a: T, b: i32 }
main :: proc() -> int {
	if size_of(S1) != 32 || align_of(S1) != 16 { return 1 }
	if size_of(S2) != 14 || align_of(S2) != 2 { return 2 }
	if size_of(S3) != 32 || align_of(S3) != 32 { return 3 }
	if size_of(S4) != 16 || align_of(S4) != 8 { return 4 }
	if size_of(S5) != 0 || align_of(S5) != 16 { return 5 }
	if size_of(R1) != 16 || align_of(R1) != 16 { return 6 }
	if size_of(G1(i64)) != 32 || align_of(G1(i64)) != 16 { return 7 }
	s: S1
	if int(uintptr(&s.b) - uintptr(&s)) != 16 { return 8 }
	return 42
}'

expect_reject field_align_min_gt_max "#min_field_align(16) is defined to be greater than #max_field_align(4)" 'package main
A :: struct #min_field_align(16) #max_field_align(4) { a: i8 }
main :: proc() {}'

expect_reject field_align_below_min "#align(1) is defined to be less than #min_field_align(16)" 'package main
B :: struct #align(1) #min_field_align(16) { a: i8 }
main :: proc() {}'

expect_reject field_align_above_max "#align(32) is defined to be greater than #max_field_align(2)" 'package main
E :: struct #align(32) #max_field_align(2) { a: i8 }
main :: proc() {}'

expect_reject field_align_min_pow2 "#min_field_align must be a power of 2, got 3" 'package main
C :: struct #min_field_align(3) { a: i8 }
main :: proc() {}'

expect_reject field_align_max_pow2 "#max_field_align must be a power of 2, got 0" 'package main
D :: struct #max_field_align(0) { a: i8 }
main :: proc() {}'

expect_reject field_align_packed_min "'#min_field_align' cannot be applied with '#packed'" 'package main
F :: struct #packed #min_field_align(16) { a: i8, b: i32 }
main :: proc() {}'

build_and_run bit_field_layout_and_access 42 'package main
BF :: bit_field u32 { a: u32 | 3, b: i32 | 5, c: u8 | 4 }
BF64 :: bit_field u64 { lo: u32 | 20, mid: u32 | 17, hi: u8 | 8 }
main :: proc() -> int {
	if size_of(BF) != 4 || align_of(BF) != 4 { return 1 }
	s: BF
	s.a = 7
	s.b = -3
	s.c = 15
	if s.a != 7 { return 2 }
	if s.b != -3 { return 3 }
	if s.c != 15 { return 4 }
	s.c = 0
	if s.b != -3 { return 5 }  // neighbouring field preserved
	if s.a != 7 { return 6 }
	w: BF64
	w.lo = 0xABCDE   // 20 bits
	w.mid = 0x12345  // crosses bytes 2..5
	w.hi = 0x5A
	if w.lo != 0xABCDE { return 7 }
	if w.mid != 0x12345 { return 8 }
	if w.hi != 0x5A { return 9 }
	w.hi = 0
	if w.mid != 0x12345 { return 10 }
	w.mid = 1
	if w.hi != 0 { return 11 }
	if w.lo != 0xABCDE { return 12 }
	s.c = 10
	s.c += 5
	if s.c != 15 { return 13 }
	s.b = 10
	s.b -= 5
	if s.b != 5 { return 14 }
	p := &s
	p.a = 3
	if s.a != 3 { return 15 }
	arr: [3]BF
	arr[1].b = 12
	if arr[1].b != 12 { return 16 }
	if arr[0].b != 0 { return 17 }
	outer: Outer
	outer.bf.mid_field = 9
	if outer.bf.mid_field != 9 { return 18 }
	if outer.tail != 0 { return 19 }
	pr: Pair
	pr.x.a = 1
	pr.y.a = 2
	if pr.x.a != 1 || pr.y.a != 2 { return 20 }
	if take(s) != s.a { return 21 }
	if take_ptr(&s) != s.a { return 22 }
	return 42
}
Outer :: struct { tag: u8, bf: BFInner, tail: f32 }
BFInner :: bit_field u32 { low: u8 | 4, mid_field: u8 | 6, high: u8 | 4 }
Pair :: struct { x: BF, y: BF }
take :: proc(v: BF) -> u32 { return v.a }
take_ptr :: proc(v: ^BF) -> u32 { return v.a }'

build_and_run bit_field_literals_and_multi 42 'package main
BF :: bit_field u32 { a: u32 | 3, b: u32 | 5 }
BFF :: struct { f: f32, b: bit_field u32 { x: u32 | 3, y: u32 | 5 } }
two :: proc() -> (u32, u32) { return 2, 3 }
main :: proc() -> int {
	s := BF{a = 5, b = 9}
	if s.a != 5 || s.b != 9 { return 1 }
	t: BF
	t.a, t.b = two()
	if t.a != 2 || t.b != 3 { return 2 }
	v: BFF
	v.f = 1.5
	v.b.x = 5
	v.b.y = 9
	if v.b.x != 5 || v.b.y != 9 { return 3 }
	if v.f != 1.5 { return 4 }
	w := BFF{f = 2.5, b = {x = 2, y = 7}}
	if w.b.x != 2 || w.b.y != 7 { return 5 }
	u: BF
	u.a = 1
	u.b = 2
	uv := BF{a = 1, b = 2}
	if u != uv { return 6 }
	return 42
}'

expect_reject bit_field_width_too_wide "bit width" 'package main
BF :: bit_field u32 { a: u16 | 17 }
main :: proc() {}'

expect_reject bit_field_exceeds_backing "does not fit in the backing type" 'package main
BF :: bit_field u16 { a: u16 | 12, b: u16 | 12 }
main :: proc() {}'

expect_reject bit_field_non_integer "must have an integer type" 'package main
BF :: bit_field u32 { a: f32 | 3 }
main :: proc() {}'

expect_reject bit_field_address_of "Cannot take the pointer address of a bit_field" 'package main
BF :: bit_field u32 { a: u32 | 3 }
main :: proc() {
	s: BF
	p := &s.a
	_ = p
}'

# Field tags are part of a bit_field's type identity, as they are for a struct.
expect_reject bit_field_tag_identity "cannot assign value of type" 'package main
main :: proc() {
	b1: bit_field u8 {x: u8 | 4 `tag:"one"`}
	b2: bit_field u8 {x: u8 | 4 `tag:"two"`}
	b1 = b2
	_ = b1
}'

build_and_run bit_field_tag_same 42 'package main
main :: proc() -> int {
	b1: bit_field u8 {x: u8 | 4 `tag:"one"`}
	b3: bit_field u8 {x: u8 | 4 `tag:"one"`}
	b1.x = 9
	b3 = b1
	if b3.x != 9 { return 1 }
	return 42
}'
build_and_run string_len_local 5 'package main
main :: proc() -> int { s := "hello"; return len(s) }'

build_and_run string_len_global_inferred 5 'package main
msg := "hello"
main :: proc() -> int { return len(msg) }'

build_and_run string_len_global_typed 5 'package main
msg: string = "world"
main :: proc() -> int { return len(msg) }'

# A global string built by concatenation keeps its bytes: directly, through a
# named constant, and with empty operands. (The checked tree stores the payload
# in the global itself, not only in runtime init descriptors.)
build_and_run global_string_concat 42 'package main
A :: "ab" + "cd"
B :: A + "!"
G1: string = A
G2: string = "x" + "y" + "z"
G3: string = "" + "q"
G4: string = ""
main :: proc() -> int {
	if G1 != "abcd" { return 1 }
	if B != "abcd!" { return 2 }
	if G2 != "xyz" { return 3 }
	if G3 != "q" { return 4 }
	if G4 != "" { return 5 }
	if len(G1) != 4 || len(G2) != 3 || len(G3) != 1 || len(G4) != 0 { return 6 }
	return 42
}'

# UTF-16 string globals go through the aggregate initializer (re-encoding);
# the concatenation case must keep working there too.
build_and_run string16_global_concat 42 'package main
G: string16 = "héllo 世界"
H: string16 = "ab" + "cd"
main :: proc() -> int {
	if len(G) != 8 { return 1 }
	if len(H) != 4 { return 2 }
	return 42
}'

build_and_run_output string_cstring_conversion 0 "hello" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() {
	s := "hello"
	puts(cstring(s))
}'

build_and_run_output string_slice_suffix_puts 0 "llo" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() {
	s := "hello"
	t := s[2:]
	puts(cstring(t))
}'

build_and_run string_slice_lengths 54 'package main
main :: proc() -> int {
	s := "hello"
	a := s[1:4]
	b := s[2:]
	c := s[:3]
	return len(a) * 10 + len(b) + len(c) * 7
}'

build_and_run slice_from_array_bounds 22 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[1:3]
	return len(s) * 10 + s[0]
}'

build_and_run slice_nested_bounds 52 'package main
main :: proc() -> int {
	a := [5]int{0, 10, 20, 30, 40}
	s := a[1:4]
	t := s[1:3]
	return t[0] + t[1] + len(t)
}'

build_and_run slice_of_slice_full 7 'package main
main :: proc() -> int {
	a := [3]int{1, 2, 3}
	s := a[1:]
	return s[0] + s[1] + len(s)
}'

build_and_run slice_mutation_aliases_array 40 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[:]
	s[0] = 40
	return a[0]
}'

build_and_run slice_param_and_return 12 'package main
sum :: proc(xs: []int) -> int {
	total := 0
	for i := 0; i < len(xs); i += 1 { total += xs[i] }
	return total
}
id :: proc(xs: []int) -> []int { return xs }
main :: proc() -> int {
	a := [5]int{1, 2, 3, 4, 5}
	return sum(id(a[1:4])) + 3
}'

build_and_run_output dyn_array_growth_capacity 0 'a1 8
b3 12
b4 12
c1 20' 'package main
import "core:fmt"
main :: proc() {
	d: [dynamic]int
	append(&d, 1)
	fmt.println("a1", cap(d))
	delete(d)
	e := make([dynamic]int, 0, 2)
	append(&e, 1, 2, 3, 4, 5)
	fmt.println("b3", cap(e))
	delete(e)
	e = make([dynamic]int, 0, 2)
	append(&e, ..[]int{1, 2, 3})
	fmt.println("b4", cap(e))
	delete(e)
	e = make([dynamic]int, 0, 2)
	resize(&e, 5)
	resize(&e, 20)
	fmt.println("c1", cap(e))
	delete(e)
}'

build_and_run_ssa dyn_array_growth_capacity_ssa 42 'package main
main :: proc() -> int {
	d: [dynamic]int
	append(&d, 1)
	if cap(d) != 8 { return 1 }
	delete(d)
	e := make([dynamic]int, 0, 2)
	append(&e, 1, 2, 3, 4, 5)
	if cap(e) != 12 { return 2 }
	delete(e)
	e = make([dynamic]int, 0, 2)
	append(&e, ..[]int{1, 2, 3})
	if cap(e) != 12 { return 3 }
	delete(e)
	return 42
}'

build_and_run_output zst_array_headers 0 'z1 1 0 true
z2 2 0 true
z4 4 0 true
s 6 true true' 'package main
import "core:fmt"
ZS :: struct {}
main :: proc() {
	d := make([dynamic]ZS)
	append(&d, ZS{})
	fmt.println("z1", len(d), cap(d), d == nil)
	tmp := []ZS{ZS{}}
	append(&d, ..tmp)
	fmt.println("z2", len(d), cap(d), d == nil)
	append(&d, ZS{}, ZS{})
	fmt.println("z4", len(d), cap(d), d == nil)
	s := make([]ZS, 6)
	fmt.println("s", len(s), s == nil, raw_data(s) == nil)
	delete(s)
	delete(d)
}'

build_and_run_ssa zst_array_headers_ssa 42 'package main
ZS :: struct {}
main :: proc() -> int {
	d := make([dynamic]ZS)
	append(&d, ZS{})
	if len(d) != 1 || cap(d) != 0 || d != nil { return 1 }
	tmp := []ZS{ZS{}}
	append(&d, ..tmp)
	if len(d) != 2 || cap(d) != 0 || d != nil { return 2 }
	append(&d, ZS{}, ZS{})
	if len(d) != 4 || cap(d) != 0 || d != nil { return 3 }
	s := make([]ZS, 6)
	if len(s) != 6 || s != nil || raw_data(s) != nil { return 4 }
	delete(s)
	delete(d)
	return 42
}'

build_and_run string_param_and_return 5 'package main
first_len :: proc(s: string) -> int { return len(s) }
get :: proc() -> string { return "hello" }
main :: proc() -> int {
	g := get()
	return first_len(g)
}'

build_and_run slice_of_structs 42 'package main
P :: struct { x: int }
main :: proc() -> int {
	a := [2]P{P{1}, P{2}}
	s := a[:]
	s[1].x = 42
	return a[1].x
}'

build_and_run array_of_strings 5 'package main
main :: proc() -> int {
	a := [2]string{"hi", "hello"}
	return len(a[1])
}'

build_and_run mixed_string_and_int_args 12 'package main
f :: proc(prefix: string, x: int) -> int { return len(prefix) + x }
main :: proc() -> int {
	s := "abcd"
	return f(s, 8)
}'

build_and_run three_string_args 12 'package main
f :: proc(a: string, b: string, c: string) -> int { return len(a) + len(b) + len(c) }
main :: proc() -> int { return f("ab", "cde", "ghijklm") }'

build_and_run string_const_to_string_local 2 'package main
GREETING :: "hi"
main :: proc() -> int {
	s: string = GREETING
	return len(s)
}'

build_and_run string_index_chars 1 "package main
main :: proc() -> int {
	s := \"hello\"
	if s[0] == 'h' && s[1] == 'e' && s[4] == 'o' { return 1 }
	return 0
}"

build_and_run string_index_literal 2 "package main
main :: proc() -> int {
	if \"world\"[2] == 'r' { return 2 }
	return 0
}"

build_and_run string_index_slice 3 "package main
main :: proc() -> int {
	s := \"hello\"
	t := s[1:4]
	if t[0] == 'e' && t[2] == 'l' { return 3 }
	return 0
}"

build_and_run string_index_uint_literal 4 "package main
main :: proc() -> int {
	s := \"hello\"
	if s[1] == 101 && 104 == s[0] { return 4 }
	return 0
}"

build_and_run string_index_loop 2 "package main
main :: proc() -> int {
	s := \"hello\"
	n := 0
	for i := 0; i < len(s); i += 1 {
		if s[i] == 'l' { n += 1 }
	}
	return n
}"

build_and_run string_eq_literals 1 'package main
main :: proc() -> int {
	if "abc" == "abc" && "abc" != "abd" && "abc" != "ab" {
		return 1
	}
	return 0
}'

build_and_run string_eq_runtime 2 'package main
main :: proc() -> int {
	a := "hello"
	b := "hello"
	c := "hellp"
	if a == b && a != c && b != c {
		return 2
	}
	return 0
}'

build_and_run string_eq_slices 3 'package main
main :: proc() -> int {
	s := "hello"
	if s[1:4] == "ell" && s[1:4] != "elm" && s[:] == s {
		return 3
	}
	return 0
}'

build_and_run string_eq_empty 4 'package main
main :: proc() -> int {
	a := ""
	b := "hello"
	t := b[2:2]
	if a == t && a == "" && a != b {
		return 4
	}
	return 0
}'

build_and_run string_eq_globals 5 'package main
G := "hello"
H: string = "hello"
main :: proc() -> int {
	if G == H && G == "hello" && H != "world" {
		return 5
	}
	return 0
}'

build_and_run string_eq_params 6 'package main
same :: proc(a, b: string) -> bool { return a == b }
main :: proc() -> int {
	if same("ab", "ab") && !same("ab", "abc") && !same("xyz", "xyw") {
		return 6
	}
	return 0
}'

build_and_run string_eq_const 7 'package main
SAME :: "abc" == "abc"
DIFF :: "abc" != "abd"
main :: proc() -> int {
	if SAME && DIFF { return 7 }
	return 0
}'

build_and_run u8_arrays_structs_copies 8 "package main
S :: struct { tag: u8, x: int, flag: u8 }
main :: proc() -> int {
	a := [3]u8{'a', 'b', 'c'}
	b := a
	b[1] = 'z'
	if a[1] != 'b' || b[1] != 'z' { return 1 }
	s := S{'x', 40, 'y'}
	t := s
	t.x += 2
	if s.x != 40 || t.x != 42 || t.tag != 'x' || t.flag != 'y' { return 2 }
	return 8
}"

build_and_run u8_pointer_field 9 "package main
S :: struct { a: u8, b: u8 }
main :: proc() -> int {
	c: u8 = 'a'
	p := &c
	p^ = 'b'
	if c != 'b' { return 1 }
	s := S{'h', 'i'}
	ps := &s.b
	ps^ = 'j'
	if s.a == 'h' && s.b == 'j' { return 9 }
	return 0
}"

build_and_run char_literal_escapes 10 "package main
main :: proc() -> int {
	if '\\n' == 10 && '\\x41' == 'A' && '\\0' == 0 && '\\\\' == 92 {
		return 10
	}
	return 0
}"

build_and_run u8_global 11 "package main
G: u8 = 'A'
H := 66
main :: proc() -> int {
	if G == 'A' && H == 66 {
		G += 2
		if G == 'C' { return 11 }
	}
	return 0
}"

build_and_run u8_param_and_return 12 "package main
f :: proc(c: u8) -> u8 { return c }
main :: proc() -> int {
	if f('q') == 'q' { return 12 }
	return 0
}"

build_and_run u8_small_array_copy 13 "package main
P :: struct { c: u8 }
main :: proc() -> int {
	a := [2]P{P{'a'}, P{'b'}}
	b := a
	b[1].c = 'c'
	if a[1].c == 'b' && b[1].c == 'c' { return 13 }
	return 0
}"

expect_reject string_index_assign "cannot assign to a string element" "package main
main :: proc() {
	s := \"hi\"
	s[0] = 'x'
}"

expect_reject string_index_address "cannot take the address of a string element" "package main
main :: proc() {
	s := \"hi\"
	p := &s[0]
}"

expect_reject u8_literal_out_of_range "cannot initialize" "package main
main :: proc() {
	x: u8 = 256
}"

expect_reject empty_char_literal "empty character literal" "package main
main :: proc() {
	c := ''
}"

# Malformed numeric literals are syntax errors even when the constant is never
# used: the exponent and imaginary suffix must be well formed.
expect_reject bad_integer_exponent "invalid digit 'f' in floating-point literal" 'package main
X :: 1e1f
main :: proc() {}'

expect_reject bad_imaginary_literal "invalid digit 'e' in integer literal" 'package main
X :: 1ei
main :: proc() {}'

expect_runtime_failure bounds_array_index_high "index out of bounds" 'package main
main :: proc() -> int {
	a := [3]int{1, 2, 3}
	i := 3
	return a[i]
}'

expect_runtime_failure bounds_array_index_negative "index out of bounds" 'package main
main :: proc() -> int {
	a := [3]int{1, 2, 3}
	i := -1
	return a[i]
}'

expect_runtime_failure bounds_slice_index_high "index out of bounds" 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[1:3]
	i := 2
	return s[i]
}'

expect_runtime_failure bounds_string_index_high "index out of bounds" "package main
main :: proc() -> int {
	s := \"hi\"
	i := 2
	if s[i] == 'x' { return 1 }
	return 0
}"

expect_runtime_failure bounds_string_index_negative "index out of bounds" "package main
main :: proc() -> int {
	s := \"hi\"
	i := -1
	if s[i] == 'x' { return 1 }
	return 0
}"

expect_runtime_failure bounds_slice_high_oob "index out of bounds" 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[1:5]
	return len(s)
}'

expect_runtime_failure bounds_slice_low_negative "index out of bounds" 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	lo := -1
	s := a[lo:2]
	return len(s)
}'

expect_runtime_failure bounds_slice_low_gt_high "index out of bounds" 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[3:1]
	return len(s)
}'

expect_runtime_failure bounds_string_slice_high_oob "index out of bounds" 'package main
main :: proc() -> int {
	s := "hello"
	t := s[1:6]
	return len(t)
}'

expect_runtime_failure bounds_dynamic_helper "index out of bounds" "package main
foreign import libc \"system:c\"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() {
	puts(\"before\")
	s := \"hi\"
	i := 5
	if s[i] == 'x' { puts(\"bad\") }
}"

# The runtime bounds-error location slots must be initialized on every failure
# path. They used to be zeroed only in the first (negative-index) branch, so a
# high-index failure read uninitialized frame memory as a string and crashed
# the error logger. odinc has no file identity on expressions yet, so the
# location is empty - but it must be *this* empty location, not garbage.
expect_runtime_failure bounds_error_location_initialized "(0) Bounds check failed: 0 is out of range 0..<0" 'package main
import "core:os"
main :: proc() {
	n := len(os.args) - 1
	s: []int
	_ = s[n]
}'

build_and_run bounds_valid_boundaries 6 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	s := a[1:]
	t := a[:4]
	u := a[4:4]
	return s[0] + t[3] + len(u)
}'

# The location words of a bounds failure are shared by every check in a
# procedure. When the first emitted check sits on a path that never runs, a
# later failure used to report through uninitialized stack words: the log
# formatter then dereferenced a garbage file-path pointer (regression: OLS
# hover segfaulted inside do_location_header). `prime` dirties the stack
# area the target frame reuses so the stale words are never accidentally
# zero.
expect_runtime_failure bounds_location_initialized "clean-location" 'package main
import "base:runtime"
import "core:fmt"

prime :: proc() {
	junk: [768]u64
	for i in 0 ..< len(junk) { junk[i] = 0xAAAAAAAAAAAAAAAA }
	if junk[0] == 0 { fmt.eprintln("unreachable") }
}

report :: proc(prefix, message: string, loc: runtime.Source_Code_Location) -> ! {
	if len(loc.file_path) == 0 && loc.line == 0 && loc.column == 0 {
		fmt.eprintln("clean-location")
	} else {
		fmt.eprintfln("dirty-location filelen=%d line=%d col=%d", len(loc.file_path), loc.line, loc.column)
	}
	runtime.trap()
}

target :: proc(flag: bool) {
	if flag {
		a := []int{1}
		_ = a[0]
	}
	b := []int{}
	_ = b[0]
}

main :: proc() {
	context.assertion_failure_proc = report
	prime()
	target(false)
}'

build_and_run stack_string_arguments 10 'package main
cat :: proc(a, b, c, d: string) -> int { return len(a) + len(b) + len(c) + len(d) }
main :: proc() -> int { return cat("a", "bb", "ccc", "dddd") }'

build_and_run float_arithmetic 42 'package main
main :: proc() -> int {
	x := 1.5
	y := 2.0
	if x + y != 3.5 { return 1 }
	if x * y != 3.0 { return 2 }
	if y - x != 0.5 { return 3 }
	if y / x != 1.3333333333333333 { return 4 }
	return 42
}'

build_and_run float_comparisons 43 'package main
main :: proc() -> int {
	x := 1.5
	y := 2.0
	if !(x < y && x <= y && y > x && y >= x && x != y && x == 1.5) { return 1 }
	return 43
}'

build_and_run float_unary_neg 44 'package main
main :: proc() -> int {
	x := 1.5
	if -x != -1.5 { return 1 }
	if -x == 1.5 { return 2 }
	return 44
}'

build_and_run float_f32_ops 45 'package main
mul :: proc(a, b: f32) -> f32 { return a * b }
main :: proc() -> int {
	x: f32 = 1.5
	x += 2.5
	if x != 4.0 { return 1 }
	if mul(2.0, 3.0) != 6.0 { return 2 }
	return 45
}'

build_and_run float_params_and_returns 46 'package main
add :: proc(a, b: f64) -> f64 { return a + b }
scale :: proc(x: f64) -> f64 { return x * 2.0 }
main :: proc() -> int {
	if add(1.5, 2.5) != 4.0 { return 1 }
	if scale(add(2.5, 3.5)) != 12.0 { return 2 }
	return 46
}'

build_and_run float_stack_arguments 47 'package main
sum10 :: proc(a, b, c, d, e, f, g, h, i, j: f64) -> f64 {
	return a + b + c + d + e + f + g + h + i + j
}
main :: proc() -> int {
	if sum10(1.0, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0) != 55.0 { return 1 }
	return 47
}'

build_and_run float_mixed_int_args 48 'package main
f :: proc(x: int, a: f64, b: int, c: f64) -> f64 { return a + c }
main :: proc() -> int {
	if f(1, 2.5, 2, 3.5) != 6.0 { return 1 }
	return 48
}'

build_and_run float_globals_and_constants 49 'package main
G :: 1.25
H: f64 = 2.5
K: f32 = 0.5
main :: proc() -> int {
	if G + H != 3.75 { return 1 }
	if K != 0.5 { return 2 }
	return 49
}'

build_and_run float_compound_assignment 50 'package main
main :: proc() -> int {
	x := 1.0
	x += 2.5
	x *= 2.0
	x -= 1.0
	x /= 2.0
	if x != 3.0 { return 1 }
	return 50
}'

build_and_run float_struct_array_values 51 'package main
S :: struct { x: f64, y: f64 }
S32 :: struct { x: f32 }
g: S = S{1.5, 2.5}
g32: S32 = S32{3.5}
arr: [2]f64 = [2]f64{3.0, 4.0}
main :: proc() -> int {
	s := S{40.5, 1.5}
	if s.x + s.y != 42.0 { return 1 }
	if g.x + g.y != 4.0 { return 2 }
	if arr[0] + arr[1] != 7.0 { return 3 }
	as := [2]f64{10.0, 32.0}
	if as[0] + as[1] != 42.0 { return 4 }
	if g32.x != 3.5 { return 5 }
	return 51
}'

build_and_run float_aggregate_param 52 'package main
S :: struct { a: f64, b: int }
f :: proc(s: S) -> f64 { return s.a }
main :: proc() -> int {
	s := S{42.0, 7}
	if f(s) == 42.0 { return 52 }
	return 0
}'

# Untyped float constants are exact decimal fractions, not f64 images:
# `0.1 + 0.2 == 0.3` holds at compile time, distinct decimals stay distinct,
# and a typed conversion rounds the exact value once.
build_and_run float_exact_const_arithmetic 0 'package main
#assert(0.1 + 0.2 == 0.3)
#assert(!(0.1 + 0.2 != 0.3))
#assert(0.1 != 0.2)
#assert((1.0/3.0) * 3.0 == 1.0)
#assert(1e-300 < 1e300)
#assert(f64(0.1) == 0.1)
main :: proc() -> int { return 0 }'

build_and_run float_exact_const_minmax 0 'package main
X :: max(0.1, 0.2)
Y :: min(0.1, 0.2)
#assert(X == 0.2)
#assert(X != 0.1)
#assert(Y == 0.1)
#assert(max(-0.3, -0.1) == -0.1)
#assert(min(-0.3, -0.1) == -0.3)
#assert(clamp(1.5, 0.0, 1.0) == 1.0)
#assert(abs(0.3 - 0.5) == 0.2)
main :: proc() -> int { return 0 }'

build_and_run float_exact_const_wide_int 0 'package main
#assert(u128(1e38) == 100000000000000000000000000000000000000)
#assert(u128(1e38) / u128(1e19) == u128(1e19))
main :: proc() -> int {
	if u128(1e38) / u128(1e19) != u128(1e19) { return 1 }
	if u128(1e38) != 100000000000000000000000000000000000000 { return 2 }
	return 0
}'

build_and_run float_exact_typed_rounding 0 'package main
// 1.0000000596046448 is just above the f32 midpoint between 1.0 and the next
// f32: rounding once from the exact decimal rounds up, while double rounding
// through f64 (which lands exactly on the midpoint) would round to even (1.0).
X :: f32(1.0000000596046448)
#assert(transmute(u32)X == 0x3f80_0001)
main :: proc() -> int {
	if transmute(u32)f32(1.0000000596046448) != 0x3f80_0001 { return 1 }
	return 0
}'

build_and_run float_foreign_libm 53 'package main
foreign import libm "system:m"
foreign libm {
	sin :: proc(x: f64) -> f64 ---
	pow :: proc(x, y: f64) -> f64 ---
}
main :: proc() -> int {
	if sin(0.0) != 0.0 { return 1 }
	if pow(2.0, 10.0) != 1024.0 { return 2 }
	return 53
}'

# C variadic calls: the variadic tail is passed flat with the default argument
# promotions (f32 -> f64) and AL holds the vector-register count. The program
# checks snprintf's exact output, so a wrong promotion or a missing AL fails it.
build_and_run foreign_variadic_snprintf 42 'package main
import "core:c"
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, args: ..any) -> i32 ---
}
main :: proc() -> int {
	buf: [128]u8
	n := snprintf(&buf[0], 128, "%d %u %ld %s %c %.2f", 42, u32(7), i64(-3), cstring("hi"), 120, f32(2.5))
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 -3 hi x 2.50" { return 2 }
	m := snprintf(&buf[0], 128, "%d %d %d %d %d %d %d %d %d", 1, 2, 3, 4, 5, 6, 7, 8, 9)
	if m < 0 { return 3 }
	if string(buf[:m]) != "1 2 3 4 5 6 7 8 9" { return 4 }
	return 42
}'

build_and_run_ssa foreign_variadic_snprintf_ssa 42 'package main
import "core:c"
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, args: ..any) -> i32 ---
}
main :: proc() -> int {
	buf: [128]u8
	n := snprintf(&buf[0], 128, "%d %u %ld %s %c %.2f", 42, u32(7), i64(-3), cstring("hi"), 120, f32(2.5))
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 -3 hi x 2.50" { return 2 }
	m := snprintf(&buf[0], 128, "%d %d %d %d %d %d %d %d %d", 1, 2, 3, 4, 5, 6, 7, 8, 9)
	if m < 0 { return 3 }
	if string(buf[:m]) != "1 2 3 4 5 6 7 8 9" { return 4 }
	return 42
}'

build_and_run_ssa foreign_variadic_printf_ssa 42 'package main
foreign import libc "system:c"
foreign libc {
	printf :: proc(fmt: cstring, args: ..any) -> i32 ---
}
main :: proc() -> int {
	printf("x = %d\n", 42)
	return 42
}'

# C variadic call through a procedure value: the tail stays flat and promoted,
# and AL is set for the indirect call too (snprintf reads the float from XMM0
# only when AL says the vector registers are live).
build_and_run foreign_variadic_indirect_snprintf 42 'package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
}
invoke :: proc(f: $F, buf: [^]u8) -> i32 {
	return f(buf, 128, "%d %u %s %.1f", 42, u32(7), cstring("hi"), f32(2.5))
}
main :: proc() -> int {
	buf: [128]u8
	n := invoke(snprintf, &buf[0])
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 hi 2.5" { return 2 }
	return 42
}'

build_and_run_ssa foreign_variadic_indirect_snprintf_ssa 42 'package main
foreign import libc "system:c"
foreign libc {
	snprintf :: proc(buf: [^]u8, size: uint, fmt: cstring, #c_vararg args: ..any) -> i32 ---
}
invoke :: proc(f: $F, buf: [^]u8) -> i32 {
	return f(buf, 128, "%d %u %s %.1f", 42, u32(7), cstring("hi"), f32(2.5))
}
main :: proc() -> int {
	buf: [128]u8
	n := invoke(snprintf, &buf[0])
	if n < 0 { return 1 }
	if string(buf[:n]) != "42 7 hi 2.5" { return 2 }
	return 42
}'

build_and_run_ssa f16_scalar_ops_ssa 42 'package main
main :: proc() -> int {
	a: f16 = 6.0
	b: f16 = 4.0
	if a + b != 10.0 { return 1 }
	if a - b != 2.0 { return 2 }
	if a * b != 24.0 { return 3 }
	if a / b != 1.5 { return 4 }
	if -a != -6.0 { return 5 }
	if a > b { } else { return 6 }
	if b < a { } else { return 7 }
	if a == b { return 8 }
	if a != b { } else { return 9 }
	if f32(a) != 6.0 { return 10 }
	if f64(a) != 6.0 { return 11 }
	if f16(f32(1.5)) != 1.5 { return 12 }
	if i32(f16(3.0)) != 3 { return 13 }
	if f16(i32(4)) != 4.0 { return 14 }
	return 42
}'

# f16 crosses the ABI in XMM registers while the SSA value is integer-class:
# parameters, results and mixed calls.
build_and_run_ssa f16_procs_ssa 42 'package main
double :: proc(x: f16) -> f16 { return x * 2 }
mix :: proc(a: f16, b: f32) -> f64 { return f64(a) + f64(b) }
pick :: proc(h: f16, d: f64, i: i32) -> f16 {
	if i > 0 { return h }
	return f16(d)
}
main :: proc() -> int {
	if double(2.5) != 5.0 { return 1 }
	if mix(0.5, 0.25) != 0.75 { return 2 }
	if pick(1.5, 2.5, 1) != 1.5 { return 3 }
	if pick(1.5, 2.5, 0) != 2.5 { return 4 }
	return 42
}'

# complex32 negation flips both f16 sign bits and multiplication narrows
# every product/sum step to f16 (M8.164 follow-up; oracle-checked bit
# patterns incl. signed zeros, subnormals, infinities and NaN payloads).
# The direct emitter previously flipped only the imag sign (reading 4 bytes
# past the packed word) and kept mul intermediates at f32.
build_and_run complex32_neg_mul 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	negs := [][2]u16{{0x4000, 0x3c00}, {0x0000, 0x8000}, {0x8000, 0x0000}, {0x0001, 0x8001}, {0x7c00, 0xfc00}, {0x7e01, 0x7d55}, {0x0000, 0x0000}, {0x03ff, 0x7bff}}
	neg_want := []u32{0xc000bc00, 0x80000000, 0x00008000, 0x80010001, 0xfc007c00, 0xfe01fd55, 0x80008000, 0x83fffbff}
	for v, i in negs {
		if bits32(-mk32(v[0], v[1])) != neg_want[i] {
			return 1 + i
		}
	}
	muls := [][4]u16{
		{0x7bff, 0x7bff, 0x4000, 0x4000},
		{0x3c02, 0x3c01, 0x3c00, 0x3c01},
		{0x0001, 0x0001, 0x3c00, 0x3800},
		{0x4000, 0x3c00, 0x4000, 0x4000},
		{0x7bff, 0x0001, 0x7bff, 0x0001},
		{0x3555, 0x2aaa, 0x1234, 0x5678},
		{0x0000, 0x8000, 0x0000, 0x0000},
		{0x3c00, 0x4000, 0xbc00, 0x4000},
	}
	mul_want := []u32{0x7c00fe00, 0x40020000, 0x00018001, 0x4600c000, 0x1ffffc00, 0x50504563, 0x00008000, 0x00004500}
	for v, i in muls {
		if bits32(mk32(v[0], v[1]) * mk32(v[2], v[3])) != mul_want[i] {
			return 21 + i
		}
	}
	pairs := [][4]u16{{0x3c00, 0x4000, 0xbc00, 0x4000}}
	add_want := []u32{0x00004400}
	sub_want := []u32{0x40000000}
	div_want := []u32{0x3a6638cd}
	for v, i in pairs {
		a := mk32(v[0], v[1])
		b := mk32(v[2], v[3])
		if bits32(a + b) != add_want[i] {
			return 31 + i
		}
		if bits32(a - b) != sub_want[i] {
			return 33 + i
		}
		if bits32(a / b) != div_want[i] {
			return 35 + i
		}
	}
	if bits32(mk32(0x0000, 0x3c00) / mk32(0x0400, 0x0400)) != 0xf0007000 {
		return 37
	}
	if bits32(mk32(0x7e00, 0x3c00) + mk32(0x3c00, 0x3c00)) != 0x7e004000 {
		return 38
	}
	C32 :: distinct complex32
	d := C32(mk32(0x7bff, 0x7bff))
	e := C32(mk32(0x4000, 0x4000))
	if transmute(u32)-d != 0xfbfffbff {
		return 39
	}
	if transmute(u32)(d * e) != 0x7c00fe00 {
		return 40
	}
	return 42
}'

build_and_run_ssa complex32_neg_mul_ssa 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	negs := [][2]u16{{0x4000, 0x3c00}, {0x0000, 0x8000}, {0x8000, 0x0000}, {0x0001, 0x8001}, {0x7c00, 0xfc00}, {0x7e01, 0x7d55}, {0x0000, 0x0000}, {0x03ff, 0x7bff}}
	neg_want := []u32{0xc000bc00, 0x80000000, 0x00008000, 0x80010001, 0xfc007c00, 0xfe01fd55, 0x80008000, 0x83fffbff}
	for v, i in negs {
		if bits32(-mk32(v[0], v[1])) != neg_want[i] {
			return 1 + i
		}
	}
	muls := [][4]u16{
		{0x7bff, 0x7bff, 0x4000, 0x4000},
		{0x3c02, 0x3c01, 0x3c00, 0x3c01},
		{0x0001, 0x0001, 0x3c00, 0x3800},
		{0x4000, 0x3c00, 0x4000, 0x4000},
		{0x7bff, 0x0001, 0x7bff, 0x0001},
		{0x3555, 0x2aaa, 0x1234, 0x5678},
		{0x0000, 0x8000, 0x0000, 0x0000},
		{0x3c00, 0x4000, 0xbc00, 0x4000},
	}
	mul_want := []u32{0x7c00fe00, 0x40020000, 0x00018001, 0x4600c000, 0x1ffffc00, 0x50504563, 0x00008000, 0x00004500}
	for v, i in muls {
		if bits32(mk32(v[0], v[1]) * mk32(v[2], v[3])) != mul_want[i] {
			return 21 + i
		}
	}
	pairs := [][4]u16{{0x3c00, 0x4000, 0xbc00, 0x4000}}
	add_want := []u32{0x00004400}
	sub_want := []u32{0x40000000}
	div_want := []u32{0x3a6638cd}
	for v, i in pairs {
		a := mk32(v[0], v[1])
		b := mk32(v[2], v[3])
		if bits32(a + b) != add_want[i] {
			return 31 + i
		}
		if bits32(a - b) != sub_want[i] {
			return 33 + i
		}
		if bits32(a / b) != div_want[i] {
			return 35 + i
		}
	}
	if bits32(mk32(0x0000, 0x3c00) / mk32(0x0400, 0x0400)) != 0xf0007000 {
		return 37
	}
	if bits32(mk32(0x7e00, 0x3c00) + mk32(0x3c00, 0x3c00)) != 0x7e004000 {
		return 38
	}
	C32 :: distinct complex32
	d := C32(mk32(0x7bff, 0x7bff))
	e := C32(mk32(0x4000, 0x4000))
	if transmute(u32)-d != 0xfbfffbff {
		return 39
	}
	if transmute(u32)(d * e) != 0x7c00fe00 {
		return 40
	}
	return 42
}'

# complex32 multiply NaN payloads: the oracle lowers the operation to scalar
# f16 ops in its source order (x=ar*br, y=ai*bi, re=x-y, z=ai*br, w=ar*bi,
# im=z+w), and SSE keeps the destination operand's payload when both
# operands are NaN. The imag sum used to be emitted as w+z, selecting the
# wrong payload when both products are NaN; hadamard/matmul/outer inherit it.
# Every pair below diverged before the operand order was mirrored.
build_and_run complex32_nan_payload 42 'package main
import "base:intrinsics"
mkc :: proc(re, im: u16) -> complex32 { return transmute(complex32)(u32(re) | (u32(im) << 16)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	pairs := [][3]u32{
		{0x7e027e01, 0x7e047e03, 0x7e027e01},
		{0xfde6849a, 0x7f092f13, 0xffe6ffe6},
		{0x0245b395, 0x7c3b7db2, 0x7fb27fb2},
		{0x17fa7eda, 0xfbdf7ca7, 0x7ea77eda},
		{0x7c0b595f, 0xfd54f82d, 0x7e0b7e0b},
		{0xff63fcd0, 0xf7aa0f29, 0xff63fed0},
		{0x70c6ffbf, 0x136f7d80, 0x7f80ffbf},
	}
	for v, i in pairs {
		if bits32(transmute(complex32)v[0] * transmute(complex32)v[1]) != v[2] {
			return 1 + i
		}
	}
	M1 : matrix[2,2]complex32
	M1[0,0]=mkc(0x7e01,0x7e02); M1[0,1]=mkc(0x7d01,0x7d02); M1[1,0]=mkc(0x7c01,0x7c02); M1[1,1]=mkc(0x7b01,0x7b02)
	M2 : matrix[2,2]complex32
	M2[0,0]=mkc(0x7e03,0x7e04); M2[0,1]=mkc(0x7d03,0x7d04); M2[1,0]=mkc(0x7c03,0x7c04); M2[1,1]=mkc(0x7b03,0x7b04)
	H := intrinsics.hadamard_product(M1, M2)
	h_want := [4]u32{0x7e027e01, 0x7f027f01, 0x7e027e01, 0x7c00fe00}
	for i in 0..<4 {
		if bits32(H[i/2, i%2]) != h_want[i] { return 11 + i }
	}
	P := M1 * M2
	p_want := [4]u32{0x7f027f01, 0x7f027f01, 0x7e037e03, 0x7e02fe00}
	for i in 0..<4 {
		if bits32(P[i/2, i%2]) != p_want[i] { return 21 + i }
	}
	v1 := [2]complex32{mkc(0x7e01,0x7e02), mkc(0x7d01,0x7d02)}
	v2 := [2]complex32{mkc(0x7e03,0x7e04), mkc(0x7d03,0x7d04)}
	O := intrinsics.outer_product(v1, v2)
	o_want := [4]u32{0x7e027e01, 0x7e027e01, 0x7f027f01, 0x7f027f01}
	for i in 0..<4 {
		if bits32(O[i/2, i%2]) != o_want[i] { return 31 + i }
	}
	return 42
}'

build_and_run_ssa complex32_nan_payload_ssa 42 'package main
import "base:intrinsics"
mkc :: proc(re, im: u16) -> complex32 { return transmute(complex32)(u32(re) | (u32(im) << 16)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	pairs := [][3]u32{
		{0x7e027e01, 0x7e047e03, 0x7e027e01},
		{0xfde6849a, 0x7f092f13, 0xffe6ffe6},
		{0x0245b395, 0x7c3b7db2, 0x7fb27fb2},
		{0x17fa7eda, 0xfbdf7ca7, 0x7ea77eda},
		{0x7c0b595f, 0xfd54f82d, 0x7e0b7e0b},
		{0xff63fcd0, 0xf7aa0f29, 0xff63fed0},
		{0x70c6ffbf, 0x136f7d80, 0x7f80ffbf},
	}
	for v, i in pairs {
		if bits32(transmute(complex32)v[0] * transmute(complex32)v[1]) != v[2] {
			return 1 + i
		}
	}
	M1 : matrix[2,2]complex32
	M1[0,0]=mkc(0x7e01,0x7e02); M1[0,1]=mkc(0x7d01,0x7d02); M1[1,0]=mkc(0x7c01,0x7c02); M1[1,1]=mkc(0x7b01,0x7b02)
	M2 : matrix[2,2]complex32
	M2[0,0]=mkc(0x7e03,0x7e04); M2[0,1]=mkc(0x7d03,0x7d04); M2[1,0]=mkc(0x7c03,0x7c04); M2[1,1]=mkc(0x7b03,0x7b04)
	H := intrinsics.hadamard_product(M1, M2)
	h_want := [4]u32{0x7e027e01, 0x7f027f01, 0x7e027e01, 0x7c00fe00}
	for i in 0..<4 {
		if bits32(H[i/2, i%2]) != h_want[i] { return 11 + i }
	}
	P := M1 * M2
	p_want := [4]u32{0x7f027f01, 0x7f027f01, 0x7e037e03, 0x7e02fe00}
	for i in 0..<4 {
		if bits32(P[i/2, i%2]) != p_want[i] { return 21 + i }
	}
	v1 := [2]complex32{mkc(0x7e01,0x7e02), mkc(0x7d01,0x7d02)}
	v2 := [2]complex32{mkc(0x7e03,0x7e04), mkc(0x7d03,0x7d04)}
	O := intrinsics.outer_product(v1, v2)
	o_want := [4]u32{0x7e027e01, 0x7e027e01, 0x7f027f01, 0x7f027f01}
	for i in 0..<4 {
		if bits32(O[i/2, i%2]) != o_want[i] { return 31 + i }
	}
	return 42
}'

# Matrix-of-complex32 negation flips both f16 sign bits per element (direct
# emitter; the SSA config falls back to it for this shape).
build_and_run complex32_matrix_neg 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	m : matrix[2, 2]complex32
	m[0, 0] = mk32(0x4000, 0x3c00)
	m[0, 1] = mk32(0xbc00, 0x4000)
	m[1, 0] = mk32(0x0000, 0x8000)
	m[1, 1] = mk32(0x3c00, 0x3c00)
	nm := -m
	if bits32(nm[0, 0]) != 0xc000bc00 { return 1 }
	if bits32(nm[0, 1]) != 0x3c00c000 { return 2 }
	if bits32(nm[1, 0]) != 0x00000000 { return 3 }
	if bits32(nm[1, 1]) != 0xbc00bc00 { return 4 }
	return 42
}'

# Matrix negation of float lanes is element-wise 0 - a (the reference lowers
# it to array subtraction from zero), not a sign flip like a scalar, array or
# #simd value: +0 stays +0 and a signaling NaN quiets keeping its sign. The
# values below distinguish the two on every lane type (M8.184 follow-up).
build_and_run f32_matrix_neg 42 'package main
b32 :: proc(f: f32) -> u32 { return transmute(u32)f }
main :: proc() -> int {
	m: matrix[2, 2]f32
	m[0, 0] = transmute(f32)u32(0x00000000) // +0.0
	m[0, 1] = transmute(f32)u32(0x80000000) // -0.0
	m[1, 0] = transmute(f32)u32(0x7f800001) // signaling NaN
	m[1, 1] = transmute(f32)u32(0xff800001) // negative signaling NaN
	n := -m
	if b32(n[0, 0]) != 0x00000000 { return 1 } // 0 - +0 is +0; a sign flip gives -0
	if b32(n[0, 1]) != 0x00000000 { return 2 }
	if b32(n[1, 0]) != 0x7fc00001 { return 3 } // 0 - sNaN quiets, keeping its sign
	if b32(n[1, 1]) != 0xffc00001 { return 4 }
	q: matrix[2, 2]f32
	q[0, 0] = transmute(f32)u32(0x7fc00001) // quiet NaN
	q[0, 1] = transmute(f32)u32(0x7f800000) // +inf
	q[1, 0] = transmute(f32)u32(0x00000001) // subnormal
	q[1, 1] = transmute(f32)u32(0x3f800000) // 1.0
	nq := -q
	if b32(nq[0, 0]) != 0x7fc00001 { return 5 }
	if b32(nq[0, 1]) != 0xff800000 { return 6 }
	if b32(nq[1, 0]) != 0x80000001 { return 7 }
	if b32(nq[1, 1]) != 0xbf800000 { return 8 }
	return 42
}'

build_and_run_ssa f32_matrix_neg 42 'package main
b32 :: proc(f: f32) -> u32 { return transmute(u32)f }
main :: proc() -> int {
	m: matrix[2, 2]f32
	m[0, 0] = transmute(f32)u32(0x00000000) // +0.0
	m[0, 1] = transmute(f32)u32(0x80000000) // -0.0
	m[1, 0] = transmute(f32)u32(0x7f800001) // signaling NaN
	m[1, 1] = transmute(f32)u32(0xff800001) // negative signaling NaN
	n := -m
	if b32(n[0, 0]) != 0x00000000 { return 1 } // 0 - +0 is +0; a sign flip gives -0
	if b32(n[0, 1]) != 0x00000000 { return 2 }
	if b32(n[1, 0]) != 0x7fc00001 { return 3 } // 0 - sNaN quiets, keeping its sign
	if b32(n[1, 1]) != 0xffc00001 { return 4 }
	q: matrix[2, 2]f32
	q[0, 0] = transmute(f32)u32(0x7fc00001) // quiet NaN
	q[0, 1] = transmute(f32)u32(0x7f800000) // +inf
	q[1, 0] = transmute(f32)u32(0x00000001) // subnormal
	q[1, 1] = transmute(f32)u32(0x3f800000) // 1.0
	nq := -q
	if b32(nq[0, 0]) != 0x7fc00001 { return 5 }
	if b32(nq[0, 1]) != 0xff800000 { return 6 }
	if b32(nq[1, 0]) != 0x80000001 { return 7 }
	if b32(nq[1, 1]) != 0xbf800000 { return 8 }
	return 42
}'

build_and_run f16_matrix_neg 42 'package main
b16 :: proc(f: f16) -> u16 { return transmute(u16)f }
main :: proc() -> int {
	m: matrix[2, 2]f16
	m[0, 0] = transmute(f16)u16(0x0000) // +0
	m[0, 1] = transmute(f16)u16(0x8000) // -0
	m[1, 0] = transmute(f16)u16(0x7c01) // signaling NaN
	m[1, 1] = transmute(f16)u16(0xfc01) // negative signaling NaN
	n := -m
	if b16(n[0, 0]) != 0x0000 { return 1 } // 0 - +0 is +0; a sign flip gives -0
	if b16(n[0, 1]) != 0x0000 { return 2 }
	if b16(n[1, 0]) != 0x7e01 { return 3 } // 0 - sNaN quiets, keeping its sign
	if b16(n[1, 1]) != 0xfe01 { return 4 }
	q: matrix[2, 2]f16
	q[0, 0] = transmute(f16)u16(0x7e00) // quiet NaN
	q[0, 1] = transmute(f16)u16(0x7c00) // +inf
	q[1, 0] = transmute(f16)u16(0x0001) // subnormal
	q[1, 1] = transmute(f16)u16(0x3c00) // 1.0
	nq := -q
	if b16(nq[0, 0]) != 0x7e00 { return 5 }
	if b16(nq[0, 1]) != 0xfc00 { return 6 }
	if b16(nq[1, 0]) != 0x8001 { return 7 }
	if b16(nq[1, 1]) != 0xbc00 { return 8 }
	return 42
}'

build_and_run_ssa f16_matrix_neg 42 'package main
b16 :: proc(f: f16) -> u16 { return transmute(u16)f }
main :: proc() -> int {
	m: matrix[2, 2]f16
	m[0, 0] = transmute(f16)u16(0x0000) // +0
	m[0, 1] = transmute(f16)u16(0x8000) // -0
	m[1, 0] = transmute(f16)u16(0x7c01) // signaling NaN
	m[1, 1] = transmute(f16)u16(0xfc01) // negative signaling NaN
	n := -m
	if b16(n[0, 0]) != 0x0000 { return 1 } // 0 - +0 is +0; a sign flip gives -0
	if b16(n[0, 1]) != 0x0000 { return 2 }
	if b16(n[1, 0]) != 0x7e01 { return 3 } // 0 - sNaN quiets, keeping its sign
	if b16(n[1, 1]) != 0xfe01 { return 4 }
	q: matrix[2, 2]f16
	q[0, 0] = transmute(f16)u16(0x7e00) // quiet NaN
	q[0, 1] = transmute(f16)u16(0x7c00) // +inf
	q[1, 0] = transmute(f16)u16(0x0001) // subnormal
	q[1, 1] = transmute(f16)u16(0x3c00) // 1.0
	nq := -q
	if b16(nq[0, 0]) != 0x7e00 { return 5 }
	if b16(nq[0, 1]) != 0xfc00 { return 6 }
	if b16(nq[1, 0]) != 0x8001 { return 7 }
	if b16(nq[1, 1]) != 0xbc00 { return 8 }
	return 42
}'

build_and_run f64_matrix_neg 42 'package main
b64 :: proc(f: f64) -> u64 { return transmute(u64)f }
main :: proc() -> int {
	m: matrix[2, 2]f64
	m[0, 0] = transmute(f64)u64(0x0000000000000000) // +0.0
	m[0, 1] = transmute(f64)u64(0x8000000000000000) // -0.0
	m[1, 0] = transmute(f64)u64(0x7ff0000000000001) // signaling NaN
	m[1, 1] = transmute(f64)u64(0xfff0000000000001) // negative signaling NaN
	n := -m
	if b64(n[0, 0]) != 0x0000000000000000 { return 1 } // 0 - +0 is +0; a sign flip gives -0
	if b64(n[0, 1]) != 0x0000000000000000 { return 2 }
	if b64(n[1, 0]) != 0x7ff8000000000001 { return 3 } // 0 - sNaN quiets, keeping its sign
	if b64(n[1, 1]) != 0xfff8000000000001 { return 4 }
	q: matrix[2, 2]f64
	q[0, 0] = transmute(f64)u64(0x7ff8000000000001) // quiet NaN
	q[0, 1] = transmute(f64)u64(0x7ff0000000000000) // +inf
	q[1, 0] = transmute(f64)u64(0x0000000000000001) // subnormal
	q[1, 1] = transmute(f64)u64(0x3ff0000000000000) // 1.0
	nq := -q
	if b64(nq[0, 0]) != 0x7ff8000000000001 { return 5 }
	if b64(nq[0, 1]) != 0xfff0000000000000 { return 6 }
	if b64(nq[1, 0]) != 0x8000000000000001 { return 7 }
	if b64(nq[1, 1]) != 0xbff0000000000000 { return 8 }
	// A distinct matrix still negates lane-wise at the real element width.
	D :: distinct matrix[2, 2]f64
	d: D
	d[0, 0] = transmute(f64)u64(0x0000000000000000)
	d[0, 1] = transmute(f64)u64(0x7ff0000000000001)
	d[1, 0] = transmute(f64)u64(0xfff0000000000001)
	d[1, 1] = transmute(f64)u64(0x8000000000000000)
	nd := -d
	if b64(nd[0, 0]) != 0x0000000000000000 { return 9 }
	if b64(nd[0, 1]) != 0x7ff8000000000001 { return 10 }
	if b64(nd[1, 0]) != 0xfff8000000000001 { return 11 }
	if b64(nd[1, 1]) != 0x0000000000000000 { return 12 }
	return 42
}'

# Integer matrix negation stays two's complement (wrapping) per lane, signed
# and unsigned, matching the reference's element-wise 0 - a.
build_and_run int_matrix_neg 42 'package main
main :: proc() -> int {
	mi: matrix[2, 2]i32
	mi[0, 0] = -7
	mi[0, 1] = min(i32)
	mi[1, 0] = 0
	mi[1, 1] = 5
	ni := -mi
	if ni[0, 0] != 7 { return 1 }
	if ni[0, 1] != min(i32) { return 2 }
	if ni[1, 0] != 0 { return 3 }
	if ni[1, 1] != -5 { return 4 }
	mu: matrix[2, 2]u8
	mu[0, 0] = 1
	mu[0, 1] = 0x80
	mu[1, 0] = 0xff
	mu[1, 1] = 0
	nu := -mu
	if nu[0, 0] != 0xff { return 5 }
	if nu[0, 1] != 0x80 { return 6 }
	if nu[1, 0] != 0x01 { return 7 }
	if nu[1, 1] != 0x00 { return 8 }
	return 42
}'

# Complex compound assignment and element-wise array arithmetic (sema used
# to reject all of these; the checked tree now desugars scalar complex
# `op=` to a binary assignment and array ops per element, matching the
# oracle bit patterns on both backends). Division checks use exact cases
# only: the general complex division formula already diverges by 1 ulp
# from the oracle in scalar form (pre-existing).
build_and_run complex_compound_array 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
main :: proc() -> int {
	a32 := mk32(0xc010, 0x3fc0)
	b32 := mk32(0x4000, 0x3800)
	{ c := a32; c += b32; if bits32(c) != 0xa80040e0 { return 1 } }
	{ c := a32; c -= b32; if bits32(c) != 0xc4083dc0 { return 2 } }
	{ c := a32; c *= b32; if bits32(c) != 0x41b84508 { return 3 } }
	{ c := a32; c /= b32; if bits32(c) != 0xbc9ab9d3 { return 4 } }
	x32 := [3]complex32{a32, b32, mk32(0x8000, 0)}
	y32 := [3]complex32{b32, a32, mk32(0, 0x8000)}
	{ n := -x32; if bits32(n[0]) != 0x4010bfc0 { return 5 }; if bits32(n[1]) != 0xc000b800 { return 6 }; if bits32(n[2]) != 0x00008000 { return 7 } }
	{ s := x32 + y32; if bits32(s[0]) != 0xa80040e0 { return 8 }; if bits32(s[2]) != 0 { return 9 } }
	{ s := x32 * y32; if bits32(s[0]) != 0x41b84508 { return 10 }; if bits32(s[2]) != 0 { return 11 } }
	{ c := x32; c *= y32; if bits32(c[1]) != 0x41b84508 { return 12 }; c += y32; if bits32(c[0]) != 0x44dc4588 { return 13 } }
	a64 := transmute(complex64)(u64(0xC01000003FC00000))
	b64 := transmute(complex64)(u64(0x404000003F000000))
	{ c := a64; c += b64; if bits64(c) != 0x3f40000040000000 { return 14 } }
	{ c := a64; c -= b64; if bits64(c) != 0xc0a800003f800000 { return 15 } }
	{ c := a64; c *= b64; if bits64(c) != 0x4058000040f00000 { return 16 } }
	{ c := a64; c /= complex(2, 0); if bits64(c) != 0xbf9000003f400000 { return 17 } }
	{ c := a64; c += 1; if bits64(c) != 0xc010000040200000 { return 18 } }
	{ c := a64; c *= -1.5; if bits64(c) != 0x40580000c0100000 { return 19 } }
	{ c := a64; c += complex(1, 2); if bits64(c) != 0xbe80000040200000 { return 20 } }
	x64 := [3]complex64{a64, b64, transmute(complex64)(u64(0x8000000000000000))}
	y64 := [3]complex64{b64, a64, transmute(complex64)(u64(0x0000000080000000))}
	{ n := -x64; if bits64(n[0]) != 0x40100000bfc00000 { return 21 }; if bits64(n[2]) != 0x80000000 { return 22 } }
	{ s := x64 + y64; if bits64(s[0]) != 0x3f40000040000000 { return 23 }; if bits64(s[2]) != 0 { return 24 } }
	{ s := x64 - y64; if bits64(s[1]) != 0x40a80000bf800000 { return 25 } }
	{ s := x64 * y64; if bits64(s[0]) != 0x4058000040f00000 { return 26 } }
	{ c := x64; c += y64; if bits64(c[0]) != 0x3f40000040000000 { return 27 }; c = x64; c *= b64; if bits64(c[2]) != 0 { return 28 } }
	{ f: f32 = 0.5; s := x64 + f; if bits64(s[0]) != 0xc010000040000000 { return 29 }; c := x64; c += f; if bits64(c[1]) != 0x404000003f800000 { return 30 } }
	na := [2][2]complex64{{a64, a64}, {a64, a64}}
	{ n := -na; if bits64(n[0][1]) != 0x40100000bfc00000 { return 31 }; s := na + na; if bits64(s[1][0]) != 0xc090000040400000 { return 32 } }
	{ c := na; c += b64; if bits64(c[0][0]) != 0x3f40000040000000 { return 33 } }
	q := transmute(quaternion128)([4]u32{0x3f800000, 0x40000000, 0xbf800000, 0})
	qa := [3]quaternion128{q, q, q}
	{ n := -qa; t := transmute([4]u32)n[0]; if t[0] != 0xbf800000 || t[1] != 0xc0000000 || t[2] != 0x3f800000 || t[3] != 0x80000000 { return 34 } }
	{ s := qa + qa; t := transmute([4]u32)s[1]; if t[0] != 0x40000000 || t[1] != 0x40800000 || t[2] != 0xc0000000 || t[3] != 0 { return 35 } }
	{ c := qa; c *= q; t := transmute([4]u32)c[2]; if t[0] != 0 || t[1] != 0 || t[2] != 0 || t[3] != 0xc0c00000 { return 36 } }
	{ m := make(map[string]complex64); m["a"] = a64; m["a"] *= b64; m["a"] += 1; if bits64(m["a"]) != 0x4058000041080000 { return 37 } }
	return 42
}'

build_and_run_ssa complex_compound_array_ssa 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
main :: proc() -> int {
	a32 := mk32(0xc010, 0x3fc0)
	b32 := mk32(0x4000, 0x3800)
	{ c := a32; c += b32; if bits32(c) != 0xa80040e0 { return 1 } }
	{ c := a32; c -= b32; if bits32(c) != 0xc4083dc0 { return 2 } }
	{ c := a32; c *= b32; if bits32(c) != 0x41b84508 { return 3 } }
	{ c := a32; c /= b32; if bits32(c) != 0xbc9ab9d3 { return 4 } }
	x32 := [3]complex32{a32, b32, mk32(0x8000, 0)}
	y32 := [3]complex32{b32, a32, mk32(0, 0x8000)}
	{ n := -x32; if bits32(n[0]) != 0x4010bfc0 { return 5 }; if bits32(n[1]) != 0xc000b800 { return 6 }; if bits32(n[2]) != 0x00008000 { return 7 } }
	{ s := x32 + y32; if bits32(s[0]) != 0xa80040e0 { return 8 }; if bits32(s[2]) != 0 { return 9 } }
	{ s := x32 * y32; if bits32(s[0]) != 0x41b84508 { return 10 }; if bits32(s[2]) != 0 { return 11 } }
	{ c := x32; c *= y32; if bits32(c[1]) != 0x41b84508 { return 12 }; c += y32; if bits32(c[0]) != 0x44dc4588 { return 13 } }
	a64 := transmute(complex64)(u64(0xC01000003FC00000))
	b64 := transmute(complex64)(u64(0x404000003F000000))
	{ c := a64; c += b64; if bits64(c) != 0x3f40000040000000 { return 14 } }
	{ c := a64; c -= b64; if bits64(c) != 0xc0a800003f800000 { return 15 } }
	{ c := a64; c *= b64; if bits64(c) != 0x4058000040f00000 { return 16 } }
	{ c := a64; c /= complex(2, 0); if bits64(c) != 0xbf9000003f400000 { return 17 } }
	{ c := a64; c += 1; if bits64(c) != 0xc010000040200000 { return 18 } }
	{ c := a64; c *= -1.5; if bits64(c) != 0x40580000c0100000 { return 19 } }
	{ c := a64; c += complex(1, 2); if bits64(c) != 0xbe80000040200000 { return 20 } }
	x64 := [3]complex64{a64, b64, transmute(complex64)(u64(0x8000000000000000))}
	y64 := [3]complex64{b64, a64, transmute(complex64)(u64(0x0000000080000000))}
	{ n := -x64; if bits64(n[0]) != 0x40100000bfc00000 { return 21 }; if bits64(n[2]) != 0x80000000 { return 22 } }
	{ s := x64 + y64; if bits64(s[0]) != 0x3f40000040000000 { return 23 }; if bits64(s[2]) != 0 { return 24 } }
	{ s := x64 - y64; if bits64(s[1]) != 0x40a80000bf800000 { return 25 } }
	{ s := x64 * y64; if bits64(s[0]) != 0x4058000040f00000 { return 26 } }
	{ c := x64; c += y64; if bits64(c[0]) != 0x3f40000040000000 { return 27 }; c = x64; c *= b64; if bits64(c[2]) != 0 { return 28 } }
	{ f: f32 = 0.5; s := x64 + f; if bits64(s[0]) != 0xc010000040000000 { return 29 }; c := x64; c += f; if bits64(c[1]) != 0x404000003f800000 { return 30 } }
	na := [2][2]complex64{{a64, a64}, {a64, a64}}
	{ n := -na; if bits64(n[0][1]) != 0x40100000bfc00000 { return 31 }; s := na + na; if bits64(s[1][0]) != 0xc090000040400000 { return 32 } }
	{ c := na; c += b64; if bits64(c[0][0]) != 0x3f40000040000000 { return 33 } }
	q := transmute(quaternion128)([4]u32{0x3f800000, 0x40000000, 0xbf800000, 0})
	qa := [3]quaternion128{q, q, q}
	{ n := -qa; t := transmute([4]u32)n[0]; if t[0] != 0xbf800000 || t[1] != 0xc0000000 || t[2] != 0x3f800000 || t[3] != 0x80000000 { return 34 } }
	{ s := qa + qa; t := transmute([4]u32)s[1]; if t[0] != 0x40000000 || t[1] != 0x40800000 || t[2] != 0xc0000000 || t[3] != 0 { return 35 } }
	{ c := qa; c *= q; t := transmute([4]u32)c[2]; if t[0] != 0 || t[1] != 0 || t[2] != 0 || t[3] != 0xc0c00000 { return 36 } }
	{ m := make(map[string]complex64); m["a"] = a64; m["a"] *= b64; m["a"] += 1; if bits64(m["a"]) != 0x4058000041080000 { return 37 } }
	return 42
}'

# Matrix-of-complex32 arithmetic (M8.164 follow-up): per-element complex32
# ops with per-step f16 narrowing, matmul accumulating prod+acc sequentially
# over k from a zeroed accumulator. Oracle-checked bit patterns incl.
# overflow-to-inf intermediates, subnormals, signed zeros and inf lanes.
build_and_run complex32_matrix_arith 42 'package main
import "base:intrinsics"
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
RE :: proc(lo: u16) -> complex32 { return mk32(0x0000, lo) }
IM :: proc(hi: u16) -> complex32 { return mk32(hi, 0x0000) }
main :: proc() -> int {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x7bff,0x7bff); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	B : matrix[2,2]complex32
	B[0,0]=mk32(0x4000,0x4000); B[0,1]=mk32(0xbc00,0x4000); B[1,0]=mk32(0x3c00,0x3800); B[1,1]=mk32(0x0000,0x8000)
	P := A*B
	if bits32(P[0,0]) != 0x7c00fe00 { return 100 }
	if bits32(P[0,1]) != 0x7c007c00 { return 101 }
	if bits32(P[1,0]) != 0x7c00fc00 { return 102 }
	if bits32(P[1,1]) != 0xfe00fe00 { return 103 }
	S := A+B
	if bits32(S[0,0]) != 0x7bff7bff { return 104 }
	if bits32(S[0,1]) != 0x3c004200 { return 105 }
	if bits32(S[1,0]) != 0x3c003800 { return 106 }
	if bits32(S[1,1]) != 0x7c003c00 { return 107 }
	D := A-B
	if bits32(D[0,0]) != 0x7bff7bff { return 108 }
	if bits32(D[0,1]) != 0x4200bc00 { return 109 }
	if bits32(D[1,0]) != 0xbc00b800 { return 110 }
	if bits32(D[1,1]) != 0x7c003c00 { return 111 }
	D2 := B-A
	if bits32(D2[0,0]) != 0xfbfffbff { return 112 }
	if bits32(D2[0,1]) != 0xc2003c00 { return 113 }
	if bits32(D2[1,1]) != 0xfc00bc00 { return 114 }
	N := -A
	if bits32(N[0,0]) != 0xfbfffbff { return 115 }
	if bits32(N[0,1]) != 0xc000bc00 { return 116 }
	if bits32(N[1,0]) != 0x80010000 { return 117 }
	if bits32(N[1,1]) != 0xfc00bc00 { return 118 }
	CJ := conj(A)
	if bits32(CJ[0,0]) != 0xfbff7bff { return 119 }
	if bits32(CJ[0,1]) != 0xc0003c00 { return 120 }
	if bits32(CJ[1,0]) != 0x80018000 { return 121 }
	if bits32(CJ[1,1]) != 0xfc003c00 { return 122 }
	HA := A; HA[1,1]=mk32(0x3c00,0x3800)
	H := intrinsics.hadamard_product(HA, B)
	if bits32(H[0,0]) != 0x7c00fe00 { return 123 }
	if bits32(H[0,1]) != 0x42004400 { return 124 }
	if bits32(H[1,0]) != 0x00008001 { return 125 }
	if bits32(H[1,1]) != 0x00008000 { return 126 }
	va : [2]complex32; va[0]=mk32(0x7bff,0x7bff); va[1]=mk32(0x4000,0x3c00)
	vb : [2]complex32; vb[0]=mk32(0x4000,0x4000); vb[1]=mk32(0xbc00,0x4000)
	O := intrinsics.outer_product(va, vb)
	if bits32(O[0,0]) != 0x7c00fe00 { return 127 }
	if bits32(O[0,1]) != 0x7c007c00 { return 128 }
	if bits32(O[1,0]) != 0x4600c000 { return 129 }
	if bits32(O[1,1]) != 0x42004400 { return 130 }
	r13 : matrix[1,3]complex32
	r13[0,0]=RE(0x3c00); r13[0,1]=RE(0x3c00); r13[0,2]=RE(0x3c00)
	c1 : matrix[3,1]complex32
	c1[0,0]=RE(0x3c00); c1[1,0]=RE(0x1000); c1[2,0]=RE(0x1000)
	if bits32((r13*c1)[0,0]) != 0x00003c00 { return 131 }
	c2 : matrix[3,1]complex32
	c2[0,0]=RE(0x1000); c2[1,0]=RE(0x1000); c2[2,0]=RE(0x3c00)
	if bits32((r13*c2)[0,0]) != 0x00003c01 { return 132 }
	c3 : matrix[3,1]complex32
	c3[0,0]=RE(0x7bff); c3[1,0]=RE(0x7bff); c3[2,0]=RE(0xfbff)
	if bits32((r13*c3)[0,0]) != 0x00007c00 { return 133 }
	c4 : matrix[3,1]complex32
	c4[0,0]=IM(0x3c00); c4[1,0]=IM(0x1000); c4[2,0]=IM(0x1000)
	if bits32((r13*c4)[0,0]) != 0x3c000000 { return 134 }
	A23 : matrix[2,3]complex32
	A23[0,0]=mk32(0x7bff,0x7bff); A23[0,1]=mk32(0x4000,0x3c00); A23[0,2]=mk32(0x0001,0x8000)
	A23[1,0]=RE(0x3c00); A23[1,1]=RE(0x4000); A23[1,2]=RE(0xbc00)
	B32 : matrix[3,2]complex32
	B32[0,0]=mk32(0x4000,0x4000); B32[0,1]=mk32(0xbc00,0x4000)
	B32[1,0]=mk32(0x3c00,0x3800); B32[1,1]=mk32(0x0000,0x8000)
	B32[2,0]=mk32(0x7e01,0x3c00); B32[2,1]=mk32(0x4000,0x4000)
	Q := A23*B32
	if bits32(Q[0,0]) != 0x7e017e01 { return 135 }
	if bits32(Q[0,1]) != 0x7c007c00 { return 136 }
	if bits32(Q[1,0]) != 0x7e017e01 { return 137 }
	if bits32(Q[1,1]) != 0xc2000000 { return 138 }
	C3 : matrix[3,3]complex32
	for i in 0..<3 { for j in 0..<3 { C3[i,j] = mk32(u16(0x3c00 + i*0x100 + j*0x10), u16(0x4000 - i*0x100 - j*0x20)) } }
	C3[1,1] = mk32(0x7bff, 0x7bff)
	D3 := C3
	D3[0,2] = mk32(0x0001, 0x03ff); D3[2,0] = mk32(0xfc00, 0x7c00)
	P3 := C3*D3
	want3 := []u32{0xfe007c00,0x7c00fe00,0x48584274, 0xfe00fe00,0x7c00fe00,0x7c00fe00, 0xfe007c00,0x7c00fe00,0x486c3428}
	for i in 0..<3 { for j in 0..<3 {
		if bits32(P3[i,j]) != want3[i*3+j] { return 139 + i*3 + j }
	} }
	S3 := C3+D3
	wantS3 := []u32{0x40004400,0x401043e0,0x3c203fc0, 0x41004300,0x7c007c00,0x412042c0, 0xfc007c00,0x421041e0,0x422041c0}
	for i in 0..<3 { for j in 0..<3 {
		if bits32(S3[i,j]) != wantS3[i*3+j] { return 148 + i*3 + j }
	} }
	RA : #row_major matrix[2,2]complex32
	RA[0,0]=A[0,0]; RA[0,1]=A[0,1]; RA[1,0]=A[1,0]; RA[1,1]=A[1,1]
	RB : #row_major matrix[2,2]complex32
	RB[0,0]=B[0,0]; RB[0,1]=B[0,1]; RB[1,0]=B[1,0]; RB[1,1]=B[1,1]
	RP := RA*RB
	if bits32(RP[0,0]) != 0x7c00fe00 { return 157 }
	if bits32(RP[0,1]) != 0x7c007c00 { return 158 }
	if bits32(RP[1,0]) != 0x7c00fc00 { return 159 }
	if bits32(RP[1,1]) != 0xfe00fe00 { return 160 }
	C32 :: distinct complex32
	DA : matrix[2,2]C32
	DA[0,0]=C32(mk32(0x7bff,0x7bff)); DA[0,1]=C32(mk32(0x4000,0x3c00)); DA[1,0]=C32(mk32(0x0001,0x8000)); DA[1,1]=C32(mk32(0x7c00,0x3c00))
	DB : matrix[2,2]C32
	DB[0,0]=C32(mk32(0x4000,0x4000)); DB[0,1]=C32(mk32(0xbc00,0x4000)); DB[1,0]=C32(mk32(0x3c00,0x3800)); DB[1,1]=C32(mk32(0x0000,0x8000))
	DP := DA*DB
	if transmute(u32)DP[0,0] != 0x7c00fe00 { return 161 }
	if transmute(u32)DP[0,1] != 0x7c007c00 { return 162 }
	if transmute(u32)DP[1,0] != 0x7c00fc00 { return 163 }
	if transmute(u32)DP[1,1] != 0xfe00fe00 { return 164 }
	Mm : matrix[3,3]complex32
	for i in 0..<3 { for j in 0..<3 { Mm[i,j]=mk32(u16(0x3c00+i*0x100+j*0x10), u16(0x4000-j*0x100)) } }
	va3 : [3]complex32; va3[0]=mk32(0x7bff,0x7bff); va3[1]=mk32(0x4000,0x3c00); va3[2]=mk32(0x0001,0x8000)
	mv := Mm*va3
	if bits32(mv[0]) != 0x7c007c00 { return 165 }
	if bits32(mv[1]) != 0x7c00fe00 { return 166 }
	if bits32(mv[2]) != 0x7c00fe00 { return 167 }
	vm := va3*Mm
	if bits32(vm[0]) != 0x7c007c00 { return 168 }
	if bits32(vm[1]) != 0x7c00fe00 { return 169 }
	if bits32(vm[2]) != 0x7c00fe00 { return 170 }
	one : matrix[1,1]complex32; one[0,0]=mk32(0x8000,0x8000)
	two : matrix[1,1]complex32; two[0,0]=mk32(0x0000,0x3c00)
	if bits32((one*two)[0,0]) != 0x00000000 { return 171 }
	if bits32(one[0,0]*two[0,0]) != 0x80000000 { return 172 }
	C := A; C *= B
	if bits32(C[0,0]) != 0x7c00fe00 { return 173 }
	if bits32(C[1,1]) != 0xfe00fe00 { return 174 }
	C = A; C += B
	if bits32(C[0,1]) != 0x3c004200 { return 175 }
	C = A; C -= B
	if bits32(C[1,0]) != 0xbc00b800 { return 176 }
	return 42
}'

build_and_run_ssa complex32_matrix_arith_ssa 42 'package main
import "base:intrinsics"
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
RE :: proc(lo: u16) -> complex32 { return mk32(0x0000, lo) }
IM :: proc(hi: u16) -> complex32 { return mk32(hi, 0x0000) }
main :: proc() -> int {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x7bff,0x7bff); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	B : matrix[2,2]complex32
	B[0,0]=mk32(0x4000,0x4000); B[0,1]=mk32(0xbc00,0x4000); B[1,0]=mk32(0x3c00,0x3800); B[1,1]=mk32(0x0000,0x8000)
	P := A*B
	if bits32(P[0,0]) != 0x7c00fe00 { return 100 }
	if bits32(P[0,1]) != 0x7c007c00 { return 101 }
	if bits32(P[1,0]) != 0x7c00fc00 { return 102 }
	if bits32(P[1,1]) != 0xfe00fe00 { return 103 }
	S := A+B
	if bits32(S[0,0]) != 0x7bff7bff { return 104 }
	if bits32(S[0,1]) != 0x3c004200 { return 105 }
	if bits32(S[1,0]) != 0x3c003800 { return 106 }
	if bits32(S[1,1]) != 0x7c003c00 { return 107 }
	D := A-B
	if bits32(D[0,0]) != 0x7bff7bff { return 108 }
	if bits32(D[0,1]) != 0x4200bc00 { return 109 }
	if bits32(D[1,0]) != 0xbc00b800 { return 110 }
	if bits32(D[1,1]) != 0x7c003c00 { return 111 }
	D2 := B-A
	if bits32(D2[0,0]) != 0xfbfffbff { return 112 }
	if bits32(D2[0,1]) != 0xc2003c00 { return 113 }
	if bits32(D2[1,1]) != 0xfc00bc00 { return 114 }
	N := -A
	if bits32(N[0,0]) != 0xfbfffbff { return 115 }
	if bits32(N[0,1]) != 0xc000bc00 { return 116 }
	if bits32(N[1,0]) != 0x80010000 { return 117 }
	if bits32(N[1,1]) != 0xfc00bc00 { return 118 }
	CJ := conj(A)
	if bits32(CJ[0,0]) != 0xfbff7bff { return 119 }
	if bits32(CJ[0,1]) != 0xc0003c00 { return 120 }
	if bits32(CJ[1,0]) != 0x80018000 { return 121 }
	if bits32(CJ[1,1]) != 0xfc003c00 { return 122 }
	HA := A; HA[1,1]=mk32(0x3c00,0x3800)
	H := intrinsics.hadamard_product(HA, B)
	if bits32(H[0,0]) != 0x7c00fe00 { return 123 }
	if bits32(H[0,1]) != 0x42004400 { return 124 }
	if bits32(H[1,0]) != 0x00008001 { return 125 }
	if bits32(H[1,1]) != 0x00008000 { return 126 }
	va : [2]complex32; va[0]=mk32(0x7bff,0x7bff); va[1]=mk32(0x4000,0x3c00)
	vb : [2]complex32; vb[0]=mk32(0x4000,0x4000); vb[1]=mk32(0xbc00,0x4000)
	O := intrinsics.outer_product(va, vb)
	if bits32(O[0,0]) != 0x7c00fe00 { return 127 }
	if bits32(O[0,1]) != 0x7c007c00 { return 128 }
	if bits32(O[1,0]) != 0x4600c000 { return 129 }
	if bits32(O[1,1]) != 0x42004400 { return 130 }
	r13 : matrix[1,3]complex32
	r13[0,0]=RE(0x3c00); r13[0,1]=RE(0x3c00); r13[0,2]=RE(0x3c00)
	c1 : matrix[3,1]complex32
	c1[0,0]=RE(0x3c00); c1[1,0]=RE(0x1000); c1[2,0]=RE(0x1000)
	if bits32((r13*c1)[0,0]) != 0x00003c00 { return 131 }
	c2 : matrix[3,1]complex32
	c2[0,0]=RE(0x1000); c2[1,0]=RE(0x1000); c2[2,0]=RE(0x3c00)
	if bits32((r13*c2)[0,0]) != 0x00003c01 { return 132 }
	c3 : matrix[3,1]complex32
	c3[0,0]=RE(0x7bff); c3[1,0]=RE(0x7bff); c3[2,0]=RE(0xfbff)
	if bits32((r13*c3)[0,0]) != 0x00007c00 { return 133 }
	c4 : matrix[3,1]complex32
	c4[0,0]=IM(0x3c00); c4[1,0]=IM(0x1000); c4[2,0]=IM(0x1000)
	if bits32((r13*c4)[0,0]) != 0x3c000000 { return 134 }
	A23 : matrix[2,3]complex32
	A23[0,0]=mk32(0x7bff,0x7bff); A23[0,1]=mk32(0x4000,0x3c00); A23[0,2]=mk32(0x0001,0x8000)
	A23[1,0]=RE(0x3c00); A23[1,1]=RE(0x4000); A23[1,2]=RE(0xbc00)
	B32 : matrix[3,2]complex32
	B32[0,0]=mk32(0x4000,0x4000); B32[0,1]=mk32(0xbc00,0x4000)
	B32[1,0]=mk32(0x3c00,0x3800); B32[1,1]=mk32(0x0000,0x8000)
	B32[2,0]=mk32(0x7e01,0x3c00); B32[2,1]=mk32(0x4000,0x4000)
	Q := A23*B32
	if bits32(Q[0,0]) != 0x7e017e01 { return 135 }
	if bits32(Q[0,1]) != 0x7c007c00 { return 136 }
	if bits32(Q[1,0]) != 0x7e017e01 { return 137 }
	if bits32(Q[1,1]) != 0xc2000000 { return 138 }
	C3 : matrix[3,3]complex32
	for i in 0..<3 { for j in 0..<3 { C3[i,j] = mk32(u16(0x3c00 + i*0x100 + j*0x10), u16(0x4000 - i*0x100 - j*0x20)) } }
	C3[1,1] = mk32(0x7bff, 0x7bff)
	D3 := C3
	D3[0,2] = mk32(0x0001, 0x03ff); D3[2,0] = mk32(0xfc00, 0x7c00)
	P3 := C3*D3
	want3 := []u32{0xfe007c00,0x7c00fe00,0x48584274, 0xfe00fe00,0x7c00fe00,0x7c00fe00, 0xfe007c00,0x7c00fe00,0x486c3428}
	for i in 0..<3 { for j in 0..<3 {
		if bits32(P3[i,j]) != want3[i*3+j] { return 139 + i*3 + j }
	} }
	S3 := C3+D3
	wantS3 := []u32{0x40004400,0x401043e0,0x3c203fc0, 0x41004300,0x7c007c00,0x412042c0, 0xfc007c00,0x421041e0,0x422041c0}
	for i in 0..<3 { for j in 0..<3 {
		if bits32(S3[i,j]) != wantS3[i*3+j] { return 148 + i*3 + j }
	} }
	RA : #row_major matrix[2,2]complex32
	RA[0,0]=A[0,0]; RA[0,1]=A[0,1]; RA[1,0]=A[1,0]; RA[1,1]=A[1,1]
	RB : #row_major matrix[2,2]complex32
	RB[0,0]=B[0,0]; RB[0,1]=B[0,1]; RB[1,0]=B[1,0]; RB[1,1]=B[1,1]
	RP := RA*RB
	if bits32(RP[0,0]) != 0x7c00fe00 { return 157 }
	if bits32(RP[0,1]) != 0x7c007c00 { return 158 }
	if bits32(RP[1,0]) != 0x7c00fc00 { return 159 }
	if bits32(RP[1,1]) != 0xfe00fe00 { return 160 }
	C32 :: distinct complex32
	DA : matrix[2,2]C32
	DA[0,0]=C32(mk32(0x7bff,0x7bff)); DA[0,1]=C32(mk32(0x4000,0x3c00)); DA[1,0]=C32(mk32(0x0001,0x8000)); DA[1,1]=C32(mk32(0x7c00,0x3c00))
	DB : matrix[2,2]C32
	DB[0,0]=C32(mk32(0x4000,0x4000)); DB[0,1]=C32(mk32(0xbc00,0x4000)); DB[1,0]=C32(mk32(0x3c00,0x3800)); DB[1,1]=C32(mk32(0x0000,0x8000))
	DP := DA*DB
	if transmute(u32)DP[0,0] != 0x7c00fe00 { return 161 }
	if transmute(u32)DP[0,1] != 0x7c007c00 { return 162 }
	if transmute(u32)DP[1,0] != 0x7c00fc00 { return 163 }
	if transmute(u32)DP[1,1] != 0xfe00fe00 { return 164 }
	Mm : matrix[3,3]complex32
	for i in 0..<3 { for j in 0..<3 { Mm[i,j]=mk32(u16(0x3c00+i*0x100+j*0x10), u16(0x4000-j*0x100)) } }
	va3 : [3]complex32; va3[0]=mk32(0x7bff,0x7bff); va3[1]=mk32(0x4000,0x3c00); va3[2]=mk32(0x0001,0x8000)
	mv := Mm*va3
	if bits32(mv[0]) != 0x7c007c00 { return 165 }
	if bits32(mv[1]) != 0x7c00fe00 { return 166 }
	if bits32(mv[2]) != 0x7c00fe00 { return 167 }
	vm := va3*Mm
	if bits32(vm[0]) != 0x7c007c00 { return 168 }
	if bits32(vm[1]) != 0x7c00fe00 { return 169 }
	if bits32(vm[2]) != 0x7c00fe00 { return 170 }
	one : matrix[1,1]complex32; one[0,0]=mk32(0x8000,0x8000)
	two : matrix[1,1]complex32; two[0,0]=mk32(0x0000,0x3c00)
	if bits32((one*two)[0,0]) != 0x00000000 { return 171 }
	if bits32(one[0,0]*two[0,0]) != 0x80000000 { return 172 }
	C := A; C *= B
	if bits32(C[0,0]) != 0x7c00fe00 { return 173 }
	if bits32(C[1,1]) != 0xfe00fe00 { return 174 }
	C = A; C += B
	if bits32(C[0,1]) != 0x3c004200 { return 175 }
	C = A; C -= B
	if bits32(C[1,0]) != 0xbc00b800 { return 176 }
	return 42
}'

build_and_run complex32_matrix_scalar 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x7bff,0x7bff); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	s := mk32(0x4000,0x4000)
	P := s*A
	if bits32(P[0,0]) != 0x7c00fe00 { return 100 }
	if bits32(P[0,1]) != 0x4600c000 { return 101 }
	if bits32(P[1,0]) != 0x00028002 { return 102 }
	if bits32(P[1,1]) != 0x7c00fc00 { return 103 }
	P = A*2
	if bits32(P[0,0]) != 0x7c007c00 { return 104 }
	if bits32(P[0,1]) != 0x44004000 { return 105 }
	if bits32(P[1,0]) != 0xfe00fe00 { return 106 }
	if bits32(P[1,1]) != 0x7c00fe00 { return 107 }
	P = 2*A
	if bits32(P[0,0]) != 0x7c007c00 { return 108 }
	if bits32(P[0,1]) != 0xfe00fe00 { return 109 }
	if bits32(P[1,0]) != 0x00020000 { return 110 }
	if bits32(P[1,1]) != 0x7c00fe00 { return 111 }
	P = A*2.0
	if bits32(P[0,0]) != 0x7c007c00 { return 112 }
	if bits32(P[1,0]) != 0xfe00fe00 { return 113 }
	P = A+2
	if bits32(P[0,0]) != 0x7bff7bff { return 114 }
	if bits32(P[0,1]) != 0x40003c00 { return 115 }
	if bits32(P[1,0]) != 0x00010000 { return 116 }
	if bits32(P[1,1]) != 0x7c004200 { return 117 }
	P = 2+A
	if bits32(P[1,1]) != 0x7c004200 { return 118 }
	P = A-2
	if bits32(P[0,1]) != 0x40003c00 { return 119 }
	if bits32(P[1,0]) != 0x00018000 { return 120 }
	if bits32(P[1,1]) != 0x7c00bc00 { return 121 }
	P = 2-A
	if bits32(P[0,0]) != 0xfbfffbff { return 122 }
	if bits32(P[0,1]) != 0xc000bc00 { return 123 }
	if bits32(P[1,0]) != 0x80010000 { return 124 }
	if bits32(P[1,1]) != 0xfc003c00 { return 125 }
	C := A; C *= 2
	if bits32(C[0,0]) != 0x7c007c00 { return 126 }
	if bits32(C[1,0]) != 0xfe00fe00 { return 127 }
	C = A; C *= 2.0
	if bits32(C[0,1]) != 0x44004000 { return 128 }
	if bits32(C[1,1]) != 0x7c00fe00 { return 129 }
	return 42
}'

build_and_run_ssa complex32_matrix_scalar_ssa 42 'package main
mk32 :: proc(hi, lo: u16) -> complex32 { return transmute(complex32)((u32(hi) << 16) | u32(lo)) }
bits32 :: proc(c: complex32) -> u32 { return transmute(u32)c }
main :: proc() -> int {
	A : matrix[2,2]complex32
	A[0,0]=mk32(0x7bff,0x7bff); A[0,1]=mk32(0x4000,0x3c00); A[1,0]=mk32(0x0001,0x8000); A[1,1]=mk32(0x7c00,0x3c00)
	s := mk32(0x4000,0x4000)
	P := s*A
	if bits32(P[0,0]) != 0x7c00fe00 { return 100 }
	if bits32(P[0,1]) != 0x4600c000 { return 101 }
	if bits32(P[1,0]) != 0x00028002 { return 102 }
	if bits32(P[1,1]) != 0x7c00fc00 { return 103 }
	P = A*2
	if bits32(P[0,0]) != 0x7c007c00 { return 104 }
	if bits32(P[0,1]) != 0x44004000 { return 105 }
	if bits32(P[1,0]) != 0xfe00fe00 { return 106 }
	if bits32(P[1,1]) != 0x7c00fe00 { return 107 }
	P = 2*A
	if bits32(P[0,0]) != 0x7c007c00 { return 108 }
	if bits32(P[0,1]) != 0xfe00fe00 { return 109 }
	if bits32(P[1,0]) != 0x00020000 { return 110 }
	if bits32(P[1,1]) != 0x7c00fe00 { return 111 }
	P = A*2.0
	if bits32(P[0,0]) != 0x7c007c00 { return 112 }
	if bits32(P[1,0]) != 0xfe00fe00 { return 113 }
	P = A+2
	if bits32(P[0,0]) != 0x7bff7bff { return 114 }
	if bits32(P[0,1]) != 0x40003c00 { return 115 }
	if bits32(P[1,0]) != 0x00010000 { return 116 }
	if bits32(P[1,1]) != 0x7c004200 { return 117 }
	P = 2+A
	if bits32(P[1,1]) != 0x7c004200 { return 118 }
	P = A-2
	if bits32(P[0,1]) != 0x40003c00 { return 119 }
	if bits32(P[1,0]) != 0x00018000 { return 120 }
	if bits32(P[1,1]) != 0x7c00bc00 { return 121 }
	P = 2-A
	if bits32(P[0,0]) != 0xfbfffbff { return 122 }
	if bits32(P[0,1]) != 0xc000bc00 { return 123 }
	if bits32(P[1,0]) != 0x80010000 { return 124 }
	if bits32(P[1,1]) != 0xfc003c00 { return 125 }
	C := A; C *= 2
	if bits32(C[0,0]) != 0x7c007c00 { return 126 }
	if bits32(C[1,0]) != 0xfe00fe00 { return 127 }
	C = A; C *= 2.0
	if bits32(C[0,1]) != 0x44004000 { return 128 }
	if bits32(C[1,1]) != 0x7c00fe00 { return 129 }
	return 42
}'

# Matrix-of-8-byte-complex arithmetic (M8.176): complex64/complex128 lanes
# lower natively in SSA instead of falling back at the matrix element gate -
# matmul (with the direct emitter's per-step accumulator order), elementwise
# add/sub, scalar add/sub/mul on both sides, hadamard/outer products,
# matrix*vector and vector*matrix, compound assignment, #row_major layouts and
# distinct element types. Patterns are oracle-checked (the oracle agrees with
# the direct emitter on every shape here; `M * untyped-literal` and aggregate
# negation are excluded because the direct emitter diverges from the oracle
# there). NaN/inf lanes exercise the per-component float paths.
build_and_run complex64_matrix_arith 42 'package main
import "base:intrinsics"
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
main :: proc() -> int {
	A : matrix[2,2]complex64
	A[0,0]=mk64(0x3fc00000,0x40100000); A[0,1]=mk64(0xc0000000,0x40000000); A[1,0]=mk64(0x00000000,0x80000000); A[1,1]=mk64(0x7f800000,0x3f800000)
	B : matrix[2,2]complex64
	B[0,0]=mk64(0x40000000,0xc0000000); B[0,1]=mk64(0xbf800000,0x3f000000); B[1,0]=mk64(0x3f800000,0x00000000); B[1,1]=mk64(0x00000000,0x80000000)
	P := A*B
	if bits64(P[0,0]) != 0x4060000040b00000 { return 1 }
	if bits64(P[0,1]) != 0xbfc00000c0280000 { return 2 }
	if bits64(P[1,0]) != 0xffc000007f800000 { return 3 }
	if bits64(P[1,1]) != 0xffc00000ffc00000 { return 4 }
	S := A+B
	if bits64(S[0,0]) != 0x3e80000040600000 { return 5 }
	if bits64(S[0,1]) != 0x40200000c0400000 { return 6 }
	if bits64(S[1,0]) != 0x000000003f800000 { return 7 }
	if bits64(S[1,1]) != 0x3f8000007f800000 { return 8 }
	D := A-B
	if bits64(D[0,0]) != 0x40880000bf000000 { return 9 }
	if bits64(D[0,1]) != 0x3fc00000bf800000 { return 10 }
	if bits64(D[1,0]) != 0x80000000bf800000 { return 11 }
	if bits64(D[1,1]) != 0x3f8000007f800000 { return 12 }
	D2 := B-A
	if bits64(D2[0,0]) != 0xc08800003f000000 { return 13 }
	if bits64(D2[0,1]) != 0xbfc000003f800000 { return 14 }
	if bits64(D2[1,0]) != 0x000000003f800000 { return 15 }
	if bits64(D2[1,1]) != 0xbf800000ff800000 { return 16 }
	Ma := A+1
	if bits64(Ma[0,0]) != 0x4010000040200000 { return 17 }
	if bits64(Ma[1,0]) != 0x0000000000000000 { return 18 }
	Ms := 1-A
	if bits64(Ms[0,0]) != 0xc0100000bf000000 { return 19 }
	if bits64(Ms[1,0]) != 0x0000000000000000 { return 20 }
	Mm := A-1
	if bits64(Mm[1,0]) != 0x8000000000000000 { return 21 }
	CJ := conj(A)
	if bits64(CJ[0,0]) != 0xc01000003fc00000 { return 22 }
	if bits64(CJ[0,1]) != 0xc0000000c0000000 { return 23 }
	if bits64(CJ[1,0]) != 0x0000000000000000 { return 24 }
	if bits64(CJ[1,1]) != 0xbf8000007f800000 { return 25 }
	H := intrinsics.hadamard_product(A, B)
	if bits64(H[0,0]) != 0x3fc0000040f00000 { return 26 }
	if bits64(H[0,1]) != 0xc04000003f800000 { return 27 }
	if bits64(H[1,0]) != 0x0000000000000000 { return 28 }
	if bits64(H[1,1]) != 0xffc00000ffc00000 { return 29 }
	va : [2]complex64; va[0]=mk64(0x3fc00000,0x40100000); va[1]=mk64(0x00000000,0x80000000)
	vb : [2]complex64; vb[0]=mk64(0x40000000,0xc0000000); vb[1]=mk64(0xbf800000,0x3f000000)
	O := intrinsics.outer_product(va, vb)
	if bits64(O[0,0]) != 0x3fc0000040f00000 { return 30 }
	if bits64(O[0,1]) != 0xbfc00000c0280000 { return 31 }
	if bits64(O[1,0]) != 0x8000000000000000 { return 32 }
	if bits64(O[1,1]) != 0x0000000000000000 { return 33 }
	mv := A*va
	if bits64(mv[0]) != 0x40d80000c0340000 { return 34 }
	if bits64(mv[1]) != 0xffc00000ffc00000 { return 35 }
	vm := va*A
	if bits64(vm[0]) != 0x40d80000c0340000 { return 36 }
	if bits64(vm[1]) != 0xffc00000ffc00000 { return 37 }
	C := A; C *= B
	if bits64(C[1,1]) != 0xffc00000ffc00000 { return 38 }
	C = A; C += B
	if bits64(C[0,1]) != 0x40200000c0400000 { return 39 }
	C = A; C -= B
	if bits64(C[1,0]) != 0x80000000bf800000 { return 40 }
	A23 : matrix[2,3]complex64
	for i in 0..<2 { for j in 0..<3 { A23[i,j]=mk64(u32(0x3f800000+i*0x100000+j*0x10000), u32(0x40000000-j*0x100000)) } }
	B32 : matrix[3,2]complex64
	for i in 0..<3 { for j in 0..<2 { B32[i,j]=mk64(u32(0xbf800000+i*0x20000), u32(0x3f000000+j*0x40000)) } }
	Q := A23*B32
	if bits64(Q[0,0]) != 0xc0865000c0bc4500 { return 41 }
	if bits64(Q[0,1]) != 0xc084cd00c0bf1500 { return 42 }
	if bits64(Q[1,0]) != 0xc0805000c0c87500 { return 43 }
	if bits64(Q[1,1]) != 0xc07d3a00c0cb4500 { return 44 }
	RA : #row_major matrix[2,2]complex64
	RA[0,0]=A[0,0]; RA[0,1]=A[0,1]; RA[1,0]=A[1,0]; RA[1,1]=A[1,1]
	RB : #row_major matrix[2,2]complex64
	RB[0,0]=B[0,0]; RB[0,1]=B[0,1]; RB[1,0]=B[1,0]; RB[1,1]=B[1,1]
	RP := RA*RB
	if bits64(RP[0,0]) != 0x4060000040b00000 { return 45 }
	if bits64(RP[1,0]) != 0xffc000007f800000 { return 46 }
	RS := RA+RB
	if bits64(RS[0,1]) != 0x40200000c0400000 { return 47 }
	C64 :: distinct complex64
	DA : matrix[2,2]C64
	DA[0,0]=C64(A[0,0]); DA[0,1]=C64(A[0,1]); DA[1,0]=C64(A[1,0]); DA[1,1]=C64(A[1,1])
	DB : matrix[2,2]C64
	DB[0,0]=C64(B[0,0]); DB[0,1]=C64(B[0,1]); DB[1,0]=C64(B[1,0]); DB[1,1]=C64(B[1,1])
	DP := DA*DB
	if transmute(u64)DP[1,1] != 0xffc00000ffc00000 { return 48 }
	DS := DA+DB
	if transmute(u64)DS[0,1] != 0x40200000c0400000 { return 49 }
	one : matrix[1,1]complex64; one[0,0]=mk64(0x80000000,0x80000000)
	two : matrix[1,1]complex64; two[0,0]=mk64(0x00000000,0x40000000)
	if bits64((one*two)[0,0]) != 0x0000000000000000 { return 50 }
	return 42
}'

build_and_run_ssa complex64_matrix_arith_ssa 42 'package main
import "base:intrinsics"
mk64 :: proc(re, im: u32) -> complex64 { return transmute(complex64)((u64(im) << 32) | u64(re)) }
bits64 :: proc(c: complex64) -> u64 { return transmute(u64)c }
main :: proc() -> int {
	A : matrix[2,2]complex64
	A[0,0]=mk64(0x3fc00000,0x40100000); A[0,1]=mk64(0xc0000000,0x40000000); A[1,0]=mk64(0x00000000,0x80000000); A[1,1]=mk64(0x7f800000,0x3f800000)
	B : matrix[2,2]complex64
	B[0,0]=mk64(0x40000000,0xc0000000); B[0,1]=mk64(0xbf800000,0x3f000000); B[1,0]=mk64(0x3f800000,0x00000000); B[1,1]=mk64(0x00000000,0x80000000)
	P := A*B
	if bits64(P[0,0]) != 0x4060000040b00000 { return 1 }
	if bits64(P[0,1]) != 0xbfc00000c0280000 { return 2 }
	if bits64(P[1,0]) != 0xffc000007f800000 { return 3 }
	if bits64(P[1,1]) != 0xffc00000ffc00000 { return 4 }
	S := A+B
	if bits64(S[0,0]) != 0x3e80000040600000 { return 5 }
	if bits64(S[0,1]) != 0x40200000c0400000 { return 6 }
	if bits64(S[1,0]) != 0x000000003f800000 { return 7 }
	if bits64(S[1,1]) != 0x3f8000007f800000 { return 8 }
	D := A-B
	if bits64(D[0,0]) != 0x40880000bf000000 { return 9 }
	if bits64(D[0,1]) != 0x3fc00000bf800000 { return 10 }
	if bits64(D[1,0]) != 0x80000000bf800000 { return 11 }
	if bits64(D[1,1]) != 0x3f8000007f800000 { return 12 }
	D2 := B-A
	if bits64(D2[0,0]) != 0xc08800003f000000 { return 13 }
	if bits64(D2[0,1]) != 0xbfc000003f800000 { return 14 }
	if bits64(D2[1,0]) != 0x000000003f800000 { return 15 }
	if bits64(D2[1,1]) != 0xbf800000ff800000 { return 16 }
	Ma := A+1
	if bits64(Ma[0,0]) != 0x4010000040200000 { return 17 }
	if bits64(Ma[1,0]) != 0x0000000000000000 { return 18 }
	Ms := 1-A
	if bits64(Ms[0,0]) != 0xc0100000bf000000 { return 19 }
	if bits64(Ms[1,0]) != 0x0000000000000000 { return 20 }
	Mm := A-1
	if bits64(Mm[1,0]) != 0x8000000000000000 { return 21 }
	CJ := conj(A)
	if bits64(CJ[0,0]) != 0xc01000003fc00000 { return 22 }
	if bits64(CJ[0,1]) != 0xc0000000c0000000 { return 23 }
	if bits64(CJ[1,0]) != 0x0000000000000000 { return 24 }
	if bits64(CJ[1,1]) != 0xbf8000007f800000 { return 25 }
	H := intrinsics.hadamard_product(A, B)
	if bits64(H[0,0]) != 0x3fc0000040f00000 { return 26 }
	if bits64(H[0,1]) != 0xc04000003f800000 { return 27 }
	if bits64(H[1,0]) != 0x0000000000000000 { return 28 }
	if bits64(H[1,1]) != 0xffc00000ffc00000 { return 29 }
	va : [2]complex64; va[0]=mk64(0x3fc00000,0x40100000); va[1]=mk64(0x00000000,0x80000000)
	vb : [2]complex64; vb[0]=mk64(0x40000000,0xc0000000); vb[1]=mk64(0xbf800000,0x3f000000)
	O := intrinsics.outer_product(va, vb)
	if bits64(O[0,0]) != 0x3fc0000040f00000 { return 30 }
	if bits64(O[0,1]) != 0xbfc00000c0280000 { return 31 }
	if bits64(O[1,0]) != 0x8000000000000000 { return 32 }
	if bits64(O[1,1]) != 0x0000000000000000 { return 33 }
	mv := A*va
	if bits64(mv[0]) != 0x40d80000c0340000 { return 34 }
	if bits64(mv[1]) != 0xffc00000ffc00000 { return 35 }
	vm := va*A
	if bits64(vm[0]) != 0x40d80000c0340000 { return 36 }
	if bits64(vm[1]) != 0xffc00000ffc00000 { return 37 }
	C := A; C *= B
	if bits64(C[1,1]) != 0xffc00000ffc00000 { return 38 }
	C = A; C += B
	if bits64(C[0,1]) != 0x40200000c0400000 { return 39 }
	C = A; C -= B
	if bits64(C[1,0]) != 0x80000000bf800000 { return 40 }
	A23 : matrix[2,3]complex64
	for i in 0..<2 { for j in 0..<3 { A23[i,j]=mk64(u32(0x3f800000+i*0x100000+j*0x10000), u32(0x40000000-j*0x100000)) } }
	B32 : matrix[3,2]complex64
	for i in 0..<3 { for j in 0..<2 { B32[i,j]=mk64(u32(0xbf800000+i*0x20000), u32(0x3f000000+j*0x40000)) } }
	Q := A23*B32
	if bits64(Q[0,0]) != 0xc0865000c0bc4500 { return 41 }
	if bits64(Q[0,1]) != 0xc084cd00c0bf1500 { return 42 }
	if bits64(Q[1,0]) != 0xc0805000c0c87500 { return 43 }
	if bits64(Q[1,1]) != 0xc07d3a00c0cb4500 { return 44 }
	RA : #row_major matrix[2,2]complex64
	RA[0,0]=A[0,0]; RA[0,1]=A[0,1]; RA[1,0]=A[1,0]; RA[1,1]=A[1,1]
	RB : #row_major matrix[2,2]complex64
	RB[0,0]=B[0,0]; RB[0,1]=B[0,1]; RB[1,0]=B[1,0]; RB[1,1]=B[1,1]
	RP := RA*RB
	if bits64(RP[0,0]) != 0x4060000040b00000 { return 45 }
	if bits64(RP[1,0]) != 0xffc000007f800000 { return 46 }
	RS := RA+RB
	if bits64(RS[0,1]) != 0x40200000c0400000 { return 47 }
	C64 :: distinct complex64
	DA : matrix[2,2]C64
	DA[0,0]=C64(A[0,0]); DA[0,1]=C64(A[0,1]); DA[1,0]=C64(A[1,0]); DA[1,1]=C64(A[1,1])
	DB : matrix[2,2]C64
	DB[0,0]=C64(B[0,0]); DB[0,1]=C64(B[0,1]); DB[1,0]=C64(B[1,0]); DB[1,1]=C64(B[1,1])
	DP := DA*DB
	if transmute(u64)DP[1,1] != 0xffc00000ffc00000 { return 48 }
	DS := DA+DB
	if transmute(u64)DS[0,1] != 0x40200000c0400000 { return 49 }
	one : matrix[1,1]complex64; one[0,0]=mk64(0x80000000,0x80000000)
	two : matrix[1,1]complex64; two[0,0]=mk64(0x00000000,0x40000000)
	if bits64((one*two)[0,0]) != 0x0000000000000000 { return 50 }
	return 42
}'
build_and_run complex128_matrix_arith 42 'package main
import "base:intrinsics"
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }
chk :: proc(c: complex128, re, im: u64) -> bool {
	t := bits128(c)
	return t[0] == re && t[1] == im
}
main :: proc() -> int {
	A : matrix[2,2]complex128
	A[0,0]=mk128(0x3ff8000000000000,0x4002000000000000); A[0,1]=mk128(0xc000000000000000,0x4000000000000000)
	A[1,0]=mk128(0x0000000000000000,0x8000000000000000); A[1,1]=mk128(0x7ff0000000000000,0x3ff0000000000000)
	B : matrix[2,2]complex128
	B[0,0]=mk128(0x4000000000000000,0xc000000000000000); B[0,1]=mk128(0xbff0000000000000,0x3fe0000000000000)
	B[1,0]=mk128(0x3ff0000000000000,0x0000000000000000); B[1,1]=mk128(0x0000000000000000,0x8000000000000000)
	P := A*B
	if !chk(P[0,0], 0x4016000000000000, 0x400c000000000000) { return 1 }
	if !chk(P[0,1], 0xc005000000000000, 0xbff8000000000000) { return 2 }
	if !chk(P[1,0], 0x7ff0000000000000, 0xfff8000000000000) { return 3 }
	if !chk(P[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 4 }
	S := A+B
	if !chk(S[0,0], 0x400c000000000000, 0x3fd0000000000000) { return 5 }
	if !chk(S[0,1], 0xc008000000000000, 0x4004000000000000) { return 6 }
	if !chk(S[1,0], 0x3ff0000000000000, 0x0000000000000000) { return 7 }
	if !chk(S[1,1], 0x7ff0000000000000, 0x3ff0000000000000) { return 8 }
	D := A-B
	if !chk(D[0,0], 0xbfe0000000000000, 0x4011000000000000) { return 9 }
	if !chk(D[0,1], 0xbff0000000000000, 0x3ff8000000000000) { return 10 }
	if !chk(D[1,0], 0xbff0000000000000, 0x8000000000000000) { return 11 }
	if !chk(D[1,1], 0x7ff0000000000000, 0x3ff0000000000000) { return 12 }
	D2 := B-A
	if !chk(D2[0,0], 0x3fe0000000000000, 0xc011000000000000) { return 13 }
	if !chk(D2[0,1], 0x3ff0000000000000, 0xbff8000000000000) { return 14 }
	if !chk(D2[1,0], 0x3ff0000000000000, 0x0000000000000000) { return 15 }
	if !chk(D2[1,1], 0xfff0000000000000, 0xbff0000000000000) { return 16 }
	Ma := A+1
	if !chk(Ma[0,0], 0x4004000000000000, 0x4002000000000000) { return 17 }
	if !chk(Ma[1,0], 0x0000000000000000, 0x0000000000000000) { return 18 }
	Ms := 1-A
	if !chk(Ms[0,0], 0xbfe0000000000000, 0xc002000000000000) { return 19 }
	if !chk(Ms[1,0], 0x0000000000000000, 0x0000000000000000) { return 20 }
	CJ := conj(A)
	if !chk(CJ[0,0], 0x3ff8000000000000, 0xc002000000000000) { return 21 }
	if !chk(CJ[0,1], 0xc000000000000000, 0xc000000000000000) { return 22 }
	if !chk(CJ[1,0], 0x0000000000000000, 0x0000000000000000) { return 23 }
	if !chk(CJ[1,1], 0x7ff0000000000000, 0xbff0000000000000) { return 24 }
	H := intrinsics.hadamard_product(A, B)
	if !chk(H[0,0], 0x401e000000000000, 0x3ff8000000000000) { return 25 }
	if !chk(H[0,1], 0x3ff0000000000000, 0xc008000000000000) { return 26 }
	if !chk(H[1,0], 0x0000000000000000, 0x0000000000000000) { return 27 }
	if !chk(H[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 28 }
	va : [2]complex128; va[0]=A[0,0]; va[1]=A[1,0]
	vb : [2]complex128; vb[0]=B[0,0]; vb[1]=B[0,1]
	O := intrinsics.outer_product(va, vb)
	if !chk(O[0,0], 0x401e000000000000, 0x3ff8000000000000) { return 29 }
	if !chk(O[0,1], 0xc005000000000000, 0xbff8000000000000) { return 30 }
	if !chk(O[1,0], 0x0000000000000000, 0x8000000000000000) { return 31 }
	if !chk(O[1,1], 0x0000000000000000, 0x0000000000000000) { return 32 }
	mv := A*va
	if !chk(mv[0], 0xc006800000000000, 0x401b000000000000) { return 33 }
	if !chk(mv[1], 0xfff8000000000000, 0xfff8000000000000) { return 34 }
	vm := va*A
	if !chk(vm[0], 0xc006800000000000, 0x401b000000000000) { return 35 }
	if !chk(vm[1], 0xfff8000000000000, 0xfff8000000000000) { return 36 }
	C := A; C *= B
	if !chk(C[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 37 }
	C = A; C += B
	if !chk(C[0,1], 0xc008000000000000, 0x4004000000000000) { return 38 }
	M3 : matrix[3,3]complex128
	N3 : matrix[3,3]complex128
	for i in 0..<3 { for j in 0..<3 {
		M3[i,j] = mk128(0x3ff0000000000000 + u64(i*0x100000000000) - u64(j*0x20000000000), 0x4000000000000000 + u64(j*0x100000000000))
		N3[i,j] = mk128(0xbff0000000000000 + u64(j*0x30000000000), 0x3fe0000000000000 - u64(i*0x100000000000))
	} }
	P3 := M3*N3
	if !chk(P3[0,0], 0xc018053600000000, 0xc0121b5fb0000000) { return 39 }
	if !chk(P3[0,1], 0xc0180775dc000000, 0xc0121fe430000000) { return 40 }
	if !chk(P3[1,0], 0xc018107600000000, 0xc01215c260000000) { return 41 }
	if !chk(P3[1,2], 0xc01814f9f0000000, 0xc0121ecb60000000) { return 42 }
	if !chk(P3[2,0], 0xc0181c7600000000, 0xc0120fc560000000) { return 43 }
	if !chk(P3[2,2], 0xc01820fe70000000, 0xc01218ce60000000) { return 44 }
	S3 := M3+N3
	if !chk(S3[0,0], 0x0000000000000000, 0x4004000000000000) { return 45 }
	if !chk(S3[0,1], 0xbf50000000000000, 0x4004100000000000) { return 46 }
	if !chk(S3[1,0], 0x3f70000000000000, 0x4003fe0000000000) { return 47 }
	if !chk(S3[2,2], 0x3f76000000000000, 0x40041c0000000000) { return 48 }
	return 42
}'

build_and_run_ssa complex128_matrix_arith_ssa 42 'package main
import "base:intrinsics"
mk128 :: proc(re, im: u64) -> complex128 { return transmute(complex128)([2]u64{re, im}) }
bits128 :: proc(c: complex128) -> [2]u64 { return transmute([2]u64)c }
chk :: proc(c: complex128, re, im: u64) -> bool {
	t := bits128(c)
	return t[0] == re && t[1] == im
}
main :: proc() -> int {
	A : matrix[2,2]complex128
	A[0,0]=mk128(0x3ff8000000000000,0x4002000000000000); A[0,1]=mk128(0xc000000000000000,0x4000000000000000)
	A[1,0]=mk128(0x0000000000000000,0x8000000000000000); A[1,1]=mk128(0x7ff0000000000000,0x3ff0000000000000)
	B : matrix[2,2]complex128
	B[0,0]=mk128(0x4000000000000000,0xc000000000000000); B[0,1]=mk128(0xbff0000000000000,0x3fe0000000000000)
	B[1,0]=mk128(0x3ff0000000000000,0x0000000000000000); B[1,1]=mk128(0x0000000000000000,0x8000000000000000)
	P := A*B
	if !chk(P[0,0], 0x4016000000000000, 0x400c000000000000) { return 1 }
	if !chk(P[0,1], 0xc005000000000000, 0xbff8000000000000) { return 2 }
	if !chk(P[1,0], 0x7ff0000000000000, 0xfff8000000000000) { return 3 }
	if !chk(P[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 4 }
	S := A+B
	if !chk(S[0,0], 0x400c000000000000, 0x3fd0000000000000) { return 5 }
	if !chk(S[0,1], 0xc008000000000000, 0x4004000000000000) { return 6 }
	if !chk(S[1,0], 0x3ff0000000000000, 0x0000000000000000) { return 7 }
	if !chk(S[1,1], 0x7ff0000000000000, 0x3ff0000000000000) { return 8 }
	D := A-B
	if !chk(D[0,0], 0xbfe0000000000000, 0x4011000000000000) { return 9 }
	if !chk(D[0,1], 0xbff0000000000000, 0x3ff8000000000000) { return 10 }
	if !chk(D[1,0], 0xbff0000000000000, 0x8000000000000000) { return 11 }
	if !chk(D[1,1], 0x7ff0000000000000, 0x3ff0000000000000) { return 12 }
	D2 := B-A
	if !chk(D2[0,0], 0x3fe0000000000000, 0xc011000000000000) { return 13 }
	if !chk(D2[0,1], 0x3ff0000000000000, 0xbff8000000000000) { return 14 }
	if !chk(D2[1,0], 0x3ff0000000000000, 0x0000000000000000) { return 15 }
	if !chk(D2[1,1], 0xfff0000000000000, 0xbff0000000000000) { return 16 }
	Ma := A+1
	if !chk(Ma[0,0], 0x4004000000000000, 0x4002000000000000) { return 17 }
	if !chk(Ma[1,0], 0x0000000000000000, 0x0000000000000000) { return 18 }
	Ms := 1-A
	if !chk(Ms[0,0], 0xbfe0000000000000, 0xc002000000000000) { return 19 }
	if !chk(Ms[1,0], 0x0000000000000000, 0x0000000000000000) { return 20 }
	CJ := conj(A)
	if !chk(CJ[0,0], 0x3ff8000000000000, 0xc002000000000000) { return 21 }
	if !chk(CJ[0,1], 0xc000000000000000, 0xc000000000000000) { return 22 }
	if !chk(CJ[1,0], 0x0000000000000000, 0x0000000000000000) { return 23 }
	if !chk(CJ[1,1], 0x7ff0000000000000, 0xbff0000000000000) { return 24 }
	H := intrinsics.hadamard_product(A, B)
	if !chk(H[0,0], 0x401e000000000000, 0x3ff8000000000000) { return 25 }
	if !chk(H[0,1], 0x3ff0000000000000, 0xc008000000000000) { return 26 }
	if !chk(H[1,0], 0x0000000000000000, 0x0000000000000000) { return 27 }
	if !chk(H[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 28 }
	va : [2]complex128; va[0]=A[0,0]; va[1]=A[1,0]
	vb : [2]complex128; vb[0]=B[0,0]; vb[1]=B[0,1]
	O := intrinsics.outer_product(va, vb)
	if !chk(O[0,0], 0x401e000000000000, 0x3ff8000000000000) { return 29 }
	if !chk(O[0,1], 0xc005000000000000, 0xbff8000000000000) { return 30 }
	if !chk(O[1,0], 0x0000000000000000, 0x8000000000000000) { return 31 }
	if !chk(O[1,1], 0x0000000000000000, 0x0000000000000000) { return 32 }
	mv := A*va
	if !chk(mv[0], 0xc006800000000000, 0x401b000000000000) { return 33 }
	if !chk(mv[1], 0xfff8000000000000, 0xfff8000000000000) { return 34 }
	vm := va*A
	if !chk(vm[0], 0xc006800000000000, 0x401b000000000000) { return 35 }
	if !chk(vm[1], 0xfff8000000000000, 0xfff8000000000000) { return 36 }
	C := A; C *= B
	if !chk(C[1,1], 0xfff8000000000000, 0xfff8000000000000) { return 37 }
	C = A; C += B
	if !chk(C[0,1], 0xc008000000000000, 0x4004000000000000) { return 38 }
	M3 : matrix[3,3]complex128
	N3 : matrix[3,3]complex128
	for i in 0..<3 { for j in 0..<3 {
		M3[i,j] = mk128(0x3ff0000000000000 + u64(i*0x100000000000) - u64(j*0x20000000000), 0x4000000000000000 + u64(j*0x100000000000))
		N3[i,j] = mk128(0xbff0000000000000 + u64(j*0x30000000000), 0x3fe0000000000000 - u64(i*0x100000000000))
	} }
	P3 := M3*N3
	if !chk(P3[0,0], 0xc018053600000000, 0xc0121b5fb0000000) { return 39 }
	if !chk(P3[0,1], 0xc0180775dc000000, 0xc0121fe430000000) { return 40 }
	if !chk(P3[1,0], 0xc018107600000000, 0xc01215c260000000) { return 41 }
	if !chk(P3[1,2], 0xc01814f9f0000000, 0xc0121ecb60000000) { return 42 }
	if !chk(P3[2,0], 0xc0181c7600000000, 0xc0120fc560000000) { return 43 }
	if !chk(P3[2,2], 0xc01820fe70000000, 0xc01218ce60000000) { return 44 }
	S3 := M3+N3
	if !chk(S3[0,0], 0x0000000000000000, 0x4004000000000000) { return 45 }
	if !chk(S3[0,1], 0xbf50000000000000, 0x4004100000000000) { return 46 }
	if !chk(S3[1,0], 0x3f70000000000000, 0x4003fe0000000000) { return 47 }
	if !chk(S3[2,2], 0x3f76000000000000, 0x40041c0000000000) { return 48 }
	return 42
}'



# Atomics under the SSA backend, executed concurrently: xadd and the CAS-loop
# forms must be correct under contention.
build_and_run_ssa atomic_threads_ssa 42 'package main
import "core:thread"
shared: u64
flipped: u64
worker :: proc(t: ^thread.Thread) {
	for _ in 0 ..< 10_000 {
		atomic_add(&shared, 1)
		atomic_xor(&flipped, 1)
	}
}
main :: proc() -> int {
	ts: [2]^thread.Thread
	for i in 0 ..< 2 {
		ts[i] = thread.create(worker)
		thread.start(ts[i])
	}
	for i in 0 ..< 2 {
		thread.join(ts[i])
		thread.destroy(ts[i])
	}
	if shared != 20_000 { return 1 }
	if flipped % 2 != 0 { return 2 }
	return 42
}'

# or_else on every operand form the SSA lowering handles: a type assertion, a
# map index (scalar and aggregate value), an atomic compare-exchange and the
# allocation family (make/append), including the failure arm.
ssa_emit_and_run or_else_forms_ssa map_else,cas_else,alloc_else,assert_else 'package main

Pair :: struct { a, b: int }

map_else :: #force_no_inline proc() -> int {
	m := map[string]Pair{"x" = {1, 2}}
	defer delete(m)
	p := m["x"] or_else Pair{7, 7}
	q := m["y"] or_else Pair{8, 8}
	if p.a != 1 || p.b != 2 { return 1 }
	if q.a != 8 || q.b != 8 { return 2 }
	return 0
}

cas_else :: #force_no_inline proc() -> int {
	n := 10
	old := atomic_compare_exchange_strong(&n, 10, 20) or_else -1
	if old != 10 || n != 20 { return 3 }
	miss := atomic_compare_exchange_strong(&n, 10, 30) or_else -1
	if miss != -1 || n != 20 { return 4 }
	return 0
}

alloc_else :: #force_no_inline proc() -> int {
	s := make([]int, max(int)) or_else nil
	if s != nil { return 5 }
	d: [dynamic]int
	defer delete(d)
	n := append(&d, 4) or_else -1
	if n != 1 || len(d) != 1 || d[0] != 4 { return 6 }
	return 0
}

assert_else :: #force_no_inline proc() -> int {
	a: any = 42
	x := a.(int) or_else -9
	if x != 42 { return 7 }
	y := a.(f64) or_else 9.5
	if y != 9.5 { return 8 }
	return 0
}

main :: proc() -> int {
	if r := map_else(); r != 0 { return r }
	if r := cas_else(); r != 0 { return r }
	if r := alloc_else(); r != 0 { return r }
	if r := assert_else(); r != 0 { return r }
	return 42
}'

# for over a string (rune value + byte index), over a cstring (the runtime NUL
# walk) and over a string16 (UTF-16 code units), including multi-byte runes.
ssa_emit_and_run for_string_ssa count,total,cstr_sum,s16_sum,ptr_sum 'package main

count :: #force_no_inline proc(s: string) -> (runes: int, last: int) {
	for c, i in s {
		runes += 1
		last = i + int(c) - int(c)
	}
	return
}

total :: #force_no_inline proc(s: string) -> int {
	n := 0
	for c in s {
		n += int(c)
	}
	return n
}

cstr_sum :: #force_no_inline proc(s: cstring) -> int {
	n := 0
	for c, i in s {
		n += i + int(c)
	}
	return n
}

s16_sum :: #force_no_inline proc(s: string16) -> (n: int, last: int) {
	for c, i in s {
		n += int(c)
		last = i
	}
	return
}

ptr_sum :: #force_no_inline proc(s: ^string) -> (n: int, last: int) {
	for c, i in s {
		n += int(c)
		last = i
	}
	return
}

main :: proc() -> int {
	r, b := count("héllo")
	if r != 5 { return 1 }
	if b != 5 { return 2 }
	if total("héllo") != 664 { return 3 }
	if cstr_sum("abc") != 297 { return 4 }
	n, last := s16_sum("héllo 世界")
	if n <= 0 { return 5 }
	if last != 7 { return 6 }
	str := "héllo"
	pn, plast := ptr_sum(&str)
	if pn != 664 { return 7 }
	if plast != 5 { return 8 }
	return 42
}'

# component extraction (.x/.y/.z/.w through real/imag/jmag/kmag) on every
# complex and quaternion width.
ssa_emit_and_run component_ssa ca,cb,qa,qb,qc 'package main

ca :: #force_no_inline proc(z: complex128) -> f64 {
	return real(z) + imag(z)
}

cb :: #force_no_inline proc(z: complex64) -> f32 {
	return real(z) * imag(z)
}

qa :: #force_no_inline proc(q: quaternion256) -> f64 {
	return real(q) + imag(q) * 10 + jmag(q) * 100 + kmag(q) * 1000
}

qb :: #force_no_inline proc(q: quaternion128) -> f32 {
	return real(q) + imag(q) * 10 + jmag(q) * 100 + kmag(q) * 1000
}

qc :: #force_no_inline proc(q: quaternion64) -> f16 {
	return real(q) + imag(q) + jmag(q) + kmag(q)
}

main :: proc() -> int {
	if ca(complex128(1.5 + 2.5i)) != 4 { return 1 }
	if cb(complex64(3 + 4i)) != 12 { return 2 }
	if qa(quaternion256(quaternion(1, 2, 3, 4))) != 4321 { return 3 }
	if qb(quaternion128(quaternion(1, 2, 3, 4))) != 4321 { return 4 }
	if qc(quaternion64(quaternion(1, 2, 3, 4))) != 10 { return 5 }
	return 42
}'

# type_info_of with a runtime typeid: the generated type-info table lookup.
ssa_emit_and_run type_info_dynamic_ssa probe 'package main

import "base:runtime"

probe :: #force_no_inline proc(t: typeid, want: int) -> int {
	ti := (^runtime.Type_Info)(type_info_of(t))
	if ti == nil { return 1 }
	if ti.id != t { return 2 }
	if ti.size != want { return 3 }
	return 0
}

main :: proc() -> int {
	if r := probe(typeid_of(int), size_of(int)); r != 0 { return r }
	if r := probe(typeid_of(string), size_of(string)); r != 0 { return r }
	return 42
}'

# A runtime typeid outside the type table falls back to type_table[0] (like
# the reference's __type_info_of) instead of indexing out of bounds; the
# table's first entry is a valid Type_Info, never nil.
build_and_run type_info_dynamic_out_of_range 42 'package main

import "base:runtime"

main :: proc() -> int {
	if type_info_of(int) == nil { return 1 }
	if len(runtime.type_table) == 0 { return 2 }
	unknown := runtime.__type_info_of(transmute(typeid)u64(0x0123_4567_89ab_cdef))
	if unknown != runtime.type_table[0] { return 3 }
	_ = unknown.variant
	return 42
}'

build_and_run f16_scalar_ops 42 'package main
main :: proc() -> int {
	a: f16 = 6.0
	b: f16 = 4.0
	if a + b != 10.0 { return 1 }
	if a - b != 2.0 { return 2 }
	if a * b != 24.0 { return 3 }
	if a / b != 1.5 { return 4 }
	if -a != -6.0 { return 5 }
	if a > b { } else { return 6 }
	if b < a { } else { return 7 }
	if a == b { return 8 }
	if a != b { } else { return 9 }
	if f32(a) != 6.0 { return 10 }
	if f64(a) != 6.0 { return 11 }
	if f16(f32(1.5)) != 1.5 { return 12 }
	if i32(f16(3.0)) != 3 { return 13 }
	if f16(i32(4)) != 4.0 { return 14 }
	return 42
}'

build_and_run f16_values_and_procs 43 'package main
S :: struct { x: f16, y: f32, z: f16 }
double :: proc(x: f16) -> f16 { return x * 2 }
mix :: proc(a: f16, b: f32) -> f64 { return f64(a) + f64(b) }
g: f16 = 2.5
h: [2]f16
main :: proc() -> int {
	s := S{x = 1.5, y = 2.5, z = 3.5}
	if s.x + s.z != 5.0 { return 1 }
	s.x = 2.0
	t := s
	if t.z != 3.5 { return 2 }
	a: [4]f16
	for i in 0 ..< 4 { a[i] = f16(i) + 0.5 }
	sum: f16 = 0
	for v in a { sum += v }
	if sum != 8.0 { return 3 }
	sl := a[1:3]
	if sl[0] != 1.5 || sl[1] != 2.5 { return 4 }
	if double(2.5) != 5.0 { return 5 }
	if mix(0.5, 0.25) != 0.75 { return 6 }
	if g != 2.5 { return 7 }
	g = 7.5
	if g != 7.5 { return 8 }
	h[1] = 1.25
	if h[1] != 1.25 { return 9 }
	v := #simd[4]f16{1.0, 2.0, 3.0, 4.0}
	w := #simd[4]f16{0.5, 0.5, 0.5, 0.5}
	u := v + w
	if simd_extract(u, 0) != 1.5 || simd_extract(u, 3) != 4.5 { return 10 }
	return 43
}'

expect_reject float_mixed_widths "matching float operands" 'package main
main :: proc() -> int {
	a: f64 = 1.0
	b: f32 = 2.0
	x := a + b
	return 0
}'

expect_reject float_remainder "operator requires" 'package main
main :: proc() -> int {
	x := 1.5 % 1.0
	return 0
}'

build_and_run_with_binary_needle multi_library_needed 0 "multi-lib" "libm.so.6" 'package main
foreign import libc "system:c"
foreign import libm "system:m"
foreign import pthread "system:pthread"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
foreign libm { dummy_m :: proc() -> int --- }
foreign pthread { pthread_self :: proc() -> int --- }
main :: proc() {
	tid := pthread_self()
	if tid != 0 { puts("multi-lib") }
}'

build_and_run_with_binary_needle multi_library_pthread_needed 0 "multi-lib" "libpthread.so.0" 'package main
foreign import libc "system:c"
foreign import pthread "system:pthread"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
foreign pthread { pthread_self :: proc() -> int --- }
main :: proc() {
	tid := pthread_self()
	if tid != 0 { puts("multi-lib") }
}'

# A foreign library that no emitted symbol needs does not fail the build
# (like the oracle); a used symbol from it is reported at link time instead of
# being emitted as a DT_NEEDED entry the loader will reject.
expect_reject missing_custom_library "cannot find library 'libodinc_missing_test.so'" 'package main
foreign import libc "system:c"
foreign import missing "libodinc_missing_test.so"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
foreign missing { nope :: proc() -> int --- }
main :: proc() { puts("reachable"); _ = nope() }'
build_and_run unused_missing_library 42 'package main
foreign import missing "libodinc_missing_test.so"
foreign missing { nope :: proc() -> int --- }
main :: proc() -> int { return 42 }'


run_package_program() {
	local name="$1" dir="$2" want_status="$3" want_out="$4"
	if ! odinc_bin build "$dir/main.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	local output
	set +e
	output="$("$TMP/$name" 2>"$TMP/$name.runerr")"
	got=$?
	set -e
	if [[ "$got" -ne "$want_status" ]]; then
		fail_echo "FAIL $name: expected exit $want_status, got $got" >&2
		cat "$TMP/$name.runerr" >&2
		fail=$((fail + 1))
		return
	fi
	if [[ "$output" != "$want_out" ]]; then
		fail_echo "FAIL $name: stdout mismatch" >&2
		printf '  expected: %q\n  got:      %q\n' "$want_out" "$output" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (package build + run, exit $got)"
	pass=$((pass + 1))
}

expect_package_reject() {
	local name="$1" dir="$2" needle="$3"
	pkg_err="$TMP/$name.err"
	if odinc_bin build "$dir/main.odin" -o "$TMP/$name" >"$TMP/$name.out" 2>"$pkg_err"; then
		fail_echo "FAIL $name: expected package compile failure" >&2
		fail=$((fail + 1))
		return
	fi
	if ! grep -q -- "$needle" "$pkg_err"; then
		fail_echo "FAIL $name: missing package diagnostic containing '$needle'" >&2
		cat "$pkg_err" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (package rejected)"
	pass=$((pass + 1))
}

# Basic import, default package-name alias, constants and procedure calls.
PKG_BASIC="$TMP/pkg_basic"
mkdir -p "$PKG_BASIC/mathx"
cat > "$PKG_BASIC/mathx/mathx.odin" <<'EOF'
package mathx
BASE :: 40
add :: proc(a, b: int) -> int { return a + b }
EOF
cat > "$PKG_BASIC/main.odin" <<'EOF'
package main
import "mathx"
main :: proc() -> int {
	return mathx.BASE + mathx.add(1, 1)
}
EOF
run_package_program package_import_basic "$PKG_BASIC" 42 ""

# Explicit import alias.
PKG_ALIAS="$TMP/pkg_alias"
mkdir -p "$PKG_ALIAS/mathx"
cp "$PKG_BASIC/mathx/mathx.odin" "$PKG_ALIAS/mathx/mathx.odin"
cat > "$PKG_ALIAS/main.odin" <<'EOF'
package main
import mx "mathx"
main :: proc() -> int { return mx.add(mx.BASE, 2) }
EOF
run_package_program package_import_alias "$PKG_ALIAS" 42 ""

# Repeated blank imports in one file: `_` binds no name, so several imports of
# different packages may share it (the oracle accepts this), and each imported
# package is still loaded.
PKG_BLANK="$TMP/pkg_blank"
mkdir -p "$PKG_BLANK"
cat > "$PKG_BLANK/main.odin" <<'EOF'
package main
import _ "core:fmt"
import _ "core:os"
import _ "core:fmt"
main :: proc() -> int { return 0 }
EOF
run_package_program package_blank_imports "$PKG_BLANK" 0 ""

# Qualified struct types/literals, globals, constants, and transitive imports.
PKG_COMPLEX="$TMP/pkg_complex"
mkdir -p "$PKG_COMPLEX/geo" "$PKG_COMPLEX/base"
cat > "$PKG_COMPLEX/geo/geo.odin" <<'EOF'
package geo
Point :: struct { x, y: int }
ORIGIN :: 10
counter: int = 5
make :: proc() -> Point { return Point{ORIGIN, 2} }
sum :: proc(p: Point) -> int { return p.x + p.y }
EOF
cat > "$PKG_COMPLEX/base/base.odin" <<'EOF'
package base
import "../geo"
BASEVAL :: 100
calc :: proc() -> int {
	p := geo.Point{1, 2}
	q := geo.make()
	return geo.sum(p) + geo.sum(q) + BASEVAL
}
EOF
cat > "$PKG_COMPLEX/main.odin" <<'EOF'
package main
import "geo"
import b "base"
main :: proc() -> int {
	p := geo.Point{40, 2}
	geo.counter += 1
	q := geo.make()
	return geo.sum(p) + geo.sum(q) - 10 + b.calc() - b.BASEVAL + geo.counter
}
EOF
run_package_program package_import_complex "$PKG_COMPLEX" 65 ""

# Foreign declarations inside an imported package.
PKG_FOREIGN="$TMP/pkg_foreign"
mkdir -p "$PKG_FOREIGN/io"
cat > "$PKG_FOREIGN/io/io.odin" <<'EOF'
package io
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
say :: proc() { puts("from-package") }
EOF
cat > "$PKG_FOREIGN/main.odin" <<'EOF'
package main
import "io"
main :: proc() { io.say() }
EOF
run_package_program package_import_foreign "$PKG_FOREIGN" 0 "from-package"

# Negative package diagnostics.
PKG_MISSING="$TMP/pkg_missing"
mkdir -p "$PKG_MISSING"
cat > "$PKG_MISSING/main.odin" <<'EOF'
package main
import "does_not_exist"
main :: proc() {}
EOF
expect_package_reject package_missing_import "$PKG_MISSING" "could not find imported package"

PKG_MEMBER="$TMP/pkg_member"
mkdir -p "$PKG_MEMBER"
mkdir -p "$PKG_MEMBER/mathx"
cp "$PKG_BASIC/mathx/mathx.odin" "$PKG_MEMBER/mathx/mathx.odin"
cat > "$PKG_MEMBER/main.odin" <<'EOF'
package main
import "mathx"
main :: proc() -> int { return mathx.nope }
EOF
expect_package_reject package_missing_member "$PKG_MEMBER" "has no member"

PKG_CYCLE="$TMP/pkg_cycle"
mkdir -p "$PKG_CYCLE/a" "$PKG_CYCLE/b"
cat > "$PKG_CYCLE/main.odin" <<'EOF'
package main
import "a"
main :: proc() {}
EOF
cat > "$PKG_CYCLE/a/a.odin" <<'EOF'
package a
import "../b"
EOF
cat > "$PKG_CYCLE/b/b.odin" <<'EOF'
package b
import "../a"
EOF
expect_package_reject package_import_cycle "$PKG_CYCLE" "import cycle"

# Diagnostics keep the file identity of the position they point into. A
# position is a byte offset within its own file, so an error in an imported
# package must be reported as that file's line:column - not recomputed
# against the main file - and two files of one package must not be confused.
PKG_DIAG_POS="$TMP/pkg_diag_pos"
mkdir -p "$PKG_DIAG_POS/lib"
cat > "$PKG_DIAG_POS/lib/lib.odin" <<'EOF'
package lib

bad :: proc() -> int {
	x := 1
	return y + x
}
EOF
cat > "$PKG_DIAG_POS/main.odin" <<'EOF'
package main
import "lib"
main :: proc() {
	_ = lib.bad()
}
EOF
expect_package_reject package_diag_position_imported "$PKG_DIAG_POS" "lib/lib.odin:5:9:"

# The same file identity for a declaration-level diagnostic (duplicate
# top-level name): the second declaration is blamed, in its own file.
PKG_DIAG_POS_DECL="$TMP/pkg_diag_pos_decl"
mkdir -p "$PKG_DIAG_POS_DECL/lib"
cat > "$PKG_DIAG_POS_DECL/lib/lib.odin" <<'EOF'
package lib
K :: 1
K :: 2
EOF
cat > "$PKG_DIAG_POS_DECL/main.odin" <<'EOF'
package main
import "lib"
main :: proc() {
	_ = lib.K
}
EOF
expect_package_reject package_diag_position_imported_decl "$PKG_DIAG_POS_DECL" "lib/lib.odin:3:1:"

# A directory entry: every entry file has its own file identity. The error is
# in the second entry file, and the first (alphabetically) is the one the old
# fallback used to blame everything on.
PKG_DIAG_POS_ENTRY="$TMP/pkg_diag_pos_entry"
mkdir -p "$PKG_DIAG_POS_ENTRY"
cat > "$PKG_DIAG_POS_ENTRY/aaa.odin" <<'EOF'
package main
helper :: proc() -> int {
	return 1
}
EOF
cat > "$PKG_DIAG_POS_ENTRY/main.odin" <<'EOF'
package main
main :: proc() {
	_ = bad_name
}
EOF
if odinc_bin build "$PKG_DIAG_POS_ENTRY" -o "$TMP/pkg_diag_pos_entry_bin" >"$TMP/pkg_diag_pos_entry.out" 2>"$TMP/pkg_diag_pos_entry.err"; then
	fail_echo "FAIL package_diag_position_entry_file: expected compile failure" >&2
	fail=$((fail + 1))
elif ! grep -q -- "main.odin:3:6:" "$TMP/pkg_diag_pos_entry.err"; then
	fail_echo "FAIL package_diag_position_entry_file: missing diagnostic containing 'main.odin:3:6:'" >&2
	cat "$TMP/pkg_diag_pos_entry.err" >&2
	fail=$((fail + 1))
else
	echo "ok   package_diag_position_entry_file (package rejected)"
	pass=$((pass + 1))
fi

build_and_run bool_byte_layout 42 'package main
B :: struct { a: bool, b: bool, x: int }
flip :: proc(x: bool) -> bool { return !x }
main :: proc() -> int {
	b := B{true, false, 40}
	c := b
	c.a = false
	c.b = true
	if !b.a || b.b || c.a || !c.b || c.x != 40 { return 1 }
	arr := [3]bool{true, false, true}
	brr := arr
	brr[1] = true
	if !arr[0] || arr[1] || !brr[1] { return 2 }
	f := true
	p := &f
	p^ = false
	if f { return 3 }
	if flip(true) || !flip(false) { return 4 }
	return 42
}'

build_and_run bool_stack_params 43 'package main
count :: proc(a, b, c, d, e, f, g: bool) -> int {
	n := 0
	if a { n += 1 }
	if b { n += 1 }
	if c { n += 1 }
	if d { n += 1 }
	if e { n += 1 }
	if f { n += 1 }
	if g { n += 1 }
	return n
}
main :: proc() -> int {
	if count(true, false, true, false, true, false, true) == 4 { return 43 }
	return 0
}'

PKG_MULTI="$TMP/pkg_multi"
mkdir -p "$PKG_MULTI/lib/extra"
cat > "$PKG_MULTI/lib/extra/extra.odin" <<'EOF'
package extra
EXTRA :: 2
EOF
cat > "$PKG_MULTI/lib/a.odin" <<'EOF'
package lib
BASE :: 40
Point :: struct { x, y: int }
sum :: proc(p: Point) -> int { return p.x + p.y }
EOF
cat > "$PKG_MULTI/lib/b.odin" <<'EOF'
package lib
import "extra"
make :: proc() -> Point { return Point{BASE, extra.EXTRA} }
EOF
cat > "$PKG_MULTI/main.odin" <<'EOF'
package main
import "lib"
main :: proc() -> int {
	p := lib.make()
	return lib.sum(p)
}
EOF
run_package_program package_multifile "$PKG_MULTI" 42 ""

# An imported package procedure that shares its base name with an intrinsic
# (`read_cycle_counter`) must not capture the intrinsic call: `__builtin$`
# names are intrinsic callees, never package symbols, so the lowest-package
# fallback that resolves runtime builtins must not match them.
PKG_INTRINSIC_SHADOW="$TMP/pkg_intrinsic_shadow"
mkdir -p "$PKG_INTRINSIC_SHADOW/lib"
cat > "$PKG_INTRINSIC_SHADOW/lib/lib.odin" <<'EOF'
package lib
read_cycle_counter :: proc(b: ^int, t: int) -> int { return b^ + t }
EOF
cat > "$PKG_INTRINSIC_SHADOW/main.odin" <<'EOF'
package main
import "base:intrinsics"
import "lib"
main :: proc() -> int {
	x := intrinsics.read_cycle_counter()
	_ = x
	v := 40
	return lib.read_cycle_counter(&v, 2)
}
EOF
run_package_program package_intrinsic_shadow "$PKG_INTRINSIC_SHADOW" 42 ""

# The compiler must be able to check its own packages: a call to a package
# procedure that shares a name with a type-taking intrinsic (`align_of(t, id)`)
# is encoded by the parser as an intrinsic argument when the declaration is not
# yet known in file order; the checker must fall back to an ordinary value
# expression instead of reporting "unsupported type 't'".
if odinc_bin check "$ROOT/src/types" -no-entry-point 2>"$TMP/selfcheck_types.err"; then
	echo "ok   selfcheck_types_package"
	pass=$((pass + 1))
else
	fail_echo "FAIL selfcheck_types_package" >&2
	cat "$TMP/selfcheck_types.err" >&2 || true
	fail=$((fail + 1))
fi

# A proc literal stored in a constant is re-checked in every module that uses
# the constant (its proc value cannot live in the const byte image), but its
# @(static)/@(thread_local) locals are one variable per declaration, shared
# across all of those instances.
PKG_STATIC_LITERAL="$TMP/pkg_static_literal"
mkdir -p "$PKG_STATIC_LITERAL/a" "$PKG_STATIC_LITERAL/b"
cat > "$PKG_STATIC_LITERAL/a/a.odin" <<'EOF'
package a

H :: [1]proc() -> [3]int{
	proc() -> [3]int {
		@(static) n: int
		@(thread_local) t: int
		@(static) v: any = 40
		n += 1
		t += 1
		return {n, t, v.(int)}
	},
}
EOF
cat > "$PKG_STATIC_LITERAL/b/b.odin" <<'EOF'
package b

import "../a"

call :: proc() -> [3]int {
	h := a.H
	return h[0]()
}
EOF
cat > "$PKG_STATIC_LITERAL/main.odin" <<'EOF'
package main

import "a"
import "b"

check :: proc(got: [3]int, want_n, want_t: int) -> bool {
	return got[0] == want_n && got[1] == want_t && got[2] == 40
}

main :: proc() -> int {
	h := a.H
	if !check(h[0](), 1, 1) { return 1 }
	if !check(b.call(), 2, 2) { return 2 }
	if !check(h[0](), 3, 3) { return 3 }
	if !check(b.call(), 4, 4) { return 4 }
	return 42
}
EOF
run_package_program package_static_literal_shared "$PKG_STATIC_LITERAL" 42 ""

# Slice constants imported from another package, as explicit and inferred
# global initializers.
PKG_SLICE_CONST="$TMP/pkg_slice_const"
mkdir -p "$PKG_SLICE_CONST/lib"
cat > "$PKG_SLICE_CONST/lib/lib.odin" <<'EOF'
package lib

VALUES :: []int{10, 20, 12}
EOF
cat > "$PKG_SLICE_CONST/main.odin" <<'EOF'
package main

import "lib"

g: []int = lib.VALUES
gi := lib.VALUES

main :: proc() -> int {
	if len(g) != 3 || len(gi) != 3 { return 1 }
	if g[0] + g[1] + g[2] != 42 { return 2 }
	if gi[0] + gi[1] + gi[2] != 42 { return 3 }
	return 42
}
EOF
run_package_program package_slice_const "$PKG_SLICE_CONST" 42 ""

PKG_FILE_ALIAS="$TMP/pkg_file_alias"
mkdir -p "$PKG_FILE_ALIAS/a" "$PKG_FILE_ALIAS/b" "$PKG_FILE_ALIAS/multi"
cat > "$PKG_FILE_ALIAS/a/a.odin" <<'EOF'
package a
VAL :: 10
EOF
cat > "$PKG_FILE_ALIAS/b/b.odin" <<'EOF'
package b
VAL :: 20
EOF
cat > "$PKG_FILE_ALIAS/multi/x.odin" <<'EOF'
package multi
import q "../a"
fx :: proc() -> int { return q.VAL }
EOF
cat > "$PKG_FILE_ALIAS/multi/y.odin" <<'EOF'
package multi
import q "../b"
fy :: proc() -> int { return q.VAL }
EOF
cat > "$PKG_FILE_ALIAS/main.odin" <<'EOF'
package main
import "multi"
main :: proc() -> int {
	if multi.fx() + multi.fy() != 30 { return 1 }
	return 42
}
EOF
run_package_program package_file_scoped_aliases "$PKG_FILE_ALIAS" 42 ""

# `#+private` makes a file's declarations package-private: other files of the
# package can use them, importers cannot.
PKG_PRIVATE="$TMP/pkg_private"
mkdir -p "$PKG_PRIVATE/lib"
cat > "$PKG_PRIVATE/lib/a.odin" <<'EOF'
#+private
package lib
secret :: proc() -> int { return 40 }
EOF
cat > "$PKG_PRIVATE/lib/b.odin" <<'EOF'
package lib
answer :: proc() -> int { return secret() + 2 }
EOF
cat > "$PKG_PRIVATE/main.odin" <<'EOF'
package main
import "lib"
main :: proc() -> int { return lib.answer() }
EOF
run_package_program package_private_cross_file "$PKG_PRIVATE" 42 ""

PKG_PRIVATE_MEMBER="$TMP/pkg_private_member"
mkdir -p "$PKG_PRIVATE_MEMBER/lib"
cp "$PKG_PRIVATE/lib/a.odin" "$PKG_PRIVATE_MEMBER/lib/a.odin"
cp "$PKG_PRIVATE/lib/b.odin" "$PKG_PRIVATE_MEMBER/lib/b.odin"
cat > "$PKG_PRIVATE_MEMBER/main.odin" <<'EOF'
package main
import "lib"
main :: proc() -> int { return lib.secret() }
EOF
expect_package_reject package_private_member_reject "$PKG_PRIVATE_MEMBER" "has no member 'secret'"

# Bare `@(private)` is package-private too, not public.
PKG_PRIVATE_ATTR="$TMP/pkg_private_attr"
mkdir -p "$PKG_PRIVATE_ATTR/lib"
cat > "$PKG_PRIVATE_ATTR/lib/lib.odin" <<'EOF'
package lib
@(private)
hidden :: proc() -> int { return 1 }
shown :: proc() -> int { return hidden() }
EOF
cat > "$PKG_PRIVATE_ATTR/main.odin" <<'EOF'
package main
import "lib"
main :: proc() -> int { return lib.hidden() }
EOF
expect_package_reject package_private_attr_reject "$PKG_PRIVATE_ATTR" "has no member 'hidden'"

# `#+private file` is visible only inside its own file.
PKG_FILE_PRIVATE="$TMP/pkg_file_private"
mkdir -p "$PKG_FILE_PRIVATE/lib"
cat > "$PKG_FILE_PRIVATE/lib/a.odin" <<'EOF'
#+private file
package lib
file_secret :: proc() -> int { return 1 }
EOF
cat > "$PKG_FILE_PRIVATE/lib/b.odin" <<'EOF'
package lib
use :: proc() -> int { return file_secret() }
EOF
cat > "$PKG_FILE_PRIVATE/main.odin" <<'EOF'
package main
import "lib"
main :: proc() -> int { return lib.use() }
EOF
expect_package_reject package_file_private_other_file "$PKG_FILE_PRIVATE" "undeclared procedure 'file_secret'"

PKG_MISMATCH="$TMP/pkg_mismatch"
mkdir -p "$PKG_MISMATCH/bad"
cat > "$PKG_MISMATCH/bad/a.odin" <<'EOF'
package bad
A :: 1
EOF
cat > "$PKG_MISMATCH/bad/b.odin" <<'EOF'
package wrong
B :: 2
EOF
cat > "$PKG_MISMATCH/main.odin" <<'EOF'
package main
import "bad"
main :: proc() {}
EOF
expect_package_reject package_name_mismatch "$PKG_MISMATCH" "package name mismatch"

build_and_run_output variadic_printf 0 "42 ok 2.5" 'package main
foreign import libc "system:c"
foreign libc { printf :: proc(format: cstring, args: ..any) -> i32 --- }
main :: proc() {
	printf("%d %s %.1f", 42, "ok", 2.5)
}'

build_and_run_output variadic_f32_promotion 0 "2.5" "package main
foreign import libc \"system:c\"
foreign libc { printf :: proc(format: cstring, args: ..any) -> i32 --- }
main :: proc() {
	x: f32 = 2.5
	printf(\"%.1f\", x)
}"

build_and_run variadic_by_name_slice 42 'package main
f :: proc(args: ..int) -> int { return len(args) }
main :: proc() -> int { if f(args = []int{1, 2}) != 2 { return 1 } return 42 }'

PKG_DIAG_PARSE="$TMP/pkg_diag_parse"
mkdir -p "$PKG_DIAG_PARSE/bad"
cat > "$PKG_DIAG_PARSE/bad/bad.odin" <<'EOF'
package bad
x := 1 +
EOF
cat > "$PKG_DIAG_PARSE/main.odin" <<'EOF'
package main
import "bad"
main :: proc() {}
EOF
expect_package_reject package_parse_error_file "$PKG_DIAG_PARSE" "$PKG_DIAG_PARSE/bad/bad.odin:"

build_and_run keyed_struct_literals 42 'package main
P :: struct { x, y: int }
S :: struct { a: P, z: int }
main :: proc() -> int {
	p := P{y = 2}
	if p.x != 0 || p.y != 2 { return 1 }
	q := P{y = 4, x = 3}
	if q.x != 3 || q.y != 4 { return 2 }
	s := S{z = 7, a = P{x = 5}}
	if s.a.x != 5 || s.a.y != 0 || s.z != 7 { return 3 }
	return 42
}'

expect_reject keyed_unknown_field "has no field" 'package main
P :: struct { x: int }
main :: proc() { p := P{y = 1} }'

expect_reject keyed_duplicate_field "duplicate field" 'package main
P :: struct { x: int }
main :: proc() { p := P{x = 1, x = 2} }'

expect_reject keyed_then_positional_rejected "cannot mix keyed and positional" 'package main
P :: struct { x, y: int }
main :: proc() { p := P{x = 1, 2} }'

build_and_run string_ordered_comparisons 42 'package main
LT :: "ab" < "abc"
main :: proc() -> int {
	if !("abc" < "abd") { return 1 }
	if !("ab" < "abc") { return 2 }
	if !("" < "a") { return 3 }
	if !("abc" >= "abc") { return 4 }
	if !("b" > "abc") { return 5 }
	if !("abc" <= "abc") { return 6 }
	if !("abd" > "abc") { return 7 }
	if !LT { return 8 }
	return 42
}'

build_and_run numeric_conversions 42 'package main
main :: proc() -> int {
	if f64(42) != 42.0 { return 1 }
	if f32(3) != 3.0 { return 2 }
	if int(2.9) != 2 { return 3 }
	if int(-2.9) != -2 { return 4 }
	if u8(257) != 1 { return 5 }
	if u8(-1) != 255 { return 6 }
	if f64(u8(300)) != 44.0 { return 7 }
	if f32(1.5) + f32(2.5) != 4.0 { return 8 }
	if f64(f32(1.5)) != 1.5 { return 9 }
	if int(f64(7)) != 7 { return 10 }
	return 42
}'

expect_reject conversion_non_numeric "conversion requires a numeric argument" 'package main
main :: proc() -> int { x := f64(true); return 0 }'

build_and_run sse_aggregate_abi 42 'package main
P :: struct { x: f64, y: int }
Q :: struct { a: int, b: f64 }
R :: struct { a: f64, b: f64 }
mkP :: proc() -> P { return P{40.0, 2} }
mkQ :: proc() -> Q { return Q{3, 4.5} }
mkR :: proc() -> R { return R{1.5, 2.5} }
sumP :: proc(p: P) -> f64 { return p.x + f64(p.y) }
sumQ :: proc(q: Q) -> f64 { return q.b + f64(q.a) }
sumR :: proc(r: R) -> f64 { return r.a + r.b }
main :: proc() -> int {
	if sumP(mkP()) != 42.0 { return 1 }
	if sumQ(mkQ()) != 7.5 { return 2 }
	if sumR(mkR()) != 4.0 { return 3 }
	p := mkP()
	q := P{0.0, 99}
	r := p
	r.y = 100
	if p.y != 2 || r.y != 100 || q.y != 99 { return 4 }
	return 42
}'

build_and_run sse_array_and_large_aggregates 42 'package main
Big :: struct { a: f64, b: f64, c: f64 }
sumarr :: proc(a: [2]f64) -> f64 { return a[0] + a[1] }
mkarr :: proc() -> [2]f64 { return [2]f64{20.0, 22.0} }
mkbig :: proc() -> Big { return Big{10.0, 20.0, 12.0} }
sumbig :: proc(b: Big) -> f64 { return b.a + b.b + b.c }
main :: proc() -> int {
	if sumarr(mkarr()) != 42.0 { return 1 }
	if sumbig(mkbig()) != 42.0 { return 2 }
	return 42
}'

build_and_run_output defer_lifo_order 0 $'A\nB\nC' 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() {
	puts("A")
	defer puts("C")
	defer puts("B")
}'

build_and_run_output defer_in_when_is_proc_scoped 0 $'body\nafter\ninner\ndefer' 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() {
	when true {
		defer puts("defer")
		puts("body")
		when ODIN_OS == .Linux {
			defer puts("inner")
		}
	}
	puts("after")
}'

build_and_run atomic_compare_exchange_old_value 42 'package main
import "core:sync"
main :: proc() -> int {
	x: u32 = 5
	old := sync.atomic_compare_exchange_strong_explicit(&x, 5, 9, .Seq_Cst, .Seq_Cst)
	if old != 5 { return 1 }
	if x != 9 { return 2 }
	failed := sync.atomic_compare_exchange_strong_explicit(&x, 5, 1, .Seq_Cst, .Seq_Cst)
	if failed != 9 { return 3 }
	if x != 9 { return 4 }
	v, ok := sync.atomic_compare_exchange_strong_explicit(&x, 9, 7, .Seq_Cst, .Seq_Cst)
	if v != 9 || !ok { return 5 }
	v2, ok2 := sync.atomic_compare_exchange_strong_explicit(&x, 9, 3, .Seq_Cst, .Seq_Cst)
	if v2 != 7 || ok2 { return 6 }
	if x != 7 { return 7 }
	return 42
}'

build_and_run defer_return_value 43 'package main
counter: int = 0
bump :: proc() { counter += 1 }
f :: proc() -> int {
	defer bump()
	return 42
}
main :: proc() -> int {
	if f() != 42 { return 1 }
	if counter != 1 { return 2 }
	return 43
}'

build_and_run defer_loop_break_continue 3 'package main
add :: proc(p: ^int) { p^ += 1 }
run :: proc() -> int {
	n := 0
	for i := 0; i < 3; i += 1 {
		defer add(&n)
		if i == 1 { continue }
		if i == 2 { break }
	}
	return n
}
main :: proc() -> int { return run() }'

# A label on a block is a break target only: it must not be copied onto a
# for loop inside the block, which used to hide the loop's own label.
build_and_run block_label_keeps_loop_label 3 'package main
run :: proc() -> int {
	n := 0
	L1: {
		L2: for i := 0; i < 3; i += 1 {
			n += 1
			continue L2
		}
		break L1
	}
	return n
}
main :: proc() -> int { return run() }'

expect_reject continue_block_label "unknown loop label 'L1'" 'package main
main :: proc() {
	L1: {
		for i := 0; i < 3; i += 1 {
			continue L1
		}
	}
}'

# An unlabeled `break` leaves the innermost loop or switch, never a labeled
# if/block: the loop body's defer runs once, at the break, not per iteration.
build_and_run defer_break_labeled_if 1 'package main
add :: proc(p: ^int) { p^ += 1 }
run :: proc() -> int {
	n := 0
	for i in 0..<3 {
		defer add(&n)
		L1: if true {
			break
		}
	}
	return n
}
main :: proc() -> int { return run() }'

# The same program through the SSA backend, whose lowerer had the same
# unlabeled-break conflation.
build_and_run_ssa defer_break_labeled_if_ssa 1 'package main
add :: proc(p: ^int) { p^ += 1 }
run :: proc() -> int {
	n := 0
	for i in 0..<3 {
		defer add(&n)
		L1: if true {
			break
		}
	}
	return n
}
main :: proc() -> int { return run() }'

# #branch_location is the location of the branch that runs the defer, not the
# defer's own location: each return sees its own line.
build_and_run branch_location_defer 0 'package main
returns_at :: proc(early: bool, got: ^i32) -> (expected: i32) {
	defer got^ = #branch_location.line
	if early {
		return #line
	}
	return #line
}
main :: proc() -> int {
	got: i32
	e1 := returns_at(true, &got)
	if got != e1 { return 1 }
	e2 := returns_at(false, &got)
	if got != e2 { return 2 }
	if e1 == e2 { return 3 }
	return 0
}'

build_and_run_ssa branch_location_defer_ssa 0 'package main
returns_at :: proc(early: bool, got: ^i32) -> (expected: i32) {
	defer got^ = #branch_location.line
	if early {
		return #line
	}
	return #line
}
main :: proc() -> int {
	got: i32
	e1 := returns_at(true, &got)
	if got != e1 { return 1 }
	e2 := returns_at(false, &got)
	if got != e2 { return 2 }
	if e1 == e2 { return 3 }
	return 0
}'

# Outside a defer the directive is rejected, like the oracle.
expect_reject branch_location_outside_defer "#branch_location may only be used within a 'defer' statement" 'package main
main :: proc() {
	x := #branch_location.line
	_ = x
}'

# A label on an `if` is in scope in its else branch too.
build_and_run break_labeled_if_else 3 'package main
run :: proc() -> int {
	n := 0
	for i in 0..<3 {
		L2: if true {
		} else {
			break L2
		}
		n += 1
	}
	return n
}
main :: proc() -> int { return run() }'

# Without a loop or switch, an unlabeled `break` is rejected even inside a
# labeled if (the label alone is not a target for it).
expect_reject break_in_labeled_if_without_loop "only allowed inside a loop or switch" 'package main
main :: proc() {
	L: if true {
		break
	}
}'

# `fallthrough` needs a switch, not just a loop.
expect_reject fallthrough_in_loop "only allowed inside a switch" 'package main
main :: proc() {
	for i in 0..<2 {
		fallthrough
	}
}'

# Constant case values must be distinct, even in a tagged bool switch.
expect_reject duplicate_switch_case "Duplicate case 'false'" 'package main
main :: proc() {
	value := false
	switch value {
	case false:
	case false:
	}
}'


# A generic instantiation inside a switch case must not clobber the switch
# bookkeeping: a later fallthrough in the same procedure is still legal.
build_and_run switch_generic_then_fallthrough 42 'package main
gen :: proc(x: $T) -> T { return x }
main :: proc() -> int {
	n := 0
	switch n {
	case 0:
		n = gen(40)
	case 1:
		fallthrough
	case:
		n += 1
	}
	if n == 40 { return 42 }
	return 1
}'

# An unlabeled `or_break` leaves the innermost loop or switch, like `break`,
# not a labeled block between them.
build_and_run or_break_skips_labeled_block 7 'package main
fallible :: proc(b: bool) -> (int, bool) {
	if b { return 5, true }
	return 0, false
}
run :: proc() -> int {
	n := 0
	for i in 0..<3 {
		L1: {
			if true {
				v := fallible(false) or_break
				n += v
			}
		}
		n += 9
	}
	n += 7
	return n
}
main :: proc() -> int { return run() }'

build_and_run_ssa or_break_skips_labeled_block_ssa 7 'package main
fallible :: proc(b: bool) -> (int, bool) {
	if b { return 5, true }
	return 0, false
}
run :: proc() -> int {
	n := 0
	for i in 0..<3 {
		L1: {
			if true {
				v := fallible(false) or_break
				n += v
			}
		}
		n += 9
	}
	n += 7
	return n
}
main :: proc() -> int { return run() }'

# A `fallthrough` out of a case runs that case's defers before the next case
# body (the direct emitter emits them textually; the SSA lowerer branched
# away and dropped them).
build_and_run_ssa defer_fallthrough_ssa 57 "package main
mark :: proc(p: ^int, k: int) { p^ = p^*10 + k }
run :: proc() -> int {
	n := 0
	switch n % 3 {
	case 0:
		defer mark(&n, 5)
		fallthrough
	case 1:
		mark(&n, 7)
	}
	return n
}
main :: proc() -> int { return run() }"


# A `continue` in a `for ... in string` loop used to run the body's defers
# twice: once inline on the continue path and again after the continue
# target label, which was bound before the defers were popped.
build_and_run defer_string_loop_continue 3 "package main
add :: proc(p: ^int) { p^ += 1 }
run :: proc() -> int {
	n := 0
	for c in \"abc\" {
		defer add(&n)
		if c == 'a' { continue }
		if c == 'b' { continue }
		break
	}
	return n
}
main :: proc() -> int { return run() }"


build_and_run compile_time_type_queries 42 'package main
P :: struct { a: u8, b: int, c: bool }
SIZE_P :: size_of(P)
ALIGN_P :: align_of(P)
OFF_B :: offset_of(P, b)
main :: proc() -> int {
	if size_of(int) != 8 { return 1 }
	if size_of(u8) != 1 { return 2 }
	if align_of(P) != 8 { return 3 }
	if SIZE_P != 24 || ALIGN_P != 8 { return 4 }
	if offset_of(P, a) != 0 { return 5 }
	if offset_of(P, b) != 8 { return 6 }
	if offset_of(P, "c") != 16 { return 7 }
	if OFF_B != 8 { return 8 }
	return 42
}'

expect_reject size_of_unknown_type "unknown type" 'package main
main :: proc() { x := size_of(Nope) }'

expect_reject offset_of_unknown_field "has no field" 'package main
P :: struct { x: int }
main :: proc() { x := offset_of(P, y) }'

build_and_run string_concatenation 42 'package main
G :: "ab"
H := "cd"
main :: proc() -> int {
	a := "hello"
	b := " "
	c := "world"
	s := a + b + c
	if len(s) != 11 { return 1 }
	if s != "hello world" { return 2 }
	if G + H != "abcd" { return 3 }
	if "" + "foo" + G[1:] != "foob" { return 4 }
	t := s[6:] + "!"
	if t != "world!" { return 5 }
	arr := [2]string{"x", "y"}
	if arr[0] + arr[1] != "xy" { return 6 }
	return 42
}'

build_and_run_output string_concatenation_printf 0 "hi!" 'package main
foreign import libc "system:c"
foreign libc { printf :: proc(format: cstring, args: ..any) -> i32 --- }
main :: proc() {
	a := "hi"
	b := "!"
	printf("%s", cstring(a + b))
}'

build_and_run multiple_returns_basic 42 'package main
swap :: proc(a, b: int) -> (int, int) { return b, a }
divmod :: proc(n, d: int) -> (int, int) { return n / d, n % d }
main :: proc() -> int {
	x, y := swap(1, 2)
	if x != 2 || y != 1 { return 1 }
	q, r := divmod(100, 7)
	if q != 14 || r != 2 { return 2 }
	a := 10
	b := 20
	a, b = swap(a, b)
	if a != 20 || b != 10 { return 3 }
	a, b = b, a
	if a != 10 || b != 20 { return 4 }
	return 42
}'

build_and_run return_address_of_map_index 42 'package main
V :: struct { x: int }
lookup :: proc(m: ^map[int]V, k: int) -> (^V, bool) {
	return &m[k]
}
main :: proc() -> int {
	m := make(map[int]V)
	defer delete(m)
	m[1] = V{42}
	v, ok := lookup(&m, 1)
	if !ok || v == nil || v.x != 42 { return 1 }
	_, missing := lookup(&m, 2)
	if missing { return 2 }
	return 42
}'

build_and_run named_results 42 'package main
f :: proc(x: int) -> (sum: int, count: int) {
	sum = x
	count = 1
	if x > 0 {
		sum += 10
		count += 1
	}
	return
}
g :: proc(x: int) -> (a: int, b: string) {
	a = x
	b = "hi"
	return
}
main :: proc() -> int {
	s, c := f(30)
	if s != 40 || c != 2 { return 1 }
	a, b := g(41)
	if a != 41 || b != "hi" { return 2 }
	return 42
}'

build_and_run multiple_returns_mixed_types 42 'package main
P :: struct { x, y: int }
mk :: proc() -> (string, f64, P) {
	return "ok", 2.5, P{40, 2}
}
main :: proc() -> int {
	s, f, p := mk()
	if s != "ok" || f != 2.5 { return 1 }
	if p.x + p.y != 42 { return 2 }
	return 42
}'

build_and_run multiple_returns_defer 42 'package main
counter: int = 0
bump :: proc() { counter += 1 }
f :: proc() -> (int, int) {
	defer bump()
	return 40, 2
}
main :: proc() -> int {
	a, b := f()
	if counter != 1 { return 1 }
	if a + b != 42 { return 2 }
	return 42
}'

build_and_run switch_tagged 42 'package main
classify :: proc(x: int) -> int {
	switch x {
	case 1:
		return 10
	case 2, 3:
		return 20
	case:
		return 30
	}
}
main :: proc() -> int {
	if classify(1) != 10 { return 1 }
	if classify(2) != 20 { return 2 }
	if classify(3) != 20 { return 3 }
	if classify(9) != 30 { return 4 }
	return 42
}'

build_and_run switch_tagless 42 'package main
f :: proc(x: int) -> int {
	switch {
	case x < 0:
		return 1
	case x == 0:
		return 2
	case:
		return 3
	}
}
main :: proc() -> int {
	if f(-1) != 1 || f(0) != 2 || f(5) != 3 { return 1 }
	return 42
}'

build_and_run switch_strings_and_break 42 'package main
f :: proc(s: string) -> int {
	switch s {
	case "a", "b":
		return 1
	case "hello":
		for i := 0; i < 5; i += 1 {
			switch i {
			case 2:
				break
			case:
				if i == 4 { return 2 }
			}
		}
		return 3
	case:
		return 4
	}
}
main :: proc() -> int {
	if f("b") != 1 { return 1 }
	if f("hello") != 2 { return 2 }
	if f("zzz") != 4 { return 3 }
	return 42
}'

# A rune literal holding a surrogate is Rune_Error in the official frontend;
# parser2 keeps the raw escape value, so sema normalizes it where char literal
# values are consumed (const eval, array lengths, checked lowering).  A runtime
# conversion such as rune(0xD800) stays untouched.
RUNE_LITERAL_INVALID=$(cat <<'EOF'
package main
main :: proc() -> int {
	if u32('\uD800') != 0xFFFD { return 1 }
	if u32('\uDFFF') != 0xFFFD { return 2 }
	if u32('\uDC00') != 0xFFFD { return 3 }
	if u32('\x80') != 0x80 { return 4 }
	C :: '\uD800'
	if u32(C) != 0xFFFD { return 5 }
	r := rune(0xD800)
	if u32(r) != 0xD800 { return 6 }
	if '\uD800' != '\uDFFF' { return 7 }
	E :: enum { A = '\uD800' }
	if u32(E.A) != 0xFFFD { return 8 }
	Arr :: [int('\uD800') - 0xFFFD]int
	if len(Arr{}) != 0 { return 9 }
	return 42
}
EOF
)
build_and_run rune_literal_invalid_constant 42 "$RUNE_LITERAL_INVALID"
build_and_run_ssa rune_literal_invalid_constant 42 "$RUNE_LITERAL_INVALID"

# #reverse over a string/string16 decodes runes from the end
# (string_decode_last_rune / string16_decode_last_rune semantics): the index is
# the rune start after subtracting the width. The generic loop used to walk raw
# bytes (and UTF-16 units) backwards.
REVERSE_STRING='package main
main :: proc() -> int {
	s := "a\xed\xe2\x82\xacb"
	exp := [4]u32{0x62, 0x20ac, 0xfffd, 0x61}
	expi := [4]int{5, 2, 1, 0}
	n := 0
	#reverse for c, i in s {
		if n >= 4 { return 10 }
		if u32(c) != exp[n] || i != expi[n] { return 1 + n }
		n += 1
	}
	if n != 4 { return 20 }
	m := 0
	#reverse for c in s {
		if u32(c) != exp[m] { return 30 + m }
		m += 1
	}
	if m != 4 { return 40 }
	units := []u16{0xD83D, 0xDE00, 0xD800}
	s16 := string16(units)
	k := 0
	#reverse for c, i in s16 {
		if k == 0 {
			if u32(c) != 0xfffd || i != 2 { return 50 }
		} else if k == 1 {
			if u32(c) != 0x1f600 || i != 0 { return 51 }
		}
		k += 1
	}
	if k != 2 { return 52 }
	return 42
}'
build_and_run reverse_string 42 "$REVERSE_STRING"
build_and_run_ssa reverse_string 42 "$REVERSE_STRING"

build_and_run switch_defer_and_float 42 'package main
n: int = 0
bump :: proc() { n += 1 }
f :: proc(x: f64) -> int {
	defer bump()
	switch x {
	case 1.5:
		return 10
	case 2.5:
		return 20
	case:
		return 30
	}
}
main :: proc() -> int {
	a := f(1.5)
	b := f(2.5)
	c := f(9.0)
	if a != 10 || b != 20 || c != 30 { return 1 }
	if n != 3 { return 2 }
	return 42
}'

build_and_run assert_pass 42 'package main
main :: proc() -> int {
	assert(1 + 1 == 2)
	assert(true, "should not fire")
	return 42
}'

expect_runtime_failure assert_failure "bad value" 'package main
main :: proc() {
	assert(false, "bad value")
}'

expect_runtime_failure panic_failure "boom" 'package main
main :: proc() {
	panic("boom")
}'

expect_reject assert_non_bool "assert condition must be 'bool'" 'package main
main :: proc() {
	assert(1)
}'

build_and_run zero_initialized_locals 42 'package main
P :: struct { x: int, f: f64 }
main :: proc() -> int {
	i: int
	u: u8
	b: bool
	f: f32
	d: f64
	s: string
	sl: []int
	p: ^int
	arr: [3]int
	st: P
	a, c: int
	if i != 0 || u != 0 || b || f != 0.0 || d != 0.0 { return 1 }
	if len(s) != 0 || len(sl) != 0 { return 2 }
	if arr[0] != 0 || arr[1] != 0 || arr[2] != 0 { return 3 }
	if st.x != 0 || st.f != 0.0 { return 4 }
	if a != 0 || c != 0 { return 5 }
	p = &i
	p^ = 40
	backing := [3]int{1, 2, 3}
	sl = backing[1:]
	if len(sl) != 2 || sl[0] != 2 { return 6 }
	i += 2
	if i != 42 { return 7 }
	return i
}'

build_and_run zero_initialized_globals 42 'package main
P :: struct { x: int, s: string }
gi: int
gu: u8
gb: bool
gf: f64
gs: string
gsl: []int
gp: ^int
ga: [2]int
gst: P
backing: [3]int = [3]int{10, 20, 30}
main :: proc() -> int {
	if gi != 0 || gu != 0 || gb || gf != 0.0 { return 1 }
	if len(gs) != 0 || len(gsl) != 0 { return 2 }
	if ga[0] != 0 || ga[1] != 0 || gst.x != 0 || len(gst.s) != 0 { return 3 }
	gp = &gi
	gp^ = 20
	gsl = backing[1:]
	gs = "ok"
	if gi != 20 || len(gsl) != 2 || gsl[0] != 20 || gs != "ok" { return 4 }
	return 42
}'

build_and_run nil_locals_and_globals 42 'package main
G: ^int = nil
GS: string = nil
GSL: []int = nil
main :: proc() -> int {
	p: ^int = nil
	s: string = nil
	sl: []int = nil
	c: cstring = nil
	if p != nil || s != nil || sl != nil || c != nil { return 1 }
	x := 41
	p = &x
	p^ += 1
	if p == nil || x != 42 { return 2 }
	backing := [2]int{10, 20}
	sl = backing[:]
	if sl == nil || len(sl) != 2 || sl[1] != 20 { return 3 }
	s = "ok"
	if s == nil || s != "ok" { return 4 }
	if G != nil || GS != nil || GSL != nil { return 5 }
	p = nil
	s = nil
	sl = nil
	if p != nil || s != nil || sl != nil { return 6 }
	return 42
}'

build_and_run nil_aggregates_and_params 42 'package main
P :: struct { p: ^int, s: string, sl: []int }
GP: P = P{nil, nil, nil}
is_nil_ptr :: proc(p: ^int) -> bool { return p == nil }
is_nil_slice :: proc(sl: []int) -> bool { return sl == nil }
is_nil_string :: proc(s: string) -> bool { return s == nil }
main :: proc() -> int {
	gp := GP
	if gp.p != nil || gp.s != nil || gp.sl != nil { return 1 }
	p := P{nil, nil, nil}
	if p.p != nil || p.s != nil || p.sl != nil { return 2 }
	if !is_nil_ptr(nil) || !is_nil_slice(nil) || !is_nil_string(nil) { return 3 }
	x := 5
	if is_nil_ptr(&x) || is_nil_string("hi") { return 4 }
	return 42
}'

# odinc check command: frontend-only validation.
CHECK_OK="$TMP/check_ok.odin"
printf '%s\n' 'package main
main :: proc() -> int { return 42 }' > "$CHECK_OK"
if odinc_bin check "$CHECK_OK" >"$TMP/check_ok.out" 2>"$TMP/check_ok.err"; then
	echo "ok   check_command_ok"
	pass=$((pass + 1))
else
	fail_echo "FAIL check_command_ok: expected success" >&2
	cat "$TMP/check_ok.err" >&2
	fail=$((fail + 1))
fi

CHECK_BAD="$TMP/check_bad.odin"
printf '%s\n' 'package main
main :: proc() -> int { return missing }' > "$CHECK_BAD"
if odinc_bin check "$CHECK_BAD" >"$TMP/check_bad.out" 2>"$TMP/check_bad.err"; then
	fail_echo "FAIL check_command_reject: expected failure" >&2
	fail=$((fail + 1))
elif ! grep -q "undeclared identifier" "$TMP/check_bad.err"; then
	fail_echo "FAIL check_command_reject: missing diagnostic" >&2
	cat "$TMP/check_bad.err" >&2
	fail=$((fail + 1))
else
	echo "ok   check_command_reject"
	pass=$((pass + 1))
fi

# The entry package is checked whole, like the reference: an unreachable
# procedure of the package being checked is rejected on both the check and
# build paths (imported packages stay reachable-only), while a valid dead
# procedure changes nothing.
CHECK_DEAD_ENTRY="$TMP/check_dead_entry.odin"
printf '%s\n' 'package main
main :: proc() {}
dead :: proc() -> int { return missing_dead_name }' > "$CHECK_DEAD_ENTRY"
if odinc_bin check "$CHECK_DEAD_ENTRY" >"$TMP/check_dead_entry.out" 2>"$TMP/check_dead_entry.err"; then
	fail_echo "FAIL check_dead_entry_proc_rejects: expected failure" >&2
	fail=$((fail + 1))
elif ! grep -q "missing_dead_name" "$TMP/check_dead_entry.err"; then
	fail_echo "FAIL check_dead_entry_proc_rejects: missing diagnostic" >&2
	cat "$TMP/check_dead_entry.err" >&2
	fail=$((fail + 1))
else
	echo "ok   check_dead_entry_proc_rejects"
	pass=$((pass + 1))
fi

expect_reject build_dead_entry_proc_rejected "missing_dead_name" 'package main
main :: proc() {}
dead :: proc() -> int { return missing_dead_name }'

build_and_run dead_entry_proc_valid 42 'package main
dead_unused :: proc() -> int { return 1 }
main :: proc() -> int { return 42 }'

# Local imported package bodies are checked (the check-mode stdlib body skip
# must not hide user package errors), and the validation cache invalidates when
# the imported package changes.
CHECK_LOCAL_DIR="$TMP/check_local_proj"
CHECK_LOCAL_CACHE="$TMP/check_local_cache"
mkdir -p "$CHECK_LOCAL_DIR/dep"
cat > "$CHECK_LOCAL_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() { _ = dep.broken() }
EOF
cat > "$CHECK_LOCAL_DIR/dep/dep.odin" <<'EOF'
package dep
broken :: proc() -> int { return missing_identifier }
EOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 "$ODIN_BIN" check "$CHECK_LOCAL_DIR/main.odin" >"$TMP/check_local_bad.out" 2>"$TMP/check_local_bad.err"; then
	fail_echo "FAIL check_local_import_body_rejects: expected failure" >&2
	fail=$((fail + 1))
elif ! grep -q "missing_identifier" "$TMP/check_local_bad.err"; then
	fail_echo "FAIL check_local_import_body_rejects: missing diagnostic" >&2
	cat "$TMP/check_local_bad.err" >&2
	fail=$((fail + 1))
else
	echo "ok   check_local_import_body_rejects"
	pass=$((pass + 1))
fi
cat > "$CHECK_LOCAL_DIR/dep/dep.odin" <<'EOF'
package dep
broken :: proc() -> int { return 7 }
EOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CHECK_LOCAL_CACHE" "$ODIN_BIN" check "$CHECK_LOCAL_DIR/main.odin" >"$TMP/check_local_ok.out" 2>"$TMP/check_local_ok.err" &&
   timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CHECK_LOCAL_CACHE" "$ODIN_BIN" check "$CHECK_LOCAL_DIR/main.odin" >"$TMP/check_local_ok2.out" 2>"$TMP/check_local_ok2.err" &&
   find "$CHECK_LOCAL_CACHE" -name '*.val' | grep -q .; then
	sed -i 's/return 7/return missing_identifier_again/' "$CHECK_LOCAL_DIR/dep/dep.odin"
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CHECK_LOCAL_CACHE" "$ODIN_BIN" check "$CHECK_LOCAL_DIR/main.odin" >"$TMP/check_local_inv.out" 2>"$TMP/check_local_inv.err"; then
		fail_echo "FAIL check_cache_invalidates_local_dependency: expected failure" >&2
		fail=$((fail + 1))
	elif ! grep -q "missing_identifier_again" "$TMP/check_local_inv.err"; then
		fail_echo "FAIL check_cache_invalidates_local_dependency: missing diagnostic" >&2
		cat "$TMP/check_local_inv.err" >&2
		fail=$((fail + 1))
	else
		echo "ok   check_cache_invalidates_local_dependency"
		pass=$((pass + 1))
	fi
else
	fail_echo "FAIL check_cache_invalidates_local_dependency: initial cached checks failed" >&2
	cat "$TMP/check_local_ok.err" >&2
	cat "$TMP/check_local_ok2.err" >&2
	fail=$((fail + 1))
fi

# Full cached check validates reachable stdlib bodies once and stores a stamp.
CHECK_STDLIB_CACHE="$TMP/check_stdlib_cache"
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CHECK_STDLIB_CACHE" "$ODIN_BIN" check "$ROOT/tests/src/bst.odin" >"$TMP/check_stdlib_first.out" 2>"$TMP/check_stdlib_first.err" &&
   find "$CHECK_STDLIB_CACHE" -name '*.val' | grep -q . &&
   timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$CHECK_STDLIB_CACHE" "$ODIN_BIN" check "$ROOT/tests/src/bst.odin" >"$TMP/check_stdlib_second.out" 2>"$TMP/check_stdlib_second.err"; then
	echo "ok   check_stdlib_validation_cache"
	pass=$((pass + 1))
else
	fail_echo "FAIL check_stdlib_validation_cache" >&2
	cat "$TMP/check_stdlib_first.err" >&2
	cat "$TMP/check_stdlib_second.err" >&2
	fail=$((fail + 1))
fi

build_and_run transmute_builtin 42 'package main
main :: proc() -> int {
	a := transmute(int, 1.0)
	if a != 4607182418800017408 { return 1 }
	f := transmute(f64, a)
	if f != 1.0 { return 2 }
	u := transmute(u8, true)
	if u != 1 { return 3 }
	b := transmute(bool, u8(0))
	if b { return 4 }
	x := 42
	ip := transmute(int, &x)
	if ip == 0 { return 5 }
	return 42
}'

expect_reject transmute_size_mismatch "same size" 'package main
main :: proc() {
	x := transmute(f32, 1.0)
}'

build_and_run using_field_promotion 42 'package main
Inner :: struct { x: int }
Mid :: struct { using inner: Inner, y: int }
Outer :: struct { using mid: Mid, z: int }
main :: proc() -> int {
	o := Outer{Mid{Inner{40}, 1}, 1}
	if o.x + o.y + o.z != 42 { return 1 }
	p := &o
	p.x = 41
	px := &o.x
	px^ = 42
	if o.x != 42 || p.x != 42 { return 2 }
	return 42
}'

build_and_run for_range_loops 42 'package main
calls: int = 0
bound :: proc() -> int {
	calls += 1
	return 5
}
sum_to :: proc(n: int) -> int {
	s := 0
	for i in 0..<n { s += i }
	return s
}
sum_inclusive :: proc(n: int) -> int {
	s := 0
	for i := 1; i <= n; i += 1 { s += i }
	return s
}
main :: proc() -> int {
	if sum_to(10) != 45 { return 1 }
	s := 0
	for i in 1..=10 { s += i }
	if s != 55 { return 2 }
	t := 0
	for i in 0..<bound() { t += i }
	// The end bound is re-read on every condition check, like the oracle:
	// 5 iterations plus the final failing check.
	if calls != 6 || t != 10 { return 3 }
	if sum_inclusive(10) != 55 { return 4 }
	return 42
}'

build_and_run enum_basic 42 'package main
Color :: enum { Red, Green, Blue = 5, Next }
main :: proc() -> int {
	c := Color.Red
	if c != Color.Red { return 1 }
	d := Color.Green
	if d != Color.Green || d == Color.Red { return 2 }
	if Color.Blue != Color(5) { return 3 }
	if Color.Next != Color(6) { return 4 }
	if int(Color.Blue) != 5 { return 5 }
	switch c {
	case Color.Red:
		return 42
	case:
		return 6
	}
}'

build_and_run enum_underlying_globals_structs 42 'package main
Color :: enum u8 { Red, Green, Blue = 5, Next }
G: Color = Color.Blue
S :: struct { c: Color }
C :: Color.Green
main :: proc() -> int {
	if G != Color.Blue || int(G) != 5 { return 1 }
	if C != Color.Green || int(C) != 1 { return 2 }
	s := S{Color.Next}
	if s.c != Color.Next || int(s.c) != 6 { return 3 }
	if size_of(Color) != 1 || align_of(Color) != 1 { return 4 }
	return 42
}'

# An enum member value may be a `when` expression over a builtin enum constant
# (vendor:sdl2: `RGBA32 = RGBA8888 when ODIN_ENDIAN == .Big else ABGR8888`). The
# enum table must already exist when declaration registration evaluates it.
build_and_run enum_member_when_builtin_endian_selector 2 'package main
E :: enum i32 {
	X = 1 when ODIN_ENDIAN == .Big else 2,
	Y = 3,
}
main :: proc() -> int {
	if int(E.Y) != 3 { return 99 }
	return int(E.X)
}'

# `Bit_Set_Type.Member` selects a member of the element enum; the result has the
# element enum's type, like the official compiler (vendor:miniaudio:
# `JOB_TYPE_RESOURCE_MANAGER_QUEUE_FLAG_NON_BLOCKING :: job_queue_flags.NON_BLOCKING`).
build_and_run bit_set_type_selector_member 1 'package main
Flag :: enum i32 { A = 0, B = 1 }
Flags :: bit_set[Flag; u32]
Z :: Flags.B
main :: proc() -> int {
	#assert(type_of(Z) == Flag)
	return int(Z)
}'

# An array length constant built from an enum member (`int(E.Member) + 1`) must
# enter the array-length const map (vendor:kb_text_shape:
# `FONT_INFO_STRING_ID_COUNT0 :: int(font_info_string_id.TYPOGRAPHIC_SUBFAMILY) + 1`).
build_and_run array_len_enum_member_const 3 'package main
E :: enum { A, B, C }
N :: int(E.C) + 1
S :: struct { f: [N]u16 }
main :: proc() -> int {
	a: [N]u8
	s: S
	if size_of(s) != 6 { return 98 }
	return len(a)
}'

# `[Enum.Member]T` resolves the member of that exact enum. The member table is
# an unordered map (its iteration order depends on the process address
# layout), so a first-match scan used to pick another enum's member with the
# same name - a different array length from run to run.
build_and_run enum_member_array_len_exact 42 'package main
A :: enum { X = 1 }
B :: enum { X = 2 }
main :: proc() -> int {
	a: [A.X]int
	b: [B.X]int
	c: [A.X]u8
	if len(a) != 1 { return 1 }
	if len(b) != 2 { return 2 }
	if len(c) != 1 { return 3 }
	return 42
}'

# `{}` is the zero value of any expected type, and the AST of a generic body is
# shared between instantiations: `return {}, false` checked first with a struct
# V (which rewrites the literal to a struct literal) must still work when the
# same body is instantiated with V=int.
build_and_run brace_literal_zero_across_instantiations 42 'package main
Table :: struct($V: typeid) { vals: []V }
get :: proc(t: ^Table($V), key: string) -> (V, bool) {
	return {}, false
}
S :: struct { x: int }
main :: proc() -> int {
	a: Table(S)
	v1, ok1 := get(&a, "x")
	if ok1 || v1.x != 0 { return 1 }
	b: Table(int)
	v2, ok2 := get(&b, "y")
	if ok2 || v2 != 0 { return 2 }
	return 42
}'

expect_reject enum_unknown_member "has no member" 'package main
Color :: enum { Red }
main :: proc() { c := Color.Blue }'

# Inside an enum declaration its members shadow outer declarations of the same
# name (types, constants, builtins), as in the official compiler.
build_and_run enum_members_shadow_outer_declarations 42 'package main

R :: struct { x: int }
A :: 100

Mode :: enum u32 {
	R       = 1,
	W       = 2,
	X       = 4,
	RW      = R | W,
	INVALID = RW | X,
}

Other :: enum u32 {
	A = 1,
	B = A + 1,
}

Shadow_Builtin :: enum u32 {
	int = 5,
	B   = int + 1,
}

Self :: enum u32 {
	A = A + 1,
}

main :: proc() -> int {
	if Mode.RW != Mode(3) { return 1 }
	if Mode.INVALID != Mode(7) { return 2 }
	if Other.B != Other(2) { return 3 }
	if Shadow_Builtin.B != Shadow_Builtin(6) { return 4 }
	if Self.A != Self(101) { return 5 }
	return 42
}'

PKG_ENUM="$TMP/pkg_enum"
mkdir -p "$PKG_ENUM/colors"
cat > "$PKG_ENUM/colors/colors.odin" <<'EOF'
package colors
Color :: enum { Red, Green, Blue }
main_color :: proc() -> Color { return Color.Green }
EOF
cat > "$PKG_ENUM/main.odin" <<'EOF'
package main
import "colors"
main :: proc() -> int {
	c := colors.main_color()
	if c == colors.Color.Green && c != colors.Color.Red { return 42 }
	return 0
}
EOF
run_package_program package_enum "$PKG_ENUM" 42 ""

# Regression: enum-keyed array literal designators must be offset by the
# enum's minimum value in const-eval (the checker already did this), for
# enums starting above zero and for enums with negative members.
build_and_run enum_array_designators_offset_min 42 'package main

E :: enum { A = 5, B, C }
N :: enum { X = -2, Y, Z }

Arr :: [E]int

G :: [E]int{ .A = 10, .B = 20, .C = 30 }
H :: [N]int{ .X = 1, .Y = 2, .Z = 3 }
K :: Arr{ E.A = 4, E.B = 5, E.C = 6 }

main :: proc() -> int {
	if G[.A] != 10 || G[.B] != 20 || G[.C] != 30 { return 1 }
	if H[.X] != 1 || H[.Y] != 2 || H[.Z] != 3 { return 2 }
	if K[.A] != 4 || K[.B] != 5 || K[.C] != 6 { return 3 }
	if len(G) != 3 || len(H) != 3 { return 4 }
	return 42
}'

# Regression: package-qualified designators in brace literals are expressions
# and must be rewritten like any other expr during package loading; they used
# to keep their package alias and fail const-eval.
PKG_ENUM_DES="$TMP/pkg_enum_des"
mkdir -p "$PKG_ENUM_DES/e"
cat > "$PKG_ENUM_DES/e/e.odin" <<'EOF'
package e
E :: enum { A = 2, B, C }
K :: 1
EOF
cat > "$PKG_ENUM_DES/main.odin" <<'EOF'
package main
import "e"
T :: [e.E]int{ e.E.A = 10, e.E.B = 20, e.E.C = 30 }
U :: [2]int{ 0 = 7, e.K = 5 }
main :: proc() -> int {
	if T[.A] != 10 || T[.B] != 20 || T[.C] != 30 { return 1 }
	if U[0] != 7 || U[1] != 5 { return 2 }
	return 42
}
EOF
run_package_program package_enum_designators "$PKG_ENUM_DES" 42 ""

build_and_run distinct_types 42 'package main
Meters :: distinct int
P :: struct { d: Meters }
main :: proc() -> int {
	a := Meters(40)
	b := Meters(2)
	c := a + b
	if c != Meters(42) { return 1 }
	if int(c) != 42 { return 2 }
	if size_of(Meters) != 8 || align_of(Meters) != 8 { return 3 }
	p := P{Meters(7)}
	if p.d != Meters(7) { return 4 }
	d: Meters = 9
	d += 2
	if d != Meters(11) { return 5 }
	return 42
}'

expect_reject distinct_mismatch "requires 'int' operands or matching float operands" 'package main
Meters :: distinct int
Seconds :: distinct int
main :: proc() -> int {
	m := Meters(1)
	s := Seconds(1)
	return int(m + s)
}'

build_and_run fixed_width_integer_layout 42 'package main
S :: struct { a: i8, b: i16, c: i32, d: u16, e: u32 }
main :: proc() -> int {
	if size_of(i8) != 1 || size_of(i16) != 2 || size_of(i32) != 4 || size_of(i64) != 8 { return 1 }
	if size_of(u16) != 2 || size_of(u32) != 4 || size_of(u64) != 8 { return 2 }
	if align_of(i8) != 1 || align_of(i16) != 2 || align_of(i32) != 4 || align_of(u64) != 8 { return 3 }
	if size_of(S) != 16 { return 4 }
	if offset_of(S, a) != 0 || offset_of(S, b) != 2 || offset_of(S, c) != 4 { return 5 }
	if offset_of(S, d) != 8 || offset_of(S, e) != 12 { return 6 }
	return 42
}'

build_and_run fixed_width_integer_arithmetic 42 'package main
main :: proc() -> int {
	a: i8 = 127
	a += 1
	if a != -128 { return 1 }
	b: u16 = 65535
	b += 1
	if b != 0 { return 2 }
	x: i32 = -7
	y: i32 = 2
	if x / y != -3 || x % y != -1 { return 3 }
	ux: u32 = 100
	uy: u32 = 7
	if ux / uy != 14 || ux % uy != 2 { return 4 }
	if !(x < 0) || !(uy > 0) { return 5 }
	if i8(200) != -56 { return 6 }
	if u8(257) != 1 { return 7 }
	if i64(i32(-1)) != -1 { return 8 }
	if int(u16(65535)) != 65535 { return 9 }
	return 42
}'

build_and_run fixed_width_integer_functions_aggregates 42 'package main
S :: struct { a: i16, b: u32, c: i64 }
add :: proc(a: i32, b: u16) -> i64 { return i64(a) + i64(b) }
main :: proc() -> int {
	s := S{-2, 40, 4}
	if add(i32(s.a), u16(s.b)) != 38 { return 1 }
	arr := [3]i8{-1, 2, -3}
	if int(arr[0]) + int(arr[1]) + int(arr[2]) != -2 { return 2 }
	s.b = 42
	if s.b != 42 { return 3 }
	return 42
}'

build_and_run collection_for_loops 42 'package main
calls: int = 0
make_arr :: proc() -> [3]int {
	calls += 1
	return [3]int{10, 20, 12}
}
main :: proc() -> int {
	sum := 0
	for v in make_arr() { sum += v }
	if sum != 42 || calls != 1 { return 1 }
	a := [3]int{1, 2, 3}
	s := a[1:]
	total := 0
	for v, i in s { total += i * 10 + v }
	if total != 15 { return 2 }
	bytes := 0
	for ch in "hello" { bytes += int(ch) }
	if bytes != 532 { return 3 }
	n := 0
	for v, i in a {
		if i == 1 { continue }
		if v == 3 { break }
		n += v
	}
	if n != 1 { return 4 }
	return 42
}'

build_and_run multi_pointer_types 42 'package main
sum :: proc(p: [^]int, n: int) -> int {
	s := 0
	for i := 0; i < n; i += 1 { s += p[i] }
	return s
}
main :: proc() -> int {
	a := [4]int{10, 20, 30, 40}
	p: [^]int = &a[0]
	if p[1] != 20 { return 1 }
	q: [^]int = &a[2]
	if q[1] != 40 { return 2 }
	if sum(p, 4) != 100 { return 3 }
	q[0] = 99
	if a[2] != 99 { return 4 }
	y: [^]f64
	if y != nil { return 5 }
	nilp: [^]int = nil
	if nilp != nil { return 6 }
	return 42
}'

build_and_run procedure_values 42 'package main
add :: proc(a, b: int) -> int { return a + b }
sub :: proc(a, b: int) -> int { return a - b }
apply :: proc(f: proc(int, int) -> int, a, b: int) -> int { return f(a, b) }
Op :: struct { f: proc(int, int) -> int }
main :: proc() -> int {
	f: proc(int, int) -> int = add
	g := sub
	if f(40, 2) != 42 { return 1 }
	if g(44, 2) != 42 { return 2 }
	if apply(f, 20, 22) != 42 { return 3 }
	if apply(sub, 44, 2) != 42 { return 4 }
	h := f
	if h(1, 41) != 42 { return 5 }
	o := Op{add}
	if o.f(40, 2) != 42 { return 6 }
	o.f = sub
	if o.f(44, 2) != 42 { return 7 }
	ops := [2]proc(int, int) -> int{add, sub}
	if ops[0](1, 41) + ops[1](44, 2) != 84 { return 8 }
	return 42
}'

build_and_run procedure_values_named_and_multi 42 'package main
Op :: proc(int, int) -> int
add :: proc(a, b: int) -> int { return a + b }
divmod :: proc(n, d: int) -> (int, int) { return n / d, n % d }
GF: Op = add
main :: proc() -> int {
	f: Op = add
	if f(40, 2) != 42 { return 1 }
	if GF(20, 22) != 42 { return 2 }
	dm: proc(int, int) -> (int, int) = divmod
	q, r := dm(100, 7)
	if q != 14 || r != 2 { return 3 }
	nf: proc(int) -> int = nil
	if nf != nil { return 4 }
	return 42
}'

build_and_run_output procedure_values_foreign 0 "foreign-value" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
apply :: proc(f: proc "contextless" (cstring) -> i32) -> i32 { return f("foreign-value") }
main :: proc() {
	if apply(puts) < 0 { puts("bad") }
}'

expect_reject procedure_call_non_callable "is not callable" 'package main
main :: proc() -> int {
	x := 1
	return x()
}'

PKG_PROC="$TMP/pkg_proc_values"
mkdir -p "$PKG_PROC/ops"
cat > "$PKG_PROC/ops/ops.odin" <<'EOF'
package ops
Op :: proc(int, int) -> int
add :: proc(a, b: int) -> int { return a + b }
apply :: proc(f: Op, a, b: int) -> int { return f(a, b) }
EOF
cat > "$PKG_PROC/main.odin" <<'EOF'
package main
import "ops"
main :: proc() -> int {
	f: ops.Op = ops.add
	if f(40, 2) != 42 { return 1 }
	if ops.apply(ops.add, 20, 22) != 42 { return 2 }
	return 42
}
EOF
run_package_program package_procedure_values "$PKG_PROC" 42 ""

build_and_run when_compile_time 42 'package main
A :: true
B :: false
N :: 10
main :: proc() -> int {
	x := 1
	when A {
		x += 40
	} else {
		x += 100
	}
	when B {
		x += 1000
	}
	when N > 5 {
		x += 1
	} else when B {
		x += 100
	} else {
		x += 1000
	}
	when false {
		return -1
	}
	return x
}'

# A `when` in a type position whose condition the parser cannot evaluate (a
# constant declared in another file, or here just a named boolean constant)
# must be resolved by sema. The inactive branch may reference declarations that
# do not exist on this platform (vendor:miniaudio's wasapi fields).
build_and_run when_type_expr_deferred_condition 42 'package main
SUPPORT_WASAPI :: ODIN_OS == .Windows
when SUPPORT_WASAPI {
	Win :: struct { x: int }
}
S :: struct {
	a: int,
	b: (struct { w: Win } when SUPPORT_WASAPI else [4]u8),
}
main :: proc() -> int {
	s: S
	if size_of(s.b) != 4 { return 1 }
	return 42
}'

expect_reject when_non_constant "not a compile-time constant" 'package main
main :: proc() -> int {
	x := 1
	when x == 1 { return 1 }
	return 0
}'

# A package-level declaration that shadows a Universe type name is scoped to its
# own package: main sees the shadow, imported packages (whose own code uses
# `uint`) keep the builtin. Same shape as the official
# test_issue_global_when_shadowing.
build_and_run when_guarded_builtin_alias_scope 42 'package main

import "core:mem"

when true { uint :: u32 }

main :: proc() -> int {
	if size_of(uint) != 4 {
		return 1
	}
	arena: mem.Arena
	backing: [256]byte
	mem.arena_init(&arena, backing[:])
	p, err := mem.arena_alloc(&arena, 8)
	if err != .None || p == nil {
		return 2
	}
	return 42
}'

build_and_run if_switch_init_statements 42 'package main
main :: proc() -> int {
	x := 0
	if y := 40; y > 0 {
		x = y + 2
	} else {
		x = -1
	}
	if x != 42 { return 1 }
	switch z := x - 2; z {
	case 40:
		return 42
	case:
		return 2
	}
}'

expect_reject if_init_scope "undeclared identifier 'y'" 'package main
main :: proc() -> int {
	if y := 1; y > 0 {
		return y
	}
	return y
}'

build_and_run using_statements 42 '#+feature using-stmt
package main
P :: struct { x: int, y: int }
main :: proc() -> int {
	p := P{40, 2}
	{
		using p
		x += 2
		if y != 2 { return 1 }
	}
	if p.x != 42 { return 2 }
	q := &p;
	{
		using q
		y = 5
	}
	if p.y != 5 { return 3 }
	return 42
}'

build_and_run or_return_semantics 42 'package main
counter: int = 0
bump :: proc() { counter += 1 }
check :: proc(ok: bool) -> bool { return ok }
divmod_ok :: proc(n, d: int, ok: bool) -> (int, bool) { return n / d, ok }
f :: proc(ok: bool) -> bool {
	defer bump()
	check(ok) or_return
	return true
}
g :: proc(ok: bool) -> (n: int, good: bool) {
	defer bump()
	n = divmod_ok(40, 2, ok) or_return
	n += 2
	return
}
main :: proc() -> int {
	if f(true) != true || counter != 1 { return 1 }
	if f(false) != false || counter != 2 { return 2 }
	n, good := g(true)
	if n != 22 || good || counter != 3 { return 3 }
	n2, good2 := g(false)
	if n2 != 0 || good2 || counter != 4 { return 4 }
	return 42
}'

# The final value of a call iterator is an ok flag: any boolean type (b32
# included, e.g. kb_text_shape's ShapeRun) is accepted.
build_and_run for_in_call_b32_ok 42 'package main
count: int
f :: proc() -> (int, b32) {
	count += 1
	if count > 3 { return 0, false }
	return 10, true
}
main :: proc() -> int {
	sum := 0
	for x in f() {
		sum += x
	}
	return sum + 12
}'

build_and_run or_break_continue_else 42 'package main
next_val :: proc(i: int) -> (int, bool) { return i + 1, i < 2 }
next_plus :: proc(ok: bool) -> (int, bool) { return 40, ok }
main :: proc() -> int {
	sum := 0
	for i := 0; i < 10; i += 1 {
		v := next_val(i) or_continue
		sum += v
	}
	if sum != 3 { return 1 }
	n := 0
	for i := 0; i < 10; i += 1 {
		v := next_val(i) or_break
		n += v
	}
	if n != 3 { return 2 }
	x := next_plus(true) or_else 7
	if x != 40 { return 3 }
	y := next_plus(false) or_else 7
	if y != 7 { return 4 }
	return 42
}'

build_and_run blank_identifier_discards 42 'package main
divmod :: proc(n, d: int) -> (int, int) { return n / d, n % d }
main :: proc() -> int {
	_ = 1 + 2
	_, r := divmod(100, 7)
	if r != 2 { return 1 }
	q, _ := divmod(100, 7)
	if q != 14 { return 2 }
	a := 0
	b := 0
	a, b = divmod(84, 2)
	if a != 42 || b != 0 { return 3 }
	_, b = divmod(99, 3)
	if b != 0 { return 4 }
	sum := 0
	arr := [3]int{10, 20, 12}
	for v, _ in arr { sum += v }
	if sum != 42 { return 5 }
	cnt := 0
	for _ in 0..<3 { cnt += 1 }
	if cnt != 3 { return 6 }
	return 42
}'

build_and_run typeid_builtin 42 'package main
P :: struct { x: int }
TID_INT :: typeid_of(int)
main :: proc() -> int {
	a := typeid_of(int)
	if a != TID_INT { return 1 }
	if a == typeid_of(string) { return 2 }
	if typeid_of(P) == TID_INT { return 3 }
	if size_of(typeid) != 8 { return 4 }
	t: typeid = typeid_of(bool)
	if t != typeid_of(bool) { return 5 }
	switch a {
	case typeid_of(int):
		return 42
	case:
		return 6
	}
}'

build_and_run_output rawptr_conversions 42 "hi" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() -> int {
	x := 42
	p: ^int = &x
	r: rawptr = p
	q := transmute(^int, r)
	if q^ != 42 { return 1 }
	if r == nil { return 2 }
	s: cstring = "hi"
	rs: rawptr = s
	cs := transmute(cstring, rs)
	if cs != s { return 3 }
	if size_of(rawptr) != 8 { return 4 }
	nr: rawptr = nil
	if nr != nil { return 5 }
	puts(cs)
	return 42
}'

build_and_run_output len_cap_string_conversion 42 "hello" 'package main
foreign import libc "system:c"
foreign libc { puts :: proc(s: cstring) -> i32 --- }
main :: proc() -> int {
	c: cstring = "hello"
	if len(c) != 5 { return 1 }
	a := [4]int{1, 2, 3, 4}
	s := a[1:3]
	if cap(s) != 2 || cap(a) != 4 { return 2 }
	str := string(c)
	if str != "hello" || len(str) != 5 { return 3 }
	puts(cstring(str))
	return 42
}'

build_and_run any_type_basics 42 'package main
get_int :: proc(a: any) -> int { return a.(int) }
get_str :: proc(a: any) -> string { return a.(string) }
make_any :: proc(x: int) -> any { return x }
main :: proc() -> int {
	a: any = 42
	if a.(int) != 42 { return 1 }
	b: any = "hello"
	if b.(string) != "hello" { return 2 }
	if get_int(7) != 7 { return 3 }
	if get_str("hi") != "hi" { return 4 }
	c := make_any(40)
	if c.(int) + 2 != 42 { return 5 }
	n: any = nil
	if n != nil { return 6 }
	if size_of(any) != 16 { return 7 }
	f: any = 2.5
	if f.(f64) != 2.5 { return 8 }
	if a == b { return 9 }
	return 42
}'

expect_runtime_failure any_assertion_failure "type assertion failed" 'package main
main :: proc() {
	a: any = 42
	_ = a.(string)
}'

# An empty compound literal of a basic type is its zero value (the reference
# allows it for every basic type); fields on one are rejected.
build_and_run basic_type_compound_literal_zero 42 'package main
main :: proc() -> int {
	a := u64{}
	b := bool{}
	c := rawptr{}
	d := cstring{}
	e := u128{}
	f := i8{}
	g := rune{}
	h := f64{}
	i := string{}
	if a != 0 || b != false || c != nil || d != nil || e != 0 || f != 0 || g != 0 || h != 0 || i != "" { return 1 }
	return 42
}'
printf 'package main\nmain :: proc() {\n\tx := u64{5}\n\t_ = x\n}\n' > "$TMP/basic_lit_fields.odin"
if odinc_bin check "$TMP/basic_lit_fields.odin" >/dev/null 2>&1; then
	fail_echo "FAIL basic_type_compound_literal_fields: expected a rejection" >&2
	fail=$((fail + 1))
else
	echo "ok   basic_type_compound_literal_fields (rejected)"
	pass=$((pass + 1))
fi

build_and_run any_type_assertion_ok 42 'package main
main :: proc() -> int {
	a: any = 42
	v, ok := a.(int)
	if !ok || v != 42 { return 1 }
	b: any = "hi"
	s, ok2 := b.(int)
	if ok2 || s != 0 { return 2 }
	x := a.(int)
	if x != 42 { return 3 }
	return 42
}'

build_and_run any_type_switch 42 'package main
P :: struct { x: int }
classify :: proc(a: any) -> int {
	switch a.(type) {
	case int:
		return 1
	case string:
		return 2
	case P:
		return 3
	case:
		return 4
	}
}
main :: proc() -> int {
	if classify(42) != 1 { return 1 }
	if classify("hi") != 2 { return 2 }
	if classify(P{5}) != 3 { return 3 }
	if classify(2.5) != 4 { return 4 }
	return 42
}'

# Regression: the implicit `any` conversion of a field of an uninitialized
# named-struct local boxed a nil data pointer on the first read (a stale
# frame-address peephole record elided the lea after an address fold), so the
# first print showed <nil> and a type assertion crashed; later reads were fine.
# The boxed data must alias the field and the value must read back as 0.
build_and_run any_uninit_named_struct_field 42 'package main
R :: struct { v: int }
take :: proc(a: any) -> int {
	v, ok := a.(int)
	if !ok { return -1 }
	return v
}
main :: proc() -> int {
	r: R
	a: any = r.v
	if a.data == nil { return 1 }
	v, ok := a.(int)
	if !ok || v != 0 { return 2 }
	if take(r.v) != 0 { return 3 }
	b: any = r.v
	if b.data == nil { return 4 }
	w, ok2 := b.(int)
	if !ok2 || w != 0 { return 5 }
	return 42
}'

# A `switch v in x` default case binds v to the `any` itself. The direct
# backend read the payload through the boxed data pointer instead: a nil any
# crashed and a non-nil one bound garbage (the SSA backend and the reference
# both bind the any).
build_and_run any_switch_default_binding 42 'package main
main :: proc() -> int {
	x: any = i32(5)
	switch v in x {
	case string:
		return 1
	case:
		if v == nil { return 2 }
		n, ok := v.(i32)
		if !ok || n != 5 { return 3 }
	}
	y: any
	switch v in y {
	case string:
		return 4
	case:
		if v != nil { return 5 }
	}
	z: any = u64(9)
	switch v in z {
	case string:
		return 6
	case:
		m, ok2 := v.(u64)
		if !ok2 || m != 9 { return 7 }
	}
	return 42
}'

build_and_run_ssa any_switch_default_binding_ssa 42 'package main
main :: proc() -> int {
	x: any = i32(5)
	switch v in x {
	case string:
		return 1
	case:
		if v == nil { return 2 }
		n, ok := v.(i32)
		if !ok || n != 5 { return 3 }
	}
	y: any
	switch v in y {
	case string:
		return 4
	case:
		if v != nil { return 5 }
	}
	return 42
}'

# `case nil` in a type switch binds the base value (the `any` itself), like the
# reference; it used to bind `void`, so `v == nil` did not even check.
build_and_run any_switch_nil_case 42 'package main
main :: proc() -> int {
	x: any
	switch v in x {
	case nil:
		if v != nil { return 1 }
	case i32:
		return 2
	}
	y: any = i32(3)
	switch v in y {
	case nil:
		return 3
	case i32:
		if v != 3 { return 4 }
	}
	return 42
}'

build_and_run_ssa any_switch_nil_case_ssa 42 'package main
main :: proc() -> int {
	x: any
	switch v in x {
	case nil:
		if v != nil { return 1 }
	case i32:
		return 2
	}
	y: any = i32(3)
	switch v in y {
	case nil:
		return 3
	case i32:
		if v != 3 { return 4 }
	}
	return 42
}'

# uintptr is its own type: the reference gives it a typeid distinct from u64
# and uint, so assertions and %T must not fold it into u64.
build_and_run uintptr_distinct 42 'package main
import "core:fmt"
main :: proc() -> int {
	if typeid_of(uintptr) == typeid_of(u64) { return 1 }
	if typeid_of(uintptr) == typeid_of(uint) { return 2 }
	a: any = u64(7)
	if _, ok := a.(uintptr); ok { return 3 }
	b: any = uintptr(9)
	if _, ok := b.(u64); ok { return 4 }
	v, ok := b.(uintptr)
	if !ok || v != 9 { return 5 }
	if fmt.tprintf("%T", a) != "u64" { return 6 }
	if fmt.tprintf("%T", b) != "uintptr" { return 7 }
	if fmt.tprintf("%T", any(uint(1))) != "uint" { return 8 }
	return 42
}'

build_and_run_ssa uintptr_distinct_ssa 42 'package main
import "core:fmt"
main :: proc() -> int {
	if typeid_of(uintptr) == typeid_of(u64) { return 1 }
	b: any = uintptr(9)
	if _, ok := b.(u64); ok { return 4 }
	v, ok := b.(uintptr)
	if !ok || v != 9 { return 5 }
	if fmt.tprintf("%T", b) != "uintptr" { return 7 }
	return 42
}'

# A bit set's alignment is its rounded size: a 21-bit set occupies a u32 and
# is 4-aligned, not 3 (the raw byte count before rounding).
build_and_run bit_set_align_rounded 42 'package main
B17 :: bit_set[0..<17]
B21 :: bit_set[0..<21]
B33 :: bit_set[0..<33]
B40 :: bit_set[0..<40]
S1 :: struct { a: u8, b: B21 }
main :: proc() -> int {
	if size_of(B17) != 4 || align_of(B17) != 4 { return 1 }
	if size_of(B21) != 4 || align_of(B21) != 4 { return 2 }
	if size_of(B33) != 8 || align_of(B33) != 8 { return 3 }
	if size_of(B40) != 8 || align_of(B40) != 8 { return 4 }
	if size_of(S1) != 8 || align_of(S1) != 4 || offset_of(S1, b) != 4 { return 5 }
	return 42
}'

build_and_run_ssa bit_set_align_rounded_ssa 42 'package main
B21 :: bit_set[0..<21]
B33 :: bit_set[0..<33]
S1 :: struct { a: u8, b: B21 }
main :: proc() -> int {
	if size_of(B21) != 4 || align_of(B21) != 4 { return 2 }
	if size_of(B33) != 8 || align_of(B33) != 8 { return 3 }
	if size_of(S1) != 8 || align_of(S1) != 4 || offset_of(S1, b) != 4 { return 5 }
	return 42
}'

# `#align(N)` sets a struct's alignment exactly, even below the natural
# alignment of its fields; field offsets still use each field's own alignment.
build_and_run struct_align_caps 42 'package main
S2 :: struct #align(2) { q: quaternion128 }
S3 :: struct #align(1) { x: u32 }
S4 :: struct { x: u8, s: S2 }
S5 :: struct #align(8) { a: u8, b: u32 }
S6 :: struct #align(4) { a: u8, b: u64 }
main :: proc() -> int {
	if size_of(S2) != 16 || align_of(S2) != 2 { return 1 }
	if size_of(S3) != 4 || align_of(S3) != 1 { return 2 }
	if size_of(S4) != 18 || align_of(S4) != 2 || offset_of(S4, s) != 2 { return 3 }
	if size_of(S5) != 8 || align_of(S5) != 8 || offset_of(S5, b) != 4 { return 4 }
	if size_of(S6) != 16 || align_of(S6) != 4 || offset_of(S6, b) != 8 { return 5 }
	return 42
}'

build_and_run_ssa struct_align_caps_ssa 42 'package main
S2 :: struct #align(2) { q: quaternion128 }
S4 :: struct { x: u8, s: S2 }
S6 :: struct #align(4) { a: u8, b: u64 }
main :: proc() -> int {
	if size_of(S2) != 16 || align_of(S2) != 2 { return 1 }
	if size_of(S4) != 18 || align_of(S4) != 2 || offset_of(S4, s) != 2 { return 3 }
	if size_of(S6) != 16 || align_of(S6) != 4 || offset_of(S6, b) != 8 { return 5 }
	return 42
}'

# Named procedure types are nominal in the reference compiler: a value of
# P must not assert as Q or as the anonymous signature, and the anonymous
# signature must not intern to a named type (declaration order independent).
build_and_run named_proc_identity 42 'package main
import "core:reflect"
P :: proc(x: u8)
Q :: proc(x: u8)
S :: struct { cb: proc(x: u8) }
main :: proc() -> int {
	if typeid_of(P) == typeid_of(Q) { return 1 }
	if typeid_of(P) == typeid_of(proc(x: u8)) { return 2 }
	if typeid_of(Q) == typeid_of(proc(x: u8)) { return 3 }
	f: P = proc(x: u8) {}
	a: any = f
	if _, ok := a.(proc(x: u8)); ok { return 4 }
	if _, ok := a.(Q); ok { return 5 }
	if _, ok := a.(P); !ok { return 6 }
	ti := type_info_of(P)
	if ti.id != typeid_of(P) { return 7 }
	if reflect.type_kind(P) != .Named { return 8 }
	sf := reflect.struct_field_at(S, 0)
	if sf.type.id == typeid_of(P) { return 9 }
	if sf.type.id != typeid_of(proc(x: u8)) { return 10 }
	return 42
}'

build_and_run_ssa named_proc_identity_ssa 42 'package main
P :: proc(x: u8)
Q :: proc(x: u8)
main :: proc() -> int {
	if typeid_of(P) == typeid_of(Q) { return 1 }
	if typeid_of(P) == typeid_of(proc(x: u8)) { return 2 }
	f: P = proc(x: u8) {}
	a: any = f
	if _, ok := a.(proc(x: u8)); ok { return 4 }
	if _, ok := a.(Q); ok { return 5 }
	if _, ok := a.(P); !ok { return 6 }
	return 42
}'

# The fixed-capacity dynamic array is element storage + a length word, rounded
# to its own alignment: a 16-aligned element pads the tail.
build_and_run fixed_cap_dynamic_layout 42 'package main
D1 :: [dynamic; 1]i128
D3 :: [dynamic; 3]u128
D3w :: [dynamic; 3]u64
DS :: struct { x: u8, d: [dynamic; 2]i128 }
main :: proc() -> int {
	if size_of(D1) != 32 || align_of(D1) != 16 { return 1 }
	if size_of(D3) != 64 || align_of(D3) != 16 { return 2 }
	if size_of(D3w) != 32 || align_of(D3w) != 8 { return 3 }
	if size_of(DS) != 64 || align_of(DS) != 16 || offset_of(DS, d) != 16 { return 4 }
	return 42
}'

build_and_run_ssa fixed_cap_dynamic_layout_ssa 42 'package main
D1 :: [dynamic; 1]i128
D3w :: [dynamic; 3]u64
main :: proc() -> int {
	if size_of(D1) != 32 || align_of(D1) != 16 { return 1 }
	if size_of(D3w) != 32 || align_of(D3w) != 8 { return 3 }
	return 42
}'

# A named array of unions is a by-value dependency too: the union must be laid
# out before the array's size is baked into a struct's cached layout.
build_and_run named_array_union_layout 42 'package main
U :: union { rawptr, i32 }
A1 :: [1]U
S1 :: struct { a: A1 }
S2 :: struct { x: u8, a: [2]U }
main :: proc() -> int {
	if size_of(S1) != 16 || align_of(S1) != 8 || offset_of(S1, a) != 0 { return 1 }
	if size_of(S2) != 40 || align_of(S2) != 8 || offset_of(S2, a) != 8 { return 2 }
	return 42
}'

build_and_run_ssa named_array_union_layout_ssa 42 'package main
U :: union { rawptr, i32 }
A1 :: [1]U
S1 :: struct { a: A1 }
main :: proc() -> int {
	if size_of(S1) != 16 || align_of(S1) != 8 || offset_of(S1, a) != 0 { return 1 }
	return 42
}'

# The late layout fixpoint (it runs whenever the program has a #soa type) must
# keep an exact #align cap instead of raising it back to the fields' natural one.
build_and_run struct_align_fixpoint 42 'package main
D :: distinct i64
SOA :: #soa [2]struct { x: u8, y: u32 }
T1 :: struct #align(2) { a: D }
main :: proc() -> int {
	if align_of(T1) != 2 || size_of(T1) != 8 { return 1 }
	if size_of(SOA) != 12 { return 2 }
	return 42
}'

build_and_run_ssa struct_align_fixpoint_ssa 42 'package main
D :: distinct i64
SOA :: #soa [2]struct { x: u8, y: u32 }
T1 :: struct #align(2) { a: D }
main :: proc() -> int {
	if align_of(T1) != 2 || size_of(T1) != 8 { return 1 }
	return 42
}'

build_and_run union_basics 42 'package main
U :: union { int, string }
P :: struct { x: int }
V :: union { int, P }
G: U = 40
main :: proc() -> int {
	u: U = 42
	if u.(int) != 42 { return 1 }
	v, ok := u.(string)
	if ok || v != "" { return 2 }
	u = "hi"
	if u.(string) != "hi" { return 3 }
	switch u.(type) {
	case string:
		if u.(string) != "hi" { return 4 }
	case:
		return 5
	}
	w: V = P{7}
	if w.(P).x != 7 { return 6 }
	if G.(int) != 40 { return 7 }
	vv, ok2 := w.(int)
	if ok2 || vv != 0 { return 8 }
	return 42
}'

# cast(union)x constructs the union from a member value like an implicit
# conversion (the reference accepts `cast(os.Error)io_err`); odinc rejected it.
union_cast_src='package main
import "core:os"
U :: union { int, string }
E :: enum u32 { A, B }
V :: union { E, int }
run :: proc() -> int {
	i := 7
	u := cast(U)i
	if u.(int) != 7 { return 1 }
	s := cast(U)"hi"
	if s.(string) != "hi" { return 2 }
	e: E = .B
	v := cast(V)e
	if v.(E) != .B { return 3 }
	x := cast(any)42
	if x.(int) != 42 { return 4 }
	k := i32(-1)
	w := cast(u32)k
	if w != 0xffff_ffff { return 5 }
	c := cast(U)7
	if c.(int) != 7 { return 6 }
	return 42
}
main :: proc() { os.exit(run()) }'
build_and_run union_cast 42 "$union_cast_src"
build_and_run_ssa union_cast 42 "$union_cast_src"

# A #no_nil union needs at least two variants: one variant is rejected at
# declaration, and a polymorphic variant counts (union($T) #no_nil {T, f32}
# stays valid).
expect_reject union_no_nil_single_variant "A union with #no_nil must have at least 2 variants" 'package main
U :: union($T: typeid) #no_nil { T }
main :: proc() {}'

expect_reject union_no_nil_anon_single_variant "A union with #no_nil must have at least 2 variants" 'package main
main :: proc() {
	x: union #no_nil { int }
	_ = x
}'

build_and_run union_compare_empty_const 42 'package main
U :: union { int, string }
EMPTY :: U{}
main :: proc() -> int {
	u: U = "hi"
	if u == EMPTY { return 1 }
	if !(u != EMPTY) { return 2 }
	e: U
	if !(e == EMPTY) { return 3 }
	if e != EMPTY { return 4 }
	x: U = 7
	if x == EMPTY { return 5 }
	if !(x != EMPTY) { return 6 }
	if u == e { return 7 }
	if !(u != e) { return 8 }
	return 42
}'

build_and_run union_compare_empty_const_shared_nil 42 'package main
E :: enum u32 { A, B }
F :: enum u64 { X, Y }
U :: union #shared_nil { E, F }
EMPTY :: U{}
main :: proc() -> int {
	u: U = F.Y
	if u == EMPTY { return 1 }
	if !(u != EMPTY) { return 2 }
	if u == nil { return 3 }
	if !(u != nil) { return 4 }
	v: U = E.A
	if v != EMPTY { return 5 }
	if v != nil { return 6 }
	if !(v == EMPTY) { return 7 }
	if !(v == nil) { return 8 }
	return 42
}'

# Union equality compares the tag and then the active variant by its own deep
# equality - the same pair the union hasher hashes - so map keys match across
# different string data pointers and dirty union padding, structs, arrays and
# deeply nested aggregates recurse, and a single pointer-like variant compares
# as the pointer itself (the reference ABI elides its tag).
build_and_run union_map_key_deep_equal 42 'package main
U :: union { i32, string }
S :: struct { u: U, n: int }
A :: [2]U
P :: union { ^int }
S1 :: struct { u: U }
S2 :: struct { s: S1 }
S3 :: struct { s: S2 }
S4 :: struct { s: S3 }
S5 :: struct { s: S4 }
S6 :: struct { s: S5 }
S7 :: struct { s: S6 }
S8 :: struct { s: S7 }
S9 :: struct { s: S8 }
S10 :: struct { s: S9 }
main :: proc() -> int {
	a: U = "hello"
	buf: [5]u8 = {104, 101, 108, 108, 111}
	b: U = string(buf[:])
	if a != b { return 1 }
	m: map[U]int
	m[a] = 7
	if m[b] != 7 { return 2 }
	c: U = 5
	raw := transmute([size_of(U)]u8)c
	for i in 4 ..< size_of(U) - 8 { raw[i] = 0xAA }
	d := transmute(U)raw
	if c != d { return 3 }
	m[c] = 9
	if m[d] != 9 { return 4 }
	s1 := S{a, 1}
	s2 := S{b, 1}
	if s1 != s2 { return 5 }
	ms: map[S]int
	ms[s1] = 11
	if ms[s2] != 11 { return 6 }
	x: A = {a, c}
	y: A = {b, d}
	if x != y { return 7 }
	deep1: S10
	deep2: S10
	deep1.s.s.s.s.s.s.s.s.s.u = a
	deep2.s.s.s.s.s.s.s.s.s.u = b
	if deep1 != deep2 { return 8 }
	g: int = 3
	p1: P = &g
	p2: P = (^int)(nil)
	p3: P
	if p1 == p2 { return 9 }
	if p2 != p3 { return 10 }
	mp: map[P]int
	mp[p2] = 13
	if mp[p3] != 13 { return 11 }
	return 42
}'

# Identical-code folding must not merge specializations that differ only in a
# type-info reference. abi_fill($T)-style bodies are byte-identical apart from
# the type info they address, and their relocations are still placeholders at
# fold time; merging them made every instance use the first T's type
# information (the ABI conformance groups of the official tests/internal
# suite caught it).
build_and_run fold_keeps_type_info_specializations 42 'package main
import "core:fmt"
fill :: #force_no_inline proc(p: ^$T) -> int {
	return type_info_of(T).size
}
main :: proc() -> int {
	a: i16
	b: u8
	c: [2]int
	if fill(&a) != 2 { return 1 }
	if fill(&b) != 1 { return 2 }
	if fill(&c) != 16 { return 3 }
	if fill(&a) != 2 { return 4 }
	_ = fmt.println
	return 42
}'
build_and_run_ssa fold_keeps_type_info_specializations 42 'package main
import "core:fmt"
fill :: #force_no_inline proc(p: ^$T) -> int {
	return type_info_of(T).size
}
main :: proc() -> int {
	a: i16
	b: u8
	c: [2]int
	if fill(&a) != 2 { return 1 }
	if fill(&b) != 1 { return 2 }
	if fill(&c) != 16 { return 3 }
	if fill(&a) != 2 { return 4 }
	_ = fmt.println
	return 42
}'

# Cyclic type graphs: the union variant struct holds a slice (and a dynamic
# array) of a struct that holds the union again, so the inline deep-equality
# expansion has no compile-time base case and must cut over to the per-type
# equality helper on the repeat (regression: unbounded recursion overflowed
# the compiler stack building OLS). Values compare by content at every
# nesting level, across different slice backing pointers.
build_and_run cyclic_union_deep_equal 42 'package main
Cyc :: union { int, Agg }
Agg :: struct { name: string, items: []Cyc2, dyn: [dynamic]Cyc }
Cyc2 :: struct { n: int, v: Cyc }
eq :: proc(a, b: $T) -> bool { return a == b }
main :: proc() -> int {
	d1: [dynamic]Cyc
	append(&d1, Cyc(1), Cyc(Agg{name = "y"}))
	d2: [dynamic]Cyc
	append(&d2, Cyc(1), Cyc(Agg{name = "y"}))
	d3: [dynamic]Cyc
	append(&d3, Cyc(1), Cyc(Agg{name = "z"}))
	a := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}, dyn = d1})
	b := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 2, v = Cyc(Agg{name = "w"})}}, dyn = d2})
	c := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}, {n = 3, v = Cyc(Agg{name = "w"})}}, dyn = d1})
	d := Cyc(Agg{name = "x", items = []Cyc2{{n = 1, v = Cyc(7)}}, dyn = d3})
	if a != b { return 1 }
	if !(eq(a, b)) { return 2 }
	if a == c { return 3 }
	if a == d { return 4 }
	e := Cyc(7)
	if e == a { return 5 }
	g: Cyc
	h: Cyc
	if g != h { return 6 }
	if g == e { return 7 }
	na := Cyc(Agg{name = "e"})
	nb := Cyc(Agg{name = "e", items = {}})
	if na != nb { return 8 }
	nc := Cyc(Agg{name = "e", items = {{n = 5, v = Cyc(0)}}})
	if na == nc { return 9 }
	return 42
}'

# The same union deep-equality semantics under the SSA backend: `probe` must be
# SSA-emitted (not silently fallen back), verifier-clean, and exit 42.
ssa_emit_and_run union_eq_ssa probe 'package main
U :: union { i32, string }
S :: struct { u: U, n: int }
P :: union { ^int }
S1 :: struct { u: U }
S2 :: struct { s: S1 }
S3 :: struct { s: S2 }
S4 :: struct { s: S3 }
S5 :: struct { s: S4 }
S6 :: struct { s: S5 }
S7 :: struct { s: S6 }
S8 :: struct { s: S7 }
S9 :: struct { s: S8 }
S10 :: struct { s: S9 }
probe :: #force_no_inline proc() -> int {
	a: U = "hello"
	buf: [5]u8 = {104, 101, 108, 108, 111}
	b: U = string(buf[:])
	if a != b { return 1 }
	c: U = 5
	raw := transmute([size_of(U)]u8)c
	for i in 4 ..< size_of(U) - 8 { raw[i] = 0xAA }
	d := transmute(U)raw
	if c != d { return 2 }
	s1 := S{a, 1}
	s2 := S{b, 1}
	if s1 != s2 { return 3 }
	deep1: S10
	deep2: S10
	deep1.s.s.s.s.s.s.s.s.s.u = a
	deep2.s.s.s.s.s.s.s.s.s.u = b
	if deep1 != deep2 { return 4 }
	g: int = 3
	p1: P = &g
	p2: P = (^int)(nil)
	p3: P
	if p1 == p2 { return 5 }
	if p2 != p3 { return 6 }
	return 42
}
main :: proc() -> int {
	return probe()
}'

# A single pointer-like union variant is stored as the pointer itself, with no
# tag: size/align are the variant's, nil is the nil pointer, assertions and
# switches derive the tag from the pointer, map keys hash the pointer, and a
# tagless union field keeps the C layout of a plain pointer field.
build_and_run union_tagless_layout 42 'package main
import "core:os"
P :: union { ^int }
R :: union { rawptr }
C :: union { cstring }
S :: struct { b: u8, u: P, a: u8 }
probe :: #force_no_inline proc() -> int {
	if size_of(P) != 8 || align_of(P) != 8 { return 1 }
	if size_of(R) != 8 { return 2 }
	if size_of(C) != 8 { return 3 }
	if size_of(S) != 24 || offset_of(S, u) != 8 { return 4 }
	g := 5
	p1 := P(&g)
	p2 := P(&g)
	p3: P
	if p1 != p2 { return 5 }
	if p1 == p3 { return 6 }
	if p3 != nil { return 7 }
	if p1 == nil { return 8 }
	v, ok := p1.(^int)
	if !ok || v != &g { return 9 }
	_, ok2 := p3.(^int)
	if ok2 { return 10 }
	m: map[P]int
	m[p3] = 1
	m[p1] = 2
	if m[P(&g)] != 2 || m[p3] != 1 { return 11 }
	switch x in p1 {
	case ^int:
		if x != &g { return 12 }
	case:
		return 13
	}
	switch x in p3 {
	case ^int:
		return 14
	case:
	}
	buf: [3]u8 = {0x68, 0x69, 0} // "hi"
	c1: C = cstring(&buf[0])
	c2: C = cstring("hi")
	if c1 != c2 { return 15 }
	c3: C
	if c3 == c1 { return 16 }
	if c3 != nil { return 17 }
	return 42
}
main :: proc() { os.exit(probe()) }'

# The same tagless-union layout and operations under the SSA backend: `probe`
# must be SSA-emitted (not silently fallen back), verifier-clean, and exit 42.
ssa_emit_and_run union_tagless_layout_ssa probe 'package main
import "core:os"
P :: union { ^int }
R :: union { rawptr }
C :: union { cstring }
S :: struct { b: u8, u: P, a: u8 }
probe :: #force_no_inline proc() -> int {
	if size_of(P) != 8 || align_of(P) != 8 { return 1 }
	if size_of(R) != 8 { return 2 }
	if size_of(C) != 8 { return 3 }
	if size_of(S) != 24 || offset_of(S, u) != 8 { return 4 }
	g := 5
	p1 := P(&g)
	p2 := P(&g)
	p3: P
	if p1 != p2 { return 5 }
	if p1 == p3 { return 6 }
	if p3 != nil { return 7 }
	if p1 == nil { return 8 }
	v, ok := p1.(^int)
	if !ok || v != &g { return 9 }
	_, ok2 := p3.(^int)
	if ok2 { return 10 }
	m: map[P]int
	m[p3] = 1
	m[p1] = 2
	if m[P(&g)] != 2 || m[p3] != 1 { return 11 }
	switch x in p1 {
	case ^int:
		if x != &g { return 12 }
	case:
		return 13
	}
	switch x in p3 {
	case ^int:
		return 14
	case:
	}
	buf: [3]u8 = {0x68, 0x69, 0} // "hi"
	c1: C = cstring(&buf[0])
	c2: C = cstring("hi")
	if c1 != c2 { return 15 }
	c3: C
	if c3 == c1 { return 16 }
	if c3 != nil { return 17 }
	return 42
}
main :: proc() { os.exit(probe()) }'

# A type_merge of two unions accepts conversions of their variants even
# though the merged union's const alias resolves before the union layouts
# finish (the merge must not cache empty variant lists).
build_and_run type_merge_union_variant 42 'package main
import "base:intrinsics"

E1 :: enum i32 { A, B }
E2 :: enum i32 { C, D }

U1 :: union #shared_nil { E1 }
U2 :: union #shared_nil { E2 }
M :: intrinsics.type_merge(U1, U2)

classify :: proc(m: M) -> int {
	switch v in m {
	case E1: return 1 + int(v)
	case E2: return 10 + int(v)
	}
	return 0
}

main :: proc() -> int {
	a := M(E1.B)
	if classify(a) != 2 { return 1 }
	b := M(E2.D)
	if classify(b) != 11 { return 2 }
	return 42
}'

# An empty `{}` is the zero value of the other operand's type, including for
# integers and distinct integers (`socket == {}`), not a bit_set literal.
build_and_run empty_brace_compares_zero 42 'package main

T :: distinct i64
S :: struct { a: int, b: f32 }

main :: proc() -> int {
	x: T
	if x != {} { return 1 }
	if !(x == {}) { return 2 }
	s: S
	if s != {} { return 3 }
	y := T(5)
	if y == {} { return 4 }
	if !(y != {}) { return 5 }
	return 42
}'

# type_of(value) inside an array literal's type expression resolves against
# the live scope (the literal path primes it like a declared type).
build_and_run array_literal_type_of_field 42 'package main

S :: struct { mode: enum u8 { None, Ready }, n: int }

main :: proc() -> int {
	cases := [?]struct { state: type_of(S{}.mode), max: int }{
		{ .None, 1 },
		{ .Ready, 2 },
	}
	if len(cases) != 2 { return 1 }
	if cases[1].state != .Ready { return 2 }
	if cases[0].max != 1 { return 3 }
	return 42
}'

build_and_run binding_type_switches 42 'package main
U :: union { int, string }
classify_any :: proc(a: any) -> int {
	switch v in a {
	case int:
		return v + 1
	case string:
		return len(v) + 10
	case:
		return 100
	}
}
classify_union :: proc(u: U) -> int {
	switch v in u {
	case int:
		return v + 2
	case string:
		return len(v) + 20
	case:
		return 200
	}
}
main :: proc() -> int {
	if classify_any(41) != 42 { return 1 }
	if classify_any("hi") != 12 { return 2 }
	if classify_any(2.5) != 100 { return 3 }
	u: U = 40
	if classify_union(u) != 42 { return 4 }
	u = "hello"
	if classify_union(u) != 25 { return 5 }
	return 42
}'

# A type switch over a pointer to a union (or `any`) dereferences it once,
# by value (`switch v in p`) and by reference (`switch &v in p`) alike.
build_and_run ptr_union_type_switch 42 'package main
U :: union { A, B }
DU :: distinct U
A :: struct { x: int }
B :: struct { y: string }
Holder :: struct { doc: ^U }
main :: proc() -> int {
	u: ^U = new(U)
	u^ = A{x = 40}
	h := Holder{doc = u}
	switch v in h.doc {
	case A:
		if v.x != 40 { return 1 }
	case B:
		return 2
	case:
		return 3
	}
	switch &v in h.doc {
	case A: v.x = 42
	case B: return 4
	case: return 5
	}
	if u.(A).x != 42 { return 6 }
	du: ^DU = new(DU)
	du^ = B{y = "x"}
	switch v in du {
	case A: return 7
	case B:
		if v.y != "x" { return 8 }
	}
	a: any = 41
	switch &v in &a {
	case int: v = 42
	case: return 9
	}
	if a.(int) != 42 { return 10 }
	return 42
}'

expect_reject ptr_struct_type_switch "type switch requires an 'any' or union value" 'package main
S :: struct { x: int }
main :: proc() {
	s: ^S = new(S)
	switch v in s {
	case S: _ = v.x
	}
}'

build_and_run procedure_overloads 42 'package main
f :: proc(x: int) -> int { return x + 1 }
f :: proc(x: string) -> int { return len(x) }
f :: proc(x, y: int) -> int { return x + y }
g :: proc(x: i32) -> int { return int(x) }
g :: proc(x: f64) -> int { return int(x) }
main :: proc() -> int {
	if f(41) != 42 { return 1 }
	if f("hi") != 2 { return 2 }
	if f(20, 22) != 42 { return 3 }
	if g(i32(7)) != 7 { return 4 }
	if g(2.5) != 2 { return 5 }
	return 42
}'

expect_reject overload_ambiguous "ambiguous call" 'package main
f :: proc(x: i32) -> int { return 1 }
f :: proc(x: u32) -> int { return 2 }
main :: proc() -> int { return f(1) }'

expect_reject overload_no_match "no overload" 'package main
f :: proc(x: int) -> int { return x }
f :: proc(x: string) -> int { return len(x) }
main :: proc() -> int { return f(true) }'

build_and_run bit_set_types 42 'package main
Color :: enum { Red, Green, Blue }
Flags :: bit_set[Color]
GF: Flags = {Color.Red, Color.Blue}
main :: proc() -> int {
	a: Flags = {Color.Red, Color.Blue}
	b: Flags = {Color.Blue, Color.Green}
	u := a | b
	if u != {Color.Red, Color.Green, Color.Blue} { return 1 }
	if a & b != {Color.Blue} { return 2 }
	if a ~ b != {Color.Red, Color.Green} { return 3 }
	if !(Color.Red in a) || (Color.Green in a) { return 4 }
	c := a
	c += {Color.Green}
	if c != u { return 5 }
	if !(Color.Green in ~a) || (Color.Red in ~a) { return 6 }
	if GF != a { return 7 }
	if size_of(Flags) != 1 { return 8 }
	return 42
}'

# One-word bit sets: '+' is union and '-' is set difference, never integer
# add/sub (which carry between bits), for native and endian-backed storage.
# The SSA backend lowered these as plain integer arithmetic.
BIT_SET_ALGEBRA='package main
B16 :: bit_set[0..<8; u16]
main :: proc() -> int {
	a: bit_set[0..<8; u16le] = {0, 2}
	b: bit_set[0..<8; u16le] = {1, 2, 7}
	if u16(transmute(u16le)(a + b)) != 0x87 { return 1 }
	if u16(transmute(u16le)(a - b)) != 0x01 { return 2 }
	ab: bit_set[0..<8; u16be] = {0, 2}
	bb: bit_set[0..<8; u16be] = {1, 2, 7}
	if u16(transmute(u16be)(ab + bb)) != 0x87 { return 3 }
	if u16(transmute(u16be)(ab - bb)) != 0x01 { return 4 }
	s: B16 = {3}
	s += {5}
	s -= {3}
	if s != (B16{5}) { return 5 }
	return 42
}'
build_and_run bit_set_one_word_algebra 42 "$BIT_SET_ALGEBRA"
build_and_run_ssa bit_set_one_word_algebra 42 "$BIT_SET_ALGEBRA"

# `card` lowers through intrinsics.type_bit_set_underlying_type, which for a
# default-backed set must map the storage size 8/16 to u64/u128: it stopped at
# u32 and answered u64 for a 128-bit set, so transmuting failed to build.
BIT_SET_CARD_WIDE='package main
import "core:fmt"
B65 :: bit_set[0..<65]
B128 :: bit_set[0..<128]
main :: proc() -> int {
	a: B65 = {0, 63, 64}
	if card(a) != 3 { return 1 }
	if card(~a) != 62 { return 2 }
	b: B128 = {1, 64, 127}
	if card(b) != 3 { return 3 }
	if card(~b) != 125 { return 4 }
	c: bit_set[0..<9] = {8}
	if card(c) != 1 { return 5 }
	fmt.println(card(a), card(b))
	return 42
}'
build_and_run bit_set_card_wide 42 "$BIT_SET_CARD_WIDE"
build_and_run_ssa bit_set_card_wide 42 "$BIT_SET_CARD_WIDE"

# A constant transmute of a 16-byte bit set kept only the low 64-bit word:
# the constant representation is a (lo, hi) pair and only lo was copied.
BIT_SET_CONST_TRANSMUTE_WIDE='package main
import "core:fmt"
K :: bit_set[0..<65]{32, 51, 64}
W :: transmute(u128)K
R :: transmute(bit_set[0..<65])(u128(0x1_0008_0001_0000_0000))
main :: proc() -> int {
	if W != (u128(1) << 64) + (u128(1) << 51) + (u128(1) << 32) { return 1 }
	if R != (bit_set[0..<65]{32, 51, 64}) { return 2 }
	if u64(W >> 64) != 1 { return 3 }
	w := W
	if transmute(bit_set[0..<65])(w) != K { return 4 }
	fmt.println(u64(W), u64(W >> 64))
	return 42
}'
build_and_run bit_set_const_transmute_wide 42 "$BIT_SET_CONST_TRANSMUTE_WIDE"
build_and_run_ssa bit_set_const_transmute_wide 42 "$BIT_SET_CONST_TRANSMUTE_WIDE"

# Complementing a 32-bit-backed set clears the bits above the named range.
# The mask went through `and r64, imm32`, which sign-extends: a 0xffffffff
# mask was a no-op, so the complement kept ones in the upper half of the
# register and compared unequal to an equal runtime value.
BIT_SET_COMPLEMENT_MASK='package main
import "core:fmt"
K32 :: bit_set[0..<32]{1, 18}
main :: proc() -> int {
	x := ~K32
	if x != ~K32 { return 1 }
	if !(x == ~K32) { return 2 }
	y := ~bit_set[0..<32]{31}
	if y != (~bit_set[0..<32]{31}) { return 3 }
	if 31 in y { return 4 }
	if card(y) != 31 { return 5 }
	z := ~bit_set[0..<64]{63}
	if !(z == ~bit_set[0..<64]{63}) { return 6 }
	fmt.println(u32(transmute(u32)x))
	return 42
}'
build_and_run bit_set_complement_mask 42 "$BIT_SET_COMPLEMENT_MASK"
build_and_run_ssa bit_set_complement_mask 42 "$BIT_SET_COMPLEMENT_MASK"

# Enum-backed bit sets are offset by the enum's smallest value when the
# backing type is defaulted, and indexed by the member value when it is
# written explicitly (the reference forces the lower bound to 0 then).
BIT_SET_ENUM_OFFSET='package main
import "core:fmt"
E :: enum { X = 2, Y = 5 }
main :: proc() -> int {
	s: bit_set[E] = {.X, .Y}
	if transmute(u8)s != 9 { return 1 }
	if size_of(bit_set[E]) != 1 { return 2 }
	if card(s) != 2 { return 3 }
	if .X not_in s { return 4 }
	t: bit_set[E; u8] = {.X, .Y}
	if transmute(u8)t != 36 { return 5 }
	if size_of(t) != 1 { return 6 }
	fmt.println(s, t)
	return 42
}'
build_and_run bit_set_enum_offset 42 "$BIT_SET_ENUM_OFFSET"
build_and_run_ssa bit_set_enum_offset 42 "$BIT_SET_ENUM_OFFSET"

# A file-scope constant of a matrix type with an f16 element type wrote only
# the integral elements: a float literal kept its default f64 type, and the
# 2-byte slot writer truncated the f64 bit pattern instead of rounding to f16.
F16_MATRIX_CONST='package main
M3h :: matrix[3, 3]f16
K :: M3h{0, -3, -3, 0.25, 0, 8, 0.5, 31, 0.5}
main :: proc() -> int {
	k := K
	a := transmute([9]u16)k
	want := [9]u16{0x0000, 0x3400, 0x3800, 0xc200, 0x0000, 0x4fc0, 0xc200, 0x4800, 0x3800}
	for i in 0 ..< 9 {
		if a[i] != want[i] { return 1 + i }
	}
	return 42
}'
build_and_run f16_matrix_const_aggregate 42 "$F16_MATRIX_CONST"
build_and_run_ssa f16_matrix_const_aggregate 42 "$F16_MATRIX_CONST"

# The parenthesized cast form of a scalar-to-matrix constant conversion
# ((M)(2), (M)(1.5), (M)(-2)) must build the diagonal image like M(2).
MATRIX_CONST_CAST='package main
M2 :: matrix[2, 2]f32
M2h :: matrix[2, 2]f16
K1 :: (M2)(2)
K2 :: (M2)(1.5)
K3 :: (M2h)(1)
K4 :: (M2)(-2)
main :: proc() -> int {
	a := transmute([4]u32)K1
	if a[0] != 0x40000000 || a[1] != 0 || a[2] != 0 || a[3] != 0x40000000 { return 1 }
	b := transmute([4]u32)K2
	if b[0] != 0x3fc00000 || b[3] != 0x3fc00000 || b[1] != 0 || b[2] != 0 { return 2 }
	h := transmute([4]u16)K3
	if h[0] != 0x3c00 || h[3] != 0x3c00 || h[1] != 0 || h[2] != 0 { return 3 }
	n := transmute([4]u32)K4
	if n[0] != 0xc0000000 || n[3] != 0xc0000000 || n[1] != 0 { return 4 }
	return 42
}'
build_and_run matrix_const_cast_broadcast 42 "$MATRIX_CONST_CAST"
build_and_run_ssa matrix_const_cast_broadcast 42 "$MATRIX_CONST_CAST"

# m * -2: the negated literal is an untyped constant, and the scalar operand
# becomes the diagonal matrix, so off-diagonal Inf*0 is a NaN and m*2 scales
# the columns of the stored matrix.
MATRIX_SCALAR_NEG='package main
M2 :: matrix[2, 2]f32
main :: proc() -> int {
	m := M2{1, 2, 3, 4}
	a := m * -2
	if a[0, 0] != -2 || a[0, 1] != -4 || a[1, 0] != -6 || a[1, 1] != -8 { return 1 }
	inf := f32(3.4e38) * f32(10)
	mi := M2{inf, 0, 0, 1}
	r := mi * 2
	if r[0, 0] != inf { return 2 }
	if r[0, 1] == r[0, 1] { return 3 }
	if r[1, 0] != 0 || r[1, 1] != 2 { return 4 }
	c := mi
	c *= 2
	if c[0, 1] == c[0, 1] { return 5 }
	return 42
}'
build_and_run matrix_scalar_neg_diag 42 "$MATRIX_SCALAR_NEG"
build_and_run_ssa matrix_scalar_neg_diag 42 "$MATRIX_SCALAR_NEG"

# Matrix-to-matrix conversions of the same shape convert every element
# (f32 -> f16 rounds, f32 -> f64 widens, and back).
MATRIX_CONVERT_ELEM='package main
M2f :: matrix[2, 2]f32
M2h :: matrix[2, 2]f16
M2d :: matrix[2, 2]f64
main :: proc() -> int {
	a := M2f{1.5, -2.25, 0.125, 65504}
	h := M2h(a)
	ha := transmute([4]u16)h
	if ha[0] != 0x3e00 || ha[1] != 0x3000 || ha[2] != 0xc080 || ha[3] != 0x7bff { return 1 }
	d := M2d(a)
	da := transmute([4]u64)d
	if da[0] != 0x3ff8000000000000 || da[2] != 0xc002000000000000 { return 2 }
	back := M2f(d)
	if back[0, 0] != 1.5 || back[0, 1] != -2.25 { return 3 }
	return 42
}'
build_and_run matrix_convert_elem 42 "$MATRIX_CONVERT_ELEM"
build_and_run_ssa matrix_convert_elem 42 "$MATRIX_CONVERT_ELEM"

# A SIMD-able square matrix product reduces its dot products pairwise, like
# llvm_vector_mul_pairwise_reduce_add: (1e8 + 1) + (-1e8 + 1) is 0, while a
# left-to-right sum gives 1.
MATRIX_SIMD_DOT='package main
M4 :: matrix[4, 4]f32
A :: M4{1e8, 1, -1e8, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
B :: M4{1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0}
main :: proc() -> int {
	c := A * B
	if c[0, 0] != 0 { return 1 }
	v := A * [4]f32{1, 1, 1, 1}
	if v[0] != 0 { return 2 }
	return 42
}'
build_and_run matrix_simd_dot_order 42 "$MATRIX_SIMD_DOT"
build_and_run_ssa matrix_simd_dot_order 42 "$MATRIX_SIMD_DOT"

# Quaternion division follows base:runtime quo_quaternionN (reciprocal of the
# norm, then r*q sums left to right), and abs sums real first - not storage
# order, not naive division. All exact bit patterns.
QUATERNION_ROUNDING='package main
main :: proc() -> int {
	q: quaternion128 = quaternion(imag=1, jmag=-1, kmag=-3, real=0.125)
	r: quaternion128 = quaternion(imag=-16, jmag=-16, kmag=1e-8, real=1.5)
	res := q / r
	if transmute(u32)res.x != 0x3dcd1944 { return 1 }
	if transmute(u32)res.y != 0xbdbd2b30 { return 2 }
	if transmute(u32)res.z != 0x3d5b0996 { return 3 }
	if transmute(u32)res.w != 0x39bf28f0 { return 4 }
	pr := q * r
	if transmute(u32)pr.x != 0xc2420000 { return 7 }
	if transmute(u32)pr.y != 0x42320000 { return 8 }
	if transmute(u32)pr.z != 0xc2120000 { return 9 }
	if transmute(u32)pr.w != 0x3e400002 { return 10 }
	q2: quaternion256 = quaternion(imag=0.125, jmag=1e8, kmag=1, real=-3)
	if transmute(u64)abs(q2) != 0x4197d78400000004 { return 5 }
	h: quaternion64 = quaternion(imag=0.25, jmag=2, kmag=-0.5, real=1.5)
	if transmute(u16)abs(h) != 0x4120 { return 6 }
	return 42
}'
build_and_run quaternion_div_abs_rounding 42 "$QUATERNION_ROUNDING"
build_and_run_ssa quaternion_div_abs_rounding 42 "$QUATERNION_ROUNDING"

# A complex value times an untyped float constant expression: 1.0/3.0 rounds
# to f32 before the complex scalar multiply.
COMPLEX_SCALAR_CONST='package main
main :: proc() -> int {
	c: complex64 = complex(1, 2)
	r := c * (1.0/3.0)
	if transmute(u32)real(r) != 0x3eaaaaab { return 1 }
	if transmute(u32)imag(r) != 0x3f2aaaab { return 2 }
	return 42
}'
build_and_run complex_scalar_const_expr 42 "$COMPLEX_SCALAR_CONST"
build_and_run_ssa complex_scalar_const_expr 42 "$COMPLEX_SCALAR_CONST"

# A scalar narrower than 64 bits converted to i128/u128 extends through 64
# bits; the SSA backend used the narrow register as the low word and shifted
# the high fill by 63 in the narrow type.
PAIR_EXT_NARROW='package main
main :: proc() -> int {
	x: u16be = 0xe6cd
	u := u128(x)
	if u64(u) != 0xe6cd { return 1 }
	if u64(u >> 64) != 0 { return 2 }
	y: i8 = -3
	s := i128(y)
	if u64(s) != 0xfffffffffffffffd { return 3 }
	if u64(u128(s) >> 64) != 0xffffffffffffffff { return 4 }
	return 42
}'
build_and_run pair_extension_narrow 42 "$PAIR_EXT_NARROW"
build_and_run_ssa pair_extension_narrow 42 "$PAIR_EXT_NARROW"

# A compound assignment to a 128-bit map element keeps the constant's high
# word: the hand-built binary in sema left an untyped literal at its default
# one-word type, so both backends lost the high half.
MAP128_COMPOUND='package main
main :: proc() -> int {
	m := map[int]u128{1 = 0x80000000000000000000000000000000}
	m[1] -= 5
	if u64(m[1] >> 64) != 0x7fffffffffffffff { return 1 }
	if u64(m[1]) != 0xfffffffffffffffb { return 2 }
	m[1] = 0x80000000000000000000000000000000
	m[1] -= 0xe020009b8af41acd7f14859686bf6031
	if u64(m[1] >> 64) != 0x9fdfff64750be532 { return 3 }
	if u64(m[1]) != 0x80eb7a6979409fcf { return 4 }
	n := map[int]u128{2 = 0x10000000000000000}
	n[2] += 0x20000000000000003
	if u64(n[2] >> 64) != 3 { return 5 }
	if u64(n[2]) != 3 { return 6 }
	s := map[int]i128{0 = -1}
	s[0] -= 2
	if u64(s[0]) != 0xfffffffffffffffd { return 7 }
	if u64(s[0] >> 64) != 0xffffffffffffffff { return 8 }
	return 42
}'
build_and_run map_128_compound 42 "$MAP128_COMPOUND"
build_and_run_ssa map_128_compound 42 "$MAP128_COMPOUND"

# A field or element read through a map index must see the zero value for a
# missing key: the SSA address form of `m[k]` is null when absent (the `&m[k]`
# rule), and the chained load dereferenced it (garbage / a crash) instead of
# guarding with a zeroed temp.
MAP_INDEX_FIELD_MISSING='package main
MV_P :: struct { a: i64, b: i64, c: i64 }
main :: proc() -> int {
	mp: map[int]MV_P
	mp[1] = MV_P{a = 7, b = 8, c = 9}
	if mp[1].a != 7 { return 1 }
	if mp[2].a != 0 { return 2 }
	if mp[2].c != 0 { return 3 }
	ma: map[int][4]int
	ma[1] = [4]int{10, 20, 30, 40}
	if ma[1][2] != 30 { return 4 }
	if ma[2][2] != 0 { return 5 }
	return 42
}'
build_and_run map_index_field_missing 42 "$MAP_INDEX_FIELD_MISSING"
build_and_run_ssa map_index_field_missing 42 "$MAP_INDEX_FIELD_MISSING"

# A one-word operand in a 128-bit binary is widened to the pair (the frontend
# can leave one unconverted): the high word is the sign/zero fill, never the
# stale RDX of the previous evaluation.
PAIR_NARROW_OPERAND='package main
main :: proc() -> int {
	m := map[int]u128{1 = 0x10000000000000000}
	y: u64 = 3
	m[1] += y
	if u64(m[1] >> 64) != 1 { return 1 }
	if u64(m[1]) != 3 { return 2 }
	n := map[int]i128{1 = 0}
	z: i8 = -1
	n[1] += z
	if u64(n[1] >> 64) != 0xffffffffffffffff { return 3 }
	if u64(n[1]) != 0xffffffffffffffff { return 4 }
	return 42
}'
build_and_run pair_narrow_operand 42 "$PAIR_NARROW_OPERAND"
build_and_run_ssa pair_narrow_operand 42 "$PAIR_NARROW_OPERAND"

# A zero-byte (or nil-procedure) make never reaches the allocator: the
# reference mem_alloc_bytes answers (nil, nil) without a call. The SSA
# make lowering used to call the allocator unconditionally, observable as
# an extra size-0 allocation for make([dynamic]int, 0), make([]T, 0) and
# inside the fmt.tprintf buffer growth.
MAKE_ZERO_ALLOCATOR_GUARD='package main

import "base:runtime"
import "core:fmt"

Counting :: struct {
	backing:  runtime.Allocator,
	allocs:   int,
	nilfrees: int,
}

Zero_Sized :: struct {}

counting_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := transmute(^Counting)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		c.allocs += 1
	}
	if mode == .Free && old_memory == nil {
		c.nilfrees += 1
	}
	return c.backing.procedure(c.backing.data, mode, size, alignment, old_memory, old_size, location)
}

main :: proc() -> int {
	cnt: Counting
	cnt.backing = runtime.default_allocator()
	ca := runtime.Allocator{procedure = counting_proc, data = &cnt}
	z := make([]int, 0, ca)
	if len(z) != 0 || cnt.allocs != 0 { return 1 }
	d := make([dynamic]int, 0, ca)
	if len(d) != 0 || cnt.allocs != 0 { return 2 }
	n: int = 0
	r := make([]byte, n, ca)
	if len(r) != 0 || cnt.allocs != 0 { return 3 }
	three := make([]int, 3, ca)
	if cnt.allocs != 1 || len(three) != 3 { return 4 }
	delete(three)
	// A nil allocator procedure also answers (nil, nil) silently, and
	// the stored len/cap stay zero like a failed allocation.
	nil_alloc := runtime.Allocator{}
	ns := make([]int, 3, nil_alloc)
	if len(ns) != 0 || raw_data(ns) != nil { return 5 }
	nd := make([dynamic]int, 2, 5, nil_alloc)
	if len(nd) != 0 || cap(nd) != 0 { return 6 }
	// `new` shares the guard: a nil procedure (or a zero-sized type)
	// yields a nil pointer with no allocator call.
	np, nerr := new(int, nil_alloc)
	if np != nil || nerr != nil { return 9 }
	np1 := new(int, nil_alloc)
	if np1 != nil { return 10 }
	zp := new(Zero_Sized, ca)
	if zp != nil { return 11 }
	if cnt.allocs != 1 { return 12 }
	// fmt buffer growth goes through a zero-length make first: exactly
	// one counted allocation for a short tprintf.
	tc: Counting
	tc.backing = context.temp_allocator
	old_temp := context.temp_allocator
	context.temp_allocator = runtime.Allocator{procedure = counting_proc, data = &tc}
	s := fmt.tprintf("v-%d", 42)
	context.temp_allocator = old_temp
	if len(s) != 4 { return 7 }
	if tc.allocs != 1 { return 8 }
	// Growing a fresh dynamic array frees no old buffer: the first
	// append must not reach the allocator with a Free of nil (the SSA
	// grow used to free unconditionally after copying).
	ac2: Counting
	ac2.backing = runtime.default_allocator()
	ca2 := runtime.Allocator{procedure = counting_proc, data = &ac2}
	dyn2 := make([dynamic]byte, 0, ca2)
	append(&dyn2, 65, 66, 67)
	if len(dyn2) != 3 || dyn2[2] != 67 { return 13 }
	delete(dyn2)
	if ac2.nilfrees != 0 { return 14 }
	if tc.nilfrees != 0 { return 15 }
	return 42
}'
build_and_run make_zero_allocator_guard 42 "$MAKE_ZERO_ALLOCATOR_GUARD"
build_and_run_ssa make_zero_allocator_guard 42 "$MAKE_ZERO_ALLOCATOR_GUARD"

# Compound assignment reads the old value AFTER the right side runs (the
# reference does the same): a call that aliases the target must be visible to
# the read-modify-write. Both backends used to load the old value first, so the
# call's update was overwritten by old + rhs.
COMPOUND_ASSIGN_RHS_ORDER='package main

S :: struct {
	a: u64,
	q: u128,
	bs: bit_set[0..<8; u16],
}

bump :: proc(p: ^u64) -> u64 {
	p^ += 5
	return 7
}

bump_ok :: proc(p: ^u64) -> (u64, bool) {
	p^ += 5
	return 7, true
}

bump_q :: proc(p: ^u128) -> u128 {
	p^ += 5
	return 7
}

bump_bs :: proc(p: ^bit_set[0..<8; u16]) -> bit_set[0..<8; u16] {
	p^ |= {1}
	return {2}
}

bump_arr :: proc(p: ^[4]u64, i: ^int) -> u64 {
	p[0] = 100
	i^ = 2
	return 2
}

main :: proc() -> int {
	x: u64 = 1
	x += bump(&x)
	if x != 13 { return 1 }
	y: u64 = 1
	y += bump_ok(&y) or_else 100
	if y != 13 { return 2 }
	s: S
	s.a = 1
	s.a += bump(&s.a)
	if s.a != 13 { return 3 }
	s.q = 1
	s.q += bump_q(&s.q)
	if s.q != 13 { return 4 }
	s.bs = {0}
	s.bs += bump_bs(&s.bs)
	if transmute(u16)(s.bs) != 7 { return 5 }
	arr := [4]u64{1, 2, 3, 4}
	i := 0
	arr[i] += bump_arr(&arr, &i)
	if arr[0] != 102 || i != 2 { return 6 }
	return 42
}'
build_and_run compound_assign_rhs_order 42 "$COMPOUND_ASSIGN_RHS_ORDER"
build_and_run_ssa compound_assign_rhs_order 42 "$COMPOUND_ASSIGN_RHS_ORDER"

# Storing a 128-bit member into a union: the union conversion zero-filled its
# temp with RDX, which holds the high word of the pair, so the high word was
# lost before the store (assertion, comma-ok and type switch all read it back).
UNION_128_MEMBER='package main
U :: union { u8, u128 }
main :: proc() -> int {
	u: U
	u = u128(0x112233445566778899aabbccddeeff00)
	w := u.(u128)
	if u64(w >> 64) != 0x1122334455667788 { return 1 }
	if u64(w) != 0x99aabbccddeeff00 { return 2 }
	if w2, ok := u.(u128); !ok || u64(w2 >> 64) != 0x1122334455667788 { return 3 }
	switch v in u {
	case u128:
		if u64(v >> 64) != 0x1122334455667788 { return 4 }
		if u64(v) != 0x99aabbccddeeff00 { return 5 }
	case u8:
		return 6
	}
	u8p := cast(^u8)&u
	u8p^ = 0x77
	if u64(u.(u128)) != 0x99aabbccddeeff77 { return 7 }
	return 42
}'
build_and_run union_128_member 42 "$UNION_128_MEMBER"
build_and_run_ssa union_128_member 42 "$UNION_128_MEMBER"

build_and_run bit_set_named_alias_compare 42 'package main
Wide :: bit_set[0..<128]
S :: struct { set: Wide }
Small :: bit_set[0..<8]
SS :: struct { set: Small }
main :: proc() -> int {
	s: S
	b: bit_set[0..<128]
	if b != s.set { return 1 }
	ss: SS
	c: bit_set[0..<8]
	c = {0, 7}
	ss.set = {0}
	if !(c > ss.set) { return 2 }
	if c == ss.set { return 3 }
	return 42
}'

build_and_run bit_set_import_nested_alias_compare 42 'package main
import "core:fmt"
main :: proc() -> int {
	Wide :: bit_set[0..<128]
	S :: struct { set: Wide }
	s: S
	b: Wide
	if b != s.set { return 1 }
	s.set = {1}
	if b == s.set { return 2 }
	fmt.println("ok")
	return 42
}'

PKG_BITSET="$TMP/pkg_bitset"
mkdir -p "$PKG_BITSET/flags"
cat > "$PKG_BITSET/flags/flags.odin" <<'EOF'
package flags
Color :: enum { Red, Green, Blue }
Flags :: bit_set[Color]
both :: proc() -> Flags { return {Color.Red, Color.Blue} }
EOF
cat > "$PKG_BITSET/main.odin" <<'EOF'
package main
import "flags"
main :: proc() -> int {
	f := flags.both()
	if !(flags.Color.Red in f) { return 1 }
	g: flags.Flags = {flags.Color.Green}
	if flags.Color.Green in f { return 2 }
	if g != {flags.Color.Green} { return 3 }
	return 42
}
EOF
run_package_program package_bit_set "$PKG_BITSET" 42 ""

build_and_run complex_numbers 42 'package main
addc :: proc(a, b: complex128) -> complex128 { return a + b }
main :: proc() -> int {
	a := 1 + 2i
	b := 1.5 + 2.5i
	if real(a) != 1.0 || imag(a) != 2.0 { return 1 }
	if real(b) != 1.5 || imag(b) != 2.5 { return 2 }
	c := a * b
	if real(c) != -3.5 || imag(c) != 5.5 { return 3 }
	d := a / b
	if real(d) < 0.76 || real(d) > 0.77 { return 4 }
	e: complex64 = 1.5
	if real(e) != 1.5 || imag(e) != 0.0 { return 5 }
	f := addc(a, b)
	if real(f) != 2.5 || imag(f) != 4.5 { return 6 }
	g := -a
	if real(g) != -1.0 || imag(g) != -2.0 { return 7 }
	if a == b { return 8 }
	if a != a { return 9 }
	h: complex128 = 3
	if real(h) != 3.0 { return 10 }
	s := a - b
	if real(s) != -0.5 || imag(s) != -0.5 { return 11 }
	if size_of(complex64) != 8 || size_of(complex128) != 16 { return 12 }
	return 42
}'

build_and_run simd_vectors 42 'package main
V4 :: #simd[4]f32
addv :: proc(a, b: V4) -> V4 { return a + b }
main :: proc() -> int {
	a := #simd[4]f32{1, 2, 3, 4}
	b := #simd[4]f32{10, 20, 30, 40}
	c := a * b
	arr := transmute([4]f32, c)
	if int(arr[0]) != 10 || int(arr[1]) != 40 || int(arr[2]) != 90 || int(arr[3]) != 160 { return 1 }
	d := addv(a, b)
	darr := transmute([4]f32, d)
	if int(darr[0]) != 11 || int(darr[3]) != 44 { return 2 }
	if size_of(V4) != 16 || len(a) != 4 { return 3 }
	e := -a
	earr := transmute([4]f32, e)
	if int(earr[0]) != -1 || int(earr[3]) != -4 { return 4 }
	f := #simd[2]f64{1.5, 2.5}
	farr := transmute([2]f64, f + f)
	if farr[0] != 3.0 || farr[1] != 5.0 { return 5 }
	return 42
}'

build_and_run dynamic_arrays 42 'package main
main :: proc() -> int {
	d: [dynamic]int
	append(&d, 10, 20, 30)
	if len(d) != 3 || cap(d) < 3 { return 1 }
	if d[0] + d[1] + d[2] != 60 { return 2 }
	append(&d, 40)
	if d[3] != 40 { return 3 }
	src := [2]int{50, 60}
	append(&d, src[:])
	if len(d) != 6 || d[5] != 60 { return 4 }
	v := pop(&d)
	if v != 60 || len(d) != 5 { return 5 }
	d[0] = 99
	s := d[1:3]
	if len(s) != 2 || s[0] != 20 { return 6 }
	clear(&d)
	if len(d) != 0 { return 7 }
	append(&d, 42)
	if d[0] != 42 { return 8 }
	sum := 0
	for x in d { sum += x }
	if sum != 42 { return 9 }
	return 42
}'

# append returns the number of elements appended, not the new length. The
# fixed-capacity path used to leave the updated length in RAX, so a partially
# fitting append reported len+appended (core:crypto/noise hit this).
build_and_run append_return_count 42 'package main
E :: struct { a: int, b: u8 }
main :: proc() -> int {
	g: [dynamic]int
	defer delete(g)
	if append(&g, 1) != 1 { return 1 }
	if append(&g, 2, 3) != 2 { return 2 }
	src := []int{4, 5, 6}
	if append(&g, ..src) != 3 { return 3 }
	empty := []int{}
	if append(&g, ..empty) != 0 { return 4 }
	if len(g) != 6 { return 5 }

	f: [dynamic; 4]int
	three := []int{1, 2, 3}
	if append(&f, ..three) != 3 { return 6 }
	four := []int{4, 5, 6, 7}
	if append(&f, ..four) != 1 { return 7 }
	if append(&f, 8) != 0 { return 8 }
	if len(f) != 4 { return 9 }
	clear(&f)
	if append(&f, 1, 2) != 2 { return 10 }
	if append(&f, 3, 4, 5) != 2 { return 11 }
	if len(f) != 4 { return 12 }

	sd: #soa[dynamic]E
	defer delete(sd)
	if append(&sd, E{1, 1}) != 1 { return 13 }
	if append(&sd, E{2, 2}, E{3, 3}) != 2 { return 14 }
	se := []E{{4, 4}, {5, 5}}
	if append(&sd, ..se) != 2 { return 15 }
	if len(sd) != 5 { return 16 }

	sf: #soa[dynamic; 4]E
	if append(&sf, ..[]E{{1, 1}, {2, 2}, {3, 3}}) != 3 { return 17 }
	if append(&sf, ..se) != 1 { return 18 }
	if append(&sf, E{6, 6}) != 0 { return 19 }
	if len(sf) != 4 { return 20 }
	clear(&sf)
	if append(&sf, E{7, 7}, E{8, 8}) != 2 { return 21 }
	return 42
}'

build_and_run spread_append_staging 42 'package main
import "core:os"
rss_kb :: proc() -> int {
	statm, err := os.read_entire_file("/proc/self/statm", context.temp_allocator)
	if err != nil { return -1 }
	pages := 0
	for c in statm {
		if c == (u8)(32) { break }
		pages = pages * 10 + int(c - (u8)(48))
	}
	return pages * 4
}
main :: proc() -> int {
	// Spread append from the destination itself: growth moves the buffer,
	// the source must survive it.
	d: [dynamic]u8
	for i in 0 ..< 100 {
		append(&d, u8(i))
	}
	append(&d, ..d[:])
	if len(d) != 200 { return 1 }
	for i in 0 ..< 100 {
		if d[i] != d[100 + i] { return 2 }
	}
	delete(d)

	// Spread append from another slice must not stage a copy per call:
	// 300k one-byte appends used to mmap a page each, past 1 GiB of RSS.
	start := rss_kb()
	out: [dynamic]u8
	src := make([]u8, 4)
	defer delete(src)
	n := 1
	for i in 0 ..< 300_000 {
		append(&out, ..src[:n])
	}
	grew := rss_kb() - start
	if len(out) != 300_000 { return 3 }
	delete(out)
	if grew > 262_144 { return 4 }
	return 42
}'

build_and_run generic_procedures 42 'package main
twice :: proc(x: $T) -> T { return identity(x) }
identity :: proc(x: $T) -> T { return x }
max :: proc(a: $T, b: T) -> T {
	if a > b { return a }
	return b
}
sum_slice :: proc(s: []$T) -> int {
	n := 0
	for v in s { n += int(v) }
	return n
}
first :: proc(p: ^$T) -> T { return p^ }
count_down :: proc(n: int, x: $T) -> T {
	if n <= 0 { return x }
	return count_down(n - 1, x)
}
sz :: proc(x: $T) -> int { return size_of(T) }
main :: proc() -> int {
	if max(1, 2) != 2 { return 1 }
	if max(1.5, 2.5) != 2.5 { return 2 }
	if twice(41) + 1 != 42 { return 3 }
	a := [3]int{10, 20, 12}
	if sum_slice(a[:]) != 42 { return 4 }
	x := 40
	if first(&x) != 40 { return 5 }
	if count_down(100, 42) != 42 { return 6 }
	if sz(i32(1)) != 4 { return 7 }
	return 42
}'

build_and_run generic_structs 42 'package main
Stack :: struct($T: typeid) { data: [dynamic]T, n: int }
Pair :: struct($A: typeid, $B: typeid) { first: A, second: B }
push42 :: proc(s: ^Stack(int)) {
	append(&s.data, 40)
	s.n = 2
}
main :: proc() -> int {
	st: Stack(int)
	push42(&st)
	append(&st.data, 42)
	if st.data[0] + st.data[1] != 82 { return 1 }
	p := Pair(int, string){first = 42, second = "hi"}
	if p.first != 42 || p.second != "hi" { return 2 }
	q: Stack(string)
	append(&q.data, "hello")
	if q.data[0] != "hello" { return 3 }
	if size_of(Stack(int)) != size_of(Stack(int)) { return 4 }
	return 42
}'

# Regression: the generic body is checked once per instantiation over the same
# ast nodes, so checking `{}` against a struct V must not rewrite the shared
# node into a struct literal - later instantiations of the same proc (int,
# string, array) still have to see a zero-value brace literal.
build_and_run generic_brace_zero_across_instantiations 42 'package main
T :: struct($V: typeid) { v: V }
S :: struct { x: int }
get :: proc(t: ^T($V)) -> (V, bool) {
	return {}, false
}
main :: proc() -> int {
	ts: T(S)
	if _, ok := get(&ts); ok { return 1 }
	ta: T([2]int)
	if _, ok := get(&ta); ok { return 2 }
	ti: T(int)
	vi, oki := get(&ti)
	if vi != 0 || oki { return 3 }
	tstr: T(string)
	vs, oks := get(&tstr)
	if vs != "" || oks { return 4 }
	return 42
}'

PKG_GENERIC_STRUCT="$TMP/pkg_generic_struct"
mkdir -p "$PKG_GENERIC_STRUCT/stack"
cat > "$PKG_GENERIC_STRUCT/stack/stack.odin" <<'EOF'
package stack
Stack :: struct($T: typeid) { data: [dynamic]T }
push :: proc(s: ^Stack($T), v: T) { append(&s.data, v) }
EOF
cat > "$PKG_GENERIC_STRUCT/main.odin" <<'EOF'
package main
import "stack"
main :: proc() -> int {
	s: stack.Stack(int)
	stack.push(&s, 42)
	if s.data[0] != 42 { return 1 }
	q: stack.Stack(string)
	stack.push(&q, "hi")
	if q.data[0] != "hi" { return 2 }
	return 42
}
EOF
run_package_program package_generic_struct "$PKG_GENERIC_STRUCT" 42 ""

build_and_run implicit_context 42 'package main
get_ctx :: proc() -> int { return int(context) }
passes :: proc(x: int) -> int { return get_ctx() + x }
nocontext :: proc "contextless" (x: int) -> int { return x + 1 }
main :: proc() -> int {
	context = transmute(Context, 40)
	if get_ctx() != 40 { return 1 }
	if passes(2) != 42 { return 2 }
	if nocontext(41) != 42 { return 3 }
	return 42
}'

build_and_run custom_iterators 42 'package main
split_iter :: proc(s: ^string, idx: ^int) -> (string, bool) {
	if idx^ >= len(s^) { return "", false }
	start := idx^
	for start < len(s^) && s^[start] != u8(46) { start += 1 }
	res := s^[idx^:start]
	idx^ = start + 1
	return res, true
}
count_iter :: proc(state: ^[3]int) -> (int, int, bool) {
	if state[0] >= state[2] { return 0, 0, false }
	v := state[1]
	state[0] += 1
	state[1] += 10
	return v, state[0] - 1, true
}
make_arr :: proc() -> [3]int { return [3]int{10, 20, 12} }
main :: proc() -> int {
	text := "a.bb.ccc"
	idx := 0
	n := 0
	for part in split_iter(&text, &idx) {
		n += len(part)
	}
	if n != 6 { return 1 }
	st := [3]int{0, 5, 3}
	sum := 0
	for v, i in count_iter(&st) {
		sum += v + i
	}
	if sum != 48 { return 2 }
	total := 0
	for v in make_arr() { total += v }
	if total != 42 { return 3 }
	return 42
}'

build_and_run simd_int_compare_ops 42 'package main
main :: proc() -> int {
	a := #simd[4]i32{10, 7, 6, 5}
	b := #simd[4]i32{3, 2, 4, 5}
	c := a * b + a - b
	ca := transmute([4]i32, c)
	if ca[0] != 37 || ca[1] != 19 || ca[2] != 26 || ca[3] != 25 { return 1 }
	if !(a != b) { return 2 }
	if a == b { return 3 }
	d := a & b
	da := transmute([4]i32, d)
	if da[0] != 2 || da[1] != 2 || da[2] != 4 || da[3] != 5 { return 4 }
	e := ~a
	ea := transmute([4]i32, e)
	if ea[0] != -11 || ea[1] != -8 { return 5 }
	f := -a
	fa := transmute([4]i32, f)
	if fa[0] != -10 || fa[3] != -5 { return 6 }
	a += b
	aa := transmute([4]i32, a)
	if aa[0] != 13 || aa[1] != 9 || aa[2] != 10 || aa[3] != 10 { return 7 }
	u := #simd[16]u8{200, 7, 6, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	v := #simd[16]u8{100, 2, 4, 5, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0}
	w := u + v
	wa := transmute([16]u8, w)
	if wa[0] != 44 || wa[1] != 9 { return 8 }
	bo := #simd[16]bool{true, false, true, true, false, false, false, false, false, false, false, false, false, false, false, false}
	bp := #simd[16]bool{true, true, false, true, false, false, false, false, false, false, false, false, false, false, false, false}
	bq := bo & bp
	ba := transmute([16]bool, bq)
	if !ba[0] || ba[1] || ba[2] || !ba[3] { return 10 }
	if bo == bp { return 11 }
	bn := ~bo
	bna := transmute([16]bool, bn)
	if bna[0] || !bna[1] || bna[2] || bna[3] { return 12 }
	fl := #simd[4]f32{1, 2, 3, 4}
	if !(fl == fl) { return 13 }
	g := #simd[2]f64{1.5, 2.5}
	if !(g != #simd[2]f64{1.5, 9.5}) { return 14 }
	big := #simd[8]i32{1,2,3,4,5,6,7,8}
	bigs := big + big
	bsa := transmute([8]i32, bigs)
	if bsa[7] != 16 || bsa[0] != 2 { return 15 }
	return 42
}'

ssa_append ssa_append_ptr 'package main

import "base:runtime"

grow_probe :: #force_no_inline proc(p: ^[dynamic]int, x: int) -> int {
	return append(p, x)
}

append_probe :: #force_no_inline proc() -> int {
	d: [dynamic]int
	defer delete(d)
	n := 0
	n += grow_probe(&d, 10)
	n += grow_probe(&d, 20)
	n += grow_probe(&d, 30)
	if n != 3 { return 1 }
	if len(d) != 3 { return 2 }
	if d[0] != 10 || d[1] != 20 || d[2] != 30 { return 3 }
	_ = append(&d, 40, 50)
	if len(d) != 5 { return 4 }
	if d[3] != 40 || d[4] != 50 { return 5 }
	append(&d, ..[]int{60, 70})
	if len(d) != 7 { return 6 }
	if d[5] != 60 || d[6] != 70 { return 7 }
	return 0
}

main :: proc() -> int {
	return append_probe()
}'

ssa_c_vararg ssa_c_va_arg 'package main

import "base:intrinsics"
import "core:c/libc"

format :: proc "c" (buf: []u8, fmt_str: cstring, #c_vararg args: ..any) -> libc.int {
	list: libc.va_list
	libc.va_start(&list, args)
	defer libc.va_end(&list)
	return libc.vsnprintf(raw_data(buf), libc.size_t(len(buf)), fmt_str, &list)
}

sum :: proc "c" (n: int, #c_vararg args: ..any) -> int {
	list: libc.va_list
	libc.va_start(&list, args)
	total := n
	total += intrinsics.c_va_arg(&list, int)
	total += int(intrinsics.c_va_arg(&list, f64))
	s := intrinsics.c_va_arg(&list, string)
	libc.va_end(&list)
	return total + len(s)
}

main :: proc() -> int {
	buf: [128]u8
	n := format(buf[:], "%d %s %.3f", i32(42), cstring("str"), f64(3.14159))
	if int(n) != 12 || string(buf[:int(n)]) != "42 str 3.142" { return 1 }
	if sum(1, 2, f64(3.0), "abcd") != 10 { return 2 }
	n = format(buf[:], "%d %d %d %d %d %d %d %d %d", i32(1), i32(2), i32(3), i32(4), i32(5), i32(6), i32(7), i32(8), i32(9))
	if string(buf[:int(n)]) != "1 2 3 4 5 6 7 8 9" { return 3 }
	n = format(buf[:], "%.1f %.1f %.1f %.1f %.1f %.1f %.1f %.1f %.1f %.1f", f32(1), f32(2), f32(3), f32(4), f32(5), f32(6), f32(7), f32(8), f32(9), f32(10))
	if string(buf[:int(n)]) != "1.0 2.0 3.0 4.0 5.0 6.0 7.0 8.0 9.0 10.0" { return 4 }
	return 0
}'

ssa_hasher ssa_hasher_modes 'package main

import "base:intrinsics"

K :: struct { a: int, b: u8, tag: string }

Hash_Proc :: #type proc "contextless" (data: rawptr, seed: uintptr) -> uintptr

apply :: #force_no_inline proc(h: Hash_Proc, p: rawptr, seed: uintptr) -> uintptr {
	return h(p, seed)
}

hash_probe :: #force_no_inline proc() -> int {
	hasher := intrinsics.type_hasher_proc(K)
	k := K{a = 7, b = 3, tag = "xy"}
	h := hasher(&k, 0)
	if h == 0 { return 1 }
	if hasher(&k, 0) != h { return 2 }
	if apply(hasher, &k, 0) != h { return 3 }
	k2 := k
	k2.b = 4
	if hasher(&k2, 0) == h { return 4 }
	if hasher(&k, 999) == h { return 5 }
	return 0
}

map_probe :: #force_no_inline proc() -> int {
	m := make(map[K]int)
	defer delete(m)
	keys := [8]K{{1, 1, "one"}, {2, 2, "two"}, {3, 3, "three"}, {4, 4, "four"}, {5, 5, "five"}, {6, 6, "six"}, {7, 7, "seven"}, {8, 8, "eight"}}
	for k, i in keys { m[k] = i + 10 }
	for k, i in keys {
		v, ok := m[k]
		if !ok || v != i + 10 { return 1 }
	}
	for i in 0 ..< 4 { delete_key(&m, keys[i]) }
	if len(m) != 4 { return 2 }
	return 0
}

main :: proc() -> int {
	if r := hash_probe(); r != 0 { return r }
	if r := map_probe(); r != 0 { return 10 + r }
	return 0
}'

ssa_machine_builtins ssa_machine_builtins main,recurse,walk,trap_probe,cpuid_probe 'package main

import "base:intrinsics"
import "core:fmt"

recurse :: #force_no_inline proc(depth: int) -> uintptr {
	if depth == 0 {
		return uintptr(intrinsics.frame_address())
	}
	return recurse(depth - 1)
}

walk :: #force_no_inline proc() -> uintptr {
	return uintptr(intrinsics.frame_address(1))
}

trap_probe :: #force_no_inline proc(x: int) -> int {
	if x == 0x7fff_ffff {
		intrinsics.debug_trap()
	}
	return x + 1
}

cpuid_probe :: #force_no_inline proc(leaf, subleaf: u32) -> (u32, u32, u32, u32) {
	return intrinsics.x86_cpuid(leaf, subleaf)
}

main :: proc() -> int {
	sp := uintptr(intrinsics.stack_pointer())
	fp := uintptr(intrinsics.frame_address())
	fmt.printf("sp nonzero %v\n", sp != 0)
	fmt.printf("fp nonzero %v\n", fp != 0)
	fmt.printf("walk is caller frame %v\n", walk() == fp)
	fmt.printf("recurse nonzero %v\n", recurse(2) != 0)
	ra := uintptr(intrinsics.return_address())
	ara := uintptr(intrinsics.address_of_return_address())
	fmt.printf("ra nonzero %v\n", ra != 0)
	fmt.printf("ara == fp+8 %v\n", ara == fp + 8)
	fmt.printf("ra == *ara %v\n", ra == uintptr((^rawptr)(ara)^))
	t1 := intrinsics.read_cycle_counter()
	t2 := intrinsics.read_cycle_counter()
	fmt.printf("tsc monotonic %v\n", t2 >= t1)
	fmt.printf("tsc nonzero %v\n", t1 != 0)
	pairs := [][2]u32{{0, 0}, {1, 0}, {7, 0}, {7, 1}, {0x8000_0000, 0}}
	for p in pairs {
		a, b, c, d := cpuid_probe(p[0], p[1])
		// Leaf 1 EBX bits 24-31 are the initial APIC id: it identifies the
		// core, so two processes can legitimately see different values.
		if p[0] == 1 {
			b &= 0x00ff_ffff
		}
		fmt.printf("cpuid %d %d: %d %d %d %d\n", p[0], p[1], a, b, c, d)
	}
	xa, xd := intrinsics.x86_xgetbv(0)
	fmt.printf("xgetbv nonzero %v\n", xa != 0 || xd != 0)
	if trap_probe(1) != 2 { return 1 }
	return 42
}'

ssa_vec_and_direct vec128_ssa 'package main

import "core:simd"

// The _dq_round_simd128 kind set: aggregate local init/copy, vector add/xor,
// shifts by a vector count, shuffles and a 4-result return.
_ROT_16: simd.u32x4 : {16, 16, 16, 16}
_ROT_12L: simd.u32x4 : {12, 12, 12, 12}
_ROT_12R: simd.u32x4 : {20, 20, 20, 20}
_ROT_8L: simd.u32x4 : {8, 8, 8, 8}
_ROT_8R: simd.u32x4 : {24, 24, 24, 24}
_ROT_7L: simd.u32x4 : {7, 7, 7, 7}
_ROT_7R: simd.u32x4 : {25, 25, 25, 25}

dq_round :: proc(v0, v1, v2, v3: simd.u32x4) -> (simd.u32x4, simd.u32x4, simd.u32x4, simd.u32x4) {
	v0, v1, v2, v3 := v0, v1, v2, v3

	v0 = simd.add(v0, v1)
	v3 = simd.bit_xor(v3, v0)
	v3 = simd.bit_xor(simd.shl(v3, _ROT_16), simd.shr(v3, _ROT_16))

	v2 = simd.add(v2, v3)
	v1 = simd.bit_xor(v1, v2)
	v1 = simd.bit_xor(simd.shl(v1, _ROT_12L), simd.shr(v1, _ROT_12R))

	v0 = simd.add(v0, v1)
	v3 = simd.bit_xor(v3, v0)
	v3 = simd.bit_xor(simd.shl(v3, _ROT_8L), simd.shr(v3, _ROT_8R))

	v2 = simd.add(v2, v3)
	v1 = simd.bit_xor(v1, v2)
	v1 = simd.bit_xor(simd.shl(v1, _ROT_7L), simd.shr(v1, _ROT_7R))

	v1 = simd.shuffle(v1, v1, 1, 2, 3, 0)
	v2 = simd.shuffle(v2, v2, 2, 3, 0, 1)
	v3 = simd.shuffle(v3, v3, 3, 0, 1, 2)
	return v0, v1, v2, v3
}

// A single vector result (XMM0 return) with a vector literal operand.
bump :: proc(v: simd.u32x4) -> simd.u32x4 {
	return simd.add(v, simd.u32x4{1, 2, 3, 4})
}

// General shuffles: multi-source (2 x u64 lanes) and sub-dword (byte lanes).
unpack_lo :: proc(a, b: simd.u64x2) -> simd.u64x2 {
	return simd.shuffle(a, b, 0, 2)
}

byte_alignr :: proc(a, b: simd.u8x16) -> simd.u8x16 {
	return simd.shuffle(a, b, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18)
}

// Scalar splat shift counts.
shl_scalar :: proc(a: simd.u32x4, n: u32) -> simd.u32x4 {
	return simd.shl(a, n)
}

// Float lanes use the packed float forms.
fscale :: proc(a, b: simd.f32x4) -> simd.f32x4 {
	return simd.add(simd.mul(a, b), b)
}

// Vector compare / select / reduce: a SIMD byte scan.
_LANE_IDX: simd.u8x16 : {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
_LANE_FF: simd.u8x16 : u8(0xff)
_LANE_00: simd.u8x16 : u8(0)

find_first :: proc(data: []u8, c: u8) -> int {
	c_vec: simd.u8x16 = c
	i := 0
	for ; i + 16 <= len(data); i += 16 {
		s0 := (^simd.u8x16)(raw_data(data[i:]))^
		c0 := simd.lanes_eq(s0, c_vec)
		if simd.reduce_or(c0) > 0 {
			sel := simd.select(c0, _LANE_IDX, _LANE_FF)
			off := simd.reduce_min(sel)
			return i + int(off)
		}
	}
	for ; i < len(data); i += 1 {
		if data[i] == c {
			return i
		}
	}
	return -1
}

find_last :: proc(data: []u8, c: u8) -> int {
	c_vec: simd.u8x16 = c
	i := len(data)
	for ; i >= 16; i -= 16 {
		s0 := (^simd.u8x16)(raw_data(data[i - 16:]))^
		c0 := simd.lanes_eq(s0, c_vec)
		if simd.reduce_or(c0) > 0 {
			sel := simd.select(c0, _LANE_IDX, _LANE_00)
			off := simd.reduce_max(sel)
			return i - 16 + int(off)
		}
	}
	for ; i > 0; i -= 1 {
		if data[i - 1] == c {
			return i - 1
		}
	}
	return -1
}

// Parallel-move cycle of vector values (the allocator scratch must hold 16 bytes).
swap_vec :: proc(a, b: simd.u32x4, c: bool) -> (simd.u32x4, simd.u32x4) {
	a, b := a, b
	if c {
		a, b = b, a
	}
	return a, b
}

lanes :: proc(v: simd.u32x4) -> [4]u32 {
	p := &v
	w0 := (^u64)(p)^
	w1 := (^u64)(rawptr(uintptr(p) + 8))^
	return {u32(w0), u32(w0 >> 32), u32(w1), u32(w1 >> 32)}
}

vec :: proc(v: [4]u32) -> simd.u32x4 {
	return transmute(simd.u32x4)v
}

eq4 :: proc(a, b: [4]u32) -> bool {
	for i in 0 ..< 4 {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

// Scalar references with the direct emitter lane semantics: a lane is
// widened to 64 bits, shifted by count modulo 64, then truncated.
ref_add :: proc(x, y: [4]u32) -> [4]u32 {
	out: [4]u32
	for i in 0 ..< 4 {
		out[i] = x[i] + y[i]
	}
	return out
}

ref_xor :: proc(x, y: [4]u32) -> [4]u32 {
	out: [4]u32
	for i in 0 ..< 4 {
		out[i] = x[i] ~ y[i]
	}
	return out
}

ref_rotl :: proc(x: [4]u32, n: uint) -> [4]u32 {
	out: [4]u32
	for v, i in x {
		out[i] = (v << n) | (v >> (32 - n))
	}
	return out
}

ref_shl :: proc(x, c: [4]u32) -> [4]u32 {
	out: [4]u32
	for i in 0 ..< 4 {
		out[i] = u32(u64(x[i]) << (u64(c[i]) & 63))
	}
	return out
}

ref_shr :: proc(x, c: [4]u32) -> [4]u32 {
	out: [4]u32
	for i in 0 ..< 4 {
		out[i] = u32(u64(x[i]) >> (u64(c[i]) & 63))
	}
	return out
}

ref_sar :: proc(x, c: [4]u32) -> [4]u32 {
	out: [4]u32
	for i in 0 ..< 4 {
		out[i] = u32(i64(i32(x[i])) >> (u64(c[i]) & 63))
	}
	return out
}

ref_dq :: proc(v0, v1, v2, v3: [4]u32) -> ([4]u32, [4]u32, [4]u32, [4]u32) {
	a, b, c, d := v0, v1, v2, v3
	a = ref_add(a, b); d = ref_xor(d, a); d = ref_rotl(d, 16)
	c = ref_add(c, d); b = ref_xor(b, c); b = ref_rotl(b, 12)
	a = ref_add(a, b); d = ref_xor(d, a); d = ref_rotl(d, 8)
	c = ref_add(c, d); b = ref_xor(b, c); b = ref_rotl(b, 7)
	b = {b[1], b[2], b[3], b[0]}
	c = {c[2], c[3], c[0], c[1]}
	d = {d[3], d[0], d[1], d[2]}
	return a, b, c, d
}

// f16 lane comparisons: the bool form widens each lane to f32 and the mask
// form writes an all-ones or zero lane per predicate.
f16_checks :: proc() -> int {
	a := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 8}
	b := a
	c := #simd[8]f16{1, 2, 3, 4, 5, 6, 7, 9}
	if a != b { return 1 }
	if !(a == b) { return 2 }
	if a == c { return 3 }
	eq := simd.lanes_eq(a, c)
	if simd.extract(eq, 7) != 0 || simd.extract(eq, 0) == 0 { return 4 }
	lt := simd.lanes_lt(a, c)
	if simd.extract(lt, 0) != 0 || simd.extract(lt, 7) == 0 { return 5 }
	sel := simd.select(lt, a, c)
	if simd.extract(sel, 7) != 8 || simd.extract(sel, 0) != 1 { return 6 }
	return 0
}

main :: proc() -> int {
	in0 := [4]u32{0x11111111, 0x22222222, 0x33333333, 0x44444444}
	in1 := [4]u32{0x55555555, 0x66666666, 0x77777777, 0x88888888}
	in2 := [4]u32{0x99999999, 0xAAAA_AAAA, 0xBBBB_BBBB, 0xCCCC_CCCC}
	in3 := [4]u32{0xDDDD_DDDD, 0xEEEE_EEEE, 0xFFFF_FFFF, 0x0101_0101}
	a, b, c, d := dq_round(vec(in0), vec(in1), vec(in2), vec(in3))
	ra, rb, rc, rd := ref_dq(in0, in1, in2, in3)
	if !eq4(lanes(a), ra) { return 1 }
	if !eq4(lanes(b), rb) { return 2 }
	if !eq4(lanes(c), rc) { return 3 }
	if !eq4(lanes(d), rd) { return 4 }
	want := ref_add(in0, [4]u32{1, 2, 3, 4})
	if !eq4(lanes(bump(vec(in0))), want) { return 5 }
	sa, sb := swap_vec(vec(in0), vec(in1), true)
	if !eq4(lanes(sa), in1) || !eq4(lanes(sb), in0) { return 10 }
	ua, ub := swap_vec(vec(in0), vec(in1), false)
	if !eq4(lanes(ua), in0) || !eq4(lanes(ub), in1) { return 11 }
	if rc := shift_checks(); rc != 0 { return rc }
	if rc := shuffle_checks(); rc != 0 { return rc }
	if rc := scan_checks(); rc != 0 { return rc }
	if rc := f16_checks(); rc != 0 { return rc }
	return 0
}

// Non-uniform and oversized shift counts take the scalar path; uniform
// counts under 32 take the packed one.
shift_checks :: proc() -> int {
	x := [4]u32{0x11111111, 0x82222222, 0x33333333, 0x84444444}
	c1 := [4]u32{0, 1, 2, 3}
	if !eq4(lanes(simd.shl(vec(x), vec(c1))), ref_shl(x, c1)) { return 6 }
	c2 := [4]u32{32, 33, 4, 63}
	if !eq4(lanes(simd.shr(vec(x), vec(c2))), ref_shr(x, c2)) { return 7 }
	if !eq4(lanes(transmute(simd.u32x4)simd.shr(transmute(simd.i32x4)vec(x), transmute(simd.i32x4)vec(c2))), ref_sar(x, c2)) { return 8 }
	c3 := [4]u32{16, 16, 16, 16}
	if !eq4(lanes(simd.shl(vec(x), vec(c3))), ref_shl(x, c3)) { return 9 }
	return 0
}

shuffle_checks :: proc() -> int {
	q1 := [2]u64{0x1111111111111111, 0x2222222222222222}
	q2 := [2]u64{0x3333333333333333, 0x4444444444444444}
	uq := lanes(transmute(simd.u32x4)unpack_lo(transmute(simd.u64x2)q1, transmute(simd.u64x2)q2))
	if !eq4(uq, [4]u32{0x11111111, 0x11111111, 0x33333333, 0x33333333}) { return 1 }
	b1 := [16]u8{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
	b2 := [16]u8{100, 101, 102, 103, 104, 105, 106, 107, 108, 109, 110, 111, 112, 113, 114, 115}
	ab := lanes(transmute(simd.u32x4)byte_alignr(transmute(simd.u8x16)b1, transmute(simd.u8x16)b2))
	if !eq4(ab, [4]u32{0x06050403, 0x0a090807, 0x0e0d0c0b, 0x6665640f}) { return 2 }
	u := [4]u32{0x11111111, 0x82222222, 0x33333333, 0x84444444}
	if !eq4(lanes(shl_scalar(vec(u), 16)), ref_shl(u, [4]u32{16, 16, 16, 16})) { return 3 }
	fa := [4]f32{1.5, -2.25, 3.0, 4.5}
	fb := [4]f32{0.5, 2.0, -1.5, 2.0}
	fs := transmute([4]f32)fscale(transmute(simd.f32x4)fa, transmute(simd.f32x4)fb)
	for i in 0 ..< 4 {
		if fs[i] != fa[i] * fb[i] + fb[i] { return 4 }
	}
	return 0
}

scan_checks :: proc() -> int {
	data: [64]u8
	for i in 0 ..< 64 {
		data[i] = u8(i * 3 + 1)
	}
	data[7] = 200
	data[41] = 200
	data[0] = 0
	for c in ([5]u8{200, 0, 1, 63, 255}) {
		want := -1
		for b, i in data {
			if b == c {
				want = i
				break
			}
		}
		if find_first(data[:], c) != want {
			return 1
		}
		want_last := -1
		for i := len(data) - 1; i >= 0; i -= 1 {
			if data[i] == c {
				want_last = i
				break
			}
		}
		if find_last(data[:], c) != want_last {
			return 2
		}
	}
	return 0
}'

build_and_run simd_negative_literal_broadcast 42 'package main
Lanes :: #simd[8]i32
main :: proc() -> int {
	v := #simd[8]i32{1, 2, 3, 4, 5, 6, 7, 8}
	a := -22554 * v
	aa := transmute([8]i32, a)
	if aa[0] != -22554 || aa[7] != -180432 { return 1 }
	b := v + -128
	ba := transmute([8]i32, b)
	if ba[0] != -127 || ba[7] != -120 { return 2 }
	c := -128 + v
	ca := transmute([8]i32, c)
	if ca[0] != -127 || ca[7] != -120 { return 3 }
	x: #simd[4]i32 = -3
	xa := transmute([4]i32, x)
	if xa[0] != -3 || xa[3] != -3 { return 4 }
	y: Lanes = -7
	ya := transmute([8]i32, y)
	if ya[0] != -7 || ya[7] != -7 { return 5 }
	u := #simd[8]i32{100, 200, 300, 400, 500, 600, 700, 800}
	d := u - -1
	da := transmute([8]i32, d)
	if da[0] != 101 || da[7] != 801 { return 6 }
	return 42
}'

build_and_run make_new_alloc 42 'package main
P2 :: struct { x: int, y: int }
main :: proc() -> int {
	s := make([]int, 3)
	if len(s) != 3 || cap(s) != 3 { return 1 }
	if s[0] != 0 || s[2] != 0 { return 2 }
	s[1] = 42
	if s[1] != 42 { return 3 }
	s2 := make([]int, 2, 8)
	if len(s2) != 2 || cap(s2) != 2 { return 4 }
	s2[0] = 40
	if s2[0] + s[1] != 82 { return 5 }
	p := new(int)
	if p^ != 0 { return 6 }
	p^ = 42
	if p^ != 42 { return 7 }
	strs := make([]string, 2)
	strs[0] = "hi"
	if strs[0] != "hi" { return 8 }
	d := make([dynamic]int)
	if len(d) != 0 || cap(d) != 0 { return 9 }
	append(&d, 10, 20)
	if d[0] + d[1] != 30 { return 10 }
	d2 := make([dynamic]int, 2, 5)
	if len(d2) != 2 || cap(d2) != 5 { return 11 }
	if d2[1] != 0 { return 12 }
	delete(s)
	free(p)
	q := new(P2)
	q.x = 40
	q.y = 2
	if q.x + q.y != 42 { return 13 }
	return 42
}'

build_and_run maps_basic 42 'package main
main :: proc() -> int {
	m := make(map[string]int)
	m["a"] = 1
	m["b"] = 2
	m["a"] = 10
	if len(m) != 2 { return 1 }
	if m["a"] != 10 { return 2 }
	if m["zz"] != 0 { return 3 }
	v, ok := m["b"]
	if !ok || v != 2 { return 4 }
	v2, ok2 := m["zz"]
	if ok2 || v2 != 0 { return 5 }
	delete_key(&m, "a")
	if len(m) != 1 { return 6 }
	if m["a"] != 0 { return 7 }
	m["b"] += 5
	if m["b"] != 7 { return 8 }
	mi := make(map[int]string)
	mi[40] = "x"
	mi[2] = "y"
	if mi[40] != "x" || mi[2] != "y" { return 9 }
	if len(mi) != 2 { return 10 }
	zm: map[int]int
	if len(zm) != 0 { return 11 }
	zm[1] = 42
	if zm[1] != 42 { return 12 }
	clear(&zm)
	if len(zm) != 0 || zm[1] != 0 { return 13 }
	grow := make(map[int]int)
	for i in 0..<20 { grow[i] = i * 2 }
	if len(grow) != 20 { return 14 }
	for i in 0..<20 { if grow[i] != i * 2 { return 15 } }
	delete_key(&grow, 5)
	grow[5] = 500
	if grow[5] != 500 || len(grow) != 20 { return 16 }
	return 42
}'

# make(map, capacity, allocator) reserves the bucket block through the
# runtime's reserve wrapper: an out-of-memory allocation must be returned as
# the make error instead of being dropped (the map then grew on first insert
# and the OOM silently disappeared).
build_and_run map_make_cap_alloc_error 42 'package main
import "base:runtime"
Fail :: struct { fail: bool }
fail_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	f := (^Fail)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.fail { return nil, .Out_Of_Memory }
	}
	return context.allocator.procedure(context.allocator.data, mode, size, alignment, old_memory, old_size, loc)
}
main :: proc() -> int {
	f := Fail{fail = true}
	a := runtime.Allocator{procedure = fail_proc, data = &f}
	m, err := make(map[string]int, 4, a)
	if err != .Out_Of_Memory { return 1 }
	if m != nil { return 2 }
	f.fail = false
	m2, err2 := make(map[string]int, 4, a)
	if err2 != nil { return 3 }
	m2["a"] = 1
	if m2["a"] != 1 { return 4 }
	return 42
}'
build_and_run map_index_multi_return 42 'package main
M :: map[string]int
gm: M
get_global :: proc(key: string) -> (int, bool) {
	return gm[key]
}
get_local :: proc(m: ^M, key: string) -> (int, bool) {
	return m[key]
}
main :: proc() -> int {
	v, ok := get_global("a")
	if ok || v != 0 { return 1 }
	gm["a"] = 7
	v, ok = get_global("a")
	if !ok || v != 7 { return 2 }
	m := make(map[string]int)
	m["b"] = 9
	v, ok = get_local(&m, "b")
	if !ok || v != 9 { return 3 }
	v, ok = get_local(&m, "zz")
	if ok || v != 0 { return 4 }
	return 42
}'

# &m[k] for a missing key is nil (address-of does not insert), and the
# runtime append/clear procedures nil-check their dynamic-array pointer:
# append through a missing key (or a nil ^[dynamic]T) appends nothing and
# reports 0, instead of storing through the nil address. Once the key
# exists, append/clear through & work normally. #soa values behave the same.
build_and_run map_index_addr_append_nil 42 'package main
V :: struct { x: int }
main :: proc() -> int {
	m := make(map[int][dynamic]int)
	if &m[42] != nil { return 1 }
	if len(m) != 0 { return 2 }
	n, err := append(&m[42], 1)
	if n != 0 || err != nil { return 3 }
	if len(m) != 0 || 42 in m { return 4 }
	if append(&m[42], 1, 2) != 0 { return 5 }
	if append(&m[42], ..[]int{3}) != 0 { return 6 }
	if len(m) != 0 { return 7 }
	p: ^[dynamic]int
	if append(p, 1) != 0 { return 8 }
	clear(p)
	m[42] = {}
	if append(&m[42], 7) != 1 { return 9 }
	append(&m[42], 8, 9)
	if len(m[42]) != 3 || m[42][0] != 7 || m[42][2] != 9 { return 10 }
	clear(&m[41])
	if len(m) != 1 { return 11 }
	clear(&m[42])
	if len(m[42]) != 0 || len(m) != 1 { return 12 }
	sm := make(map[int]#soa[dynamic]V)
	if append(&sm[1], V{10}) != 0 { return 13 }
	if len(sm) != 0 { return 14 }
	clear(&sm[1])
	if len(sm) != 0 { return 15 }
	sm[1] = {}
	append(&sm[1], V{11})
	if len(sm[1]) != 1 || sm[1][0].x != 11 { return 16 }
	return 42
}'

build_and_run_ssa map_index_addr_append_nil_ssa 42 'package main
V :: struct { x: int }
main :: proc() -> int {
	m := make(map[int][dynamic]int)
	if &m[42] != nil { return 1 }
	if len(m) != 0 { return 2 }
	n, err := append(&m[42], 1)
	if n != 0 || err != nil { return 3 }
	if len(m) != 0 || 42 in m { return 4 }
	if append(&m[42], 1, 2) != 0 { return 5 }
	if append(&m[42], ..[]int{3}) != 0 { return 6 }
	if len(m) != 0 { return 7 }
	p: ^[dynamic]int
	if append(p, 1) != 0 { return 8 }
	clear(p)
	m[42] = {}
	if append(&m[42], 7) != 1 { return 9 }
	append(&m[42], 8, 9)
	if len(m[42]) != 3 || m[42][0] != 7 || m[42][2] != 9 { return 10 }
	clear(&m[41])
	if len(m) != 1 { return 11 }
	clear(&m[42])
	if len(m[42]) != 0 || len(m) != 1 { return 12 }
	sm := make(map[int]#soa[dynamic]V)
	if append(&sm[1], V{10}) != 0 { return 13 }
	if len(sm) != 0 { return 14 }
	clear(&sm[1])
	if len(sm) != 0 { return 15 }
	sm[1] = {}
	append(&sm[1], V{11})
	if len(sm[1]) != 1 || sm[1][0].x != 11 { return 16 }
	return 42
}'

build_and_run map_iteration 42 'package main
main :: proc() -> int {
	m := make(map[string]int)
	m["a"] = 1
	m["bb"] = 2
	m["ccc"] = 3
	delete_key(&m, "bb")
	sum := 0
	keys := 0
	for k, v in m {
		sum += v
		keys += len(k)
	}
	if sum != 4 { return 1 }
	if keys != 4 { return 2 }
	n := 0
	for k in m {
		if len(k) == 0 { return 3 }
		n += 1
	}
	if n != 2 { return 4 }
	for k, v in m {
		if v == 3 { break }
		n += 100
	}
	if n != 2 && n != 102 { return 5 }
	mi := make(map[int]int)
	for i in 0..<5 { mi[i] = i * 10 }
	total := 0
	for _, v in mi { total += v }
	if total != 100 { return 6 }
	empty := make(map[string]int)
	for _, _ in empty { return 7 }
	return 42
}'

build_and_run simd_swizzle_mem_ops 42 'package main
main :: proc() -> int {
	v := #simd[4]i32{10, 20, 30, 40}
	w := swizzle(v, 3, 2, 1, 0)
	wa := transmute([4]i32, w)
	if wa[0] != 40 || wa[1] != 30 || wa[2] != 20 || wa[3] != 10 { return 1 }
	u := #simd[4]i32{1, 2, 3, 4}
	s := shuffle(v, u, 0, 5, 2, 7)
	sa := transmute([4]i32, s)
	if sa[0] != 10 || sa[1] != 2 || sa[2] != 30 || sa[3] != 4 { return 2 }
	dst := make([]u8, 8)
	src := make([]u8, 8)
	for i in 0..<8 { src[i] = u8(65 + i) }
	mem_copy(rawptr(&dst[0]), rawptr(&src[0]), 8)
	if dst[0] != 65 || dst[7] != 72 { return 3 }
	mem_zero(rawptr(&dst[0]), 8)
	if dst[0] != 0 || dst[7] != 0 { return 4 }
	if mem_compare(rawptr(&src[0]), rawptr(&dst[0]), 8) == 0 { return 5 }
	mem_copy(rawptr(&dst[0]), rawptr(&src[0]), 8)
	if mem_compare(rawptr(&src[0]), rawptr(&dst[0]), 8) != 0 { return 6 }
	arr := [5]u8{1, 2, 3, 4, 5}
	mem_move(rawptr(&arr[1]), rawptr(&arr[0]), 4)
	if arr[0] != 1 || arr[1] != 1 || arr[2] != 2 || arr[3] != 3 || arr[4] != 4 { return 7 }
	strs := make([]string, 2)
	strs[0] = "x"
	strs[1] = "yy"
	raw := make([]u8, 32)
	mem_copy(rawptr(&raw[0]), rawptr(&strs[0]), 32)
	strs2 := make([]string, 2)
	mem_copy(rawptr(&strs2[0]), rawptr(&raw[0]), 32)
	if strs2[0] != "x" || strs2[1] != "yy" { return 8 }
	return 42
}'

if command -v cc >/dev/null 2>&1; then
	SIMD_FOREIGN_DIR="$TMP/simd_foreign"
	mkdir -p "$SIMD_FOREIGN_DIR"
	cat > "$SIMD_FOREIGN_DIR/simdtest.c" <<'EOF'
typedef float v4 __attribute__((vector_size(16)));
float sum4(v4 v) { return v[0]+v[1]+v[2]+v[3]; }
v4 add4(v4 a, v4 b) { return a+b; }
v4 scale4(v4 a, float s) { return a*s; }
float get2(v4 a) { return a[2]; }
double sum_mixed(int x, v4 v, double d) { return (double)x + v[0]+v[1]+v[2]+v[3] + d; }
EOF
	cc -shared -fPIC -O2 -o "$SIMD_FOREIGN_DIR/libsimdtest.so" "$SIMD_FOREIGN_DIR/simdtest.c"
	cat > "$SIMD_FOREIGN_DIR/main.odin" <<'EOF'
package main
foreign import simdtest "libsimdtest.so"
foreign simdtest {
	sum4 :: proc(v: #simd[4]f32) -> f32 ---
	add4 :: proc(a, b: #simd[4]f32) -> #simd[4]f32 ---
	scale4 :: proc(a: #simd[4]f32, s: f32) -> #simd[4]f32 ---
	get2 :: proc(a: #simd[4]f32) -> f32 ---
	sum_mixed :: proc(x: i32, v: #simd[4]f32, d: f64) -> f64 ---
}
main :: proc() -> int {
	v := #simd[4]f32{1, 2, 3, 4}
	if sum4(v) != 10 { return 1 }
	r := add4(v, v)
	ra := transmute([4]f32, r)
	if ra[0] != 2 || ra[3] != 8 { return 2 }
	sc := scale4(v, 3)
	sa := transmute([4]f32, sc)
	if sa[1] != 6 || sa[2] != 9 { return 3 }
	if get2(v) != 3 { return 4 }
	if sum_mixed(1, v, 0.5) != 11.5 { return 5 }
	return 42
}
EOF
	if odinc_bin build "$SIMD_FOREIGN_DIR/main.odin" -o "$SIMD_FOREIGN_DIR/prog" 2>"$SIMD_FOREIGN_DIR/build.err"; then
		if LD_LIBRARY_PATH="$SIMD_FOREIGN_DIR" "$SIMD_FOREIGN_DIR/prog"; then got=0; else got=$?; fi
		if [[ "$got" -ne 42 ]]; then
			fail_echo "FAIL simd_foreign_abi: expected exit 42, got $got" >&2
			fail=$((fail + 1))
		else
			echo "ok   simd_foreign_abi (exit 42)"
			pass=$((pass + 1))
		fi
	else
		fail_echo "FAIL simd_foreign_abi: compile failed" >&2
		cat "$SIMD_FOREIGN_DIR/build.err" >&2
		fail=$((fail + 1))
	fi
fi

if command -v cc >/dev/null 2>&1 && command -v ar >/dev/null 2>&1; then
	ARCHIVE_DIR="$TMP/archive_foreign"
	mkdir -p "$ARCHIVE_DIR"
	cat > "$ARCHIVE_DIR/tiny.c" <<'EOF'
extern int tiny_mul(int, int);
int tiny_global = 11;
int tiny_add(int a, int b) { return a + b + tiny_mul(2, 3) + 7; }
EOF
	cat > "$ARCHIVE_DIR/mul.c" <<'EOF'
int tiny_mul(int a, int b) { return a * b; }
EOF
	cc -c -O1 -o "$ARCHIVE_DIR/tiny.o" "$ARCHIVE_DIR/tiny.c"
	cc -c -O1 -o "$ARCHIVE_DIR/mul.o" "$ARCHIVE_DIR/mul.c"
	ar rcs "$ARCHIVE_DIR/libtiny.a" "$ARCHIVE_DIR/tiny.o" "$ARCHIVE_DIR/mul.o"
	cat > "$ARCHIVE_DIR/main.odin" <<'EOF'
package main
foreign import tiny "libtiny.a"
foreign tiny {
	tiny_add :: proc(a, b: i32) -> i32 ---
	tiny_global: i32
}
main :: proc() -> int {
	return int(tiny_add(1, 2)) + int(tiny_global)
}
EOF
	if odinc_bin build "$ARCHIVE_DIR/main.odin" -o "$ARCHIVE_DIR/prog" 2>"$ARCHIVE_DIR/build.err"; then
		if "$ARCHIVE_DIR/prog"; then got=0; else got=$?; fi
		if [[ "$got" -ne 27 ]]; then
			fail_echo "FAIL archive_foreign: expected exit 27, got $got" >&2
			fail=$((fail + 1))
		else
			echo "ok   archive_foreign (archive member pull, exit 27)"
			pass=$((pass + 1))
		fi
	else
		fail_echo "FAIL archive_foreign: compile failed" >&2
		cat "$ARCHIVE_DIR/build.err" >&2
		fail=$((fail + 1))
	fi

	# A symbol left undefined by a pulled archive member is a link error.
	cat > "$ARCHIVE_DIR/bad.c" <<'EOF'
extern int archive_nowhere(void);
int archive_bad(void) { return archive_nowhere(); }
EOF
	cc -c -O1 -o "$ARCHIVE_DIR/bad.o" "$ARCHIVE_DIR/bad.c"
	ar rcs "$ARCHIVE_DIR/libbad.a" "$ARCHIVE_DIR/bad.o"
	cat > "$ARCHIVE_DIR/bad.odin" <<'EOF'
package main
foreign import bad "libbad.a"
foreign bad { archive_bad :: proc() -> i32 --- }
main :: proc() -> int { return int(archive_bad()) }
EOF
	if odinc_bin build "$ARCHIVE_DIR/bad.odin" -o "$ARCHIVE_DIR/badprog" >"$ARCHIVE_DIR/bad.out" 2>"$ARCHIVE_DIR/bad.err"; then
		fail_echo "FAIL archive_unresolved: expected link failure" >&2
		fail=$((fail + 1))
	elif ! grep -q "undefined reference to 'archive_nowhere'" "$ARCHIVE_DIR/bad.err"; then
		fail_echo "FAIL archive_unresolved: missing link diagnostic" >&2
		cat "$ARCHIVE_DIR/bad.err" >&2
		fail=$((fail + 1))
	else
		echo "ok   archive_unresolved (undefined reference reported)"
		pass=$((pass + 1))
	fi

	# Duplicate strong definitions across two pulled members.
	cat > "$ARCHIVE_DIR/dup1.c" <<'EOF'
int archive_dup = 1;
int archive_one(void) { return 1; }
EOF
	cat > "$ARCHIVE_DIR/dup2.c" <<'EOF'
int archive_dup = 2;
int archive_two(void) { return 2; }
EOF
	cc -c -O1 -o "$ARCHIVE_DIR/dup1.o" "$ARCHIVE_DIR/dup1.c"
	cc -c -O1 -o "$ARCHIVE_DIR/dup2.o" "$ARCHIVE_DIR/dup2.c"
	ar rcs "$ARCHIVE_DIR/libdup.a" "$ARCHIVE_DIR/dup1.o" "$ARCHIVE_DIR/dup2.o"
	cat > "$ARCHIVE_DIR/dup.odin" <<'EOF'
package main
foreign import dup "libdup.a"
foreign dup {
	archive_one :: proc() -> i32 ---
	archive_two :: proc() -> i32 ---
}
main :: proc() -> int { return int(archive_one() + archive_two()) }
EOF
	if odinc_bin build "$ARCHIVE_DIR/dup.odin" -o "$ARCHIVE_DIR/dupprog" >"$ARCHIVE_DIR/dup.out" 2>"$ARCHIVE_DIR/dup.err"; then
		fail_echo "FAIL archive_duplicate: expected link failure" >&2
		fail=$((fail + 1))
	elif ! grep -q "duplicate symbol 'archive_dup'" "$ARCHIVE_DIR/dup.err"; then
		fail_echo "FAIL archive_duplicate: missing duplicate diagnostic" >&2
		cat "$ARCHIVE_DIR/dup.err" >&2
		fail=$((fail + 1))
	else
		echo "ok   archive_duplicate (duplicate strong symbol reported)"
		pass=$((pass + 1))
	fi
fi

build_and_run attributes_skipped 42 'package main
@(private="file")
hidden :: proc() -> int { return 40 }
P :: struct { @(align=8) x: int }
main :: proc() -> int {
	@(test)
	y := hidden()
	if y + 2 != 42 { return 1 }
	return 42
}'

expect_reject test_proc_in_proc "@(test) procedures must be declared at the file scope" 'package main
f :: proc() {
	@(test)
	inner :: proc() {}
	inner()
}
main :: proc() { f() }'

TEST_MODE_DIR="$TMP/test_mode"
mkdir -p "$TEST_MODE_DIR"
cat > "$TEST_MODE_DIR/tests.odin" <<'EOF'
package main
import "core:testing"
counter := 0
@(test)
test_one :: proc() { counter = 1 }
@(test)
test_two :: proc() { if counter != 1 { panic("expected counter==1") } }
// `when ODIN_TEST` must take the true branch in test mode: the sync/chan
// suite's try_select pause hook lives behind it and hangs without it.
@(test)
test_when_odin_test :: proc() {
	when ODIN_TEST {
	} else {
		panic("expected ODIN_TEST to be true in test mode")
	}
}
// File-scope `when ODIN_TEST` declarations are registered in test mode.
when ODIN_TEST {
	when_global: int = 7
}
@(test)
test_when_odin_test_global :: proc() {
	if when_global != 7 { panic("expected when_global == 7 in test mode") }
}
// The official test signature goes through core:testing's runner.
@(test)
test_with_testing_t :: proc(t: ^testing.T) {
	testing.expect(t, 1 + 1 == 2)
}
EOF
if odinc_bin test "$TEST_MODE_DIR/tests.odin" -o "$TEST_MODE_DIR/bin" >/dev/null 2>&1; then
	echo "ok   odinc_test_mode (exit 0)"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_mode: expected exit 0" >&2
	fail=$((fail + 1))
fi
cat > "$TEST_MODE_DIR/failing.odin" <<'EOF'
package main
@(test)
test_fail :: proc() { panic("boom") }
EOF
if odinc_bin test "$TEST_MODE_DIR/failing.odin" -o "$TEST_MODE_DIR/bin2" >/dev/null 2>&1; then
	fail_echo "FAIL odinc_test_mode_failures: expected nonzero exit" >&2
	fail=$((fail + 1))
else
	echo "ok   odinc_test_mode_failures (nonzero exit)"
	pass=$((pass + 1))
fi
cat > "$TEST_MODE_DIR/failing_t.odin" <<'EOF'
package main
import "core:testing"
@(test)
test_fail_t :: proc(t: ^testing.T) { testing.expect(t, false) }
EOF
if odinc_bin test "$TEST_MODE_DIR/failing_t.odin" -o "$TEST_MODE_DIR/bin3" >/dev/null 2>&1; then
	fail_echo "FAIL odinc_test_mode_runner_failures: expected nonzero exit" >&2
	fail=$((fail + 1))
else
	echo "ok   odinc_test_mode_runner_failures (nonzero exit)"
	pass=$((pass + 1))
fi
# A test binary killed by a signal must fail the run. system() returns a wait
# status with the signal in the low 7 bits, so reading only the exit-code byte
# reports 0 and a crashing suite would look successful.
cat > "$TEST_MODE_DIR/crashing.odin" <<'EOF'
package main
@(test)
test_crash :: proc() {
	ptr: ^int
	ptr^ = 1
}
EOF
crash_rc=0
odinc_bin test "$TEST_MODE_DIR/crashing.odin" -o "$TEST_MODE_DIR/bin_crash" >/dev/null 2>&1 || crash_rc=$?
if [[ "$crash_rc" -eq 0 ]]; then
	fail_echo "FAIL odinc_test_mode_signal_death: expected nonzero exit for a crashing test binary" >&2
	fail=$((fail + 1))
else
	echo "ok   odinc_test_mode_signal_death (exit $crash_rc)"
	pass=$((pass + 1))
fi
# A test file's package need not be `main`: the official `odin test x.odin -file`
# accepts any package name and synthesizes the runner in the same package.
cat > "$TEST_MODE_DIR/pkgname.odin" <<'EOF'
package not_main
import "core:testing"
@(test)
test_pkg_name :: proc(t: ^testing.T) {
	testing.expect(t, true)
}
EOF
if odinc_bin test "$TEST_MODE_DIR/pkgname.odin" -o "$TEST_MODE_DIR/pkgname_bin" >/dev/null 2>&1; then
	echo "ok   odinc_test_mode_non_main_package (exit 0)"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_mode_non_main_package: expected exit 0" >&2
	fail=$((fail + 1))
fi

# The official tests/issues/test_issue_1730 runs successfully: iterating a
# multi-lane array swizzle and assigning one are both accepted.
cat > "$TEST_MODE_DIR/issue_1730.odin" <<'EOF'
package test_issue_1730

import "core:testing"

// Tests issue #1730 https://github.com/odin-lang/Odin/issues/1730
@(test)
test_issue_1730 :: proc(t: ^testing.T) {
	ll := [4]int{1, 2, 3, 4}
	for l, i in ll.yz {
		testing.expect(t, i <= 1)
		if i == 0 {
			testing.expect_value(t, l, 2)
		} else if i == 1 {
			testing.expect_value(t, l, 3)
		}
	}

	out: [4]int
	out.yz = ll.yz
	testing.expect_value(t, out, [4]int{0, 2, 3, 0})
}
EOF
if odinc_bin test "$TEST_MODE_DIR/issue_1730.odin" -o "$TEST_MODE_DIR/issue_1730_bin" >/dev/null 2>&1; then
	echo "ok   odinc_test_mode_issue_1730 (exit 0)"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_mode_issue_1730: expected exit 0" >&2
	fail=$((fail + 1))
fi

# Directory entry: the loader accepts a package directory for check, build and
# test, compiling every .odin file of it (including *_test.odin) as one package.
DIR_MODE="$TMP/dir_mode"
mkdir -p "$DIR_MODE/pkg"
cat > "$DIR_MODE/pkg/common.odin" <<'EOF'
package pkg

counter := 0
bump :: proc() { counter += 1 }
EOF
cat > "$DIR_MODE/pkg/tests_test.odin" <<'EOF'
package pkg

import "core:testing"

@(test)
test_bump :: proc(t: ^testing.T) {
	bump()
	testing.expect(t, counter == 1)
	// Test mode defines ODIN_TEST for every file of the package.
	when ODIN_TEST {
	} else {
		testing.expect(t, false)
	}
}
EOF
if odinc_bin test "$DIR_MODE/pkg" -o "$DIR_MODE/pkg_bin" >/dev/null 2>&1; then
	echo "ok   odinc_test_directory"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_directory: expected exit 0" >&2
	fail=$((fail + 1))
fi
cat > "$DIR_MODE/pkg/failing_test.odin" <<'EOF'
package pkg

@(test)
test_fail :: proc() { panic("boom") }
EOF
if odinc_bin test "$DIR_MODE/pkg" -o "$DIR_MODE/pkg_fail_bin" >/dev/null 2>&1; then
	fail_echo "FAIL odinc_test_directory_failures: expected nonzero exit" >&2
	fail=$((fail + 1))
else
	echo "ok   odinc_test_directory_failures (nonzero exit)"
	pass=$((pass + 1))
fi
rm -f "$DIR_MODE/pkg/failing_test.odin"
# -build-mode:test builds (and keeps) the testing executable without running it.
if odinc_bin build "$DIR_MODE/pkg" -build-mode:test -out:"$DIR_MODE/pkg_test_exe" >/dev/null 2>&1 \
	&& [[ -x "$DIR_MODE/pkg_test_exe" ]] \
	&& run_bin "$DIR_MODE/pkg_test_exe" >/dev/null 2>&1; then
	echo "ok   odinc_build_mode_test"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_build_mode_test: expected a kept executable that passes" >&2
	fail=$((fail + 1))
fi
# A test package may declare its own main (the official driver keeps it as an
# ordinary procedure; the testing runner is the entry point).
mkdir -p "$DIR_MODE/main_pkg"
cat > "$DIR_MODE/main_pkg/main.odin" <<'EOF'
package main

main :: proc() { }
EOF
cat > "$DIR_MODE/main_pkg/tests.odin" <<'EOF'
package main

import "core:testing"

@(test)
test_ok :: proc(t: ^testing.T) { testing.expect(t, true) }
EOF
if odinc_bin test "$DIR_MODE/main_pkg" -o "$DIR_MODE/main_pkg_bin" >/dev/null 2>&1; then
	echo "ok   odinc_test_directory_user_main"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_directory_user_main: expected exit 0" >&2
	fail=$((fail + 1))
fi
# A plain executable package directory builds and runs too.
mkdir -p "$DIR_MODE/app"
cat > "$DIR_MODE/app/a.odin" <<'EOF'
package app

import "core:fmt"

main :: proc() { fmt.println(greeting()) }
EOF
cat > "$DIR_MODE/app/b.odin" <<'EOF'
package app

greeting :: proc() -> string { return "hello from dir" }
EOF
if odinc_bin check "$DIR_MODE/app" >/dev/null 2>&1 \
	&& odinc_bin build "$DIR_MODE/app" -out:"$DIR_MODE/app_bin" >/dev/null 2>&1 \
	&& [[ "$(run_bin "$DIR_MODE/app_bin")" == "hello from dir" ]]; then
	echo "ok   odinc_check_build_directory"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_check_build_directory: directory entry did not build and run" >&2
	fail=$((fail + 1))
fi

# Hoisted nested-declaration names are unique per file of a package merged
# into one AST: every entry-package file is lowered as a main file, so without
# a per-file lowering seed two files each declaring a local proc `f` share the
# name `__odinc_nested_1_f` and one of them becomes an ambiguous group.
DIR_NESTED="$DIR_MODE/nested_names"
mkdir -p "$DIR_NESTED"
cat > "$DIR_NESTED/a.odin" <<'EOF'
package nested_names

nested_a :: proc() -> int {
	f :: proc() -> int { return 1 }
	return f()
}
EOF
cat > "$DIR_NESTED/b.odin" <<'EOF'
package nested_names

nested_b :: proc() -> int {
	f :: proc() -> int { return 2 }
	return f()
}
EOF
cat > "$DIR_NESTED/main.odin" <<'EOF'
package nested_names

main :: proc() -> int {
	if nested_a() != 1 { return 1 }
	if nested_b() != 2 { return 2 }
	return 0
}
EOF
if odinc_bin build "$DIR_NESTED" -out:"$DIR_NESTED/direct_bin" >/dev/null 2>&1 \
	&& run_bin "$DIR_NESTED/direct_bin" \
	&& odinc_bin build "$DIR_NESTED" -backend:ssa -out:"$DIR_NESTED/ssa_bin" >/dev/null 2>&1 \
	&& run_bin "$DIR_NESTED/ssa_bin"; then
	echo "ok   nested_proc_name_cross_file"
	pass=$((pass + 1))
else
	fail_echo "FAIL nested_proc_name_cross_file: cross-file nested procedures collided" >&2
	fail=$((fail + 1))
fi

# -define:NAME=VALUE feeds #config: bool, integer and string values, in
# constant position and in `when` conditions (file scope and procedure scope).
# An undefined name keeps its default.
cat > "$TEST_MODE_DIR/defines.odin" <<'EOF'
package main
A :: #config(A, false)
B :: #config(B, 0)
C :: #config(C, "default")
D :: #config(D, 7)
when #config(GATE, false) {
	gated: int = 5
}
main :: proc() {
	when #config(A, false) {
	} else {
		panic("when #config did not see -define:A=true")
	}
	if !A { panic("bool define") }
	if B != 42 { panic("int define") }
	if C != "hello" { panic("string define") }
	if D != 7 { panic("undefined define must keep the default") }
	if gated != 5 { panic("file-scope when #config") }
}
EOF
if odinc_bin build "$TEST_MODE_DIR/defines.odin" -define:A=true -define:B=42 -define:C=hello -define:GATE=true -o "$TEST_MODE_DIR/defines_bin" >/dev/null 2>&1 \
	&& timeout 10 "$TEST_MODE_DIR/defines_bin" >/dev/null 2>&1; then
	echo "ok   odinc_define_config"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_define_config: -define did not reach #config" >&2
	fail=$((fail + 1))
fi

# Splicing a multi-return callee must zero-initialize the caller locals it
# creates: a named result left unset on an early-return path has to read as
# zero, not as the previous iteration's value. The same call site reuses the
# same slots, so iteration 1 leaves 5/true behind for iteration 2.
cat > "$TEST_MODE_DIR/splice_named.odin" <<'EOF'
package main
helper :: proc(x: int) -> (a: int, b: bool) {
	if x != 0 {
		a = x
		b = true
		return
	}
	return
}
main :: proc() {
	for i in 0 ..< 3 {
		v, ok := helper(5 if i == 0 else 0)
		if i == 0 {
			if v != 5 || !ok { panic("helper(5) should set both results") }
		} else if v != 0 || ok {
			panic("named results must be zero after an early return")
		}
	}
}
EOF
if odinc_bin build "$TEST_MODE_DIR/splice_named.odin" -o "$TEST_MODE_DIR/splice_named_bin" >/dev/null 2>&1 \
	&& timeout 10 "$TEST_MODE_DIR/splice_named_bin" >/dev/null 2>&1; then
	echo "ok   odinc_splice_named_result_zero_init"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_splice_named_result_zero_init: spliced named results not zero on early return" >&2
	fail=$((fail + 1))
fi
# Multi-threaded test runner: 8 @(test) procs with the official ^testing.T
# signature drive core:thread's pool. When pool_pop_done was auto-spliced
# without zeroing its named results, the runner popped garbage tasks on the
# empty-queue path and hung or crashed; the race needs several runs to be
# trusted, so the produced binary is executed repeatedly.
cat > "$TEST_MODE_DIR/threaded.odin" <<'EOF'
package main
import "core:testing"
@(test)
t1 :: proc(t: ^testing.T) { _ = t }
@(test)
t2 :: proc(t: ^testing.T) { _ = t }
@(test)
t3 :: proc(t: ^testing.T) { _ = t }
@(test)
t4 :: proc(t: ^testing.T) { _ = t }
@(test)
t5 :: proc(t: ^testing.T) { _ = t }
@(test)
t6 :: proc(t: ^testing.T) { _ = t }
@(test)
t7 :: proc(t: ^testing.T) { _ = t }
@(test)
t8 :: proc(t: ^testing.T) { _ = t }
EOF
if timeout 30 "$ODIN_BIN" test "$TEST_MODE_DIR/threaded.odin" -o "$TEST_MODE_DIR/bin_threaded" -keep-executable >/dev/null 2>&1; then
	threaded_ok=1
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		if ! timeout 5 "$TEST_MODE_DIR/bin_threaded" >/dev/null 2>&1; then
			threaded_ok=0
			break
		fi
	done
	if [ "$threaded_ok" = 1 ]; then
		echo "ok   odinc_test_mode_threaded_pool (10/10 clean runs)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL odinc_test_mode_threaded_pool: produced binary hung or crashed" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL odinc_test_mode_threaded_pool: build or first run timed out" >&2
	fail=$((fail + 1))
fi
# expect_assert through the multithreaded runner: the assertion's source
# location must reach context.assertion_failure_proc intact (a zeroed location
# made every location-matching expect_assert fail), a negative make length must
# trap like the reference runtime, and #soa growth must not spin the
# rollback-stack allocator (a late relayout pass used to re-lay bit_field
# structs out as ordinary structs whenever an #soa type existed, which could
# leave the allocator walking a self-referential header chain forever). The
# produced binary is re-run so a nondeterministic hang fails the case by
# timeout instead of wedging the suite.
cat > "$TEST_MODE_DIR/expect_assert.odin" <<'EOF'
package main

import "base:runtime"
import "core:c/libc"
import "core:testing"

V :: struct {x: int, y: u8}

@(test)
expect_assert_location :: proc(t: ^testing.T) {
	target := #location(); target.line += 2; target.column = 2
	testing.expect_assert_from(t, target)
	assert(false)
}

@(test)
expect_assert_message :: proc(t: ^testing.T) {
	testing.expect_assert(t, "failure")
	assert(false, "failure")
}

@(test)
expect_signal_ill :: proc(t: ^testing.T) {
	testing.expect_signal(t, libc.SIGILL)
	libc.raise(libc.SIGILL)
}

@(test)
bounds_trap_signal :: proc(t: ^testing.T) {
	testing.expect_signal(t, libc.SIGILL)
	_ = make([]u8, -1)
}

@(test)
soa_grow :: proc(t: ^testing.T) {
	soa: #soa[dynamic]V
	defer delete(soa)
	for len(soa) < 32 {
		runtime.inject_at_soa(&soa, len(soa), V{})
	}
	testing.expect_value(t, len(soa), 32)
}
EOF
if timeout 60 "$ODIN_BIN" test "$TEST_MODE_DIR/expect_assert.odin" -o "$TEST_MODE_DIR/bin_expect_assert" -keep-executable >/dev/null 2>&1; then
	ea_ok=1
	for _ in 1 2 3 4 5; do
		if ! timeout 10 "$TEST_MODE_DIR/bin_expect_assert" >/dev/null 2>&1; then
			ea_ok=0
			break
		fi
	done
	if [ "$ea_ok" = 1 ]; then
		echo "ok   odinc_test_mode_expect_assert (5/5 clean runs)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL odinc_test_mode_expect_assert: produced binary hung or failed" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL odinc_test_mode_expect_assert: build or first run timed out" >&2
	fail=$((fail + 1))
fi
# Simultaneous traps through the multithreaded runner: four tests trap at the
# same barrier instant, so several signal handlers contend for the runner's
# stop-test gate at once. A deferred call whose results are read from a reused
# return buffer (the @(deferred_out) bug) left the gate locked and the next
# handler blocked forever in futex - a hang with no CPU. Bounded runs: a hang
# fails the case by timeout instead of wedging the suite.
cat > "$TEST_MODE_DIR/simultaneous_traps.odin" <<'EOF'
package main

import "core:c/libc"
import "core:testing"

ready: int

wait_all :: proc() {
	for {
		if atomic_load(&ready) >= 4 {
			return
		}
	}
}

@(test)
trap_signal_0 :: proc(t: ^testing.T) {
	atomic_add(&ready, 1)
	wait_all()
	testing.expect_signal(t, libc.SIGILL)
	libc.raise(libc.SIGILL)
}

@(test)
trap_signal_1 :: proc(t: ^testing.T) {
	atomic_add(&ready, 1)
	wait_all()
	testing.expect_signal(t, libc.SIGILL)
	libc.raise(libc.SIGILL)
}

@(test)
trap_assert_2 :: proc(t: ^testing.T) {
	atomic_add(&ready, 1)
	wait_all()
	testing.expect_assert(t, "simultaneous")
	assert(false, "simultaneous")
}

@(test)
trap_assert_3 :: proc(t: ^testing.T) {
	atomic_add(&ready, 1)
	wait_all()
	testing.expect_assert(t, "simultaneous")
	assert(false, "simultaneous")
}
EOF
if timeout 60 "$ODIN_BIN" test "$TEST_MODE_DIR/simultaneous_traps.odin" -o "$TEST_MODE_DIR/bin_simultaneous_traps" -keep-executable >/dev/null 2>&1; then
	st_ok=1
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		if ! timeout 10 "$TEST_MODE_DIR/bin_simultaneous_traps" >/dev/null 2>&1; then
			st_ok=0
			break
		fi
	done
	if [ "$st_ok" = 1 ]; then
		echo "ok   odinc_test_mode_simultaneous_traps (10/10 clean runs)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL odinc_test_mode_simultaneous_traps: produced binary hung" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL odinc_test_mode_simultaneous_traps: build or first run timed out" >&2
	fail=$((fail + 1))
fi
# An unexpected trap in one test among many through the multithreaded runner:
# the trapped worker parks and is abandoned, the pool replaces it, and the run
# must still summarize and exit 1 promptly. This is the shape the OLS suite
# hits (one segfaulting test in 1113, with ODIN_TEST_FAIL_ON_BAD_MEMORY); a
# post-summary hang in the runner's stop/cancel teardown is a documented
# upstream race (docs/testing_runner_hangs.md), so bounded repeats turn a hang
# into a timeout failure instead of wedging the suite.
{
	{
		echo 'package main'
		echo
		echo 'import "core:testing"'
		for tp_i in $(seq 0 15); do
			echo "@(test)"
			echo "ok_$tp_i :: proc(t: ^testing.T) { testing.expect(t, true) }"
		done
		cat <<'EOF'
@(test)
trap :: proc(t: ^testing.T) {
	ptr: ^int
	ptr^ = 1
}
EOF
	} > "$TEST_MODE_DIR/trap_in_pool.odin"
	tp_rc=0
	timeout 60 "$ODIN_BIN" test "$TEST_MODE_DIR/trap_in_pool.odin" -o "$TEST_MODE_DIR/bin_trap_in_pool" -keep-executable \
		-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=16 -define:ODIN_TEST_FANCY=false >/dev/null 2>&1 || tp_rc=$?
	tp_ok=1
	if [ "$tp_rc" -ne 1 ]; then
		tp_ok=0
	fi
	if [ "$tp_ok" = 1 ]; then
		for _ in 1 2 3 4 5 6 7 8 9 10; do
			tp_run_rc=0
			timeout 15 "$TEST_MODE_DIR/bin_trap_in_pool" >/dev/null 2>&1 || tp_run_rc=$?
			if [ "$tp_run_rc" -ne 1 ]; then
				tp_rc=$tp_run_rc
				tp_ok=0
				break
			fi
		done
	fi
	if [ "$tp_ok" = 1 ]; then
		echo "ok   odinc_test_mode_trap_in_pool (10/10 runs exited 1)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL odinc_test_mode_trap_in_pool: expected a prompt nonzero exit, got rc $tp_rc" >&2
		fail=$((fail + 1))
	fi
}
# A constant chain where every link references the previous one twice used to
# be re-evaluated without memoization: 2^depth evaluations of the same
# subtree. An unrelated generic instantiation resolving this file's nested
# constants (positions are file-relative) could trigger it, so this shape must
# compile in well under a second instead of spinning for minutes.
{
	CHAIN_DIR="$TMP/const_chain"
	mkdir -p "$CHAIN_DIR"
	{
		echo 'package main'
		echo 'g :: proc($T: typeid) {'
		echo '	X0 :: 0.3'
		for chain_i in $(seq 1 32); do
			echo "	X$chain_i :: X$((chain_i - 1))*X$((chain_i - 1))"
		done
		echo '	_ = X32'
		echo '}'
		echo 'main :: proc() {'
		echo '	g(int)'
		echo '}'
	} > "$CHAIN_DIR/main.odin"
	if odinc_bin build "$CHAIN_DIR/main.odin" -o "$CHAIN_DIR/bin" >/dev/null 2>&1; then
		echo "ok   const_chain_generic_instantiation"
		pass=$((pass + 1))
	else
		fail_echo "FAIL const_chain_generic_instantiation: build failed or timed out (exponential re-evaluation?)" >&2
		fail=$((fail + 1))
	fi
}
# A bare relative -o name must still be launched: `sh -c "name"` would search
# PATH and fail with 127 instead of running the freshly built binary.
if ( cd "$TEST_MODE_DIR" && timeout 30 "$ODIN_BIN" test tests.odin -o rel_test_bin >/dev/null 2>&1 ); then
	echo "ok   odinc_test_mode_relative_output"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_mode_relative_output: bare relative -o binary not launched" >&2
	fail=$((fail + 1))
fi
# The same relative -o with the incremental daemon: the daemon writes the
# output, and it may have been spawned by an earlier client from another
# working directory, so the path it receives must be absolute (resolving the
# relative name in the client). Invariant: a cache hit never changes the
# output - the binary must land where the client's relative path points.
REL_CACHE="$TMP/rel_out_cache"
REL_DIR="$TMP/rel_out"
mkdir -p "$REL_DIR"
cp "$TEST_MODE_DIR/tests.odin" "$REL_DIR/tests.odin"
rel_build() {
	local dir="$1"
	shift
	( cd "$dir" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$REL_CACHE" "$ODIN_BIN" "$@" >/dev/null 2>&1 )
}
if rel_build "$TMP" test "$REL_DIR/tests.odin" -o "$REL_DIR/bin" &&
   rel_build "$REL_DIR" test tests.odin -o rel_test_bin; then
	echo "ok   odinc_test_mode_relative_output_daemon"
	pass=$((pass + 1))
else
	fail_echo "FAIL odinc_test_mode_relative_output_daemon: daemon wrote the output outside the client cwd" >&2
	fail=$((fail + 1))
fi
build_and_run when_odin_test_build_mode 42 'package main
main :: proc() -> int {
	when ODIN_TEST {
		return 1
	}
	return 42
}'
build_and_run when_odin_os_decl_included 42 'package main
when ODIN_OS == .Linux {
	linux_var: int = 42
}
main :: proc() -> int {
	return linux_var
}'
# A `when` whose condition is not parse-time evaluable (ODIN_TEST) must not
# leak its declarations into a normal build: the oracle rejects references to
# them for every declaration kind.
WHEN_DECL_DIR="$TMP/when_decl"
mkdir -p "$WHEN_DECL_DIR/dep"
cat > "$WHEN_DECL_DIR/dep/dep.odin" <<'EOF'
package dep
when ODIN_TEST {
	gvar: int = 5
	gproc :: proc() {}
	GStruct :: struct { x: int }
	GEnum :: enum { A }
}
EOF
when_decl_ok=1
# One build per declaration kind: a single program referencing several
# undeclared members only reports some of them.
for when_decl_case in "gvar|_ = dep.gvar" "gproc|dep.gproc()" "GStruct|s: dep.GStruct
	_ = s" "GEnum|e: dep.GEnum
	_ = e"; do
	kind="${when_decl_case%%|*}"
	ref="${when_decl_case#*|}"
	printf 'package main\nimport "dep"\nmain :: proc() {\n\t%s\n}\n' "$ref" > "$WHEN_DECL_DIR/main.odin"
	if odinc_bin build "$WHEN_DECL_DIR/main.odin" -o "$WHEN_DECL_DIR/bin" >"$WHEN_DECL_DIR/out" 2>"$WHEN_DECL_DIR/err"; then
		fail_echo "FAIL when_decl_excluded_$kind: expected compile failure" >&2
		when_decl_ok=0
	elif ! grep -q "has no member '$kind'" "$WHEN_DECL_DIR/err"; then
		fail_echo "FAIL when_decl_excluded_$kind: missing diagnostic" >&2
		cat "$WHEN_DECL_DIR/err" >&2
		when_decl_ok=0
	fi
done
if (( when_decl_ok )); then
	echo "ok   when_decl_excluded (guarded global, proc and types not registered)"
	pass=$((pass + 1))
else
	fail=$((fail + 1))
fi

# Same through a condition that only resolves in sema (an imported constant):
# both branches are lowered and tagged, and only the active one is registered.
WHEN_FLAG_DIR="$TMP/when_flag"
mkdir -p "$WHEN_FLAG_DIR/flag" "$WHEN_FLAG_DIR/dep"
printf 'package flag\nFLAG :: false\n' > "$WHEN_FLAG_DIR/flag/flag.odin"
cat > "$WHEN_FLAG_DIR/dep/dep.odin" <<'EOF'
package dep
import "../flag"
when flag.FLAG {
	gvar: int = 5
	K :: 5
	bad: NoSuchType = 1
	when true { nested: int = 1 }
}
when flag.FLAG {
	CELSE :: 1
} else {
	CELSE :: 42
}
EOF
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() { _ = dep.gvar }
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	fail_echo "FAIL when_imported_const_excluded: expected compile failure" >&2
	fail=$((fail + 1))
elif ! grep -q "gvar" "$WHEN_FLAG_DIR/err"; then
	fail_echo "FAIL when_imported_const_excluded: missing diagnostic for guarded global" >&2
	cat "$WHEN_FLAG_DIR/err" >&2
	fail=$((fail + 1))
else
	echo "ok   when_imported_const_excluded (inactive branch not registered)"
	pass=$((pass + 1))
fi
# Constants of an inactive branch are undeclared too.
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() { _ = dep.K }
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	fail_echo "FAIL when_imported_const_const_excluded: expected compile failure" >&2
	fail=$((fail + 1))
else
	echo "ok   when_imported_const_const_excluded (inactive constant not visible)"
	pass=$((pass + 1))
fi
# ... while a constant selected by an else chain keeps its active value.
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
import "core:os"
main :: proc() {
	if dep.CELSE != 42 {
		os.exit(1)
	}
	os.exit(42)
}
EOF
got=0
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	"$WHEN_FLAG_DIR/bin" || got=$?
	if [[ "$got" -eq 42 ]]; then
		echo "ok   when_imported_const_else_value (exit 42)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL when_imported_const_else_value: expected exit 42, got $got" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL when_imported_const_else_value: compile failed" >&2
	cat "$WHEN_FLAG_DIR/err" >&2
	fail=$((fail + 1))
fi
# The inactive branch is not checked either: its bogus type must not diagnose.
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
main :: proc() {}
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	echo "ok   when_imported_const_no_diag (inactive branch not checked)"
	pass=$((pass + 1))
else
	fail_echo "FAIL when_imported_const_no_diag: unexpected diagnostics" >&2
	cat "$WHEN_FLAG_DIR/err" >&2
	fail=$((fail + 1))
fi
# ... and a nested `when` inside the inactive branch is inactive too.
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() { _ = dep.nested }
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	fail_echo "FAIL when_imported_const_nested: expected compile failure" >&2
	fail=$((fail + 1))
else
	echo "ok   when_imported_const_nested (nested branch follows its parent)"
	pass=$((pass + 1))
fi
# Flip the imported constant: the branch becomes active.
printf 'package flag\nFLAG :: true\n' > "$WHEN_FLAG_DIR/flag/flag.odin"
cat > "$WHEN_FLAG_DIR/dep/dep.odin" <<'EOF'
package dep
import "../flag"
when flag.FLAG {
	gvar: int = 40
	when true { nested: int = 2 }
} else {
	fallback: int = 1
}
EOF
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() -> int {
	return dep.gvar + dep.nested
}
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	got=0
	"$WHEN_FLAG_DIR/bin" || got=$?
	if [[ "$got" -eq 42 ]]; then
		echo "ok   when_imported_const_included (exit 42)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL when_imported_const_included: expected exit 42, got $got" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL when_imported_const_included: compile failed" >&2
	cat "$WHEN_FLAG_DIR/err" >&2
	fail=$((fail + 1))
fi
# The else branch is now inactive: its declaration must be gone.
cat > "$WHEN_FLAG_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() { _ = dep.fallback }
EOF
if odinc_bin build "$WHEN_FLAG_DIR/main.odin" -o "$WHEN_FLAG_DIR/bin" >"$WHEN_FLAG_DIR/out" 2>"$WHEN_FLAG_DIR/err"; then
	fail_echo "FAIL when_imported_const_else_excluded: expected compile failure" >&2
	fail=$((fail + 1))
else
	echo "ok   when_imported_const_else_excluded (else branch pruned)"
	pass=$((pass + 1))
fi

build_and_run ternary_implicit_selectors 42 'package main
Color :: enum { Red, Green = 5, Blue }
use_color :: proc(c: Color) -> int { return int(c) }
pick :: proc(c: bool, a: int, b: int) -> int { return c ? a : b }
main :: proc() -> int {
	if pick(true, 40, 1) + pick(false, 1, 2) != 42 { return 1 }
	if use_color(.Blue) != 6 { return 2 }
	c: Color = .Green
	if int(c) != 5 { return 3 }
	s := "Aé𝄞"
	if len(s) != 7 { return 4 }
	r := s[1]
	if int(r) != 0xc3 { return 5 }
	z := false ? 1 : true ? 2 : 3
	if z != 2 { return 6 }
	big := (1 > 0) ? "yes" : "no"
	if big != "yes" { return 7 }
	return 42
}'

ROOT_TEST_DIR="$TMP/collection_root"
mkdir -p "$ROOT_TEST_DIR/root/core/fakepkg"
cat > "$ROOT_TEST_DIR/root/core/fakepkg/fakepkg.odin" <<'EOF'
package fakepkg
answer :: proc() -> int { return 42 }
EOF
cat > "$ROOT_TEST_DIR/main.odin" <<'EOF'
package main
import "core:fakepkg"
main :: proc() -> int {
	if fakepkg.answer() != 42 { return 1 }
	return 42
}
EOF
if ODIN_ROOT="$ROOT_TEST_DIR/root" odinc_bin build "$ROOT_TEST_DIR/main.odin" -o "$ROOT_TEST_DIR/prog" 2>"$ROOT_TEST_DIR/build.err"; then
	if "$ROOT_TEST_DIR/prog"; then got=0; else got=$?; fi
	if [[ "$got" -ne 42 ]]; then
		fail_echo "FAIL collection_root_import: expected exit 42, got $got" >&2
		fail=$((fail + 1))
	else
		echo "ok   collection_root_import (exit 42)"
		pass=$((pass + 1))
	fi
else
	fail_echo "FAIL collection_root_import: compile failed" >&2
	cat "$ROOT_TEST_DIR/build.err" >&2
	fail=$((fail + 1))
fi

# runtime/intrinsics/builtin moved from 'core' to 'base': the old spelling is
# still accepted with the official deprecation warning (an error under -vet).
ROOT_TEST_DIR="$TMP/collection_alias_root"
mkdir -p "$ROOT_TEST_DIR/root/base/runtime" "$ROOT_TEST_DIR/root/core"
cat > "$ROOT_TEST_DIR/root/base/runtime/runtime.odin" <<'EOF'
package runtime
answer :: proc() -> int { return 42 }
EOF
cat > "$ROOT_TEST_DIR/main.odin" <<'EOF'
package main
import "core:runtime"
main :: proc() -> int {
	if runtime.answer() != 42 { return 1 }
	return 42
}
EOF
if ODIN_ROOT="$ROOT_TEST_DIR/root" odinc_bin build "$ROOT_TEST_DIR/main.odin" -o "$ROOT_TEST_DIR/prog" 2>"$ROOT_TEST_DIR/build.err"; then
	if "$ROOT_TEST_DIR/prog"; then got=0; else got=$?; fi
	if [[ "$got" -ne 42 ]]; then
		fail_echo "FAIL collection_alias_import: expected exit 42, got $got" >&2
		fail=$((fail + 1))
	elif ! grep -q 'import "core:runtime" has been deprecated in favour of "base:runtime"' "$ROOT_TEST_DIR/build.err"; then
		fail_echo "FAIL collection_alias_import: missing deprecation warning" >&2
		cat "$ROOT_TEST_DIR/build.err" >&2
		fail=$((fail + 1))
	else
		echo "ok   collection_alias_import (exit 42, warned)"
		pass=$((pass + 1))
	fi
else
	fail_echo "FAIL collection_alias_import: compile failed" >&2
	cat "$ROOT_TEST_DIR/build.err" >&2
	fail=$((fail + 1))
fi
if ODIN_ROOT="$ROOT_TEST_DIR/root" odinc_bin build "$ROOT_TEST_DIR/main.odin" -vet -o "$ROOT_TEST_DIR/prog_vet" 2>"$ROOT_TEST_DIR/vet.err"; then
	fail_echo "FAIL collection_alias_import_vet: expected compile failure" >&2
	fail=$((fail + 1))
elif grep -q 'error: import "core:runtime" has been deprecated' "$ROOT_TEST_DIR/vet.err"; then
	echo "ok   collection_alias_import_vet (rejected)"
	pass=$((pass + 1))
else
	fail_echo "FAIL collection_alias_import_vet: missing deprecation error" >&2
	cat "$ROOT_TEST_DIR/vet.err" >&2
	fail=$((fail + 1))
fi

build_and_run default_parameters 42 'package main
greet :: proc(sep := " ", n: int = 40) -> int {
	if sep != " " { return 100 }
	return n + 2
}
add :: proc(a: int, b: int = 2, c := 40) -> int { return a + b + c }
main :: proc() -> int {
	if greet() != 42 { return 1 }
	if greet("x", 1) != 100 { return 2 }
	if add(0) != 42 { return 3 }
	if add(1, 1) != 42 { return 4 }
	if add(0, 0, 42) != 42 { return 5 }
	return 42
}'

build_and_run named_arguments 42 'package main
greet :: proc(sep := " ", punct := "!", n: int = 40) -> int {
	if sep != " " { return 100 }
	if punct != "!" { return 101 }
	return n + 2
}
add :: proc(a: int, b: int = 2, c := 40) -> int { return a + b + c }
main :: proc() -> int {
	if greet() != 42 { return 1 }
	if greet(punct = "?") != 101 { return 2 }
	if greet(n = 40, sep = " ") != 42 { return 3 }
	if add(0, c = 42, b = 0) != 42 { return 4 }
	if add(b = 2, a = 0) != 42 { return 5 }
	if add(1, 1) != 42 { return 6 }
	return 42
}'

build_and_run internal_variadic_procedures 42 'package main
sum_all :: proc(args: ..int) -> int {
	total := 0
	for a in args { total += a }
	return total
}
sum2 :: proc(start: int, args: ..int, scale: int = 1) -> int {
	total := start
	for a in args { total += a }
	return total * scale
}
cat3 :: proc(sep := "-", parts: ..string) -> string {
	out := ""
	for i in 0..<len(parts) {
		if i > 0 { out = out + sep }
		out = out + parts[i]
	}
	return out
}
main :: proc() -> int {
	if sum_all(1, 2, 3, 4) != 10 { return 1 }
	if sum_all() != 0 { return 2 }
	arr := [3]int{10, 20, 12}
	if sum_all(..arr[:]) != 42 { return 3 }
	dyn: [dynamic]int
	append(&dyn, 40, 2)
	if sum_all(..dyn) != 42 { return 4 }
	if sum2(40, 1, 1) != 42 { return 5 }
	if sum2(20, 1, 1, scale = 2) != 44 { return 6 }
	ab := [2]string{"a", "b"}
	if cat3(..ab[:]) != "a-b" { return 7 }
	s := cat3(..[3]string{"x", "y", "z"})
	if s != "x-y-z" { return 8 }
	return 42
}'

build_and_run variadic_proc_values 42 'package main
sum_all :: proc(args: ..int) -> int {
	total := 0
	for a in args { total += a }
	return total
}
main :: proc() -> int {
	f := sum_all
	if f(40, 2) != 42 { return 1 }
	g: proc(..int) -> int = sum_all
	if g(1, 2, 3) != 6 { return 2 }
	return 42
}'

build_and_run_ssa variadic_proc_values_ssa 42 'package main
sum_all :: proc(args: ..int) -> int {
	total := 0
	for a in args { total += a }
	return total
}
apply :: proc(f: proc(..int) -> int, extra: []int) -> int {
	return f(1, 2) + f() + f(..extra)
}
main :: proc() -> int {
	f := sum_all
	if f(40, 2) != 42 { return 1 }
	g: proc(..int) -> int = sum_all
	if g(1, 2, 3) != 6 { return 2 }
	extra := []int{10, 30}
	if apply(sum_all, extra) != 43 { return 3 }
	return 42
}'

build_and_run caller_location 42 'package main

get_loc :: proc(loc := #caller_location) -> Source_Code_Location { return loc }

check_loc :: proc() -> int {
	loc := get_loc()
	if loc.line != 6 { return 1 }
	if loc.column != 9 { return 2 }
	if len(loc.file_path) == 0 { return 3 }
	if loc.procedure != "check_loc" { return 4 }
	return 42
}

main :: proc() -> int { return check_loc() }'

build_and_run nested_procedures 42 'package main
outer :: proc() -> int {
	double :: proc(x: int) -> int { return x * 2 }
	fact :: proc(n: int) -> int {
		if n <= 1 { return 1 }
		return n * fact(n - 1)
	}
	v := double(20) + fact(2)
	return v + 0
}
main :: proc() -> int {
	r := outer()
	if r != 42 { return 1 }
	return 42
}'

build_and_run nested_declarations 42 'package main
main :: proc() -> int {
	N :: 40
	Point :: struct { x: int, y: int }
	p: Point
	p.x = N
	p.y = 2
	if p.x + p.y != 42 { return 1 }
	return 42
}'

build_and_run nested_when_alias_forward_dep 42 'package main
Shared :: struct($N: int, $W: typeid) { words: [N]W }
items :: proc(a, s: []$E, left: int) -> int { return left }
rotate :: proc(a, s: []$E, left: int) -> int {
	r := 0
	when size_of(E) == 8 {
		Item :: Shared(size_of(E)/size_of(W), W)
		r = items(transmute([]Item)a, transmute([]Item)s, left)
	} else {
		r = items(a, s, left)
	}
	when size_of(E) == 8 {
		W :: u64
	} else {
		W :: u8
	}
	return r + 40
}
main :: proc() -> int {
	a := []u64{1, 2}
	s := []u64{3, 4}
	if rotate(a, s, 2) != 42 { return 1 }
	return 42
}'

build_and_run nested_when_alias_string_const 42 'package main
Pair :: struct($N: int) { pad: [N]u8 }
pick :: proc(a: []$E) -> int {
	when size_of(E) == 8 {
		S :: "hello"
	} else {
		S :: "hi"
	}
	x := 0
	when size_of(E) == 8 {
		Item :: Pair(len(S))
		v: Item
		x = len(v.pad)
	}
	return x + 37
}
main :: proc() -> int {
	a := []u64{1}
	if pick(a) != 42 { return 1 }
	return 42
}'

build_and_run nested_when_alias 42 'package main
Shared :: struct($N: int, $W: typeid) { words: [N]W }
items :: proc(a, s: []$E, left: int) -> int { return left }
rotate :: proc(a, s: []$E, left: int) -> int {
	when size_of(E) == 8 {
		W :: u64
	} else {
		W :: u8
	}
	r := 0
	when align_of(W) == align_of(E) {
		Item :: Shared(size_of(E)/size_of(W), W)
		r = items(transmute([]Item)a, transmute([]Item)s, left)
	} else {
		r = items(a, s, left)
	}
	return r + 40
}
main :: proc() -> int {
	a := []u64{1, 2}
	s := []u64{3, 4}
	if rotate(a, s, 2) != 42 { return 1 }
	return 42
}'

# A foreign import path may be a constant expression (a when ternary), not only
# a string literal: lowering must not decode its empty node text as a string.
build_and_run foreign_import_when_path 42 'package main
foreign import lib {
	"system:c",
	"x" when true else "y",
}
main :: proc() -> int { return 42 }'

# #no_bounds_check on a `:=` declaration is a statement state flag. The value
# declaration is lowered into a fresh statement, so the flag used to be dropped
# and the deliberate out-of-range pointer arithmetic below panicked.
build_and_run no_bounds_check_value_decl 42 'package main
main :: proc() -> int {
	a := [8]byte{}
	off := 8
	#no_bounds_check end := &a[off]
	if uintptr(end) != uintptr(&a[0]) + 8 { return 1 }
	return 42
}'

# Same flag on statements the lowering rebuilds as another shape: an `if` with
# an init statement becomes a block wrapper and a range loop is desugared into
# a block plus a for loop, so the flag must land on what lower_stmt returns.
build_and_run no_bounds_check_wrapped_stmt 42 'package main
main :: proc() -> int {
	a := [8]byte{}
	off := 8
	#no_bounds_check if p := &a[off]; p != nil {
		_ = p
	}
	#no_bounds_check for i in 0..<1 {
		_ = &a[off]
		_ = i
	}
	return 42
}'

# `using x := expr` is a value declaration with the Using field flag. The
# lowered statement is rebuilt, so the modifier used to be dropped and the
# promoted field `x` was not in scope.
build_and_run using_stmt_local_decl 42 '#+feature using-stmt
package main
S :: struct { x: int }
main :: proc() -> int {
	s := S{42}
	using v := s
	_ = v
	return x
}'

# `#align` on a struct declaration is a Struct_Decl tag whose value is an
# expression. parser2 parsed it and dropped the node, so the type kept 8-byte
# alignment: [2]T stride was 144 instead of 192, for top-level and for local
# type declarations alike.
build_and_run struct_align 42 'package main
Backing :: struct #align(64) { _: [16]byte, data: [128]byte }
main :: proc() -> int {
	arr: [2]Backing
	if uintptr(&arr[1]) - uintptr(&arr[0]) != 192 { return 1 }
	Local :: struct #align(64) { _: [16]byte, data: [128]byte }
	larr: [2]Local
	if uintptr(&larr[1]) - uintptr(&larr[0]) != 192 { return 2 }
	return 42
}'

# `[enum{A, B}]T` is an enumerated array: the index type is the whole
# anonymous enum. parser2 lowered only the enum underlying type (nil when it
# is implicit), so the array became `[0]T` with size 0.
build_and_run enum_indexed_array 42 'package main
main :: proc() -> int {
	e: [enum{A, B}]int
	if len(e) != 2 || size_of(e) != 2 * size_of(int) { return 1 }
	e[.B] = 7
	if e[.B] != 7 { return 2 }
	return 42
}'

build_and_run never_returning 42 'package main
die :: proc() -> ! {
	panic("boom")
}
main :: proc() -> int {
	x := 0
	if x != 0 { die() }
	return 42
}'

build_and_run const_array_lengths 42 'package main
N :: 4
M :: N * 2 + 1
main :: proc() -> int {
	a: [N]int
	b: [M]byte
	if len(a) != 4 || len(b) != 9 { return 1 }
	c := [N]int{1, 2, 3, 42}
	if c[3] != 42 { return 2 }
	return 42
}'

build_and_run range_bit_sets 42 'package main
N :: 6
main :: proc() -> int {
	s: bit_set[0..<N]
	s += {0, 5}
	if !(5 in s) { return 1 }
	if 3 in s { return 2 }
	t: bit_set[0..=4]
	t += {4}
	if !(4 in t) { return 3 }
	if 5 in t { return 4 }
	return 42
}'

# A pointer to a bit_set iterates the set it points at (the reference iterates
# `type_deref` of the operand), forward and #reverse, for integer and array
# backings and for enum elements.
build_and_run range_bit_set_pointer 42 'package main

E :: enum u8 {A = 1, B = 9, C = 19}

collect :: proc(p: ^$S/bit_set[$E; $U], fwd: []E, rev: []E) -> int {
	n := 0
	for e in p {
		fwd[n] = e
		n += 1
	}
	m := 0
	#reverse for e in p {
		rev[m] = e
		m += 1
	}
	return n
}

main :: proc() -> int {
	b := bit_set[0..<8; [1]u8]{0, 3, 7}
	f: [8]int
	r: [8]int
	n := collect(&b, f[:], r[:])
	if n != 3 || f[0] != 0 || f[1] != 3 || f[2] != 7 { return 1 }
	if r[0] != 7 || r[1] != 3 || r[2] != 0 { return 2 }
	e := bit_set[E; u32]{.A, .C}
	fe: [8]E
	re: [8]E
	n2 := collect(&e, fe[:], re[:])
	if n2 != 2 || fe[0] != .A || fe[1] != .C || re[0] != .C || re[1] != .A { return 3 }
	return 42
}'

build_and_run labeled_loops 42 'package main
main :: proc() -> int {
	total := 0
	outer: for i in 0..<4 {
		for j in 0..<4 {
			if j == 2 { continue outer }
			total += 1
		}
	}
	if total != 8 { return 1 }
	done := false
	outer2: for k in 0..<3 {
		for m in 0..<3 {
			if k == 1 && m == 1 { done = true; break outer2 }
			total += 100
		}
	}
	if !done { return 2 }
	if total != 408 { return 3 }
	sw: switch total {
	case 408:
		break sw
	}
	return 42
}'

build_and_run andnot_operator 42 'package main
main :: proc() -> int {
	a := 0xFF
	b := a &~ 0x0F
	if b != 0xF0 { return 1 }
	c := 0b1100 &~ 0b1010
	if c != 0b0100 { return 2 }
	x := 0xFF
	x &~= 0x0F
	if x != 0xF0 { return 3 }
	s: bit_set[0..<8]
	s += {0, 1, 2, 3}
	s &~= {1, 3}
	if !(0 in s) || (1 in s) || (3 in s) || !(2 in s) { return 4 }
	v := #simd[4]i32{0xFF, 0xFF, 0, 7}
	w := v &~ #simd[4]i32{0x0F, 0xFF, 0, 3}
	wa := transmute([4]i32, w)
	if wa[0] != 0xF0 || wa[1] != 0 || wa[3] != 4 { return 5 }
	return 42
}'

build_and_run shift_operators 42 'package main
main :: proc() -> int {
	if (1 << 2 + 1) != 5 { return 1 }
	if (8 >> 1 + 1) != 5 { return 2 }
	if (-8 >> 1) != -4 { return 3 }
	if int(u8(255) >> 4) != 15 { return 4 }
	x := 1
	x <<= 5
	if x != 32 { return 5 }
	x >>= 2
	if x != 8 { return 6 }
	y := -16
	y >>= 2
	if y != -4 { return 7 }
	if (0xF0 >> 4) != 15 { return 8 }
	return 42
}'

build_and_run shift_wide_amount 42 'package main
main :: proc() -> int {
	n := u64(256)
	if (u8(1) << n) != 0 { return 1 }
	if (u8(0x80) >> n) != 0 { return 2 }
	if (i8(-128) >> n) != -1 { return 3 }
	n = 1 << 32
	if (u32(1) << n) != 0 { return 4 }
	if (i32(-8) >> n) != -1 { return 5 }
	if (i64(-128) >> u64(64)) != -1 { return 6 }
	n = 7
	if (u8(1) << n) != 0x80 { return 7 }
	if (i8(-128) >> n) != -1 { return 8 }
	if (u8(0x80) >> n) != 1 { return 9 }
	return 42
}'

# A shift keeps the left operand's type (the amount never retypes it) and its
# exact value: masks past 128 bits keep the low bits, float bounds keep the
# magnitude.
build_and_run shift_result_type_and_wide_const 42 'package main
f :: proc($W: uint) -> f64 {
	return f64(3) / (1<<W)
}
main :: proc() -> int {
	FW :: uint(4)
	a := 1 << FW
	b: int = a
	if b != 16 { return 1 }
	if f(128) * f64(1 << 127) != 1.5 { return 2 }
	m: u128 = 1<<128 - 1
	if m != max(u128) { return 3 }
	x: f64 = 1 << 128
	if transmute(u64)x != 0x47F0_0000_0000_0000 { return 4 }
	if (u128(1) << uint(100)) != u128(1) << 100 { return 5 }
	if (i128(-8) >> uint(1)) != -4 { return 6 }
	return 42
}'

build_and_run soa_slice_global_literal 42 'package main
P :: struct { x, y: f32 }
g := #soa[]P{0 = {1, 2}, 3 = {9, 10}}
main :: proc() -> int {
	if len(g) != 4 { return 1 }
	if g[0].x != 1 || g[0].y != 2 { return 2 }
	if g[3].x != 9 || g[3].y != 10 { return 3 }
	if g[1].x != 0 { return 4 }
	return 42
}'

build_and_run global_address_of_literal_field 42 'package main
Inner :: struct { field: i64 }
Outer :: struct { inner: ^Inner, _: int }
g := Outer{inner = &Inner{field = 7}}
main :: proc() -> int {
	if g.inner.field != 7 { return 1 }
	return 42
}'

build_and_run non_temporal_load_store 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	x := u32(7)
	intrinsics.non_temporal_store(&x, u32(9))
	if intrinsics.non_temporal_load(&x) != 9 { return 1 }
	if x != 9 { return 2 }
	return 42
}'

build_and_run asm_xorps_encoding 42 'package main
zero_xmm :: asm() [#volatile] { xorps %xmm1, %xmm1; xorps %xmm8, %xmm8 }
main :: proc() -> int {
	zero_xmm()
	return 42
}'

build_and_run asm_named_register_clobbers 42 'package main
trash :: asm() [#volatile] {
	mov %r8,  0
	mov %r9,  0
	mov %r10, 0
	mov %r12, 0
	mov %r13, 0
	mov %r14, 0
	mov %r15, 0
	xorps %xmm1, %xmm1
	xorps %xmm8, %xmm8
}
mix :: #force_no_inline proc(s: u64) -> (before, after: u64) {
	a := s * 0x9e37_79b9_7f4a_7c15
	b := a ~ (a >> 29)
	c := b * 0xbf58_476d_1ce4_e5b9
	d := c ~ (c >> 32)
	before = a + b + c + d
	trash()
	after = a ~ b ~ c ~ d
	return
}
main :: proc() -> int {
	before, after := mix(12345)
	a := u64(12345) * 0x9e37_79b9_7f4a_7c15
	b := a ~ (a >> 29)
	c := b * 0xbf58_476d_1ce4_e5b9
	d := c ~ (c >> 32)
	if before != a + b + c + d { return 1 }
	if after != a ~ b ~ c ~ d { return 2 }
	return 42
}'

# An asm template reached through a procedure value is an indirect call: it can
# clobber R15 (the direct backend's temp-arena base) just like a direct asm
# call, so the arena base must be re-established after it too.
build_and_run asm_indirect_call_clobbers_arena 42 'package main
trash :: asm() [#volatile] {
	mov %r15, 0
}
mix :: #force_no_inline proc(s: u64) -> u64 {
	a := s * 0x9e37_79b9_7f4a_7c15
	b := a ~ (a >> 29)
	f := trash
	f()
	return a ~ b
}
main :: proc() -> int {
	a := u64(12345) * 0x9e37_79b9_7f4a_7c15
	b := a ~ (a >> 29)
	if mix(12345) != a ~ b { return 1 }
	return 42
}'

build_and_run asm_naked_proc 42 'package main
naked_ret :: proc "naked" () {
	do_ret :: asm() -> ! [#volatile] { ret }
	do_ret()
}
main :: proc() -> int {
	naked_ret()
	return 42
}'

# A constant that queries an asm template's result type: the template's
# signature must be registered even when the template is otherwise
# unreachable, and size_of must resolve the call to its result type.
build_and_run asm_const_of_template_result 42 'package main
K_BEFORE :: size_of(f(0))
f :: asm(a: u64) -> (r: u64) [a -> r] { add r, K_AFTER }
K_AFTER :: size_of(f(0))
main :: proc() -> int {
	if K_BEFORE != 8 || K_AFTER != 8 { return 1 }
	return 42
}'

build_and_run asm_const_mutual_template_results 42 'package main
K_F :: size_of(f(0))
K_G :: size_of(g(0))
f :: asm(a: u64) -> (r: u64) [a -> r] { add r, K_G }
g :: asm(a: u64) -> (r: u64) [a -> r] { add r, K_F }
main :: proc() -> int {
	if K_F != 8 || K_G != 8 { return 1 }
	return 42
}'

# Constants named in an asm body resolve to immediate operands at emission.
build_and_run asm_const_immediate 42 'package main
K :: 8
KNEG :: -1
KU32 :: u32(5)
f :: asm(a: u64) -> (r: u64) [a -> r] { add r, K }
fneg :: asm(a: u64) -> (r: u64) [a -> r] { add r, KNEG }
fu32 :: asm(a: u64) -> (r: u64) [a -> r] { add r, KU32 }
main :: proc() -> int {
	if f(1) != 9 { return 1 }
	if fneg(1) != 0 { return 2 }
	if fu32(1) != 6 { return 3 }
	return 42
}'

build_and_run asm_const_shift_count 42 'package main
K :: 3
f :: asm(a: u64) -> (r: u64) [a -> r] { mov r, a; shr r, K }
main :: proc() -> int {
	if f(80) != 10 { return 1 }
	return 42
}'

# A constant that does not fit the immediate field is rejected like the oracle.
expect_reject asm_const_imm32_overflow "does not fit in the 32-bit immediate" 'package main
KBIG :: u64(0x1_0000_0000)
f :: asm(a: u64) -> (r: u64) [a -> r] { add r, KBIG }
main :: proc() { _ = f }'

# An anonymous asm template is a nested declaration: a deferred (lazy) body
# must be lowered eagerly, at global and local scope alike.
build_and_run asm_anon_template_global 42 'package main
x := asm(a: u64) -> (r: u64) [a -> r] { add r, a }(1)
main :: proc() -> int {
	if x != 2 { return 1 }
	return 42
}'

build_and_run asm_anon_template_local 42 'package main
main :: proc() -> int {
	x := asm(a: u64) -> (r: u64) [a -> r] { add r, a }(1)
	if x != 2 { return 1 }
	return 42
}'

# Taking the value of an asm template is invalid, as in the oracle.
expect_reject asm_template_not_callee "'asm' templates must either be defined as a declaration or within a procedure call directly" 'package main
a := asm() -> (r: u64) { mov r, 6 }
main :: proc() { _ = a }'

# The body of an asm template is checked after the enclosing procedure body,
# so a local constant declared after the template shadows an outer one.
build_and_run asm_shadowed_local_const 42 'package main
G :: 1
main :: proc() -> int {
	f :: asm(a: u64) -> (r: u64) [a -> r] { add r, G }
	G :: 2
	if f(0) != 2 { return 1 }
	return 42
}'

# The asm template of a '#+lazy' file names types declared after it (the lazy
# companion of the official test_asm_deferred.odin): the specification block
# and the memory operand width resolve at check time.
build_and_run asm_deferred_spec_and_memory_types 42 'package main
lazy_load :: asm(p: ^u32) -> (r: u32) [t: Scratch] { mov t, [p]:Lazy_U32; add t, LAZY_K; mov r, t }
Scratch :: distinct u32
LAZY_K :: 40
Lazy_U32 :: distinct u32
main :: proc() -> int {
	x := u32(77)
	if lazy_load(&x) != 117 { return 1 }
	return 42
}'

# An output pinned to a register that '#clobber' also names is rejected.
expect_reject asm_clobber_pinned_output "which '#clobber' also names" 'package main
f :: asm(x: u32) -> (r: u32) [r = %eax, #clobber %rax] { mov r, x }
main :: proc() { _ = f(1) }'

expect_reject asm_clobber_tied_output "which '#clobber' also names" 'package main
f :: asm(x: u64) -> (r: u64) [x -> r = %rdx, #clobber %rdx] { add r, 1 }
main :: proc() { _ = f(1) }'

# A named Odin procedure is a valid direct call target as long as its calling
# convention has no hidden context argument.
build_and_run asm_call_named_proc 42 'package main
add_c :: proc "c" (a, b: u64) -> u64 { return a + b }
add_cl :: proc "contextless" (a, b: u64) -> u64 { return a + b }
by_c :: asm(a, b: u64) -> (r: u64) [a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] {
	call add_c
}
by_cl :: asm(a, b: u64) -> (r: u64) [a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] {
	call add_cl
}
main :: proc() -> int {
	if by_c(20, 21) != 41 { return 1 }
	if by_cl(20, 22) != 42 { return 2 }
	return 42
}'

expect_reject asm_call_odin_convention "uses the Odin calling convention" 'package main
add_odin :: proc(a, b: u64) -> u64 { return a + b }
by_name :: asm(a, b: u64) -> (r: u64) [a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] {
	call add_odin
}
main :: proc() { _ = by_name(1, 2) }'

# #align_stack is required when the template uses the stack, and the emitter
# aligns the stack for the body when it is declared.
expect_reject asm_align_stack_required "must declare #align_stack" 'package main
f :: asm() [#volatile] {
	push %rbx
	pop %rbx
}
main :: proc() { f() }'

build_and_run asm_align_stack_runs 42 'package main
ret7 :: proc "c" () -> u64 { return 7 }
get7 :: asm() -> (r: u64) [r = %rax, #preserve %rbx, #volatile, #align_stack] {
	push %rbx
	call ret7
	pop %rbx
}
main :: proc() -> int {
	if get7() != 7 { return 1 }
	return 42
}'

# Asm template validation: a mnemonic that does not exist on the target, an
# operand list matching no encoding form, an output not written on every
# returning path, and control flow contradicting the declared signature are
# compile errors, not silent UD2 / garbage register contents.
expect_reject asm_unknown_mnemonic "Unknown mnemonic for this target platform: frobnicate" 'package main
f :: asm(x: u64) -> (r: u64) [x -> r] { frobnicate r }
main :: proc() { _ = f(1) }'

expect_reject asm_unknown_mnemonic_prefix "Unknown mnemonic/prefix for this target platform" 'package main
f :: asm() { frobnicate }
main :: proc() { f() }'

expect_reject asm_implicit_accumulator "takes no implicit accumulator" 'package main
f :: asm(x: u64) -> (r: u64) [x -> r = %rax] { add 5 }
main :: proc() { _ = f(1) }'

expect_reject asm_shift_count_must_be_cl "must be %cl or an 8-bit operand pinned to %rcx" 'package main
f :: asm(x: u64, c: u64) -> (r: u64) [x -> r, c = %rcx] { shr r, c }
main :: proc() { _ = f(1, 1) }'

expect_reject asm_operand_wrong_register_class "wrong register class" 'package main
f :: asm(x: u64) [x = %rax] { mov %xmm0, %xmm1 }
main :: proc() { f(1) }'

expect_reject asm_double_shift_operand_count "expects 3 operands, got 2" 'package main
f :: asm(a: u64, b: u64) -> (r: u64) [a -> r] { shld r, b }
main :: proc() { _ = f(1, 1) }'

expect_reject asm_writeback_unsupported "#pre/#post asm memory operands are not supported" 'package main
f :: asm(p: [^]u64, a: u64) [#volatile] { mov a, #post [p] }
main :: proc() { f(nil, 1) }'

expect_reject asm_output_not_assigned "is not assigned on all paths" 'package main
f :: asm() -> (r: u64) { nop }
main :: proc() { _ = f() }'

expect_reject asm_output_not_assigned_on_branch "is not assigned on all paths" 'package main
f :: asm(x: u64) -> (r: u64) [x = %rcx, r = %rax] {
	cmp %rcx, 0
	je .skip
	mov %rax, 1
.skip:
}
main :: proc() { _ = f(1) }'

# The same template with the assignment on every path is accepted.
build_and_run asm_output_assigned_on_all_branches 42 'package main
g :: asm(x: u64) -> (r: u64) [x = %rcx, r = %rax] {
	cmp %rcx, 0
	je .done
	mov %rax, 1
.done:
	mov %rax, 2
}
main :: proc() -> int {
	if g(1) != 2 { return 1 }
	return 42
}'

expect_reject asm_diverging_falls_through "declared diverging (-> !) but a reachable path can fall through" 'package main
not_never :: proc "c" () {}
f :: asm(g: proc "c" ()) -> ! [#volatile, #align_stack] { call g }
main :: proc() { f(not_never) }'

expect_reject asm_no_return_path "no reachable path that returns" 'package main
f :: asm() [#volatile] { ret }
main :: proc() { f() }'

expect_reject asm_control_self_loop "forms an unconditional self-loop" 'package main
f :: asm() [#volatile] { .spin: jmp .spin }
main :: proc() { f() }'

expect_reject asm_template_target_feature "requires the target feature 'avx'" 'package main
f :: asm(a, b: #simd[8]f32) -> (r: #simd[8]f32) { vaddps r, a, b }
main :: proc() { _ = f(1, 2) }'

expect_reject asm_call_site_target_feature "requires the calling procedure to at least enable the same feature" 'package main
@(enable_target_feature="avx")
f :: asm(a, b: #simd[8]f32) -> (r: #simd[8]f32) { vaddps r, a, b }
g :: proc() -> #simd[8]f32 { return f(1, 2) }
main :: proc() { _ = g() }'

expect_reject asm_call_site_target_feature_file_scope "must be enabled globally" 'package main
@(enable_target_feature="avx")
f :: asm(a, b: #simd[8]f32) -> (r: #simd[8]f32) { vaddps r, a, b }
k := f(1, 2)
main :: proc() { _ = k }'

# A call to an internal label is a real subroutine: the call returns, and a
# `ret` inside it returns to the call site (all of this is a valid template).
build_and_run asm_call_label_subroutine 42 'package main
quad :: asm(x: u64) -> (r: u64) [x -> r = %rax, #align_stack] {
	call .double
	call .double
	jmp .done
.double:
	add %rax, %rax
	ret
.done:
}
main :: proc() -> int {
	if quad(10) != 40 { return 1 }
	return 42
}'

build_and_run distinct_quaternion_conversion 42 'package main
Q :: distinct quaternion128
main :: proc() -> int {
	q: Q
	q = 1
	if q != Q(1) { return 1 }
	r := Q(quaternion128(1))
	if r != q { return 2 }
	return 42
}'

build_and_run type_info_struct_equal_proc 42 'package main
import "base:runtime"
S :: struct { s: string, c: complex32 }
main :: proc() -> int {
	ti := runtime.type_info_base(type_info_of(^S)).variant.(^runtime.Type_Info_Pointer).elem
	eq := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct).equal
	if eq == nil { return 1 }
	a := S{"x", complex(f16(1), f16(2))}
	b := a
	if !eq(&a, &b) { return 2 }
	b.c = complex(f16(1), f16(3))
	if eq(&a, &b) { return 3 }
	return 42
}'

# The deprecated Type_Info.variant shim: `case Type_Info_X:` on a union that
# holds `^Type_Info_X` binds the pointee (value and reference bindings), and the
# tag compares against the pointer variant's tag.
build_and_run type_info_variant_switch_shim 42 'package main
import "base:runtime"
Foo :: struct { a: int, b: f32 }
main :: proc() -> int {
	ti := runtime.type_info_base(type_info_of(Foo))
	matched := 0
	#partial switch v in ti.variant {
	case runtime.Type_Info_Struct:
		if v.field_count != 2 { return 1 }
		if v.size != size_of(Foo) { return 2 }
		if v.names[1] != "b" { return 3 }
		matched += 1
	case runtime.Type_Info_Union:
		return 4
	}
	#partial switch &w in ti.variant {
	case runtime.Type_Info_Struct:
		if &w != ti.variant.(^runtime.Type_Info_Struct) { return 5 }
		if rawptr(&w) != rawptr(ti) { return 6 }
		matched += 1
	}
	#partial switch u in ti.variant {
	case runtime.Type_Info_Struct, runtime.Type_Info_Union:
		if _, ok := u.(^runtime.Type_Info_Struct); !ok { return 7 }
		matched += 1
	}
	s, ok := ti.variant.(runtime.Type_Info_Struct)
	if !ok || s.field_count != 2 { return 8 }
	if ti.variant.(runtime.Type_Info_Struct).size != size_of(Foo) { return 9 }
	p := &ti.variant.(runtime.Type_Info_Struct)
	if rawptr(p) != rawptr(ti) { return 10 }
	if matched != 3 { return 11 }
	return 42
}'

build_and_run_ssa type_info_variant_switch_shim_ssa 42 'package main
import "base:runtime"
Foo :: struct { a: int, b: f32 }
main :: proc() -> int {
	ti := runtime.type_info_base(type_info_of(Foo))
	#partial switch v in ti.variant {
	case runtime.Type_Info_Struct:
		if v.field_count != 2 || v.size != size_of(Foo) { return 1 }
	}
	#partial switch &w in ti.variant {
	case runtime.Type_Info_Struct:
		if &w != ti.variant.(^runtime.Type_Info_Struct) { return 2 }
	}
	s, ok := ti.variant.(runtime.Type_Info_Struct)
	if !ok || s.field_count != 2 { return 3 }
	return 42
}'

# Subtype records carry their own data: the package of a named type, the
# parameter names of a procedure type, and the Soa_Pointer variant of a
# #soa pointer (with its elem filled in).
build_and_run type_info_subtype_records 42 'package main
import "base:runtime"
S :: struct { a: int, b: f32 }
main :: proc() -> int {
	n := type_info_of(S).variant.(^runtime.Type_Info_Named)
	if n.pkg != "main" { return 1 }
	if n.name != "S" { return 2 }
	p := type_info_of(proc(a: int, b: string) -> f32).variant.(^runtime.Type_Info_Procedure)
	params := p.params.variant.(^runtime.Type_Info_Parameters)
	if len(params.names) != 2 || params.names[0] != "a" || params.names[1] != "b" { return 3 }
	results := p.results.variant.(^runtime.Type_Info_Parameters)
	if len(results.names) != 1 || results.names[0] != "" { return 4 }
	soa := type_info_of(#soa^#soa[]S).variant.(^runtime.Type_Info_Soa_Pointer)
	if soa.elem == nil { return 5 }
	sl := soa.elem.variant.(^runtime.Type_Info_Struct)
	if sl.soa_kind != .Slice { return 6 }
	if sl.soa_base_type != type_info_of(S) { return 7 }
	return 42
}'

build_and_run swizzle_multi_assign_swap 42 'package main
main :: proc() -> int {
	v := [4]f32{1, 2, 3, 4}
	v.xy, v.zw = v.zw, v.xy
	if v[0] != 3 || v[1] != 4 || v[2] != 1 || v[3] != 2 { return 1 }
	w := [4]f32{1, 2, 3, 4}
	w.xy, w.zw = w.wz, w.wz
	if w[0] != 4 || w[1] != 3 || w[2] != 4 || w[3] != 3 { return 2 }
	x := [4]f32{1, 2, 3, 4}
	p := &x
	p.xy, p.zw = p.zw, p.xy
	if x[0] != 3 || x[1] != 4 || x[2] != 1 || x[3] != 2 { return 3 }
	return 42
}'

# A multi-lane swizzle target has no single address: every lane class (byte
# array, float array, chained swizzle, small/16-byte/wide SIMD) must scatter
# into its selected slot instead of storing to a temporary copy.
build_and_run swizzle_lane_store 42 'package main
main :: proc() -> int {
	a := [3]u8{1, 2, 3}
	a.xy = {7, 6}
	if a[0] != 7 || a[1] != 6 || a[2] != 3 { return 1 }
	v := [4]f32{1, 2, 3, 4}
	v.xy = v.zw
	if v[0] != 3 || v[1] != 4 { return 2 }
	c := [4]int{1, 2, 3, 4}
	c.zyx.xy = {9, 8}
	if c[0] != 1 || c[1] != 8 || c[2] != 9 || c[3] != 4 { return 3 }
	s := #simd[4]f32{1, 2, 3, 4}
	s = simd_replace(s, 0, 7)
	s = simd_replace(s, 1, 6)
	if simd_extract(s, 0) != 7 || simd_extract(s, 1) != 6 || simd_extract(s, 2) != 3 { return 4 }
	w := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	w = simd_replace(w, 2, 9)
	w = simd_replace(w, 3, 10)
	if simd_extract(w, 2) != 9 || simd_extract(w, 3) != 10 || simd_extract(w, 0) != 1 { return 5 }
	x := [4]f32{1, 2, 3, 4}
	p := &x
	p.xy, p.zw = p.zw, p.xy
	if x[0] != 3 || x[1] != 4 || x[2] != 1 || x[3] != 2 { return 6 }
	return 42
}'

build_and_run swizzle_compound_assign 42 'package main
// `x.s op= y` reads every lane before any store, so a repeated lane keeps its
// last occurrence, and a scalar right-hand side broadcasts over the lanes.
main :: proc() -> int {
	a := [2]f64{1, 2}
	a.xxy += {10, 20, 30}
	wa := [2]f64{21, 32}
	if a != wa { return 1 }
	b := [4]i32{1, 2, 3, 4}
	b.wxw -= {10, 20, 30}
	wb := [4]i32{-19, 2, 3, -26}
	if b != wb { return 2 }
	c := [8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	c.wzyx += 100
	wc := [8]f32{101, 102, 103, 104, 5, 6, 7, 8}
	if c != wc { return 3 }
	d := [6]i32{1, 2, 3, 4, 5, 6}
	swizzle(d, 5, 0, 5) *= {2, 3, 4}
	wd := [6]i32{3, 2, 3, 4, 5, 24}
	if d != wd { return 4 }
	return 42
}'

# A multi-lane swizzle is an intermediate array value, not a place: a value
# loop over it iterates a copy (writes to the base in the body are not seen).
build_and_run range_swizzle_iteration 42 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	sum := 0
	for x, i in a.zyx {
		sum += x*10 + i
		a[0] = 99
		a[3] = 77
	}
	if sum != 63 { return 1 }
	if a[0] != 99 || a[3] != 77 { return 2 }
	b := [3]u8{5, 6, 7}
	k := 0
	for x, i in b.xxy {
		if int(x) != ([]int{5, 5, 6})[i] { return 3 }
		k += 1
	}
	if k != 3 { return 4 }
	t := 0
	for x in a.wzyx { t += x }
	if t != 77 + 3 + 2 + 99 { return 5 }
	return 42
}'

build_and_run_ssa range_swizzle_iteration_ssa 42 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	sum := 0
	for x, i in a.zyx {
		sum += x*10 + i
		a[0] = 99
	}
	if sum != 63 { return 1 }
	if a[0] != 99 { return 2 }
	return 42
}'

# A swizzle operand of an array binary must not consume the destination hint
# of the enclosing assignment: the binary's result is what lands there.
build_and_run array_binary_swizzle_operand_hint 42 'package main
main :: proc() -> int {
	e := [8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	z := e.wzyx + 100
	w := [4]f32{104, 103, 102, 101}
	if z != w { return 1 }
	return 42
}'

build_and_run bit_set_pair_sizes 42 'package main
K :: enum u32 { A = 0, F = 65, J = 95 }
S12 :: bit_set[K; [3]u32]
K10 :: enum u32 { A = 0, F = 65, J = 79 }
T10 :: bit_set[K10; [5]u16]
P :: struct { s: S12, n: int }
count :: #force_no_inline proc(s: S12) -> int {
	n := 0
	for k in s { n += 1 }
	return n
}
use :: #force_no_inline proc(s: S12) -> int {
	r := 0
	if .A in s { r += 1 }
	if .F in s { r += 10 }
	if .J in s { r += 100 }
	return r
}
ret :: #force_no_inline proc(x: int) -> S12 {
	s: S12
	if x >= 1 { s += {.A} }
	if x >= 2 { s += {.F} }
	if x >= 3 { s += {.J} }
	return s
}
pair :: #force_no_inline proc(ok: bool) -> (S12, int) {
	if ok { return S12{.A, .F, .J}, 7 }
	return {}, -1
}
main :: proc() -> int {
	s := S12{.A, .F, .J}
	if size_of(S12) != 12 { return 1 }
	if use(s) != 111 { return 2 }
	if use(ret(3)) != 111 { return 3 }
	if count(s) != 3 { return 4 }
	if .J not_in ret(3) { return 5 }
	x := S12{.A}
	x += {.J}
	if .J not_in x || count(x) != 2 { return 6 }
	x &= s
	if .J not_in x || .F in x { return 7 }
	x = s
	x -= {.F}
	if .F in x || .A not_in x { return 8 }
	expected := ~S12{}
	expected -= {.A, .F, .J}
	if ~s != expected { return 9 }
	p := P{s, 3}
	q := p
	if p != q || p.s != s { return 10 }
	q.s -= {.J}
	if p.s == q.s { return 11 }
	v, n := pair(true)
	w, m := pair(false)
	if n != 7 || m != -1 || use(v) != 111 || use(w) != 0 { return 12 }
	if !(S12{.A} <= s) || (s <= S12{.A}) { return 13 }
	t := T10{.F}
	if size_of(T10) != 10 || (.F not_in t) || count10(t) != 1 { return 14 }
	if use10(t) != 10 { return 15 }
	return 42
}
count10 :: #force_no_inline proc(s: T10) -> int {
	n := 0
	for k in s { n += 1 }
	return n
}
use10 :: #force_no_inline proc(s: T10) -> int {
	r := 0
	if .A in s { r += 1 }
	if .F in s { r += 10 }
	if .J in s { r += 100 }
	return r
}'

# 9..15-byte bit sets travel as two words through the shared ABI classifier;
# an SSA-emitted caller and a direct-emitted callee (or the reverse) must
# agree on the layout.
build_and_run_ssa bit_set_pair_sizes_ssa 42 'package main
K :: enum u32 { A = 0, F = 65, J = 95 }
S12 :: bit_set[K; [3]u32]
count :: #force_no_inline proc(s: S12) -> int {
	n := 0
	for k in s { n += 1 }
	return n
}
use :: #force_no_inline proc(s: S12) -> int {
	r := 0
	if .A in s { r += 1 }
	if .F in s { r += 10 }
	if .J in s { r += 100 }
	return r
}
ret :: #force_no_inline proc(x: int) -> S12 {
	s: S12
	if x >= 1 { s += {.A} }
	if x >= 2 { s += {.F} }
	if x >= 3 { s += {.J} }
	return s
}
main :: proc() -> int {
	s := S12{.A, .F, .J}
	if use(s) != 111 { return 1 }
	if use(ret(3)) != 111 { return 2 }
	if count(s) != 3 { return 3 }
	x := S12{.A}
	x += {.J}
	if .J not_in x || count(x) != 2 { return 4 }
	return 42
}'

build_and_run bit_set_wide_backing 42 'package main
Key :: enum { A = 0, B = 63, C = 64, D = 200, E = 348 }
Set :: bit_set[Key; [6]u64]
main :: proc() -> int {
	set := Set{.A, .B, .C, .E}
	if size_of(Set) != 48 { return 1 }
	if !(.E in set) { return 2 }
	if .D in set { return 3 }
	n := 0
	for k in set { n += 1 }
	if n != 4 { return 4 }
	keys: [4]Key
	i := 0
	#reverse for k in set { keys[i] = k; i += 1 }
	if keys[0] != .E || keys[1] != .C || keys[2] != .B || keys[3] != .A { return 5 }
	Number :: bit_set[5..<130; [3]u64]
	s2 := Number{5, 69, 129}
	tot := 0
	for v in s2 { tot += v }
	if tot != 203 { return 6 }
	return 42
}'

# Wide bit sets under SSA: the same iteration checks, plus nested-struct
# equality over the whole backing storage and switch dispatch on the full
# set (the direct emitter handles both too; see bit_set_wide_tail).
build_and_run_ssa bit_set_wide_ssa 42 'package main
Key :: enum { A = 0, B = 63, C = 64, D = 200, E = 348 }
Set :: bit_set[Key; [6]u64]
W :: struct { s: Set, k: int }
pick :: proc(s: Set) -> int {
	switch s {
	case {}:
		return 10
	case {.A, .E}:
		return 20
	case:
		return 30
	}
}
main :: proc() -> int {
	set := Set{.A, .B, .C, .E}
	if size_of(Set) != 48 { return 1 }
	if !(.E in set) { return 2 }
	if .D in set { return 3 }
	n := 0
	for k in set { n += 1 }
	if n != 4 { return 4 }
	w1 := W{Set{.A, .E}, 3}
	w2 := W{Set{.A, .E}, 3}
	w3 := W{Set{.A}, 3}
	if w1 != w2 { return 5 }
	if w1 == w3 { return 6 }
	if pick(Set{}) != 10 { return 7 }
	if pick(Set{.A, .E}) != 20 { return 8 }
	if pick(Set{.B}) != 30 { return 9 }
	u := set | Set{.D}
	if .D not_in u || .A not_in u { return 11 }
	i2 := set & Set{.A, .D}
	if .A not_in i2 || .D in i2 { return 12 }
	d := set - Set{.A}
	if .A in d || .C not_in d { return 13 }
	c := ~Set{}
	if .A not_in c || .E not_in c { return 14 }
	zero := Set{}
	if ~c != zero { return 15 }
	a := Set{.A}
	if !(a <= set) || set <= a { return 16 }
	cs := Set{.A}
	cs |= Set{.B, .E}
	cs &= Set{.B}
	if cs != (Set{.B}) { return 17 }
	return 42
}'

build_and_run swizzle_of_swizzle_assign 42 'package main
main :: proc() -> int {
	c := [3]int{0, 1, 2}
	if c.zyx.x != 2 { return 1 }
	c.zyx.x = 7
	if c[2] != 7 { return 2 }
	c.zyx.xy = {8, 9}
	if c[1] != 9 || c[2] != 8 { return 3 }
	s := #soa[2][3]int{}
	s[1] = {0, 1, 2}
	s[1].zyx.x = 5
	if s[1][2] != 5 { return 4 }
	return 42
}'

# A chained swizzle store over an #soa element composes the lane indices
# through every swizzle layer before scattering into the real leaf columns
# (`s[1].zyx.xy` writes base lanes {2, 1}, not {0, 1}).
build_and_run soa_chained_swizzle_store 42 'package main
SP :: struct { #soa_split pos: [3]int, id: int }
S :: struct { p: [3]int, q: int }
main :: proc() -> int {
	s := #soa[2][3]int{}
	s[1] = {0, 1, 2}
	s[1].zyx.xy = {8, 9}
	w := [3]int{0, 9, 8}
	if s[1] != w { return 1 }
	s2 := #soa[2][3]int{}
	s2[1] = {0, 1, 2}
	s2[1].zyx.yx = {9, 8}
	if s2[1] != w { return 2 }
	s3 := #soa[2][3]int{}
	s3[1] = {0, 1, 2}
	s3[1].zyx = {8, 9, 7}
	w3 := [3]int{7, 9, 8}
	if s3[1] != w3 { return 3 }
	s4 := #soa[2][3]int{}
	s4[1] = {0, 1, 2}
	s4[1].zyx.x = 7
	w4 := [3]int{0, 1, 7}
	if s4[1] != w4 { return 4 }
	s5 := #soa[2][4]int{}
	s5[1] = {0, 1, 2, 3}
	s5[1].wzyx.xy = {8, 9}
	w5 := [4]int{0, 1, 9, 8}
	if s5[1] != w5 { return 5 }
	s6 := #soa[2][4]int{}
	s6[1] = {0, 1, 2, 3}
	s6[1].wzyx.xz = {8, 9}
	w6 := [4]int{0, 9, 2, 8}
	if s6[1] != w6 { return 6 }
	s7 := #soa[2][3]int{}
	s7[1] = {0, 1, 2}
	i := 1
	s7[i].zyx.xy = {8, 9}
	if s7[1] != w { return 7 }
	s8 := #soa[2][3]int{}
	s8[1] = {0, 1, 2}
	s8[1].xz = {8, 9}
	w8 := [3]int{8, 1, 9}
	if s8[1] != w8 { return 8 }
	st := #soa[2]S{}
	st[1] = {{0, 1, 2}, 5}
	st[1].p.zyx.xy = {8, 9}
	wst := S{{0, 9, 8}, 5}
	if st[1] != wst { return 9 }
	sp := #soa[2]SP{}
	sp[1] = {{0, 1, 2}, 5}
	sp[1].pos.zyx.xy = {8, 9}
	wsp := SP{{0, 9, 8}, 5}
	if sp[1] != wsp { return 10 }
	sp[1].pos.xz = {8, 9}
	wsp2 := SP{{8, 9, 9}, 5}
	if sp[1] != wsp2 { return 11 }
	sp2 := #soa[2]SP{}
	sp2[1] = {{0, 1, 2}, 5}
	sp2[1].pos.xz = {8, 9}
	wsp3 := SP{{8, 1, 9}, 5}
	if sp2[1] != wsp3 { return 12 }
	return 42
}'

# A multi-assignment into #soa element swizzles has no single lvalue address:
# every lane is written into its real column (chained lanes, several targets on
# one element, split fields, a '#soa^' pointer, and a scalar broadcast from a
# multi-return call).
_SOA_MULTI_ASSIGN_SWIZZLE='package main
SP :: struct { #soa_split pos: [3]int, id: int }
f :: proc() -> ([2]int, int) { return {7, 8}, 9 }
main :: proc() -> int {
	s := #soa[2][3]int{}
	s[1] = {0, 1, 2}
	s[1].xy, s[1].zx = s[1].zx, s[1].xy
	w1 := [3]int{1, 0, 0}
	if s[1] != w1 { return 1 }
	s2 := #soa[2][3]int{}
	s2[1] = {0, 1, 2}
	s2[1].zyx.xy, s2[1].zyx.zx = s2[1].zyx.zx, s2[1].zyx.xy
	w2 := [3]int{2, 2, 1}
	if s2[1] != w2 { return 2 }
	s3 := #soa[2][3]int{}
	s3[1] = {0, 1, 2}
	i := 1
	s3[i].x, s3[i].y = 5, 6
	w3 := [3]int{5, 6, 2}
	if s3[1] != w3 { return 3 }
	sp := #soa[2]SP{}
	sp[1] = {{0, 1, 2}, 5}
	sp[1].pos.xy, sp[1].pos.zx = sp[1].pos.zx, sp[1].pos.xy
	w4 := SP{{1, 0, 0}, 5}
	if sp[1] != w4 { return 4 }
	p := &sp[1]
	p.pos.yx, p.pos.zx = p.pos.zx, p.pos.yx
	w5 := SP{{1, 0, 0}, 5}
	if sp[1] != w5 { return 5 }
	s4 := #soa[2][3]int{}
	s4[1] = {0, 1, 2}
	x: int
	s4[1].zx, x = f()
	w6 := [3]int{8, 1, 7}
	if s4[1] != w6 || x != 9 { return 6 }
	s5 := #soa[2][3]int{}
	s5[1] = {0, 1, 2}
	s5[1].yx, s5[1].zx = f()
	w7 := [3]int{9, 7, 9}
	if s5[1] != w7 { return 7 }
	return 42
}'
build_and_run soa_multi_assign_swizzle 42 "$_SOA_MULTI_ASSIGN_SWIZZLE"
build_and_run_ssa soa_multi_assign_swizzle_ssa 42 "$_SOA_MULTI_ASSIGN_SWIZZLE"

# Indexing a multi-lane swizzle with a runtime index indexes the swizzled
# intermediate array value, not the base storage: the lane map must be applied
# before the index (official test_soa_array_elem_swizzle). Chained swizzles
# compose first, and the range form iterates the swizzled lanes.
_SOA_SWIZZLE_RUNTIME_INDEX='package main
main :: proc() -> int {
	fixed: #soa[3][4]int
	fixed[1] = {1, 2, 3, 4}
	j := 1
	if fixed[1].wz[j] != 3 { return 1 }
	if fixed[1].yx[j] != 1 { return 2 }
	if fixed[1].xx[j] != 1 { return 3 }
	if fixed[1].wzyx[j] != 3 { return 4 }
	k := 0
	if fixed[1].wz[k] != 4 { return 5 }
	if fixed[1].wz.yx[j] != 4 { return 6 }
	if fixed[1].wz.yx[k] != 3 { return 7 }
	sum: int
	for c in fixed[1].wz { sum += c }
	if sum != 7 { return 8 }
	i := 1
	if fixed[i].wz[j] != 3 { return 9 }
	if fixed[i].wz[0] != 4 { return 10 }
	dyn := make(#soa[dynamic][4]int, 2)
	defer delete(dyn)
	dyn[0] = {10, 11, 12, 13}
	dyn[1] = {20, 21, 22, 23}
	if dyn[1].wz[j] != 22 { return 11 }
	if dyn[0].wz[j] != 12 { return 12 }
	sl := dyn[:]
	if sl[1].wz[j] != 22 { return 13 }
	p := &dyn[0]
	if p.wz[j] != 12 { return 14 }
	if p.wz[0] != 13 { return 15 }
	// A runtime element index on a direct swizzle store still scatters.
	dyn[i].wz = {30, 31}
	want := [4]int{20, 21, 31, 30}
	if dyn[1] != want { return 16 }
	return 42
}'
build_and_run soa_swizzle_runtime_index 42 "$_SOA_SWIZZLE_RUNTIME_INDEX"
build_and_run_ssa soa_swizzle_runtime_index_ssa 42 "$_SOA_SWIZZLE_RUNTIME_INDEX"

# A multi-lane swizzle is an intermediate array value: an indexed swizzle is
# not assignable and has no address (the reference rejects both).
expect_reject soa_swizzle_index_assign "Cannot assign to" 'package main
main :: proc() {
	s: #soa[2][4]int
	j := 1
	s[1].wz[j] = 5
}'
expect_reject soa_swizzle_index_assign_const "Cannot assign to" 'package main
main :: proc() {
	s: #soa[2][4]int
	s[1].wz[1] = 5
}'
expect_reject soa_swizzle_index_compound "Cannot assign to" 'package main
main :: proc() {
	s: #soa[2][4]int
	j := 1
	s[1].wz[j] += 5
}'
expect_reject soa_swizzle_index_addr "Cannot take the pointer address" 'package main
main :: proc() {
	s: #soa[2][4]int
	j := 1
	_ = &s[1].wz[j]
}'

# Slicing a multi-lane swizzle is rejected like the reference: the swizzle is
# an intermediate array value, not a place. A direct swizzle store is still a
# valid assignment target (see the swizzle store cases above).
expect_reject swizzle_slice_not_addressable "Cannot slice array 'a.xy\[0:1\]', value is not addressable" 'package main
main :: proc() {
	a := [4]int{1, 2, 3, 4}
	_ = a.xy[0:1]
}'
expect_reject soa_swizzle_slice_not_addressable "Cannot slice array 's\[1\].wz\[0:1\]', value is not addressable" 'package main
main :: proc() {
	s: #soa[2][4]int
	_ = s[1].wz[0:1]
}'

# A constant out-of-range swizzle index is a compile error, not a runtime trap:
# the range is the swizzled lane count (2), not the base array length.
expect_reject swizzle_index_oob_const "Index '2' is out of bounds range 0..<2, got 2" 'package main
main :: proc() {
	a := [4]int{1, 2, 3, 4}
	_ = a.xy[2]
}'
expect_reject swizzle_index_negative "Index '-1' cannot be a negative value, got -1" 'package main
main :: proc() {
	a := [4]int{1, 2, 3, 4}
	_ = a.xy[-1]
}'

# A runtime out-of-range swizzle index stays a runtime failure (the oracle
# traps too): only constant indices become compile errors.
expect_runtime_failure swizzle_index_runtime_oob "index out of bounds" 'package main
main :: proc() -> int {
	a := [4]int{1, 2, 3, 4}
	j := 2
	return a.xy[j]
}'

# Iterating a multi-lane swizzle iterates the intermediate array value: the
# lanes are materialized once (a body write to the base is not observed), and
# the loop variable is a value, so no address of the swizzle is taken.
_SWIZZLE_RANGE_ITER='package main
main :: proc() -> int {
	ll := [4]int{10, 20, 30, 40}
	sum := 0
	for l, i in ll.zyx {
		sum += l * (i + 1)
	}
	if sum != 100 { return 1 }
	arr := [4]int{1, 2, 3, 4}
	snap := 0
	for l, i in arr.yz {
		if i == 0 { arr[1] = 99; arr[2] = 77 }
		snap += l
	}
	if snap != 5 { return 2 }
	if arr[0] != 1 || arr[1] != 99 || arr[2] != 77 || arr[3] != 4 { return 3 }
	p := &ll
	pt := 0
	for l, i in p.yz { pt += l + i }
	if pt != 51 { return 4 }
	nested := 0
	for l, i in ll.zyx.yx { nested += l * (i + 1) }
	if nested != 80 { return 5 }
	return 42
}'
build_and_run swizzle_range_iter 42 "$_SWIZZLE_RANGE_ITER"
build_and_run_ssa swizzle_range_iter_ssa 42 "$_SWIZZLE_RANGE_ITER"

build_and_run cstring_range_switch 42 'package main
classify :: proc(text: cstring) -> int {
	switch text {
	case "0"..="9":
		return 1
	case:
		return 0
	}
}
main :: proc() -> int {
	if classify("3") != 1 { return 1 }
	if classify("a") != 0 { return 2 }
	if classify("") != 0 { return 3 }
	return 42
}'

build_and_run string16_tag_range_switch 42 'package main
s16 :: proc(text: string16) -> bool {
	switch text {
	case "0"..<"9":
		return true
	}
	return false
}
c16 :: proc(text: cstring16) -> bool {
	switch text {
	case cstring16("0")..<cstring16("9"):
		return true
	}
	return false
}
main :: proc() -> int {
	if !s16("3") { return 1 }
	if s16("9") { return 2 }
	if s16("a") { return 3 }
	if !c16("3") { return 4 }
	if c16("9") { return 5 }
	return 42
}'

build_and_run asm_width_view_operand 42 'package main
bump_view :: asm(a: u64) -> (r: u64) [ab: u8 = a] { add ab, 1; mov r, a }
main :: proc() -> int {
	if bump_view(0x1ff) != 0x100 { return 1 }
	if bump_view(0xff) != 0 { return 2 }
	return 42
}'

build_and_run anon_struct_poly_param 42 'package main
sum :: proc(s: struct{x: $T, y: T}) -> T { return s.x + s.y }
grid :: proc(s: struct{cell: $T, row: [3]T}) -> typeid { return T }
main :: proc() -> int {
	if sum(struct{x: int, y: int}{3, 4}) != 7 { return 1 }
	if grid(struct{cell: u8, row: [3]u8}{1, {2, 3, 4}}) != u8 { return 2 }
	return 42
}'

build_and_run brace_literal_from_poly_param 42 'package main
f :: proc(a: ^[dynamic]$E, e: E) { append(a, e) }
main :: proc() -> int {
	a: [dynamic][3]int
	f(&a, {1, 2, 3})
	if len(a) != 1 { return 1 }
	if a[0][0] != 1 || a[0][2] != 3 { return 2 }
	return 42
}'

build_and_run anon_union_poly_param 42 'package main
first :: proc(u: union{$T, int}) -> T { v, _ := u.(T); return v }
pair :: proc(u: union{$A, $B}) -> (typeid, typeid) { return A, B }
main :: proc() -> int {
	u: union{f32, int} = f32(2.5)
	if first(u) != 2.5 { return 1 }
	a, b := pair(u)
	if a != f32 || b != int { return 2 }
	return 42
}'

build_and_run poly_pointer_cross_kind 42 'package main
ptr_t :: proc(p: ^$T) -> typeid { return T }
mp_t :: proc(p: [^]$T) -> typeid { return T }
main :: proc() -> int {
	x: int
	arr: [4]int
	m: [^]int = &arr[0]
	if ptr_t(&x) != int { return 1 }
	if ptr_t(m) != int { return 2 }
	if mp_t(m) != int { return 3 }
	if mp_t(&x) != int { return 4 }
	return 42
}'

# `when` on a string polymorphic parameter: the specialization's string
# constant is a compile-time constant like an int or enum one.
build_and_run poly_when_string_const 42 'package main
f :: proc($s: string) -> int {
	when s == "a" { return 1 } else { return 2 }
}
main :: proc() -> int {
	if f("a") != 1 { return 1 }
	if f("b") != 2 { return 2 }
	return 42
}'

# A variadic parameter in a proc-type constraint binds the ELEMENT type:
# `..$A` against `proc(xs: ..int)` is A=int, not A=[]int.
build_and_run poly_proc_constraint_variadic_elem 42 'package main
one :: proc(p: $P/proc(..$A)) -> typeid { return A }
two :: proc(p: $P/proc($A, ..$B)) -> (typeid, typeid) { return A, B }
f1 :: proc(xs: ..int) {}
f2 :: proc(x: int, ys: ..f32) {}
main :: proc() -> int {
	if one(f1) != int { return 1 }
	a, b := two(f2)
	if a != int || b != f32 { return 2 }
	return 42
}'

build_and_run poly_untyped_literal_elem 42 'package main
elem :: proc(a: [3]$T) -> typeid { return T }
cnt  :: proc(a: [$N]int) -> int { return N }
main :: proc() -> int {
	if elem({1, 2, 3}) != int { return 1 }
	if cnt({10, 20, 30, 40}) != 4 { return 2 }
	v := 7
	if cnt({v, v}) != 2 { return 3 }
	return 42
}'

build_and_run poly_float_brace_elem 42 'package main
elem :: proc(s: []$T) -> typeid { return T }
cnt  :: proc(a: [$N]$T) -> (int, typeid) { return N, T }
main :: proc() -> int {
	if elem({1, 2, 3}) != int { return 1 }
	if elem({1.5, 2.5}) != f64 { return 2 }
	n, t := cnt({1, 2, 3})
	if n != 3 || t != int { return 3 }
	n2, t2 := cnt({1.5, 2.5})
	if n2 != 2 || t2 != f64 { return 4 }
	return 42
}'

build_and_run poly_deferred_ternary_arg 42 'package main
push :: proc(a: ^[dynamic]$E, e: E) { append(a, e) }
main :: proc() -> int {
	a: [dynamic][2]int
	c := true
	push(&a, c ? {1, 2} : {3, 4})
	push(&a, {5, 6} if !c else {7, 8})
	push(&a, c ? {1, 1} : (c ? {2, 2} : {3, 3}))
	if len(a) != 3 { return 1 }
	w0 := [2]int{1, 2}
	if a[0] != w0 { return 2 }
	w1 := [2]int{7, 8}
	if a[1] != w1 { return 3 }
	w2 := [2]int{1, 1}
	if a[2] != w2 { return 4 }
	f: [dynamic][2]f64
	push(&f, c ? {1.5, 2.5} : {3.5, 4.5})
	if len(f) != 1 { return 5 }
	wf := [2]f64{1.5, 2.5}
	if f[0] != wf { return 6 }
	return 42
}'

build_and_run poly_mixed_const_params 42 'package main
Vec :: struct($N: int, $name: string, $signed: bool) { data: [N]int }
vname   :: proc(v: Vec($N, $name, $signed)) -> string { return name }
vn      :: proc(v: Vec($N, $name, $signed)) -> int    { return N }
vsigned :: proc(v: Vec($N, $name, $signed)) -> bool   { return signed }
main :: proc() -> int {
	v: Vec(3, "hello", true)
	if vname(v) != "hello" { return 1 }
	if vn(v) != 3 { return 2 }
	if !vsigned(v) { return 3 }
	w: Vec(3, "world", true)
	if typeid_of(type_of(v)) == typeid_of(type_of(w)) { return 4 }
	x: Vec(3, "hello", false)
	if typeid_of(type_of(v)) == typeid_of(type_of(x)) { return 5 }
	if vsigned(x) { return 6 }
	return 42
}'

build_and_run poly_append_group_untyped 42 'package main
main :: proc() -> int {
	a: [dynamic][3]int
	append(&a, {1, 2, 3})
	append(&a, {4, 5, 6}, {7, 8, 9})
	append(array = &a, arg = {10, 11, 12})
	if len(a) != 4 { return 1 }
	w0 := [3]int{1, 2, 3}
	if a[0] != w0 { return 2 }
	w3 := [3]int{10, 11, 12}
	if a[3] != w3 { return 3 }
	return 42
}'

build_and_run poly_deferred_selector_empty 42 'package main
DIR :: enum { N, E, S, W }
push :: proc(a: ^[dynamic]$E, e: E) { append(a, e) }
main :: proc() -> int {
	a: [dynamic]DIR
	c := false
	push(&a, .E)
	push(&a, c ? .N : .W)
	b: [dynamic][3]int
	push(&b, {})
	if a[0] != .E { return 1 }
	if a[1] != .W { return 2 }
	wz := [3]int{0, 0, 0}
	if b[0] != wz { return 3 }
	return 42
}'

build_and_run poly_matrix_local_const_len 42 'package main
minor_rows :: proc(m: matrix[$N, N]$T, row, column: int) -> int where N > 1 {
	K :: int(N-1)
	arr: matrix[K, K]T
	return len(arr[0]) * 10 + K
}
main :: proc() -> int {
	a := matrix[2,2]int{1, 2, 3, 4}
	b := matrix[4,4]int{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	if minor_rows(a, 0, 1) != 11 { return 1 }
	if minor_rows(b, 0, 1) != 33 { return 2 }
	return 42
}'

build_and_run poly_aggregate_const_param 42 'package main
Dim :: enum { C, F }
Dims :: [Dim]int
Arr2 :: [2][2]int
get_dims :: proc($dims: Dims) -> Dims { return dims }
get_arr2 :: proc($a: Arr2) -> Arr2 { return a }
main :: proc() -> int {
	d := get_dims(Dims{.C = 2, .F = 3})
	if d[.C] != 2 { return 1 }
	if d[.F] != 3 { return 2 }
	a := get_arr2(Arr2{{8, 1}, {2, 8}})
	if a[0][0] != 8 { return 3 }
	if a[1][1] != 8 { return 4 }
	return 42
}'

build_and_run build_context_odin_debug 42 'package main
main :: proc() -> int {
	x := 0
	when ODIN_DEBUG { x = 1 } else { x = 2 }
	if x != 2 { return 1 }
	when ODIN_NO_BOUNDS_CHECK { x = 0 }
	return 42
}'

build_and_run any_global_init 42 'package main
g: any = 1
s: any = "hi"
main :: proc() -> int {
	if v, ok := g.(int); !ok || v != 1 { return 1 }
	if v, ok := s.(string); !ok || v != "hi" { return 2 }
	return 42
}'

build_and_run union_global_broadcast_and_conversion 42 'package main
U :: union { [4]int, string }
S :: struct { u: U }
g := S{u = 1}
V :: union { string, int }
G := V(int(3))
main :: proc() -> int {
	av, aok := g.u.([4]int)
	if !aok || av[0] != 1 || av[3] != 1 { return 1 }
	bv, bok := G.(int)
	if !bok || bv != 3 { return 2 }
	return 42
}'

build_and_run poly_enumerated_array_arg 42 'package main
DIR :: enum { N, E, S, W }
first :: proc(a: [$N]$T) -> T { for v in a { return v }; z: T; return z }
main :: proc() -> int {
	ea: [DIR]int
	ea[.N] = 7
	if first(ea) != 7 { return 1 }
	if first([3]int{1, 2, 3}) != 1 { return 2 }
	return 42
}'

build_and_run fixed_cap_dynamic_of_union 42 'package main
A0 :: [dynamic; 8]int
A1 :: union { A0 }
A2 :: struct { elements: [dynamic; 8]A1 }
main :: proc() -> int {
	v := A2{elements = {A0{1}, A0{2}, A0{3}}}
	if len(v.elements) != 3 { return 1 }
	if v.elements[2].(A0)[0] != 3 { return 2 }
	y: [dynamic; 8]A1 = {A0{9}}
	if len(y) != 1 { return 3 }
	return 42
}'

build_and_run directive_procedures 42 'package main
#force_inline
top :: proc(x: int) -> int { return x + 1 }
inline2 :: #force_inline proc(x: int) -> int { return x + 2 }
Op :: #force_inline proc(int) -> int
main :: proc() -> int {
	nested :: #force_inline proc(x: int) -> int { return x + 3 }
	f: Op = inline2
	if top(38) + f(0) + nested(0) != 44 { return 1 }
	return 42
}'

build_and_run defer_statements 42 'package main
state := 0
bump :: proc() -> int {
	prev := state
	defer state = prev + 40
	state = 99
	return state
}
main :: proc() -> int {
	v := bump()
	if v != 99 { return 1 }
	if state != 40 { return 2 }
	return 42
}'

# Deferred statements run with the context captured at the defer statement:
# a later context.allocator switch in the same scope must not change what
# the deferred delete frees through (found via the OLS test suite, where
# every session test leaked its builtin-path clone).
build_and_run defer_context_capture 42 'package main
import "core:mem"
import "core:mem/virtual"
import "core:strings"
arena: virtual.Arena
setup_like :: proc() -> bool {
	s := strings.clone("0123456789012345678901234567890123456789012")
	defer delete(s)
	context.allocator = virtual.arena_allocator(&arena)
	return true
}
main :: proc() -> int {
	_ = virtual.arena_init_growing(&arena)
	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	defer mem.tracking_allocator_destroy(&ta)
	context.allocator = mem.tracking_allocator(&ta)
	if !setup_like() { return 1 }
	if len(ta.allocation_map) != 0 { return 2 }
	return 42
}'

build_and_run_ssa defer_context_capture 42 'package main
import "core:mem"
import "core:mem/virtual"
import "core:strings"
arena: virtual.Arena
setup_like :: proc() -> bool {
	s := strings.clone("0123456789012345678901234567890123456789012")
	defer delete(s)
	context.allocator = virtual.arena_allocator(&arena)
	return true
}
main :: proc() -> int {
	_ = virtual.arena_init_growing(&arena)
	ta: mem.Tracking_Allocator
	mem.tracking_allocator_init(&ta, context.allocator)
	defer mem.tracking_allocator_destroy(&ta)
	context.allocator = mem.tracking_allocator(&ta)
	if !setup_like() { return 1 }
	if len(ta.allocation_map) != 0 { return 2 }
	return 42
}'

# make(map, capacity) reserves the bucket block (make_map_cap): the map is
# non-nil afterwards and `fields == nil` guards after a make stay false,
# so builders that lazily create sub-maps do not reset them on re-entry.
build_and_run make_map_capacity_non_nil 42 'package main
Pkg :: struct { syms: map[string]int, doc: map[string]string }
get :: proc(m: ^map[string]Pkg, name: string) -> ^Pkg {
	pkg := &m[name]
	if pkg == nil || pkg.syms == nil {
		m[name] = {}
		pkg = &m[name]
		pkg.syms = make(map[string]int, 100)
		pkg.doc = make(map[string]string, 16)
	}
	return pkg
}
main :: proc() -> int {
	empty := make(map[string]int)
	if empty != nil { return 1 }
	sized := make(map[string]int, 16)
	if sized == nil { return 2 }
	outer := make(map[string]Pkg, 16)
	p1 := get(&outer, "x")
	p1.doc["d"] = "v"
	p1.syms["s"] = 1
	p2 := get(&outer, "x")
	if len(p2.doc) != 1 { return 3 }
	if len(p2.syms) != 1 { return 4 }
	delete(p2.syms)
	delete(p2.doc)
	delete(outer)
	return 42
}'

build_and_run_ssa make_map_capacity_non_nil 42 'package main
Pkg :: struct { syms: map[string]int, doc: map[string]string }
get :: proc(m: ^map[string]Pkg, name: string) -> ^Pkg {
	pkg := &m[name]
	if pkg == nil || pkg.syms == nil {
		m[name] = {}
		pkg = &m[name]
		pkg.syms = make(map[string]int, 100)
		pkg.doc = make(map[string]string, 16)
	}
	return pkg
}
main :: proc() -> int {
	empty := make(map[string]int)
	if empty != nil { return 1 }
	sized := make(map[string]int, 16)
	if sized == nil { return 2 }
	outer := make(map[string]Pkg, 16)
	p1 := get(&outer, "x")
	p1.doc["d"] = "v"
	p1.syms["s"] = 1
	p2 := get(&outer, "x")
	if len(p2.doc) != 1 { return 3 }
	if len(p2.syms) != 1 { return 4 }
	delete(p2.syms)
	delete(p2.doc)
	delete(outer)
	return 42
}'

# `**` expand_values unpacks a struct/array operand into its fields in
# multi-assignment, call arguments and returns.
build_and_run expand_values 42 'package main
Position :: struct { line, character: int }
Range :: struct { start, end: Position }
sum2 :: proc(a, b: Position) -> int { return a.line + a.character + b.line + b.character }
ret_expand :: proc(r: Range) -> (Position, Position) { return **r }
main :: proc() -> int {
	r := Range{{1, 2}, {3, 4}}
	if sum2(**r) != 10 { return 1 }
	a, b := **r
	if a.line != 1 || a.character != 2 || b.line != 3 || b.character != 4 { return 2 }
	arr := [2]Position{{5, 6}, {7, 8}}
	c, d := **arr
	if c.line != 5 || d.character != 8 { return 3 }
	if sum2(**arr) != 26 { return 4 }
	e, f := ret_expand(r)
	if e.line != 1 || f.line != 3 { return 5 }
	return 42
}'

build_and_run_ssa expand_values 42 'package main
Position :: struct { line, character: int }
Range :: struct { start, end: Position }
sum2 :: proc(a, b: Position) -> int { return a.line + a.character + b.line + b.character }
ret_expand :: proc(r: Range) -> (Position, Position) { return **r }
main :: proc() -> int {
	r := Range{{1, 2}, {3, 4}}
	if sum2(**r) != 10 { return 1 }
	a, b := **r
	if a.line != 1 || a.character != 2 || b.line != 3 || b.character != 4 { return 2 }
	arr := [2]Position{{5, 6}, {7, 8}}
	c, d := **arr
	if c.line != 5 || d.character != 8 { return 3 }
	if sum2(**arr) != 26 { return 4 }
	e, f := ret_expand(r)
	if e.line != 1 || f.line != 3 { return 5 }
	return 42
}'

expect_reject expand_values_single_value "expand_values" 'package main
P :: struct { x, y: int }
main :: proc() {
	p := P{1, 2}
	x := **p
	_ = x
}'

build_and_run min_max_builtins 42 'package main
main :: proc() -> int {
	if min(3, 1, 2) != 1 { return 1 }
	if max(3, 1, 2) != 3 { return 2 }
	if min(5) != 5 { return 3 }
	if max(-1, -5) != -1 { return 4 }
	if min(2.5, 1.5) != 1.5 { return 5 }
	if max(f32(1.5), f32(2.5)) != f32(2.5) { return 6 }
	buf := [4]u8{65, 66, 67, 68}
	s := string(buf[:2])
	if s != "AB" { return 7 }
	if min(10, 2) + max(10, 2) != 12 { return 8 }
	return 42
}'

# A min/max of constants is an untyped constant, exactly like a literal: it
# converts to the parameter type. align_of is an untyped int in the reference
# (base:builtin spells it `-> int`), so `max(64, align_of(T))` stays untyped
# and is accepted where a uintptr is expected. (uintptr is its own type, not
# u64, so this is not just a u64 coincidence.)
build_and_run min_max_const_converts 42 'package main
is_aligned :: proc(p: rawptr, align: uintptr) -> bool {
	return uintptr(p) % align == 0
}
generic_local :: proc($T: typeid) -> uintptr {
	@(align=max(64, align_of(T))) x: T
	if !is_aligned(&x, max(64, align_of(T))) { return 1 }
	return uintptr(&x)
}
f :: proc(a: uintptr) -> uintptr { return a }
main :: proc() -> int {
	if f(max(64, 8)) != 64 { return 1 }
	if f(min(200, 100)) != 100 { return 2 }
	if f(max(64, align_of(u8))) != 64 { return 3 }
	if f(max(align_of(u8), 64)) != 64 { return 4 }
	if generic_local(u8) % 64 != 0 { return 5 }
	x: int = 5
	if max(x, 8) != 8 { return 6 }
	return 42
}'

build_and_run cast_expressions 42 'package main
main :: proc() -> int {
	x := 10
	y := (x) - 3
	if y != 7 { return 1 }
	z := (i64)(x)
	if int(z) != 10 { return 2 }
	f := (f64)(x)
	if f != 10.0 { return 3 }
	p := &x
	q := (^int)(p)
	if q^ != 10 { return 4 }
	r := (u8)(300)
	if int(r) != 44 { return 5 }
	s := "hi"
	cs := (cstring)(s)
	if cs == nil { return 6 }
	return 42
}'

build_and_run transmute_forms 42 'package main
main :: proc() -> int {
	s := "AB"
	b := transmute([]byte)s
	if len(b) != 2 || b[0] != 65 { return 1 }
	s2 := transmute(string)b
	if s2 != "AB" { return 2 }
	return 42
}'

build_and_run if_expressions 42 'package main
main :: proc() -> int {
	x := 10
	y := x if x > 5 else 2
	if y != 10 { return 1 }
	z := x if x < 5 else 42
	if z != 42 { return 2 }
	return 42
}'

build_and_run logical_compound_assign 42 'package main
calls := 0
side :: proc() -> bool { calls += 1; return true }
main :: proc() -> int {
	b := true
	b &&= side()
	if calls != 1 { return 1 }
	b = false
	b &&= side()
	if calls != 1 { return 2 }
	if b { return 3 }
	b ||= side()
	if calls != 2 { return 4 }
	if !b { return 5 }
	b ||= side()
	if calls != 2 { return 6 }
	b = true
	b &&= false
	if b { return 7 }
	return 42
}'

build_and_run bitset_underlying 42 'package main
Flag :: enum u8 { A, B, C }
Flags :: distinct bit_set[Flag; u16]
main :: proc() -> int {
	s: Flags
	s += {.B}
	if !(Flag.B in s) { return 1 }
	if Flag.A in s { return 2 }
	if size_of(Flags) != 2 { return 3 }
	return 42
}'

build_and_run core_language_bits 42 'package main
τ :: 40
U64_MAX :: 1 << 64 - 1
UINT_MAX :: U64_MAX when size_of(uint) == 8 else 0
S :: struct { x: int `fmt:"v"`, y: string `name:"why"` }
main :: proc() -> int {
	if τ + 2 != 42 { return 1 }
	if U64_MAX <= 0 { return 2 }
	if UINT_MAX <= 0 { return 3 }
	s := `raw
string`
	if len(s) != 10 { return 4 }
	p: S
	p.x = τ
	if p.x != 40 { return 5 }
	return 42
}'

build_and_run proc_type_defaults_where 42 'package main
Hasher :: distinct proc "contextless" (data: rawptr, seed: uintptr = 0) -> uintptr
log2like :: proc(x: $T) -> int where x == x { return int(x) }
delete_dyn :: proc(array: $T/[dynamic]$E) -> int { return len(array) }
get_loc :: proc(loc := #caller_location) -> int { return int(loc.line) }
main :: proc() -> int {
	d: [dynamic]int
	append(&d, 1, 2, 3)
	if delete_dyn(d) != 3 { return 1 }
	if log2like(40) != 40 { return 2 }
	return 42
}'

build_and_run procedure_groups 42 'package main
sqrt_f64 :: proc(x: f64) -> f64 { return x }
sqrt_i32 :: proc(x: i32) -> i32 { return x }
sqrt :: proc{
	sqrt_f64,
	sqrt_i32,
}
main :: proc() -> int {
	if sqrt(2.5) != 2.5 { return 1 }
	if sqrt(i32(7)) != 7 { return 2 }
	return 42
}'

build_and_run keyed_array_literals 42 'package main
N :: 4
main :: proc() -> int {
	a := [4]int{0 = 1, 1 = 2, 3 = 99}
	if a[0] != 1 || a[1] != 2 || a[2] != 0 || a[3] != 99 { return 1 }
	b := [8]int{0..<2 = 7, 5..=6 = 9}
	if b[0] != 7 || b[1] != 7 || b[2] != 0 || b[5] != 9 || b[6] != 9 || b[7] != 0 { return 2 }
	c: [?]byte = {65, 66, 67}
	if len(c) != 3 || c[2] != 67 { return 3 }
	d := [N]int{10, 20, 30, 42}
	if d[3] != 42 { return 4 }
	return 42
}'

# Regression: a designator the parser cannot resolve (enum member, constant
# from a type position, ...) followed by a numeric one must not overwrite it;
# both designators apply and duplicates are diagnosed.
build_and_run keyed_array_symbolic_then_numeric 42 'package main
E :: enum { A, B, C }
K :: 1
main :: proc() -> int {
	a := [3]int{ E.B = 5, 0 = 7 }
	if a[0] != 7 || a[1] != 5 || a[2] != 0 { return 1 }
	b := [3]int{ 0 = 7, E.B = 5 }
	if b[0] != 7 || b[1] != 5 || b[2] != 0 { return 2 }
	c := [3]int{ E.B = 5, 2 = 7 }
	if c[0] != 0 || c[1] != 5 || c[2] != 7 { return 3 }
	d := [3]int{ 2 = 7, E.B = 5 }
	if d[0] != 0 || d[1] != 5 || d[2] != 7 { return 4 }
	e := [?]int{ E.B = 5, 0 = 7 }
	if len(e) != 2 || e[0] != 7 || e[1] != 5 { return 5 }
	f := [5]int{ E.B = 1, 2..<4 = 9 }
	if f[0] != 0 || f[1] != 1 || f[2] != 9 || f[3] != 9 || f[4] != 0 { return 6 }
	return 42
}'

build_and_run keyed_array_named_type_designators 42 'package main
Arr :: [5]int
K :: 1
E :: enum { A, B, C }
main :: proc() -> int {
	a := Arr{ E.B = 5, 0 = 7 }
	if a[0] != 7 || a[1] != 5 || a[2] != 0 { return 1 }
	b := Arr{ K = 5, 0 = 7 }
	if b[0] != 7 || b[1] != 5 { return 2 }
	c := Arr{ 0..<2 = 9 }
	if c[0] != 9 || c[1] != 9 || c[2] != 0 { return 3 }
	d := Arr{ 2 = 5, K = 2 }
	if d[1] != 2 || d[2] != 5 { return 4 }
	return 42
}'

build_and_run keyed_array_global_designators 42 'package main
K :: 3
E :: enum { A, B, C }
G :: [3]int{ E.B = 5, 0 = 7 }
H :: [4]int{ 2 = 5, K = 3, 1 = 7 }
I :: [5]int{ E.B = 1, 2..<4 = 9 }
main :: proc() -> int {
	if G[0] != 7 || G[1] != 5 || G[2] != 0 { return 1 }
	if H[0] != 0 || H[1] != 7 || H[2] != 5 || H[3] != 3 { return 2 }
	if I[0] != 0 || I[1] != 1 || I[2] != 9 || I[3] != 9 || I[4] != 0 { return 3 }
	return 42
}'

# Regression: `[?]T` infers its length from the designators (one past the
# highest index, range bounds included), not from the compacted element
# count, for global and local literals alike.
build_and_run inferred_array_len_ranges 42 'package main
G := [?]string{0..<10 = "a", 10..<20 = "b"}
H := [?]int{2 = 7, 5..<8 = 1}
main :: proc() -> int {
	if len(G) != 20 || G[0] != "a" || G[9] != "a" || G[10] != "b" || G[19] != "b" { return 1 }
	if len(H) != 8 || H[0] != 0 || H[2] != 7 || H[5] != 1 || H[7] != 1 { return 2 }
	l := [?]string{0..<10 = "a", 10..<20 = "b"}
	if len(l) != 20 || l[0] != "a" || l[10] != "b" { return 3 }
	m := [?]int{2 = 7, 5..<8 = 1}
	if len(m) != 8 || m[2] != 7 || m[7] != 1 { return 4 }
	return 42
}'

# Regression: symbolic numeric keys and enum keys extend the inferred `[?]T`
# length too, and later out-of-order designators do not shrink it.
build_and_run inferred_array_len_symbolic_keys 42 'package main
K :: 5
E :: enum { A, B, C }
G := [?]int{K = 1, 1..<3 = 2}
H := [?]int{E.A = 4, E.C = 6}
main :: proc() -> int {
	if len(G) != 6 || G[1] != 2 || G[2] != 2 || G[5] != 1 { return 1 }
	if len(H) != 3 || H[0] != 4 || H[2] != 6 { return 2 }
	l := [?]int{K = 1, 1..<3 = 2}
	if len(l) != 6 || l[5] != 1 { return 3 }
	o := [?]int{3 = 9, 0 = 1}
	if len(o) != 4 || o[0] != 1 || o[3] != 9 { return 4 }
	return 42
}'

expect_reject keyed_array_duplicate_symbolic "Duplicate field index 1" 'package main
K :: 1
main :: proc() {
	a := [3]int{ K = 5, 1 = 7 }
	_ = a
}'

expect_reject keyed_array_duplicate_numeric "Duplicate field index 1" 'package main
main :: proc() {
	a := [3]int{ 1 = 5, 1 = 7 }
	_ = a
}'

expect_reject keyed_array_duplicate_enum "Duplicate field index 1" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [3]int{ E.B = 5, 1 = 7 }
	_ = a
}'

expect_reject keyed_array_range_then_index "Duplicate field index 1" 'package main
main :: proc() {
	a := [3]int{ 0..<2 = 5, 1 = 7 }
	_ = a
}'

expect_reject keyed_array_overlapping_ranges "Overlapping field range index 1 ..< 2" 'package main
main :: proc() {
	a := [3]int{ 0..<2 = 5, 1..<3 = 7 }
	_ = a
}'

expect_reject keyed_array_range_overlaps_index "Overlapping field range index 0 ..< 1" 'package main
main :: proc() {
	a := [3]int{ 0 = 5, 0..<2 = 7 }
	_ = a
}'

expect_reject keyed_array_named_duplicate "Duplicate field index 0" 'package main
Arr :: [3]int
main :: proc() {
	a := Arr{ 0 = 1, 0 = 2 }
	_ = a
}'

expect_reject keyed_array_global_duplicate "Duplicate field index 1" 'package main
K :: 1
G :: [3]int{ K = 5, K = 7 }
main :: proc() {
	_ = G
}'

expect_reject keyed_array_designator_out_of_bounds "Index 3 is out of bounds (0..<3)" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [3]int{ E.B = 5, 3 = 7 }
	_ = a
}'

expect_reject keyed_array_numeric_out_of_bounds "Index 5 is out of bounds (0..<4) for array literal" 'package main
main :: proc() {
	a := [4]int{ 5 = 1 }
	_ = a
}'

expect_reject keyed_array_implicit_len_duplicate "Duplicate field index 0 for array literal" 'package main
main :: proc() {
	a := [?]int{ 0 = 1, 0 = 2 }
	_ = a
}'

# Enum-keyed array literals report the designator as written (not the resolved
# storage slot) and bound it by the enum's first/last member names, matching
# the reference compiler.
expect_reject keyed_array_enum_duplicate ":4:24: error: Duplicate field index .A for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, .A = 2 }
	_ = a
}'

expect_reject keyed_array_enum_duplicate_qualified "Duplicate field index E.A for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, E.A = 2 }
	_ = a
}'

expect_reject keyed_array_enum_duplicate_cast "Duplicate field index E(0) for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, E(0) = 2 }
	_ = a
}'

expect_reject keyed_array_enum_out_of_bounds ":4:23: error: Index E(42) is out of bounds (A .. C) for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, E(42) = 2 }
	_ = a
}'

expect_reject keyed_array_enum_range_overlap "Overlapping field range index .A ..= .C for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A ..= .B = 1, .A ..= .C = 2 }
	_ = a
}'

expect_reject keyed_array_enum_range_out_of_bounds "Index E(42) is out of bounds (A .. C) for enumerated array literal" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A ..= E(42) = 1 }
	_ = a
}'

expect_reject keyed_array_enum_numeric_key "Expected a constant enum of type 'E' as an array field" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, 0 = 2 }
	_ = a
}'

expect_reject keyed_array_enum_missing_cases "Unhandled enumerated array cases:" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1 }
	_ = a
}'

expect_reject keyed_array_enum_missing_case "Unhandled enumerated array case: C" 'package main
E :: enum { A, B, C }
main :: proc() {
	a := [E]int{ .A = 1, .B = 2 }
	_ = a
}'

expect_reject keyed_array_implicit_selector_without_type "Cannot determine type for implicit selector expression '.A'" 'package main
main :: proc() {
	a := [3]int{ .A = 1 }
	_ = a
}'

build_and_run keyed_array_enum_partial_and_ranges 42 'package main
E :: enum { A, B, C }
main :: proc() -> int {
	x := #partial [E]int{ .B = 5 }
	if x[.A] != 0 || x[.B] != 5 { return 1 }
	y := [E]int{ .A ..= .C = 7 }
	if y[.A] != 7 || y[.C] != 7 { return 2 }
	return 42
}'

build_and_run dollar_type_params 42 'package main
make_new :: proc($T: typeid, v: T) -> T { return v }
len_of :: proc($T: typeid, arr: []T) -> int { return len(arr) }
main :: proc() -> int {
	if make_new(i32(40)) + 2 != 42 { return 1 }
	a := [3]int{1, 2, 3}
	if len_of(a[:]) != 3 { return 2 }
	return 42
}'

build_and_run not_in_operator 42 'package main
main :: proc() -> int {
	s: bit_set[0..<8]
	s += {1}
	if 2 not_in s { } else { return 1 }
	if 1 not_in s { return 2 }
	if (5 not_in s) && (1 in s) { } else { return 3 }
	return 42
}'

build_and_run const_expr_array_length 42 'package main
MAX_ASCII :: 3
main :: proc() -> int {
	t := [MAX_ASCII + 1]u16{1, 2, 3, 4}
	if len(t) != 4 { return 1 }
	return 42
}'

build_and_run anonymous_types 42 'package main
S :: struct {
	layout: enum u8 { Column_Major, Row_Major },
	err: struct { code: int, msg: string },
	x: int,
}
main :: proc() -> int {
	s: S
	s.layout = .Row_Major
	s.err.code = 40
	s.err.msg = "hi"
	s.x = 2
	if int(s.layout) != 1 { return 1 }
	if s.err.code + s.x != 42 { return 2 }
	if s.err.msg != "hi" { return 3 }
	return 42
}'

build_and_run anonymous_unions_brace_literals 42 'package main
main :: proc() -> int {
	u: union { int, string }
	u = 40
	if u.(int) != 40 { return 1 }
	s: struct { x: int, y: int }
	s = {x = 40, y = 2}
	if s.x + s.y != 42 { return 2 }
	return 42
}'

build_and_run switch_range_cases 42 'package main
classify :: proc(r: int) -> int {
	switch r {
	case 48..=57:
		return 1
	case 97..<122:
		return 2
	case 65:
		return 3
	case:
		return 0
	}
}
main :: proc() -> int {
	if classify(53) != 1 { return 1 }
	if classify(98) != 2 { return 2 }
	if classify(122) != 0 { return 3 }
	if classify(65) != 3 { return 4 }
	if classify(33) != 0 { return 5 }
	return 42
}'

build_and_run labeled_if_break 42 'package main
main :: proc() -> int {
	x := 0
	exponent: if true {
		x = 40
		if x == 40 {
			break exponent
		}
		x = 0
	}
	x += 2
	if x != 42 { return 1 }
	return 42
}'

build_and_run symbolic_array_keys 42 'package main
E :: enum int { A = 3, B = 7 }
tbl := [16]int{
	E2.EB = 0,
	E.A = 40,
	E.B = 2,
}
E2 :: enum int { EB = 0 }
main :: proc() -> int {
	if tbl[E.A] != 40 { return 1 }
	if tbl[E.B] != 2 { return 2 }
	a := [8]int{E.A = 42}
	if a[3] != 42 { return 3 }
	return 42
}'

build_and_run generic_unions_ref_loops 42 'package main
Maybe :: union($T: typeid) { T, nil }
main :: proc() -> int {
	m: Maybe(int)
	m = 40
	if m.(int) != 40 { return 1 }
	s: Maybe(string)
	s = "hi"
	if s.(string) != "hi" { return 2 }
	arr := [3]int{10, 20, 12}
	for &v in arr {
		v += 1
	}
	if arr[0] + arr[1] + arr[2] != 45 { return 3 }
	d: [dynamic]int
	append(&d, 1, 2)
	m2 := make(map[int]int)
	m2[1] = 5
	for _, &val in m2 {
		val += 37
	}
	if m2[1] != 42 { return 4 }
	return 42
}'

build_and_run top_level_when_config 42 'package main
when ODIN_ARCH == .amd64 {
	arch_val :: 40
} else {
	arch_val :: 0
}
when !ODIN_NO_RTTI {
	with_rtti :: 2
} else {
	with_rtti :: 0
}
FAST :: #config(STRCONV_FAST_FLOAT, true)
main :: proc() -> int {
	if arch_val + with_rtti != 42 { return 1 }
	if !FAST { return 2 }
	return 42
}'

build_and_run modulo_operator 42 'package main
main :: proc() -> int {
	if (7 %% 3) != 1 { return 1 }
	if (-7 %% 3) != 2 { return 2 }
	if (7 %% -3) != -2 { return 3 }
	if (-7 %% -3) != -1 { return 4 }
	x := 17
	x %%= 5
	if x != 2 { return 5 }
	y := -7.5 %% 2.0
	if y != 0.5 { return 6 }
	z := 7.5 %% -2.0
	if z != -0.5 { return 7 }
	return 42
}'

build_and_run make_slice_intrinsic 42 'package main
main :: proc() -> int {
	s, err := make_slice([]int, 3)
	if err != nil { return 1 }
	if len(s) != 3 || s[1] != 0 { return 2 }
	s[1] = 42
	if s[1] != 42 { return 3 }
	s2, err2 := make_slice([]byte, len = 2, allocator = nil)
	if err2 != nil { return 4 }
	if len(s2) != 2 { return 5 }
	return 42
}'

build_and_run type_constraints_slice_literals 42 'package main
wrap :: proc($T: typeid/[]$E, v: T) -> int { return len(v) }
sumdiff :: proc(#any_int a, #any_int b) -> int { return a + b }
main :: proc() -> int {
	if wrap([]byte{65, 66}) != 2 { return 1 }
	if sumdiff(20, 22) != 42 { return 2 }
	arr := [4]byte{1, 2, 3, 4}
	if size_of(arr[0]) != 1 { return 3 }
	if size_of(int) != 8 { return 4 }
	return 42
}'

build_and_run unnamed_params_autocast 42 'package main
Bits :: enum int { A = 1, B = 2 }
getb :: proc(s: bit_set[Bits]) -> int { return 42 }
main :: proc() -> int {
	s: bit_set[Bits]
	s += {.A}
	if getb(s) != 42 { return 1 }
	src := "x"
	if size_of(src[0]) != 1 { return 2 }
	return 42
}'

build_and_run reverse_loops_typeof 42 'package main
CTX :: struct { x: int }
get_ctx_type :: proc() -> typeid { return type_of(context) }
main :: proc() -> int {
	if get_ctx_type() != typeid_of(CTX) && get_ctx_type() == typeid_of(int) { return 1 }
	arr := [4]int{10, 20, 30, 42}
	sum := 0
	rev: #reverse for v in arr {
		sum += v
		if sum == 42 { break rev }
	}
	if sum != 42 { return 2 }
	return 42
}'

build_and_run bitfield_bitset_const_type_alias 42 'package main
Sort_Kind :: enum { Less, Ordered, Ordered_Reverse, Less_Reverse_Constant }
HODGEPODGE_ORDERED_KINDS :: bit_set[Sort_Kind]{.Ordered, .Ordered_Reverse}
BitF :: struct {
	_: u32,
	using _: bit_field u32 {
		_: u32 | 16,
		disposition: u32 | 8,
		type: u32 | 8,
	},
}

Pt :: ^int
get_errno :: proc() -> int {
	foreign libc {
		__errno_probe :: proc() -> ^int ---
	}
	return 42
}
main :: proc() -> int {
	if !(Sort_Kind.Ordered in HODGEPODGE_ORDERED_KINDS) { return 1 }
	f: BitF
	f.disposition = 3
	f.type = 5
	if f.disposition != 3 { return 2 }
	if f.type != 5 { return 3 }
	p: Pt
	_ = p
	if get_errno() != 42 { return 4 }
	return 42
}'

build_and_run bitfield_uninitialized_foreign_vars 42 'package main
BF :: bit_field i32 {
	lo: u16 | 16,
	hi: u16 | 16,
}
foreign libc {
	ext_var: int,
	ext_fn :: proc() -> int ---
}
main :: proc() -> int {
	spike_ranks, kept_ranks: [3]int = ---, ---
	_ = spike_ranks
	_ = kept_ranks
	b: BF
	b.lo = 7
	b.hi = 9
	if b.lo != 7 { return 1 }
	if b.hi != 9 { return 2 }
	x: int = ---
	if x != 0 { return 3 }
	ext_var = 5
	if ext_var != 5 { return 4 }
	return 42
}'

build_and_run inline_asm_div 42 'package main
udiv :: asm(u1, u0, v: u64) -> (q, r: u64) [
	u0 -> q = %rax,
	u1 -> r = %rdx,
] {
	div v
}
main :: proc() -> int {
	q, r := udiv(1, 0, 2)
	if q == 0x8000000000000000 { } else { return 10 }
	if r == 0 { } else { return 11 }
	q2, r2 := udiv(0, 100, 7)
	if q2 == 14 { } else { return 12 }
	if r2 == 2 { } else { return 13 }
	return 42
}'

build_and_run inline_asm_registers 42 'package main
sum_to :: asm(n: u64) -> (r: u64) [n = %rcx, r = %rax] {
	xor r, r
	test n, n
	jz .done
.loop:
	add r, n
	dec n
	jnz .loop
.done:
}
double :: asm(n: u64) -> (r: u64) [n -> r] {
	add r, r
}
scratch_view :: asm(a, b: u64) -> (r: u64) [a = %rax, b = %rcx, s: u64, sd: u32 = s, r = %rdx] {
	xor sd, sd
	mov s, a
	add s, b
	mov r, s
}
store_off :: asm(p: ^u64, v: u64) [p = %rdi, v = %rax] {
	mov [p + 8], v
}
load_at :: asm(p: [^]u64, i: int) -> (r: u64) [p = %rdi, i = %rcx, r = %rax] {
	mov r, [p + i*8]
}
main :: proc() -> int {
	if sum_to(5) != 15 { return 1 }
	if double(21) != 42 { return 2 }
	if scratch_view(20, 22) != 42 { return 3 }
	pair := [2]u64{0, 0}
	store_off(raw_data(pair[:]), 7)
	if pair[1] != 7 { return 4 }
	if load_at(raw_data(pair[:]), 1) != 7 { return 5 }
	return 42
}'

build_and_run inline_asm_rdtsc_cpuid 42 'package main
stamp :: asm() -> (lo, hi: u64) [lo = %rax, hi = %rdx] {
	rdtsc
}
cpu :: asm(leaf: u32) -> (a, b, c, d: u32) [
	leaf = %eax, a = %eax, b = %ebx, c = %ecx, d = %edx,
] {
	cpuid
}
main :: proc() -> int {
	lo, hi := stamp()
	if lo == 0 && hi == 0 { return 1 }
	a, b, c, d := cpu(0)
	if a == 0 { return 2 }
	vendor := [3]u32{b, d, c}
	for word in vendor {
		if word == 0 { return 3 }
		for shift in 0 ..< 4 {
			ch := u8(word >> (8 * u32(shift)))
			if ch < 0x20 || ch > 0x7E { return 4 }
		}
	}
	return 42
}'

build_and_run_output inline_asm_syscall_write 42 "hi" 'package main
write :: asm(fd, buf: u64, n: u64) -> (r: u64) [
	fd = %rdi, buf = %rsi, n = %rdx, r = %rax,
] {
	mov %rax, 1
	syscall
}
main :: proc() -> int {
	msg := "hi\n"
	if write(1, u64(uintptr(raw_data(msg))), u64(len(msg))) != 3 { return 1 }
	return 42
}'

build_and_run inline_asm_atomics 42 'package main
fetch_add :: asm(p: ^u64, v: u64) -> (old: u64) [p = %rdi, v = %rax, old = %rax] {
	lock xadd [p], v
}
cas :: asm(p: ^u64, old, new: u64) -> (prev: u64) [
	p = %rdi, old = %rax, new = %rcx, prev = %rax,
] {
	lock cmpxchg [p], new
}
main :: proc() -> int {
	x: u64 = 0
	if fetch_add(&x, 5) != 0 || x != 5 { return 1 }
	if fetch_add(&x, 3) != 5 || x != 8 { return 2 }
	if cas(&x, 8, 11) != 8 || x != 11 { return 3 }
	if cas(&x, 8, 12) != 11 || x != 11 { return 4 }
	return 42
}'

build_and_run simd_intrinsics_atomics 42 'package main
main :: proc() -> int {
    a := #simd[4]i32{1,2,3,4}
    b := #simd[4]i32{10,20,30,40}
    s := simd_add(a, b)
    if simd_extract(s, 0) != 11 || simd_extract(s, 3) != 44 { return 1 }
    if simd_reduce_add(s) != 110 { return 2 }
    m := simd_extract_lsbs(#simd[4]u8{1,0,1,1})
    if !(0 in m) || (1 in m) || !(2 in m) || !(3 in m) { return 3 }
    idx := simd_indices(#simd[4]i32)
    if simd_extract(idx, 2) != 2 { return 4 }
    sel := simd_select(#simd[4]bool{true,false,true,false}, a, b)
    if simd_extract(sel, 0) != 1 || simd_extract(sel, 1) != 20 { return 5 }
    sw := simd_runtime_swizzle(a, #simd[4]i32{3,2,1,0})
    if simd_extract(sw, 0) != 4 || simd_extract(sw, 3) != 1 { return 6 }
    x: int = 40
    if atomic_add(&x, 2) != 40 || x != 42 { return 7 }
    unaligned_store(cast(rawptr)&x, 42)
    if unaligned_load(cast(^int)&x) != 42 { return 8 }
    y: int = 5
    if atomic_exchange(&y, 100) != 5 || y != 100 { return 9 }
    atomic_store(&y, 77)
    if atomic_load(&y) != 77 { return 10 }
    if atomic_sub(&y, 7) != 77 || y != 70 { return 11 }
    return 42
}'

build_and_run frontier_batch1 42 'package main
Errno :: enum i32 { NONE = 0, EPERM = 1 }
eu3 :: proc "contextless" (ret: $P, $T: typeid, $U: typeid) -> (T, Errno) {
    if ret < 0 { default_value: T; return default_value, Errno(-ret) }
    return T(transmute(U)ret), Errno(.NONE)
}
Lvl :: enum { SOCKET = 28, TCP = 1, UDP = 17 }
LvlSock :: distinct Lvl
SOL_SOCKET :: LvlSock(.SOCKET)
Flags :: bit_set[enum { A, B, C }; u32]
check_when :: proc(x: int) -> int {
    when size_of(int) == 8 {
        ret := x + 1
    } else {
        ret := x
    }
    return ret
}
sigmask :: proc(sig: i32) -> uint { return 1 << ((cast(uint)sig - 1) % (8*size_of(uint))) }
elem_sizeof :: proc(val: $T) -> int
where type_is_pointer(T)
{
    return size_of(type_elem_type(T))
}
main :: proc() -> int {
    if check_when(41) != 42 { return 1 }
    if sigmask(3) != 4 { return 2 }
    f: Flags = {.A}
    if f > {} { } else { return 3 }
    if SOL_SOCKET != LvlSock(.SOCKET) { return 4 }
    ret: i64 = 42
    v, err := eu3(ret, i64, i64)
    if err != .NONE || v != 42 { return 5 }
    x: i32 = 1
    if elem_sizeof(&x) != 4 { return 6 }
    p := rawptr(nil)
    q := cast(^int)nil
    if p != nil || q != nil { return 7 }
    return 42
}'

build_and_run where_alias_intrinsics 42 'package main
import "base:intrinsics"
IS_ARRAY :: intrinsics.type_is_array
IS_FLOAT :: intrinsics.type_is_float
IS_FLOAT_CHAIN :: IS_FLOAT
ELEM_TYPE :: intrinsics.type_elem_type

scalar_dot :: proc(a, b: $T) -> T where IS_FLOAT(T), !IS_ARRAY(T) { return a * b }
vector_dot :: proc(a, b: $T/[$N]$E) -> E where IS_FLOAT_CHAIN(E) {
	c: E
	for i in 0 ..< N { c += a[i] * b[i] }
	return c
}
dot :: proc{scalar_dot, vector_dot}

elem_is_float :: proc(x: $T) -> bool {
	when IS_FLOAT(ELEM_TYPE(T)) { return true }
	return false
}
describe :: proc(x: $T) -> int {
	when IS_ARRAY(T) { return 1 } else when IS_FLOAT_CHAIN(T) { return 2 } else { return 3 }
}
main :: proc() -> int {
	v := [3]f32{1, 2, 3}
	if dot(v, v) != 14 { return 1 }
	if dot(f32(2), f32(3)) != 6 { return 2 }
	if !elem_is_float(v) || !elem_is_float(f32(0)) || elem_is_float([3]int{}) { return 3 }
	if describe(v) != 1 || describe(f32(0)) != 2 || describe(1) != 3 { return 4 }
	return 42
}'

expect_reject where_alias_reject "cannot infer polymorphic" 'package main
import "base:intrinsics"
IS_FLOAT :: intrinsics.type_is_float
only_float :: proc(x: $T) -> int where IS_FLOAT(T) { return 0 }
main :: proc() -> int { return only_float(1) }'

# A type parameter cannot carry a default value (a value parameter can).
expect_reject poly_type_param_default "A type parameter may not have a default value" 'package main
Pair :: struct($T: typeid = int) { a: T }
main :: proc() {}'

# A written $Name in a return type is rejected at declaration time, even for
# an uninstantiated template or a name the parameter list declared: the
# return must use the bare parameter name.
expect_reject poly_return_dollar_unused "Undeclared polymorphic parameter 'T' in return type" 'package main
bad :: proc(x: $T) -> $T { return x }
main :: proc() {}'

expect_reject poly_return_dollar_named "Undeclared polymorphic parameter 'T' in return type" 'package main
bad :: proc(x: $T) -> (y: $T) { y = x }
main :: proc() {}'

expect_reject poly_return_dollar_other "Undeclared polymorphic parameter 'U' in return type" 'package main
bad :: proc($T: typeid, x: T) -> $U { return x }
main :: proc() {}'

expect_reject poly_return_dollar_inst "Undeclared polymorphic parameter 'T' in return type" 'package main
f :: proc(x: $T) -> $T { return x }
main :: proc() { _ = f(1) }'

expect_reject poly_return_dollar_explicit "Undeclared polymorphic parameter 'T' in return type" 'package main
bad :: proc($T: typeid, x: T) -> $T { return x }
main :: proc() { _ = bad(int, 1) }'

# The correctly declared forms keep working: bare names in the return type
# and a $T used only for parameters. A nested literal must also use the bare
# enclosing parameter name in its return type: writing `$T` there is rejected
# when the enclosing template instantiates.
build_and_run poly_return_bare_name 42 'package main
bad :: proc($T: typeid, x: T) -> T { return x }
main :: proc() -> int { return bad(int, 42) }'

build_and_run poly_return_param_only 42 'package main
bad :: proc(x: $T) -> int { _ = x; return 42 }
main :: proc() -> int { return bad(1) }'

expect_reject poly_return_nested_enclosing "is not a type" 'package main
outer :: proc($T: typeid, x: T) -> T {
	inner := proc(y: T) -> $T { return y }
	return inner(x)
}
main :: proc() { _ = outer(int, 42) }'

build_and_run overflow_intrinsics 42 'package main
main :: proc() -> int {
    a: i32 = 2000000000
    r, ov := overflow_add(a, a)
    if !ov { return 1 }
    _ = r
    x: u8 = 200
    r2, ov2 := overflow_add(x, x)
    if !ov2 { return 2 }
    if r2 != 144 { return 3 }
    y: i64 = 40
    r3, ov3 := overflow_add(y, i64(2))
    if ov3 || r3 != 42 { return 4 }
    r4, ov4 := overflow_mul(i32(100000), i32(100000))
    if !ov4 { return 5 }
    _ = r4
    r5, ov5 := overflow_sub(i32(-2000000000), i32(1000000000))
    if !ov5 { return 6 }
    _ = r5
    if max(u8) != 255 { return 7 }
    if min(i32) != -2147483648 { return 8 }
    return 42
}'

build_and_run fallthrough_stmt 42 'package main
f :: proc(x: int) -> int {
	switch x {
	case 1:
		fallthrough
	case 2:
		return 42
	case:
		return 0
	}
}
main :: proc() -> int {
	if f(1) != 42 { return 1 }
	if f(2) != 42 { return 2 }
	if f(3) != 0 { return 3 }
	return 42
}'

build_and_run static_local 42 'package main
counter :: proc() -> int {
	@(static) n: int
	n += 1
	return n
}
main :: proc() -> int {
	if counter() != 1 { return 1 }
	if counter() != 2 { return 2 }
	if counter() != 3 { return 3 }
	return 42
}'

# A proc literal inside an aggregate constant cannot live in the const byte
# image (its value is a relocatable proc address): the use site re-checks the
# declaration expression instead of decoding a stale integer.
build_and_run proc_in_aggregate_const 42 'package main
H :: [1]proc() -> int{
	proc() -> int {
		return 7
	},
}
S :: struct { f: proc() -> int }
K :: S{
	proc() -> int {
		return 35
	},
}
main :: proc() -> int {
	h := H
	s := K
	return h[0]() + s.f()
}'

# A global initialized from such a constant must emit the relocations too:
# the constant's byte image only holds placeholder integers.
build_and_run global_from_proc_const 42 'package main
H :: [1]proc() -> int{
	proc() -> int {
		return 7
	},
}
g: [1]proc() -> int = H
main :: proc() -> int {
	return g[0]() + 35
}'

build_and_run global_from_string_const 42 'package main
S :: struct { s: string, n: int }
X :: S{"hi", 40}
g: S = X
main :: proc() -> int {
	if g.s != "hi" { return 1 }
	return g.n + 2
}'

# A slice constant used as a global initializer materializes its backing array
# as an anonymous global - a fresh copy per reference, like the oracle.
build_and_run global_from_slice_const 42 'package main
SI :: []int{1, 2, 3}
g1: []int = SI
g2: []int = SI
main :: proc() -> int {
	if len(g1) != 3 || len(g2) != 3 { return 1 }
	g1[0] = 9
	if g2[0] != 1 { return 2 }
	s := SI
	if s[0] != 1 { return 3 }
	if g1[1] + g2[1] + s[1] != 6 { return 4 }
	return 42
}'

build_and_run global_from_slice_const_elems 42 'package main
SS :: []string{"a", "b"}
SP :: []proc() -> int{
	proc() -> int { return 3 },
	proc() -> int { return 4 },
}
gs: []string = SS
gp: []proc() -> int = SP
main :: proc() -> int {
	if len(gs) != 2 || gs[0] != "a" || gs[1] != "b" { return 1 }
	if len(gp) != 2 { return 2 }
	return gp[0]() + gp[1]() + 35
}'

# A slice literal nested in a runtime-initialized global (a map literal) must
# keep its backing array: the global-init procedure runs once and returns, so
# the array cannot live on its frame.
build_and_run global_map_slice_value_lifetime 42 '#+feature dynamic-literals
package main
M: map[string][]string = {
	"ff" = []string{"fmt"},
}
main :: proc() -> int {
	v, ok := M["ff"]
	if !ok || len(v) != 1 { return 1 }
	if v[0] != "fmt" { return 2 }
	return 42
}'

build_and_run for_iter_init 42 'package main
main :: proc() -> int {
	total := 0
	for j := 1; v in []int{10, 20, 12} {
		if j != 1 { return 2 }
		total += v
	}
	if total != 42 { return 1 }
	return 42
}'

# for &v in <collection> is a reference binding: v has the ELEMENT type and
# aliases the element storage, so v = x and v.field = x write through, &v is
# the element address, and reads see the current element (a defer reads it
# after the body's writes). Both backends consume the same checked tree.
for_ref_binding_src='package main
V :: struct { x, y: int }
inc :: proc(p: ^int) { p^ += 1 }
main :: proc() -> int {
	a := [3]int{1, 2, 3}
	for &v, i in a {
		if typeid_of(type_of(v)) != typeid_of(int) { return 1 }
		if &v != &a[i] { return 2 }
		v = v * 10
	}
	if a != ([3]int{10, 20, 30}) { return 3 }

	s := []int{1, 2, 3}
	for &v in s {
		if typeid_of(type_of(v)) != typeid_of(int) { return 4 }
		v = v + 1
	}
	if s[0] != 2 || s[1] != 3 || s[2] != 4 { return 5 }

	d := make([dynamic]int, 3)
	defer delete(d)
	d[0] = 1; d[1] = 2; d[2] = 3
	for &v in d {
		if typeid_of(type_of(v)) != typeid_of(int) { return 6 }
		v = v * 2
	}
	if d[0] != 2 || d[1] != 4 || d[2] != 6 { return 7 }

	vs := []V{{1, 2}, {3, 4}}
	for &v in vs {
		if typeid_of(type_of(v)) != typeid_of(V) { return 8 }
		v.x = v.x * 10
	}
	if vs[0].x != 10 || vs[1].x != 30 { return 9 }
	for &v in vs {
		v = V{7, 8}
	}
	if vs[0] != (V{7, 8}) || vs[1] != (V{7, 8}) { return 10 }

	nums := [2]int{5, 6}
	ps := []^int{&nums[0], &nums[1]}
	for &p in ps {
		if typeid_of(type_of(p)) != typeid_of(^int) { return 11 }
		p = nil
	}
	if ps[0] != nil || ps[1] != nil { return 12 }

	addr: ^int
	b := [3]int{1, 2, 3}
	for &v in b {
		addr = &v
		break
	}
	if addr != &b[0] { return 13 }

	sum := 0
	c := [2]int{1, 2}
	for &v in c {
		defer sum += v
		v = v * 10
	}
	if sum != 30 { return 14 }

	m := make(map[string]int)
	defer delete(m)
	m["k"] = 1
	for k, &v in m {
		if typeid_of(type_of(v)) != typeid_of(int) { return 15 }
		v = 9
	}
	if m["k"] != 9 { return 16 }

	E :: enum { X, Y, Z }
	ea: [E]int
	for &v, i in ea {
		v = int(i) + 1
	}
	if ea[.X] != 1 || ea[.Y] != 2 || ea[.Z] != 3 { return 17 }

	n := [2][2]int{{1, 2}, {3, 4}}
	for &row in n {
		for &v in row {
			v += 1
		}
	}
	if n != ([2][2]int{{2, 3}, {4, 5}}) { return 18 }

	k := [5]int{1, 2, 3, 4, 5}
	for &v, i in k {
		if i == 0 { continue }
		if i == 3 { break }
		v = 100
	}
	if k != ([5]int{1, 100, 100, 4, 5}) { return 19 }

	z := [3]int{1, 2, 3}
	for &v in z {
		inc(&v)
	}
	if z != ([3]int{2, 3, 4}) { return 20 }

	pa := &a
	for &v in pa {
		v = 0
	}
	if a != ([3]int{0, 0, 0}) { return 21 }
	return 0
}'
build_and_run for_ref_binding 0 "$for_ref_binding_src"
build_and_run_ssa for_ref_binding 0 "$for_ref_binding_src"

# The reference binding is only valid where elements are addressable: the
# value of a bit_set or enum iteration, a string's element, a range counter
# and a map key are not.
expect_reject for_ref_bit_set "cannot be made addressable" 'package main
main :: proc() {
	bs: bit_set[0..<8]
	for &v in bs { _ = v }
}'
expect_reject for_ref_enum "cannot be made addressable" 'package main
E :: enum { A, B }
main :: proc() {
	for &v in E { _ = v }
}'
expect_reject for_ref_string "cannot be made addressable" 'package main
main :: proc() {
	for &ch in "abc" { _ = ch }
}'
expect_reject for_ref_range "cannot be made addressable" 'package main
main :: proc() {
	for &v in 0..<3 { _ = v }
}'
expect_reject for_ref_map_key "cannot be made addressable" 'package main
main :: proc() {
	m := make(map[string]int)
	defer delete(m)
	for &v in m { _ = v }
}'

build_and_run init_fini_procs 42 'package main
x: int
y: int
@(init)
init_x :: proc "contextless" () { x = 40 }
@init
init_y :: proc() { y = 2 }
@(fini)
fini_x :: proc "contextless" () { x = 0 }
main :: proc() -> int {
	if x + y != 42 { return 1 }
	return 42
}'

build_and_run named_result_defaults 42 'package main
DEFAULT_Z :: 7
f :: proc() -> (x: int = 40, y: int = 2, z: int = DEFAULT_Z) {
	x += 1
	return
}
g :: proc() -> (r: int = 5) {
	r += 2
	return
}
main :: proc() -> int {
	a, b, c := f()
	if a != 41 || b + c != 9 { return 1 }
	if g() != 7 { return 2 }
	return 42
}'

build_and_run multi_return_call_expansion 42 'package main
pair :: proc() -> (int, int) { return 20, 22 }
opt :: proc() -> (int, int) #optional_ok { return 7, 9 }
add2 :: proc(a, b: int) -> int { return a + b }
sum :: proc(nums: ..int) -> int {
	total := 0
	for n in nums { total += n }
	return total
}
main :: proc() -> int {
	if add2(pair()) != 42 { return 1 }
	if sum(pair()) != 42 { return 2 }
	if sum(pair(), pair()) != 84 { return 3 }
	if sum(1, pair(), 19) != 62 { return 4 }
	x := opt()
	if x != 7 { return 5 }
	return 42
}'

build_and_run multi_return_inline_stress 42 'package main
pair :: proc(x: int) -> (int, bool) {
	for i in 0 ..< 4 { if x == i { return i * 10, true } }
	return -1, false
}
named :: proc(flag: bool) -> (r: int = 7, ok: bool) {
	if flag { return 3, true }
	return
}
rec :: proc(n: int) -> (int, int) {
	if n <= 0 { return 0, 1 }
	x, y := rec(n - 1)
	return y, x + y
}
count_digits :: #force_inline proc(s: string) -> (int, bool) {
	n := 0
	for ch in s {
		if ch < 48 || ch > 57 { return n, false } // not a digit
		n += 1
	}
	return n, true
}
main :: proc() -> int {
	a, b := pair(2)
	if a != 20 || !b { return 1 }
	cd_n, cd_ok := count_digits("123")
	if cd_n != 3 || !cd_ok { return 6 }
	cd_m, cd_ok2 := count_digits("12a")
	if cd_m != 2 || cd_ok2 { return 7 }
	c, d := pair(9)
	if c != -1 || d { return 2 }
	e, f := named(true)
	if e != 3 || !f { return 3 }
	g, h := named(false)
	if g != 7 || h { return 4 }
	m, n := rec(10)
	if m != 55 || n != 89 { return 5 }
	return 42
}'

build_and_run overflow_edge_cases 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	a: i64 = max(i64)
	r, ov := intrinsics.overflow_add(a, i64(1))
	if r != min(i64) || !ov { return 1 }
	b: i64 = min(i64)
	r2, ov2 := intrinsics.overflow_sub(b, i64(1))
	if r2 != max(i64) || !ov2 { return 2 }
	r3, ov3 := intrinsics.overflow_mul(b, i64(-1))
	if r3 != min(i64) || !ov3 { return 3 }
	x: u64 = max(u64)
	r4, ov4 := intrinsics.overflow_add(x, u64(1))
	if r4 != 0 || !ov4 { return 4 }
	y: u64 = 0
	r5, ov5 := intrinsics.overflow_sub(y, u64(1))
	if r5 != max(u64) || !ov5 { return 5 }
	r6, ov6 := intrinsics.overflow_mul(x, u64(2))
	if r6 != max(u64) - 1 || !ov6 { return 6 }
	q: u64 = 7
	r7, ov7 := intrinsics.overflow_mul(q, u64(0))
	if r7 != 0 || ov7 { return 7 }
	return 42
}'

build_and_run multi_assign_lvalues 42 'package main
import "base:intrinsics"
Vec :: struct { x: u64, y: bool }
main :: proc() -> int {
	a := u64(0xffff_ffff_ffff_ffff)
	s, c := intrinsics.overflow_add(a, u64(1))
	if s != 0 || !c { return 1 }
	v: Vec
	v.x, v.y = intrinsics.overflow_add(a, u64(2))
	if v.x != 1 || !v.y { return 2 }
	arr: [2]u64
	flags: [2]bool
	i := 1
	arr[i], flags[0] = intrinsics.overflow_add(u64(7), u64(8))
	if arr[1] != 15 || flags[0] { return 3 }
	p, q := u64(1), u64(2)
	p, q = q, p
	if p != 2 || q != 1 { return 4 }
	return 42
}'

build_and_run intrinsic_bit_counts 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	a: u32 = intrinsics.count_leading_zeros(u32(1))
	if a != 31 { return 1 }
	b: u8 = intrinsics.count_leading_zeros(u8(0))
	if b != 8 { return 2 }
	c: u8 = intrinsics.count_trailing_zeros(u8(8))
	if c != 3 { return 3 }
	d: u16 = intrinsics.count_trailing_zeros(u16(0))
	if d != 16 { return 4 }
	e: u32 = intrinsics.count_ones(u32(0xf0f0))
	if e != 8 { return 5 }
	f: i32 = intrinsics.count_ones(i32(-1))
	if f != 32 { return 6 }
	g: u16 = intrinsics.count_zeros(u16(0))
	if g != 16 { return 7 }
	h: u64 = intrinsics.count_leading_zeros(u64(0))
	if h != 64 { return 8 }
	return 42
}'

build_and_run llvm_libm_foreign 42 'package main
foreign import libm "system:m"
foreign libm {
	@(link_name="llvm.pow.f64")
	pow_llvm :: proc(x, y: f64) -> f64 ---
	@(link_name="llvm.exp.f32")
	exp_llvm :: proc(x: f32) -> f32 ---
	@(link_name="llvm.sin.f64")
	sin_llvm :: proc(x: f64) -> f64 ---
}
main :: proc() -> int {
	if pow_llvm(2.0, 10.0) != 1024.0 { return 1 }
	if exp_llvm(0.0) != 1.0 { return 2 }
	if sin_llvm(0.0) != 0.0 { return 3 }
	return 42
}'

build_and_run int128_arithmetic_literals 42 'package main
id :: proc(x: u128) -> u128 { return x }
sum3 :: proc(a, b, c: u128) -> u128 { return a + b + c }
main :: proc() -> int {
	maxv: u128 = 340282366920938463463374607431768211455
	hexv: u128 = 0xffffffffffffffffffffffffffffffff
	if maxv != hexv { return 1 }
	b: u128 = u128(123456789012345678901234567890)
	q := b / 1000000007
	r := b % 1000000007
	if q * 1000000007 + r != b { return 2 }
	q2 := maxv / 3
	r2 := maxv % 3
	if q2 * 3 + r2 != maxv || r2 != 0 { return 3 }
	s: i128 = -123456789012345678901234567890
	qs := s / 1000
	rs := s % 1000
	if qs * 1000 + rs != s || rs != -890 || s %% 1000 != 110 { return 4 }
	if s >> 64 != -6692605943 || s >> 100 != -1 { return 5 }
	minv: i128 = i128(-170141183460469231731687303715884105728)
	if minv - 1 != 170141183460469231731687303715884105727 { return 6 }
	base: u128 = 1
	big := base << 100
	if big >> 64 != base << 36 { return 7 }
	if big >> 96 != 16 { return 8 }
	sh: uint = 40
	if big << sh != 0 { return 9 }
	if big >> sh != base << 60 { return 10 }
	shb: uint = 128
	if base << shb != 0 || big >> shb != 0 { return 11 }
	neg1: i128 = -1
	if neg1 >> shb != -1 { return 12 }
	if id(b) != b { return 13 }
	if sum3(b, base, maxv) != b + 1 + maxv { return 14 }
	v: u128 = b
	v += 99
	v -= 19
	if v != b + 80 { return 15 }
	v /= 10
	if v != (b + 80) / 10 { return 16 }
	v <<= uint(65)
	if v != ((b + 80) / 10) << 65 { return 17 }
	v >>= uint(70)
	if v != (((b + 80) / 10) << 65) >> 70 { return 18 }
	BIG :: 123456789012345678901234567890
	if BIG != b { return 19 }
	e: u128 = 123456789012345678901234567890 + 7
	if e != b + 7 { return 20 }
	return 42
}'

build_and_run int128_wide_edge_ops 42 'package main

main :: proc() -> int {
	maxv: u128 = max(u128)
	minv: i128 = min(i128)
	if maxv + 1 != 0 { return 1 }
	if minv - 1 != max(i128) { return 2 }
	if maxv * maxv != 1 { return 3 }
	if (maxv / 3) * 3 + maxv % 3 != maxv { return 4 }
	if maxv % 3 != 0 { return 5 }
	if minv + max(i128) != -1 { return 6 }
	q := minv / 7
	r := minv % 7
	if q * 7 + r != minv || r > 0 { return 7 }
	if minv %% 7 < 0 || minv %% 7 >= 7 { return 8 }
	if !(minv < max(i128)) || !(maxv > 0) { return 9 }
	if minv >= 0 || maxv <= 0 { return 10 }
	one: u128 = 1
	if one << 127 != u128(minv) { return 11 }
	if (one << 127) >> 127 != 1 { return 12 }
	if minv >> 127 != -1 { return 13 }
	if minv >> 1 != -(i128(1) << 126) { return 14 }
	if (one << 64) * (one << 64) != 0 { return 15 }
	hi := u128(max(u64))
	if hi * hi >> 64 != u128(max(u64) - 1) { return 16 }
	v: i128 = minv
	v += 5
	v -= 5
	if v != minv { return 17 }
	if i128(maxv) != -1 { return 18 }
	if i128(minv) != minv { return 19 }
	w := i128(123456789012345678901234567890)
	w *= w
	if w != 76266579520188412339172150609060107332 { return 20 }
	if u128(0xffffffffffffffff) + u128(0xffffffffffffffff) != u128(0x1fffffffffffffffe) { return 21 }
	if u128(0xffffffffffffffff) + 1 != one << 64 { return 22 }
	lo: u128 = 0x123456789abcdef0fedcba9876543210
	if lo >> 64 != 0x123456789abcdef0 || lo & 0xffffffffffffffff != 0xfedcba9876543210 { return 23 }
	if lo ~ lo != 0 || lo | 0 != lo { return 24 }
	if -lo != ~lo + 1 { return 25 }
	if abs(minv) != minv { return 26 }
	vmin := min(minv, i128(5))
	if vmin != minv { return 27 }
	vmax := max(maxv, u128(5))
	if vmax != maxv { return 28 }
	return 42
}'

# A zero literal `{}` of a 128-bit integer is the two-word value RAX:RDX = 0:0:
# the high word must be materialized too. Leaving RDX stale stored garbage in
# the high half (it made core:math/big's powmod alias test fail).
build_and_run int128_zero_literal_clears_high_word 42 'package main
main :: proc() -> int {
	W: [8]u128
	W[3] = u128(0xAAAAAAAAAAAAAAAA) << 64 | u128(0x5555555555555555)
	W[3] = {}
	if W[3] != 0 { return 1 }
	ix: int
	for ix = 2; ix < 4; ix += 1 { W[ix] = {} }
	if W[2] != 0 || W[3] != 0 { return 2 }
	s: i128 = i128(-1)
	s = {}
	if s != 0 { return 3 }
	return 42
}'

build_and_run fixed_point_intrinsics 42 'package main

import "base:intrinsics"

main :: proc() -> int {
	if intrinsics.fixed_point_mul(i64(-7), i64(3), 0) != -21 { return 1 }
	if intrinsics.fixed_point_div(i64(-7), i64(2), 0) != -4 { return 2 }
	if intrinsics.fixed_point_mul_sat(max(i64), i64(2), 0) != max(i64) { return 3 }
	if intrinsics.fixed_point_div_sat(u64(7), u64(2), 0) != 3 { return 4 }
	if intrinsics.fixed_point_div_sat(i32(1 << 29), i32(3 << 28), 31) != 1431655765 { return 5 }
	if intrinsics.fixed_point_div_sat(u32(max(u32) - 3), u32(1 << 31), 32) != max(u32) { return 6 }
	if intrinsics.fixed_point_mul_sat(u64(5 << 61), u64(566489329403328680), 61) != 2832446647016643400 { return 7 }
	if intrinsics.fixed_point_div(i128(3) << 64, i128(5) << 63, 64) != 22136092888451461939 { return 8 }
	if intrinsics.fixed_point_div(-(i128(7) << 64), i128(3) << 64, 64) != -43042402838655620438 { return 9 }
	if intrinsics.fixed_point_div_sat(min(i128), i128(-1), 64) != max(i128) { return 10 }
	if intrinsics.fixed_point_div(u128(3) << 64, u128(5) << 63, 64) != 22136092888451461939 { return 11 }
	if intrinsics.fixed_point_mul(i128(-3) << 63, i128(5) << 63, 64) != -(i128(15) << 62) { return 12 }
	if intrinsics.fixed_point_mul_sat(u128(max(u128)), u128(max(u128)), 0) != max(u128) { return 13 }
	if intrinsics.fixed_point_mul_sat(i8(-127), i8(127), 0) != min(i8) { return 14 }
	if intrinsics.fixed_point_mul_sat(u8(255), u8(2), 0) != max(u8) { return 15 }
	if intrinsics.fixed_point_mul(i32(-3), i32(5), 4) != -1 { return 16 }
	if intrinsics.fixed_point_div(i32(7), i32(2), 4) != 56 { return 17 }
	if intrinsics.fixed_point_mul(u128(max(u128)), u128(2), 1) != max(u128) { return 18 }
	if intrinsics.fixed_point_div(i128(min(i128)), i128(1), 1) != 0 { return 19 }
	return 42
}'

build_and_run wide_negative_constants 42 'package main

take :: proc(x: i128) -> i128 { return x }
poly :: proc($T: typeid, v: T) -> i128 { return i128(v) }

main :: proc() -> int {
	a: i128 = -(1<<100 + 1<<47 + 1)
	if a != -(i128(1)<<100 + i128(1)<<47 + 1) { return 1 }
	if take(-(1<<100)) != -(i128(1)<<100) { return 2 }
	if poly(i128, -(1<<100)) != -(i128(1)<<100) { return 3 }
	f := f64(1<<127 + 1<<74 + 1)
	if f <= 0 { return 4 }
	return 42
}'

# A wide negative literal is only range-checked against a numeric expected
# type: a bool expectation (the condition of `&&`, an argument to a bool
# parameter) leaves it untyped and the check happens at its conversion.
build_and_run wide_neg_bool_context 42 'package main
f :: proc(ok: bool) -> bool { return ok }
main :: proc() -> int {
	v: i128 = 5
	x: bool
	x = -(1 << 100) <= v && v < 1 << 90
	if !x { return 1 }
	if !f(-(1 << 100) <= v) { return 2 }
	return 42
}'
build_and_run generic_local_array_len 42 'package main

len_of :: proc($T: typeid) -> int {
	buf: [3 + 8*size_of(T)]byte
	return len(buf)
}

main :: proc() -> int {
	if len_of(u64) != 67 { return 1 }
	if len_of(u128) != 131 { return 2 }
	if len_of(u16) != 19 { return 3 }
	if len_of(u64) != 67 { return 4 }
	return 42
}'

expect_reject wide_neg_needs_context "out of range" 'package main
main :: proc() {
	x := -(1<<100)
	_ = x
}'

expect_reject multi_decl_wide_literal "out of range" 'package main
main :: proc() {
	a, b := 1<<100, 2
	_ = a
	_ = b
}'

build_and_run simd_lane_shifts 42 'package main
main :: proc() -> int {
	a := #simd[4]u32{1, 2, 3, 4}
	sh := #simd[4]u32{4, 8, 12, 16}
	b := simd_shl(a, sh)
	if simd_extract(b, 0) != 16 || simd_extract(b, 1) != 512 || simd_extract(b, 2) != 12288 || simd_extract(b, 3) != 262144 { return 1 }
	c := simd_shr(b, sh)
	if simd_extract(c, 0) != 1 || simd_extract(c, 1) != 2 || simd_extract(c, 2) != 3 || simd_extract(c, 3) != 4 { return 2 }
	return 42
}'

build_and_run thread_local_local 42 'package main
counter :: proc() -> int {
	@(thread_local)
	n: int
	n += 1
	return n
}
main :: proc() -> int {
	if counter() != 1 { return 1 }
	if counter() != 2 { return 2 }
	if counter() != 3 { return 3 }
	return 42
}'

build_and_run any_lvalue_reference 42 'package main
P :: struct { x: int }
main :: proc() -> int {
	x := 1
	a: any = x
	x = 2
	if a.(int) != 2 { return 1 }
	p := P{1}
	b: any = p
	p.x = 2
	if b.(P).x != 2 { return 2 }
	arr := [2]int{1, 2}
	c: any = arr[0]
	arr[0] = 9
	if c.(int) != 9 { return 3 }
	return 42
}'

build_and_run raw_union_layout 42 'package main
C :: struct {
	st: struct #raw_union {
		b: [16]u8,
		q: [2]u64,
	},
	tail: int,
}
R :: struct #raw_union {
	a: [8]u8,
	b: u64,
}
main :: proc() -> int {
	c: C
	c.st.b[0] = 7
	if c.st.q[0] & 0xff != 7 { return 1 }
	if size_of(C) != 24 { return 2 }
	r: R
	r.a[0] = 0xab
	if r.b & 0xff != 0xab { return 3 }
	if size_of(R) != 8 { return 4 }
	return 42
}'

build_and_run mixed_uninitialized_decl 42 'package main
main :: proc() -> int {
	i, j, r: i32 = ---, ---, 5
	arr: [4]u64 = ---
	_ = i
	_ = j
	if r != 5 { return 1 }
	arr[0] = 1
	if arr[0] != 1 { return 2 }
	return 42
}'

build_and_run simd_extract_index 42 'package main
main :: proc() -> int {
	a := #simd[4]u32{10, 20, 30, 40}
	idx: uint = 2
	if simd_extract(a, idx) != 30 { return 1 }
	if simd_extract(a, uint(0)) != 10 { return 2 }
	return 42
}'

build_and_run generic_type_name_shadow 42 'package main
T :: struct { x: int }
count :: proc(c: $T, table: []T) -> int {
	return len(table) + int(c)
}
main :: proc() -> int {
	arr := [2]int{40, 1}
	if count(2, arr[:]) != 4 { return 1 }
	return 42
}'

build_and_run distinct_string_indexing 42 'package main
Tag :: distinct string
main :: proc() -> int {
	t: Tag = `json:"aa"`
	if len(t) != 9 { return 1 }
	if t[0] != 106 || t[1] != 115 || t[4] != 58 || t[5] != 34 { return 2 }
	for i in 0 ..< len(t) {
		if i == 4 && t[i] != 58 { return 3 }
		if i == 5 && t[i] != 34 { return 4 }
	}
	s := t[4:6]
	if s != ":\"" { return 5 }
	return 42
}'


build_and_run simd_swizzle_widen_shuffle_width 42 'package main
main :: proc() -> int {
	a := #simd[4]u32{1, 2, 3, 4}
	b := swizzle(a, 0, 1, 2, 3, 0, 1, 2, 3)
	ba := transmute([8]u32, b)
	if ba[0] != 1 || ba[3] != 4 || ba[4] != 1 || ba[7] != 4 { return 1 }
	x := #simd[4]u32{10, 20, 30, 40}
	y := #simd[4]u32{50, 60, 70, 80}
	c := shuffle(x, y, 0, 4, 2, 6, 1, 5, 3, 7)
	ca := transmute([8]u32, c)
	if ca[0] != 10 || ca[1] != 50 || ca[2] != 30 || ca[3] != 70 { return 2 }
	if ca[4] != 20 || ca[5] != 60 || ca[6] != 40 || ca[7] != 80 { return 3 }
	return 42
}'

build_and_run when_branch_local_const_collision 42 'package main
Enum :: enum { A, B, C }
Bits :: distinct bit_set[Enum; u8]
pick :: proc() -> int {
	when ODIN_ARCH == .arm64 || ODIN_ARCH == .arm32 {
		value :: 11
	} else when ODIN_ARCH == .amd64 || ODIN_ARCH == .i386 {
		value :: 22
	} else {
		value :: 33
	}
	return value
}
pick_bits :: proc() -> bool {
	when ODIN_ARCH == .amd64 {
		flags :: Bits{.B}
	} else {
		flags :: Bits{.A}
	}
	return flags == Bits{.B}
}
main :: proc() -> int {
	if pick() != 22 { return 1 }
	if !pick_bits() { return 2 }
	return 42
}'

build_and_run distinct_large_struct_local 42 'package main
Big :: distinct struct {
	data: [200]u8,
	tail: int,
}
Inner :: struct { n: int }
Outer :: distinct Inner
set_outer :: proc(o: ^Outer) {
	p := (^Inner)(o)
	p.n = 9
}
work :: proc() -> int {
	d: Big
	guard := 7
	d.tail = 9
	d.data[0] = 5
	d.data[199] = 6
	d2 := Big{tail = 11}
	if guard != 7 { return 1 }
	if d.tail != 9 || d.data[0] != 5 || d.data[199] != 6 { return 2 }
	if d2.tail != 11 { return 3 }
	o: Outer
	set_outer(&o)
	if o.n != 9 { return 4 }
	return 42
}
main :: proc() -> int { return work() }'


build_and_run global_slice_literal_bytes 42 'package main
OPS := []u8{97, 98, 99, 100}
main :: proc() -> int {
	if len(OPS) != 4 { return 1 }
	if OPS[0] != 97 || OPS[3] != 100 { return 2 }
	s := OPS[1:3]
	if len(s) != 2 || s[0] != 98 || s[1] != 99 { return 3 }
	return 42
}'

build_and_run zero_aggregate_assignment 42 'package main
A :: [4]u8
P :: struct { x, y: int }
main :: proc() -> int {
	a: A = {1, 2, 3, 4}
	a = 0
	if a[0] != 0 || a[3] != 0 { return 1 }
	p := P{1, 2}
	p = 0
	if p.x != 0 || p.y != 0 { return 2 }
	return 42
}'

build_and_run intrinsics_zero_volatile 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	buf := [4]u8{1, 2, 3, 4}
	intrinsics.mem_zero_volatile(&buf, len(buf))
	if buf[0] != 0 || buf[1] != 0 || buf[2] != 0 || buf[3] != 0 { return 1 }
	return 42
}'

build_and_run ternary_enum_hint 42 'package main
E1 :: enum { Alpha, Beta }
E2 :: enum { Alpha, Beta }
pick :: proc(cond: bool, e: E1) -> E1 {
	return cond ? e : .Alpha
}
main :: proc() -> int {
	if pick(true, .Beta) != E1.Beta { return 1 }
	if pick(false, .Beta) != E1.Alpha { return 2 }
	_ = E2.Alpha
	return 42
}'

build_and_run range_unsigned_const_end 42 'package main
main :: proc() -> int {
	sum: u32 = 0
	for i in u32(0) ..< 4 { sum += i }
	if sum != 6 { return 1 }
	return 42
}'

build_and_run named_array_brace_literals 42 'package main
Vals :: [4]u64{10, 20, 30, 40}
Pair :: distinct [4]u64
P :: Pair{Vals[1], Vals[2], Vals[3], Vals[0]}
Nest :: struct { a: Pair, b: Pair }
Table :: [2]Nest
G := Table{
	{ {1, 2, 3, 4}, {5, 6, 7, 8} },
	{ {9, 10, 11, 12}, {13, 14, 15, 16} },
}
main :: proc() -> int {
	if P[0] != 20 || P[1] != 30 || P[2] != 40 || P[3] != 10 { return 1 }
	if G[0].a[0] != 1 || G[0].b[3] != 8 { return 2 }
	if G[1].a[1] != 10 || G[1].b[2] != 15 { return 3 }
	return 42
}'

build_and_run multi_var_uninitialized_aggregate 42 'package main
T :: distinct [4]u64
S :: distinct struct { x, y: int }
work :: proc(src: ^T) -> int {
	a, b, c: T = ---, ---, src^
	a[0] = 1
	b[3] = 2
	if a[1] != 0 || b[0] != 0 { return 1 }
	if c[0] != 7 || c[3] != 11 { return 2 }
	s1, s2: S = ---, ---
	s1.x = 3
	if s2.x != 0 || s2.y != 0 { return 3 }
	return int(a[0]) + int(b[3]) + s1.x
}
main :: proc() -> int {
	v := T{7, 8, 9, 11}
	if work(&v) != 6 { return 1 }
	return 42
}'

build_and_run multi_global_pointer_literals_and_slices 42 'package main
Counter :: struct { value: int }
ONE, TWO := &Counter{}, &Counter{}
E :: enum { X, Y }
OIDS := #partial [E][]byte{
	.X = []byte{1, 2, 3},
	.Y = []byte{4, 5},
}
main :: proc() -> int {
	ONE.value = 40
	TWO.value = 2
	if OIDS[.X][0] != 1 || OIDS[.X][2] != 3 { return 1 }
	if len(OIDS[.Y]) != 2 || OIDS[.Y][1] != 5 { return 2 }
	if ONE.value + TWO.value != 42 { return 3 }
	return 42
}'

build_and_run overlapping_mem_copy_and_raw_data_slice 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	buf := [8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	intrinsics.mem_copy(&buf[1], &buf[0], 7)
	if buf[1] != 1 || buf[2] != 2 || buf[7] != 7 { return 1 }
	d: [dynamic]u8
	append(&d, 9)
	append(&d, 10)
	p := raw_data(d)
	s := p[:cap(d)]
	if len(s) < 2 || s[0] != 9 || s[1] != 10 { return 2 }
	z := [4]u8{1, 2, 3, 4}
	n: u32 = 4
	intrinsics.mem_zero(&z, n)
	if z[0] != 0 || z[3] != 0 { return 3 }
	return 42
}'

build_and_run typed_const_nested_constant_expr 42 'package main
Q :: 3329
V :: ((1 << 26) + Q / 2) / Q
calc :: proc() -> int {
	A : i16 : ((1 << 26) + Q / 2) / Q
	B :: ((1 << 26) + Q / 2) / Q
	return int(A) + int(B) + V
}
main :: proc() -> int {
	if calc() != 60477 { return 1 }
	return 42
}'

# Typed constants are nested declarations without a `::` token; the lazy body
# scan must keep such bodies eager (the deferred parse cannot hoist them).
build_and_run typed_const_lazy_body 42 'package main
Q :: 3329
calc :: proc() -> int {
	A : i16 : ((1 << 26) + Q / 2) / Q
	if A != 20159 { return 1 }
	return int(A)
}
main :: proc() -> int {
	if calc() != 20159 { return 1 }
	return 42
}'

build_and_run switch_pointer_tag 42 'package main
P :: struct { x: int }
P1 := P{1}
P2 := P{2}
pick :: proc(p: ^P) -> int {
	switch p {
	case &P1: return 10
	case &P2: return 32
	case: return 0
	}
}
main :: proc() -> int {
	if pick(&P1) != 10 { return 1 }
	if pick(&P2) != 32 { return 2 }
	return 42
}'

build_and_run where_clause_type_operands 42 'package main
ptr_id :: proc(p: ^$T) -> ^T where T == ^u64 || T == []^u64 {
	return p
}
arr_id :: proc(a: $T) -> T where T == [4]u64 || T == #simd[4]f32 {
	return a
}
proc_id :: proc(f: $T) -> T where T == proc(int) -> int || T == struct { x: int } {
	return f
}
main :: proc() -> int {
	x: u64 = 42
	if ptr_id(&x) != &x { return 1 }
	a := [4]u64{1, 2, 3, 4}
	if arr_id(a)[3] != 4 { return 2 }
	return 42
}'

build_and_run_output intrinsics_expect_and_shared_nil_boxing 0 $'ok true
7' 'package main
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"

E :: enum { None, Bad }
Err :: union #shared_nil { runtime.Allocator_Error, E }

f :: proc() -> (s: string, err: Err) {
	s, err = strings.clone("ok")
	return
}

main :: proc() {
	s, err := f()
	fmt.println(s, err == nil)
	n := intrinsics.expect(7, 7)
	fmt.println(n)
}'

build_and_run_output allocators_iterators_enums_and_brace_literals 0 $'4 true 1\ntrue true\ntrue true\n0  3  4  \ntrue false\n0 0\n0 0\n1 10' 'package main
import "base:runtime"
import "core:fmt"

Counting :: struct {
	backing: runtime.Allocator,
	allocs:  int,
	budget:  int,
}
counting_proc :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	c := (^Counting)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if c.allocs >= c.budget {
			return nil, .Out_Of_Memory
		}
		c.allocs += 1
	}
	return c.backing.procedure(c.backing.data, mode, size, align, old, old_size, loc)
}

Color :: enum { Red, Green = 3, Blue }
Pair :: struct { a, b: int }
zero_pair :: proc(v: $T) -> T { _ = v; return T{} }
next :: proc(i: ^int) -> (v: int, idx: int, err: int, ok: bool) {
	v = i^
	idx = i^ * 10
	i^ += 1
	return v, idx, 0, v < 2
}

main :: proc() {
	c := Counting{backing = context.allocator, budget = 1}
	alc := runtime.Allocator{counting_proc, &c}
	s, err := make([]int, 4, alc)
	fmt.println(len(s), err == nil, c.allocs)
	c.budget = 0
	s2, err2 := make([]int, 4, alc)
	fmt.println(s2 == nil, err2 == .Out_Of_Memory)
	p, err3 := new(int, alc)
	fmt.println(p == nil, err3 == .Out_Of_Memory)
	delete(s, alc)

	for color in Color { fmt.print(int(color), " ") }
	fmt.println()
	b := [4]u8{1, 2, 3, 4}
	fmt.println(b == {1, 2, 3, 4}, b == {0, 0, 0, 0})
	pair := zero_pair(Pair{})
	fmt.println(pair.a, pair.b)
	i := 0
	for v, idx in next(&i) { fmt.println(v, idx) }
}'

build_and_run_output const_slices_128bit_using_allocator_and_swizzle 0 $'2 2 -64 -170141183460469231731687303715884105728 340282366920938463463374607431768211455 B A\n[7, 6, 3] [7, 6]\n3 42' 'package main
import "base:runtime"
import "core:fmt"

E :: enum u8 { A = 0, B = 3 }
Vec :: struct { data: []u8, val: i128, u: u128 }
V :: []Vec{
	{[]u8{1, 2}, -64, 0},
	{[]u8{3}, min(i128), max(u128)},
}
Guard :: struct { x: int, using a: runtime.Allocator }

main :: proc() {
	fmt.println(len(V), V[0].data[1], V[0].val, V[1].val, V[1].u, max(E), min(E))
	a := [3]u8{1, 2, 3}
	a.xy = {7, 6}
	fmt.println(a, a.xy)
	g := Guard{x = 5, a = context.allocator}
	s := make([]u8, 3, g)
	s[1] = 42
	fmt.println(len(s), s[1])
	delete(s, g)
}'

build_and_run_output stdlib_enum_arrays_nested_generics_and_abi_edges 0 $'10 20 30\n7 true\n3 6\n12 4\n13\n24 4\n10\ntrue\n1' 'package main
import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:simd"

PAD_COUNT :: (64 - size_of(Sized)) / 8
Sized :: struct {
	a: u32,
	b: u64,
	c: [2]u64,
}
Padded :: [PAD_COUNT]u8

Color :: enum u8 { Red, Green, Blue }
Nums :: [Color]int
Global_Array := [3]int{4, 5, 6}

Rec :: struct {
	kind: enum {None, Some},
	value: int,
}

ErrA :: enum u8 { None, Bad }
Err1 :: union #shared_nil { ErrA }
Err2 :: union #shared_nil { ErrA, Err1 }

nested_generic :: proc($W: int) -> int {
	load :: proc(p: int, $MUL: bool) -> int {
		return p * 3 if MUL else p
	}
	return load(4, W == 2)
}

with_defaults :: proc(x: int, add := 5, scale := 2) -> int {
	return x * scale + add
}

step :: proc(pp: ^[^]u8) {
	pp^ = pp[2:]
}

main :: proc() {
	arr := Nums{.Red = 10, .Green = 20, .Blue = 30}
	fmt.println(arr[.Red], arr[.Green], arr[.Blue])
	rec := Rec{.Some, 7}
	fmt.println(rec.value, rec.kind == .Some)
	vals := [8]u8{1, 2, 3, 4, 5, 6, 7, 8}
	p := raw_data(vals[:])
	step(&p)
	fmt.println(p[0], p[3])
	fmt.println(nested_generic(2), nested_generic(3))
	fmt.println(with_defaults(4))
	fmt.println(size_of(Global_Array), size_of(Padded))
	fmt.println(simd.reduce_add_pairs(#simd[4]i32{1, 2, 3, 4}))
	u: Err2 = Err2(Err1(ErrA.Bad))
	fmt.println(u != nil)
	ds: [1][dynamic]int
	append(&ds[0], 7)
	for &v in ds { delete(v) }
	intrinsics.prefetch_read_data(&vals[0], 3)
	fmt.println(len(ds[0]))
}'


# A nested procedure's own `$T` shadows the enclosing procedure's `$T` of the
# same name (the reference infers the inner one from its argument); a bare `T`
# in the nested signature still refers to the enclosing polymorphic parameter.
build_and_run_output nested_generic_poly_shadowing 0 '208' 'package main
import "core:fmt"
outer :: proc(x: $T) -> int {
	inner :: proc(s: []$T) -> int { return size_of(T) }
	y := []u16{1, 2}
	r := inner(y)
	use_outer :: proc() -> int { return size_of(T) }
	return r * 100 + use_outer()
}
main :: proc() {
	fmt.println(outer(u64(5)))
}'


# A `size_of(T)` in a where clause resolves T to the declaration's own
# polymorphic parameter, not to a same-named type in the calling package
# (here a package-level `T :: ^int`): the where clause used to evaluate
# against the package type and reject the call.
build_and_run_output where_sizeof_poly_shadowed_by_package_type 0 $'ABC\n0' 'package main
import "core:fmt"
T :: ^int
S :: struct($T: typeid) where size_of(T) == 2 { x: T }
main :: proc() {
	a := [3]u16{65, 66, 67}
	fmt.printf("%s\n", a)
	s: S(u16)
	fmt.println(s.x)
}'


# The direct emitter's peephole optimizer must keep its recorded positions
# anchored on real instructions: a dead-write drop moves the next instruction
# back, and a stale address record made the following folded load resize the
# code buffer UP, padding the stream with zero bytes that execute as garbage.
# core:odin/parser's is_token_field_prefix hits that sequence; parsing a field
# prefix with a known hash flag must succeed (it crashed or reported an
# unknown prefix before the fix).
build_and_run_output parser_hash_field_prefix_flags 0 'ok: true decls: 1' 'package main
import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"

SRC :: `package test

f :: proc(#by_ptr x: int, #no_alias y: int) {}
`

main :: proc() {
	p: parser.Parser
	p.err = parser.default_error_handler
	file: ast.File
	file.src = SRC
	file.fullpath = "t.odin"
	ok := parser.parse_file(&p, &file)
	fmt.println("ok:", ok, "decls:", len(file.decls))
}'


build_and_run_output f16_literals_conversions_and_arithmetic 0 $'   0 0\n8000 -0\n7c00 +Inf\nfc00 -Inf\n   1 5.9604645e-08\n7bff 65504\n7c01 NaN\nfe00 NaN\n3e00 3e00\nbc00 bc00\n2e66 2e66\n7bff 7bff\n   1    1\n   0    0\n7c00 7c00\n3.75 -0.75 3.375 0.6665039 -1.5\nfalse true false false false false false false false false\n1.5 2.25 1.5 1.5\n2.125 1.5 3.75 64511 31743\n3 -2 0.0999755859375 3 -4\n1.5 1.500' 'package main
import "core:fmt"
G: f16 = 1.5
add16 :: proc(a, b: f16) -> f16 { return a + b }
main :: proc() {
	f16s := []f16{0h0000, 0h8000, 0h7c00, 0hfc00, 0h0001, 0h7bff, 0h7c01, 0hfe00}
	for f in f16s {
		fmt.printf("%4x %v\n", transmute(u16)f, f32(f))
	}
	vals := []f32{1.5, -1.0, 0.1, 65504.0, 5.9604645e-8, 1.0e-8, 3.4e38}
	for v in vals {
		h := f16(v)
		fmt.printf("%4x %4x\n", transmute(u16)h, transmute(u16)f16(f32(h)))
	}
	a: f16 = 1.5
	b: f16 = 2.25
	nan := f16(0h7e00)
	fmt.println(f32(a+b), f32(a-b), f32(a*b), f32(a/b), f32(-a))
	fmt.println(nan == nan, nan != nan, nan < a, nan <= a, nan > a, nan >= a, a < nan, a <= nan, a > nan, a >= nan)
	fmt.println(f32(min(a, b)), f32(max(a, b)), f32(min(a, nan)), f32(max(a, nan)))
	c := f16(1.0)
	c += f16(0.5)
	c *= f16(3.0)
	c -= f16(0.25)
	c /= f16(2.0)
	fmt.println(f32(c), f32(G), f32(add16(a, b)), transmute(u16)min(f16), transmute(u16)max(f16))
	fmt.println(int(f16(3.0)), int(f16(-2.0)), f64(f16(0.1)), f16(3), f32(f16(-4)))
	fmt.printf("%v %f\n", a, a)
}
'

# A typed signed Int_Literal stores its value sign-extended; folding a float
# conversion of it must read it as signed, not as a huge unsigned magnitude.
build_and_run_output const_float_conversion_signed_literals 0 $'-7 -7 -7\n-7 -7 -7 -7\n-7 4.294967289e+09\n-7' 'package main
import "core:fmt"
main :: proc() {
	fmt.println(f64(i32(-7)), f32(i32(-7)), f16(i32(-7)))
	fmt.println(f64(i64(-7)), f64(i8(-7)), f64(i16(-7)), f64(i128(-7)))
	fmt.println(f64(rune(-7)), f64(u32(4294967289)))
	N :: i32(-7)
	fmt.println(f64(N))
}
'

build_and_run language_batch_regressions 42 'package main
import "core:fmt"
E :: enum { A = 5, B, C }
BS :: bit_set[5..=9]
Outer :: struct { using _: struct { x: int, y: int }, z: int }
U :: union { int, string }
calls := 0
seen := 0
mk :: proc() -> U { calls += 1; return U(42) }
read_named :: proc() -> (r: int) {
	defer { seen = r }
	return 7
}
putm :: proc(m: ^map[string]int, k: string, v: int) {
	if k not_in m^ { m[k] = {} }
	m[k] = v
}
GCS: [2]string = {"alpha", "beta"}
main :: proc() -> int {
	// sparse / partial / enumerated arrays with offset enum
	sp := #partial #sparse [E]int{.C = 3}
	if sp[.A] != 0 || sp[.B] != 0 || sp[.C] != 3 { return 1 }
	fu := [E]int{.A = 1, .B = 2, .C = 3}
	if fu[.A] != 1 || fu[.C] != 3 { return 2 }
	pa := #partial [E]int{.B = 9}
	if pa[.B] != 9 || pa[.A] != 0 { return 3 }
	// bit_set ranges
	bs: BS = {5, 9}
	if !(5 in bs) || !(9 in bs) || (6 in bs) { return 4 }
	letters: bit_set[97..=99] = {97, 99}
	if !(97 in letters) || (98 in letters) { return 5 }
	if (100 in letters) { return 6 }
	// map literals
	m := map[string]int{"a" = 1, "b" = 2}
	if m["a"] != 1 || m["b"] != 2 || len(m) != 2 { return 7 }
	if "c" in m { return 8 }
	total := 0
	for k, v in m { total += v + len(k) }
	if total != 5 { return 9 }
	// string16 / cstring16
	s16 := string16("abc")
	if len(s16) != 3 { return 10 }
	c16 := cstring16("xy")
	if c16 == nil { return 11 }
	if len(string16(c16)) != 2 { return 12 }
	if typeid_of(string16) == typeid_of(string) { return 13 }
	// promoted struct literal fields
	o := Outer{x = 1, y = 2, z = 3}
	if o.x != 1 || o.y != 2 || o.z != 3 { return 14 }
	// named result visible to defer
	if read_named() != 7 || seen != 7 { return 15 }
	// empty string literal has nil data
	es := ""
	if raw_data(es) != nil { return 16 }
	delete(es)
	// complex32 + endian
	c32: complex32 = complex(f16(1), f16(2))
	if real(c32) != 1 || imag(c32) != 2 { return 17 }
	be: i16be = 300
	if i16(be) != 300 || transmute(u16)be != 11265 { return 18 }
	fb: f32be = 2.5
	if f32(fb) != 2.5 { return 19 }
	// deep struct equality with strings
	type_assert :: proc() -> bool { return true }
	_ = type_assert
	St :: struct { name: string, n: int }
	s1 := St{name = "hi", n = 3}
	s2 := St{name = "hi", n = 3}
	if s1 != s2 { return 20 }
	// const string array contents
	if GCS[0] != "alpha" || GCS[1] != "beta" { return 21 }
	// pointer-to-map index/insert
	pm: map[string]int
	putm(&pm, "k", 9)
	if pm["k"] != 9 { return 22 }
	// switch on call evaluates once and binds payload
	switch x in mk() {
	case int:
		if x != 42 || calls != 1 { return 23 }
	case:
		return 24
	}
	fmt.println("ok")
	return 42
}'
build_and_run when_group_repeated_instantiation 0 'package main
Kind :: enum { Ordered, Other }
radix :: proc(a: []$E) { _ = a }
partition :: proc(a: []$E) { _ = a }
analyse :: proc(a: []$E, $KIND: Kind) {
	RADIX :: KIND == .Ordered
	when RADIX {
		unordered :: radix
	} else {
		unordered :: partition
	}
	unordered(a)
}
main :: proc() {
	x := []int{1}
	analyse(x, .Ordered)
	y := []string{"s"}
	analyse(y, .Other)
}
'
build_and_run when_group_derived_const_instantiation 42 'package main
import "core:os"
c_for :: proc($T: typeid) -> int {
	FSIZE :: 8 * size_of(T)
	when FSIZE == 16 {
		MSIZE :: 10
	} else when FSIZE == 32 {
		MSIZE :: 23
	} else when FSIZE == 64 {
		MSIZE :: 52
	}
	MSIZE1 :: MSIZE + 1
	return MSIZE1
}
main :: proc() {
	if c_for(f16) != 11 { os.exit(1) }
	if c_for(f32) != 24 { os.exit(2) }
	if c_for(f64) != 53 { os.exit(3) }
	os.exit(42)
}
'
build_and_run when_group_member_in_call_instantiation 42 'package main
import "base:intrinsics"
import "core:os"
outer :: proc($E: typeid) {
	when intrinsics.type_is_unsigned(E) {
		K :: E
	} else {
		K :: intrinsics.type_integer_to_unsigned(E)
	}
	FLIP :: K(1)
	inner :: proc(x: E) -> int {
		return int(K(x) ~ FLIP)
	}
	_ = inner(E(1))
}
main :: proc() {
	outer(u32)
	outer(i16)
	os.exit(42)
}
'
build_and_run indirect_call_default_arg 42 'package main
import "core:os"
f :: proc(x: ^int, allocator := context.allocator) -> int {
	if allocator.procedure == nil { return -1 }
	return x^
}
g :: proc(x: ^int, mode: int) -> int {
	p: #type proc(x: ^int, allocator := context.allocator) -> int
	if mode == 0 {
		p = f
	} else {
		p = f
	}
	return p(x)
}
main :: proc() {
	v := 42
	os.exit(g(&v, 1))
}
'
build_and_run when_branch_array_len_first_local 42 'package main
import "core:math/big"
main :: proc() -> int {
	a := &big.Int{}
	defer big.destroy(a)
	big.power_of_two(a, 521)
	big.sub(a, a, 1)
	prime, err := big.internal_int_is_prime(a, 0)
	if err != nil { return 1 }
	if !prime { return 2 }
	return 42
}
'
build_and_run generic_any_and_nested_struct 0 'package main
expect_any :: proc(values: []$E, what: any) {
	_ = what
	_ = values
}
expect_nested :: proc(values: []$E) {
	Tagged :: struct { key: E }
	less :: proc(a, b: Tagged) -> bool { return a.key < b.key }
	_ = less
	_ = values
}
main :: proc() {
	vals := []i8{1, 2}
	expect_any(vals, "x")
	expect_nested(vals)
}'

build_and_run generic_nested_wide_constants 0 'package main
import "base:intrinsics"
digit :: proc(x: $E, shift: uint) -> int {
	when intrinsics.type_is_unsigned(E) {
		K :: E
	} else {
		K :: intrinsics.type_integer_to_unsigned(E)
	}
	SIGN :: K(0) when intrinsics.type_is_unsigned(E) else K(1) << (8*size_of(K) - 1)
	FLIP :: SIGN
	return int(((K(x) ~ FLIP) >> shift) & 0xFF)
}
sign_mask :: proc($E: typeid) -> u128 {
	K :: intrinsics.type_integer_to_unsigned(E)
	SIGN :: K(0) when intrinsics.type_is_unsigned(E) else K(1) << (8*size_of(K) - 1)
	return u128(SIGN)
}
main :: proc() -> int {
	// A nested 128-bit constant in a generic proc keeps its high word.
	if sign_mask(i128) != u128(1) << 127 { return 1 }
	if sign_mask(i64) != u128(1) << 63 { return 2 }
	if sign_mask(u128) != 0 { return 3 }
	// Byte digits of the flipped keys, as the radix sort computes them.
	if digit(i128(-1), 120) != 127 { return 4 }
	if digit(i128(0), 120) != 128 { return 5 }
	if digit(i128(1) << 100, 120) != 128 { return 6 }
	if digit(u128(~u128(0)), 120) != 255 { return 7 }
	if digit(u128(0), 120) != 0 { return 8 }
	return 0
}'

build_and_run const_wide_conversion 0 'package main
main :: proc() -> int {
	// A wide INT literal converted to 128 bits is a non-negative magnitude:
	// its low word must not sign-extend.
	C :: (u128(0x123456789abcdef0) << 64) | u128(0xfedcba9876543210)
	if u64(C >> 64) != 0x123456789abcdef0 { return 1 }
	if u64(C) != 0xfedcba9876543210 { return 2 }
	D :: u128(0xfedcba9876543210)
	if u64(D >> 64) != 0 { return 3 }
	return 0
}'

build_and_run thread_local_isolation 42 'package main
import "core:thread"
@(thread_local)
tls_val: int = 7
main :: proc() -> int {
	if tls_val != 7 { return 1 }
	tls_val = 42
	thr := thread.create_and_start_with_poly_data(0, proc(_: int) {
		if tls_val != 0 { tls_val = -1 }
		tls_val = 99
	}, context)
	thread.join(thr)
	thread.destroy(thr)
	if tls_val != 42 { return 2 }
	return 42
}'

build_and_run mem_copy_block_and_tail 42 'package main
import "base:intrinsics"

main :: proc() -> int {
	// Sizes around the 8-byte block boundary, with unaligned destinations.
	for size in 0 ..= 40 {
		for shift in 0 ..= 7 {
			src := make([]byte, size + 8)
			defer delete(src)
			dst := make([]byte, size + 16)
			defer delete(dst)
			for i in 0 ..< len(src) { src[i] = byte(i * 37 + 11) }
			for i in 0 ..< len(dst) { dst[i] = 0xAA }
			intrinsics.mem_copy(raw_data(dst[shift:]), raw_data(src), size)
			for i in 0 ..< size {
				if dst[shift + i] != src[i] { return 1 }
			}
			if shift > 0 && dst[shift - 1] != 0xAA { return 2 }
			if shift + size < len(dst) && dst[shift + size] != 0xAA { return 3 }
		}
	}
	// Overlapping mem_move must behave like memmove in both directions.
	buf := make([]byte, 64)
	defer delete(buf)
	for dir in 0 ..< 2 {
		for i in 0 ..< len(buf) { buf[i] = byte(i) }
		if dir == 0 {
			intrinsics.mem_move(raw_data(buf), raw_data(buf[8:]), 32)
			for i in 0 ..< 32 { if buf[i] != byte(i + 8) { return 4 } }
		} else {
			intrinsics.mem_move(raw_data(buf[8:]), raw_data(buf), 32)
			for i in 0 ..< 32 { if buf[8 + i] != byte(i) { return 5 } }
		}
	}
	// A large copy exercises the block loop.
	big_src := make([]byte, 100_000)
	defer delete(big_src)
	big_dst := make([]byte, 100_000)
	defer delete(big_dst)
	for i in 0 ..< len(big_src) { big_src[i] = byte(i * 131 + i / 7) }
	intrinsics.mem_copy(raw_data(big_dst), raw_data(big_src), len(big_src))
	for i in 0 ..< len(big_dst) { if big_dst[i] != big_src[i] { return 6 } }
	return 42
}'

build_and_run type_intrinsic_conversions 42 'package main
import "base:intrinsics"
g :: #force_inline proc "contextless" (v: $T) -> (u: intrinsics.type_integer_to_unsigned(T)) where intrinsics.type_is_integer(T) {
	if v < 0 { return intrinsics.type_integer_to_unsigned(T)(~v) }
	return intrinsics.type_integer_to_unsigned(T)(v)
}
f :: proc(x: int) -> uint { return intrinsics.type_integer_to_unsigned(int)(x) }
main :: proc() -> int {
	if f(-5) != uint(18446744073709551611) { return 1 }
	if g(i32(-3)) != u32(2) { return 2 }
	if g(i32(7)) != u32(7) { return 3 }
	v4: intrinsics.type_integer_to_unsigned(i32) = 7
	if v4 != u32(7) { return 4 }
	Meters :: distinct int
	v5: intrinsics.type_base_type(Meters) = 9
	if v5 != 9 { return 5 }
	return 42
}'

build_and_run group_spread_args 42 'package main
enc8 :: proc(w: int, v: u8, m: int = 0) -> int { return 8 }
enc16 :: proc(w: int, v: u16, m: int = 0) -> int { return 16 }
enc32 :: proc(w: int, v: u32, m: int = 0) -> int { return 32 }
enc64 :: proc(w: int, v: u64, m: int = 0) -> int { return 64 }
enc :: proc{enc8, enc16, enc32, enc64}
pair32 :: proc(x: i32) -> (u32, int) { return u32(x), 7 }
pair64 :: proc(x: i64) -> (u64, int) { return u64(x), 9 }
conv1 :: proc(err: bool) -> int { return 1 }
conv_p2 :: proc(v: $T, v2: $T2, err: bool) -> (T, T2, int) { return v, v2, 2 }
conv :: proc{conv1, conv_p2}
src :: proc() -> (int, string, bool) { return 3, "x", true }
main :: proc() -> int {
	if enc(1, pair32(-3)) != 32 { return 1 }
	if enc(1, pair64(-3)) != 64 { return 2 }
	if enc(1, u8(5)) != 8 { return 3 }
	a, b, c := conv(src())
	if a != 3 || b != "x" || c != 2 { return 4 }
	if conv(true) != 1 { return 5 }
	return 42
}'

build_and_run arrow_proc_field 42 'package main
Impl :: struct { f: Proc }
Proc :: #type proc(self: ^Impl, x: int) -> int
fn :: proc(_: ^Impl, x: int) -> int { return x * 10 }
main :: proc() -> int {
	i := Impl{fn}
	if i->f(3) != 30 { return 1 }
	p := &i
	if p->f(4) != 40 { return 2 }
	return 42
}'

build_and_run float_lit_generic_fit 42 'package main
divmod2 :: proc "contextless" (x, y: $T, loc := #caller_location) -> (a: T, r: T) {
	a = x / y
	r = x % y
	return a, r
}
main :: proc() -> int {
	a1, b1 := divmod2(i64(10), 1e9)
	if a1 != 0 || b1 != 10 { return 1 }
	a2, b2 := divmod2(i64(100000), 3600)
	if a2 != 27 || b2 != 2800 { return 2 }
	return 42
}'

build_and_run assert_named_loc 42 'package main
chk :: proc(ok: bool, loc := #caller_location) {
	assert(ok, loc = loc)
}
main :: proc() -> int {
	chk(true)
	return 42
}'

build_and_run static_capture_siblings 42 'package main
cbs: [dynamic]proc()
main :: proc() -> int {
	{
		@static ran: bool
		ran = false
		cb :: proc() { ran = true }
		append(&cbs, cb)
	}
	{
		@static ran: bool
		ran = false
		cb2 :: proc() { ran = false }
		append(&cbs, cb2)
	}
	// first callback must set first block ran; check via calling in order
	// with a fresh pair mirroring exec_urgent shape:
	@static outer: int
	outer = 0
	{
		@static n: int
		n = 0
		inc :: proc() { n += 1 }
		inc()
		if n != 1 { return 1 }
	}
	{
		@static n: int
		n = 100
		inc2 :: proc() { n += 1 }
		inc2()
		if n != 101 { return 2 }
	}
	return 42
}'



build_and_run defer_if_or_return 42 'package main
A :: enum i32 { None = 0, Three = 3 }
E :: union #shared_nil { A }
get :: proc() -> (int, E) { return 0, A.Three }
f :: proc() -> (err: E) {
	defer if err != nil { seen = 1 }
	v := get() or_return
	_ = v
	return nil
}
seen := 0
main :: proc() -> int {
	if f() != A.Three { return 1 }
	if seen != 1 { return 2 }
	return 42
}'


build_and_run ctx_restore_no_cross_proc 42 'package main
import "core:fmt"
inner :: proc($U: bool) -> int {
	when U { _ = U }
	t := 0
	lp: for i in 0 ..< 3 {
		t += 1
		if i == 1 { break lp }
	}
	if context.allocator.procedure == nil { return -1 }
	r: int
	switch t {
	case 2:
		r = 2
	case:
		r = -2
	}
	if context.allocator.procedure == nil { return -3 }
	return r
}
outer :: proc() -> int {
	{
		context.allocator = context.temp_allocator
		return inner(false)
	}
}
main :: proc() -> int {
	_ = fmt.eprintln
	v := outer()
	if v != 2 { return 1 }
	return 42
}'


build_and_run context_fields_without_runtime_import 42 'package main
import "core:os"
f :: proc(x: ^int, allocator := context.allocator) -> int {
	if allocator.procedure == nil { return -1 }
	return x^
}
main :: proc() {
	a := context.allocator
	if a.procedure == nil { os.exit(1) }
	v := 42
	os.exit(f(&v))
}
'

# `context.allocator` must resolve to the Context struct's field type, not to
# the first type whose name ends in "$Allocator": a user type named Allocator
# used to poison the default parameter type of runtime map helpers
# (vendor:glfw's bindings and vendor:commonmark declare their own Allocator).
build_and_run context_allocator_field_prefers_context_struct 42 'package main
Allocator :: struct { x: int }
f :: proc(a := context.allocator) -> int {
	return 1 if a.data == nil else 0
}
main :: proc() -> int {
	m: map[int]int
	reserve(&m, 8)
	m[1] = 2
	if f() != 1 { return 1 }
	return 42
}'
# A local procedure shadows an imported type that shares its base name: the
# suffix fallback for type names must not win over an in-scope declaration.
build_and_run imported_type_suffix_does_not_shadow_local 42 'package main
import "core:testing"
Test_Signature :: proc() -> int { return 42 }
S :: struct { p: proc() -> int }
main :: proc() -> int {
	s := S{p = Test_Signature}
	return s.p()
}'

build_and_run shared_nil_tag_compare 42 'package main
S :: struct { pos: int }
Inner :: union { S, int }
E1 :: union #shared_nil { Inner }
main :: proc() -> int {
	a: E1 = Inner(S{0})
	if a == nil { return 1 }
	b: E1 = Inner(S{5})
	if b == nil { return 2 }
	c: E1 = nil
	if c != nil { return 3 }
	e: E1
	if e != nil { return 4 }
	g: E1 = Inner(int(0))
	if g == nil { return 5 }
	h: E1 = Inner(nil)
	if h != nil { return 6 }
	return 42
}'


expect_reject shared_nil_bad_variant "must have a 'nil' value" 'package main
E1 :: union #shared_nil { int }
main :: proc() { e: E1 = 5; _ = e }'


build_and_run make_multi_pointer 42 'package main
main :: proc() -> int {
	p := make([^]int, 4)
	if p == nil { return 1 }
	p[0] = 10; p[1] = 20; p[2] = 30; p[3] = 40
	s := 0
	for i in 0 ..< 4 { s += p[i] }
	free(p)
	if s != 100 { return 2 }
	q := make([^]byte, 3)
	q[0] = 97; q[1] = 98; q[2] = 99
	if q[0] != 97 || q[1] != 98 || q[2] != 99 { return 3 }
	free(q)
	return 42
}'


build_and_run caret_deref_assign 42 'package main
S :: struct { data: rune }
main :: proc() -> int {
	node := new(S)
	node ^= {120}
	if node.data != 120 { return 1 }
	free(node)
	b: bit_set[enum{A, B}]
	p := &b
	p ^= {.A}
	if .A not_in b { return 2 }
	return 42
}'


build_and_run make_new_zeroed 42 'package main
main :: proc() -> int {
	for round in 0 ..< 50 {
		a := make([]int, 64)
		for i in 0 ..< 64 { a[i] = 1000 + round }
		free(raw_data(a))
		b := make([]int, 64)
		for v in b { if v != 0 { return 1 } }
		c := new([20]int)
		for v in c^ { if v != 0 { return 2 } }
		free(c)
	}
	return 42
}'


build_and_run const_alias_poly_shadow 42 'package main
Cat :: struct { x: int }
ACTIVE: ^Cat
g1 :: proc(key: string, c: ^Cat = ACTIVE) -> string { return key }
g2 :: proc(a, b: string, c: ^Cat = ACTIVE) -> string { return b }
getg :: proc{g1, g2}
T :: getg
conv :: proc(ret: $P, $T: typeid) -> T { return T(ret) }
main :: proc() -> int {
	if conv(42, int) != 42 { return 1 }
	if T("x") != "x" { return 2 }
	if T("a", "b", nil) != "b" { return 3 }
	return 42
}'

build_and_run poly_file_private_template_base 42 'package main
@(private="file") Either :: union($T: typeid) { T }
@(private="file") Pair :: struct($T: typeid, $U: typeid) { t: T, u: U }
@(private="file") Either_Node :: Either(int)
@(private="file") Pair_Node :: Pair(int, int)
Node :: struct { pair: Pair_Node }
main :: proc() -> int {
	n: Node
	n.pair = {1, 2}
	if n.pair.u != 2 { return 1 }
	return 42
}'

build_and_run generic_template_alias 42 'package main
Box :: struct($T: typeid) { element: T }
Alias :: Box
A :: Alias(int)
B :: Box(int)
main :: proc() -> int {
	a: A
	b: B
	b.element = 7
	a = b
	if a.element != 7 { return 1 }
	return 42
}'

build_and_run intrinsics_unroll_tail_type 42 'package main
import "base:intrinsics"
S :: struct { tail: intrinsics.Unroll_Tail }
main :: proc() -> int {
	s: S
	s.tail = .None
	if s.tail != .None { return 1 }
	return 42
}'

build_and_run type_proc_return_type 42 'package main
import "base:intrinsics"
Ret :: intrinsics.type_proc_return_type(proc(x: int) -> u32, 0)
Param :: intrinsics.type_proc_parameter_type(proc(x: i16) -> u32, 0)
S :: struct { r: Ret, p: Param }
main :: proc() -> int {
	s: S
	s.r = 5
	s.p = -3
	if s.r != 5 { return 1 }
	if s.p != -3 { return 2 }
	return 42
}'


build_and_run type_arg_values 42 'package main
get_t :: proc($T: typeid) -> ^T { return nil }
main :: proc() -> int {
	a := get_t(^int)
	b := get_t([]byte)
	c := get_t(map[string]int)
	d := get_t(proc(int) -> int)
	_ = a; _ = b; _ = c; _ = d
	if typeid_of(^int) != typeid_of(^int) { return 1 }
	return 42
}'


build_and_run dot_float_literals 42 'package main
F :: .7
main :: proc() -> int {
	if F != .7 { return 1 }
	x := .5
	if x != .5 { return 2 }
	if .25 + .25 != .5 { return 3 }
	if .5e2 != 50 { return 4 }
	return 42
}'


build_and_run force_inline_qualified 42 'package main
import "core:strings"
TOKEN_SET :: strings.Ascii_Set{0, 2, 0, 0, 0, 0, 0, 0}
valid :: proc(key: string) -> bool {
	for b in transmute([]byte)key {
		(#force_inline strings.ascii_set_contains(TOKEN_SET, b)) or_return
	}
	return len(key) > 0
}
main :: proc() -> int {
	if !valid("!") { return 1 }
	if valid(" ") { return 2 }
	return 42
}'


build_and_run in_pointer_rhs 42 'package main
main :: proc() -> int {
	m := map[string]int{}
	m["a"] = 1
	p := &m
	if "a" not_in p { return 1 }
	if "b" in p { return 2 }
	bs: bit_set[enum{A, B, C}]
	pb := &bs
	if .A in pb { return 3 }
	bs += {.B}
	if .B not_in pb { return 4 }
	return 42
}'


build_and_run using_ptr_coercion 42 'package main
Inner :: struct { x: int }
Outer :: struct { y: int, using base: Inner }
take :: proc(p: ^Inner) -> int { return p.x }
main :: proc() -> int {
	o: Outer
	o.x = 9
	if take(&o) != 9 { return 1 }
	o.y = 3
	p: ^Inner = &o
	if p.x != 9 { return 2 }
	p.x = 5
	if o.x != 5 { return 3 }
	return 42
}'


build_and_run make_or_return_multi 42 'package main
import "base:runtime"
alloc_it :: proc() -> (ptr: [^]int, err: runtime.Allocator_Error) #optional_allocator_error {
	ptr = make([^]int, 16, context.allocator) or_return
	return ptr, nil
}
main :: proc() -> int {
	p, e := alloc_it()
	if e != nil || p == nil { return 1 }
	p[0] = 42
	if p[0] != 42 { return 2 }
	free(p)
	return 42
}'


build_and_run union_named_proc_variant 42 'package main
Handle_Proc :: proc(int) -> int
Data_Handler :: struct { handle: proc(rawptr, int), user_data: rawptr }
Handler :: union { Handle_Proc, Data_Handler, string }
main :: proc() -> int {
	arr := []Handler{proc(x: int) -> int { return x + 1 }}
	switch h in arr[0] {
	case Handle_Proc:
		if h(41) != 42 { return 1 }
	case Data_Handler:
		return 2
	case string:
		return 3
	case nil:
		return 4
	}
	return 42
}'


build_and_run atomic_selector_args 42 'package main
import "core:sync"
main :: proc() -> int {
	m: sync.Mutex
	sync.lock(&m)
	sync.unlock(&m)
	if !sync.try_lock(&m) { return 1 }
	sync.unlock(&m)
	return 42
}'


build_and_run soa_fixed_literal_indexed 42 '#+feature dynamic-literals
package main
main :: proc() -> int {
	V :: struct { x: f32, y: u8 }
	c := #soa[dynamic; 4]V{2 = {5, 6}}
	if len(c) != 3 { return 1 }
	if c[2].x != 5 || c[2].y != 6 { return 2 }
	if c[0].x != 0 { return 3 }
	return 42
}'

# An untyped zero literal for a #soa type is an aggregate zero, not a scalar:
# it must zero the column pointers and the footer, never be copied as a pointer.
build_and_run soa_zero_value_literal 42 'package main
E :: struct { a: int }
f :: proc() -> (array: #soa[dynamic]E, err: int) {
	return {}, 1
}
main :: proc() -> int {
	a, err := f()
	if len(a) != 0 || err != 1 { return 1 }
	x: #soa[dynamic]E = {}
	if len(x) != 0 { return 2 }
	return 42
}'

# Nil comparison of a #soa value is defined for slice and dynamic arrays (like
# the oracle): the first column pointer decides. Fixed and fixed-capacity
# dynamic are not nil-able.
build_and_run soa_nil_comparison 42 'package main
import "core:os"
E :: struct { a: u8, b: u64 }
main :: proc() {
	s: #soa[]E
	if !(s == nil) { os.exit(1) }
	x := make_soa(#soa[]E, 3)
	defer delete_soa(x)
	if x == nil { os.exit(2) }
	d: #soa[dynamic]E
	if !(d == nil) { os.exit(3) }
	d2 := make_soa(#soa[dynamic]E, 0, 4)
	defer delete_soa(d2)
	if d2 == nil { os.exit(4) }
	os.exit(42)
}'

# Designated #soa literals: a range key fills every slot it covers, gaps stay
# zero, and a #soa fixed literal keeps its declared length.
build_and_run soa_fixed_keyed_literal 42 'package main
main :: proc() -> int {
	V :: struct { a: i32, b: f64, c: f64 }
	sparse := #soa[4]V{
		0 ..= 1 = {a = 7, b = 7.0, c = 7.0},
		3 = {a = 9, b = 9.0, c = 9.0},
	}
	if sparse[0] != (V{7, 7.0, 7.0}) { return 1 }
	if sparse[1] != (V{7, 7.0, 7.0}) { return 2 }
	if sparse[2] != (V{}) { return 3 }
	if sparse[3] != (V{9, 9.0, 9.0}) { return 4 }
	e: #soa[4]V
	e = #soa[4]V{3 = {a = 6, b = 6.0, c = 6.0}}
	if e[0] != (V{}) || e[3] != (V{6, 6.0, 6.0}) { return 5 }
	return 42
}'

# A field of a constant #soa array keeps its contents, strings included: the
# const byte image cannot hold string data, so the declaration is re-checked
# at the use site (gaps, range keys and named elements included).
build_and_run soa_const_field_extraction 42 'package main
Field :: struct { name: string, type: typeid, n: int }
F1 :: Field{"x", int, 7}
STUFF  :: #soa[3]Field{{"i", i64, 1}, {"f", f64, 2}, {"p", rawptr, 3}}
NAMED  :: #soa[3]Field{{name = "a"}, {type = f32, n = 2}, {name = "c", type = bool}}
GAPS   :: #soa[4]Field{1 = {"b", u8, 1}, 3 = {"d", u16, 3}}
RANGES :: #soa[4]Field{0..<2 = {"r", i8, 5}, 3 = F1}
VECS   :: #soa[3][2]f32{{1, 2}, {3, 4}, {5, 6}}
main :: proc() -> int {
	if STUFF.name != ([3]string{"i", "f", "p"}) { return 1 }
	if STUFF.type != ([3]typeid{i64, f64, rawptr}) { return 2 }
	if STUFF.n != ([3]int{1, 2, 3}) { return 3 }
	if NAMED.name != ([3]string{"a", "", "c"}) { return 4 }
	if NAMED.type != ([3]typeid{nil, f32, bool}) { return 5 }
	if NAMED.n != ([3]int{0, 2, 0}) { return 6 }
	if GAPS.name != ([4]string{"", "b", "", "d"}) { return 7 }
	if GAPS.type != ([4]typeid{nil, u8, nil, u16}) { return 8 }
	if RANGES.name != ([4]string{"r", "r", "", "x"}) { return 9 }
	if RANGES.n != ([4]int{5, 5, 0, 7}) { return 10 }
	if VECS.x != ([3]f32{1, 3, 5}) { return 11 }
	if VECS.y != ([3]f32{2, 4, 6}) { return 12 }
	return 42
}'

# Aggregate constant parameters specialize by exact value: the const text is
# the identity, so two values never share a specialization.
build_and_run poly_aggregate_const_param 42 'package main
Strings :: struct($strings: [3]string) {}
Types   :: struct($types: [3]typeid) {}
strings_proc :: proc($s: [3]string) -> [3]string { return s }
main :: proc() -> int {
	if typeid_of(Strings([3]string{"i", "f", "p"})) != typeid_of(Strings([3]string{"i", "f", "p"})) { return 1 }
	if typeid_of(Strings([3]string{"i", "f", "p"})) == typeid_of(Strings([3]string{"a", "b", "c"})) { return 2 }
	ta := typeid_of(Types([3]typeid{i64, f64, rawptr}))
	tb := typeid_of(Types([3]typeid{i64, f64, rawptr}))
	tc := typeid_of(Types([3]typeid{int, int, int}))
	if ta != tb { return 3 }
	if ta == tc { return 4 }
	if strings_proc([3]string{"x", "y", "z"}) != ([3]string{"x", "y", "z"}) { return 5 }
	return 42
}'

# intrinsics.type_canonical_name: the reference canonical type spelling.
build_and_run intrinsic_type_canonical_name 42 'package main
import "base:intrinsics"
Strings :: struct($strings: [3]string) {}
Named :: struct { a: int, b: string }
main :: proc() -> int {
	if intrinsics.type_canonical_name([3]int) != "[3]int" { return 1 }
	if intrinsics.type_canonical_name(^int) != "^int" { return 2 }
	if intrinsics.type_canonical_name(map[string][2]f32) != "map[string][2]f32" { return 3 }
	if intrinsics.type_canonical_name(Named) != "main::Named" { return 4 }
	if intrinsics.type_canonical_name(Strings([3]string{"i", "f", "p"})) != `main::Strings(strings:$${"i","f","p"})` { return 5 }
	return 42
}'

# (#soa[N]T)(a) and ([N]T)(s) transpose between the element and column
# layouts (mixed field sizes, constants and globals included).
build_and_run soa_array_conversions 42 'package main
P :: struct { x: f32, y: u32, z: f64 }
g_from_array := (#soa[2]P)([2]P{{1, 2, 3}, {4, 5, 6}})
g_from_soa := ([2]P)(#soa[2]P{{1, 2, 3}, {4, 5, 6}})
main :: proc() -> int {
	a: [4]P
	for &v, i in a { v = {f32(i + 1), u32(i + 1), f64(i + 1)} }
	s := (#soa[4]P)(a)
	if s.x[3] != 4 || s.y[1] != 2 || s.z[0] != 1 { return 1 }
	for i in 0 ..< 4 {
		if s[i] != a[i] { return 2 }
	}
	back := ([4]P)(s)
	if back != a { return 3 }
	if g_from_array[1] != (P{4, 5, 6}) { return 4 }
	if g_from_soa[0] != (P{1, 2, 3}) { return 5 }
	c := (#soa[2]P)([2]P{{1, 2, 3}, {4, 5, 6}})
	if c[1] != (P{4, 5, 6}) { return 6 }
	l := [3][2]f32{{1, 2}, {3, 4}, {5, 6}}
	ls := (#soa[3][2]f32)(l)
	if ls.y[2] != 6 { return 7 }
	if ([3][2]f32)(ls) != l { return 8 }
	return 42
}'

# An array of an integer is a valid bit_field backing type.
build_and_run bit_field_array_backing 42 'package main
BF :: bit_field [2]u16 { a: u8 | 5, b: u8 | 5 }
main :: proc() -> int {
	v := u8(31)
	x := BF{ b = v, a = 1 }
	if x.a != 1 || x.b != 31 { return 1 }
	y := BF{ b = 31, a = 1 }
	if y.a != 1 || y.b != 31 { return 2 }
	if size_of(BF) != 4 || align_of(BF) != 2 { return 3 }
	return 42
}'

# type_of(value) and [len(value)]T in type position resolve against the
# enclosing scope.
build_and_run scoped_type_exprs 42 'package main
main :: proc() -> int {
	arr: [4]u8
	n: i16
	p: proc(x: type_of(n)) -> type_of(arr)
	q: proc(x: [len(arr)]int, y: [size_of(n)]type_of(n))
	if size_of(p) != 8 || size_of(q) != 8 { return 1 }
	if type_of(p) != (proc(x: i16) -> [4]u8) { return 2 }
	if type_of(q) != (proc(x: [4]int, y: [2]i16)) { return 3 }
	nested: [2][len(arr)]int
	if len(nested[0]) != 4 { return 4 }
	return 42
}'

# A hoisted nested procedure's signature can name body locals of the
# enclosing procedure (type_of, [len(v)]T): the signature is resolved when
# the enclosing body reaches the declaration, including nested-in-nested.
build_and_run nested_sig_type_of_enclosing_local 8 'package main
main :: proc() -> int {
	n := i16(3)
	arr: [4]u8
	f := proc(x: type_of(n), a: [len(arr)]int) -> int {
		return int(x) + len(a)
	}
	next := proc(x: type_of(n)) -> (y: type_of(n)) {
		inner := proc(z: type_of(x)) -> type_of(x) { return z + 1 }
		return inner(x)
	}
	return f(2, {1, 2, 3, 4}) + int(next(1))
}'

# The same deferral for a procedure literal passed as an argument.
build_and_run nested_sig_type_of_proc_literal_arg 4 'package main
take :: proc(p: proc(int) -> int) -> int { return p(3) }
main :: proc() -> int {
	n := 1
	return take(proc(x: type_of(n)) -> int { return x + 1 })
}'

# A body local declared after the nested procedure is not in scope for its
# signature (the oracle rejects it too).
expect_reject nested_sig_type_of_later_local "type_of requires a type name" 'package main
main :: proc() {
	f := proc(x: type_of(n)) {}
	n := 1
	_ = f
	_ = n
}'

# Distinct SIMD and matrix types are distinct generic instantiation bounds:
# their display names are part of the instantiation identity.
build_and_run generic_inst_simd_matrix_identity 0 'package main
S :: struct($T: typeid) { x: T }
main :: proc() -> int {
	a: S(#simd[2]f32)
	b: S(#simd[4]f32)
	if size_of(a) != 8 || size_of(b) != 16 { return 1 }
	if typeid_of(type_of(a)) == typeid_of(type_of(b)) { return 2 }
	ma: S(matrix[2, 2]f32)
	mb: S(matrix[4, 4]f32)
	if size_of(ma) != 16 || size_of(mb) != 64 { return 3 }
	if typeid_of(type_of(ma)) == typeid_of(type_of(mb)) { return 4 }
	return 0
}'

# A bit_field's runtime type info is Type_Info_Bit_Field with per-member bit
# sizes and offsets, not a plain struct.
build_and_run bit_field_type_info 0 'package main
import "base:runtime"
BF :: bit_field u32 { a: u8 | 3, b: u16 | 9, c: i32 | 20 }
main :: proc() -> int {
	ti := runtime.type_info_base(type_info_of(BF))
	got := false
	#partial switch v in ti.variant {
	case ^runtime.Type_Info_Bit_Field:
		got = true
		if v.field_count != 3 { return 1 }
		if v.bit_sizes[0] != 3 || v.bit_sizes[1] != 9 || v.bit_sizes[2] != 20 { return 2 }
		if v.bit_offsets[0] != 0 || v.bit_offsets[1] != 3 || v.bit_offsets[2] != 12 { return 3 }
	}
	if !got { return 4 }
	return 0
}'

# A field straddling an eightbyte boundary contributes its class to every
# eightbyte it covers (#packed keeps f64 at offset 1).
build_and_run packed_struct_abi 0 'package main
PK :: struct #packed { a: u8, b: f64 }
id :: #force_no_inline proc(x: PK) -> PK { return x }
main :: proc() -> int {
	p := PK{a = 7, b = 2.5}
	q := id(p)
	if q.a != 7 || q.b != 2.5 { return 1 }
	return 0
}'

# A stack-passed `any` parameter copies both of its words.
build_and_run stack_passed_any_param 0 'package main
f :: #force_no_inline proc(x: u8, a: any, y: f64, b: any, z: i32) -> (any, u8) { return b, x }
main :: proc() -> int {
	av := 111
	bv := 222
	b: any = bv
	r, x := f(1, av, 2.0, b, 3)
	if x != 1 { return 1 }
	if r.id != b.id || r.data != b.data { return 2 }
	if (^int)(r.data)^ != 222 { return 3 }
	return 0
}'

# A #soa pointer compares with nil by its base pointer and can be returned
# from a procedure.
build_and_run soa_pointer_nil_compare 0 'package main
Pair :: struct { a, b: int }
find :: proc(s: ^#soa[]Pair, key: int) -> #soa^#soa[]Pair {
	for &p in s^ {
		if p.a == key { return &p }
	}
	return nil
}
main :: proc() -> int {
	ps, _ := make(#soa[]Pair, 7)
	defer delete(ps)
	for i in 0..<7 { ps[i] = Pair{i + 5, i} }
	p := find(&ps, 9)
	if p == nil { return 1 }
	q := find(&ps, 99)
	if q != nil { return 2 }
	z: #soa^#soa[]Pair
	if z != nil { return 3 }
	return 0
}'

# A range loop value keeps the low bound type: an untyped integer index
# still coerces into a uintptr expression inside the body.
build_and_run range_untyped_index_coercion 0 'package main
main :: proc() -> int {
	size: uintptr = 8
	offset: uintptr = 2
	total: uintptr
	for i in 0..<size {
		j := i + offset
		total += j
	}
	if total != 44 { return 1 }
	return 0
}'

# A range over a narrow element type terminates: the value wraps at the top of
# u8, so the loop must be bounded by more than the value comparison.
build_and_run range_narrow_element_terminates 0 'package main
main :: proc() -> int {
	count := 0
	sum := 0
	for v in u8(0)..=255 {
		count += 1
		sum += int(v)
	}
	if count != 256 { return 1 }
	if sum != 32640 { return 2 }
	return 0
}'

# Exclusive and empty ranges run the expected number of times (the empty
# bounds are runtime values: a constant invalid interval is a compile error).
build_and_run range_exclusive_and_empty 0 'package main
main :: proc() -> int {
	n := 0
	for v in u8(0)..<255 { n += 1 }
	if n != 255 { return 1 }
	low := 5
	high := 3
	for v in low..=high { n += 1 }
	if n != 255 { return 2 }
	a := u8(200)
	b := u8(200)
	for v in a..<b { n += 1 }
	if n != 255 { return 3 }
	return 0
}'

# Ranges over signed and unsigned narrow types near their extremes.
build_and_run range_i16_u16_extremes 0 'package main
main :: proc() -> int {
	n := 0
	last: i16
	for v in i16(-3)..=i16(3) { n += 1; last = v }
	if n != 7 || last != 3 { return 1 }
	m := 0
	first: u16
	for v in u16(65530)..=u16(65535) { if m == 0 { first = v }; m += 1 }
	if m != 6 || first != 65530 { return 2 }
	return 0
}'

# The end bound is re-read on every iteration, the low bound only once.
build_and_run range_bound_reread 0 'package main
main :: proc() -> int {
	end := 3
	n := 0
	for v in 0..<end { end = 1; n += 1 }
	if n != 1 { return 1 }
	low := 0
	m := 0
	for v in low..<3 { low = 2; m += 1 }
	if m != 3 { return 2 }
	return 0
}'

# An unrolled range with tail=.None visits exactly what the plain loop does.
build_and_run range_unroll_tail_none 0 'package main
main :: proc() -> int {
	n := 0
	#unroll(2, tail=.None) for v, i in u8(0)..=255 { n += 1 }
	if n != 256 { return 1 }
	return 0
}'

# An inclusive range reads its end bound on every check and not again after
# the last iteration (the oracle exits on its wrapping check): 3 iterations
# over 0..=2, so the end procedure runs 3 times.
build_and_run range_inclusive_end_reads 0 'package main
calls: int
g :: proc() -> int {
	calls += 1
	return 2
}
main :: proc() -> int {
	n := 0
	for v in 0..=g() { n += 1 }
	if n != 3 { return 1 }
	if calls != 3 { return 2 }
	return 0
}'

# A range loop over a dynamic array re-reads its header for each element: a
# call in the body that appends or shortens the array is observed (the oracle
# only snapshots the header when nothing in the body can reach it).
build_and_run range_dynamic_header_reread 42 'package main

Holder :: struct {
	items: [dynamic]int,
}

append_if_three :: proc(h: ^Holder) {
	if len(h.items) == 3 {
		append(&h.items, 100)
	}
}

shorten :: proc(d: ^[dynamic]int) {
	(^int)(uintptr(d) + size_of(rawptr))^ = 1 // its length
}

g: [dynamic]int

main :: proc() -> int {
	h: Holder
	defer delete(h.items)
	append(&h.items, 1, 2, 3)
	n := 0
	for x in h.items {
		append_if_three(&h)
		n += x
	}
	if n != 1 + 2 + 3 + 100 { return 1 }

	defer delete(g)
	append(&g, 0, 1, 2, 3)
	m := 0
	for _, i in g {
		m += 1
		if i == 1 {
			shorten(&g)
		}
	}
	if m != 2 { return 2 }
	return 42
}'

# A write through an alias of the array's header (a slice of it, unchecked or
# wrapping past the data) is observed by the loop condition.
build_and_run range_header_alias_write 42 'package main

Buffered :: struct {
	buf: [4]int,
	d:   [dynamic]int,
}

main :: proc() -> int {
	d: [dynamic]int
	defer delete(d)
	append(&d, 0, 1, 2, 3, 4, 5, 6, 7)
	header := ([^]int)(&d)[:3]
	n := 0
	for _, i in d {
		n += 1
		if i == 1 {
			header[1] = 3 // the length of `d`
		}
	}
	if n != 3 { return 1 }

	s: Buffered
	defer delete(s.d)
	append(&s.d, 0, 1, 2, 3, 4, 5, 6, 7)
	out := s.buf[:]
	m := 0
	#no_bounds_check for _, i in s.d {
		m += 1
		if i == 0 {
			out[5] = 2 // the length of `s.d`
		}
	}
	if m != 2 { return 2 }

	s2: Buffered
	defer delete(s2.d)
	append(&s2.d, 0, 1, 2, 3, 4, 5, 6, 7)
	big := ([^]int)(&s2.buf[0])[:(max(int) - 1)/4]
	k := 0
	for _, i in s2.d {
		k += 1
		if i == 0 {
			big[5] = 2 // the length of `s2.d`
		}
	}
	if k != 2 { return 3 }
	return 42
}'

# The scatter-back of a `for &v` loop over #soa writes through the element's
# base even when the collection is reached through a pointer.
build_and_run soa_for_ref_pointer_base 42 'package main

V :: struct {
	x: int,
	y: f32,
}

main :: proc() -> int {
	h: #soa[dynamic]V
	defer delete(h)
	append(&h, V{x = 1}, V{x = 2}, V{x = 3})
	p := &h
	for &v, i in p {
		v.x += 100
		v.y = f32(i)
	}
	for i in 0 ..< 3 {
		if h[i].x != 101 + i { return 1 }
		if h[i].y != f32(i) { return 2 }
	}
	return 42
}'

# ... and it still runs on `continue`/`break` out of the body (including from
# a nested loop), like the body's own defers.
build_and_run soa_for_ref_branch_scatter 42 'package main

V :: struct {
	x: int,
}

main :: proc() -> int {
	h: #soa[dynamic]V
	defer delete(h)
	append(&h, V{0}, V{1}, V{2}, V{3}, V{4})
	outer: for &v, i in h {
		if i == 1 { continue outer }
		for j in 0 ..< 3 {
			if j == 2 && i == 3 { continue outer }
			v.x += j
		}
		if i == 4 { break outer }
	}
	if h[0].x != 3 { return 1 }
	if h[1].x != 1 { return 2 }
	if h[2].x != 5 { return 3 }
	if h[3].x != 4 { return 4 }
	if h[4].x != 7 { return 5 }
	return 42
}'

# The element a `for &v` iteration writes is the one it read: the base is the
# one from the start of the iteration, even if the body overwrites the array.
build_and_run soa_for_ref_base_snapshot 42 'package main

V :: struct {
	x: int,
	y: f32,
}

fill :: proc(a: ^#soa[dynamic]V, scale: int) {
	for i in 0 ..< 5 {
		append(a, V{x = i*scale})
	}
}

main :: proc() -> int {
	local, other: #soa[dynamic]V
	fill(&local, 1)
	fill(&other, 10)
	saved := local
	defer delete(saved)
	defer delete(other)
	sum, n := 0, 0
	for &v in local {
		sum += v.x
		v.y = 1
		n += 1
		if n == 2 {
			local = other
		}
	}
	if sum != 0 + 1 + 20 + 30 + 40 { return 1 }
	if saved[1].y != 1 { return 2 }
	if other[4].y != 1 { return 3 }
	return 42
}'

# The `for &v` write-back merge compares each column leaf against the
# iteration snapshot in chunks (u64, then u32/u16/u8 for the tail). The chunk
# xors used to be or-ed into the first chunk's u64 word, so a 12-byte nested
# struct that only differed in its second word looked unchanged under the SSA
# backend and the write was dropped.
_SOA_FOR_REF_NESTED_MIDDLE_FIELD='package main

In :: struct {
	p: i32,
	q: i32,
	r: i32,
}

V :: struct {
	n: In,
}

main :: proc() -> int {
	h: #soa[dynamic]V
	defer delete(h)
	append(&h, V{}, V{})
	for &e, i in h {
		e.n.q = i32(10 + i)
	}
	if h[0].n.q != 10 || h[1].n.q != 11 { return 1 }
	if h[0].n.p != 0 || h[0].n.r != 0 { return 2 }
	return 42
}'
build_and_run soa_for_ref_nested_middle_field 42 "$_SOA_FOR_REF_NESTED_MIDDLE_FIELD"
build_and_run_ssa soa_for_ref_nested_middle_field_ssa 42 "$_SOA_FOR_REF_NESTED_MIDDLE_FIELD"

# A constant lane of an #soa element's array field is its real column element;
# indexing a gather temp of the whole (multi-leaf) field instead made stores
# vanish under the direct backend.
_SOA_SPLIT_LANE_STORE='package main

V :: struct {
	#soa_split d: [2]i16,
	q:            i32,
}

main :: proc() -> int {
	h: #soa[dynamic]V
	defer delete(h)
	append(&h, V{d = {43, 44}}, V{d = {10, 20}})
	h[0].d[1] = i16(int(h[0].d[1]) - 4)
	if h[0].d[1] != 40 { return 1 }
	i := 0
	h[i].d[0] = i16(int(h[i].d[0]) + 5)
	if h[0].d[0] != 48 { return 2 }
	h[1].d[1] = 7
	if h[1].d[1] != 7 { return 3 }
	ep := &h[1]
	ep.d[0] = 3
	if h[1].d[0] != 3 { return 4 }
	// a plain array element lane takes the same path
	q: #soa[dynamic][4]int
	defer delete(q)
	append(&q, [4]int{1, 2, 3, 4})
	q[0][2] = 9
	if q[0][2] != 9 { return 5 }
	return 42
}'
build_and_run soa_split_lane_store 42 "$_SOA_SPLIT_LANE_STORE"
build_and_run_ssa soa_split_lane_store_ssa 42 "$_SOA_SPLIT_LANE_STORE"

# Ranging over an element through a '#soa^' pointer (`ep^`): the loop indexes
# through the pointer, so a `for &v` body writes the element's real columns,
# and the plain value loop reads them.
build_and_run soa_pointer_deref_range 42 'package main

main :: proc() -> int {
	fixed: #soa[3][4]int
	fixed[0] = [4]int{90, 91, 92, 93}
	fixed[1] = [4]int{1, 2, 3, 4}
	ep := &fixed[1]

	sum := 0
	for v in ep^ {
		sum += v
	}
	if sum != 10 { return 1 }

	for &v, j in ep^ {
		v += 10 * (j + 1)
	}
	if fixed[1] != ([4]int{11, 22, 33, 44}) { return 2 }
	if fixed[0] != ([4]int{90, 91, 92, 93}) { return 3 }

	#reverse for &v in ep^ {
		v *= 2
	}
	if fixed[1] != ([4]int{22, 44, 66, 88}) { return 4 }

	sum = 0
	for v in ep {
		sum += v
	}
	if sum != 220 { return 5 }
	for &v in ep {
		v += 1
	}
	if fixed[1] != ([4]int{23, 45, 67, 89}) { return 6 }
	return 42
}'

# A value loop over an #soa array moves onto the new columns when the body
# overwrites the array.
build_and_run soa_value_header_reread 42 'package main

V :: struct {
	x: int,
}

fill :: proc(a: ^#soa[dynamic]V, scale: int) {
	for i in 0 ..< 5 {
		append(a, V{x = i*scale})
	}
}

main :: proc() -> int {
	local, other: #soa[dynamic]V
	fill(&local, 1)
	fill(&other, 10)
	saved := local
	defer delete(saved)
	defer delete(other)
	sum, n := 0, 0
	for v in local {
		sum += v.x
		n += 1
		if n == 2 {
			local = other
		}
	}
	if sum != 0 + 1 + 20 + 30 + 40 { return 1 }
	return 42
}'

# A value loop over a '#soa_split' field of an #soa element reads the lanes live
# (the reference indexes the columns, it does not copy the array); a `&` loop
# takes each lane's address in its real column.
build_and_run soa_split_field_range 42 'package main

Split_Vec :: struct {
	x, y, z: f32,
}

Split_Particle :: struct {
	#soa_split pos: Split_Vec,
	vel:            Split_Vec,
	#soa_split col: [4]u8,
	id:             i64,
}

main :: proc() -> int {
	s: #soa[4]Split_Particle
	for i in 0 ..< 4 {
		s[i] = {
			pos = {f32(i), f32(i + 1), f32(i + 2)},
			vel = {-f32(i), 1, 2},
			col = {u8(i), u8(i + 10), u8(i + 20), u8(i + 30)},
			id  = i64(i),
		}
	}
	sum := 0
	for x, k in s[1].col {
		sum += int(x)*10 + k
		s[1].col = {9, 9, 9, 9}
	}
	if sum != 10 + 91 + 92 + 93 { return 1 }
	for &x in s[3].col {
		x = 5
	}
	if s[3].col != ([4]u8{5, 5, 5, 5}) { return 2 }
	if s[2].pos != (Split_Vec{2, 3, 4}) { return 3 }
	total := 0
	for p, i in s {
		total += int(p.col[0]) + i
	}
	if total != 0 + 10 + 4 + 8 { return 4 }
	return 42
}'

build_and_run_ssa soa_split_field_range_ssa 42 'package main

P :: struct {
	#soa_split v: [3]i32,
	id:           i32,
}

main :: proc() -> int {
	s: #soa[2]P
	s[0] = {v = {1, 2, 3}, id = 10}
	s[1] = {v = {4, 5, 6}, id = 20}
	sum := 0
	for x, k in s[1].v {
		sum += int(x)*10 + k
		s[1].v = {9, 9, 9}
	}
	if sum != 40 + 91 + 92 { return 1 }
	for &x in s[0].v {
		x = 7
	}
	if s[0].v != ([3]i32{7, 7, 7}) { return 2 }
	return 42
}'

# Fixed capacity and fixed #soa arrays keep their inline columns as the
# scatter target.
build_and_run soa_for_ref_inline_columns 42 'package main

V :: struct {
	x: int,
	y: f32,
}

main :: proc() -> int {
	fixed: #soa[dynamic; 4]V
	append(&fixed, V{x = 1}, V{x = 2}, V{x = 3})
	for &v in fixed {
		v.x *= 2
	}
	if fixed[2].x != 6 { return 1 }
	array: #soa[5]V
	for &v, i in array {
		v.x = i*i
	}
	if array[4].x != 16 { return 2 }
	return 42
}'

# Iterating an element of an #soa array (for v in soa[i]) walks the element's
# lanes: by value it reads each lane, by reference it writes the real columns.
build_and_run soa_range_array_elem 42 'package main

Pair :: struct { a, b: int }

main :: proc() -> int {
	fixed: #soa[3][4]int
	fixed[1] = {10, 11, 12, 13}
	got: [4]int
	i := 0
	for v in fixed[1] { got[i] = v; i += 1 }
	want := [4]int{10, 11, 12, 13}
	if got != want { return 1 }

	for &v, j in fixed[1] { v += j }
	want = [4]int{10, 12, 14, 16}
	if fixed[1] != want { return 2 }
	if fixed.x[1] != 10 || fixed.w[1] != 16 { return 3 }

	p := &fixed
	for &v in p[1] { v *= 2 }
	want = [4]int{20, 24, 28, 32}
	if fixed[1] != want { return 4 }

	dyn, _ := make(#soa[dynamic][4]int, 2)
	defer delete(dyn)
	dyn[0] = {1, 2, 3, 4}
	dyn[1] = {5, 6, 7, 8}
	sum := 0
	for x, k in dyn[1] { sum += x + k }
	if sum != 5 + 6 + 7 + 8 + 0 + 1 + 2 + 3 { return 5 }
	return 42
}'

# The element behind a '#soa^' pointer (ep := &soa[i]; for v in ep^ / for &v in ep^)
# is indexed through the pointer, like an #soa element: the loop used to bind the
# element by value and then dereference it again, which did not type-check.
build_and_run soa_pointer_elem_range 42 'package main

main :: proc() -> int {
	fixed: #soa[3][4]u16
	fixed[1] = [4]u16{1, 2, 3, 4}
	ep := &fixed[1]

	got: [4]u16
	i := 0
	for v in ep^ {
		got[i] = v
		i += 1
	}
	want := [4]u16{1, 2, 3, 4}
	if got != want { return 1 }

	for &v, j in ep^ {
		v += u16(10 * (j + 1))
	}
	want = [4]u16{11, 22, 33, 44}
	if fixed[1] != want { return 2 }

	fixed[1] = [4]u16{1, 2, 3, 4}
	for &v in ep {
		v *= 2
	}
	want = [4]u16{2, 4, 6, 8}
	if fixed[1] != want { return 3 }
	return 42
}'

# `intrinsics.type_soa_field_sizes` is cached per element type. Two local structs
# with the same name (`V`) are different types and must not share the cached table:
# the cache was keyed by canonical name alone, so the second `V` got the first
# one's field sizes (and a shorter table, read past by the second).
build_and_run soa_field_sizes_local_type_collision 42 'package main

import "base:intrinsics"

A :: proc() -> int {
	V :: struct {a: u8, b: f64}
	s: #soa[2]V
	sz := intrinsics.type_soa_field_sizes(#soa[]V)
	if sz[0] != 1 || sz[1] != 8 { return 1 }
	return 0
}

B :: proc() -> int {
	V :: struct {x: int, y: u8}
	s: #soa[2]V
	sz := intrinsics.type_soa_field_sizes(#soa[]V)
	if sz[0] != 8 || sz[1] != 1 { return 2 }
	return 0
}

main :: proc() -> int {
	if r := A(); r != 0 { return r }
	if r := B(); r != 0 { return r }
	return 42
}'

# A #soa pointer is the pair (base, index): equality compares both words
# (nil comparison is base-only, tested by soa_pointer_nil_compare).
build_and_run soa_pointer_equality 42 'package main

Pair :: struct { a, b: int }

main :: proc() -> int {
	ps, _ := make(#soa[]Pair, 7)
	defer delete(ps)
	a := &ps[3]
	b := &ps[4]
	c := &ps[3]
	if a != c { return 1 }
	if a == b { return 2 }
	if !(a == a) { return 3 }
	if a == nil || b == nil { return 4 }
	x := a
	if x != a { return 5 }
	if a != &ps[3] { return 6 }
	if &ps[3] == &ps[4] { return 7 }
	if a == nil != false { return 8 }
	return 42
}'

# Writes to a '#soa_split' field of an #soa element reach every column it
# spans: a whole split field, a swizzle of it, a runtime lane, a compound op;
# and a fixed #soa constant literal decodes its element fields from the split
# columns.
build_and_run soa_split_field_writes 42 'package main

V :: struct { x, y, z: f32 }
SP :: struct {
	#soa_split pos: V,
	#soa_split col: [4]u8,
	id: i64,
}
C :: #soa[2]SP{{{1, 2, 3}, {7, 8, 9, 10}, 11}, {id = 12}}

main :: proc() -> int {
	s: #soa[4]SP
	s[2].pos = {10, 20, 30}
	want := V{10, 20, 30}
	if s[2].pos != want { return 1 }
	s[2].pos.z += 3
	j := 3
	s[2].col.yx = {1, 2}
	s[2].col[j] = 99
	s[2].col += 1
	want2 := V{10, 20, 33}
	if s[2].pos != want2 { return 2 }
	wantcol := [4]u8{3, 2, 1, 100}
	if s[2].col != wantcol { return 3 }
	wantid := [2]i64{11, 12}
	if C.id != wantid { return 4 }
	c0 := SP{{1, 2, 3}, {7, 8, 9, 10}, 11}
	if C[0] != c0 { return 5 }
	if C[1].id != 12 { return 6 }
	return 42
}'

# The same #soa element iteration and pointer identity under the SSA backend
# (it may fall back to the direct emitter; the results must not differ).
# A runtime index into an array of '#soa^' pointers is a plain pointer
# load/store. It used to be mistaken for an element access into a '#soa':
# the index lowering passed the expression as its own pointer root and
# re-entered itself until the stack overflowed.
build_and_run_ssa soa_ptr_array_runtime_index_ssa 42 'package main

Pair :: struct { a, b: int }

main :: proc() -> int {
	ptrs: [5]#soa^#soa[5]Pair
	for q, i in ptrs { _ = q; _ = i }
	return 42
}'

build_and_run_ssa soa_range_and_pointer_ssa 42 'package main

Pair :: struct { a, b: int }

main :: proc() -> int {
	d: #soa[5]Pair
	for i in 0..<5 { d[i] = Pair{i, 10*i} }
	ptrs: [5]#soa^#soa[5]Pair
	for &p, i in d { ptrs[i] = &p }
	for q, i in ptrs { if q != &d[i] { return 1 } }
	arr: #soa[2][4]int
	arr[0] = {1, 2, 3, 4}
	sum := 0
	for x, j in arr[0] { sum += x*10 + j }
	if sum != (1+2+3+4)*10 + 0+1+2+3 { return 2 }
	return 42
}'

# Reading and writing a '#soa_split' field through a '#soa^' pointer: a whole
# field, a lane, a runtime lane, a swizzle, across fixed (inline), dynamic
# (heap) and fixed-capacity columns.
build_and_run soa_ptr_split_fields 42 'package main

V :: struct { x, y, z: f32 }
SP :: struct {
	#soa_split pos: V,
	#soa_split col: [4]u8,
	id: i64,
}

check :: proc(ep: #soa^#soa[]SP) -> int {
	w1 := V{1, 2, 3}
	if ep.pos != w1 { return 1 }
	ep.pos = {7, 8, 9}
	ep.col = {4, 3, 2, 1}
	ep.id = 77
	w2 := V{7, 8, 9}
	if ep.pos != w2 { return 2 }
	j := 2
	ep.col[j] = 55
	ep.pos.y = 44
	w3 := [4]u8{4, 3, 55, 1}
	if ep.col != w3 { return 3 }
	w4 := V{7, 44, 9}
	if ep.pos != w4 { return 4 }
	ep.col.yx = {9, 8}
	w5 := [4]u8{8, 9, 55, 1}
	if ep.col != w5 { return 5 }
	return 0
}

main :: proc() -> int {
	fixed: #soa[4]SP
	fixed[1] = {{1, 2, 3}, {1, 2, 3, 4}, 5}
	fs := fixed[:]
	if r := check(&fs[1]); r != 0 { return 10 + r }
	dyn: #soa[dynamic]SP
	defer delete(dyn)
	append(&dyn, SP{{1, 2, 3}, {1, 2, 3, 4}, 5})
	append(&dyn, SP{{1, 2, 3}, {1, 2, 3, 4}, 5})
	ds := dyn[:]
	if r := check(&ds[1]); r != 0 { return 30 + r }
	cap: #soa[dynamic; 8]SP
	append(&cap, SP{{1, 2, 3}, {1, 2, 3, 4}, 5})
	cs := cap[:]
	if r := check(&cs[0]); r != 0 { return 40 + r }
	return 42
}'

build_and_run_ssa soa_ptr_split_fields_ssa 42 'package main

V :: struct { x, y, z: f32 }
SP :: struct {
	#soa_split pos: V,
	#soa_split col: [4]u8,
	id: i64,
}

main :: proc() -> int {
	s: #soa[4]SP
	ss := s[:]
	ep := &ss[1]
	ep.pos = {7, 8, 9}
	ep.col = {4, 3, 2, 1}
	w := V{7, 8, 9}
	if ep.pos != w { return 1 }
	wc := [4]u8{4, 3, 2, 1}
	if ep.col != wc { return 2 }
	return 42
}'

# Chained swizzle stores over #soa columns are lowered natively by the SSA
# backend (no direct fallback) and compose the lanes like the direct emitter.
ssa_emit_and_run soa_chained_swizzle_store_ssa check_soa_swizzle 'package main
SP :: struct { #soa_split pos: [3]int, id: int }

check_soa_swizzle :: proc() -> int {
	s := #soa[2][4]int{}
	s[1].wzyx = {3, 2, 1, 0}
	s[1].wzyx.xy = {8, 9}
	w := [4]int{0, 1, 9, 8}
	if s[1] != w { return 1 }
	s[1].wzyx = {3, 2, 1, 0}
	s[1].wzyx.xz = {8, 9}
	w2 := [4]int{0, 9, 2, 8}
	if s[1] != w2 { return 2 }
	s[1].wzyx = {3, 2, 1, 0}
	s[1].wzyx.yx = {8, 9}
	w3 := [4]int{0, 1, 8, 9}
	if s[1] != w3 { return 3 }
	sp := #soa[2]SP{}
	sp[1].pos.zyx = {3, 2, 1}
	sp[1].pos.zyx.xy = {8, 9}
	wsp := SP{{1, 9, 8}, 0}
	if sp[1] != wsp { return 4 }
	return 42
}

main :: proc() -> int {
	return check_soa_swizzle()
}'

# Iterating an element of an #soa array re-reads it live: a write to the
# collection in the body is seen by later iterations, and the element index is
# evaluated once. The loop variable of a '&' loop addresses the real lanes.
build_and_run soa_element_live_iteration 42 'package main

main :: proc() -> int {
	fixed: #soa[3][4]int
	fixed[1] = {10, 11, 12, 13}
	seen: [4]int
	for v, j in fixed[1] {
		seen[j] = v
		if j == 0 { fixed[1][2] = 99 }
	}
	w1 := [4]int{10, 11, 99, 13}
	if seen != w1 { return 1 }

	d, _ := make(#soa[dynamic][4]int, 2)
	defer delete(d)
	d[1] = {1, 2, 3, 4}
	seen2: [4]int
	for v, j in d[1] {
		seen2[j] = v
		if j == 0 { d[1][1] = 77 }
	}
	w2 := [4]int{1, 77, 3, 4}
	if seen2 != w2 { return 2 }

	i := 1
	d[0] = {5, 6, 7, 8}
	seen3: [4]int
	for v, j in d[i] {
		seen3[j] = v
		i = 0
	}
	w3 := [4]int{1, 77, 3, 4}
	if seen3 != w3 { return 3 }

	for &x, j in d[1] { x += j }
	w4 := [4]int{1, 78, 5, 7}
	if d[1] != w4 { return 4 }
	return 42
}'

build_and_run_ssa soa_element_live_iteration_ssa 42 'package main

main :: proc() -> int {
	d, _ := make(#soa[dynamic][4]int, 2)
	defer delete(d)
	d[1] = {1, 2, 3, 4}
	seen: [4]int
	for v, j in d[1] {
		seen[j] = v
		if j == 0 { d[1][1] = 77 }
	}
	w := [4]int{1, 77, 3, 4}
	if seen != w { return 1 }
	return 42
}'

# '&' iteration over a multi-leaf '#soa_split' field writes the real columns.
build_and_run soa_split_ref_iteration 42 'package main

V :: struct { x, y: f32 }
SP :: struct {
	#soa_split col: [4]u8,
	#soa_split pos: V,
}

main :: proc() -> int {
	s: #soa[4]SP
	for &x in s[3].col { x = 5 }
	w1 := [4]u8{5, 5, 5, 5}
	if s[3].col != w1 { return 1 }

	for &x, k in s[2].col { x = u8(10 + k) }
	w2 := [4]u8{10, 11, 12, 13}
	if s[2].col != w2 { return 2 }

	p := &s[1]
	p.col = {1, 2, 3, 4}
	j := 2
	if s[1].col[j] != 3 { return 3 }
	return 42
}'

# A column of a local '#soa[dynamic; N]T' refers to its stack memory.
expect_reject soa_column_escape "It is unsafe to return 'c.x' from a procedure" 'package main
P :: struct { x, y: f32 }
escapes :: proc() -> []f32 {
	c: #soa[dynamic; 4]P
	append(&c, P{1, 2})
	return c.x
}
main :: proc() { c: #soa[dynamic; 4]P; _ = escapes() }'

# A slice of a local '#soa[N]T' refers to its stack memory too.
expect_reject soa_slice_escape "from the procedure, as it refers to the stack memory of the local variable" 'package main
P :: struct { x, y: f32 }
slice_of_local :: proc() -> #soa[]P {
	a: #soa[4]P
	return a[:]
}
main :: proc() { _ = slice_of_local() }'

# A '#soa_split' field of an #soa element is a view over its columns, not a
# place: it has no address.
expect_reject soa_split_address "which is a '#soa_split' field of an #soa element" 'package main
V :: struct { x, y: f32 }
P :: struct {
	#soa_split v: V,
	w: V,
}
main :: proc() {
	s: #soa[4]P
	_ = &s[0].v
}'

# A constant range whose end is before its start is rejected, like the
# oracle's interval expression check. Runtime-valued empty ranges still run
# zero times (range_exclusive_and_empty).
expect_reject range_invalid_interval_inclusive "invalid interval range" 'package main
main :: proc() {
	for v in 5..=3 { _ = v }
}'

expect_reject range_invalid_interval_exclusive "invalid interval range" 'package main
main :: proc() {
	for v in 5..<5 { _ = v }
}'

# '..' is not a valid for-range operator, like the oracle's parser.
expect_reject range_ellipsis_operator "'..' for ranges are not allowed" 'package main
main :: proc() {
	for v in 0..3 { _ = v }
}'

# Two typed interval bounds must agree in type (untyped constants adopt the
# other side, so literals are not affected).
expect_reject range_mixed_bound_types "mismatched types in interval expression" 'package main
main :: proc() {
	for v in u8(0)..=int(255) { _ = v }
}'

# Iterating a #sparse enum array walks its dense range: the index variable and
# the element access both use the enum value (offset by the enum's minimum).
# The harness timeout bounds this in case the loop ever fails to terminate.
build_and_run sparse_enum_iteration 0 'package main
Gappy :: enum {A = 2, B = 5, C = 6}
main :: proc() -> int {
	g: #sparse[Gappy]int = {.A = 1, .B = 2, .C = 3}
	n := 0
	sum := 0
	for x, k in g {
		n += 1
		sum += x
		if int(k) != 2 + n - 1 { return 1 }
	}
	if n != 5 { return 2 }
	if sum != 6 { return 3 }
	#unroll for &x, k in g { x += 1 }
	for x in g { if x == 0 { return 4 } }
	return 0
}'

# A single value fills an array constant at every nesting level, and a union
# variant is reached through the union.
build_and_run const_aggregate_broadcast 42 'package main
S :: struct {x: int}
C : [4]S : S{7}
N : [4]int : 1
D :: struct { rows: [4][8]S }
main :: proc() -> int {
	c := C
	n := N
	d: D
	d.rows = S{3}
	if c[0].x != 7 || c[3].x != 7 { return 1 }
	if n[0] != 1 || n[3] != 1 { return 2 }
	if d.rows[2][5].x != 3 { return 3 }
	return 42
}'

# Poly inference pushes the bounds already found from the other arguments
# before it checks a default value that names them.
build_and_run poly_default_typed_param 42 'package main
literal_default :: proc($T: typeid, p := proc(x: T) -> T { return x + x }) -> T {
	return p(T(5))
}
main :: proc() -> int {
	if literal_default(int) != 10 { return 1 }
	if literal_default(f32) != 10 { return 2 }
	if literal_default(int, proc(x: int) -> int { return x }) != 5 { return 3 }
	return 42
}'

# Float map keys (plain, SIMD, matrix) treat signed zeros as one key: the
# hash and the equality both normalize -0.0 to +0.0.
build_and_run float_map_key_signed_zero 42 'package main
main :: proc() -> int {
	m := make(map[f64]int)
	defer delete(m)
	m[0.0] = 1
	if m[-0.0] != 1 { return 1 }
	m[-0.0] = 2
	if len(m) != 1 { return 2 }
	if m[0.0] != 2 { return 3 }
	s := make(map[#simd[2]f64]int)
	defer delete(s)
	pos := #simd[2]f64{0, 1}
	neg := #simd[2]f64{-0.0, 1}
	s[pos] = 1
	if s[neg] != 1 { return 4 }
	mm := make(map[matrix[2,2]f32]int)
	defer delete(mm)
	mm[matrix[2,2]f32{1, 0, 0, 1}] = 5
	if mm[matrix[2,2]f32{1, 0, 0, 1}] != 5 { return 5 }
	return 42
}'

# A map index or membership test with an aggregate key: the key type guides
# untyped literals, and a matrix key is a map key, not a matrix operand.
build_and_run matrix_map_keys 42 'package main
mat2 :: distinct matrix[2, 2]u8
main :: proc() -> int {
	m := make(map[[2]matrix[2, 2]f32]int)
	defer delete(m)
	m[{matrix[2, 2]f32{1, 0, 0, 1}, matrix[2, 2]f32{2, 0, 0, 2}}] = 3
	if m[{matrix[2, 2]f32{1, 0, 0, 1}, matrix[2, 2]f32{2, 0, 0, 2}}] != 3 { return 1 }
	rules: map[mat2]int
	defer delete(rules)
	a := mat2{1, 2, 3, 4}
	rules[a] = 5
	if !(a in rules) { return 2 }
	if a not_in rules { return 3 }
	b := mat2{9, 9, 9, 9}
	if b in rules { return 4 }
	return 42
}'

# type_hasher_proc values are pinned against the official compiler: the
# generated per-type hasher helpers must reproduce the reference's
# lb_hasher_proc_for_type exactly - default_hasher_fixed over raw bytes for
# simple-compare types (padding included), per-field structs, tag-switched
# unions (nil leaves the seed), per-element arrays/SIMD vectors/matrices,
# f16/f32 widened to f64, f64-normalized complex/quaternion components,
# cstring NUL scans and UTF-16 string lengths.
build_and_run_output type_hasher_oracle_values 0 $'i8                    |0|6052b361e92bc811
i8                    |1|20b56cf48c0ca2d8
i8                    |12345|525732f2881b7c0d
i8                    |3735928559|428b43ded051c6ae
i8                    |18446744073709551615|7e82024dd2a3f481
i16                   |0|0cb413164dc1cf50
i16                   |1|4d1c4884ae24a108
i16                   |12345|6d5bc6d1d1bb2570
i16                   |3735928559|7c6c6b5568465b4a
i16                   |18446744073709551615|0d0562540dba1020
i32                   |0|20a1da1e43709b4b
i32                   |1|607912b3665de581
i32                   |12345|660efa56c6d4491c
i32                   |3735928559|6dd859d05f00df56
i32                   |18446744073709551615|2111dbc01b7ac24b
i64                   |0|7dab9f7900b2afba
i64                   |1|3d13d8d4e5578573
i64                   |12345|3dc8c58f3bd553a6
i64                   |3735928559|43c2c0a625641a2d
i64                   |18446744073709551615|7d281e75da8b2fba
i128                  |0|4cb6c20f20d1a3a9
i128                  |1|0f1e9b9a47be8950
i128                  |12345|395c96e0959f2f8b
i128                  |3735928559|3c0bd78cfb6cd03f
i128                  |18446744073709551615|4e46d36faaa5b308
u8                    |0|336b55dbed607b9e
u8                    |1|70c31c4e08849e27
u8                    |12345|729835e4691cfb4d
u8                    |3735928559|2d58587d9c7b5aa2
u8                    |18446744073709551615|324a459be17e7b1e
u16                   |0|25d85293d7cc922f
u16                   |1|64319b66c8d3ac96
u16                   |12345|69e105ee79bae5fc
u16                   |3735928559|41311769f8be31f3
u16                   |18446744073709551615|259960db272ecace
u32                   |0|11050577cf616a12
u32                   |1|51adcdc2e28a40cb
u32                   |12345|430f87c0ee91fed8
u32                   |3735928559|3535492c45e40a95
u32                   |18446744073709551615|125276778e6d6a8d
u64                   |0|7f66615e6ccb435c
u64                   |1|300ea8ed4fd02914
u64                   |12345|3ed381171028148b
u64                   |3735928559|00e8274eb22ccbb2
u64                   |18446744073709551615|7f75700072eb335c
u128                  |0|3fdaeba1db71cfef
u128                  |1|7e825316f86a21b6
u128                  |12345|6c246d10fc418313
u128                  |3735928559|70e1fdd2a9a88b99
u128                  |18446744073709551615|3fda0b841b4d0fce
int                   |0|0c5f12bf4cfba483
int                   |1|4f275bcc6b9f4e49
int                   |12345|174d8f62c32e1f8e
int                   |3735928559|5d6acbcfb21a886b
int                   |18446744073709551615|0f1fe2bc8ee3b2f3
uint                  |0|2f2c531708ed9556
uint                  |1|6ccb9b826bf2b31e
uint                  |12345|5929dd84679e71a3
uint                  |3735928559|7ec4b70c6043998e
uint                  |18446744073709551615|2e2c5cc746edc667
uintptr               |0|0d46143bb9535ab3
uintptr               |1|4dbe5d8cddb67f7a
uintptr               |12345|6b4a244aa62fb68a
uintptr               |3735928559|643c64d66e2df92f
uintptr               |18446744073709551615|0196a543bd2b6223
rune                  |0|711ab58b525d4ade
rune                  |1|30b27a164db1a116
rune                  |12345|24e25a8ae4aa6adb
rune                  |3735928559|4412f82a3052a837
rune                  |18446744073709551615|705a01e3a89c84de
bool-true             |0|6f47b8674ae59dc2
bool-true             |1|2faff0caa600b81a
bool-true             |12345|2dfa982cc688c5ad
bool-true             |3735928559|0397854e57036672
bool-true             |18446744073709551615|6f943b870cf159d2
bool-false            |0|2035e2cc637f5704
bool-false            |1|615a395f4058ad5d
bool-false            |12345|0fbff42f15fc9896
bool-false            |3735928559|19f518217955e26d
bool-false            |18446744073709551615|2325f2ab7a7f6494
enum                  |0|6f47b8674ae59dc2
enum                  |1|2faff0caa600b81a
enum                  |12345|2dfa982cc688c5ad
enum                  |3735928559|0397854e57036672
enum                  |18446744073709551615|6f943b870cf159d2
enum-signed           |0|5111e25fec837f85
enum-signed           |1|10b9baaa0fac11cf
enum-signed           |12345|1ef5534796d0c637
enum-signed           |3735928559|6340259a5d2cd3e5
enum-signed           |18446744073709551615|5061f31ff24b7e35
bit_set               |0|43251dcc2f92cb55
bit_set               |1|038d65510af7e463
bit_set               |12345|519638c691f4685c
bit_set               |3735928559|11ecb6c7ea9b3562
bit_set               |18446744073709551615|4236dde22fe88225
bit_field             |0|168223fa2d2b953c
bit_field             |1|5529db0d49d4f384
bit_field             |12345|42f9bafae2fecd79
bit_field             |3735928559|1955f512a97d26ce
bit_field             |18446744073709551615|177dd3f40d23e1bc
ptr-nil               |0|05afd15bdbf2ba21
ptr-nil               |1|44f789c8f8999c6b
ptr-nil               |12345|4f3215b7fcee72cb
ptr-nil               |3735928559|55ef96cce111285d
ptr-nil               |18446744073709551615|050fc05a1bfc82b1
f16-1.5               |0|29bff95e340963aa
f16-1.5               |1|68d700c311659962
f16-1.5               |12345|603ef11f272f5cc4
f16-1.5               |3735928559|7a4c56142819428a
f16-1.5               |18446744073709551615|293ff850364e732a
f16-subnormal         |0|6aa6899df79fd92e
f16-subnormal         |1|2a0e402a0aa2f367
f16-subnormal         |12345|04a00a2c16cf1518
f16-subnormal         |3735928559|4d74e5565af9e879
f16-subnormal         |18446744073709551615|6c15299df05f1d8e
f16-negzero           |0|05afd15bdbf2ba21
f16-negzero           |1|44f789c8f8999c6b
f16-negzero           |12345|4f3215b7fcee72cb
f16-negzero           |3735928559|55ef96cce111285d
f16-negzero           |18446744073709551615|050fc05a1bfc82b1
f16-nan               |0|163876296586fbf5
f16-nan               |1|69c0cec400ade52f
f16-nan               |12345|6b37e53ea33530f9
f16-nan               |3735928559|6e5e555cc5bdb702
f16-nan               |18446744073709551615|28b8875165b003e5
f16-inf               |0|21ac52e31338c60c
f16-inf               |1|5ef41a4c7057dc44
f16-inf               |12345|7fa0a2b20abc4b04
f16-inf               |3735928559|5242eeec95c9dc48
f16-inf               |18446744073709551615|212b24fb6b2286ad
f32-1.5               |0|29bff95e340963aa
f32-1.5               |1|68d700c311659962
f32-1.5               |12345|603ef11f272f5cc4
f32-1.5               |3735928559|7a4c56142819428a
f32-1.5               |18446744073709551615|293ff850364e732a
f32-negzero           |0|05afd15bdbf2ba21
f32-negzero           |1|44f789c8f8999c6b
f32-negzero           |12345|4f3215b7fcee72cb
f32-negzero           |3735928559|55ef96cce111285d
f32-negzero           |18446744073709551615|050fc05a1bfc82b1
f32-zero              |0|05afd15bdbf2ba21
f32-zero              |1|44f789c8f8999c6b
f32-zero              |12345|4f3215b7fcee72cb
f32-zero              |3735928559|55ef96cce111285d
f32-zero              |18446744073709551615|050fc05a1bfc82b1
f32-nan               |0|33d2e10c5c522640
f32-nan               |1|7c0a289141bdc988
f32-nan               |12345|7d435de98a3a87cd
f32-nan               |3735928559|669c15db298bf978
f32-nan               |18446744073709551615|3ba2f06e5e98d750
f32-inf               |0|21ac52e31338c60c
f32-inf               |1|5ef41a4c7057dc44
f32-inf               |12345|7fa0a2b20abc4b04
f32-inf               |3735928559|5242eeec95c9dc48
f32-inf               |18446744073709551615|212b24fb6b2286ad
f64-1.5               |0|29bff95e340963aa
f64-1.5               |1|68d700c311659962
f64-1.5               |12345|603ef11f272f5cc4
f64-1.5               |3735928559|7a4c56142819428a
f64-1.5               |18446744073709551615|293ff850364e732a
f64-negzero           |0|05afd15bdbf2ba21
f64-negzero           |1|44f789c8f8999c6b
f64-negzero           |12345|4f3215b7fcee72cb
f64-negzero           |3735928559|55ef96cce111285d
f64-negzero           |18446744073709551615|050fc05a1bfc82b1
f64-zero              |0|05afd15bdbf2ba21
f64-zero              |1|44f789c8f8999c6b
f64-zero              |12345|4f3215b7fcee72cb
f64-zero              |3735928559|55ef96cce111285d
f64-zero              |18446744073709551615|050fc05a1bfc82b1
f64-nan               |0|1ffe51550d4e55be
f64-nan               |1|50a616b8686b7e07
f64-nan               |12345|3060871588c5125e
f64-nan               |3735928559|33ca97c54b06f8db
f64-nan               |18446744073709551615|1fff20912e8c013e
f64-inf               |0|21ac52e31338c60c
f64-inf               |1|5ef41a4c7057dc44
f64-inf               |12345|7fa0a2b20abc4b04
f64-inf               |3735928559|5242eeec95c9dc48
f64-inf               |18446744073709551615|212b24fb6b2286ad
f64-neginf            |0|660786fae039d08b
f64-neginf            |1|21dfce55831d2a41
f64-neginf            |12345|1baa55f22a694019
f64-neginf            |3735928559|750df54dc963b4a8
f64-neginf            |18446744073709551615|617716e0e6300c0b
string-0              |0|0000000000000001
string-0              |1|3f58476d1ce4e5b9
string-0              |12345|280c5cb65a09f23a
string-0              |3735928559|0c38b0352e46aef8
string-0              |18446744073709551615|7fffffffffffffff
string-1              |0|373cf51ad3092844
string-1              |1|74d44cafb0ec16fd
string-1              |12345|7993c8a6bc3d005c
string-1              |3735928559|21522dd17db51822
string-1              |18446744073709551615|37bee61b1bc5acb4
string-2              |0|329c1fed5a51fbaa
string-2              |1|73645753bf4ce1f3
string-2              |12345|6d9088f818c43c54
string-2              |3735928559|022c636706bf8306
string-2              |18446744073709551615|34dc9fc09c69fc09
string-3              |0|7925c63fa93e8cc2
string-3              |1|387d8eaaca11928b
string-3              |12345|272637e880b9f67b
string-3              |3735928559|4233df14415ee7b4
string-3              |18446744073709551615|76d9b73fa14042d2
string-4              |0|6010615d38994904
string-4              |1|20e89ac8147462bd
string-4              |12345|058e57f84a17a2aa
string-4              |3735928559|6f6f2166a325476e
string-4              |18446744073709551615|61609090c64572f4
string-5              |0|4f869776d4723050
string-5              |1|0f2e5cc3336d0a18
string-5              |12345|6a10a19306f0f941
string-5              |3735928559|61ab0e6220b4a305
string-5              |18446744073709551615|4c76e47416482c60
string-6              |0|1f4d0c6ccf99338c
string-6              |1|5ef6c4f9ab725555
string-6              |12345|0c019e0d4272f9a3
string-6              |3735928559|33741dc101522950
string-6              |18446744073709551615|1fae8d0a8c56ab2f
string-7              |0|24dbd51ac54c293b
string-7              |1|6b001d8de0293765
string-7              |12345|1c5b4fbdec6212a9
string-7              |3735928559|71deb3118682033b
string-7              |18446744073709551615|251bc4d4896a2dbc
string-8              |0|0264a65ac62a41c2
string-8              |1|43cc1ecfe137ae0a
string-8              |12345|571cfe337a2dbd31
string-8              |3735928559|0df87f88312cf101
string-8              |18446744073709551615|0375109cf7ac15d3
string-9              |0|771d959254a215e6
string-9              |1|37b54e3d33bf0fae
string-9              |12345|5448f77ee614d6de
string-9              |3735928559|38edb78dbc8402bd
string-9              |18446744073709551615|76dd09a8169be9d6
string-10             |0|7972752a80c93246
string-10             |1|39da0e9fbfd65c0e
string-10             |12345|1776655de84e94df
string-10             |3735928559|0d001c3c0a0c28d6
string-10             |18446744073709551615|796364ccda812376
string-11             |0|214b8ea639bc27e6
string-11             |1|6012360b1c87c22e
string-11             |12345|08b97a6d85489b54
string-11             |3735928559|794f7b176069c3af
string-11             |18446744073709551615|220b0840bd3a37d6
cstring-0             |0|0000000000000001
cstring-0             |1|3f58476d1ce4e5b9
cstring-0             |12345|280c5cb65a09f23a
cstring-0             |3735928559|0c38b0352e46aef8
cstring-0             |18446744073709551615|7fffffffffffffff
cstring-1             |0|373cf51ad3092844
cstring-1             |1|74d44cafb0ec16fd
cstring-1             |12345|7993c8a6bc3d005c
cstring-1             |3735928559|21522dd17db51822
cstring-1             |18446744073709551615|37bee61b1bc5acb4
cstring-2             |0|329c1fed5a51fbaa
cstring-2             |1|73645753bf4ce1f3
cstring-2             |12345|6d9088f818c43c54
cstring-2             |3735928559|022c636706bf8306
cstring-2             |18446744073709551615|34dc9fc09c69fc09
cstring-3             |0|7925c63fa93e8cc2
cstring-3             |1|387d8eaaca11928b
cstring-3             |12345|272637e880b9f67b
cstring-3             |3735928559|4233df14415ee7b4
cstring-3             |18446744073709551615|76d9b73fa14042d2
cstring-4             |0|6010615d38994904
cstring-4             |1|20e89ac8147462bd
cstring-4             |12345|058e57f84a17a2aa
cstring-4             |3735928559|6f6f2166a325476e
cstring-4             |18446744073709551615|61609090c64572f4
cstring-5             |0|4f869776d4723050
cstring-5             |1|0f2e5cc3336d0a18
cstring-5             |12345|6a10a19306f0f941
cstring-5             |3735928559|61ab0e6220b4a305
cstring-5             |18446744073709551615|4c76e47416482c60
cstring-6             |0|24dbd51ac54c293b
cstring-6             |1|6b001d8de0293765
cstring-6             |12345|1c5b4fbdec6212a9
cstring-6             |3735928559|71deb3118682033b
cstring-6             |18446744073709551615|251bc4d4896a2dbc
cstring-7             |0|0264a65ac62a41c2
cstring-7             |1|43cc1ecfe137ae0a
cstring-7             |12345|571cfe337a2dbd31
cstring-7             |3735928559|0df87f88312cf101
cstring-7             |18446744073709551615|0375109cf7ac15d3
cstring-8             |0|7972752a80c93246
cstring-8             |1|39da0e9fbfd65c0e
cstring-8             |12345|1776655de84e94df
cstring-8             |3735928559|0d001c3c0a0c28d6
cstring-8             |18446744073709551615|796364ccda812376
cstring-nil           |0|0000000000000001
cstring-nil           |1|3f58476d1ce4e5b9
cstring-nil           |12345|280c5cb65a09f23a
cstring-nil           |3735928559|0c38b0352e46aef8
cstring-nil           |18446744073709551615|7fffffffffffffff
string16              |0|3b09e8da90331c86
string16              |1|7a515028731c36ce
string16              |12345|7766b1a0c22289d0
string16              |3735928559|0d160738a6ea4d33
string16              |18446744073709551615|3449ead057bad917
string16-empty        |0|0000000000000001
string16-empty        |1|3f58476d1ce4e5b9
string16-empty        |12345|280c5cb65a09f23a
string16-empty        |3735928559|0c38b0352e46aef8
string16-empty        |18446744073709551615|7fffffffffffffff
string16-long         |0|347ac8ba66c048bd
string16-long         |1|73121117432552e3
string16-long         |12345|07c2b69fd27d221d
string16-long         |3735928559|1e7783196272bb53
string16-long         |18446744073709551615|357ac8bb94be043a
cstring16             |0|3b09e8da90331c86
cstring16             |1|7a515028731c36ce
cstring16             |12345|7766b1a0c22289d0
cstring16             |3735928559|0d160738a6ea4d33
cstring16             |18446744073709551615|3449ead057bad917
cstring16-empty       |0|0000000000000001
cstring16-empty       |1|3f58476d1ce4e5b9
cstring16-empty       |12345|280c5cb65a09f23a
cstring16-empty       |3735928559|0c38b0352e46aef8
cstring16-empty       |18446744073709551615|7fffffffffffffff
array-4-u8            |0|58ce834ba360499d
array-4-u8            |1|1b313ad8867f73d4
array-4-u8            |12345|321874c883c596b7
array-4-u8            |3735928559|6ff4068c424b3a5a
array-4-u8            |18446744073709551615|5b0e7070235a0c1d
array-3-i32           |0|39c3246e06efb156
array-3-i32           |1|796b9c831bc4db1e
array-3-i32           |12345|5014ce93270a37e9
array-3-i32           |3735928559|0e9b6964fe88a8b2
array-3-i32           |18446744073709551615|4533954840efbc47
array-3-f32           |0|6f6d84d76af3b0ed
array-3-f32           |1|0ab2588a213eee54
array-3-f32           |12345|572fce657806f080
array-3-f32           |3735928559|015e9a1888255462
array-3-f32           |18446744073709551615|1740430b8a714e2d
array-2-padded        |0|233eff53e2eff623
array-2-padded        |1|639738fec600d1e9
array-2-padded        |12345|59daae5b2f5c7fb1
array-2-padded        |3735928559|2d8aab0425fe8d80
array-2-padded        |18446744073709551615|223cf06bdaeff7b3
array-2-f64           |0|307784ab7ac30f6f
array-2-f64           |1|69d383480cdb117d
array-2-f64           |12345|7c5bc126643ffc41
array-2-f64           |3735928559|2e1be548ab998e18
array-2-f64           |18446744073709551615|70f3566f9fdf2bc3
padded                |0|1e15ff21303a7f85
padded                |1|5ebda6541727594f
padded                |12345|75e4e8a4139e859a
padded                |3735928559|4eb69e3f500bd1d5
padded                |18446744073709551615|1fc9fc054a3c7ff6
padded-zero           |0|0a1d52b6fe6e7284
padded-zero           |1|4b652b041a894c3d
padded-zero           |12345|757075b08189807e
padded-zero           |3735928559|0ced581ca5e3d700
padded-zero           |18446744073709551615|04d242c4f0688374
padded-raw-zero       |0|0a1d52b6fe6e7284
padded-raw-zero       |1|4b652b041a894c3d
padded-raw-zero       |12345|757075b08189807e
padded-raw-zero       |3735928559|0ced581ca5e3d700
padded-raw-zero       |18446744073709551615|04d242c4f0688374
padded-raw-nonzero    |0|66dd48fa5b98d80e
padded-raw-nonzero    |1|2765f00f7e8736c7
padded-raw-nonzero    |12345|3886333f44e07b21
padded-raw-nonzero    |3735928559|7618e2c985d1ec2d
padded-raw-nonzero    |18446744073709551615|669d46c01c52dcee
nested                |0|138da8ab2a5f1783
nested                |1|0881d0219d016f5d
nested                |12345|39b9d09776560fac
nested                |3735928559|49b18021422375ac
nested                |18446744073709551615|76b7f096f10bf4f9
strfloat              |0|6df90af5f2c23a35
strfloat              |1|743ba9a7d1d02857
strfloat              |12345|7fd721e0dcf8dd0d
strfloat              |3735928559|783d8ff7b50e207f
strfloat              |18446744073709551615|01c1c4be148e1392
zero-field-struct     |0|5cf9596b554c4d5f
zero-field-struct     |1|1d91209849a72b11
zero-field-struct     |12345|28d6ac9135965846
zero-field-struct     |3735928559|1ad880070ed81524
zero-field-struct     |18446744073709551615|5cf85a40916d8e5f
zero-field-nonsimple  |0|4105aadbca372aba
zero-field-nonsimple  |1|211d2f66bf50ff0e
zero-field-nonsimple  |12345|0b1c8daa8ce4d3ed
zero-field-nonsimple  |3735928559|2ed4b326045ece04
zero-field-nonsimple  |18446744073709551615|1a49577017f9218e
cstring-struct        |0|313f2b1de461f77f
cstring-struct        |1|2a5b1204830e83bf
cstring-struct        |12345|29ebb2010b313cbb
cstring-struct        |3735928559|333e4aff66a50b87
cstring-struct        |18446744073709551615|493f511c61363cb5
distinct-padded       |0|33add4f72e19d31c
distinct-padded       |1|73159d643172b945
distinct-padded       |12345|53dc02b7d180ddfc
distinct-padded       |3735928559|6f199114f8e5415d
distinct-padded       |18446744073709551615|3b29e6e7a841289c
union-nil             |0|0000000000000000
union-nil             |1|0000000000000001
union-nil             |12345|0000000000003039
union-nil             |3735928559|00000000deadbeef
union-nil             |18446744073709551615|ffffffffffffffff
union-i32             |0|5cf9596b554c4d5f
union-i32             |1|1d91209849a72b11
union-i32             |12345|28d6ac9135965846
union-i32             |3735928559|1ad880070ed81524
union-i32             |18446744073709551615|5cf85a40916d8e5f
union-string          |0|38f6119d797e0324
union-string          |1|784fd92e5d9939ec
union-string          |12345|1703b4671f4bcd42
union-string          |3735928559|462fd81ce332bad4
union-string          |18446744073709551615|3ec7819a8579cbb4
union-f64-negzero     |0|05afd15bdbf2ba21
union-f64-negzero     |1|44f789c8f8999c6b
union-f64-negzero     |12345|4f3215b7fcee72cb
union-f64-negzero     |3735928559|55ef96cce111285d
union-f64-negzero     |18446744073709551615|050fc05a1bfc82b1
union1-nil            |0|05afd15bdbf2ba21
union1-nil            |1|44f789c8f8999c6b
union1-nil            |12345|4f3215b7fcee72cb
union1-nil            |3735928559|55ef96cce111285d
union1-nil            |18446744073709551615|050fc05a1bfc82b1
union1-i32            |0|4b41e61f03190cb9
union1-i32            |1|0cfa3eac200216e3
union1-i32            |12345|0db34b636e819c34
union1-i32            |3735928559|6ef77699d0769b2d
union1-i32            |18446744073709551615|4a11f7dfdb51cb39
union-ptr-nil         |0|05afd15bdbf2ba21
union-ptr-nil         |1|44f789c8f8999c6b
union-ptr-nil         |12345|4f3215b7fcee72cb
union-ptr-nil         |3735928559|55ef96cce111285d
union-ptr-nil         |18446744073709551615|050fc05a1bfc82b1
union-ptr-target      |0|05afd15bdbf2ba21
union-ptr-target      |1|44f789c8f8999c6b
union-ptr-target      |12345|4f3215b7fcee72cb
union-ptr-target      |3735928559|55ef96cce111285d
union-ptr-target      |18446744073709551615|050fc05a1bfc82b1
union-f32-negzero     |0|05afd15bdbf2ba21
union-f32-negzero     |1|44f789c8f8999c6b
union-f32-negzero     |12345|4f3215b7fcee72cb
union-f32-negzero     |3735928559|55ef96cce111285d
union-f32-negzero     |18446744073709551615|050fc05a1bfc82b1
union-f32-i32         |0|71028b50cdfc1ab1
union-f32-i32         |1|307ac3c5d2d97f6f
union-f32-i32         |12345|51ae2afb9f31a47f
union-f32-i32         |3735928559|458a740bfea533de
union-f32-i32         |18446744073709551615|76d114150dfe5a41
union-f32-struct      |0|58ef55f9002a26e1
union-f32-struct      |1|1b879d6a23113ca8
union-f32-struct      |12345|32de4f7a2f479b67
union-f32-struct      |3735928559|55b8e1344f8b53cb
union-f32-struct      |18446744073709551615|5a90a5e14fa02491
union-shared-nil      |0|0000000000000000
union-shared-nil      |1|0000000000000001
union-shared-nil      |12345|0000000000003039
union-shared-nil      |3735928559|00000000deadbeef
union-shared-nil      |18446744073709551615|ffffffffffffffff
union-shared-ptr      |0|0000000000000000
union-shared-ptr      |1|0000000000000001
union-shared-ptr      |12345|0000000000003039
union-shared-ptr      |3735928559|00000000deadbeef
union-shared-ptr      |18446744073709551615|ffffffffffffffff
union-nested-struct   |0|7433736df2450f8c
union-nested-struct   |1|3b2c1bc7eecd626a
union-nested-struct   |12345|1b05408fad08d9fd
union-nested-struct   |3735928559|131af47bc8e211e6
union-nested-struct   |18446744073709551615|7f4bda1af2f30c46
complex32             |0|3814c9808f3546f1
complex32             |1|3d20a4ff2219c33f
complex32             |12345|1262db539ebd9eed
complex32             |3735928559|563d90d1a004e592
complex32             |18446744073709551615|72fdfd54f52836e5
complex64             |0|3814c9808f3546f1
complex64             |1|3d20a4ff2219c33f
complex64             |12345|1262db539ebd9eed
complex64             |3735928559|563d90d1a004e592
complex64             |18446744073709551615|72fdfd54f52836e5
complex128-negzero    |0|307784ab7ac30f6f
complex128-negzero    |1|69d383480cdb117d
complex128-negzero    |12345|7c5bc126643ffc41
complex128-negzero    |3735928559|2e1be548ab998e18
complex128-negzero    |18446744073709551615|70f3566f9fdf2bc3
quaternion64          |0|25bda3004b46a6f3
quaternion64          |1|5ba1bc94ca974b61
quaternion64          |12345|143f8e1b846ec960
quaternion64          |3735928559|3769f22a5d9e2cd3
quaternion64          |18446744073709551615|2c96df89aeb7f831
quaternion128         |0|66e05d4cb588fb4d
quaternion128         |1|673386968aa54f62
quaternion128         |12345|24442c1b6fd4c7fb
quaternion128         |3735928559|018d671c1374600a
quaternion128         |18446744073709551615|1d94d34e3099ffd9
quaternion256         |0|66e05d4cb588fb4d
quaternion256         |1|673386968aa54f62
quaternion256         |12345|24442c1b6fd4c7fb
quaternion256         |3735928559|018d671c1374600a
quaternion256         |18446744073709551615|1d94d34e3099ffd9
simd4-f32             |0|568e78aae3371c54
simd4-f32             |1|1053f46dfcbbad7e
simd4-f32             |12345|5ee4166b0ba28d4d
simd4-f32             |3735928559|177bdc868488a4cb
simd4-f32             |18446744073709551615|36fe197ac02dd4ee
simd2-f64             |0|307784ab7ac30f6f
simd2-f64             |1|69d383480cdb117d
simd2-f64             |12345|7c5bc126643ffc41
simd2-f64             |3735928559|2e1be548ab998e18
simd2-f64             |18446744073709551615|70f3566f9fdf2bc3
simd4-i32             |0|4b8a3f703b33ffd1
simd4-i32             |1|0a52e7ddd81e05a7
simd4-i32             |12345|75ef8e784142772f
simd4-i32             |3735928559|0c036a5d42d2133a
simd4-i32             |18446744073709551615|484abf6e32bbffc1
simd2-f16             |0|307784ab7ac30f6f
simd2-f16             |1|69d383480cdb117d
simd2-f16             |12345|7c5bc126643ffc41
simd2-f16             |3735928559|2e1be548ab998e18
simd2-f16             |18446744073709551615|70f3566f9fdf2bc3
matrix-2x3-f32        |0|3b76b6d343118bc7
matrix-2x3-f32        |1|41224de06625cee4
matrix-2x3-f32        |12345|7ae55cb15f6cdc3a
matrix-2x3-f32        |3735928559|23ed88801fe9350b
matrix-2x3-f32        |18446744073709551615|2b9e9dbff800cc34
matrix-2x2-f64        |0|48b515dd2e48ae2c
matrix-2x2-f64        |1|63de657fef734b7d
matrix-2x2-f64        |12345|759930255277ec42
matrix-2x2-f64        |3735928559|0f4f19488e3ac708
matrix-2x2-f64        |18446744073709551615|33695bce3d2ddcaa
matrix-3x2-f64        |0|4a6b1f001e06daca
matrix-3x2-f64        |1|7cbbd9c32f5d65a6
matrix-3x2-f64        |12345|002a8c3d80a68e3e
matrix-3x2-f64        |3735928559|08c9f6a0860bab71
matrix-3x2-f64        |18446744073709551615|2d7294f9a44a5f5f
matrix-rowmajor-f32   |0|4c971ac0610972fd
matrix-rowmajor-f32   |1|7331b6d4069e3893
matrix-rowmajor-f32   |12345|6cad807c58ab6588
matrix-rowmajor-f32   |3735928559|5d79920939e110aa
matrix-rowmajor-f32   |18446744073709551615|60a527039d5796ce
distinct-int          |0|7aab66e15d674a5c
distinct-int          |1|3df0be527e485094
distinct-int          |12345|41c35ec6c1667d68
distinct-int          |3735928559|57bb5b1303a96a90
distinct-int          |18446744073709551615|782b78891d67025c
distinct-string       |0|11de0b909949d676
distinct-string       |1|5176b303bc52fc2f
distinct-string       |12345|51b94e5a86d78262
distinct-string       |3735928559|1561a2daefc07856
distinct-string       |18446744073709551615|121d6b96d135e669' 'package main

import "core:fmt"
import "core:math"
import "base:intrinsics"

// Hash-value parity battery for intrinsics.type_hasher_proc: every value is
// hashed with several seeds and printed as name|seed|hash. The same program is
// built with the official compiler and with odinc; the outputs must match
// line for line. Values are chosen so each hasher rule is exercised:
// branch-covering string lengths, padded and nested structs, unions (nil,
// each variant, maybe-pointer, #shared_nil), arrays, SIMD vectors, matrices,
// complex/quaternion components, f16/f32 widening, signed zeros and NaNs.
//
// typeid is deliberately absent: the numeric typeid values are internal to
// each compiler, so hashing them would measure the id assignment, not the
// hasher.

seeds := []uintptr{0, 1, 12345, 0xdead_beef, max(uintptr)}

show :: proc(name: string, ptr: ^$T) {
	hasher := intrinsics.type_hasher_proc(T)
	for seed in seeds {
		h := hasher(rawptr(ptr), seed)
		fmt.printf("%-22s|%d|%016x\n", name, seed, u64(h))
	}
}

Color :: enum u8 { Red, Green, Blue }
Signed :: enum i16 { Neg = -5, Zero = 0, Pos = 7 }
Flag :: enum u8 { A, B, C }
Flags :: bit_set[Flag; u8]

Padded :: struct { a: u8, b: u32, c: u16 }
Nested :: struct { p: Padded, s: string, f: f32, g: f64 }
StrFloat :: struct { s: string, f32v: f32, f64v: f64 }
Empty :: struct {}
ZField :: struct { e: Empty, x: i32 }
ZStr :: struct { s: string, e: Empty, x: i32 }
CStr_Struct :: struct { c: cstring, x: u16 }
Packed :: bit_field u16 { a: i32 | 3, b: bool | 1, c: u8 | 4 }

U :: union { i32, string, f64 }
U1 :: union { i32 }
UPtr :: union { ^int }
UF32 :: union { f32, i32, Padded }
UShared :: union #shared_nil { ^int, ^f32 }
UNested :: struct { u: U, s: string }

Distinct_Int :: distinct i32
Distinct_Str :: distinct string
Distinct_Padded :: distinct Padded

main :: proc() {
	// integers of every width
	i8v := i8(-5);          show("i8", &i8v)
	i16v := i16(-1234);     show("i16", &i16v)
	i32v := i32(-123456);   show("i32", &i32v)
	i64v := i64(-123456789); show("i64", &i64v)
	i128v := i128(-123456789123456789); show("i128", &i128v)
	u8v := u8(200);         show("u8", &u8v)
	u16v := u16(65535);     show("u16", &u16v)
	u32v := u32(4000000000); show("u32", &u32v)
	u64v := u64(1 << 63 | 7); show("u64", &u64v)
	u128v := u128(1) << 100 | 3; show("u128", &u128v)
	intv := int(-42);      show("int", &intv)
	uintv := uint(42);     show("uint", &uintv)
	upv := uintptr(0x1234_5678); show("uintptr", &upv)
	runev := rune(120);    show("rune", &runev)

	// bool / enum / bit_set / bit_field
	b := true;             show("bool-true", &b)
	b = false;             show("bool-false", &b)
	c := Color.Green;      show("enum", &c)
	sg := Signed.Neg;      show("enum-signed", &sg)
	fl := Flags{.A, .C};    show("bit_set", &fl)
	pk := Packed{a = 3, b = true, c = 9}; show("bit_field", &pk)

	// pointer values: only the stable nil pointer; a live address differs
	pv: ^int
	show("ptr-nil", &pv)

	// floats
	f16a := f16(1.5);      show("f16-1.5", &f16a)
	f16b := f16(0.0001);    show("f16-subnormal", &f16b)
	f16c := f16(-0.0);      show("f16-negzero", &f16c)
	f16d := transmute(f16)u16(0x7e01); show("f16-nan", &f16d)
	f16e := transmute(f16)u16(0x7c00); show("f16-inf", &f16e)
	f32a := f32(1.5);      show("f32-1.5", &f32a)
	f32b := f32(-0.0);     show("f32-negzero", &f32b)
	f32c := f32(0.0);      show("f32-zero", &f32c)
	f32d := transmute(f32)u32(0x7fc0_0001); show("f32-nan", &f32d)
	f32e := f32(math.INF_F32); show("f32-inf", &f32e)
	f64a := f64(1.5);      show("f64-1.5", &f64a)
	f64b := f64(-0.0);     show("f64-negzero", &f64b)
	f64c := f64(0.0);      show("f64-zero", &f64c)
	f64d := transmute(f64)u64(0x7ff8_0000_0000_0001); show("f64-nan", &f64d)
	f64e := f64(math.INF_F64); show("f64-inf", &f64e)
	f64f := f64(-math.INF_F64); show("f64-neginf", &f64f)

	// strings, cstrings: branch-covering lengths
	strs := []string{"", "a", "ab", "abc", "abcd", "abcde", "abcdefg", "abcdefgh",
		"abcdefghi", "0123456789abcde", "0123456789abcdef", "0123456789abcdefg"}
	for s, i in strs {
		name := fmt.tprintf("string-%d", i)
		show(name, &strs[i])
	}
	cstrs := []cstring{"", "a", "ab", "abc", "abcd", "abcde", "abcdefgh", "abcdefghi", "0123456789abcdef"}
	for s, i in cstrs {
		name := fmt.tprintf("cstring-%d", i)
		show(name, &cstrs[i])
	}
	nilcs: cstring
	show("cstring-nil", &nilcs)

	// string16 / cstring16
	s16 := string16("abcdef")
	show("string16", &s16)
	s16b := string16("")
	show("string16-empty", &s16b)
	s16c := string16("0123456789abcdefg")
	show("string16-long", &s16c)
	cs16 := cstring16("abcdef")
	show("cstring16", &cs16)
	cs16b := cstring16("")
	show("cstring16-empty", &cs16b)

	// arrays
	a1: [4]u8 = {1, 2, 3, 4};         show("array-4-u8", &a1)
	a2: [3]i32 = {-1, 0, 1};          show("array-3-i32", &a2)
	a3: [3]f32 = {1, -0.0, 2.5};      show("array-3-f32", &a3)
	a4: [2]Padded = {{1, 2, 3}, {4, 5, 6}}; show("array-2-padded", &a4)
	a5: [2]f64 = {1.5, -0.0};         show("array-2-f64", &a5)

	// structs
	pd := Padded{1, 0x11223344, 5};   show("padded", &pd)
	pd0: Padded;                     show("padded-zero", &pd0)
	bytes: [size_of(Padded)]u8
	pd2 := transmute(Padded)bytes;    show("padded-raw-zero", &pd2)
	fill := [size_of(Padded)]u8{0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66}
	pd3 := transmute(Padded)fill;     show("padded-raw-nonzero", &pd3)
	n := Nested{{1, 2, 3}, "hi", 1.25, -0.0}; show("nested", &n)
	sf := StrFloat{"abc", 1.5, 2.5};   show("strfloat", &sf)
	zf := ZField{{}, 7};              show("zero-field-struct", &zf)
	zs := ZStr{"xy", {}, 8};          show("zero-field-nonsimple", &zs)
	css := CStr_Struct{"xyz", 9};     show("cstring-struct", &css)
	dp := Distinct_Padded{7, 8, 9};   show("distinct-padded", &dp)

	// unions
	un: U
	show("union-nil", &un)
	un = i32(7);                     show("union-i32", &un)
	un = "hello";                    show("union-string", &un)
	un = f64(-0.0);                  show("union-f64-negzero", &un)
	un1: U1
	show("union1-nil", &un1)
	un1 = i32(3);                    show("union1-i32", &un1)
	up: UPtr
	show("union-ptr-nil", &up)
	upt: ^int
	up = upt;                        show("union-ptr-target", &up)
	uf := UF32(f32(-0.0));            show("union-f32-negzero", &uf)
	uf = i32(5);                     show("union-f32-i32", &uf)
	uf = Padded{1, 2, 3};             show("union-f32-struct", &uf)
	us: UShared
	show("union-shared-nil", &us)
	us = upt;                        show("union-shared-ptr", &us)
	unest := UNested{u = "in-union", s = "field"}; show("union-nested-struct", &unest)

	// complex / quaternion
	c32 := complex32(complex(f16(1.5), f16(2.5))); show("complex32", &c32)
	c64 := complex64(complex(f32(1.5), f32(2.5))); show("complex64", &c64)
	c128 := complex128(complex(1.5, -0.0));        show("complex128-negzero", &c128)
	q64 := quaternion64(quaternion(imag = f16(2), jmag = f16(3), kmag = f16(4), real = f16(1)))
	show("quaternion64", &q64)
	q128 := quaternion128(quaternion(imag = f32(2.5), jmag = f32(3.5), kmag = f32(4.5), real = f32(1.5)))
	show("quaternion128", &q128)
	q256 := quaternion256(quaternion(imag = 2.5, jmag = 3.5, kmag = 4.5, real = 1.5))
	show("quaternion256", &q256)

	// SIMD / matrix
	v1 := #simd[4]f32{1, -0.0, 3, 4};  show("simd4-f32", &v1)
	v2 := #simd[2]f64{1.5, -0.0};      show("simd2-f64", &v2)
	v3 := #simd[4]i32{1, 2, 3, 4};     show("simd4-i32", &v3)
	v4 := #simd[2]f16{1.5, -0.0};      show("simd2-f16", &v4)
	m1 := matrix[2, 3]f32{1, 2, 3, 4, 5, 6}; show("matrix-2x3-f32", &m1)
	m2 := matrix[2, 2]f64{1.5, -0.0, 3.5, 4.5}; show("matrix-2x2-f64", &m2)
	m3 := matrix[3, 2]f64{1, 2, 3, 4, 5, 6}; show("matrix-3x2-f64", &m3)
	m4 := #row_major matrix[2, 3]f32{1, 2, 3, 4, 5, 6}; show("matrix-rowmajor-f32", &m4)

	// distinct
	di := Distinct_Int(-9);          show("distinct-int", &di)
	ds := Distinct_Str("distinct!");  show("distinct-string", &ds)
}'

# Nested hasher helpers must be materialized before the outer helper starts
# emitting: ensuring them from the middle of the body appended their text
# inside the outer helper's span, the nested prologue overwrote the outer's
# frame slots, and quaternion64's hasher jumped through a zero pointer.
build_and_run_output hasher_nested_component 0 $'quaternion64          |0|25bda3004b46a6f3
complex128-negzero    |0|307784ab7ac30f6f' 'package main

import "core:fmt"
import "base:intrinsics"

show :: proc(name: string, ptr: ^$T) {
	h := intrinsics.type_hasher_proc(T)
	fmt.printf("%-22s|%d|%016x\n", name, 0, u64(h(rawptr(ptr), 0)))
}

main :: proc() {
	q := quaternion64(quaternion(imag = f16(2), jmag = f16(3), kmag = f16(4), real = f16(1)))
	show("quaternion64", &q)
	c := complex128(complex(1.5, -0.0))
	show("complex128-negzero", &c)
}'

# A #load without an explicit type may not be the operand of cast/transmute:
# the file would be read as the target type, so the reference requires the
# type on the #load itself.
LOAD_CAST_FIX="$TMP/load_cast_fix"
mkdir -p "$LOAD_CAST_FIX"
printf '12345678' > "$LOAD_CAST_FIX/eight.txt"
cat > "$LOAD_CAST_FIX/main.odin" <<'EOF'
package main
main :: proc() {
	a := transmute([]u32)#load("eight.txt")
	b := cast([]u32)#load("eight.txt")
	_, _ = a, b
}
EOF
if odinc_bin build "$LOAD_CAST_FIX/main.odin" -o "$LOAD_CAST_FIX/prog" >"$LOAD_CAST_FIX/out" 2>"$LOAD_CAST_FIX/err"; then
	fail_echo "FAIL load_cast_without_type: expected compile failure" >&2
	fail=$((fail + 1))
elif ! grep -q "cannot be applied to a '#load' without an explicit type" "$LOAD_CAST_FIX/err"; then
	fail_echo "FAIL load_cast_without_type: missing diagnostic" >&2
	cat "$LOAD_CAST_FIX/err" >&2
	fail=$((fail + 1))
else
	echo "ok   load_cast_without_type (rejected)"
	pass=$((pass + 1))
fi

# #load_directory embeds the regular files of a directory (sorted by name,
# subdirectories skipped) as a []File_Info.
LOAD_DIR_FIX="$TMP/load_dir_fix"
mkdir -p "$LOAD_DIR_FIX/data/sub"
printf 'hello' > "$LOAD_DIR_FIX/data/b.txt"
printf 'xy' > "$LOAD_DIR_FIX/data/a.txt"
printf 'zzz' > "$LOAD_DIR_FIX/data/sub/c.txt"
cat > "$LOAD_DIR_FIX/main.odin" <<'EOF'
package main
D := #load_directory("data")
sub := #load_directory("data/sub")
U16S := #load("data/b.txt", []u16) // 5 bytes: two u16 elements
main :: proc() -> int {
	if len(D) != 2 { return 1 }
	if D[0].name != "a.txt" || string(D[0].data) != "xy" { return 2 }
	if D[1].name != "b.txt" || string(D[1].data) != "hello" { return 3 }
	if len(sub) != 1 || sub[0].name != "c.txt" || string(sub[0].data) != "zzz" { return 4 }
	if len(U16S) != 2 { return 5 }
	return 42
}
EOF
run_package_program load_directory_files "$LOAD_DIR_FIX" 42 ""

# #load_directory is usable inside a procedure (not only as a global): the
# entries live in backing globals and the local is a slice of them.
LOAD_DIR_PROC_FIX="$TMP/load_dir_proc_fix"
mkdir -p "$LOAD_DIR_PROC_FIX/data"
printf 'hello' > "$LOAD_DIR_PROC_FIX/data/b.txt"
printf 'xy' > "$LOAD_DIR_PROC_FIX/data/a.txt"
cat > "$LOAD_DIR_PROC_FIX/main.odin" <<'EOF'
package main
count_entries :: proc() -> (n: int, first: string, second: string) {
	entries := #load_directory("data")
	if len(entries) != 2 { return -1, "", "" }
	return len(entries), entries[0].name + ":" + string(entries[0].data), entries[1].name + ":" + string(entries[1].data)
}
main :: proc() -> int {
	n, a, b := count_entries()
	if n != 2 { return 1 }
	if a != "a.txt:xy" { return 2 }
	if b != "b.txt:hello" { return 3 }
	return 42
}
EOF
run_package_program load_directory_in_proc "$LOAD_DIR_PROC_FIX" 42 ""

# A constant string expression ("a" + "b", a #directory prefix) implicitly
# converts to cstring, for a variadic element and for a plain parameter.
build_and_run const_string_to_cstring 42 'package main
SUFFIX :: "/b"
take :: proc(s: cstring) -> bool {
	return s == "a/b"
}
collect :: proc(args: ..cstring) -> int {
	if len(args) != 2 { return 1 }
	if args[0] == nil || args[1] != nil { return 2 }
	return 42
}
main :: proc() -> int {
	if !take("a" + SUFFIX) { return 3 }
	return collect("a" + SUFFIX, nil)
}'

# A foreign procedure call accepts a constant string expression for a
# cstring parameter.
build_and_run_output foreign_variadic_const_cstring 0 "ok" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() {
	puts("o" + "k")
}'

# A foreign procedure parameter default is checked at every call site that
# omits it, so the entities it references must survive reachability pruning.
build_and_run foreign_default_reaches_referenced_proc 42 'package main

foreign import libc "system:c"
foreign libc {
	qsort :: proc(base: rawptr, nmemb: int, size: int, compar: proc "c" (rawptr, rawptr) -> int = cmp_int) ---
}

cmp_int :: proc "c" (a, b: rawptr) -> int {
	return (^int)(a)^ - (^int)(b)^
}

main :: proc() -> int {
	arr := [4]int{4, 1, 3, 2}
	qsort(raw_data(arr[:]), len(arr), size_of(int))
	for v, i in arr {
		if v != i + 1 { return i + 1 }
	}
	return 42
}'

# @(link_name=EXPR) is a constant expression, not just a literal: a named
# constant and a concatenation both resolve to the external symbol.
build_and_run_output link_name_const_expr 0 "3 0" 'package main

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
	@(link_name=NAME_LEN) my_len :: proc(s: cstring) -> int ---
	@(link_name="str" + "cmp") my_cmp :: proc(a, b: cstring) -> int ---
}

NAME_LEN :: "strlen"

main :: proc() {
	if my_len("abc") == 3 && my_cmp("x", "x") == 0 {
		puts("3 0")
	}
}'

# #location of an entity (and of the call site) is usable in globals and
# expressions, and both agree.
build_and_run location_global_and_expr 42 'package main
first :: proc() -> int { return 1 }
loc_first := #location(first)
main :: proc() -> int {
	if loc_first != #location(first) { return 1 }
	here := #location()
	if here.line <= loc_first.line { return 2 }
	if here.file_path != loc_first.file_path { return 3 }
	return 42
}'

# An array of matrices combines with a matrix (or another such array) element
# by element, compound assignment included.
build_and_run matrix_array_broadcast 42 'package main
M :: matrix[2,2]f32
main :: proc() -> int {
	a := [2]M{{0, 1, 2, 3}, {4, 5, 6, 7}}
	b := M{10, 10, 10, 10}
	apb := a + b
	if apb[0][0,0] != 10 || apb[0][0,1] != 11 || apb[1][1,1] != 17 { return 1 }
	bma := b - a
	if bma[0][0,1] != 9 || bma[1][1,1] != 3 { return 2 }
	abm := a * b
	if abm[0][0,0] != 10 || abm[0][1,1] != 50 || abm[1][0,0] != 90 { return 3 }
	ba := b * a
	if ba[0][0,0] != 20 || ba[1][0,1] != 120 { return 4 }
	aa := a * a
	if aa[0][0,1] != 3 || aa[1][0,1] != 55 { return 5 }
	a *= b
	if a[0][0,0] != 10 || a[0][1,1] != 50 { return 6 }
	return 42
}'

# A file-private call name ends in "$fileN": the last-segment base-name
# fallback must not match an unrelated procedure that shares that suffix.
build_and_run file_private_base_collision 42 'package main
@(private="file")
U :: union { int }
@(private="file")
take :: proc(count: int) -> int { return count + 100 }
main :: proc() -> int {
	x: U = U(5)
	v, ok := x.(int)
	if !ok { return 1 }
	if v != 5 { return 2 }
	if take(3) != 103 { return 3 }
	return 42
}'

# bit_field member constants and promoted members through `using` extract
# their bits from the storage word (reads and keyed writes).
build_and_run bit_field_members_through_using 42 'package main
Bits :: struct {
	using a: bit_field u32 { x: u32 | 16, y: u32 | 16 },
	w: int,
}
BITS :: Bits{y = 2, x = 1, w = 3}
BF :: bit_field u32 { p: u32 | 16, q: u32 | 16 }
C1 :: BF{p = 5}
C2 :: BF{q = 9}
main :: proc() -> int {
	v := BITS
	if v.x != 1 || v.y != 2 || v.w != 3 { return 1 }
	if C1.p != 5 || C1.q != 0 { return 2 }
	if C2.p != 0 || C2.q != 9 { return 3 }
	n := u32(7)
	r := Bits{x = n, w = int(n)}
	if r.x != 7 || r.y != 0 || r.w != 7 { return 4 }
	return 42
}'

# Default argument values may name the procedure's polymorphic parameters.
build_and_run default_arg_poly_param 42 'package main
typed_conversion :: proc($T: typeid, x: T = T(3), y: T = cast(T)4) -> T { return x + y }
untyped_conversion :: proc($T: typeid, x := T(3)) -> T { return x }
main :: proc() -> int {
	if typed_conversion(int) != 7 { return 1 }
	if untyped_conversion(int) != 3 { return 2 }
	return 42
}'

# `using` on an array field promotes its elements as x/y/z/w (and r/g/b/a),
# in selectors and keyed struct literals.
build_and_run using_array_promoted_fields 42 'package main
Vec :: struct { using p: [3]f32, w: f32 }
VEC :: Vec{y = 2, w = 4}
main :: proc() -> int {
	v: Vec
	v.x = 1
	v.z = 2
	if v.p[0] != 1 || v.p[2] != 2 { return 1 }
	w := Vec{x = 1, z = 2, w = 4}
	if w.p[0] != 1 || w.p[2] != 2 || w.w != 4 { return 2 }
	if VEC.p != ([3]f32{0, 2, 0}) || VEC.w != 4 { return 3 }
	return 42
}'

# A value converts to a union variant it coerces to (an integer scalar
# broadcast into an array variant).
build_and_run union_array_variant_broadcast 42 'package main
Target :: union { []int, [2]u32 }
main :: proc() -> int {
	assigned: Target = 8192
	v, ok := assigned.([2]u32)
	if !ok || v[0] != 8192 || v[1] != 8192 { return 1 }
	return 42
}'

# An explicit array cast converts element-wise instead of transmuting a
# same-sized image.
build_and_run array_cast_elementwise 42 'package main
main :: proc() -> int {
	b := [2][2]u64{{1, 2}, {3, 4}}
	y := cast([2][2]f64)b
	if y[0][0] != 1.0 || y[1][0] != 3.0 || y[1][1] != 4.0 { return 1 }
	a := [2][2]i32{{1, 2}, {3, 4}}
	x := cast([2][2]int)a
	if x[1][1] != 4 || x[0][1] != 2 { return 2 }
	return 42
}'

# offset_of of a selector on a value.
build_and_run offset_of_selector 42 'package main
Foo :: struct { bar: u8, value: u32 }
main :: proc() -> int {
	foo: Foo
	if offset_of(foo.value) != 4 { return 1 }
	if offset_of(foo.bar) != 0 { return 2 }
	return 42
}'

# [T]int where a $T: typeid parameter is instantiated with an enum type.
build_and_run enum_type_param_array_len 42 'package main
import "base:intrinsics"
E :: enum { A, B, C }
f :: proc($T: typeid) -> int where intrinsics.type_is_enum(T) {
	a: [T]int
	return len(a)
}
main :: proc() -> int {
	if f(E) != 3 { return 1 }
	return 42
}'

# A parenthesized callee naming a polymorphic procedure is a call, not a cast,
# also for file-private procedures.
build_and_run paren_poly_callee 42 'package main
@(private="file")
double :: proc(x: $T) -> T { return x * 2 }
main :: proc() -> int {
	if ((double))(f32(1.5)) != 3.0 { return 1 }
	if (double)(int(2)) != 4 { return 2 }
	return 42
}'

# A disabled procedure keeps its signature; its instantiated body is not
# checked (and a disabled procedure may not return values).
build_and_run disabled_poly_proc_body 42 'package main
@(disabled = true)
disabled_poly :: proc(x: $T) {
	undefined_in_disabled_body()
}
main :: proc() -> int {
	disabled_poly(3)
	return 42
}'
expect_reject disabled_proc_with_returns "may not have any return values" 'package main
@(disabled = true)
dp :: proc() -> int { return 1 }
main :: proc() {}'

# A scalar converts to the diagonal matrix.
build_and_run matrix_scalar_cast 42 'package main
main :: proc() -> int {
	m := (matrix[2,2]f32)(f32(2))
	if m[0,0] != 2 || m[1,1] != 2 || m[0,1] != 0 { return 1 }
	return 42
}'

# A keyed fixed capacity dynamic literal has length one past its highest given
# index, not the number of given values.
build_and_run fixed_cap_dynamic_keyed_len 42 'package main
main :: proc() -> int {
	x := [dynamic; 8]int{3 = 5}
	if len(x) != 4 || cap(x) != 8 { return 1 }
	if x[0] != 0 || x[3] != 5 { return 2 }
	y := [dynamic; 8]int{7 = 9}
	if len(y) != 8 || y[7] != 9 { return 3 }
	return 42
}'

build_and_run overflow128_intrinsics 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	p, o := intrinsics.overflow_mul(min(i128), -1)
	if !o || p != min(i128) { return 1 }
	p, o = intrinsics.overflow_mul(max(i128), -1)
	if o || p != min(i128) + 1 { return 2 }
	p, o = intrinsics.overflow_mul(i128(1) << 64, i128(1) << 63)
	if !o || p != min(i128) { return 3 }
	p, o = intrinsics.overflow_add(max(i128), 1)
	if !o || p != min(i128) { return 4 }
	p, o = intrinsics.overflow_sub(min(i128), 1)
	if !o || p != max(i128) { return 5 }
	if intrinsics.read_cycle_counter() < 0 { return 6 }
	return 42
}'

build_and_run cstring_content_compare 42 'package main
main :: proc() -> int {
	a: [8]byte = {104, 101, 108, 108, 111, 0, 0, 0}
	b: [8]byte = {104, 101, 108, 108, 111, 0, 0, 0}
	x := cstring(raw_data(a[:]))
	y := cstring(raw_data(b[:]))
	if x != y { return 1 }
	if x < y || x > y { return 2 }
	b[4] = 112
	if !(x < y) || x == y { return 3 }
	n: cstring = nil
	e: cstring = ""
	if !(n < e) || n == e || e < n { return 4 }
	if !(n == nil) || n != nil { return 5 }
	return 42
}'

build_and_run soa_chained_index_write 42 'package main
main :: proc() -> int {
	fw: #soa[3][4]u16
	fw[1][0] = 5
	k := 2
	fw[1][k] = 6
	if &fw[1][2] != &fw.z[1] { return 1 }
	pw := &fw[1][2]
	pw^ = 60
	if fw.z[1] != 60 { return 2 }
	ep := &fw[1]
	ep[0] = 100
	if fw.x[1] != 100 { return 3 }
	nested: #soa[2][3][2]u16
	nested[1] = [3][2]u16{{1, 2}, {3, 4}, {5, 6}}
	pn := &nested[1]
	pn[0][1] = 60
	if nested.x[1][1] != 60 { return 4 }
	return 42
}'

build_and_run soa_for_ref_addr_merge 42 'package main
main :: proc() -> int {
	S :: struct { a: int, b: int }
	s: #soa[2]S = {{a = 1, b = 2}, {a = 3, b = 4}}
	for &v, i in s {
		p := &v
		p.b += 10 * (i + 1)
	}
	if s.b[0] != 12 || s.b[1] != 24 { return 1 }
	q := &s[0]
	for &v in s { q = &v }
	q.a = 30
	if s.a[1] != 30 { return 2 }
	return 42
}'

build_and_run soa_column_range_len 42 '#+feature dynamic-literals
package main
main :: proc() -> int {
	V :: struct { x: f32, y: u8 }
	array := #soa[dynamic; 8]V{{1, 1}, {2, 2}, {3, 3}}
	if len(array.x) != 3 { return 1 }
	count := 0
	for _ in array.x { count += 1 }
	if count != 3 { return 2 }
	count = 0
	#unroll(2) for _ in array.x { count += 1 }
	if count != 3 { return 3 }
	return 42
}'

# A column of an #soa slice/dynamic/fixed-capacity array is a slice of the
# array's own `len` elements (not of the inline capacity), reachable through
# a pointer and through `using`.
build_and_run soa_column_slice_view 42 '#+feature dynamic-literals
#+feature using-stmt
package main

P :: struct { x, y: f32 }

sum :: proc(xs: []f32) -> (total: f32) {
	for x in xs { total += x }
	return
}

scale :: proc(using c: ^#soa[dynamic; 4]P, k: f32) -> int {
	for &v in y { v *= k }
	return len(x)
}

main :: proc() -> int {
	array := #soa[dynamic; 4]P{{1, 2}, {3, 4}}
	if len(array.x) != 2 { return 1 }
	if len(array.x[:]) != 2 { return 2 }
	if sum(array.x) != 4 { return 3 }
	if raw_data(array.y) != rawptr(&array.y[0]) { return 4 }

	sub := array.x[0:1]
	if len(sub) != 1 || sub[0] != 1 { return 5 }

	if scale(&array, 2) != 2 { return 6 }
	if array.y[1] != 8 { return 7 }

	d: #soa[dynamic]P
	defer delete(d)
	append(&d, P{1, 2}, P{3, 4})
	if len(d.x) != 2 { return 8 }
	for &x in d.x { x += 10 }
	if d[1].x != 13 { return 9 }
	return 42
}'

# Column indexing and slicing are bounds checked against the column's `len`
# (a slice of the array), so an index at capacity but past len fails.
build_and_run soa_column_bounds_index 1 'package main
P :: struct { x, y: f32 }
main :: proc() -> int {
	array := #soa[dynamic; 4]P{{1, 2}, {3, 4}}
	n := len(array)
	array.y[n] = 1
	return 42
}'

build_and_run soa_column_bounds_slice 1 'package main
P :: struct { x, y: f32 }
main :: proc() -> int {
	array := #soa[dynamic; 4]P{{1, 2}, {3, 4}}
	hi := 3
	_ = array.x[0:hi]
	return 42
}'

# An #soa type first built while its element type was incomplete keeps a
# column layout and size from the partial element; the final layout must
# count every column and feed dependent struct sizes.
build_and_run soa_recursive_layout 42 'package main
import "base:runtime"
_ :: runtime
A :: struct { b: #soa[dynamic]B }
B :: struct { a: A, v: f64 }
main :: proc() -> int {
	if size_of(A) != 48 { return 1 }
	if size_of(B) != 56 { return 2 }
	a: A
	resize(&a.b, 2)
	resize(&a.b, 4)
	if len(a.b) != 4 { return 3 }
	if len(a.b.a) != 4 || len(a.b.v) != 4 { return 4 }
	return 42
}'

# Every result of a multi-return call reaches @(deferred_out) unchanged: the
# values are copied out of the return buffer at the call, not read back when
# the deferred call runs at the end of the scope.
build_and_run deferred_out_multi_args 42 'package main
total: int
@(deferred_out=end_three)
start_three :: proc() -> (int, int, int) { return 11, 22, 33 }
end_three :: proc(a, b, c: int) { total = a*10000 + b*100 + c }
main :: proc() -> int {
	{
		x, y, z := start_three()
		if x != 11 || y != 22 || z != 33 { return 1 }
	}
	if total != 112233 { return 2 }
	return 42
}'

# A call with an associated deferred procedure may not appear where it might
# not be evaluated: the deferred call runs at scope exit regardless.
expect_reject deferred_call_in_ternary "not allowed within ternary expressions" 'package main
@(deferred_out = finish)
start :: proc(x: int) -> int { return x }
finish :: proc(_: int) {}
main :: proc() {
	flag := true
	_ = start(1) if flag else 2
}'

expect_reject deferred_call_in_or_else "not allowed on the right-hand side of 'or_else'" 'package main
@(deferred_out = finish)
start :: proc(x: int) -> int { return x }
finish :: proc(_: int) {}
maybe :: proc(x: int) -> (int, bool) { return x, x > 0 }
main :: proc() {
	_ = maybe(1) or_else start(2)
}'

# @(deferred_out) runs at scope exit with the call's results,
# @(deferred_in_out) with its inputs and results.
build_and_run deferred_out_in_out 42 'package main
total: int
@(deferred_out=end_single)
start_single :: proc() -> int { return 5 }
end_single :: proc(v: int) { total = total*10 + v }
@(deferred_in_out=end_in_out)
start_in_out :: proc(n: int) -> int { return n*2 }
end_in_out :: proc(n, doubled: int) { total = total*10 + n*100 + doubled }
main :: proc() -> int {
	{
		x := start_single()
		if x != 5 { return 1 }
	}
	if total != 5 { return 2 }
	{
		d := start_in_out(3)
		if d != 6 { return 3 }
	}
	if total != 356 { return 4 }
	return 42
}'

# A defer before a diverging call at the end of the scope never runs: the
# reference reports it instead of silently dropping it.
expect_reject unreachable_defer "Unreachable defer statement" 'package main
dummy :: proc() {}
f :: proc() {
	defer dummy()
	x := 1
	_ = x
	unreachable()
}
main :: proc() { f() }'

# A diverging call in the middle of a statement list leaves the rest dead:
# the reference rejects it (panic/unreachable, a `-> !` call, and a call
# through a `proc() -> !` value all diverge).
expect_reject diverging_stmt_after_call "Statements after a diverging procedure call" 'package main
die :: proc() -> ! { panic("boom") }
main :: proc() {
	die()
	x := 1
	_ = x
}'

expect_reject diverging_stmt_after_panic "Statements after a diverging procedure call" 'package main
main :: proc() {
	if true {
		panic("boom")
		x := 1
		_ = x
	}
}'

expect_reject diverging_stmt_after_value_call "Statements after a diverging procedure call" 'package main
die :: proc() -> ! { panic("boom") }
main :: proc() {
	f: proc() -> ! = die
	f()
	x := 1
	_ = x
}'

# ... also inside a taken `when` branch.
expect_reject diverging_stmt_after_call_when "Statements after a diverging procedure call" 'package main
die :: proc() -> ! { panic("boom") }
main :: proc() {
	when true {
		die()
		x := 1
		_ = x
	}
}'

# Constant declarations after the diverging call do not count as statements...
build_and_run diverging_stmt_then_consts 42 'package main
die :: proc() -> ! { panic("boom") }
f :: proc() {
	die()
	X :: 1
	Y :: 2
}
main :: proc() -> int {
	return 42
}'
build_and_run_ssa diverging_stmt_then_consts 42 'package main
die :: proc() -> ! { panic("boom") }
f :: proc() {
	die()
	X :: 1
	Y :: 2
}
main :: proc() -> int {
	return 42
}'

# ... and a diverging call that ends its branch is fine.
build_and_run diverging_stmt_ends_branch 42 'package main
die :: proc() -> ! { panic("boom") }
main :: proc() -> int {
	if false {
		die()
	}
	return 42
}'
build_and_run_ssa diverging_stmt_ends_branch 42 'package main
die :: proc() -> ! { panic("boom") }
main :: proc() -> int {
	if false {
		die()
	}
	return 42
}'

expect_reject unreachable_deferred_call "Unreachable deferred procedure call" 'package main
@(deferred_out = finish)
start :: proc(x: int) -> int { return x }
finish :: proc(_: int) {}
main :: proc() {
	_ = start(1)
	unreachable()
}'

# A defer reachable through an earlier or_return is NOT unreachable, even when
# the scope also ends in a diverging call.
build_and_run defer_reachable_through_or_return 42 'package main
Pair :: struct { x: int }
maybe_fail :: proc() -> (int, bool) { return 0, false }
dummy :: proc() {}
f1 :: proc() -> (n: int, ok: bool) {
	defer dummy()
	n = maybe_fail() or_return
	unreachable()
}
f2 :: proc() -> (p: Pair, ok: bool) {
	defer dummy()
	p = Pair{maybe_fail() or_return}
	unreachable()
}
main :: proc() -> int {
	_, _ = f1()
	_, _ = f2()
	return 42
}'

# type_soa_field_sizes has one entry per column, `#soa_split` fields and
# array elements expanded.
build_and_run soa_field_sizes_split 42 'package main
import "base:intrinsics"
Split_Vec :: struct { x, y, z: f32 }
Split_Particle :: struct {
	#soa_split pos: Split_Vec,
	#soa_split col: [4]u8,
	mass: f32,
	id: int,
}
main :: proc() -> int {
	got := intrinsics.type_soa_field_sizes(#soa[]Split_Particle)^
	want := [9]int{4, 4, 4, 1, 1, 1, 1, 4, 8}
	if got != want { return 1 }
	if len(intrinsics.type_soa_field_sizes(#soa[dynamic]Split_Particle)^) != 9 { return 2 }
	return 42
}'

# type_soa_field_sizes returns one cached table per element type: every call
# and every #soa wrapper of the same element type yields the same pointer.
build_and_run soa_field_sizes_identity 42 'package main
import "base:intrinsics"
Soa_Mixed :: struct {
	a: u8,
	b: f64,
	c: [3]u16,
	d: struct { x, y: i32 },
}
main :: proc() -> int {
	sizes := intrinsics.type_soa_field_sizes(#soa[dynamic]Soa_Mixed)
	want := [4]int{1, 8, 6, 8}
	if sizes^ != want { return 1 }
	if intrinsics.type_soa_field_sizes(#soa[dynamic]Soa_Mixed) != sizes { return 2 }
	if intrinsics.type_soa_field_sizes(#soa[]Soa_Mixed) != sizes { return 3 }
	if intrinsics.type_soa_field_sizes(#soa[7]Soa_Mixed) != sizes { return 4 }
	want2 := [3]int{8, 8, 8}
	if intrinsics.type_soa_field_sizes(#soa[][3]f64)^ != want2 { return 5 }
	return 42
}'

# `#unroll(N)` third loop variable `lane`: the iteration index within the
# unroll group, i.e. index % N (the oracle's observable value for both the
# default tail=.Loop and tail=.Unrolled).
build_and_run unroll_lane_slice 42 'package main
main :: proc() -> int {
	s := []int{10, 20, 30, 40, 50}
	lanes, sum := 0, 0
	#unroll(2) for v, i, lane in s {
		if lane != i % 2 { return 1 }
		lanes = lanes*10 + lane
		sum += v
	}
	if lanes != 1010 { return 2 }
	if sum != 150 { return 3 }
	return 42
}'

build_and_run unroll_lane_array 42 'package main
main :: proc() -> int {
	a := [5]int{10, 20, 30, 40, 50}
	lanes := 0
	#unroll(3) for v, i, lane in a {
		if lane != i % 3 { return 1 }
		lanes = lanes*10 + lane
	}
	if lanes != 1201 { return 2 }
	return 42
}'

build_and_run unroll_lane_dynarray 42 'package main
main :: proc() -> int {
	d := make([dynamic]int)
	defer delete(d)
	for x in 1..=5 { append(&d, x) }
	lanes := 0
	#unroll(2) for v, i, lane in d {
		if lane != i % 2 { return 1 }
		lanes = lanes*10 + lane
	}
	if lanes != 1010 { return 2 }
	return 42
}'

build_and_run unroll_lane_soa 42 'package main
V :: struct { x: int, y: int }
main :: proc() -> int {
	a: #soa[5]V
	for i in 0..<5 { a[i] = {i, i*2} }
	lanes := 0
	#unroll(2) for &v, i, lane in a {
		if lane != i % 2 { return 1 }
		v.x += 10
		lanes = lanes*10 + lane
	}
	if lanes != 1010 { return 2 }
	for i in 0..<5 { if a.x[i] != i + 10 { return 3 } }
	return 42
}'

build_and_run unroll_lane_enum 42 'package main
Letter :: enum {A, B, C, D, E}
main :: proc() -> int {
	lanes := 0
	#unroll(2) for v, i, lane in Letter {
		if int(v) != i { return 1 }
		if lane != i % 2 { return 2 }
		lanes = lanes*10 + lane
	}
	if lanes != 1010 { return 3 }
	return 42
}'

build_and_run unroll_lane_range 42 'package main
main :: proc() -> int {
	n := 5
	lanes := 0
	#unroll(2) for v, i, lane in 0..<n {
		if v != i { return 1 }
		if lane != i % 2 { return 2 }
		lanes = lanes*10 + lane
	}
	if lanes != 1010 { return 3 }
	return 42
}'

build_and_run unroll_lane_blank 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4}
	lanes := 0
	#unroll(2) for _, _, lane in s {
		lanes = lanes*10 + lane
	}
	if lanes != 101 { return 1 }
	return 42
}'

build_and_run unroll_lane_n1 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3}
	#unroll(1) for v, i, lane in s {
		if lane != 0 { return 1 }
	}
	return 42
}'

build_and_run unroll_lane_gt_len 42 'package main
main :: proc() -> int {
	s := []int{7, 8}
	#unroll(4) for v, i, lane in s {
		if lane != i { return 1 }
	}
	return 42
}'

build_and_run unroll_tail_args 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4}
	lanes := 0
	#unroll(2, tail=.Unrolled) for v, i, lane in s {
		if lane != i % 2 { return 1 }
		lanes = lanes*10 + lane
	}
	if lanes != 101 { return 2 }
	lanes = 0
	#unroll(2, tail=.None) for v, i, lane in s {
		if lane != i % 2 { return 3 }
		lanes = lanes*10 + lane
	}
	if lanes != 101 { return 4 }
	return 42
}'

build_and_run unroll_enum_two_names 42 'package main
Letter :: enum {A, B, C}
main :: proc() -> int {
	for v, i in Letter {
		if int(v) != i { return 1 }
	}
	return 42
}'

# For-in loop variables are immutable entities (value, index, lane, map key,
# map value): no assignment, field assignment or address-of, in any scope.
# A `&` loop variable is a reference and stays mutable, and indexing or a
# pointer field access reaches mutable storage.
build_and_run loop_var_ref_mutable 42 'package main
S :: struct { x: int }
main :: proc() -> int {
	a := []int{1, 2, 3}
	for &v, i in a { v = i + 10 }
	if a[0] != 10 || a[2] != 12 { return 1 }
	m := map[int]S{0 = {1}}
	defer delete(m)
	for k, &v in m { v.x = 2 }
	if m[0].x != 2 { return 2 }
	#unroll(2) for &v, i, lane in a { v = i + lane }
	return 42
}'

build_and_run loop_var_shadow 42 'package main
main :: proc() -> int {
	s := []int{1, 2}
	for v, i in s {
		v := 5
		i: int
		i = 6
		if v + i != 11 { return 1 }
	}
	return 42
}'

build_and_run loop_var_mutable_paths 42 'package main
S :: struct { x: int }
main :: proc() -> int {
	ss := [][]int{{1}, {2}}
	for v in ss { v[0] = 9 }
	if ss[0][0] != 9 { return 1 }
	ps := []^S{new(S)}
	for v in ps { v.x = 3 }
	if ps[0].x != 3 { return 2 }
	pi := []^int{new(int)}
	for v in pi { v^ = 4 }
	if pi[0]^ != 4 { return 3 }
	return 42
}'

expect_reject loop_var_assign_value "Cannot assign to 'v'" 'package main
main :: proc() {
	s := []int{1, 2}
	for v, i in s { v = 1 }
}'

expect_reject loop_var_assign_index "Cannot assign to 'i'" 'package main
main :: proc() {
	s := []int{1, 2}
	for v, i in s { i += 1 }
}'

expect_reject loop_var_assign_nested "Cannot assign to 'v'" 'package main
main :: proc() {
	s := []int{1, 2}
	for v in s { { v = 1 } }
}'

expect_reject loop_var_assign_field "Cannot assign to 'v'" 'package main
S :: struct { x: int }
main :: proc() {
	s := []S{{1}}
	for v in s { v.x = 1 }
}'

expect_reject loop_var_multi_assign "Cannot assign to 'v'" 'package main
main :: proc() {
	s := []int{1, 2}
	for v in s { a := 1; a, v = v, a }
}'

expect_reject loop_var_address "Cannot take the pointer address of 'v'" 'package main
main :: proc() {
	s := []int{1, 2}
	for v in s { p := &v; p^ = 1 }
}'

expect_reject loop_var_lane_assign "Cannot assign to 'lane'" 'package main
main :: proc() {
	s := []int{1, 2}
	#unroll(2) for v, i, lane in s { lane = 1 }
}'

expect_reject loop_var_lane_address "Cannot take the pointer address of 'lane'" 'package main
main :: proc() {
	s := []int{1, 2}
	#unroll(2) for v, i, lane in s { p := &lane; p^ = 1 }
}'

expect_reject loop_var_map_key_assign "Cannot assign to 'k'" 'package main
main :: proc() {
	m := map[int]int{}
	defer delete(m)
	for k, v in m { k = 1 }
}'

expect_reject loop_var_map_key_ref "The key variable 'k' cannot be made addressable" 'package main
main :: proc() {
	m := map[int]int{}
	defer delete(m)
	for &k, v in m { _ = k }
}'

expect_reject loop_var_index_ref "The index variable 'i' cannot be made addressable" 'package main
main :: proc() {
	s := []int{1, 2}
	for v, &i in s { _ = i }
}'

expect_reject loop_var_range_ref "the element variable 'v' cannot be made addressable" 'package main
main :: proc() {
	n := 2
	for &v in 0..<n { _ = v }
}'

expect_reject loop_var_string_ref "The element variable 'c' cannot be made addressable" 'package main
main :: proc() {
	for &c in "ab" { _ = c }
}'

expect_reject loop_var_string_assign "Cannot assign to 'c'" 'package main
main :: proc() {
	for c, i in "ab" { c = rune(120) }
}'

expect_reject loop_var_bitset_assign "Cannot assign to 'v'" 'package main
main :: proc() {
	bs: bit_set[0..<8]
	for v in bs { v = {} }
}'

expect_reject loop_var_soa_field_assign "Cannot assign to 'v'" 'package main
S :: struct { x: int }
main :: proc() {
	a: #soa[2]S
	for v in a { v.x = 1 }
}'

expect_reject loop_var_enum_assign "Cannot assign to 'v'" 'package main
E :: enum {A, B}
main :: proc() {
	for v in E { v = .A }
}'

expect_reject loop_var_range_index_assign "Cannot assign to 'i'" 'package main
main :: proc() {
	n := 2
	for v, i in 0..<n { i = 1 }
}'

# The unroll tail over a runtime length: .Loop and .Unrolled run every
# element, .None traps at the tail's first index when the count is not a
# multiple (the oracle's bounds trap; odinc aborts with a message).
build_and_run unroll_tail_loop_short 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4, 5}
	n := 0
	lanes := 0
	#unroll(2) for v, i, lane in s {
		if lane != i % 2 { return 1 }
		n += 1
		lanes = lanes*10 + lane
	}
	if n != 5 || lanes != 1010 { return 2 }
	return 42
}'

build_and_run unroll_tail_unrolled_short 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4, 5}
	n := 0
	lanes := 0
	#unroll(2, tail=.Unrolled) for v, i, lane in s {
		if lane != i % 2 { return 1 }
		n += 1
		lanes = lanes*10 + lane
	}
	if n != 5 || lanes != 1010 { return 2 }
	return 42
}'

build_and_run unroll_tail_none_multiple 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4}
	n := 0
	#unroll(2, tail=.None) for v, i, lane in s {
		if lane != i % 2 { return 1 }
		n += 1
	}
	if n != 4 { return 2 }
	s2 := []int{}
	#unroll(2, tail=.None) for v in s2 { _ = v }
	return 42
}'

expect_runtime_failure unroll_tail_none_short "Unroll tail check failed" 'package main
import "core:fmt"
main :: proc() {
	s := []int{10, 20, 30, 40, 50}
	#unroll(2, tail=.None) for v, i, lane in s {
		fmt.printfln("v=%d i=%d lane=%d", v, i, lane)
	}
}'

# A program without the runtime's tail check in reach traps without a message.
expect_trap unroll_tail_none_lt_n 132 'package main
main :: proc() {
	s := []int{1}
	#unroll(4, tail=.None) for v in s { _ = v }
}'

# The tail=.None trap is the runtime's bounds trap: SIGILL (bash reports
# 128+4 = 132), after the whole groups ran. With bounds checks off the oracle
# skips the leftover elements instead of trapping.
expect_trap trap_builtin 132 'package main
main :: proc() { trap() }
'

# debug_trap is int3, not ud2: SIGTRAP (bash reports 128+5 = 133) exactly like
# the oracle.
expect_trap debug_trap_builtin 133 'package main
import "base:intrinsics"
main :: proc() { intrinsics.debug_trap() }
'

# The same int3 through the SSA backend: Debug_Trap lowers to the Int3 MIR op.
expect_trap_flags debug_trap_builtin_ssa 133 "-backend:ssa" 'package main
import "base:intrinsics"
main :: proc() { intrinsics.debug_trap() }
'

# Integer division by zero defaults to -integer-division-by-zero:trap: the
# emitted ud2 raises SIGILL (bash reports 128+4), like the oracle, instead of
# the hardware divide's #DE (SIGFPE, 136). Both backends and both the 64-bit
# divide and the inline 128-bit path are covered.
expect_trap int_div_zero_trap 132 'package main
import "base:intrinsics"
zero: int
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := 7
	return x / d
}'

expect_trap int_div_zero_trap_128 132 'package main
import "base:intrinsics"
zero: u128
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := u128(7)
	return int(x / d)
}'

expect_trap_flags int_div_zero_trap_ssa 132 "-backend:ssa" 'package main
import "base:intrinsics"
zero: int
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := 7
	return x % d
}'

expect_trap_flags int_div_zero_trap_128_ssa 132 "-backend:ssa" 'package main
import "base:intrinsics"
zero: u128
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := u128(7)
	return int(x / d)
}'

# -integer-division-by-zero:zero: x/0 == 0 and x%0 == x%%0 == x, for 64-bit,
# 128-bit, array lanes, compound assignment and fixed-point division.
build_and_run_flags int_div_zero_mode_zero 42 '-integer-division-by-zero:zero' 'package main
import "base:intrinsics"
zero: i64
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := i64(-7)
	if x / d != 0 { return 1 }
	if x % d != -7 { return 2 }
	if x %% d != -7 { return 3 }
	if u128(5) / u128(d) != 0 { return 4 }
	a := [2]i64{-7, 7}
	b := [2]i64{d, d}
	a /= b
	if a[0] != 0 || a[1] != 0 { return 5 }
	c := i64(-9)
	c %%= d
	if c != -9 { return 6 }
	if intrinsics.fixed_point_div(i64(3) << 8, d, 8) != 0 { return 7 }
	return 42
}'

# -integer-division-by-zero:self: x/0 == x and x%0 == x%%0 == 0.
build_and_run_flags int_div_zero_mode_self 42 '-integer-division-by-zero:self' 'package main
import "base:intrinsics"
zero: i64
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := i64(-7)
	if x / d != -7 { return 1 }
	if x % d != 0 { return 2 }
	if x %% d != 0 { return 3 }
	if u128(5) / u128(d) != 5 { return 4 }
	a := [2]i64{-7, 7}
	b := [2]i64{d, d}
	a /= b
	if a[0] != -7 || a[1] != 7 { return 5 }
	c := i64(-9)
	c %%= d
	if c != 0 { return 6 }
	if intrinsics.fixed_point_div(i64(-3) << 8, d, 8) != -768 { return 7 }
	return 42
}'

# -integer-division-by-zero:all-bits: x/0 == ~T(0) and x%0 == x%%0 == x.
build_and_run_flags int_div_zero_mode_all_bits 42 '-integer-division-by-zero:all-bits' 'package main
import "base:intrinsics"
zero: i64
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := i64(-7)
	if x / d != -1 { return 1 }
	if x % d != -7 { return 2 }
	if x %% d != -7 { return 3 }
	if u128(5) / u128(d) != max(u128) { return 4 }
	a := [2]i64{-7, 7}
	b := [2]i64{d, d}
	a /= b
	if a[0] != -1 || a[1] != -1 { return 5 }
	c := i64(-9)
	c %%= d
	if c != -9 { return 6 }
	if intrinsics.fixed_point_div(u64(3) << 8, u64(d), 8) != max(u64) { return 7 }
	return 42
}'

build_and_run_flags int_div_zero_mode_zero_ssa 42 '-backend:ssa -integer-division-by-zero:zero' 'package main
import "base:intrinsics"
zero: i64
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := i64(-7)
	if x / d != 0 { return 1 }
	if x % d != -7 { return 2 }
	if u128(5) / u128(d) != 0 { return 3 }
	return 42
}'

build_and_run_flags int_div_zero_mode_all_bits_ssa 42 '-backend:ssa -integer-division-by-zero:all-bits' 'package main
import "base:intrinsics"
zero: i64
main :: proc() -> int {
	d := intrinsics.volatile_load(&zero)
	x := i64(-7)
	if x / d != -1 { return 1 }
	if x % d != -7 { return 2 }
	if u128(5) / u128(d) != max(u128) { return 3 }
	return 42
}'

# Constant folding follows the mode too (the default trap mode rejects a
# constant division by zero, covered by const_div_zero above).
build_and_run_flags int_div_zero_const_zero 42 '-integer-division-by-zero:zero' 'package main
Q :: 7 / 0
R :: 7 % 0
M :: 7 %% 0
W :: u8(200) / u8(0)
main :: proc() -> int {
	if Q != 0 { return 1 }
	if R != 7 { return 2 }
	if M != 7 { return 3 }
	if W != 0 { return 4 }
	return 42
}'

build_and_run_flags int_div_zero_const_all_bits 42 '-integer-division-by-zero:all-bits' 'package main
Q :: 7 / 0
R :: 7 % 0
M :: 7 %% 0
W :: u8(200) / u8(0)
main :: proc() -> int {
	if Q != -1 { return 1 }
	if R != 7 { return 2 }
	if M != 7 { return 3 }
	if W != 255 { return 4 }
	return 42
}'

# min(T) / -1 wraps instead of raising #DE, on both backends.
build_and_run_ssa int_div_min_neg_one_ssa 42 'package main
main :: proc() -> int {
	x := min(i64)
	d := i64(-1)
	if x / d != min(i64) { return 1 }
	if x % d != 0 { return 2 }
	return 42
}'

# A constant zero divisor is rejected at check time in the default trap mode,
# even for a runtime dividend (the runtime guard only covers non-constant
# divisors). The messages are the reference's, at the divisor.
expect_reject int_div_zero_const_divisor "Division by zero not allowed" 'package main
main :: proc() {
	x := 5
	y := x / 0
	_ = y
}'

expect_reject int_div_zero_const_divisor_rem "Division by zero through '%' not allowed" 'package main
main :: proc() {
	x := 5
	_ = x % 0
}'

expect_reject int_div_zero_const_divisor_mod "Division by zero through '%%' not allowed" 'package main
main :: proc() {
	x := 5
	_ = x %% 0
}'

expect_reject int_div_zero_const_divisor_128 "Division by zero not allowed" 'package main
main :: proc() {
	x: i128 = 5
	_ = x / 0
}'

expect_reject int_div_zero_const_divisor_compound "Division by zero not allowed" 'package main
main :: proc() {
	x := 5
	x /= 0
}'

# The non-trap modes keep their defined result for a constant zero divisor.
build_and_run_flags int_div_zero_runtime_const_zero 42 '-integer-division-by-zero:zero' 'package main
main :: proc() -> int {
	x := i64(-7)
	if x / 0 != 0 { return 1 }
	if x % 0 != -7 { return 2 }
	if x %% 0 != -7 { return 3 }
	return 42
}'

# An intrinsic taken as a value (vendor:sdl3 aliases TriggerBreakpoint to
# intrinsics.debug_trap) must resolve through its runtime/base declaration even
# though base:intrinsics is an "empty" package whose references are
# __builtin$-prefixed.
build_and_run intrinsic_proc_value_alias 0 'package main
import "base:intrinsics"
bp :: intrinsics.debug_trap
main :: proc() {
	if false {
		bp()
	}
}
'

expect_trap unroll_tail_none_traps 132 'package main
import "core:fmt"
main :: proc() {
	s := []int{10, 20, 30, 40, 50}
	#unroll(2, tail=.None) for v, i, lane in s {
		fmt.printfln("v=%d i=%d lane=%d", v, i, lane)
	}
}'

expect_trap unroll_tail_none_range_traps 132 'package main
main :: proc() {
	n := 5
	#unroll(2, tail=.None) for v in 0..<n { _ = v }
}'

build_and_run unroll_tail_none_no_bounds 42 'package main
main :: proc() -> int {
	s := []int{1, 2, 3, 4, 5}
	n := 0
	#no_bounds_check #unroll(2, tail=.None) for v in s { n += 1 }
	if n != 4 { return 1 }
	n = 0
	#no_bounds_check #unroll(2, tail=.None) for v in 0..<4 { n += 1 }
	if n != 4 { return 2 }
	return 42
}'

# Constants for the unroll arguments may be local, and a constant range with a
# tail=.None length that is not a multiple is a compile-time error.
build_and_run unroll_local_const_count 42 'package main
main :: proc() -> int {
	local :: 2
	s := []int{1, 2, 3, 4}
	lanes := 0
	#unroll(local) for v, i, lane in s { lanes = lanes*10 + lane }
	if lanes != 101 { return 1 }
	return 42
}'

build_and_run unroll_local_const_tail 42 'package main
import "base:intrinsics"
main :: proc() -> int {
	local_tail :: intrinsics.Unroll_Tail.None
	s := []int{1, 2, 3, 4}
	n := 0
	#unroll(2, tail=local_tail) for v in s { n += 1 }
	if n != 4 { return 1 }
	return 42
}'

expect_reject unroll_tail_none_range_multiple "needs a count that is a multiple" 'package main
main :: proc() {
	#unroll(4, tail=.None) for i in 0..<10 { _ = i }
}'

# A bit_set binds only its element.
build_and_run bitset_iter_single_name 42 'package main
main :: proc() -> int {
	bs: bit_set[0..<10]
	bs += {1, 3, 9}
	n := 0
	for v in bs { n += int(v) }
	if n != 13 { return 1 }
	return 42
}'

expect_reject bitset_iter_two_names "expected a maximum of 1 identifier" 'package main
main :: proc() {
	bs: bit_set[0..<10]
	for v, i in bs { _, _ = v, i }
}'

# A bit_set bound is an `int`: a literal that only fits u64 is rejected.
expect_reject bitset_bound_not_representable "is not representable by int" 'package main
Bad :: bit_set[-1 ..< 9223372036854775808]
main :: proc() {}'

# A map index is an rvalue: only a direct `m[k] = v` set is allowed, and its map
# operand must be addressable.
build_and_run map_set_through_array_elem 42 'package main
main :: proc() -> int {
	a: [3]map[int]int
	defer { for &m in a { delete(m) } }
	a[0][1] = 2
	if a[0][1] != 2 { return 1 }
	m := map[int]int{}
	defer delete(m)
	m[0] = 1
	m[0] += 2
	if m[0] != 3 { return 2 }
	return 42
}'

expect_reject map_nested_index_assign "Cannot assign to 'm\\[0\\]\\[1\\]'" 'package main
main :: proc() {
	m := map[int][3]int{}
	defer delete(m)
	m[0][1] = 2
}'

expect_reject map_field_assign "Cannot assign to struct field" 'package main
S :: struct { x: int }
main :: proc() {
	m := map[int]S{}
	defer delete(m)
	m[0].x = 2
}'

expect_reject map_index_of_map_index_assign "Cannot assign to the value of a map" 'package main
main :: proc() {
	m: map[int]map[int]int
	defer delete(m)
	m[0][1] = 2
}'

expect_reject unroll_reverse_rejected "#reverse can only be applied" 'package main
main :: proc() {
	s := []int{1, 2}
	#reverse #unroll(2) for v in s { _ = v }
}'

# `#unroll` reject cases: the count and tail arguments and the lane variable.
expect_reject unroll_lane_needs_count "expected a maximum of 2 identifiers" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	for v, i, lane in s { _, _, _ = v, i, lane }
}'

expect_reject unroll_bare_lane_needs_count "a third value, the lane, needs an unroll count" 'package main
main :: proc() {
	a := [3]int{1, 2, 3}
	#unroll for v, i, lane in a { _, _, _ = v, i, lane }
}'

expect_reject unroll_four_names "expected a maximum of 3 identifiers" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	#unroll(2) for v, i, lane, x in s { _, _, _, _ = v, i, lane, x }
}'

expect_reject unroll_lane_addr "cannot be made addressable" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	#unroll(2) for v, i, &lane in s { _ = lane }
}'

expect_reject unroll_count_zero "expected a constant integer >= 1" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	#unroll(0) for v in s { _ = v }
}'

expect_reject unroll_count_too_big "too large of a value for #unroll" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	#unroll(1025) for v in s { _ = v }
}'

expect_reject unroll_count_nonconst "expected a constant integer for #unroll" 'package main
main :: proc() {
	s := []int{1, 2, 3}
	n := 4
	#unroll(n) for v in s { _ = v }
}'

expect_reject unroll_tail_needs_count "'tail' needs an unroll count" 'package main
main :: proc() {
	a := [3]int{1, 2, 3}
	#unroll(tail=.Loop) for v in a { _ = v }
}'

expect_reject unroll_tail_duplicate "duplicate #unroll argument 'tail'" 'package main
main :: proc() {
	s := []int{1, 2, 3, 4}
	#unroll(4, tail=.Loop, tail=.None) for x in s { _ = x }
}'

expect_reject unroll_tail_unknown "unknown #unroll argument" 'package main
main :: proc() {
	s := []int{1, 2, 3, 4}
	#unroll(4, mode=.Loop) for x in s { _ = x }
}'

expect_reject unroll_tail_bad_type "expected a constant of type 'intrinsics.Unroll_Tail'" 'package main
main :: proc() {
	s := []int{1, 2, 3, 4}
	#unroll(4, tail=1) for x in s { _ = x }
}'

expect_reject unroll_for_stmt_count "can only be applied to a 'for in' statement" 'package main
main :: proc() {
	#unroll(2) for i := 0; i < 4; i += 1 { _ = i }
}'

expect_reject unroll_string_count "does not support strings" 'package main
main :: proc() {
	#unroll(2) for c in "ab" { _ = c }
}'

expect_reject unroll_string_nonconst "must be known at compile time" 'package main
main :: proc() {
	s := "abc"
	#unroll for c in s { _ = c }
}'

expect_reject unroll_bitset "cannot iterate over a bit_set" 'package main
main :: proc() {
	bs: bit_set[0..<10]
	#unroll(2) for v in bs { _ = v }
}'

expect_reject unroll_map "cannot iterate over a map" 'package main
main :: proc() {
	m := map[int]int{}
	defer delete(m)
	#unroll(2) for k, v in m { _, _ = k, v }
}'

expect_reject unroll_soa_nocount "runtime-length #soa" 'package main
V :: struct { x: int }
main :: proc() {
	d: #soa[dynamic]V
	#unroll for v in d { _ = v }
}'

expect_reject unroll_tail_none_multiple "needs a count that is a multiple" 'package main
main :: proc() {
	arr: [10]int
	#unroll(4, tail=.None) for x in arr { _ = x }
}'

expect_reject unroll_cstring "cannot iterate over a cstring" 'package main
main :: proc() {
	#unroll for c in cstring("ab") { _ = c }
}'

build_and_run make_size_overflow 42 'package main
import "base:runtime"
main :: proc() -> int {
	WC :: (1 << uint(8 * size_of(int) - 3)) + 1
	s, s_err := make([]u64, WC)
	if s_err != runtime.Allocator_Error.Out_Of_Memory { return 1 }
	if len(s) != 0 { return 2 }
	d, d_err := make([dynamic]u64, 0, WC)
	if d_err != runtime.Allocator_Error.Out_Of_Memory { return 3 }
	if cap(d) != 0 { return 4 }
	return 42
}'

build_and_run c_va_list_format 42 'package main
import "core:c/libc"
format :: proc "c" (buf: []u8, fmt_str: cstring, #c_vararg args: ..any) -> libc.int {
	list: libc.va_list
	libc.va_start(&list, args)
	defer libc.va_end(&list)
	return libc.vsnprintf(raw_data(buf), libc.size_t(len(buf)), fmt_str, &list)
}
main :: proc() -> int {
	buf: [128]u8
	n := format(buf[:], "%d %s %.3f", i32(42), cstring("str"), f64(3.14159))
	if n != 12 { return 1 }
	if string(buf[:int(n)]) != "42 str 3.142" { return 2 }
	n = format(buf[:], "%d %d %d %d %d %d %d %d", i32(1), i32(2), i32(3), i32(4), i32(5), i32(6), i32(7), i32(8))
	if string(buf[:int(n)]) != "1 2 3 4 5 6 7 8" { return 3 }
	return 42
}'

build_and_run complex_const_typing 42 'package main
main :: proc() -> int {
	c1 := complex(2, 3)
	if typeid_of(type_of(c1)) != typeid_of(complex128) { return 1 }
	a: f32 = 2
	c2 := complex(a, a)
	if typeid_of(type_of(c2)) != typeid_of(complex64) { return 2 }
	CF :: distinct complex32
	c3 := CF(complex(f32(2), f32(3)))
	if f32(real(c3)) != 2 || f32(imag(c3)) != 3 { return 3 }
	return 42
}'

build_and_run type_has_field_when 42 'package main
import "base:intrinsics"
S :: struct { x: int }
T :: struct { y: int }
pick :: proc($U: typeid) -> int {
	when intrinsics.type_has_field(U, "x") {
		return 1
	}
	return 2
}
main :: proc() -> int {
	if pick(S) != 1 { return 1 }
	if pick(T) != 2 { return 2 }
	return 42
}'

build_and_run keyed_literal_using_guard 42 'package main
main :: proc() -> int {
	Inner :: struct { flags: int }
	Outer :: struct {
		tok: Inner,
		flags: int,
	}
	o := Outer{flags = 7}
	if o.flags != 7 || o.tok.flags != 0 { return 1 }
	return 42
}'

build_and_run pop_safe_multi_assign 0 'package main
check :: proc($E: typeid) {
	d: [dynamic]E
	defer delete(d)
	append(&d, E{11, 22})
	popped, ok := pop_safe(&d)
	if !ok || len(d) != 0 || popped.a != 11 || popped.b != 22 { panic("bad pop_safe") }
	_, ok2 := pop_safe(&d)
	if ok2 { panic("empty pop_safe ok") }
	soa: #soa[dynamic]E
	defer delete(soa)
	append(&soa, E{33, 44})
	sp, sok := pop_safe(&soa)
	if !sok || len(soa) != 0 || sp.a != 33 || sp.b != 44 { panic("bad soa pop_safe") }
}
main :: proc() {
	E :: struct { a: int, b: u8 }
	check(E)
}'

# pop_safe returns (value, ok): the ok slot sits after the value rounded up
# to 8 bytes, and it must not be read from the value's own bytes. A #packed
# element of size 9 puts its (zero) second byte at offset 8, which used to be
# read as the ok flag, so a successful pop reported false.
build_and_run pop_safe_multi_assign_narrow_elem 0 'package main
P :: struct #packed { a: u8, b: u64 }
check :: proc($E: typeid, mk: proc(i: int) -> E) {
	d: [dynamic]E
	defer delete(d)
	append(&d, mk(5))
	dp, dok := pop_safe(&d)
	if !dok || len(d) != 0 || dp != mk(5) { panic("bad pop_safe") }
	soa: #soa[dynamic]E
	defer delete(soa)
	append(&soa, mk(6))
	sp, sok := pop_safe(&soa)
	if !sok || len(soa) != 0 || sp != mk(6) { panic("bad soa pop_safe") }
}
main :: proc() {
	check(P, proc(i: int) -> P { return {u8(i), 0} })
}'

# raw_data on a by-reference loop variable must see through the reference
# (the loop var is stored as a pointer internally).
build_and_run_output raw_data_on_by_reference_loop_var 0 $'true\ntrue' 'package main
import "core:fmt"
main :: proc() {
	arr := [3][]byte{{1, 2}, {3}, {}}
	ok := true
	for &d, i in arr {
		if raw_data(d) != raw_data(arr[i]) {
			ok = false
		}
	}
	fmt.println(ok)

	strs := [2]string{"ab", "c"}
	ok2 := true
	for &s, i in strs {
		if raw_data(s) != raw_data(strs[i]) {
			ok2 = false
		}
	}
	fmt.println(ok2)
}'

# Regressions: nested declarations and generic inference gaps found while
# building the official stdlib test suites (encoding/cbor, container).
# Regressions: nested declarations and generic inference gaps found while
# building the official stdlib test suites (encoding/cbor, container).
# A bit_set with a big-endian backing stores only the byte-swapped image:
# the whole-register swap chunk used to OR the swapped value over the
# original, so a u64be set held both the native and the big-endian pattern.
build_and_run bitset_be_backing_storage 42 'package main
Flag :: enum { First = 0, Second = 9, Last = 12 }
main :: proc() -> int {
	B :: bit_set[Flag; u64be]
	v := B{.First, .Second, .Last}
	if (^u64)(&v)^ != 0x0112000000000000 { return 1 }
	v2 := B{.First}
	if (^u64)(&v2)^ != 0x0100000000000000 { return 2 }
	C :: bit_set[Flag; u16be]
	w := C{.First, .Second, .Last}
	if (^u16)(&w)^ != 0x0112 { return 3 }
	return 42
}'
# A named enum shorthand argument of a proc group is re-checked against each
# candidate's parameter type: checked once with no expected type it could
# resolve to a same-named member of a different enum (.Default is both a
# Deflate_Level and a Strategy) and every overload was then rejected.
build_and_run compress_raw_group_named_enum 42 'package main
import "core:compress/deflate"
main :: proc() -> int {
	out: [dynamic]u8
	defer delete(out)
	if deflate.compress_raw(&out, []u8{1, 2, 3}, .Level_6, strategy = .Default) != nil { return 1 }
	out2: [dynamic]u8
	defer delete(out2)
	if deflate.compress_raw(&out2, []u8{1, 2, 3}, .Level_6, strategy = .Huffman_Only) != nil { return 2 }
	return 42
}'
# A conversion of a big-endian-backed integer as a leaf operand must not
# skip the byte swap: the leaf path loads the inner operand without the
# memory-boundary swap, so i32(c.raw) as a comparison operand read the
# unswapped word and compared unequal to an equal value.
build_and_run endian_conversion_leaf_operand 42 'package main
main :: proc() -> int {
	x: i32be = i32be(98304)
	c := struct{ raw: i32be }{98304}
	a := i32(x)
	if a != 98304 { return 1 }
	if a != i32(c.raw) { return 2 }
	if i32(c.raw) != a { return 3 }
	p: i32be = 0x0102
	if i32(p) != 0x0102 { return 4 }
	if i16(i32(p) & 0xFFFF) != 0x0102 { return 5 }
	return 42
}'

# A big-endian field read as a leaf comparison operand must go through the
# byte swap too: inside a generic instantiation the right operand c.raw was
# loaded straight from memory unswapped, so two equal i32be values compared
# unequal (while copies of them, assigned to locals first, compared equal).
build_and_run endian_field_leaf_operand 42 'package main
F :: struct($B: typeid, $W: uint) { i: B }
C :: struct($B: typeid) { raw: B }
cmp_generic :: proc($B: typeid, $W: uint, x: F(B, W), c: C(B)) -> bool {
	return x.i == c.raw
}
main :: proc() -> int {
	x: F(i32be, 16)
	x.i = 98304
	c := C(i32be){raw = 98304}
	if !cmp_generic(i32be, 16, x, c) { return 1 }
	if cmp_generic(i32be, 16, x, c) == false { return 2 }
	y := x.i
	if y != c.raw { return 3 }
	if c.raw != y { return 4 }
	return 42
}'

# A byte-order field of a generic struct compared against a non-generic
# operand (a constant, a plain parameter, a local) must swap the field load
# exactly like the generic-vs-generic case above: each shape takes a
# different operand path, and the constant one is the minimized report of a
# regression from the RBX store fast path.
build_and_run endian_field_leaf_operand_mixed 42 'package main
F :: struct($B: typeid) { i: B }
N :: struct { i: i32be }
chk_const :: proc(x: F(i32be)) -> int {
	if x.i != 98304 { return 1 }
	if 98304 != x.i { return 2 }
	return 0
}
chk_param :: proc(x: F(i32be), c: i32be) -> int {
	if x.i != c { return 1 }
	if c != x.i { return 2 }
	return 0
}
chk_local :: proc(x: F(i32be)) -> int {
	l := i32be(98304)
	if x.i != l { return 1 }
	if l != x.i { return 2 }
	return 0
}
chk_plain :: proc(x: N, c: i32be) -> int {
	if x.i != c { return 1 }
	if x.i != 98304 { return 2 }
	return 0
}
main :: proc() -> int {
	x: F(i32be)
	x.i = 98304
	if r := chk_const(x); r != 0 { return 10 + r }
	if r := chk_param(x, 98304); r != 0 { return 20 + r }
	if r := chk_local(x); r != 0 { return 30 + r }
	n: N
	n.i = 98304
	if r := chk_plain(n, 98304); r != 0 { return 40 + r }
	y: F(i32be)
	y.i = 98304
	if x.i != y.i { return 50 }
	if y.i != x.i { return 51 }
	return 42
}'

# A store into a big-endian struct field must write the byte-swapped memory
# image: the fast path that keeps the target address in RBX stored host order
# with the raw helper, so a later field load swapped an unswapped value and the
# round trip through memory disagreed with a local copy.
build_and_run endian_field_store_roundtrip 42 'package main
import "core:fmt"
S :: struct { x: u8, i: i32be, y: u8 }
N :: struct { inner: S, w: u64be, h: i16be }
main :: proc() -> int {
	s: S
	s.i = 98304
	p := &s.i
	q := transmute(^i32)p
	fmt.println("image", q^)
	if q^ != 0x0080_0100 { return 1 }
	if s.i != 98304 { return 2 }
	if s.x != 0 || s.y != 0 { return 3 }
	pp := &s.i
	pp^ = 5
	if s.i != 5 { return 4 }
	s.i += 1
	if s.i != 6 { return 5 }
	s2 := s
	if s2.i != 6 { return 6 }
	n: N
	n.inner.i = -2
	n.w = 0x0102_0304_0506_0708
	n.h = -300
	if n.inner.i != -2 || n.w != 0x0102_0304_0506_0708 || n.h != -300 { return 7 }
	wq := transmute(^u64)&n.w
	if wq^ != 0x0807_0605_0403_0201 { return 8 }
	fmt.println(n.inner.i, n.w, n.h)
	return 42
}'

# A bit set field narrower than a register must not be loaded as a full
# 8-byte word by the leaf operand path: the load swallowed the neighbouring
# struct byte, so `local == s.f` compared false while `s.f == local`, which
# takes the full path, compared true (archive/zip test_write_options).
build_and_run bitset_field_leaf_operand 42 'package main
Flag :: enum u16 { A = 0, B = 3, C = 11 }
Flags :: bit_set[Flag; u16le]
S :: struct { f: Flags, x: u8 }
main :: proc() -> int {
	s := S{f = {}, x = 1}
	g: Flags = {}
	if !(s.f == g) { return 1 }
	if !(g == s.f) { return 2 }
	if s.f != g { return 3 }
	if g != s.f { return 4 }
	h := S{f = {.B}, x = 1}
	if h.f == g { return 5 }
	if g == h.f { return 6 }
	return 42
}'

# A big-endian local compared with a literal must be loaded (and byte
# swapped), not compared in place: the in-place shortcut read the swapped
# memory image, so `x: u64be = 1; x == 1` was false (image qoi trailer).
build_and_run endian_local_compare 42 'package main
main :: proc() -> int {
	x: u64be = 1
	if !(x == 1) { return 1 }
	if x != 0x1 { return 2 }
	if !(u32be(0x0102) == 0x0102) { return 3 }
	y: i64be = -2
	if !(y == -2) { return 4 }
	return 42
}'

# The same in-place shortcut also served the ordering comparisons; a signed
# big-endian local read as its byte-swapped image compared positive, so
# `i64be(-2^63+1) < 0` was false (core:math/big's integer set never terminated).
build_and_run endian_local_compare_ordering 42 'package main
main :: proc() -> int {
	a := i64be(-9223372036854775807)
	if !(a < 0) { return 1 }
	if a > 0 { return 2 }
	if !(a <= 0) { return 3 }
	c := i64be(-2)
	if !(c < 0) { return 5 }
	b := u64be(1)
	if !(b < 0x100) { return 4 }
	return 42
}'

# A transmute to or from a big-endian type reinterprets *memory*: the register
# holds the byte-swapped value, so a plain register bitcast skipped the swap
# (SSA printed 0x55 where the reference prints 0x5500 for
# transmute(u16)(u16be(0x55)); found by tools/fmt_diff_gen.py seed 10).
TRANSMUTE_ENDIAN_MEMORY_ROUNDTRIP='package main
main :: proc() -> int {
	x := transmute(u16be)(u16(0x55))
	if u16(x) != 0x5500 { return 1 }
	if transmute(u16)(x) != 0x55 { return 2 }
	y: u16be = 0x55
	if transmute(u16)(y) != 0x5500 { return 3 }
	z: u16be = 0x1234
	if transmute(u16)(z) != 0x3412 { return 4 }
	w := transmute(u64be)(u64(0x1122334455667788))
	if transmute(u64)(w) != 0x1122334455667788 { return 5 }
	v: u64be = 0x1122334455667788
	if transmute(u64)(v) != 0x8877665544332211 { return 6 }
	f := transmute(f32be)(f32(1.5))
	if transmute(u32)(f) != 0x3fc00000 { return 7 }
	bs: bit_set[0..<8; u16be] = {1, 3}
	if transmute(u16)(bs) != 0xa00 { return 8 }
	return 42
}'
build_and_run transmute_endian_memory_roundtrip 42 "$TRANSMUTE_ENDIAN_MEMORY_ROUNDTRIP"
build_and_run_ssa transmute_endian_memory_roundtrip 42 "$TRANSMUTE_ENDIAN_MEMORY_ROUNDTRIP"

build_and_run cbor_generic_bitset_underlying 3 'package main
check :: proc($Backing: typeid) -> int {
	Flag :: enum { First = 0, Second = 9, Last = 12 }
	Flags :: bit_set[Flag; Backing]
	v := Flags{.First, .Second, .Last}
	if .Second in v { return 1 }
	return 0
}
main :: proc() -> int {
	return check(u16) + check(u32) + check(u64)
}'

build_and_run cbor_slice_alias_literal_addr 42 'package main
Bytes :: []byte
Text :: string
Value :: union {
	^Bytes,
	^Text,
	int,
}
Holder :: struct {
	value: Value,
}
main :: proc() -> int {
	b := &Bytes{1, 2, 3}
	if b^[0] + b^[1] + b^[2] != 6 { return 1 }
	h := Holder{value = &Bytes{7, 8}}
	if bl, ok := h.value.(^Bytes); ok {
		if len(bl^) != 2 || bl^[1] != 8 { return 2 }
	} else {
		return 3
	}
	t := &Text{}
	if len(t^) != 0 { return 4 }
	return 42
}'

build_and_run cbor_simd_broadcast_literal 42 'package main
S :: struct { vec: #simd[4]f64 }
main :: proc() -> int {
	s := S{vec = 2}
	sa := transmute([4]f64)s.vec
	if sa[0] != 2.0 || sa[3] != 2.0 { return 1 }
	v: #simd[4]f32 = 3
	va := transmute([4]f32)v
	if va[3] != 3.0 { return 2 }
	w: #simd[4]int = 5
	wa := transmute([4]int)w
	if wa[2] != 5 { return 3 }
	return 42
}'

build_and_run cbor_unary_float_const_to_int 42 'package main
Case :: struct { data: string, nsec: i64, valid: bool }
main :: proc() -> int {
	cases := [?]Case{
		{"a", 1363896240 * 1e9, true},
		{"b", -25e8, true},
	}
	if cases[1].nsec != -2500000000 { return 1 }
	if cases[0].nsec != 1363896240000000000 { return 2 }
	return 42
}'

build_and_run cbor_quaternion_literal_wide 42 'package main
main :: proc() -> int {
	q := quaternion(w = 1, x = 2, y = 3, z = 4)
	if size_of(q) != 32 { return 1 }
	r: quaternion256 = q
	if size_of(r) != 32 { return 2 }
	return 42
}'

# A type switch case must name a concrete type, not a generic template.
expect_reject duplicate_type_switch_case "Duplicate type case 'int'" 'package main
U :: union { int, f32 }
f :: proc(u: U) {
	#partial switch v in u {
	case int:
	case int:
	}
}
main :: proc() { f(1) }'

expect_reject poly_type_in_type_switch "Invalid use of a polymorphic type" 'package main
Box :: struct($T: typeid) { v: T }
U :: union { int, f32 }
f :: proc(u: U) {
	#partial switch _ in u {
	case Box:
	case int:
	}
}
main :: proc() { f(1) }'

expect_reject type_switch_address_of_param "cannot be made addressable" 'package main
U :: union { int, f32 }
f :: proc(u: U) {
	switch &v in u {
	case int: _ = v
	case f32: _ = v
	}
}
main :: proc() { f(1) }'

build_and_run cbor_ref_switch_union 42 'package main
Value :: union {
	string,
	int,
}
main :: proc() -> int {
	arr := []Value{"hi", 7}
	total := 0
	for &c in arr {
		switch &v in c {
		case string:
			total += len(v)
		case int:
			total += v
		}
	}
	if total != 9 { return 1 }
	return 42
}'

build_and_run container_nested_distinct_union 42 'package main
identity :: proc($T: typeid, v: T) -> T { return v }
main :: proc() -> int {
	D :: distinct string
	U :: union { D, int }
	n := identity(int, 3)
	if n != 3 { return 9 }
	x: U = D("hi")
	if d, ok := x.(D); ok {
		if string(d) != "hi" { return 1 }
	} else {
		return 2
	}
	return 42
}'

build_and_run_output f16_aggregate_arithmetic_and_conversions 0 $'[3.5, 4.25, 0.75, 2.5]\n[3, 4.5, -2.5, 1]\n[0.75, 1.125, -0.625, 0.25]\n[-1.25, -0.75, 1.25, -0.5]\n[-1.25, -0.75, 1.25, -0.5]\n<3.5, 4.25, 0.75, 2.5>\n<3, 4.5, -2.5, 1>' 'package main

import "core:fmt"

H4 :: [4]f16
F4 :: [4]f32

main :: proc() {
	a := [4]f16{1.5, 2.25, -1.25, 0.5}
	b := [4]f16{2, 2, 2, 2}
	fmt.println(a + b)
	fmt.println(a * b)
	fmt.println(a / b)
	d := [4]f64{-1.25, -0.75, 1.25, -0.5}
	h := H4(d)
	fmt.println(h)
	fmt.println(F4(h))
	sv := #simd [4]f16{1.5, 2.25, -1.25, 0.5}
	sw := #simd [4]f16{2, 2, 2, 2}
	fmt.println(sv + sw)
	fmt.println(sv * sw)
}'

build_and_run_output matrix_by_value_arguments_and_returns 0 $'1 -2 0.5 0\n1065353216 -1073741824 1056964608 0' 'package main

import "core:fmt"

M2 :: matrix[2, 2]f32
I2 :: matrix[2, 2]i32

mat_id :: proc(m: M2) -> M2 { return m }
mat_bits :: proc(m: M2) -> I2 { return transmute(I2)m }

main :: proc() {
	m := M2{1, -2, 0.5, 0}
	n := mat_id(m)
	fmt.println(n[0, 0], n[0, 1], n[1, 0], n[1, 1])
	b := mat_bits(m)
	fmt.println(b[0, 0], b[0, 1], b[1, 0], b[1, 1])
}'

build_and_run_output quaternion_component_offsets_and_abs 0 $'3 4 0 0 5\n0 0 0 1 1' 'package main

import "core:fmt"

main :: proc() {
	q := quaternion(w=3, x=4, y=0, z=0)
	fmt.println(q.w, q.x, q.y, q.z, abs(q))
	q2 := quaternion(w=0, x=0, y=0, z=1)
	fmt.println(q2.w, q2.x, q2.y, q2.z, abs(q2))
}'

# Regression: a negated integer literal is still an untyped literal when the
# other operand of a complex expression is an imaginary literal.
build_and_run_output complex_negative_int_plus_imaginary 0 '-5+6i -5-6i -5+6i' 'package main

import "core:fmt"

main :: proc() {
	fmt.println(complex128(-5 + 6i), complex128(-5 + -6i), complex128(-5.0 + 6i))
}'

# Regression: scalar literals coerce to quaternions (real component only),
# including as a ternary branch.
build_and_run_output quaternion_scalar_literal_coercion 0 $'0+0i+0j+0k 1+0i+0j+0k 2+0i+0j+0k\n0+0i+0j+0k 2+0i+0j+0k' 'package main

import "core:fmt"

main :: proc() {
	q0: quaternion128 = 0
	q1: quaternion128 = 1
	q2: quaternion128 = 2
	fmt.println(q0, q1, q2)
	t1 := 0 if true else q2
	t2 := 0 if false else q2
	fmt.println(t1, t2)
}'

# Regression: the quaternion `xyz` field (the imaginary part as [3]E) reads,
# writes, and works through a pointer.
build_and_run_output quaternion_xyz_field 0 $'[2, 3, 4] [3]f32\n[2, 3, 4]\n1+7i+8j+9k' 'package main

import "core:fmt"

main :: proc() {
	q: quaternion128 = quaternion(w=1, x=2, y=3, z=4)
	fmt.println(q.xyz, typeid_of(type_of(q.xyz)))
	p := &q
	fmt.println(p.xyz)
	q.xyz = {7, 8, 9}
	fmt.println(q)
}'

# Regression: f16 quaternion arithmetic must not lose the operand bases to
# the f16<->f32 conversion helpers.
build_and_run_output quaternion_f16_arithmetic 0 $'add 2+3i-1j+2k\nsub 1+1i-5j+6k\nmul 12.75+0.5i+9.5j+6k\ndiv -1.216+0.1621i-1.352j-0.2162k\nsmul 3+4i-6j+8k\nmuls 3+4i-6j+8k' 'package main

import "core:fmt"

main :: proc() {
	a := quaternion64(quaternion(w=1.5, x=2, y=-3, z=4))
	b := quaternion64(quaternion(w=0.5, x=1, y=2, z=-2))
	fmt.println("add", a + b)
	fmt.println("sub", a - b)
	fmt.println("mul", a * b)
	fmt.println("div", a / b)
	fmt.println("smul", 2 * a)
	fmt.println("muls", a * 2)
}'

# Regression: aggregate equality compares float fields with IEEE semantics
# (NaN != NaN, -0.0 == 0.0), not bitwise.
build_and_run_output aggregate_float_equality_ieee 0 $'false true\ntrue\ntrue\ntrue' 'package main

import "core:fmt"
import "core:math"

S :: struct { x: f32, y: int }

main :: proc() {
	n := math.nan_f32()
	a := [2]f32{n, 1}
	b := [2]f32{n, 1}
	fmt.println(a == b, a != b)
	m1 := matrix[1, 1]f32{-0.0}
	m2 := matrix[1, 1]f32{0.0}
	fmt.println(m1 == m2)
	s1 := S{-0.0, 1}
	s2 := S{0.0, 1}
	fmt.println(s1 == s2)
	h1 := [2]f16{-0.0, 1}
	h2 := [2]f16{0.0, 1}
	fmt.println(h1 == h2)
}'

# Regression: linalg quaternion/vector helpers rely on `q.xyz` and on the
# `cross` proc group resolving with quaternion and [3]E operands.
build_and_run_output linalg_quaternion_vector_ops 0 $'true true\n2+0i+0j+0k' 'package main

import "core:fmt"
import "core:math/linalg"

main :: proc() {
	fwd := linalg.Vector3f64{1, 0, 0}
	up := linalg.Vector3f64{0, 1, 0}
	q := linalg.quaternion_from_forward_and_up(fwd, up)
	v := linalg.quaternion_mul_vector3(q, linalg.Vector3f64{0, 0, -1})
	u := linalg.quaternion_mul_vector3(q, linalg.Vector3f64{0, 1, 0})
	fmt.println(linalg.dot(v, fwd) > 0.999999, linalg.dot(u, up) > 0.999999)
	q1 := quaternion128(1)
	q2 := quaternion128(2)
	fmt.println(linalg.cross(q1, q2))
}'

# Regression: the const evaluator's base-name proc fallback must not cross
# package boundaries. The flattened AST holds every package's procedures, so a
# qualified callee like hlsl.sign used to execute a same-named proc of another
# package (core:time/datetime/internal's sign) and fold this #assert false.
build_and_run const_qualified_callee_same_base 42 'package main
import "core:math/linalg/hlsl"
import "core:testing"
main :: proc() -> int {
	#assert(type_of(hlsl.sign(hlsl.uint(1))) == hlsl.int)
	return 42
}'

build_and_run_output complex_abs_scales_to_avoid_overflow 0 'true true 5' 'package main

import "core:fmt"

main :: proc() {
	re := f64(1e300)
	im := f64(1e299)
	z := complex(re, im)
	tre := f64(1e-300)
	tim := f64(2e-300)
	tz := complex(tre, tim)
	fmt.println(abs(z) > 1e300, abs(tz) > 2e-300, abs(complex(3, 4)))
}'

build_and_run_output bitset_iteration_lower_bound_and_wide_constants 0 $'2 6\n170141183460469231731687303715884105728 9223372036854775808 0\n85070591730234615865843651857942052864 4611686018427387904' 'package main

import "core:fmt"

main :: proc() {
	s := bit_set[1 ..= 5]{1, 5}
	sum := 0
	count := 0
	for v in s {
		sum += v
		count += 1
	}
	fmt.println(count, sum)

	x := u128(1 << 127)
	fmt.println(x, u64(x >> 64), u64(x))
	y := i128(1 << 126)
	fmt.println(y, u64(y >> 64))
}'

# Regression: array lengths of file-private globals must not alias the
# literal counts of other file-private declarations ($fileN suffix).
build_and_run array_len_file_private_global 77 'package main

E :: enum { A, B, C }

@(private="file")
SETS :: bit_set[E]{.A, .B}

@(private="file", rodata)
grid := [7]f64{1, 2, 3, 4, 5, 6, 7}

@(private="file")
Row :: struct {
	tag: E,
	want: [len(grid)]f64,
}

@(private="file", rodata)
rows := [?]Row{
	{.A, {1, 2, 3, 4, 5, 6, 7}},
}

main :: proc() -> int {
	return len(rows[0].want) * 10 + int(rows[0].want[6])
}'

# Regression: f16le/f16be are distinct from f16 and from each other.
build_and_run f16_endian_types 5 'package main

a :: proc(x: f16) -> int { return 1 }
b :: proc(x: f16le) -> int { return 2 }

main :: proc() -> int {
	y: f16le
	z: f16be = 3
	return b(y) + int(z)
}'

# Regression: matrices pass and return by value like other aggregates.
build_and_run matrix_by_value_abi 14 'package main

take :: proc(m: matrix[2, 2]f32) -> f32 {
	return m[0, 0] + m[0, 1] + m[1, 0] + m[1, 1]
}

give :: proc() -> matrix[2, 2]f64 {
	return matrix[2, 2]f64{1, 2, 3, 4}
}

main :: proc() -> int {
	m := matrix[2, 2]f32{1, 2, 3, 4}
	return int(take(m)) + int(give()[1, 1])
}'

# Regression: a generic proc value adapts to the expected procedure type.
build_and_run generic_proc_value_in_field 9 'package main

sq :: proc(x: $T) -> T {
	return x * x
}

P :: struct {
	f: proc(f64) -> f64,
}

main :: proc() -> int {
	p := P{sq}
	return int(p.f(3))
}'

# A type switch case that is an instantiation with a still-polymorphic
# argument (`Box(T)`) is valid, and must match the constructed variant at
# runtime.
build_and_run poly_union_type_switch 42 'package main
Box :: struct($T: typeid) { value: T }
Either :: union($T: typeid) #no_nil { T, Box(T) }
depth :: proc(e: Either(Box($T))) -> int {
	switch _ in e {
	case Box(T):      return 1
	case Box(Box(T)): return 2
	}
	return 0
}
main :: proc() -> int {
	if depth(Either(Box(int))(Box(int){1})) != 1 { return 1 }
	if depth(Either(Box(int))(Box(Box(int)){})) != 2 { return 2 }
	return 42
}'

# Two group members with the same type (up to polymorphic renaming) can never
# be disambiguated by a call.
expect_reject proc_group_same_type "has the same type as another procedure" 'package main

dup_1 :: proc(a: $T) {}
dup_2 :: proc(b: $U) {}
dup :: proc {dup_1, dup_2}

main :: proc() {}'

# Regression: a polymorphic procedure value passed as an argument adapts to
# the candidate's expected procedure type during overload-group scoring, so
# the matching member is selected instead of "no overload accepts" (issue 6753).
build_and_run poly_proc_value_arg_group 1 'package main

foo_concrete :: proc(x: int, g: proc(int) -> int) -> int {
	return g(x)
}

foo_impossible :: proc(x: int, g: proc(int, int) -> string) -> string {
	return "impossible"
}

foo_group :: proc {
	foo_concrete,
	foo_impossible,
}

f_poly :: proc(x: $T) -> T { return x }

main :: proc() -> int {
	return foo_group(1, f_poly)
}'

# Regression: the same adaptation when the callee is not a group.
build_and_run poly_proc_value_arg_direct 123 'package main

foo_concrete :: proc(x: int, g: proc(int) -> int) -> int {
	return g(x)
}

f_poly :: proc(x: $T) -> T { return x }

main :: proc() -> int {
	return foo_concrete(123, f_poly)
}'

# Regression: a proc group with polymorphic members dispatches on the argument
# that decides the member, not on the first member whose inference succeeds
# (the consumed `$f` argument materializes with its default bounds), and a
# `$f: proc(^T)` argument adapts to a T bound by an earlier argument.
build_and_run poly_proc_group_consumed_param 0 'package main

add_one :: proc "contextless" (value: ^$T) -> i32 { return i32(value^) + 1 }

apply_i32 :: proc "contextless" ($f: proc "contextless" (^i32) -> i32, x: i32) -> i32 {
	v := x
	return f(&v) + 1000
}

apply_i16 :: proc "contextless" ($f: proc "contextless" (^i16) -> i32, x: i16) -> i32 {
	v := x
	return f(&v) + 2000
}

apply :: proc{apply_i32, apply_i16}
apply_rev :: proc{apply_i16, apply_i32}

Box :: struct($T: typeid) { value: T }

apply_box :: proc "contextless" (box: Box($T), $f: proc "contextless" (^T) -> i32) -> i32 {
	value := box.value
	return f(&value)
}

main :: proc() -> int {
	if apply(add_one, i16(41)) != 2042 { return 1 }
	if apply(add_one, i32(41)) != 1042 { return 2 }
	if apply_rev(add_one, i32(41)) != 1042 { return 3 }
	if apply_rev(add_one, i16(41)) != 2042 { return 4 }
	if apply_box(Box(i16){41}, add_one) != 42 { return 5 }
	if apply_box(Box(i32){41}, add_one) != 42 { return 6 }
	return 0
}'

# Regression: a nested procedure declaration is a compile-time constant, so it
# satisfies a `$f: proc(...)` parameter even though it is referenced through a
# local slot; a procedure variable still does not (issue 5318).
build_and_run nested_proc_const_poly_arg 20 'package main

common :: proc($f: proc(i64, i64) -> i64) -> i64 { return f(16, 4) }

main :: proc() -> int {
	internal :: proc(l, r: i64) -> i64 { return l + r }
	return int(common(internal))
}'

expect_reject poly_proc_var_not_constant "cannot infer polymorphic type arguments" 'package main

common :: proc($f: proc(i64, i64) -> i64) -> i64 { return f(16, 4) }

main :: proc() {
	internal :: proc(l, r: i64) -> i64 { return l + r }
	f := internal
	_ = common(f)
}'

# A concrete bit_set interval in a polymorphic constraint is resolved and must
# cover the argument: an undeclared bound is an error, not a silent match
# (issue 6240).
expect_reject poly_bitset_constraint_range "cannot infer polymorphic type arguments" 'package main

bar :: proc(b: $B/bit_set[0 ..< asdf]) {}

main :: proc() {
	bar(bit_set[0 ..< 1]{})
}'

# A plain proc-typed local is never redirected to a generic template whose
# name merely ends with the local's name (the adaptation is only for locals
# recorded as template aliases).
build_and_run local_proc_not_template_alias 42 'package main
import "core:os"

map_to_endpoint :: proc(x: $T) -> T { return x }

Handler :: proc(x: int) -> int

take :: proc(f: Handler) -> int { return f(1) }

main :: proc() {
	endpoint :: proc(x: int) -> int { return x + 100 }
	if take(endpoint) != 101 { os.exit(1) }
	os.exit(42)
}'

# Regression: a record's concrete constant parameters are part of its identity
# when matching a polymorphic record parameter, so M(1, 1, $T) does not match an
# M(3, 3, f64) argument during overload-group scoring (issue 7708).
build_and_run poly_record_const_identity_group 0 'package main

M :: struct($R, $C: int, $T: typeid) { data: [C][R]T }

m11 :: proc(m: M(1, 1, $T)) -> int { return 11 }
m33 :: proc(m: M(3, 3, $T)) -> int { return 33 }
m_group :: proc { m11, m33 }

main :: proc() -> int {
	a: M(1, 1, i32)
	b: M(3, 3, f64)
	if m_group(a) != 11 { return 1 }
	if m_group(b) != 33 { return 2 }
	return 0
}'

# Regression: a generic union with a constant parameter instantiates per value
# (U(1, int) and U(2, int) are distinct types) and group members dispatch on it
# (issue 7708).
build_and_run generic_union_const_param 0 'package main

U :: union($N: int, $T: typeid) { [N]T }

u1 :: proc(u: U(1, $T)) -> int { return 1 }
u2 :: proc(u: U(2, $T)) -> int { return 2 }
u_group :: proc { u1, u2 }

main :: proc() -> int {
	a: U(1, int)
	b: U(2, int)
	if size_of(a) != 16 { return 1 }
	if size_of(b) != 24 { return 2 }
	if u_group(a) != 1 { return 3 }
	if u_group(b) != 2 { return 4 }
	return 0
}'

# Regression: a polymorphic union instantiated with a still-polymorphic record
# operand in a signature (Maybe(Box($T))) infers the record's parameter from the
# argument, and a nested generic instantiation works as a conversion callee
# (issue 7817).
build_and_run poly_union_of_poly_record 0 'package main

Box :: struct($T: typeid) { value: T }
Maybe :: union($T: typeid) { T }

unwrap :: proc(m: Maybe(Box($T))) -> (T, bool) {
	b, ok := m.?
	return b.value, ok
}

main :: proc() -> int {
	v, ok := unwrap(Maybe(Box(int))(Box(int){42}))
	if !ok || v != 42 { return 1 }
	s, s_ok := unwrap(Maybe(Box(string)){})
	if s_ok || s != "" { return 2 }
	return 0
}'

# Regression: untyped float constant expressions adapt to the parameter type
# instead of forcing their default f64 type during overload resolution.
build_and_run untyped_float_const_overload 1 'package main

pick :: proc{a, b}
a :: proc(x: f16, y: f16) -> int { return 1 }
b :: proc(x: f64, y: f64) -> int { return 2 }

main :: proc() -> int {
	x: f16
	return pick(x, 1.0/3.0)
}'

# Regression: a typed float constant scores exactly against its own type
# (no implicit conversion to the other float overloads), while an untyped
# float constant still adapts to the parameter type but prefers f64.
build_and_run typed_float_const_overload 0 'package main

pick3 :: proc{a, b, c}
a :: proc(x: f16) -> int { return 1 }
b :: proc(x: f32) -> int { return 2 }
c :: proc(x: f64) -> int { return 3 }

K64 :: f64(1)
K32 :: f32(1)
UNTYPED :: 1.5

pick2 :: proc{d, e}
d :: proc(x: f16, y: f16) -> int { return 1 }
e :: proc(x: f64, y: f64) -> int { return 2 }

main :: proc() -> int {
	if pick3(K64) != 3 { return 1 }
	if pick3(K32) != 2 { return 2 }
	if pick3(UNTYPED) != 3 { return 3 }
	x: f16
	if pick2(x, 1.0/3.0) != 1 { return 4 }
	return 0
}'

# Regression: a typed f64 constant selects the f64 math overload (the
# merged official core:math suite fails to build on sin(math.INF_F64)).
build_and_run math_sin_inf_constant 0 'package main

import "core:math"

main :: proc() -> int {
	if !math.is_nan(math.sin(math.INF_F64)) { return 1 }
	if math.exp(math.INF_F64) != math.INF_F64 { return 2 }
	return 0
}'

# Regression: $M/matrix[R, C]$T infers element and dimensions.
build_and_run matrix_poly_inference 12 'package main

sum_diag :: proc(x: $M/matrix[2, 2]$T) -> T {
	return x[0, 0] + x[1, 1]
}

main :: proc() -> int {
	m := matrix[2, 2]f32{5, 0, 0, 7}
	return int(sum_diag(m))
}'

# Regression: intrinsics.transpose on matrices (both layouts), 2-D arrays and
# rank-1 arrays.
build_and_run_output matrix_intrinsic_transpose 0 $'1 4 2 5 3 6\n1 3 5 2 4 6\n1 4 3 6\n[7, 8, 9]' 'package main

import "core:fmt"
import "base:intrinsics"

main :: proc() {
	m := matrix[2, 3]f32{1, 2, 3, 4, 5, 6}
	t := intrinsics.transpose(m)
	fmt.println(t[0, 0], t[0, 1], t[1, 0], t[1, 1], t[2, 0], t[2, 1])
	rm := #row_major matrix[3, 2]f64{1, 2, 3, 4, 5, 6}
	rt := intrinsics.transpose(rm)
	fmt.println(rt[0, 0], rt[0, 1], rt[0, 2], rt[1, 0], rt[1, 1], rt[1, 2])
	a := [2][3]i32{{1, 2, 3}, {4, 5, 6}}
	at := intrinsics.transpose(a)
	fmt.println(at[0][0], at[0][1], at[2][0], at[2][1])
	v := [3]int{7, 8, 9}
	fmt.println(intrinsics.transpose(v))
}'

# Regression: intrinsics.hadamard_product / outer_product / matrix_flatten over
# f32, f16 and integer elements; flatten follows matrix storage order.
build_and_run_output matrix_intrinsic_hadamard_outer_flatten 0 $'1 36 16\n10 20 30 20 40 60\n[1, 4, 2, 5, 3, 6]\n[1, 2, 3, 4, 5, 6]\n2.25 4 9 20.25\n[10, 18, 28]' 'package main

import "core:fmt"
import "base:intrinsics"

main :: proc() {
	m := matrix[2, 3]f32{1, 2, 3, 4, 5, 6}
	h := intrinsics.hadamard_product(m, m)
	fmt.println(h[0, 0], h[1, 2], h[1, 0])
	o := intrinsics.outer_product([2]f32{1, 2}, [3]f32{10, 20, 30})
	fmt.println(o[0, 0], o[0, 1], o[0, 2], o[1, 0], o[1, 1], o[1, 2])
	f := intrinsics.matrix_flatten(m)
	fmt.println(f)
	fr := intrinsics.matrix_flatten(#row_major matrix[2, 3]f32{1, 2, 3, 4, 5, 6})
	fmt.println(fr)
	h16 := intrinsics.hadamard_product(matrix[2, 2]f16{1.5, 2, 3, 4.5}, matrix[2, 2]f16{1.5, 2, 3, 4.5})
	fmt.println(h16[0, 0], h16[0, 1], h16[1, 0], h16[1, 1])
	ha := intrinsics.hadamard_product([3]i32{2, 3, 4}, [3]i32{5, 6, 7})
	fmt.println(ha)
}'

# Regression: f16 matrix arithmetic went through the integer lane path
# (half bit patterns added/multiplied as integers). Elementwise add/sub,
# matmul and matrix-scalar multiply must widen to f32 per lane.
build_and_run_output matrix_f16_arithmetic 0 $'matrix[6, 8; 10, 12]\nmatrix[-4, -4; -4, -4]\nmatrix[19, 22; 43, 50]\nmatrix[2, 4; 6, 8]\nmatrix[58, 64; 139, 154]' 'package main

import "core:fmt"

main :: proc() {
	a := matrix[2, 2]f16{1, 2, 3, 4}
	b := matrix[2, 2]f16{5, 6, 7, 8}
	fmt.println(a + b)
	fmt.println(a - b)
	fmt.println(a * b)
	fmt.println(a * 2)
	v := matrix[2, 3]f16{1, 2, 3, 4, 5, 6}
	w := matrix[3, 2]f16{7, 8, 9, 10, 11, 12}
	fmt.println(v * w)
}'

# Regression: a scalar operand of a square matrix is a diagonal matrix
# initialization, so m + 1 only touches the diagonal and m == 1 compares
# against the identity.
build_and_run_output matrix_scalar_diagonal_ops_and_equality 0 $'matrix[2, 2; 3, 5]\nmatrix[0, -2; -3, -3]\nfalse\nfalse\ntrue\ntrue' 'package main

import "core:fmt"

main :: proc() {
	m := matrix[2, 2]f32{1, 2, 3, 4}
	fmt.println(m + 1)
	fmt.println(1 - m)
	fmt.println(m == 1)
	fmt.println(m == matrix[2, 2]f32{2, 2, 3, 5})
	n := matrix[1, 1]f32{1}
	fmt.println(n == 1)
	h := matrix[2, 2]f16{1, 0, 0, 1}
	fmt.println(h == 1)
}'

# Regression: conj over arrays and matrices conjugates each complex or
# quaternion element (used by linalg.hermitian_adjoint).
build_and_run_output conj_aggregate_elements 0 $'matrix[1-2i, 3+4i]\nmatrix[1-2i, 3+4i; -5-6i, 7+8i]\n[1-2i, -3+4i, 0-5i]\n[1-2i-3j-4k, -1-5i-0j+2k]' 'package main

import "core:fmt"

main :: proc() {
	c := matrix[1, 2]complex64{1 + 2i, 3 - 4i}
	fmt.println(conj(c))
	d := matrix[2, 2]complex128{complex(1, 2), complex(3, -4), complex(-5, 6), complex(7, -8)}
	fmt.println(conj(d))
	a := [3]complex64{1 + 2i, complex(-3, -4), 5i}
	fmt.println(conj(a))
	q := [2]quaternion128{quaternion(w=1, x=2, y=3, z=4), quaternion(w=-1, x=5, y=0, z=-2)}
	fmt.println(conj(q))
}'

# ^Struct -> ^#subtype-field coercion must load the field (like the value
# coercion), for both zero and non-zero field offsets. The chan case is the
# original bug: chan.close(&handle) operated on the handle struct itself.
build_and_run subtype_pointer_coercion 0 'package main
import "core:sync/chan"

Inner :: struct {
	v: int,
}

S :: struct {
	x: int,
	#subtype p: ^Inner,
}

Zero :: struct {
	#subtype p: ^Inner,
	y: int,
}

main :: proc() -> int {
	inner := Inner{v = 1234}
	s := S{x = 42, p = &inner}
	q: ^Inner = &s
	if q != s.p || q.v != 1234 { return 1 }

	z := Zero{p = &inner, y = 7}
	qz: ^Inner = &z
	if qz != z.p || qz.v != 1234 { return 2 }

	c, err := chan.create(chan.Chan(int), 1, context.allocator)
	if err != nil { return 3 }
	defer chan.destroy(c)
	if !chan.close(&c) { return 4 }
	if chan.close(c) { return 5 }
	return 0
}'

# `do` statement bodies: if/when/for accept a single-statement body after
# `do`.
build_and_run if_do 4 'package main
main :: proc() -> int {
	x := 0
	if true do x = 4
	return x
}'

build_and_run if_do_then_stmt 11 'package main
main :: proc() -> int {
	x := 0
	y := 0
	if true do x = 4; y = 7
	return x + y
}'

build_and_run if_do_else_do 5 'package main
main :: proc() -> int {
	x := 0
	if false do x = 4
	else do x = 5
	return x
}'

build_and_run if_do_semi_else_do 5 'package main
main :: proc() -> int {
	x := 0
	if false do x = 4; else do x = 5
	return x
}'

build_and_run block_else_do 5 'package main
main :: proc() -> int {
	x := 0
	if false { x = 4 } else do x = 5
	return x
}'

build_and_run if_do_return 9 'package main
main :: proc() -> int {
	if true do return 9
	return 0
}'

build_and_run for_c_do 3 'package main
main :: proc() -> int {
	x := 0
	for i := 0; i < 3; i += 1 do x += i
	return x
}'

build_and_run for_cond_do 10 'package main
main :: proc() -> int {
	x := 0
	for x < 10 do x += 1
	return x
}'

build_and_run for_range_do 3 'package main
main :: proc() -> int {
	x := 0
	for i in 0..<3 do x += i
	return x
}'

build_and_run for_iter_do 6 'package main
main :: proc() -> int {
	arr := [3]int{1, 2, 3}
	x := 0
	for v in arr do x += v
	return x
}'

build_and_run for_infinite_do 3 'package main
main :: proc() -> int {
	for do return 3
	return 0
}'

build_and_run for_do_if_else 3 'package main
main :: proc() -> int {
	x := 0
	for do if x < 3 do x += 1
	else do break
	return x
}'

build_and_run when_do 4 'package main
main :: proc() -> int {
	x := 0
	when true do x = 4
	return x
}'

build_and_run when_do_else_do 5 'package main
main :: proc() -> int {
	x := 0
	when false do x = 4
	else do x = 5
	return x
}'

build_and_run when_file_scope_do 7 'package main
when true do FOO :: 7
main :: proc() -> int {
	return FOO
}'

build_and_run when_file_scope_do_else 2 'package main
when false do FOO :: 1
else do FOO :: 2
main :: proc() -> int {
	return FOO
}'

build_and_run one_line_do 4 'package main
main :: proc() -> int { x := 0; if true do x = 4; else do x = 5; return x }'

expect_reject do_block_body 'expected a normal statement' 'package main
main :: proc() {
	if true do { }
}'

expect_reject do_body_next_line 'same line' 'package main
main :: proc() {
	if true do
		x := 1
	_ = x
}'

expect_reject do_empty_body 'non-empty' 'package main
main :: proc() {
	if true do ;
}'

expect_reject do_else_same_line "expected ';'" 'package main
main :: proc() {
	x := 0
	if false do x = 4 else do x = 5
	_ = x
}'

expect_reject switch_case_do "got 'do'" 'package main
main :: proc() {
	x := 0
	switch x {
	case 0: do x = 1
	}
	_ = x
}'

expect_reject defer_do "got 'do'" 'package main
main :: proc() {
	defer do return
}'

# #assert is evaluated at compile time: a true condition is a no-op, a false
# one is an error with the condition text and the optional message.
build_and_run compile_time_assert 0 'package main
main :: proc() -> int {
	#assert(1 + 1 == 2)
	#assert(size_of(int) == 8)
	return 0
}'

expect_reject compile_time_assert_false "Compile time assertion: false" 'package main
main :: proc() {
	#assert(false)
}'

expect_reject compile_time_assert_message "one is not two" 'package main
#assert(1 == 2, "one is not two")
main :: proc() {}'

# An exit statement inside a defer is rejected, a nested procedure literal's
# own return is not.
expect_reject return_in_defer "'return' cannot be used within a defer statement" 'package main
f :: proc() -> int {
	defer { return }
	return 1
}
main :: proc() { _ = f() }'

expect_reject or_return_in_defer "'or_return' cannot be used within a defer statement" 'package main
g :: proc() -> (int, bool) { return 0, false }
f :: proc() -> (int, bool) {
	defer { v := g() or_return; _ = v }
	return 0, true
}
main :: proc() { f() }'

build_and_run defer_nested_literal_return 7 'package main
f :: proc() -> int {
	defer {
		inner := proc() -> int { return 3 }
		_ = inner()
	}
	return 7
}
main :: proc() -> int { return f() }'

build_and_run if_do_nested_if 0 'package main
main :: proc() -> int {
	x := 0
	if true do if false do x = 1
	return x
}'

build_and_run if_do_for 2 'package main
main :: proc() -> int {
	x := 0
	if true do for i := 0; i < 2; i += 1 { x += 1 }
	return x
}'

build_and_run if_do_switch 1 'package main
main :: proc() -> int {
	x := 0
	if true do switch x { case 0: x = 1 }
	return x
}'

build_and_run for_inclusive_range_do 6 'package main
main :: proc() -> int {
	x := 0
	for i in 0..=3 do x += i
	return x
}'

build_and_run when_file_scope_do_semi_else 2 'package main
when false do FOO :: 1; else { FOO :: 2 }
main :: proc() -> int {
	return FOO
}'

build_and_run when_file_scope_do_nested 2 'package main
when true do when false { FOO :: 1 } else { FOO :: 2 }
main :: proc() -> int {
	return FOO
}'

build_and_run when_file_scope_do_proc 0 'package main
when true do foo :: proc() {}
main :: proc() { foo() }'

build_and_run one_line_do_rbrace 0 'package main
main :: proc() { if true do return }'

build_and_run if_do_defer 0 'package main
main :: proc() {
	if true do defer noop()
}
noop :: proc() {}'

expect_reject for_do_block_body 'expected a normal statement' 'package main
main :: proc() {
	for do { }
}'

expect_reject when_do_block_body 'expected a normal statement' 'package main
main :: proc() {
	when true do { }
}'

expect_reject switch_do "got 'do'" 'package main
main :: proc() {
	x := 0
	switch x do {
	case 0: x = 1
	}
	_ = x
}'

expect_reject top_level_do "got 'do'" 'package main
do x := 1'

expect_reject when_file_scope_do_else_same_line "expected ';'" 'package main
when false do FOO :: 1 else { FOO :: 2 }
main :: proc() { _ = FOO }'

expect_reject when_file_scope_do_body_next_line 'same line' 'package main
when true do
FOO :: 1
main :: proc() { _ = FOO }'

expect_reject when_file_scope_do_block 'block statement in the file scope' 'package main
when true do { }
main :: proc() {}'

flush_e2e_jobs

echo "== incremental compilation cache =="

INC_DIR="$TMP/inc_proj"
INC_CACHE="$TMP/inc_cache"
mkdir -p "$INC_DIR/dep" "$INC_DIR/trans/mid/leaf"

inc_build() {
	# Interface pruning is on by default and has its own section below; these
	# cases assert the incremental/whole-program cache, which a pruned attempt
	# routes around (a pruned build is not served by the incremental session).
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$INC_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@"
}

inc_run_exit() {
	local bin="$1" want="$2"
	local got
	if "$bin" >/dev/null 2>&1; then got=0; else got=$?; fi
	[[ "$got" -eq "$want" ]]
}

cat > "$INC_DIR/dep/dep.odin" <<'EOF'
package dep
value :: proc() -> int { return 7 }
EOF

cat > "$INC_DIR/trans/mid/leaf/leaf.odin" <<'EOF'
package leaf
value :: proc() -> int { return 20 }
EOF

cat > "$INC_DIR/trans/mid/mid.odin" <<'EOF'
package mid
import "leaf"
value :: proc() -> int { return leaf.value() }
EOF

cat > "$INC_DIR/main.odin" <<'EOF'
package main
import "dep"
main :: proc() -> int { return dep.value() }
EOF

cat > "$INC_DIR/trans/main.odin" <<'EOF'
package main
import "mid"
main :: proc() -> int { return mid.value() }
EOF

# 1. Unchanged rebuild uses the manifest fast path and is under 15 ms.
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc.out" 2>"$TMP/inc.err" &&
   inc_run_exit "$INC_DIR/prog" 7; then
	cp "$INC_DIR/prog" "$TMP/inc_prog_first"
	inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc_hit.out" 2>"$TMP/inc_hit.err"
	if grep -q "timings: cache hit" "$TMP/inc_hit.err" &&
	   awk '/timings: total/ { if ($3 + 0 < 15.0) ok = 1 } END { exit !ok }' "$TMP/inc_hit.err" &&
	   cmp -s "$INC_DIR/prog" "$TMP/inc_prog_first" &&
	   inc_run_exit "$INC_DIR/prog" 7; then
		echo "ok   incremental_unchanged_cache_hit (fast manifest, <15 ms)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_unchanged_cache_hit" >&2
		cat "$TMP/inc_hit.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_unchanged_cache_hit: initial build/run failed" >&2
	cat "$TMP/inc.err" >&2
	fail=$((fail + 1))
fi

# 1b. A comment-only edit keeps the image cache entry: the manifest accepts a
# stat/content mismatch when the file's code identity (token stream, comments
# and whitespace ignored) still matches, and the image is byte-identical.
printf '\n// comment only\n' >> "$INC_DIR/dep/dep.odin"
if inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc1b.out" 2>"$TMP/inc1b.err" &&
   grep -qF "timings: cache hit (code identity)" "$TMP/inc1b.err" &&
   cmp -s "$INC_DIR/prog" "$TMP/inc_prog_first" &&
   inc_run_exit "$INC_DIR/prog" 7; then
	echo "ok   incremental_comment_edit_image_cache_hit"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_comment_edit_image_cache_hit" >&2
	cat "$TMP/inc1b.err" >&2
	fail=$((fail + 1))
fi

# 1c. A #load target's bytes are baked into the image and are not source: any
# change to it (even one the tokenizer would ignore) must miss the cache.
mkdir -p "$INC_DIR/load"
printf 'first' > "$INC_DIR/load/data.txt"
cat > "$INC_DIR/load/main.odin" <<'EOF'
package main
data :: #load("data.txt", string)
main :: proc() -> int { return len(data) }
EOF
if inc_build build "$INC_DIR/load/main.odin" -o "$INC_DIR/load/prog" >"$TMP/inc1c.out" 2>"$TMP/inc1c.err" &&
   inc_run_exit "$INC_DIR/load/prog" 5; then
	printf 'second' > "$INC_DIR/load/data.txt"
	if inc_build build -show-timings "$INC_DIR/load/main.odin" -o "$INC_DIR/load/prog" >"$TMP/inc1c2.out" 2>"$TMP/inc1c2.err" &&
	   ! grep -q "timings: cache hit" "$TMP/inc1c2.err" &&
	   inc_run_exit "$INC_DIR/load/prog" 6; then
		echo "ok   incremental_load_target_edit_invalidates"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_load_target_edit_invalidates" >&2
		cat "$TMP/inc1c2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_load_target_edit_invalidates: initial build failed" >&2
	cat "$TMP/inc1c.err" >&2
	fail=$((fail + 1))
fi

# 2. Editing the main source invalidates the manifest and rebuilds.
sed -i 's/return dep.value()/return dep.value() + 2/' "$INC_DIR/main.odin"
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc2.out" 2>"$TMP/inc2.err" &&
   inc_run_exit "$INC_DIR/prog" 9 &&
   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc2_hit.err" &&
   grep -q "timings: cache hit" "$TMP/inc2_hit.err" &&
   inc_run_exit "$INC_DIR/prog" 9; then
	echo "ok   incremental_main_edit_rebuilds"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_main_edit_rebuilds" >&2
	cat "$TMP/inc2.err" >&2
	fail=$((fail + 1))
fi

# 3. Editing an imported dependency invalidates the cache and changes output.
cp "$INC_DIR/prog" "$TMP/inc_prog_before_dep"
sed -i 's/return 7/return 12/' "$INC_DIR/dep/dep.odin"
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc3.out" 2>"$TMP/inc3.err" &&
   inc_run_exit "$INC_DIR/prog" 14 &&
   ! cmp -s "$INC_DIR/prog" "$TMP/inc_prog_before_dep" &&
   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc3_hit.err" &&
   grep -q "timings: cache hit" "$TMP/inc3_hit.err" &&
   inc_run_exit "$INC_DIR/prog" 14; then
	echo "ok   incremental_dep_edit_rebuilds"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_dep_edit_rebuilds" >&2
	cat "$TMP/inc3.err" >&2
	fail=$((fail + 1))
fi

# 4. Editing a transitive dependency rebuilds and updates the cached binary.
if inc_build build "$INC_DIR/trans/main.odin" -o "$INC_DIR/trans_prog" >/dev/null 2>&1 &&
   inc_run_exit "$INC_DIR/trans_prog" 20; then
	sed -i 's/return 20/return 22/' "$INC_DIR/trans/mid/leaf/leaf.odin"
	if inc_build build "$INC_DIR/trans/main.odin" -o "$INC_DIR/trans_prog" >"$TMP/inc4.out" 2>"$TMP/inc4.err" &&
	   inc_run_exit "$INC_DIR/trans_prog" 22; then
		echo "ok   incremental_transitive_dep_rebuilds"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_transitive_dep_rebuilds" >&2
		cat "$TMP/inc4.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_transitive_dep_rebuilds: initial build failed" >&2
	fail=$((fail + 1))
fi

# 5. Adding a file to an imported package invalidates the manifest (directory mtime).
cat > "$INC_DIR/dep/extra.odin" <<'EOF'
package dep
this is not valid odin
EOF
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc5.out" 2>"$TMP/inc5.err"; then
	fail_echo "FAIL incremental_import_add_file_invalidates: expected failure" >&2
	fail=$((fail + 1))
else
	rm "$INC_DIR/dep/extra.odin"
	if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc5b.out" 2>"$TMP/inc5b.err" &&
	   inc_run_exit "$INC_DIR/prog" 14 &&
	   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc5_hit.err" &&
	   grep -q "timings: cache hit" "$TMP/inc5_hit.err"; then
		echo "ok   incremental_import_add_file_invalidates"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_import_add_file_invalidates: post-removal build failed" >&2
		cat "$TMP/inc5b.err" >&2
		fail=$((fail + 1))
	fi
fi

# 6. Different output path reuses the cache.
if inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog_alt" 2>"$TMP/inc6.err" &&
   grep -q "timings: cache hit" "$TMP/inc6.err" &&
   inc_run_exit "$INC_DIR/prog_alt" 14; then
	echo "ok   incremental_alternate_output_path"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_alternate_output_path" >&2
	cat "$TMP/inc6.err" >&2
	fail=$((fail + 1))
fi

# 7. Corrupt cached binary is detected and regenerated.
for f in "$INC_CACHE"/*.bin; do
	[[ -e "$f" ]] && printf 'corrupt-cache' > "$f"
done
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc7.out" 2>"$TMP/inc7.err" &&
   inc_run_exit "$INC_DIR/prog" 14 &&
   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc7_hit.err" &&
   grep -q "timings: cache hit" "$TMP/inc7_hit.err"; then
	echo "ok   incremental_corrupt_binary_recovers"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_corrupt_binary_recovers" >&2
	cat "$TMP/inc7.err" >&2
	fail=$((fail + 1))
fi

# 8. Corrupt manifest falls back to content cache/full build and recovers.
for f in "$INC_CACHE"/*.man; do
	[[ -e "$f" ]] && printf 'bad-manifest' > "$f"
done
if inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc8.out" 2>"$TMP/inc8.err" &&
   inc_run_exit "$INC_DIR/prog" 14 &&
   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc8_hit.err" &&
   grep -q "timings: cache hit" "$TMP/inc8_hit.err"; then
	echo "ok   incremental_corrupt_manifest_recovers"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_corrupt_manifest_recovers" >&2
	cat "$TMP/inc8.err" >&2
	fail=$((fail + 1))
fi

# 9. Test mode has a separate cache key and invalidates on edits.
cat > "$INC_DIR/inc_test.odin" <<'EOF'
package main
@(test)
t :: proc() {
}
EOF
if inc_build test "$INC_DIR/inc_test.odin" -o "$INC_DIR/inc_test_bin" >"$TMP/inc9.out" 2>"$TMP/inc9.err" &&
   inc_build test -show-timings "$INC_DIR/inc_test.odin" -o "$INC_DIR/inc_test_bin" >"$TMP/inc9b.out" 2>"$TMP/inc9b.err" &&
   grep -q "timings: cache hit" "$TMP/inc9b.err"; then
	printf '\n// touched\n' >> "$INC_DIR/inc_test.odin"
	if inc_build test "$INC_DIR/inc_test.odin" -o "$INC_DIR/inc_test_bin" >"$TMP/inc9c.out" 2>"$TMP/inc9c.err"; then
		echo "ok   incremental_test_mode_cache"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_test_mode_cache: rebuild after edit failed" >&2
		cat "$TMP/inc9c.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_test_mode_cache" >&2
	cat "$TMP/inc9.err" >&2
	fail=$((fail + 1))
fi

# 10b. Editing the main procedure body uses the incremental compiler server.
# The daemon's baseline can predate another case's file changes (a dependency
# edit or a new file in a package directory makes it reply "fallback" and the
# full build respawns it), so the first edit only warms it: the second edit is
# the one that must be served in-process, under 15 ms.
sed -i 's/return dep.value() + 2/return dep.value() + 3/' "$INC_DIR/main.odin"
inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc10b0.out" 2>"$TMP/inc10b0.err" || true
sed -i 's/return dep.value() + 3/return dep.value() + 4/' "$INC_DIR/main.odin"
if inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc10b.out" 2>"$TMP/inc10b.err" &&
   inc_run_exit "$INC_DIR/prog" 16 &&
   grep -q "timings: incremental" "$TMP/inc10b.err" &&
   ! grep -q "timings: sema" "$TMP/inc10b.err" &&
   awk '/timings: total/ { if ($3 + 0 < 15.0) ok = 1 } END { exit !ok }' "$TMP/inc10b.err" &&
   inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" 2>"$TMP/inc10b_hit.err" &&
   grep -q "timings: cache hit" "$TMP/inc10b_hit.err" &&
   inc_run_exit "$INC_DIR/prog" 16; then
	echo "ok   incremental_main_edit_reuses_semantic_state (<15 ms internal)"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_main_edit_reuses_semantic_state" >&2
	cat "$TMP/inc10b.err" >&2
	fail=$((fail + 1))
fi

# 10b2. Editing a procedure body in an imported dependency is served from the
# live session: the changed file is re-parsed and re-rewritten, only the
# changed procedure is re-checked, emission replays the rest, and the binary
# matches a full build byte for byte.
sed -i 's/return 12/return 13/' "$INC_DIR/dep/dep.odin"
if inc_build build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog" >"$TMP/inc10b2.out" 2>"$TMP/inc10b2.err" &&
   inc_run_exit "$INC_DIR/prog" 17 &&
   grep -q "incremental parse .* (dependency)" "$TMP/inc10b2.err" &&
   ! grep -q "timings: sema" "$TMP/inc10b2.err"; then
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/main.odin" -o "$INC_DIR/prog_dep_full" >/dev/null 2>&1
	if cmp -s "$INC_DIR/prog" "$INC_DIR/prog_dep_full"; then
		echo "ok   incremental_dependency_body_edit"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_dependency_body_edit: binary differs from full build" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_dependency_body_edit" >&2
	cat "$TMP/inc10b2.err" >&2
	fail=$((fail + 1))
fi
sed -i 's/return 13/return 12/' "$INC_DIR/dep/dep.odin"
inc_build build "$INC_DIR/main.odin" -o "$INC_DIR/prog" >/dev/null 2>&1 || true

# 10b3. A directory entry is served by the daemon too. Its entry package is a
# set of files: the first (sorted) file is the daemon's main-edit target and the
# others are per-file records, so body edits of a dependency, of an entry file
# beyond the first, and of the first entry file are all served - and every
# produced binary matches a full build byte for byte. Adding a file to the
# entry directory is a layout change: the daemon falls back to the full build.
DIR_INC="$TMP/dir_inc_proj"
mkdir -p "$DIR_INC/dep"
cat > "$DIR_INC/aaa.odin" <<'EOF'
package main
first :: proc() -> int {
	return 1
}
EOF
cat > "$DIR_INC/zzz.odin" <<'EOF'
package main
import "dep"
helper :: proc() -> int {
	return 2
}
main :: proc() -> int {
	return first() + helper() + dep.value()
}
EOF
cat > "$DIR_INC/dep/dep.odin" <<'EOF'
package dep
value :: proc() -> int {
	return 10
}
EOF
dir_inc_full_matches() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$DIR_INC" -o "$DIR_INC/prog_full" >/dev/null 2>&1 &&
	cmp -s "$DIR_INC/prog" "$DIR_INC/prog_full"
}
if inc_build build "$DIR_INC" -o "$DIR_INC/prog" >"$TMP/dirinc0.out" 2>"$TMP/dirinc0.err" &&
   inc_run_exit "$DIR_INC/prog" 13; then
	dirinc_ok=1
	# Dependency body edit.
	sed -i 's/return 10/return 20/' "$DIR_INC/dep/dep.odin"
	if ! { inc_build build -show-timings "$DIR_INC" -o "$DIR_INC/prog" >"$TMP/dirinc1.out" 2>"$TMP/dirinc1.err" &&
	        inc_run_exit "$DIR_INC/prog" 23 &&
	        grep -q "incremental parse .* (dependency)" "$TMP/dirinc1.err" &&
	        ! grep -q "timings: sema" "$TMP/dirinc1.err" &&
	        dir_inc_full_matches; }; then
		dirinc_ok=0
		cat "$TMP/dirinc1.err" >&2
	fi
	# Entry file beyond the first (zzz.odin): served by the per-file path.
	sed -i 's/return 2/return 4/' "$DIR_INC/zzz.odin"
	if [[ $dirinc_ok == 1 ]] && ! { inc_build build -show-timings "$DIR_INC" -o "$DIR_INC/prog" >"$TMP/dirinc2.out" 2>"$TMP/dirinc2.err" &&
	        inc_run_exit "$DIR_INC/prog" 25 &&
	        grep -q "incremental parse .* (dependency)" "$TMP/dirinc2.err" &&
	        ! grep -q "timings: sema" "$TMP/dirinc2.err" &&
	        dir_inc_full_matches; }; then
		dirinc_ok=0
		cat "$TMP/dirinc2.err" >&2
	fi
	# First entry file (aaa.odin): the daemon's main-edit path.
	sed -i 's/return 1/return 3/' "$DIR_INC/aaa.odin"
	if [[ $dirinc_ok == 1 ]] && ! { inc_build build -show-timings "$DIR_INC" -o "$DIR_INC/prog" >"$TMP/dirinc3.out" 2>"$TMP/dirinc3.err" &&
	        inc_run_exit "$DIR_INC/prog" 27 &&
	        grep -q "timings:   incremental" "$TMP/dirinc3.err" &&
	        ! grep -q "timings: sema" "$TMP/dirinc3.err" &&
	        dir_inc_full_matches; }; then
		dirinc_ok=0
		cat "$TMP/dirinc3.err" >&2
	fi
	# A new entry file changes the entry package's file set: fall back.
	cat > "$DIR_INC/mmm.odin" <<'EOF'
package main
extra :: proc() -> int {
	return 100
}
EOF
	sed -i 's/return first() + helper() + dep.value()/return first() + helper() + dep.value() + extra()/' "$DIR_INC/zzz.odin"
	if [[ $dirinc_ok == 1 ]] && ! { inc_build build "$DIR_INC" -o "$DIR_INC/prog" >"$TMP/dirinc4.out" 2>"$TMP/dirinc4.err" &&
	        inc_run_exit "$DIR_INC/prog" 127; }; then
		dirinc_ok=0
		cat "$TMP/dirinc4.err" >&2
	fi
	if [[ $dirinc_ok == 1 ]]; then
		echo "ok   incremental_directory_entry_daemon"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_directory_entry_daemon" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_directory_entry_daemon: seed build failed" >&2
	cat "$TMP/dirinc0.err" >&2
	fail=$((fail + 1))
fi

# 10c. A second edit in the same daemon replays cached emission for the
# unchanged procedures; the result must match a full build byte for byte.
cat > "$INC_DIR/replay.odin" <<'EOF'
package main
import "dep"
helper :: proc(x: int) -> int {
	return x * 2 + 1
}
main :: proc() -> int {
	return helper(dep.value()) + 1
}
EOF
if inc_build build "$INC_DIR/replay.odin" -o "$INC_DIR/replay_prog" >"$TMP/inc10c.out" 2>"$TMP/inc10c.err"; then
	# First edit: the daemon re-checks and re-emits the changed procedure.
	sed -i 's/return x \* 2 + 1/return x * 2 + 2/' "$INC_DIR/replay.odin"
	inc_build build "$INC_DIR/replay.odin" -o "$INC_DIR/replay_prog" >"$TMP/inc10c2.out" 2>"$TMP/inc10c2.err"
	# Second edit: emission of the unchanged procedures is replayed.
	sed -i 's/return helper(dep.value()) + 1/return helper(dep.value()) + 2/' "$INC_DIR/replay.odin"
	if inc_build build -show-timings "$INC_DIR/replay.odin" -o "$INC_DIR/replay_prog" >"$TMP/inc10c3.out" 2>"$TMP/inc10c3.err" &&
	   grep -q "replayed" "$TMP/inc10c3.err" &&
	   grep -q "timings: incremental" "$TMP/inc10c3.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/replay.odin" -o "$INC_DIR/replay_full" >/dev/null 2>&1
		if cmp -s "$INC_DIR/replay_prog" "$INC_DIR/replay_full"; then
			echo "ok   incremental_emit_replay_matches_full_build"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_emit_replay_matches_full_build: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_emit_replay_matches_full_build: replay not reported" >&2
		cat "$TMP/inc10c3.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_emit_replay_matches_full_build: initial build failed" >&2
	cat "$TMP/inc10c.err" >&2
	fail=$((fail + 1))
fi

# 10d. Editing a top-level constant rebuilds incrementally through the daemon
# and matches a full build byte for byte.
cat > "$INC_DIR/const_edit.odin" <<'EOF'
package main

VALUE :: 3
OTHER :: VALUE + 2

main :: proc() -> int {
	return VALUE + OTHER
}
EOF
if inc_build build "$INC_DIR/const_edit.odin" -o "$INC_DIR/const_edit_prog" >"$TMP/inc10d.out" 2>"$TMP/inc10d.err" &&
   inc_run_exit "$INC_DIR/const_edit_prog" 8; then
	sed -i 's/VALUE :: 3/VALUE :: 40/' "$INC_DIR/const_edit.odin"
	if inc_build build -show-timings "$INC_DIR/const_edit.odin" -o "$INC_DIR/const_edit_prog" >"$TMP/inc10d2.out" 2>"$TMP/inc10d2.err" &&
	   inc_run_exit "$INC_DIR/const_edit_prog" 82 &&
	   grep -q "timings:   incremental" "$TMP/inc10d2.err" &&
	   ! grep -q "timings: sema" "$TMP/inc10d2.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/const_edit.odin" -o "$INC_DIR/const_edit_full" >/dev/null 2>&1
		if cmp -s "$INC_DIR/const_edit_prog" "$INC_DIR/const_edit_full"; then
			echo "ok   incremental_const_edit_matches_full_build"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_const_edit_matches_full_build: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_const_edit_matches_full_build: daemon path not used or wrong result" >&2
		cat "$TMP/inc10d2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_const_edit_matches_full_build: initial build failed" >&2
	cat "$TMP/inc10d.err" >&2
	fail=$((fail + 1))
fi

# 10d2. Adding a procedure to the main file is served from the live session:
# the new procedure is checked on its own (its signature resolved, its body
# through the session edit path), every existing procedure replays, and the
# binary matches a full build byte for byte. A later body edit of the added
# procedure is checked afresh the same way, and a semantic error in it still
# fails the build with the checker's diagnostic.
cat > "$INC_DIR/add_proc.odin" <<'EOF'
package main

base :: proc() -> int {
	return 3
}

main :: proc() -> int {
	return base()
}
EOF
addproc_full_matches() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_full" >/dev/null 2>&1 &&
	cmp -s "$INC_DIR/add_proc_prog" "$INC_DIR/add_proc_full"
}
if inc_build build "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_prog" >"$TMP/inc10d2.out" 2>"$TMP/inc10d2.err" &&
   inc_run_exit "$INC_DIR/add_proc_prog" 3; then
	addproc_ok=1
	# Insert a dead helper before `base`.
	sed -i 's/^base :: proc/helper :: proc(x: int) -> int {\n\treturn x * 3\n}\n\nbase :: proc/' "$INC_DIR/add_proc.odin"
	if ! { inc_build build -show-timings "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_prog" >"$TMP/inc10d2b.out" 2>"$TMP/inc10d2b.err" &&
	       inc_run_exit "$INC_DIR/add_proc_prog" 3 &&
	       grep -q "timings:   incremental" "$TMP/inc10d2b.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d2b.err" &&
	       addproc_full_matches; }; then
		addproc_ok=0
		cat "$TMP/inc10d2b.err" >&2
	fi
	# The first body edit of the added procedure is checked afresh as well.
	sed -i 's/return x \* 3/return x * 4/' "$INC_DIR/add_proc.odin"
	if [[ $addproc_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_prog" >"$TMP/inc10d2c.out" 2>"$TMP/inc10d2c.err" &&
	       inc_run_exit "$INC_DIR/add_proc_prog" 3 &&
	       grep -q "timings:   incremental" "$TMP/inc10d2c.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d2c.err" &&
	       addproc_full_matches; }; then
		addproc_ok=0
		cat "$TMP/inc10d2c.err" >&2
	fi
	# A semantic error in the added procedure still fails the build.
	sed -i 's/return x \* 4/return x * 4 + missing_name/' "$INC_DIR/add_proc.odin"
	if [[ $addproc_ok == 1 ]]; then
		if inc_build build "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_prog" >"$TMP/inc10d2d.out" 2>"$TMP/inc10d2d.err"; then
			fail_echo "FAIL incremental_add_proc_resumes: erroneous added procedure was accepted" >&2
			addproc_ok=0
		elif ! grep -q "undeclared identifier 'missing_name'" "$TMP/inc10d2d.err"; then
			addproc_ok=0
			cat "$TMP/inc10d2d.err" >&2
		fi
	fi
	sed -i 's/return x \* 4 + missing_name/return x * 4/' "$INC_DIR/add_proc.odin"
	# Cleanup: removing it again is served by the image cache or a full build
	# (the incr_stream harness measures the served removal), it only has to
	# produce the right program.
	sed -i '/^helper :: proc/,/^}$/d' "$INC_DIR/add_proc.odin"
	if [[ $addproc_ok == 1 ]] && ! { inc_build build "$INC_DIR/add_proc.odin" -o "$INC_DIR/add_proc_prog" >"$TMP/inc10d2e.out" 2>"$TMP/inc10d2e.err" &&
	       inc_run_exit "$INC_DIR/add_proc_prog" 3 &&
	       addproc_full_matches; }; then
		addproc_ok=0
		cat "$TMP/inc10d2e.err" >&2
	fi
	if [[ $addproc_ok == 1 ]]; then
		echo "ok   incremental_add_proc_resumes"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_add_proc_resumes" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_add_proc_resumes: initial build failed" >&2
	cat "$TMP/inc10d2.err" >&2
	fail=$((fail + 1))
fi

# 10d2b. Adding a constant to the main file is served from the live session:
# the declaration is spliced into the session's AST and constant environment,
# a body using it in the same request is re-checked against it, and the binary
# matches a full build byte for byte. An unused addition is a pure emission
# replay; an erroneous one still fails the build with the checker's
# diagnostic; one used as a type is not resolvable from the session and falls
# back to a full check that builds the right program.
cat > "$INC_DIR/add_const.odin" <<'EOF'
package main

LIMIT :: 3

main :: proc() -> int {
	total := 0
	for i in 0 ..< LIMIT {
		total += i
	}
	return total
}
EOF
addconst_full_matches() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_full" >/dev/null 2>&1 &&
	cmp -s "$INC_DIR/add_const_prog" "$INC_DIR/add_const_full"
}
if inc_build build "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_prog" >"$TMP/inc10d2b2.out" 2>"$TMP/inc10d2b2.err" &&
   inc_run_exit "$INC_DIR/add_const_prog" 3; then
	addconst_ok=1
	# A new constant used by a re-checked body.
	sed -i 's/^LIMIT :: 3/LIMIT :: 3\nSTEP :: 2/' "$INC_DIR/add_const.odin"
	sed -i 's/total += i$/total += i * STEP/' "$INC_DIR/add_const.odin"
	if ! { inc_build build -show-timings "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_prog" >"$TMP/inc10d2b2b.out" 2>"$TMP/inc10d2b2b.err" &&
	       inc_run_exit "$INC_DIR/add_const_prog" 6 &&
	       grep -q "timings:   incremental" "$TMP/inc10d2b2b.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d2b2b.err" &&
	       addconst_full_matches; }; then
		addconst_ok=0
		cat "$TMP/inc10d2b2b.err" >&2
	fi
	# An unused addition replays every procedure.
	sed -i 's/^STEP :: 2/STEP :: 2\nUNUSED :: 7/' "$INC_DIR/add_const.odin"
	if [[ $addconst_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_prog" >"$TMP/inc10d2b2c.out" 2>"$TMP/inc10d2b2c.err" &&
	       inc_run_exit "$INC_DIR/add_const_prog" 6 &&
	       grep -q "incremental emit+link.*replayed, 0 emitted" "$TMP/inc10d2b2c.err" &&
	       addconst_full_matches; }; then
		addconst_ok=0
		cat "$TMP/inc10d2b2c.err" >&2
	fi
	# A semantic error in the added constant still fails the build.
	sed -i 's/^UNUSED :: 7/UNUSED :: 7\nBAD :: missing_name/' "$INC_DIR/add_const.odin"
	if [[ $addconst_ok == 1 ]]; then
		if inc_build build "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_prog" >"$TMP/inc10d2b2d.out" 2>"$TMP/inc10d2b2d.err"; then
			fail_echo "FAIL incremental_add_const_resumes: erroneous added constant was accepted" >&2
			addconst_ok=0
		elif ! grep -q "missing_name' is not a compile-time constant" "$TMP/inc10d2b2d.err"; then
			addconst_ok=0
			cat "$TMP/inc10d2b2d.err" >&2
		fi
	fi
	sed -i '/^BAD :: missing_name$/d' "$INC_DIR/add_const.odin"
	# A constant used as a type cannot be resolved from the session (the type
	# alias is registered by the full declaration pass): the request falls
	# back to a full check, which must build the right program.
	sed -i 's/^UNUSED :: 7/UNUSED :: 7\nMyInt :: int/' "$INC_DIR/add_const.odin"
	sed -i 's/total := 0/total := 0\n\tx: MyInt = 1/' "$INC_DIR/add_const.odin"
	sed -i 's/return total/return total + int(x)/' "$INC_DIR/add_const.odin"
	if ! { inc_build build -show-timings "$INC_DIR/add_const.odin" -o "$INC_DIR/add_const_prog" >"$TMP/inc10d2b2e.out" 2>"$TMP/inc10d2b2e.err" &&
	       inc_run_exit "$INC_DIR/add_const_prog" 7 &&
	       grep -q "timings: sema" "$TMP/inc10d2b2e.err" &&
	       addconst_full_matches; }; then
		addconst_ok=0
		cat "$TMP/inc10d2b2e.err" >&2
	fi
	if [[ $addconst_ok == 1 ]]; then
		echo "ok   incremental_add_const_resumes"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_add_const_resumes" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_add_const_resumes: initial build failed" >&2
	cat "$TMP/inc10d2b2.err" >&2
fi

# 10d2c. The daemon retires itself once its resident set grew past the serving
# budget: its arena can never give memory back, so a long request stream would
# grow it without bound. The request that crosses the budget is served; the
# next one is not (the daemon is gone) and must still build the right program.
cat > "$INC_DIR/mem_budget.odin" <<'EOF'
package main

value :: proc() -> int {
	return 1
}

main :: proc() -> int {
	return value()
}
EOF
membudget_full_matches() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/mem_budget.odin" -o "$INC_DIR/mem_budget_full" >/dev/null 2>&1 &&
	cmp -s "$INC_DIR/mem_budget_prog" "$INC_DIR/mem_budget_full"
}
# A zero budget retires the daemon after the first served request.
membuild() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$INC_CACHE" ODINC_CACHE=all,-build_iface ODINC_DEBUG_DAEMON_MEM_MB=0 "$ODIN_BIN" "$@"
}
if membuild build "$INC_DIR/mem_budget.odin" -o "$INC_DIR/mem_budget_prog" >"$TMP/inc10m.out" 2>"$TMP/inc10m.err" &&
   inc_run_exit "$INC_DIR/mem_budget_prog" 1; then
	mem_ok=1
	# Served by the daemon; the budget is exceeded afterwards, so it retires.
	sed -i 's/return 1/return 2/' "$INC_DIR/mem_budget.odin"
	if ! { membuild build -show-timings "$INC_DIR/mem_budget.odin" -o "$INC_DIR/mem_budget_prog" >"$TMP/inc10ma.out" 2>"$TMP/inc10ma.err" &&
	       inc_run_exit "$INC_DIR/mem_budget_prog" 2 &&
	       grep -q "timings:   incremental" "$TMP/inc10ma.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10ma.err" &&
	       membudget_full_matches; }; then
		mem_ok=0
		cat "$TMP/inc10ma.err" >&2
	fi
	# The retired daemon cannot serve the next edit; the fallback is correct.
	sed -i 's/return 2/return 3/' "$INC_DIR/mem_budget.odin"
	if [[ $mem_ok == 1 ]] && ! { membuild build -show-timings "$INC_DIR/mem_budget.odin" -o "$INC_DIR/mem_budget_prog" >"$TMP/inc10mb.out" 2>"$TMP/inc10mb.err" &&
	       inc_run_exit "$INC_DIR/mem_budget_prog" 3 &&
	       ! grep -q "timings:   incremental" "$TMP/inc10mb.err" &&
	       membudget_full_matches; }; then
		mem_ok=0
		cat "$TMP/inc10mb.err" >&2
	fi
	if [[ $mem_ok == 1 ]]; then
		echo "ok   incremental_daemon_memory_budget_retires"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_daemon_memory_budget_retires" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_daemon_memory_budget_retires: initial build failed" >&2
	cat "$TMP/inc10m.err" >&2
	fail=$((fail + 1))
fi

# 10d3. Adding an import to the main file is served from the live session when
# the imported package is already part of the session's load: the flattened
# AST gains no declarations, so the checked program is unchanged and emission
# replays everything. The binary matches a full build byte for byte. A new
# alias may also be used by the same edit in a body that is re-checked, while
# an import of a package the load does not contain falls back to the full
# build, and an erroneous edit still reports the checker's diagnostic.
cat > "$INC_DIR/import_prog.odin" <<'EOF'
package main

import "core:fmt"

main :: proc() -> int {
	fmt.println("import")
	return 0
}
EOF
# The reference uses the same cache feature set with the daemon disabled: an
# ODINC_NO_CACHE build of a program with imports differs from a cached one by
# layout alone - the session check path skips the checked-tree inliner, see
# docs/inliner.md - so it is not a byte-for-byte oracle here.
imp_ref_cache="$TMP/inc_import_ref_cache"
imp_full_matches() {
	rm -rf "$imp_ref_cache"
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$imp_ref_cache" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog_full" >/dev/null 2>&1 &&
	cmp -s "$INC_DIR/import_prog" "$INC_DIR/import_prog_full"
}
if inc_build build "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3.out" 2>"$TMP/inc10d3.err" &&
   inc_run_exit "$INC_DIR/import_prog" 0; then
	imp_ok=1
	# (a) A second, unused import of the already-loaded fmt package.
	sed -i 's|^import "core:fmt"$|import "core:fmt"\nimport "core:strings"|' "$INC_DIR/import_prog.odin"
	if ! { inc_build build -show-timings "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3a.out" 2>"$TMP/inc10d3a.err" &&
	       inc_run_exit "$INC_DIR/import_prog" 0 &&
	       grep -q "timings:   incremental" "$TMP/inc10d3a.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d3a.err" &&
	       imp_full_matches; }; then
		imp_ok=0
		cat "$TMP/inc10d3a.err" >&2
	fi
	# (b) A new alias used by a body edit of the same request.
	sed -i 's|^import "core:strings"$|import "core:strings"\nimport f "core:fmt"|' "$INC_DIR/import_prog.odin"
	sed -i 's|fmt.println("import")|f.println("import")|' "$INC_DIR/import_prog.odin"
	if [[ $imp_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3b.out" 2>"$TMP/inc10d3b.err" &&
	       inc_run_exit "$INC_DIR/import_prog" 0 &&
	       grep -q "timings:   incremental" "$TMP/inc10d3b.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d3b.err" &&
	       imp_full_matches; }; then
		imp_ok=0
		cat "$TMP/inc10d3b.err" >&2
	fi
	# (c) An import of a package outside the session's load falls back and
	# still builds the right program. No byte comparison: a fallback build
	# runs in the warm cache, whose cached emission entries can shift the
	# layout of an otherwise identical program (pre-existing).
	sed -i 's|^import f "core:fmt"$|import f "core:fmt"\nimport "core:image/png"|' "$INC_DIR/import_prog.odin"
	if [[ $imp_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3c.out" 2>"$TMP/inc10d3c.err" &&
	       inc_run_exit "$INC_DIR/import_prog" 0 &&
	       grep -q "timings: sema" "$TMP/inc10d3c.err"; }; then
		imp_ok=0
		cat "$TMP/inc10d3c.err" >&2
	fi
	# (d) A semantic error in the same edit still fails with the diagnostic.
	sed -i 's|^import "core:image/png"$||' "$INC_DIR/import_prog.odin"
	sed -i 's|return 0|return missing_name|' "$INC_DIR/import_prog.odin"
	if [[ $imp_ok == 1 ]]; then
		if inc_build build "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3d.out" 2>"$TMP/inc10d3d.err"; then
			fail_echo "FAIL incremental_added_import_resumes: erroneous edit was accepted" >&2
			imp_ok=0
		elif ! grep -q "undeclared identifier 'missing_name'" "$TMP/inc10d3d.err"; then
			imp_ok=0
			cat "$TMP/inc10d3d.err" >&2
		fi
	fi
	sed -i 's|return missing_name|return 0|' "$INC_DIR/import_prog.odin"
	if [[ $imp_ok == 1 ]] && ! { inc_build build "$INC_DIR/import_prog.odin" -o "$INC_DIR/import_prog" >"$TMP/inc10d3e.out" 2>"$TMP/inc10d3e.err" &&
	       inc_run_exit "$INC_DIR/import_prog" 0; }; then
		imp_ok=0
		cat "$TMP/inc10d3e.err" >&2
	fi
	if [[ $imp_ok == 1 ]]; then
		echo "ok   incremental_added_import_resumes"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_added_import_resumes" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_added_import_resumes: initial build failed" >&2
	cat "$TMP/inc10d3.err" >&2
	fail=$((fail + 1))
fi

# 10d4. The daemon and image cache identity carries the checker-affecting
# client options. -vet turns the deprecated core: import warning into an
# error: a plain daemon (warmed here) must never serve a -vet build, or the
# error is silently skipped. The reverse direction matters too: a vet daemon
# absorbs body edits, but refuses a main edit that adds a deprecated import
# (the splice path never runs the loader, so it would skip the diagnostic).
VET_DIR="$TMP/inc_vet"
VET_CACHE="$TMP/inc_vet_cache"
mkdir -p "$VET_DIR/root/base/runtime" "$VET_DIR/root/core"
cat > "$VET_DIR/root/base/runtime/runtime.odin" <<'EOF'
package runtime
answer :: proc() -> int { return 42 }
EOF
cat > "$VET_DIR/main.odin" <<'EOF'
package main

import "core:runtime"

main :: proc() -> int {
	if runtime.answer() != 42 { return 1 }
	return 42
}
EOF
vet_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$VET_CACHE" ODIN_ROOT="$VET_DIR/root" "$ODIN_BIN" "$@"
}
vet_ok=1
if vet_build build "$VET_DIR/main.odin" -o "$VET_DIR/prog" >"$TMP/inc10d4.out" 2>"$TMP/inc10d4.err" &&
   inc_run_exit "$VET_DIR/prog" 42; then
	# A body edit is served by the warm daemon...
	sed -i 's/return 42/return 40 + 2/' "$VET_DIR/main.odin"
	if ! { vet_build build -show-timings "$VET_DIR/main.odin" -o "$VET_DIR/prog" >"$TMP/inc10d4a.out" 2>"$TMP/inc10d4a.err" &&
	       inc_run_exit "$VET_DIR/prog" 42 &&
	       grep -q "incremental client .* (Ok)" "$TMP/inc10d4a.err"; }; then
		vet_ok=0
		cat "$TMP/inc10d4a.err" >&2
	fi
	# ...but the same program under -vet must not be.
	if [[ $vet_ok == 1 ]]; then
		if vet_build build "$VET_DIR/main.odin" -vet -o "$VET_DIR/prog_vet" >"$TMP/inc10d4b.out" 2>"$TMP/inc10d4b.err"; then
			echo "FAIL incremental_option_identity: -vet build served by the plain daemon" >&2
			vet_ok=0
		elif ! grep -q 'error: import "core:runtime" has been deprecated' "$TMP/inc10d4b.err"; then
			vet_ok=0
			cat "$TMP/inc10d4b.err" >&2
		fi
	fi
else
	echo "FAIL incremental_option_identity: initial build failed" >&2
	cat "$TMP/inc10d4.err" >&2
	vet_ok=0
fi
if [[ $vet_ok == 1 ]]; then
	echo "ok   incremental_option_identity"
	pass=$((pass + 1))
else
	echo "FAIL incremental_option_identity" >&2
	fail=$((fail + 1))
fi
cat > "$VET_DIR/vet_main.odin" <<'EOF'
package main

import rt "base:runtime"

main :: proc() -> int {
	if rt.answer() != 42 { return 1 }
	return 42
}
EOF
vet2_ok=1
if vet_build build "$VET_DIR/vet_main.odin" -vet -o "$VET_DIR/vet_prog" >"$TMP/inc10d4c.out" 2>"$TMP/inc10d4c.err" &&
   inc_run_exit "$VET_DIR/vet_prog" 42; then
	sed -i 's/return 42/return 40 + 2/' "$VET_DIR/vet_main.odin"
	if ! { vet_build build "$VET_DIR/vet_main.odin" -vet -show-timings -o "$VET_DIR/vet_prog" >"$TMP/inc10d4d.out" 2>"$TMP/inc10d4d.err" &&
	       inc_run_exit "$VET_DIR/vet_prog" 42 &&
	       grep -q "incremental client .* (Ok)" "$TMP/inc10d4d.err"; }; then
		vet2_ok=0
		cat "$TMP/inc10d4d.err" >&2
	fi
	if [[ $vet2_ok == 1 ]]; then
		sed -i 's|^import rt "base:runtime"$|import rt "base:runtime"\nimport runtime "core:runtime"|' "$VET_DIR/vet_main.odin"
		sed -i 's/rt\.answer()/runtime.answer()/' "$VET_DIR/vet_main.odin"
		if vet_build build "$VET_DIR/vet_main.odin" -vet -o "$VET_DIR/vet_prog" >"$TMP/inc10d4e.out" 2>"$TMP/inc10d4e.err"; then
			echo "FAIL incremental_option_identity_import: deprecated added import served" >&2
			vet2_ok=0
		elif ! grep -q 'error: import "core:runtime" has been deprecated' "$TMP/inc10d4e.err"; then
			vet2_ok=0
			cat "$TMP/inc10d4e.err" >&2
		fi
	fi
else
	echo "FAIL incremental_option_identity_import: initial build failed" >&2
	cat "$TMP/inc10d4c.err" >&2
	vet2_ok=0
fi
if [[ $vet2_ok == 1 ]]; then
	echo "ok   incremental_option_identity_import"
	pass=$((pass + 1))
else
	echo "FAIL incremental_option_identity_import" >&2
	fail=$((fail + 1))
fi

# 10d4b. A signature change is served from the live session: the changed
# procedure's checked record is rebuilt in place and it plus its transitive
# callers are re-checked, while every other procedure replays. The binary
# matches a full build byte for byte, a semantic error after the edit still
# fails the build with the checker's diagnostic, and a signature change whose
# caller closure is too large falls back to a full check with the right result.
cat > "$INC_DIR/sig_prog.odin" <<'EOF'
package main

scale :: proc(x: int) -> int {
	return x * 3
}

twice :: proc(v: int) -> int {
	return scale(v) + scale(v + 1)
}

main :: proc() -> int {
	return twice(2)
}
EOF
# The reference uses the same cache feature set with the daemon disabled and a
# fresh cache directory: a no-cache build differs from a cached one by layout
# alone even without imports (pre-existing), so it is not a byte oracle here.
sig_ref_cache="$TMP/inc_sig_ref_cache"
sig_full_matches() {
	rm -rf "$sig_ref_cache"
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$sig_ref_cache" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_full" >/dev/null 2>&1 &&
	cmp -s "$INC_DIR/sig_prog_prog" "$INC_DIR/sig_prog_full"
}
if inc_build build "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4.out" 2>"$TMP/inc10d4.err" &&
   inc_run_exit "$INC_DIR/sig_prog_prog" 15; then
	sig_ok=1
	# (a) A parameter is added; the two call sites are edited in the same
	# request, so those bodies change too and must be inside the re-check set.
	sed -i 's/scale :: proc(x: int) -> int {/scale :: proc(x: int, factor: int) -> int {/;
	        s/return x \* 3/return x * factor/;
	        s/return scale(v) + scale(v + 1)/return scale(v, 3) + scale(v + 1, 3)/' "$INC_DIR/sig_prog.odin"
	if ! { inc_build build -show-timings "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4a.out" 2>"$TMP/inc10d4a.err" &&
	       inc_run_exit "$INC_DIR/sig_prog_prog" 15 &&
	       grep -q "timings:   incremental" "$TMP/inc10d4a.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d4a.err" &&
	       sig_full_matches; }; then
		sig_ok=0
		cat "$TMP/inc10d4a.err" >&2
	fi
	# (b) The return type changes; the callers convert the result.
	sed -i 's/scale :: proc(x: int, factor: int) -> int {/scale :: proc(x: int, factor: int) -> i64 {/;
	        s/return x \* factor/return i64(x * factor)/;
	        s/return scale(v, 3) + scale(v + 1, 3)/return int(scale(v, 3)) + int(scale(v + 1, 3))/' "$INC_DIR/sig_prog.odin"
	if [[ $sig_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4b.out" 2>"$TMP/inc10d4b.err" &&
	       inc_run_exit "$INC_DIR/sig_prog_prog" 15 &&
	       grep -q "timings:   incremental" "$TMP/inc10d4b.err" &&
	       ! grep -q "timings: sema" "$TMP/inc10d4b.err" &&
	       sig_full_matches; }; then
		sig_ok=0
		cat "$TMP/inc10d4b.err" >&2
	fi
	# (c) The call site no longer matches the new signature: the served
	# re-check reports the checker's error and the build fails.
	sed -i 's/scale :: proc(x: int, factor: int) -> i64 {/scale :: proc(x: int, factor: int, extra: int) -> i64 {/;
	        s/return i64(x \* factor)/return i64(x * factor + extra)/' "$INC_DIR/sig_prog.odin"
	if [[ $sig_ok == 1 ]]; then
		if inc_build build "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4c.out" 2>"$TMP/inc10d4c.err"; then
			fail_echo "FAIL incremental_signature_edit_resumes: erroneous signature edit was accepted" >&2
			sig_ok=0
		elif ! grep -qi "argument" "$TMP/inc10d4c.err"; then
			sig_ok=0
			cat "$TMP/inc10d4c.err" >&2
		fi
	fi
	# Back to the last good declaration; the next build is served or falls back
	# but must produce the right program.
	sed -i 's/scale :: proc(x: int, factor: int, extra: int) -> i64 {/scale :: proc(x: int, factor: int) -> i64 {/;
	        s/return i64(x \* factor + extra)/return i64(x * factor)/' "$INC_DIR/sig_prog.odin"
	if [[ $sig_ok == 1 ]] && ! { inc_build build "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4d.out" 2>"$TMP/inc10d4d.err" &&
	       inc_run_exit "$INC_DIR/sig_prog_prog" 15 &&
	       sig_full_matches; }; then
		sig_ok=0
		cat "$TMP/inc10d4d.err" >&2
	fi
	# (e) A combined edit - a new alias for an already-loaded package plus a
	# signature change - must not be served as a pure replay: the import path
	# refreshes the skeleton hashes from the new file, so without its own
	# identity check the signature edit would be swallowed. The program's
	# result changes, so a stale serve cannot pass.
	sed -i 's/^package main$/package main\n\nimport "core:fmt"/; s/return twice(2)/fmt.println("sig")\n\treturn twice(2)/' "$INC_DIR/sig_prog.odin"
	if [[ $sig_ok == 1 ]]; then
		inc_build build "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4e0.out" 2>"$TMP/inc10d4e0.err" || sig_ok=0
	fi
	sed -i 's/^import "core:fmt"$/import "core:fmt"\nimport f "core:fmt"/;
	        s/scale :: proc(x: int, factor: int) -> i64 {/scale :: proc(x: int, factor: int, bias: int) -> i64 {/;
	        s/return i64(x \* factor)/return i64(x * factor + bias)/;
	        s/scale(v, 3)/scale(v, 4, 0)/g; s/scale(v + 1, 3)/scale(v + 1, 4, 0)/' "$INC_DIR/sig_prog.odin"
	if [[ $sig_ok == 1 ]] && ! { inc_build build -show-timings "$INC_DIR/sig_prog.odin" -o "$INC_DIR/sig_prog_prog" >"$TMP/inc10d4e.out" 2>"$TMP/inc10d4e.err" &&
	       inc_run_exit "$INC_DIR/sig_prog_prog" 20 &&
	       grep -q "timings: sema" "$TMP/inc10d4e.err"; }; then
		sig_ok=0
		cat "$TMP/inc10d4e.err" >&2
	fi
	if [[ $sig_ok == 1 ]]; then
		echo "ok   incremental_signature_edit_resumes"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_signature_edit_resumes" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_signature_edit_resumes: initial build failed" >&2
	cat "$TMP/inc10d4.err" >&2
	fail=$((fail + 1))
fi

# 10d5. A signature change whose transitive caller closure exceeds the resume
# cap falls back to the full check and still builds the right program (70
# callers, every call site edited with the signature).
{
	MANY="$INC_DIR/sig_many.odin"
	echo "package main" > "$MANY"
	echo "" >> "$MANY"
	echo "helper :: proc(x: int) -> int {" >> "$MANY"
	echo "	return x + 1" >> "$MANY"
	echo "}" >> "$MANY"
	echo "" >> "$MANY"
	main_expr=""
	for i in $(seq 0 69); do
		echo "caller$i :: proc() -> int {" >> "$MANY"
		echo "	return helper($i)" >> "$MANY"
		echo "}" >> "$MANY"
		echo "" >> "$MANY"
		if [[ -z "$main_expr" ]]; then main_expr="caller$i()"; else main_expr="$main_expr + caller$i()"; fi
	done
	echo "main :: proc() -> int {" >> "$MANY"
	echo "	return ($main_expr) & 255" >> "$MANY"
	echo "}" >> "$MANY"
	# sum(1..70) = 2485, & 255 = 181.
	if inc_build build "$MANY" -o "$INC_DIR/sig_many_prog" >"$TMP/inc10d5.out" 2>"$TMP/inc10d5.err" &&
	   inc_run_exit "$INC_DIR/sig_many_prog" 181; then
		sed -i 's/helper :: proc(x: int) -> int {/helper :: proc(x: int, y: int) -> int {/;
		        s/return x + 1/return x + y/' "$MANY"
		sed -i 's/return helper(\([0-9]*\))/return helper(\1, 1)/' "$MANY"
		# 70 callers plus the callee exceed the cap: the full check runs.
		if inc_build build -show-timings "$MANY" -o "$INC_DIR/sig_many_prog" >"$TMP/inc10d5b.out" 2>"$TMP/inc10d5b.err" &&
		   inc_run_exit "$INC_DIR/sig_many_prog" 181 &&
		   grep -q "timings: sema" "$TMP/inc10d5b.err"; then
			echo "ok   incremental_signature_many_callers_falls_back"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_signature_many_callers_falls_back: expected full-check fallback with correct result" >&2
			cat "$TMP/inc10d5b.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_signature_many_callers_falls_back: initial build failed" >&2
		cat "$TMP/inc10d5.err" >&2
		fail=$((fail + 1))
	fi
}

# 10e. A constant used in a when condition falls back to a full rebuild (the
# session keeps instantiations from the previously checked branch) and still
# matches a full build byte for byte.
cat > "$INC_DIR/const_when.odin" <<'EOF'
package main

LIMIT :: 3

main :: proc() -> int {
	when LIMIT > 2 {
		return 1
	} else {
		return 2
	}
}
EOF
if inc_build build "$INC_DIR/const_when.odin" -o "$INC_DIR/const_when_prog" >"$TMP/inc10e.out" 2>"$TMP/inc10e.err" &&
   inc_run_exit "$INC_DIR/const_when_prog" 1; then
	sed -i 's/LIMIT :: 3/LIMIT :: 1/' "$INC_DIR/const_when.odin"
	if inc_build build -show-timings "$INC_DIR/const_when.odin" -o "$INC_DIR/const_when_prog" >"$TMP/inc10e2.out" 2>"$TMP/inc10e2.err" &&
	   inc_run_exit "$INC_DIR/const_when_prog" 2 &&
	   ! grep -q "timings:   incremental" "$TMP/inc10e2.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/const_when.odin" -o "$INC_DIR/const_when_full" >/dev/null 2>&1
		if cmp -s "$INC_DIR/const_when_prog" "$INC_DIR/const_when_full"; then
			echo "ok   incremental_const_when_falls_back_and_matches"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_const_when_falls_back_and_matches: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_const_when_falls_back_and_matches: expected full rebuild with correct result" >&2
		cat "$TMP/inc10e2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_const_when_falls_back_and_matches: initial build failed" >&2
	cat "$TMP/inc10e.err" >&2
	fail=$((fail + 1))
fi

# 10f. A constant used as an array length cannot be replayed byte for byte
# (the session's type table keeps the old array type); it falls back instead.
cat > "$INC_DIR/const_array.odin" <<'EOF'
package main

COUNT :: 2

main :: proc() -> int {
	xs: [COUNT]int
	return len(xs)
}
EOF
if inc_build build "$INC_DIR/const_array.odin" -o "$INC_DIR/const_array_prog" >"$TMP/inc10f.out" 2>"$TMP/inc10f.err" &&
   inc_run_exit "$INC_DIR/const_array_prog" 2; then
	sed -i 's/COUNT :: 2/COUNT :: 4/' "$INC_DIR/const_array.odin"
	if inc_build build -show-timings "$INC_DIR/const_array.odin" -o "$INC_DIR/const_array_prog" >"$TMP/inc10f2.out" 2>"$TMP/inc10f2.err" &&
	   inc_run_exit "$INC_DIR/const_array_prog" 4 &&
	   ! grep -q "timings:   incremental" "$TMP/inc10f2.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build "$INC_DIR/const_array.odin" -o "$INC_DIR/const_array_full" >/dev/null 2>&1
		if cmp -s "$INC_DIR/const_array_prog" "$INC_DIR/const_array_full"; then
			echo "ok   incremental_const_array_len_falls_back_and_matches"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_const_array_len_falls_back_and_matches: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_const_array_len_falls_back_and_matches: expected full rebuild with correct result" >&2
		cat "$TMP/inc10f2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_const_array_len_falls_back_and_matches: initial build failed" >&2
	cat "$TMP/inc10f.err" >&2
	fail=$((fail + 1))
fi

# 10g. Adding an import and using a procedure it newly makes reachable in the
# same request: the session recheck does not drain the reachability queue a
# full check drains, so the daemon must fall back instead of serving a program
# in which the new callee has no checked body (it was emitted as its trap stub
# and the binary died with SIGILL).
cat > "$INC_DIR/import_reach.odin" <<'EOF'
package main

import "core:fmt"

main :: proc() {
	fmt.println("x")
}
EOF
if inc_build build "$INC_DIR/import_reach.odin" -o "$INC_DIR/import_reach_prog" >"$TMP/inc10g.out" 2>"$TMP/inc10g.err" &&
   [[ "$("$INC_DIR/import_reach_prog")" == "x" ]]; then
	cat > "$INC_DIR/import_reach.odin" <<'EOF'
package main

import "core:fmt"
import "core:math/bits"

main :: proc() {
	fmt.println("x", bits.len(u32(7)))
}
EOF
	if inc_build build -show-timings "$INC_DIR/import_reach.odin" -o "$INC_DIR/import_reach_prog" >"$TMP/inc10g2.out" 2>"$TMP/inc10g2.err" &&
	   [[ "$("$INC_DIR/import_reach_prog")" == "x 3" ]]; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TMP/inc_reach_ref_cache" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/import_reach.odin" -o "$INC_DIR/import_reach_ref" >/dev/null 2>&1
		if cmp -s "$INC_DIR/import_reach_prog" "$INC_DIR/import_reach_ref"; then
			echo "ok   incremental_import_added_reach_matches"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_import_added_reach_matches: binary differs from fresh-cache reference" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_import_added_reach_matches: expected a correct build after the edit" >&2
		cat "$TMP/inc10g2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_import_added_reach_matches: initial build failed" >&2
	cat "$TMP/inc10g.err" >&2
	fail=$((fail + 1))
fi

# 10h. A build that saves package interfaces must not carry the entry
# package's constants into them. The interface key does not cover the entry
# file, so a later pruned build would resolve the entry's own constant from the
# stored payload - the value of the build that saved the interface - instead of
# the current source (a main-package const is checked from source, and the
# payload's copy of it is an unattributable bare name).
IFACE_CONST_CACHE="$TMP/iface_const_cache"
mkdir -p "$IFACE_CONST_CACHE"
cat > "$INC_DIR/iface_const.odin" <<'EOF'
package main

import "core:fmt"

K :: 2

f :: proc(n: int) -> int {
	return n * K
}

main :: proc() {
	fmt.println("v", f(7))
}
EOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IFACE_CONST_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/iface_const.odin" -o "$INC_DIR/iface_const_prog" >"$TMP/inc10h.out" 2>"$TMP/inc10h.err" &&
   [[ "$("$INC_DIR/iface_const_prog")" == "v 14" ]]; then
	sed -i 's/K :: 2/K :: 3/' "$INC_DIR/iface_const.odin"
	# Same warm cache: the second build prunes the imported packages from the
	# interfaces the first one saved.
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IFACE_CONST_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/iface_const.odin" -o "$INC_DIR/iface_const_prog" >"$TMP/inc10h2.out" 2>"$TMP/inc10h2.err" &&
	   [[ "$("$INC_DIR/iface_const_prog")" == "v 21" ]]; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TMP/iface_const_ref_cache" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$INC_DIR/iface_const.odin" -o "$INC_DIR/iface_const_full" >/dev/null 2>&1
		if cmp -s "$INC_DIR/iface_const_prog" "$INC_DIR/iface_const_full"; then
			echo "ok   interface_const_does_not_override_entry"
			pass=$((pass + 1))
		else
			fail_echo "FAIL interface_const_does_not_override_entry: binary differs from fresh-cache reference" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL interface_const_does_not_override_entry: pruned rebuild used a stale constant" >&2
		cat "$TMP/inc10h2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL interface_const_does_not_override_entry: initial build failed" >&2
	cat "$TMP/inc10h.err" >&2
	fail=$((fail + 1))
fi

# 10. ODINC_NO_CACHE=1 bypasses the manifest and content cache.
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 ODINC_CACHE_DIR="$INC_CACHE" "$ODIN_BIN" build -show-timings "$INC_DIR/main.odin" -o "$INC_DIR/prog_nocache" >"$TMP/inc10.out" 2>"$TMP/inc10.err" &&
   ! grep -q "timings: cache hit" "$TMP/inc10.err" &&
   grep -q "timings: sema" "$TMP/inc10.err" &&
   inc_run_exit "$INC_DIR/prog_nocache" 16; then
	echo "ok   incremental_no_cache_bypass"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_no_cache_bypass" >&2
	cat "$TMP/inc10.err" >&2
	fail=$((fail + 1))
fi

# 11. Link cache: the daemon reuses its previous dynamic link when a same-size
# edit leaves the layout unchanged - it patches the old output instead of
# re-linking - and the patched binary still runs.
LINK_DIR="$TMP/link_proj"
LINK_CACHE="$TMP/link_cache"
mkdir -p "$LINK_DIR"
cat > "$LINK_DIR/main.odin" <<'EOF'
package main

import "core:fmt"

value :: proc() -> int { return 7 }

main :: proc() {
	fmt.println(value())
}
EOF
link_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$LINK_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@"
}
if link_build build "$LINK_DIR/main.odin" -o "$LINK_DIR/prog" >"$TMP/link11.out" 2>"$TMP/link11.err" &&
   [[ "$("$LINK_DIR/prog")" == "7" ]] &&
   sed -i 's/return 7/return 8/' "$LINK_DIR/main.odin" &&
   link_build build "$LINK_DIR/main.odin" -o "$LINK_DIR/prog" >"$TMP/link11b.out" 2>"$TMP/link11b.err" &&
   [[ "$("$LINK_DIR/prog")" == "8" ]] &&
   sed -i 's/return 8/return 9/' "$LINK_DIR/main.odin" &&
   link_build build -show-timings "$LINK_DIR/main.odin" -o "$LINK_DIR/prog" >"$TMP/link11c.out" 2>"$TMP/link11c.err" &&
   grep -q "(link patched)" "$TMP/link11c.err" &&
   [[ "$("$LINK_DIR/prog")" == "9" ]]; then
	echo "ok   incremental_link_cache_patches"
	pass=$((pass + 1))
else
	fail_echo "FAIL incremental_link_cache_patches" >&2
	cat "$TMP/link11c.err" 2>/dev/null >&2
	fail=$((fail + 1))
fi

# 12. Cache eviction (gc): entries of a compiler fingerprint that fell out of
# the recent set are swept once they leave the grace window, while entries
# within it survive; the compiler afterwards still gets warm hits. Opting out
# (-gc) never sweeps.
GC_DIR="$TMP/gc_proj"
GC_CACHE="$TMP/gc_cache"
mkdir -p "$GC_DIR"
cat > "$GC_DIR/main.odin" <<'EOF'
package main
main :: proc() -> int { return 3 }
EOF
gc_build() {
	local bin="$1"; shift
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$GC_CACHE" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$bin" "$@"
}
gc_old_files() {
	find "$GC_CACHE" -type f -mmin +30 ! -name '*.lock' ! -name 'gc.state' 2>/dev/null | wc -l
}
if gc_build "$ODIN_BIN" build "$GC_DIR/main.odin" -o "$GC_DIR/prog" >"$TMP/gc0.out" 2>"$TMP/gc0.err" &&
   inc_run_exit "$GC_DIR/prog" 3 && [[ -e "$GC_CACHE/gc.state" ]] &&
   [[ $(find "$GC_CACHE" -type f | wc -l) -gt 3 ]]; then
	find "$GC_CACHE" -type f ! -name 'gc.state' ! -name '*.lock' -exec touch -d '2 hours ago' {} +
	swept=false
	# Five distinct compiler fingerprints overflow the remembered set (4).
	for i in 1 2 3 4 5; do
		cp "$ODIN_BIN" "$TMP/odinc_gc_$i"
		if ! gc_build "$TMP/odinc_gc_$i" build "$GC_DIR/main.odin" -o "$GC_DIR/prog_$i" >"$TMP/gc$i.out" 2>"$TMP/gc$i.err"; then
			break
		fi
		if [[ $i -eq 5 ]]; then swept=true; fi
	done
	if $swept && [[ $(gc_old_files) -eq 0 ]]; then
		echo "ok   incremental_cache_gc_fingerprint"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_cache_gc_fingerprint: $(gc_old_files) old file(s) left" >&2
		fail=$((fail + 1))
	fi
	# The entries were dead for this compiler, which repopulates them: the
	# next run is a warm hit again.
	if gc_build "$ODIN_BIN" build "$GC_DIR/main.odin" -o "$GC_DIR/prog" >"$TMP/gc6.out" 2>"$TMP/gc6.err" &&
	   gc_build "$ODIN_BIN" build -show-timings "$GC_DIR/main.odin" -o "$GC_DIR/prog" >"$TMP/gc7.out" 2>"$TMP/gc7.err" &&
	   grep -q "timings: cache hit" "$TMP/gc7.err" && inc_run_exit "$GC_DIR/prog" 3; then
		echo "ok   incremental_cache_gc_keeps_warm_hits"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_cache_gc_keeps_warm_hits" >&2
		cat "$TMP/gc7.err" >&2
		fail=$((fail + 1))
	fi
	# Opt-out: the same aged entry survives a build with -gc.
	marker="$GC_CACHE/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.bin"
	printf 'x' > "$marker"
	touch -d '2 hours ago' "$marker"
	cp "$ODIN_BIN" "$TMP/odinc_gc_nogc"
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$GC_CACHE" ODINC_CACHE=all,-build_iface,-gc ODINC_NO_INCREMENTAL=1 "$TMP/odinc_gc_nogc" build "$GC_DIR/main.odin" -o "$GC_DIR/prog_nogc" >"$TMP/gc8.out" 2>"$TMP/gc8.err" &&
	   [[ -e "$marker" ]]; then
		echo "ok   incremental_cache_gc_opt_out"
		pass=$((pass + 1))
	else
		fail_echo "FAIL incremental_cache_gc_opt_out" >&2
		cat "$TMP/gc8.err" >&2
		fail=$((fail + 1))
	fi
	# A live daemon keeps entries in use: the sweep is skipped while one holds
	# its shared lock, and runs once it is gone.
	GD_CACHE="$TMP/gc_daemon_cache"
	GD_PROJ="$TMP/gc_daemon_proj"
	mkdir -p "$GD_PROJ"
	cp "$GC_DIR/main.odin" "$GD_PROJ/main.odin"
	gd_build() {
		local bin="$1"; shift
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$GD_CACHE" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$bin" "$@"
	}
	gd_ok=true
	# Fill the remembered set (4 fingerprints) so the next new one evicts.
	for i in 1 2 3; do
		cp "$ODIN_BIN" "$TMP/odinc_gd_$i"
		if ! gd_build "$TMP/odinc_gd_$i" build "$GD_PROJ/main.odin" -o "$GD_PROJ/prog_$i" >"$TMP/gd$i.out" 2>"$TMP/gd$i.err"; then
			gd_ok=false
		fi
	done
	if $gd_ok && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$GD_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$GD_PROJ/main.odin" -o "$GD_PROJ/prog" >"$TMP/gd0.out" 2>"$TMP/gd0.err"; then
		# The daemon (if the build spawned one) holds the lock now.
		sleep 0.3
		marker2="$GD_CACHE/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.bin"
		printf 'x' > "$marker2"
		find "$GD_CACHE" -type f ! -name 'gc.state' ! -name '*.lock' -exec touch -d '2 hours ago' {} +
		cp "$ODIN_BIN" "$TMP/odinc_gd_4"
		gd_build "$TMP/odinc_gd_4" build "$GD_PROJ/main.odin" -o "$GD_PROJ/prog_4" >"$TMP/gd4.out" 2>"$TMP/gd4.err" || true
		if [[ -e "$marker2" ]]; then
			echo "ok   incremental_cache_gc_spares_daemon"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_cache_gc_spares_daemon: aged entry swept while a daemon runs" >&2
			fail=$((fail + 1))
		fi
		# Stop this checkout's idle daemons; the next new fingerprint sweeps.
		sweep_odinc TERM
		sleep 0.3
		cp "$ODIN_BIN" "$TMP/odinc_gd_5"
		gd_build "$TMP/odinc_gd_5" build "$GD_PROJ/main.odin" -o "$GD_PROJ/prog_5" >"$TMP/gd5.out" 2>"$TMP/gd5.err" || true
		if [[ ! -e "$marker2" ]]; then
			echo "ok   incremental_cache_gc_after_daemon_exit"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_cache_gc_after_daemon_exit: no sweep after the daemon exited" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_cache_gc_spares_daemon: setup build failed" >&2
		cat "$TMP/gd0.err" 2>/dev/null >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_cache_gc_fingerprint: initial build/run failed" >&2
	cat "$TMP/gc0.err" >&2
	fail=$((fail + 1))
fi

# Persistent emission replay (ODINC_CACHE=all): a fresh process with no
# daemon replays unchanged procedures from the previous build's emission state.
echo "== persistent emission replay =="

EP_DIR="$TMP/emit_proj"
EP_CACHE="$TMP/emit_cache"
mkdir -p "$EP_DIR/dep"

ep_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}

ep_run_exit() {
	local bin="$1" want="$2"
	local got
	if "$bin" >/dev/null 2>&1; then got=0; else got=$?; fi
	[[ "$got" -eq "$want" ]]
}

cat > "$EP_DIR/dep/dep.odin" <<'EOF'
package dep
value :: proc() -> int { return 10 }
EOF

cat > "$EP_DIR/main.odin" <<'EOF'
package main
import "dep"

helper :: proc(x: int) -> int {
	return x + 2
}

main :: proc() -> int {
	return helper(dep.value()) + 1
}
EOF

# 1. A body edit in a fresh process replays the unchanged procedures and the
# replayed binary matches a full build byte for byte.
if ep_build build "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep1.out" 2>"$TMP/ep1.err" &&
   ep_run_exit "$EP_DIR/prog" 13; then
	sed -i 's/return x + 2/return x + 5/' "$EP_DIR/main.odin"
	if ep_build build "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep2.out" 2>"$TMP/ep2.err" &&
	   ep_run_exit "$EP_DIR/prog" 16; then
		# second edit: the entry from the previous build is replayed
		sed -i 's/return x + 5/return x + 6/' "$EP_DIR/main.odin"
		if ep_build build -show-timings "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep4.out" 2>"$TMP/ep4.err" &&
		   ep_run_exit "$EP_DIR/prog" 17 &&
		   grep -q "timings: emit replay (" "$TMP/ep4.err"; then
			mkdir -p "$EP_DIR/alt"
			cp "$EP_DIR/main.odin" "$EP_DIR/alt/main.odin"
			cp -r "$EP_DIR/dep" "$EP_DIR/alt/dep"
			timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$EP_DIR/alt/main.odin" -o "$EP_DIR/prog_full" >/dev/null 2>&1
			if cmp -s "$EP_DIR/prog" "$EP_DIR/prog_full"; then
				echo "ok   emit_replay_reuses_unchanged_procs"
				pass=$((pass + 1))
			else
				fail_echo "FAIL emit_replay_reuses_unchanged_procs: binary differs from full build" >&2
				fail=$((fail + 1))
			fi
		else
			fail_echo "FAIL emit_replay_reuses_unchanged_procs: no replay reported" >&2
			cat "$TMP/ep4.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_reuses_unchanged_procs: rebuild failed" >&2
		cat "$TMP/ep2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_reuses_unchanged_procs: initial build failed" >&2
	cat "$TMP/ep1.err" >&2
	fail=$((fail + 1))
fi
sed -i 's/return x + 6/return x + 2/' "$EP_DIR/main.odin" 2>/dev/null || true

# 2. Editing a dependency keeps the entry reachable: the entry key is the
# source layout, not file contents, and the per-procedure hashes decide what is
# re-emitted. The rebuild replays the unchanged procedures, produces the new
# result, and matches a full build of the same source byte for byte.
cp "$EP_DIR/prog" "$TMP/ep_prog_before"
sed -i 's/return 10/return 40/' "$EP_DIR/dep/dep.odin"
if ep_build build -show-timings "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep5.out" 2>"$TMP/ep5.err" &&
   ep_run_exit "$EP_DIR/prog" 43 &&
   grep -q "timings: emit replay (" "$TMP/ep5.err" &&
   ! cmp -s "$EP_DIR/prog" "$TMP/ep_prog_before"; then
	mkdir -p "$EP_DIR/alt2"
	cp "$EP_DIR/main.odin" "$EP_DIR/alt2/main.odin"
	cp -r "$EP_DIR/dep" "$EP_DIR/alt2/dep"
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$EP_DIR/alt2/main.odin" -o "$EP_DIR/prog_dep_full" >/dev/null 2>&1
	if cmp -s "$EP_DIR/prog" "$EP_DIR/prog_dep_full"; then
		echo "ok   emit_replay_dep_edit_replays_changed_procs"
		pass=$((pass + 1))
	else
		fail_echo "FAIL emit_replay_dep_edit_replays_changed_procs: binary differs from full build" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_dep_edit_replays_changed_procs" >&2
	cat "$TMP/ep5.err" >&2
	fail=$((fail + 1))
fi
sed -i 's/return 40/return 10/' "$EP_DIR/dep/dep.odin"

# 2b. A partial replay over a module with shared helper code (maps, hashers,
# deep equality): the cached helper state is reused where the replayed text is
# byte for byte identical, so an edit still replays instead of re-emitting
# everything. The replayed binary must match an independent full build.
EH_DIR="$TMP/emit_helpers"
EH_CACHE="$TMP/emit_helpers_cache"
mkdir -p "$EH_DIR"
eh_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EH_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}
cat > "$EH_DIR/main.odin" <<'EOF'
package main

import "core:fmt"

table: map[string]int

helper :: proc(x: int) -> int {
	table["b"] = x
	return x + 2
}

main :: proc() {
	table["a"] = 1
	fmt.println("a:", table["a"], "helper:", helper(1))
}
EOF
if eh_build build "$EH_DIR/main.odin" -o "$EH_DIR/prog" >"$TMP/eh1.out" 2>"$TMP/eh1.err" &&
   [[ "$("$EH_DIR/prog")" == "a: 1 helper: 3" ]]; then
	sed -i 's/return x + 2/return x + 5/' "$EH_DIR/main.odin"
	if eh_build build -show-timings "$EH_DIR/main.odin" -o "$EH_DIR/prog" >"$TMP/eh2.out" 2>"$TMP/eh2.err" &&
	   [[ "$("$EH_DIR/prog")" == "a: 1 helper: 6" ]] &&
	   grep -q "timings: emit replay (" "$TMP/eh2.err"; then
		mkdir -p "$EH_DIR/alt"
		cp "$EH_DIR/main.odin" "$EH_DIR/alt/main.odin"
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EH_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$EH_DIR/alt/main.odin" -o "$EH_DIR/prog_full" >/dev/null 2>&1
		if cmp -s "$EH_DIR/prog" "$EH_DIR/prog_full"; then
			echo "ok   emit_replay_partial_with_helpers"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_partial_with_helpers: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_partial_with_helpers: no replay or wrong result" >&2
		cat "$TMP/eh2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_partial_with_helpers: initial build failed" >&2
	cat "$TMP/eh1.err" >&2
	fail=$((fail + 1))
fi

# 2b-ii. The .rodata interning table is part of the replay state: a procedure
# re-emitted after an edit must reuse a string literal an *earlier* procedure
# already interned, exactly like the full emission did at its position. With an
# empty table it appended a second copy, moved every later rodata offset and the
# replay refused (a full re-emit of the module). The replayed binary must match
# an independent full build.
SR_DIR="$TMP/emit_shared_rodata"
SR_CACHE="$TMP/emit_shared_rodata_cache"
mkdir -p "$SR_DIR"
sr_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SR_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}
cat > "$SR_DIR/main.odin" <<'SR_EOF'
package main

import "core:fmt"

first :: proc() {
	fmt.println("shared-literal")
}

second :: proc(x: int) -> int {
	fmt.println("shared-literal")
	return x + 1
}

main :: proc() {
	first()
	fmt.println(second(1))
}
SR_EOF
if sr_build build "$SR_DIR/main.odin" -o "$SR_DIR/prog" >"$TMP/sr1.out" 2>"$TMP/sr1.err" &&
   [[ "$("$SR_DIR/prog")" == $'shared-literal\nshared-literal\n2' ]]; then
	sed -i 's/return x + 1/return x + 4/' "$SR_DIR/main.odin"
	if sr_build build -show-timings "$SR_DIR/main.odin" -o "$SR_DIR/prog" >"$TMP/sr2.out" 2>"$TMP/sr2.err" &&
	   [[ "$("$SR_DIR/prog")" == $'shared-literal\nshared-literal\n5' ]] &&
	   grep -q "timings: emit replay (" "$TMP/sr2.err"; then
		mkdir -p "$SR_DIR/alt"
		cp "$SR_DIR/main.odin" "$SR_DIR/alt/main.odin"
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SR_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SR_DIR/alt/main.odin" -o "$SR_DIR/prog_full" >/dev/null 2>&1
		if cmp -s "$SR_DIR/prog" "$SR_DIR/prog_full"; then
			echo "ok   emit_replay_shared_rodata_interning"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_shared_rodata_interning: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_shared_rodata_interning: no replay or wrong result" >&2
		cat "$TMP/sr2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_shared_rodata_interning: initial build failed" >&2
	cat "$TMP/sr1.err" >&2
	fail=$((fail + 1))
fi

# 2c. Identical-code folding compacts the fixup lists; every captured
# per-procedure span must follow its list's compaction. Two byte-identical
# map-using procedures (folded into one) before a third one left the third
# procedure's span pointing past the compacted map-info list: the package
# emission cache then indexed an invalid slice on a plain build.
ICF_DIR="$TMP/emit_icf"
ICF_CACHE="$TMP/emit_icf_cache"
mkdir -p "$ICF_DIR"
icf_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$ICF_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}
cat > "$ICF_DIR/main.odin" <<'EOF'
package main

import "core:fmt"

table: map[string]int

m1 :: proc(x: int) -> int {
	table["k1"] = x
	return x + 1
}

m2 :: proc(x: int) -> int {
	table["k1"] = x
	return x + 1
}

m3 :: proc(x: int) -> int {
	table["k3"] = x
	return x + 3
}

helper :: proc(x: int) -> int {
	return x * 2
}

main :: proc() {
	table["a"] = 1
	fmt.println(m1(1), m2(2), m3(3), helper(4))
}
EOF
if icf_build build "$ICF_DIR/main.odin" -o "$ICF_DIR/prog" >"$TMP/icf1.out" 2>"$TMP/icf1.err" &&
   [[ "$("$ICF_DIR/prog")" == "2 3 6 8" ]]; then
	sed -i 's/return x \* 2/return x * 3/' "$ICF_DIR/main.odin"
	if icf_build build -show-timings "$ICF_DIR/main.odin" -o "$ICF_DIR/prog" >"$TMP/icf2.out" 2>"$TMP/icf2.err" &&
	   [[ "$("$ICF_DIR/prog")" == "2 3 6 12" ]] &&
	   grep -q "timings: emit replay (" "$TMP/icf2.err"; then
		mkdir -p "$ICF_DIR/alt"
		cp "$ICF_DIR/main.odin" "$ICF_DIR/alt/main.odin"
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$ICF_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$ICF_DIR/alt/main.odin" -o "$ICF_DIR/prog_full" >/dev/null 2>&1
		if cmp -s "$ICF_DIR/prog" "$ICF_DIR/prog_full"; then
			echo "ok   emit_replay_folded_fixup_spans"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_folded_fixup_spans: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_folded_fixup_spans: no replay or wrong result" >&2
		cat "$TMP/icf2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_folded_fixup_spans: initial build failed" >&2
	cat "$TMP/icf1.err" >&2
	fail=$((fail + 1))
fi

# 2d. A changed procedure's type-info needs are recomputed from its new body,
# never merged into the cached ones, and the type-info region is only replayed
# when the need set is unchanged. A blob can be required with no emitted fixup
# naming it (an interface conversion bakes the dynamic type id), so the cached
# region looked reusable after an edit removed the only use of a type's type
# info, and the replayed binary carried +272 bytes of stale blobs that a full
# build never emits. Both the daemon path (reach already verified) and the
# fresh-process path (entry loaded from disk) must produce a full build's bytes.
TIN_DIR="$TMP/emit_ti_needs"
TIN_CACHE="$TMP/emit_ti_needs_cache"
mkdir -p "$TIN_DIR"
tin_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TIN_CACHE" "$ODIN_BIN" "$@"
}
tin_build_off() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TIN_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}
cat > "$TIN_DIR/main.odin" <<'EOF'
package main

import "core:fmt"

Only :: struct { x: int }

main :: proc() {
	total := 0
	o := Only{7}
	a := any(o)
	if v, ok := a.(Only); ok {
		total += v.x
	}
	fmt.println(total)
}
EOF
# Remove the only use of Only's type info from main's body.
tin_edit() {
	sed -i '/o := Only{7}/,/^	}$/d' "$TIN_DIR/main.odin"
}
# Reference: the same source under another main path (so no entry is replayed),
# same cache and feature set, daemon off.
tin_reference() {
	mkdir -p "$TIN_DIR/alt"
	cp "$TIN_DIR/main.odin" "$TIN_DIR/alt/main.odin"
	tin_build_off build "$TIN_DIR/alt/main.odin" -out:"$TIN_DIR/prog_full" >/dev/null 2>&1
}
if tin_build build "$TIN_DIR/main.odin" -out:"$TIN_DIR/prog" >"$TMP/tin1.out" 2>"$TMP/tin1.err" &&
   [[ "$("$TIN_DIR/prog")" == "7" ]]; then
	tin_edit
	if tin_build build -show-timings "$TIN_DIR/main.odin" -out:"$TIN_DIR/prog" >"$TMP/tin2.out" 2>"$TMP/tin2.err" &&
	   [[ "$("$TIN_DIR/prog")" == "0" ]] &&
	   grep -qE "\([0-9]+ replayed, [0-9]+ emitted\)" "$TMP/tin2.err"; then
		tin_reference
		if cmp -s "$TIN_DIR/prog" "$TIN_DIR/prog_full"; then
			echo "ok   emit_replay_ti_needs_recomputed_daemon"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_ti_needs_recomputed_daemon: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_ti_needs_recomputed_daemon: no replay or wrong result" >&2
		cat "$TMP/tin2.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_ti_needs_recomputed_daemon: initial build failed" >&2
	cat "$TMP/tin1.err" >&2
	fail=$((fail + 1))
fi
# 2d-ii. The same edit with the daemon off: a fresh process loads the entry from
# disk, and the recomputed need set must be compared before replaying (the
# cached reach alone matches, the needs do not).
TIN2_DIR="$TMP/emit_ti_needs_off"
TIN2_CACHE="$TMP/emit_ti_needs_off_cache"
mkdir -p "$TIN2_DIR"
tin2_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TIN2_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@"
}
cat > "$TIN2_DIR/main.odin" <<'EOF'
package main

import "core:fmt"

Only :: struct { x: int }

main :: proc() {
	total := 0
	o := Only{7}
	a := any(o)
	if v, ok := a.(Only); ok {
		total += v.x
	}
	fmt.println(total)
}
EOF
if tin2_build build "$TIN2_DIR/main.odin" -out:"$TIN2_DIR/prog" >"$TMP/tin3.out" 2>"$TMP/tin3.err" &&
   [[ "$("$TIN2_DIR/prog")" == "7" ]]; then
	sed -i '/o := Only{7}/,/^	}$/d' "$TIN2_DIR/main.odin"
	if tin2_build build "$TIN2_DIR/main.odin" -out:"$TIN2_DIR/prog" >"$TMP/tin4.out" 2>"$TMP/tin4.err" &&
	   [[ "$("$TIN2_DIR/prog")" == "0" ]]; then
		mkdir -p "$TIN2_DIR/alt"
		cp "$TIN2_DIR/main.odin" "$TIN2_DIR/alt/main.odin"
		tin2_build build "$TIN2_DIR/alt/main.odin" -out:"$TIN2_DIR/prog_full" >/dev/null 2>&1
		if cmp -s "$TIN2_DIR/prog" "$TIN2_DIR/prog_full"; then
			echo "ok   emit_replay_ti_needs_recomputed_fresh_process"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_ti_needs_recomputed_fresh_process: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_ti_needs_recomputed_fresh_process: rebuild failed or wrong result" >&2
		cat "$TMP/tin4.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_ti_needs_recomputed_fresh_process: initial build failed" >&2
	cat "$TMP/tin3.err" >&2
	fail=$((fail + 1))
fi

# 3. A corrupt entry is rejected and the build still succeeds. The comment
# forces a whole-program cache miss so the emission store is consulted.
printf '\n// corrupt-entry round\n' >> "$EP_DIR/main.odin"
for f in "$EP_CACHE"/emit/*.bin; do
	[[ -e "$f" ]] && printf 'corrupt-emit-entry' > "$f"
done
if ep_build build "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep6.out" 2>"$TMP/ep6.err" &&
   ep_run_exit "$EP_DIR/prog" 13; then
	echo "ok   emit_replay_corrupt_entry_recovers"
	pass=$((pass + 1))
else
	fail_echo "FAIL emit_replay_corrupt_entry_recovers" >&2
	cat "$TMP/ep6.err" >&2
	fail=$((fail + 1))
fi

# 4. A daemon-served rebuild refreshes the on-disk entry, so a restarted
# daemon resumes from the last served request and not from the last full build.
ep_build_daemon() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" "$ODIN_BIN" "$@"
}
# The whole-program image cache serves comment edits by code identity now (it
# answers before the daemon is even contacted), so drop its entries: this case
# is about the daemon's emission entry refresh. Doing it before the warm build
# also guarantees the daemon is actually spawned there.
rm -f "$EP_CACHE"/*.bin "$EP_CACHE"/*.man
printf '\n// daemon warm\n' >> "$EP_DIR/main.odin"
ep_build_daemon build "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep7.out" 2>"$TMP/ep7.err" || true
ep_max_mtime() {
	local newest=0
	local t
	for f in "$EP_CACHE"/emit/*.bin; do
		[[ -e "$f" ]] || continue
		t=$(stat -c %Y "$f")
		(( t > newest )) && newest=$t
	done
	echo "$newest"
}
before_mtime=$(ep_max_mtime)
sleep 1.1
# The whole-program image cache now serves comment edits by code identity
# (it would answer before the daemon is even contacted), so drop its entries:
# this case is about the daemon's emission entry refresh.
rm -f "$EP_CACHE"/*.bin "$EP_CACHE"/*.man
printf '\n// daemon serve\n' >> "$EP_DIR/main.odin"
ep_build_daemon build "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep8.out" 2>"$TMP/ep8.err" || true
# The daemon writes the refreshed entry after replying (it is off the client's
# critical path), so poll briefly instead of statting once.
after_mtime=$(ep_max_mtime)
for _ in $(seq 1 30); do
	(( after_mtime > before_mtime )) && break
	sleep 0.1
	after_mtime=$(ep_max_mtime)
done
if (( after_mtime > before_mtime )); then
	echo "ok   emit_replay_daemon_refreshes_entry"
	pass=$((pass + 1))
else
	fail_echo "FAIL emit_replay_daemon_refreshes_entry: entry not refreshed ($before_mtime -> $after_mtime)" >&2
	cat "$TMP/ep8.err" >&2
	fail=$((fail + 1))
fi

# 5. A @static local's initializer lives in the entry data, not in any
# procedure's checked content: the globals fingerprint must invalidate the
# entry (otherwise the replayed entry would keep the old initializer).
cat > "$EP_DIR/stat.odin" <<'EOF'
package main

counter :: proc() -> int {
	@static x := 5
	x += 1
	return x
}

main :: proc() -> int {
	return counter()
}
EOF
if ep_build build "$EP_DIR/stat.odin" -o "$EP_DIR/stat" >/dev/null 2>&1 &&
   ep_build build "$EP_DIR/stat.odin" -o "$EP_DIR/stat" >/dev/null 2>&1; then
	sed -i 's/@static x := 5/@static x := 6/' "$EP_DIR/stat.odin"
	if ep_build build -show-timings "$EP_DIR/stat.odin" -o "$EP_DIR/stat" >"$TMP/ep9.out" 2>"$TMP/ep9.err" &&
	   ep_run_exit "$EP_DIR/stat" 7 &&
	   ! grep -q "timings: emit replay (" "$TMP/ep9.err"; then
		echo "ok   emit_replay_static_local_invalidates"
		pass=$((pass + 1))
	else
		fail_echo "FAIL emit_replay_static_local_invalidates" >&2
		cat "$TMP/ep9.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_static_local_invalidates: initial builds failed" >&2
	fail=$((fail + 1))
fi

# 5b. A comment-only edit in a program whose emission contains shared helper
# code (map hashing/equality, type info) still replays every procedure: the
# entry key is the source layout, and a program with no changed procedure is
# reused whole - helper layout included - as long as the module validates.
# Interface pruning is disabled for these builds: a pruned build lays the
# program out differently by design, so it is not the "full build" reference
# this case compares the replayed module against.
ep_build_no_prune() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@"
}
cat > "$EP_DIR/helpers.odin" <<'EOF'
package main

table: map[string]int

helper :: proc(x: int) -> int {
	return x + 1
}

main :: proc() -> int {
	table["a"] = 1
	table["b"] = 2
	return len(table) + table["a"] + helper(0) - 1
}
EOF
if ep_build_no_prune build "$EP_DIR/helpers.odin" -o "$EP_DIR/helpers" >"$TMP/ep5b0.out" 2>"$TMP/ep5b0.err"; then
	# The image cache would serve this comment edit by code identity before
	# the emission replay runs; clear it so the replay layer is exercised.
	rm -f "$EP_CACHE"/*.bin "$EP_CACHE"/*.man
	printf '\n// comment only\n' >> "$EP_DIR/helpers.odin"
	if ODINC_DEBUG_EMIT_REPLAY=1 ep_build_no_prune build -show-timings "$EP_DIR/helpers.odin" -o "$EP_DIR/helpers" >"$TMP/ep5b.out" 2>"$TMP/ep5b.err" &&
	   ep_run_exit "$EP_DIR/helpers" 3 &&
	   grep -qE "emit replay \([0-9]+ replayed, 0 emitted\)" "$TMP/ep5b.err"; then
		mkdir -p "$EP_DIR/alt3"
		cp "$EP_DIR/helpers.odin" "$EP_DIR/alt3/helpers.odin"
		ep_build_no_prune build "$EP_DIR/alt3/helpers.odin" -o "$EP_DIR/helpers_full" >/dev/null 2>&1
		if cmp -s "$EP_DIR/helpers" "$EP_DIR/helpers_full"; then
			echo "ok   emit_replay_comment_edit_replays_all"
			pass=$((pass + 1))
		else
			fail_echo "FAIL emit_replay_comment_edit_replays_all: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL emit_replay_comment_edit_replays_all: no full replay reported" >&2
		cat "$TMP/ep5b.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL emit_replay_comment_edit_replays_all: initial build failed" >&2
	cat "$TMP/ep5b0.err" >&2
	fail=$((fail + 1))
fi

# 6. The replay is on by default: with ODINC_CACHE unset a body edit
# still replays.
sed -i 's/return x + 2/return x + 7/' "$EP_DIR/main.odin"
if timeout "$E2E_CMD_TIMEOUT" env -u ODINC_CACHE ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$EP_CACHE" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build -show-timings "$EP_DIR/main.odin" -o "$EP_DIR/prog" >"$TMP/ep10.out" 2>"$TMP/ep10.err" &&
   grep -q "timings: emit replay (" "$TMP/ep10.err"; then
	echo "ok   emit_replay_on_by_default"
	pass=$((pass + 1))
else
	fail_echo "FAIL emit_replay_on_by_default" >&2
	cat "$TMP/ep10.err" >&2
	fail=$((fail + 1))
fi

# Interface pruning for builds (ODINC_CACHE=all, needs the package
# emission store): a pruned package's procedures must replay, otherwise the
# build retries from source. Both outcomes must produce the right program.
# Repeated (the store poisoning this guards against was intermittent): a stub
# record must never be stored for an interface-backed procedure.
echo "== build interface pruning =="

for bi_round in 1 2 3; do
	BI_DIR="$TMP/biface_$bi_round"
	BI_CACHE="$TMP/biface_cache_$bi_round"
	mkdir -p "$BI_DIR/dep"

	bi_build() {
		# Session persist is on by default and would intercept these builds
		# (resume forces an unpruned load); these cases isolate pruning.
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$BI_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-session_persist ODINC_DEBUG_PKG_EMIT=1 "$ODIN_BIN" "$@"
	}

	cat > "$BI_DIR/dep/dep.odin" <<'EOF'
package dep

Holder :: struct { v: int }

value :: proc() -> int { return 7 }
make_holder :: proc(x: int) -> Holder { return Holder{x} }
EOF

	cat > "$BI_DIR/main.odin" <<'EOF'
package main
import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	puts("biface")
	return dep.value() + dep.make_holder(3).v
}
EOF

	# 1. The pruned attempt either replays completely or aborts and retries
	# from source; both must produce the right program (never a stub, never a
	# loop), and pruning must actually have been attempted.
	bi_ok=0
	if bi_build build "$BI_DIR/main.odin" -o "$BI_DIR/prog" >/dev/null 2>&1 &&
	   ep_run_exit "$BI_DIR/prog" 10; then
		sed -i 's/dep.make_holder(3).v/dep.make_holder(4).v/' "$BI_DIR/main.odin"
		if bi_build build -show-timings "$BI_DIR/main.odin" -o "$BI_DIR/prog" 2>"$TMP/bi1.err" &&
		   ep_run_exit "$BI_DIR/prog" 11 &&
		   grep -q "interface load" "$TMP/bi1.err"; then
			bi_ok=1
		fi
	fi
	if (( bi_ok == 1 )); then
		echo "ok   build_iface_prunes_and_matches (round $bi_round)"
		pass=$((pass + 1))
	else
		fail_echo "FAIL build_iface_prunes_and_matches (round $bi_round)" >&2
		cat "$TMP/bi1.err" >&2
		fail=$((fail + 1))
	fi

	# 2. A pruned procedure that cannot be replayed aborts emission and the
	# build retries from source (never an empty body, never a loop).
	cat > "$BI_DIR/dep/dep.odin" <<'EOF'
package dep

Holder :: struct { v: int }

lookup :: proc(k: int) -> int {
	// A @static local is a package-private global whose replay record cannot
	// be validated from a pruned interface, so the attempt must abort and
	// retry from source. (A plain map body is not enough anymore: its map
	// info type resolves in the checked program and the replay succeeds.)
	@static calls := 0
	calls += 1
	m := map[int]int{1 = 2, 3 = 4}
	return m[k]
}
EOF
	cat > "$BI_DIR/retry.odin" <<'EOF'
package main
import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	puts("retry")
	return dep.lookup(3)
}
EOF
	if bi_build build "$BI_DIR/retry.odin" -o "$BI_DIR/retry" >"$TMP/bi0.out" 2>"$TMP/bi0.err" &&
	   ep_run_exit "$BI_DIR/retry" 4; then
		sed -i 's/return dep.lookup(3)/return dep.lookup(3) + 1/' "$BI_DIR/retry.odin"
		if bi_build build -show-timings "$BI_DIR/retry.odin" -o "$BI_DIR/retry" 2>"$TMP/bi2.err" &&
		   ep_run_exit "$BI_DIR/retry" 5 &&
		   grep -q "build interface: emission replay miss" "$TMP/bi2.err"; then
			echo "ok   build_iface_retries_on_replay_miss (round $bi_round)"
			pass=$((pass + 1))
		else
			fail_echo "FAIL build_iface_retries_on_replay_miss (round $bi_round): expected a retry with the right result" >&2
			cat "$TMP/bi2.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL build_iface_retries_on_replay_miss (round $bi_round): initial build failed" >&2
		cat "$TMP/bi0.err" >&2
		fail=$((fail + 1))
	fi
done

# A procedure merged by identical-code folding has no text of its own: only the
# representative's record exists. A pruned attempt that reaches the folded one
# must map it onto the representative's placement (the exact outcome a full
# build's fold produces) instead of aborting. Invariant: a cache hit never
# changes output - the alias is only accepted when the representative is
# reachable and placed and the folded procedure's address is not observable;
# anything unproven aborts the attempt and the build retries from source.
FA_DIR="$TMP/fold_alias"
FA_CACHE="$TMP/fold_alias_cache"
mkdir -p "$FA_DIR/dep"
fa_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$FA_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-session_persist ODINC_DEBUG_PKG_EMIT=1 "$ODIN_BIN" "$@"
}
cat > "$FA_DIR/dep/dep.odin" <<'EOF'
package dep

Holder :: struct { v: int }

value :: proc() -> int { return 7 }
make_holder :: proc(x: int) -> Holder { return Holder{x} }

// Identical bodies: the fold merges one onto the other.
same_a :: proc(x: int) -> int { return x * 3 + 1 }
same_b :: proc(x: int) -> int { return x * 3 + 1 }

id :: proc(x: $T) -> T { return x }
EOF
cat > "$FA_DIR/main.odin" <<'EOF'
package main
import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	puts("fold_alias")
	return dep.value() + dep.make_holder(3).v + dep.same_a(2) + dep.same_b(3) + dep.id(9)
}
EOF
if fa_build build "$FA_DIR/main.odin" -o "$FA_DIR/prog" >/dev/null 2>&1 &&
   ep_run_exit "$FA_DIR/prog" 36; then
	sed -i 's/dep.id(9)/dep.id(10)/' "$FA_DIR/main.odin"
	if fa_build build -show-timings "$FA_DIR/main.odin" -o "$FA_DIR/prog" 2>"$TMP/fa.err" &&
	   ep_run_exit "$FA_DIR/prog" 37 &&
	   grep -q " as an alias of " "$TMP/fa.err" &&
	   ! grep -q "emission replay miss" "$TMP/fa.err"; then
		echo "ok   build_iface_folded_alias_replays"
		pass=$((pass + 1))
	else
		fail_echo "FAIL build_iface_folded_alias_replays: expected an alias replay without a retry" >&2
		cat "$TMP/fa.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL build_iface_folded_alias_replays: initial build failed" >&2
	fail=$((fail + 1))
fi

# The alias is a claim about the fold decision, and the fold never merges a
# procedure whose address is observable. An edit that makes the folded
# procedure address-taken (here a procedure value in main) must therefore
# refuse the alias after emission and retry from source - never silently give
# it the representative's address. Invariant: a cache hit never changes output.
if fa_build build "$FA_DIR/main.odin" -o "$FA_DIR/prog" >/dev/null 2>&1; then
	cat > "$FA_DIR/main.odin" <<'EOF'
package main
import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	puts("fold_alias_addr")
	fp := dep.same_b
	return int(uintptr(rawptr(fp)) & 0) +
		dep.value() + dep.make_holder(3).v + dep.same_a(2) + dep.same_b(3) + dep.id(10)
}
EOF
	if fa_build build -show-timings "$FA_DIR/main.odin" -o "$FA_DIR/prog" 2>"$TMP/fa_addr.err" &&
	   ep_run_exit "$FA_DIR/prog" 37 &&
	   grep -q "is address-observable" "$TMP/fa_addr.err" &&
	   grep -q "emission replay miss" "$TMP/fa_addr.err"; then
		echo "ok   build_iface_folded_alias_refuses_address_taken"
		pass=$((pass + 1))
	else
		fail_echo "FAIL build_iface_folded_alias_refuses_address_taken: expected the alias to be refused" >&2
		cat "$TMP/fa_addr.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL build_iface_folded_alias_refuses_address_taken: initial build failed" >&2
	fail=$((fail + 1))
fi

# A failed pruned attempt retries as a plain build that still uses the package
# emission store: the full check instantiates what the pruned attempt only
# materialized from an interface, so the missing records are captured there and
# the next pruned attempt replays them. A pruned attempt itself is read-only
# for the store, and with the store disabled in the retry the miss repeats
# forever (every later pruned build misses the same record).
RC_DIR="$TMP/retry_captures"
RC_CACHE="$TMP/retry_captures_cache"
mkdir -p "$RC_DIR/dep"
rc_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$RC_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-session_persist ODINC_DEBUG_PKG_EMIT=1 "$ODIN_BIN" "$@"
}
cat > "$RC_DIR/dep/dep.odin" <<'EOF'
package dep

Holder :: struct { v: int }

id :: proc(x: $T) -> T {
	return x
}
EOF
cat > "$RC_DIR/main.odin" <<'EOF'
package main

import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	h := dep.Holder{7}
	puts("retry_captures")
	return dep.id(h.v) - 7
}
EOF
rc_ok=1
if ! rc_build build "$RC_DIR/main.odin" -o "$RC_DIR/prog" >/dev/null 2>&1 ||
   ! ep_run_exit "$RC_DIR/prog" 0; then
	rc_ok=0
fi
# Drop the emission store (the interface still carries id(int), so the pruned
# attempt resolves it and then cannot replay it) and the emit entry (so the
# retry really runs a full emission and reaches the store save).
if (( rc_ok == 1 )); then
	rm -rf "$RC_CACHE/pkgobj" "$RC_CACHE/emit"
	sed -i 's/dep.Holder{7}/dep.Holder{8}/; s/- 7/- 8/' "$RC_DIR/main.odin"
	if ! rc_build build "$RC_DIR/main.odin" -o "$RC_DIR/prog" >/dev/null 2>"$TMP/rc1.err" ||
	   ! ep_run_exit "$RC_DIR/prog" 0 ||
	   ! grep -q "emission replay miss" "$TMP/rc1.err"; then
		rc_ok=0
	fi
fi
# The retry was a plain build: the store now has the specialization, so the
# next pruned attempt replays it instead of missing again.
if (( rc_ok == 1 )); then
	sed -i 's/dep.Holder{8}/dep.Holder{9}/; s/- 8/- 9/' "$RC_DIR/main.odin"
	if ! rc_build build "$RC_DIR/main.odin" -o "$RC_DIR/prog" >/dev/null 2>"$TMP/rc2.err" ||
	   ! ep_run_exit "$RC_DIR/prog" 0 ||
	   grep -q "emission replay miss" "$TMP/rc2.err" ||
	   ! grep -q "pkg emit cache: [1-9][0-9]* proc(s) replayed" "$TMP/rc2.err"; then
		rc_ok=0
	fi
fi
if (( rc_ok == 1 )); then
	echo "ok   build_iface_retry_captures_store_records"
	pass=$((pass + 1))
else
	echo "FAIL build_iface_retry_captures_store_records" >&2
	cat "$TMP/rc1.err" "$TMP/rc2.err" >&2 || true
	fail=$((fail + 1))
fi

# A refused package-emission replay inside a pruned package must abort the
# attempt, never emit a stub. base:runtime's procedures are all marked
# `is_builtin_wrapper` by the package loader, and many of them have real
# bodies, so the wrapper exemption let a TLS-refused __init_context record
# fall through to the emitter, which produced an empty body: the default
# context stayed uninitialized (a map read then returned wrong values) and
# the build completed without a retry. Invariant: a cache hit never changes
# the output. The seed program gives the store a runtime record with a
# different TLS template; the warm build rewrites runtime's manifest at this
# program's package index; the probe build then prunes runtime and must still
# produce the same binary as a plain build.
BI2_DIR="$TMP/biface_stub"
BI2_CACHE="$TMP/biface_stub_cache"
mkdir -p "$BI2_DIR"
bi2_build() {
	local spec="$1"
	shift
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$BI2_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE="$spec" "$ODIN_BIN" build "$@"
}
cat > "$BI2_DIR/seed.odin" <<'EOF'
package main

import "core:fmt"

@(thread_local) counter: int

main :: proc() -> int {
	counter += 1
	fmt.println("seed", counter)
	return 42
}
EOF
cat > "$BI2_DIR/map_prog.odin" <<'EOF'
package main

main :: proc() -> int {
	if context.allocator.procedure == nil { return 1 }
	if context.temp_allocator.procedure == nil { return 2 }
	if context.random_generator.procedure == nil { return 3 }
	m := make(map[string]int)
	m["a"] = 7
	m["a"] += 1
	if m["a"] != 8 { return 4 }
	return 42
}
EOF
cp "$BI2_DIR/map_prog.odin" "$BI2_DIR/warm.odin"
cp "$BI2_DIR/map_prog.odin" "$BI2_DIR/probe.odin"
bi2_ok=1
# 1. Seed: a session would force an unpruned load later, so opt it out.
if ! bi2_build all,-session_persist "$BI2_DIR/seed.odin" -o "$BI2_DIR/seed" >/dev/null 2>&1 ||
   ! ep_run_exit "$BI2_DIR/seed" 42; then
	bi2_ok=0
fi
# 2. Warm: runtime's manifest is rewritten at this program's package index.
if (( bi2_ok == 1 )); then
	if ! bi2_build all "$BI2_DIR/warm.odin" -o "$BI2_DIR/warm" >/dev/null 2>&1 ||
	   ! ep_run_exit "$BI2_DIR/warm" 42; then
		bi2_ok=0
	fi
fi
# 3. Probe: a fresh path, so runtime is pruned; the record is refused by TLS.
bi2_pruned=0
if (( bi2_ok == 1 )); then
	if bi2_build all "$BI2_DIR/probe.odin" -o "$BI2_DIR/probe" -show-timings >"$TMP/bi3.out" 2>"$TMP/bi3.err" &&
	   ep_run_exit "$BI2_DIR/probe" 42 &&
	   grep -q "interface load" "$TMP/bi3.err"; then
		bi2_pruned=1
	fi
	if ! timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 "$ODIN_BIN" build "$BI2_DIR/probe.odin" -o "$BI2_DIR/probe_plain" >/dev/null 2>&1; then
		bi2_ok=0
	fi
fi
if (( bi2_ok == 1 && bi2_pruned == 1 )) && cmp -s "$BI2_DIR/probe" "$BI2_DIR/probe_plain"; then
	echo "ok   build_iface_refused_replay_never_emits_stub"
	pass=$((pass + 1))
else
	fail_echo "FAIL build_iface_refused_replay_never_emits_stub: cached build differs" >&2
	cat "$TMP/bi3.err" >&2 || true
	fail=$((fail + 1))
fi

# A stored package interface carries the declarations its storing run reached,
# not the package's whole surface. A call to a name the pruned package declares
# but the payload did not carry must be detected as an incomplete interface and
# retried from source: the checker's builtin fallback would otherwise lower it
# silently (type_info_base as the compiler builtin instead of runtime's
# procedure), and the package emission store can let that pruned attempt
# complete into a wrong binary. Invariant: a cache hit never changes the
# program's meaning.
TI_DIR="$TMP/ti_incomplete"
TI_CACHE="$TMP/ti_incomplete_cache"
mkdir -p "$TI_DIR"
ti_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TI_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-session_persist ODINC_DEBUG_EMIT_REPLAY=1 "$ODIN_BIN" "$@"
}
# Seeds runtime's interface: this program never reaches type_info_base, so the
# payload does not carry it.
cat > "$TI_DIR/seed.odin" <<'EOF'
package main
import "base:runtime"
main :: proc() -> int {
	c := runtime.default_context()
	_ = c
	return 7
}
EOF
cat > "$TI_DIR/use.odin" <<'EOF'
package main
import "base:runtime"
S :: struct { s: string }
main :: proc() -> int {
	ti := runtime.type_info_base(type_info_of(^S)).variant.(^runtime.Type_Info_Pointer).elem
	if runtime.type_info_base(ti).variant.(^runtime.Type_Info_Struct).field_count != 1 {
		return 1
	}
	return 42
}
EOF
if ti_build build "$TI_DIR/seed.odin" -o "$TI_DIR/seed" >/dev/null 2>&1 &&
   ti_build build "$TI_DIR/use.odin" -o "$TI_DIR/use" 2>"$TMP/ti_incomplete.err" &&
   ep_run_exit "$TI_DIR/use" 42 &&
   grep -q "incomplete=true, retrying" "$TMP/ti_incomplete.err"; then
	echo "ok   build_iface_incomplete_decl_retries"
	pass=$((pass + 1))
else
	fail_echo "FAIL build_iface_incomplete_decl_retries: expected the incomplete-interface retry" >&2
	cat "$TMP/ti_incomplete.err" >&2
	fail=$((fail + 1))
fi

# The incomplete test is per declaration, not per name: pruned_names is a
# union over every skipped package, so a plain builtin call (make/len/delete/
# ...) or a conversion into a pruned package's type must not mark the
# interface incomplete - their lowerings never consult the pruned package's
# AST. A pruned check of bst (which calls both through core:os and friends)
# must complete without the retry and must still hit interfaces.
IM_DIR="$TMP/im_names"
IM_CACHE="$TMP/im_names_cache"
mkdir -p "$IM_DIR"
im_check() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$IM_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_DEBUG_SKIPPABLE=1 "$ODIN_BIN" "$@"
}
cp "$ROOT/tests/src/bst.odin" "$IM_DIR/bst.odin"
im_ok=0
if im_check check "$IM_DIR/bst.odin" >/dev/null 2>&1; then
	sed -i 's/search :: proc(tree: BST, v: int) -> bool {/search :: proc(tree: ^BST, v: int) -> bool {/; s/search(tree, 3)/search(\&tree, 3)/; s/search(tree, 9)/search(\&tree, 9)/' "$IM_DIR/bst.odin"
	if im_check check -show-timings "$IM_DIR/bst.odin" 2>"$TMP/im_names.err" &&
	   grep -qE "interface load [0-9.]+ ms \([1-9][0-9]* hit\)" "$TMP/im_names.err" &&
	   ! grep -q "iface retry" "$TMP/im_names.err"; then
		im_ok=1
	fi
fi
if (( im_ok == 1 )); then
	echo "ok   iface_names_not_incomplete"
	pass=$((pass + 1))
else
	fail_echo "FAIL iface_names_not_incomplete: a builtin/conversion name must not retry" >&2
	cat "$TMP/im_names.err" >&2
	fail=$((fail + 1))
fi

# A string blob is interned module-wide: the first procedure that uses a
# literal owns its rodata bytes, and later procedures reference that earlier
# contribution. The package emission record stores such a reference by the
# string content (format v8), so the referencing procedure replays instead of
# being rejected as unclassifiable, and the replayed build stays byte-identical
# to a clean build of the same source.
PS_DIR="$TMP/pkg_string"
PS_CACHE="$TMP/pkg_string_cache"
PS_REF_CACHE="$TMP/pkg_string_ref_cache"
mkdir -p "$PS_DIR/dep"
ps_build() {
	# No interface pruning: a pruned build lays the program out differently by
	# design, and this case compares the replayed module byte for byte with a
	# clean build.
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$PS_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-build_iface,-emit_replay,-session_persist "$ODIN_BIN" "$@"
}
cat > "$PS_DIR/dep/dep.odin" <<'EOF'
package dep

x :: proc() -> string {
	return "cross-proc-literal"
}

y :: proc() -> int {
	return len("cross-proc-literal")
}

value :: proc() -> int {
	return len(x()) + y()
}
EOF
cat > "$PS_DIR/main.odin" <<'EOF'
package main
import "dep"

foreign import libc "system:c"
foreign libc {
	puts :: proc(s: cstring) -> i32 ---
}

main :: proc() -> int {
	puts("pkgstr")
	return dep.value()
}
EOF
ps_ok=0
if ps_build build "$PS_DIR/main.odin" -o "$PS_DIR/prog" >/dev/null 2>&1 &&
   ep_run_exit "$PS_DIR/prog" 36; then
	# The image cache would serve this comment edit by code identity before
	# the package emission replay runs; clear it so the replay layer is
	# exercised.
	rm -f "$PS_CACHE"/*.bin "$PS_CACHE"/*.man
	printf '\n// comment keeps the source review\n' >> "$PS_DIR/main.odin"
	if ODINC_DEBUG_PKG_EMIT=1 ps_build build -show-timings "$PS_DIR/main.odin" -o "$PS_DIR/prog" 2>"$TMP/ps1.err" &&
	   ep_run_exit "$PS_DIR/prog" 36 &&
	   grep -qE 'pkg emit: replayed "[^"]*\$y"' "$TMP/ps1.err"; then
		# The replayed module must equal an independent clean build.
		if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$PS_REF_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-build_iface,-emit_replay,-session_persist "$ODIN_BIN" build "$PS_DIR/main.odin" -o "$PS_DIR/ref" >/dev/null 2>&1 &&
		   cmp -s "$PS_DIR/prog" "$PS_DIR/ref"; then
			ps_ok=1
		fi
	fi
fi
if (( ps_ok == 1 )); then
	echo "ok   pkg_emit_rodata_string_reference_replays"
	pass=$((pass + 1))
else
	fail_echo "FAIL pkg_emit_rodata_string_reference_replays: a cross-procedure string reference must replay and match a clean build" >&2
	if [[ -f "$TMP/ps1.err" ]]; then cat "$TMP/ps1.err" >&2; fi
	fail=$((fail + 1))
fi

# Persistent daemon session (ODINC_CACHE=all): the daemon's checker
# session is written to disk, so the first build after a daemon restart resumes
# it instead of re-checking the whole program. Every resumed build must match
# an independent full build byte for byte.
echo "== persistent daemon session =="

SP_DIR="$TMP/sess_proj"
SP_CACHE="$TMP/sess_cache"
mkdir -p "$SP_DIR"

sp_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP_CACHE" ODINC_CACHE=all,-build_iface ODINC_DEBUG_SESSION=1 "$ODIN_BIN" "$@"
}

sp_run_exit() {
	local bin="$1" want="$2"
	local got
	if "$bin" >/dev/null 2>&1; then got=0; else got=$?; fi
	[[ "$got" -eq "$want" ]]
}

cat > "$SP_DIR/main.odin" <<'ODINEOF'
package main

double :: proc(x: int) -> int {
	return x * 2
}

main :: proc() -> int {
	return double(20) + 1
}
ODINEOF

# 1. Seed the session with a full build (this also starts a daemon).
if sp_build build "$SP_DIR/main.odin" -o "$SP_DIR/prog" >"$TMP/sp1.out" 2>"$TMP/sp1.err" &&
   sp_run_exit "$SP_DIR/prog" 41 &&
   find "$SP_CACHE/session" -name '*.bin' 2>/dev/null | grep -q .; then
	# 2. Kill the daemon; the next build has no in-memory state to talk to.
	sweep_odinc KILL
	sleep 0.1
	sed -i 's/return double(20) + 1/return double(21) + 1/' "$SP_DIR/main.odin"
	if sp_build build -show-timings "$SP_DIR/main.odin" -o "$SP_DIR/prog" >"$TMP/sp2.out" 2>"$TMP/sp2.err" &&
	   sp_run_exit "$SP_DIR/prog" 43 &&
	   grep -q "preload fingerprint matches" "$TMP/sp2.err" &&
	   grep -q "timings: session resume" "$TMP/sp2.err" &&
	   ! grep -q "session resume.*(rejected)" "$TMP/sp2.err" &&
	   ! grep -q "timings: sema" "$TMP/sp2.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP_CACHE.ref" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP_DIR/main.odin" -o "$SP_DIR/prog_ref" >/dev/null 2>&1
		if cmp -s "$SP_DIR/prog" "$SP_DIR/prog_ref"; then
			echo "ok   session_resume_after_daemon_restart"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_resume_after_daemon_restart: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_resume_after_daemon_restart: no resume or wrong result" >&2
		cat "$TMP/sp2.err" >&2
		fail=$((fail + 1))
	fi
	# 3. A corrupt entry is rejected and the build still succeeds (full check).
	sweep_odinc KILL
	for f in "$SP_CACHE"/session/*.bin; do
		[[ -e "$f" ]] && printf 'corrupt-session-entry' > "$f"
	done
	# The comment below would now be served by the image cache on code
	# identity alone; drop its entries so the corrupt session is really read.
	rm -f "$SP_CACHE"/*.bin "$SP_CACHE"/*.man
	printf '\n// corrupt round\n' >> "$SP_DIR/main.odin"
	if sp_build build -show-timings "$SP_DIR/main.odin" -o "$SP_DIR/prog" >"$TMP/sp3.out" 2>"$TMP/sp3.err" &&
	   sp_run_exit "$SP_DIR/prog" 43 &&
	   grep -q "timings: sema" "$TMP/sp3.err"; then
		echo "ok   session_corrupt_entry_recovers"
		pass=$((pass + 1))
	else
		fail_echo "FAIL session_corrupt_entry_recovers" >&2
		cat "$TMP/sp3.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_resume_after_daemon_restart: seed build failed" >&2
	cat "$TMP/sp1.err" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A resumed session's type table must carry the entry package's name: the
# canonical type name is written into the emitted type info (and is what
# runtime type_info_of reports), and the session payload does not store it.
# bst's fmt reflection makes type info of package-qualified runtime types
# needed, so a body edit after a daemon restart must match a clean build byte
# for byte whether the edit is served by the daemon or by the resumed process.
SP5_DIR="$TMP/sess_ti_proj"
SP5_CACHE="$TMP/sess_ti_cache"
mkdir -p "$SP5_DIR"
cp "$ROOT/tests/src/bst.odin" "$SP5_DIR/main.odin"
sp5_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP5_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@"
}
if sp5_build build "$SP5_DIR/main.odin" -o "$SP5_DIR/prog" >/dev/null 2>&1; then
	# Let the post-reply session save finish, then kill the daemon so the next
	# build has to resume the session from disk.
	sleep 0.5
	sweep_odinc KILL
	sed -i 's/insert(&tree, 5)/insert(\&tree, 6)/' "$SP5_DIR/main.odin"
	if sp5_build build -show-timings "$SP5_DIR/main.odin" -o "$SP5_DIR/prog" >"$TMP/sp5.out" 2>"$TMP/sp5.err" &&
	   grep -q "timings: session resume" "$TMP/sp5.err" &&
	   ! grep -q "session resume .*(rejected)" "$TMP/sp5.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP5_CACHE.ref" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP5_DIR/main.odin" -o "$SP5_DIR/prog_ref" >/dev/null 2>&1
		if cmp -s "$SP5_DIR/prog" "$SP5_DIR/prog_ref" && [[ "$("$SP5_DIR/prog")" == "$("$SP5_DIR/prog_ref")" ]]; then
			echo "ok   session_resume_type_info_identity"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_resume_type_info_identity: binary or output differs from a clean build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_resume_type_info_identity: edit did not resume" >&2
		cat "$TMP/sp5.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_resume_type_info_identity: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# The entry's spelling reaches the produced binary through
# Source_Code_Location (assertion messages): a daemon-served edit must keep the
# client's relative path, exactly like a full build. The daemon's own I/O uses
# the absolute path, and it used to parse under it.
SP7_DIR="$TMP/sess_path_proj"
SP7_CACHE="$TMP/sess_path_cache"
mkdir -p "$SP7_DIR"
cat > "$SP7_DIR/main.odin" <<'ODINEOF'
package main

main :: proc() {
	x := 1
	assert(x == 1)
}
ODINEOF
sp7_build() {
	( cd "$SP7_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP7_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
if sp7_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/assert(x == 1)/assert(x < 2)/' "$SP7_DIR/main.odin"
	if sp7_build build -show-timings main.odin -o prog >"$TMP/sp7.out" 2>"$TMP/sp7.err" &&
	   grep -q "timings:   incremental" "$TMP/sp7.err"; then
		( cd "$SP7_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP7_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build main.odin -o prog_ref >/dev/null 2>&1 )
		if cmp -s "$SP7_DIR/prog" "$SP7_DIR/prog_ref"; then
			echo "ok   incremental_keeps_entry_path_spelling"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_keeps_entry_path_spelling: binary differs from a full build of the same spelling" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_keeps_entry_path_spelling: edit was not served" >&2
		cat "$TMP/sp7.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_keeps_entry_path_spelling: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A served edit that moves lines must not leave stale source locations behind:
# Caller_Location data (assert messages) is resolved at check time, so a
# procedure the request did not re-check would keep the old line numbers. The
# daemon either re-checks such procedures or refuses the request; either way
# the result must match a full build of the same source.
SP8_DIR="$TMP/sess_shift_proj"
SP8_CACHE="$TMP/sess_shift_cache"
mkdir -p "$SP8_DIR"
cat > "$SP8_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

main :: proc() {
	fmt.println("main")
	use()
}

probe :: proc() -> int {
	assert(false, "boom")
	return 0
}

use :: proc() {
	probe()
}
ODINEOF
sp8_build() {
	( cd "$SP8_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP8_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
sp8_ref_build() {
	( cd "$SP8_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP8_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@" )
}
if sp8_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/^main :: proc() {/fuzz_extra :: proc(x: int) -> int {\n\treturn x + 1\n}\n\nmain :: proc() {/' "$SP8_DIR/main.odin"
	if sp8_build build main.odin -o prog >"$TMP/sp8.out" 2>"$TMP/sp8.err"; then
		sp8_ref_build build main.odin -o prog_ref >/dev/null 2>&1 || true
		"$SP8_DIR/prog" >"$TMP/sp8_run.out" 2>"$TMP/sp8_run.err" || true
		"$SP8_DIR/prog_ref" >"$TMP/sp8_ref.out" 2>"$TMP/sp8_ref.err" || true
		if cmp -s "$SP8_DIR/prog" "$SP8_DIR/prog_ref" &&
		   cmp -s "$TMP/sp8_run.out" "$TMP/sp8_ref.out" &&
		   cmp -s "$TMP/sp8_run.err" "$TMP/sp8_ref.err"; then
			echo "ok   incremental_line_shift_keeps_locations"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_line_shift_keeps_locations: stale source location after a line-moving edit" >&2
			cat "$TMP/sp8_run.err" "$TMP/sp8_ref.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_line_shift_keeps_locations: rebuild failed" >&2
		cat "$TMP/sp8.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_line_shift_keeps_locations: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# #branch_location's file line table is part of the checked procedure: a
# resumed session must restore it, or the branch location resolves against an
# empty table (wrong line, wrong file).
SP9_DIR="$TMP/sess_branch_proj"
SP9_CACHE="$TMP/sess_branch_cache"
mkdir -p "$SP9_DIR"
cat > "$SP9_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

helper :: proc() -> int {
	return 1
}

work :: proc(n: int) -> int {
	total := 0
	for i in 0 ..< n {
		defer {
			loc := #branch_location
			fmt.println("at", loc.file_path, loc.line, loc.column)
		}
		if i == 1 {
			continue
		}
		total += i
	}
	return total + helper()
}

main :: proc() {
	fmt.println(work(3))
}
ODINEOF
sp9_build() {
	( cd "$SP9_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP9_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
sp9_ref_build() {
	( cd "$SP9_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP9_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@" )
}
if sp9_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/return 1/return 2/' "$SP9_DIR/main.odin"
	if sp9_build build main.odin -o prog >/dev/null 2>&1; then
		sleep 0.5
		sweep_odinc KILL
		sed -i 's/return 2/return 3/' "$SP9_DIR/main.odin"
		if sp9_build build -show-timings main.odin -o prog >"$TMP/sp9.out" 2>"$TMP/sp9.err" &&
		   grep -q "timings: session resume" "$TMP/sp9.err" &&
		   ! grep -q "session resume.*(rejected)" "$TMP/sp9.err"; then
			sp9_ref_build build main.odin -o prog_ref >/dev/null 2>&1 || true
			if cmp -s "$SP9_DIR/prog" "$SP9_DIR/prog_ref" &&
			   [[ "$("$SP9_DIR/prog")" == "$("$SP9_DIR/prog_ref")" ]]; then
				echo "ok   session_resume_branch_location"
				pass=$((pass + 1))
			else
				fail_echo "FAIL session_resume_branch_location: binary or output differs from a clean build" >&2
				fail=$((fail + 1))
			fi
		else
			fail_echo "FAIL session_resume_branch_location: edit did not resume" >&2
			cat "$TMP/sp9.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_resume_branch_location: daemon edit failed" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_resume_branch_location: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# The instantiation substitutions of a generic instance are part of the
# procedure record: a call with a poly-typed default argument is re-checked
# with them pushed. A resumed session without them rejected the next edit.
SP10_DIR="$TMP/sess_poly_proj"
SP10_CACHE="$TMP/sess_poly_cache"
mkdir -p "$SP10_DIR"
cat > "$SP10_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

fuzz_default :: proc(x: $T, y: T = T(7)) -> T {
	return x + y
}

helper :: proc() -> int {
	return 1
}

main :: proc() {
	fmt.println(fuzz_default(1))
	fmt.println(helper())
}
ODINEOF
sp10_build() {
	( cd "$SP10_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP10_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
sp10_ref_build() {
	( cd "$SP10_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP10_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@" )
}
if sp10_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/return 1/return 2/' "$SP10_DIR/main.odin"
	if sp10_build build main.odin -o prog >/dev/null 2>&1; then
		sleep 0.5
		sweep_odinc KILL
		sed -i 's/fmt.println(helper())/fmt.println(helper() + 10)/' "$SP10_DIR/main.odin"
		if sp10_build build -show-timings main.odin -o prog >"$TMP/sp10.out" 2>"$TMP/sp10.err" &&
		   grep -q "timings: session resume" "$TMP/sp10.err" &&
		   ! grep -q "session resume.*(rejected)" "$TMP/sp10.err"; then
			sp10_ref_build build main.odin -o prog_ref >/dev/null 2>&1 || true
			if cmp -s "$SP10_DIR/prog" "$SP10_DIR/prog_ref" &&
			   [[ "$("$SP10_DIR/prog")" == "$("$SP10_DIR/prog_ref")" ]]; then
				echo "ok   session_resume_poly_default"
				pass=$((pass + 1))
			else
				fail_echo "FAIL session_resume_poly_default: binary or output differs from a clean build" >&2
				fail=$((fail + 1))
			fi
		else
			fail_echo "FAIL session_resume_poly_default: edit did not resume" >&2
			cat "$TMP/sp10.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_resume_poly_default: daemon edit failed" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_resume_poly_default: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# Two clients spelling the same entry differently share the absolute path but
# not the embedded source spelling: the second spelling must not be served
# from the first spelling's session, and every build must match a full build
# of its own spelling.
SP11_DIR="$TMP/sess_spell_proj"
SP11_CACHE="$TMP/sess_spell_cache"
mkdir -p "$SP11_DIR"
cat > "$SP11_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

helper :: proc() -> int {
	return 1
}

work :: proc(n: int) -> int {
	total := 0
	for i in 0 ..< n {
		defer {
			loc := #branch_location
			fmt.println("at", loc.file_path, loc.line, loc.column)
		}
		total += i
	}
	return total + helper()
}

main :: proc() {
	fmt.println(work(3))
}
ODINEOF
sp11_build() {
	( cd "$SP11_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP11_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
sp11_ref_build() {
	( cd "$SP11_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP11_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" "$@" )
}
if sp11_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/return 1/return 2/' "$SP11_DIR/main.odin"
	if sp11_build build main.odin -o prog >/dev/null 2>&1 &&
	   sp11_build build ./main.odin -o prog2 >"$TMP/sp11.out" 2>"$TMP/sp11.err"; then
		sp11_ref_build build ./main.odin -o prog2_ref >/dev/null 2>&1 || true
		if cmp -s "$SP11_DIR/prog2" "$SP11_DIR/prog2_ref" &&
		   [[ "$("$SP11_DIR/prog2")" == "$("$SP11_DIR/prog2_ref")" ]]; then
			echo "ok   incremental_entry_spelling_consistency"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_entry_spelling_consistency: binary or output differs from a full build of the same spelling" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_entry_spelling_consistency: rebuild failed" >&2
		cat "$TMP/sp11.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_entry_spelling_consistency: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A procedure that becomes unreachable must not stay in the image: the
# emission replay starts from its stored reach set, so a re-check that loses
# the last reference has to invalidate the entry (otherwise the dead
# procedure's code is retained with its old offsets).
SP12_DIR="$TMP/sess_shrink_proj"
SP12_CACHE="$TMP/sess_shrink_cache"
mkdir -p "$SP12_DIR"
cat > "$SP12_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

side :: proc(x: int) -> int {
	return x * 3 + 1
}

add :: proc(a, b: int) -> int {
	return a + b + side(1)
}

main :: proc() {
	fmt.println(add(1, 2))
}
ODINEOF
sp12_build() {
	( cd "$SP12_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP12_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
if sp12_build build main.odin -o prog >/dev/null 2>&1; then
	sed -i 's/return a + b + side(1)/return a + b/' "$SP12_DIR/main.odin"
	if sp12_build build main.odin -o prog >"$TMP/sp12.out" 2>"$TMP/sp12.err"; then
		( cd "$SP12_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP12_CACHE.ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build main.odin -o prog_ref >/dev/null 2>&1 )
		if cmp -s "$SP12_DIR/prog" "$SP12_DIR/prog_ref" &&
		   [[ "$("$SP12_DIR/prog")" == "$("$SP12_DIR/prog_ref")" ]]; then
			echo "ok   incremental_uncalled_proc_not_retained"
			pass=$((pass + 1))
		else
			fail_echo "FAIL incremental_uncalled_proc_not_retained: dead procedure retained in the image" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL incremental_uncalled_proc_not_retained: rebuild failed" >&2
		cat "$TMP/sp12.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_uncalled_proc_not_retained: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A rejected resume must drop its seeded procedure-hash memo: the fallback
# check builds a different program, and a stale hash let the emission replay
# serve the old bytes for a procedure whose checked content had changed (the
# generic's body edit was silently ignored).
SP13_DIR="$TMP/sess_memo_proj"
SP13_CACHE="$TMP/sess_memo_cache"
mkdir -p "$SP13_DIR"
cat > "$SP13_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

gen :: proc(x: $T) -> T {
	return x + 6
}

main :: proc() {
	fmt.println(gen(1.5))
}
ODINEOF
sp13_build() {
	( cd "$SP13_DIR" && timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP13_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" "$@" )
}
if sp13_build build main.odin -o prog >/dev/null 2>&1 &&
   [[ "$("$SP13_DIR/prog")" == "7.5" ]]; then
	# A served main-body edit, so the daemon saves a session holding it.
	sed -i 's/fmt.println(gen(1.5))/fmt.println(gen(1.5))\n\tfmt.println("m")/' "$SP13_DIR/main.odin"
	sp13_ok=1
	if sp13_build build main.odin -o prog >/dev/null 2>&1; then
		sleep 0.5
		sweep_odinc KILL
		# The generic's body edit makes the resume attempt fail (a generic
		# template cannot be re-checked procedure by procedure); the full
		# check after it must not reuse the restored session's hashes.
		sed -i 's/return x + 6/return x + 9/' "$SP13_DIR/main.odin"
		if sp13_build build main.odin -o prog >"$TMP/sp13.out" 2>"$TMP/sp13.err"; then
			if [[ "$("$SP13_DIR/prog")" != $'10.5\nm' ]]; then
				sp13_ok=0
				fail_echo "FAIL incremental_rejected_resume_resets_hash_memo: stale procedure emitted" >&2
				"$SP13_DIR/prog" >&2 || true
			fi
		else
			sp13_ok=0
			fail_echo "FAIL incremental_rejected_resume_resets_hash_memo: rebuild failed" >&2
			cat "$TMP/sp13.err" >&2
		fi
	else
		sp13_ok=0
		fail_echo "FAIL incremental_rejected_resume_resets_hash_memo: daemon edit failed" >&2
	fi
	if [[ $sp13_ok == 1 ]]; then
		echo "ok   incremental_rejected_resume_resets_hash_memo"
		pass=$((pass + 1))
	else
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL incremental_rejected_resume_resets_hash_memo: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A rejected resume must not leak its diagnostics into the fallback check:
# after a daemon restart, a semantic error is reported exactly once (the full
# build's diagnostic), and fixing it builds again.
SP6_DIR="$TMP/sess_diag_proj"
SP6_CACHE="$TMP/sess_diag_cache"
mkdir -p "$SP6_DIR"
cat > "$SP6_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

add :: proc(a, b: int) -> int {
	return a + b
}

main :: proc() {
	fmt.println(add(1, 2))
}
ODINEOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP6_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$SP6_DIR/main.odin" -o "$SP6_DIR/prog" >/dev/null 2>&1; then
	sleep 0.5
	sweep_odinc KILL
	sed -i 's/add(1, 2)/add(1, "x")/' "$SP6_DIR/main.odin"
	sp6_rc=0
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP6_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$SP6_DIR/main.odin" -o "$SP6_DIR/prog" >"$TMP/sp6.out" 2>"$TMP/sp6.err" || sp6_rc=$?
	sp6_count=$(grep -c "argument 2 to 'add' has type string, expected int" "$TMP/sp6.err")
	if [[ $sp6_rc -ne 0 && $sp6_count -eq 1 ]]; then
		sed -i 's/add(1, "x")/add(1, 3)/' "$SP6_DIR/main.odin"
		if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP6_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$SP6_DIR/main.odin" -o "$SP6_DIR/prog" >/dev/null 2>&1 &&
		   [[ "$("$SP6_DIR/prog")" == "4" ]]; then
			echo "ok   session_rejected_resume_single_diagnostic"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_rejected_resume_single_diagnostic: fixed build failed" >&2
			fail=$((fail + 1))
		fi
	elif [[ $sp6_count -ne 1 ]]; then
		fail_echo "FAIL session_rejected_resume_single_diagnostic: error reported $sp6_count times" >&2
		cat "$TMP/sp6.err" >&2
		fail=$((fail + 1))
	else
		fail_echo "FAIL session_rejected_resume_single_diagnostic: erroneous build succeeded" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_rejected_resume_single_diagnostic: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# @(disabled=true) drops a procedure's calls; the flag is checker state the
# session payload must carry across a resume, or a restored build calls what a
# full check drops.
SP8_DIR="$TMP/sess_disabled_proj"
SP8_CACHE="$TMP/sess_disabled_cache"
mkdir -p "$SP8_DIR"
cat > "$SP8_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

@(disabled=true)
dead_call :: proc() {
	fmt.println("never")
}

main :: proc() {
	dead_call()
	fmt.println("hi", 1)
}
ODINEOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP8_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$SP8_DIR/main.odin" -o "$SP8_DIR/prog" >/dev/null 2>&1; then
	sleep 0.5
	sweep_odinc KILL
	sed -i 's/fmt.println("hi", 1)/fmt.println("hi", 2)/' "$SP8_DIR/main.odin"
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP8_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build -show-timings "$SP8_DIR/main.odin" -o "$SP8_DIR/prog" >"$TMP/sp8.out" 2>"$TMP/sp8.err" &&
	   grep -q "timings: session resume" "$TMP/sp8.err" &&
	   ! grep -q "session resume .*(rejected)" "$TMP/sp8.err"; then
		got_out="$("$SP8_DIR/prog")"
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP8_CACHE.ref" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP8_DIR/main.odin" -o "$SP8_DIR/prog_ref" >/dev/null 2>&1
		ref_out="$("$SP8_DIR/prog_ref")"
		if [[ "$got_out" == "hi 2" && "$got_out" == "$ref_out" ]] && cmp -s "$SP8_DIR/prog" "$SP8_DIR/prog_ref"; then
			echo "ok   session_resume_keeps_disabled"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_resume_keeps_disabled: output '$got_out' != clean '$ref_out' or binary differs" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_resume_keeps_disabled: edit did not resume" >&2
		cat "$TMP/sp8.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_resume_keeps_disabled: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A structural edit after a session save cannot resume: the entry's
# declaration skeleton no longer matches. The pre-load gate must retire the
# candidate before loading (so the build prunes instead of paying an
# unpruned check whose session import is then rejected), and the result
# must behave exactly like a clean build of the edited source.
SP2_DIR="$TMP/sess_struct_proj"
SP2_CACHE="$TMP/sess_struct_cache"
mkdir -p "$SP2_DIR"
cat > "$SP2_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

double :: proc(x: int) -> int {
	return x * 2
}

main :: proc() {
	fmt.println(double(20) + 1)
}
ODINEOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP2_CACHE" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP2_DIR/main.odin" -o "$SP2_DIR/prog" >/dev/null 2>&1 &&
   find "$SP2_CACHE/session" -name '*.bin' 2>/dev/null | grep -q .; then
	sed -i 's/double :: proc(x: int)/double :: proc(x, y: int)/; s/return x \* 2/return x * 2 + y/; s/double(20)/double(20, 1)/' "$SP2_DIR/main.odin"
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP2_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_DEBUG_SESSION=1 "$ODIN_BIN" build -show-timings "$SP2_DIR/main.odin" -o "$SP2_DIR/prog" >"$TMP/sp_struct.out" 2>"$TMP/sp_struct.err" &&
	   grep -q "preload fingerprint mismatch" "$TMP/sp_struct.err" &&
	   grep -q "timings: interface load" "$TMP/sp_struct.err" &&
	   ! grep -q "session resume" "$TMP/sp_struct.err"; then
		got_out="$("$SP2_DIR/prog")"
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TMP/sess_struct_ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP2_DIR/main.odin" -o "$SP2_DIR/prog_ref" >/dev/null 2>&1
		ref_out="$("$SP2_DIR/prog_ref")"
		if [[ "$got_out" == "42" && "$got_out" == "$ref_out" ]]; then
			echo "ok   session_structural_edit_prunes"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_structural_edit_prunes: output '$got_out' != clean '$ref_out'" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_structural_edit_prunes: stale entry was not gated before loading" >&2
		cat "$TMP/sp_struct.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_structural_edit_prunes: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# An unchanged type table is not re-exported on save: the previous entry's
# table bytes are verified to reconstruct the current table and written
# verbatim. The entry saved that way must still resume, and every resumed
# binary must match a clean build byte for byte.
TR_DIR="$TMP/sess_table_proj"
TR_CACHE="$TMP/sess_table_cache"
TR_REF="$TMP/sess_table_ref"
mkdir -p "$TR_DIR"
cat > "$TR_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

Node :: struct {
	value: int,
	next:  ^Node,
}

sum :: proc(n: ^Node) -> int {
	if n == nil {
		return 0
	}
	return n.value + sum(n.next)
}

main :: proc() {
	b := Node{value = 3}
	a := Node{value = 2, next = &b}
	fmt.println(sum(&a))
}
ODINEOF
tr_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TR_CACHE" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 ODINC_DEBUG_SESSION=1 "$ODIN_BIN" "$@"
}
tr_ok=0
if tr_build build "$TR_DIR/main.odin" -o "$TR_DIR/prog" >/dev/null 2>"$TMP/tr1.err" &&
   find "$TR_CACHE/session" -name '*.bin' 2>/dev/null | grep -q .; then
	tr_ok=1
	# Two rounds: the first saves with the reused table, the second resumes
	# from that entry.
	for round in 1 2; do
		sed -i "s/a := Node{value = [0-9]*, next = \&b}/a := Node{value = $((round + 4)), next = \&b}/" "$TR_DIR/main.odin"
		if ! tr_build build -show-timings "$TR_DIR/main.odin" -o "$TR_DIR/prog" >"$TMP/tr$round.out" 2>"$TMP/tr$round.err" ||
		   ! grep -q "timings: session resume" "$TMP/tr$round.err" ||
		   grep -q "session resume.*(rejected)" "$TMP/tr$round.err"; then
			tr_ok=0
			break
		fi
		if [[ "$round" == 1 ]] && ! grep -q "session persist save: type table reused" "$TMP/tr1.err"; then
			tr_ok=0
			break
		fi
		# A fresh reference cache per round: a reference build must never
		# resume from the previous round's reference session.
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TR_REF$round" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$TR_DIR/main.odin" -o "$TR_DIR/prog_ref" >/dev/null 2>&1
		if ! cmp -s "$TR_DIR/prog" "$TR_DIR/prog_ref"; then
			tr_ok=0
			break
		fi
	done
fi
if (( tr_ok == 1 )); then
	echo "ok   session_table_reuse_resumes"
	pass=$((pass + 1))
else
	echo "FAIL session_table_reuse_resumes" >&2
	if [[ -f "$TMP/tr1.err" ]]; then cat "$TMP/tr1.err" >&2; fi
	if [[ -f "$TMP/tr2.err" ]]; then cat "$TMP/tr2.err" >&2; fi
	fail=$((fail + 1))
fi
pkill -9 -f "^$ODIN_BIN" 2>/dev/null || true

# A procedure added through the daemon stays un-charted in the session (its
# body is checked, then rolled back so emission stays a pure replay). After the
# daemon dies, editing its body in a fresh process restores the session from
# disk, checks the edited procedure alone and matches a clean build byte for
# byte.
SP4_DIR="$TMP/sess_add_proj"
SP4_CACHE="$TMP/sess_add_cache"
mkdir -p "$SP4_DIR"
cat > "$SP4_DIR/main.odin" <<'ODINEOF'
package main

import "core:fmt"

base :: proc() -> int {
	return 40
}

main :: proc() {
	fmt.println(base() + 2)
}
ODINEOF
if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP4_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build "$SP4_DIR/main.odin" -o "$SP4_DIR/prog" >/dev/null 2>&1; then
	# Add a dead helper through the daemon, let the post-reply save finish,
	# then stop the daemon so the next build must resume from disk.
	sed -i 's/^base :: proc/helper :: proc(x: int) -> int {\n\treturn x * 3\n}\n\nbase :: proc/' "$SP4_DIR/main.odin"
	if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP4_CACHE" ODINC_CACHE=all,-build_iface "$ODIN_BIN" build -show-timings "$SP4_DIR/main.odin" -o "$SP4_DIR/prog" >"$TMP/sp_add0.out" 2>"$TMP/sp_add0.err" &&
	   grep -q "timings:   incremental" "$TMP/sp_add0.err" &&
	   ! grep -q "timings: sema" "$TMP/sp_add0.err"; then
		sleep 0.5
		sweep_odinc KILL
		sed -i 's/return x \* 3/return x * 4/' "$SP4_DIR/main.odin"
		if timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP4_CACHE" ODINC_NO_INCREMENTAL=1 ODINC_CACHE=all,-build_iface ODINC_DEBUG_SESSION=1 "$ODIN_BIN" build -show-timings "$SP4_DIR/main.odin" -o "$SP4_DIR/prog" >"$TMP/sp_add1.out" 2>"$TMP/sp_add1.err" &&
		   grep -q "timings: session resume" "$TMP/sp_add1.err" &&
		   ! grep -q "session resume .*(rejected)" "$TMP/sp_add1.err" &&
		   ! grep -q "timings: sema" "$TMP/sp_add1.err"; then
			got_out="$("$SP4_DIR/prog")"
			timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$TMP/sess_add_ref" ODINC_NO_INCREMENTAL=1 "$ODIN_BIN" build "$SP4_DIR/main.odin" -o "$SP4_DIR/prog_ref" >/dev/null 2>&1
			ref_out="$("$SP4_DIR/prog_ref")"
			if [[ "$got_out" == "42" && "$got_out" == "$ref_out" ]] && cmp -s "$SP4_DIR/prog" "$SP4_DIR/prog_ref"; then
				echo "ok   session_added_proc_edit_resumes"
				pass=$((pass + 1))
			else
				fail_echo "FAIL session_added_proc_edit_resumes: binary or output differs ('$got_out' vs '$ref_out')" >&2
				fail=$((fail + 1))
			fi
		else
			fail_echo "FAIL session_added_proc_edit_resumes: edit did not resume" >&2
			cat "$TMP/sp_add1.err" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_added_proc_edit_resumes: add was not served" >&2
		cat "$TMP/sp_add0.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_added_proc_edit_resumes: seed build failed" >&2
	fail=$((fail + 1))
fi
sweep_odinc KILL

# A body edit in an imported dependency resumes the saved session: the entry's
# per-file declaration identity is unchanged, only the edited procedure is
# re-checked from the new text, and the build matches a full one byte for byte.
# A declaration edit of the same file must reject the entry instead.
SP3_DIR="$TMP/sess_dep_proj"
SP3_CACHE="$TMP/sess_dep_cache"
mkdir -p "$SP3_DIR/dep"
cat > "$SP3_DIR/dep/dep.odin" <<'ODINEOF'
package dep

value :: proc() -> int {
	return 7
}
ODINEOF
cat > "$SP3_DIR/main.odin" <<'ODINEOF'
package main

import "dep"

main :: proc() -> int {
	return dep.value() + 1
}
ODINEOF
sp3_build() {
	timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=0 ODINC_CACHE_DIR="$SP3_CACHE" ODINC_CACHE=all,-build_iface ODINC_NO_INCREMENTAL=1 ODINC_DEBUG_SESSION=1 "$ODIN_BIN" "$@"
}
if sp3_build build "$SP3_DIR/main.odin" -o "$SP3_DIR/prog" >"$TMP/sp3a.out" 2>"$TMP/sp3a.err" &&
   sp_run_exit "$SP3_DIR/prog" 8 &&
   find "$SP3_CACHE/session" -name '*.bin' 2>/dev/null | grep -q .; then
	sed -i 's/return 7/return 8/' "$SP3_DIR/dep/dep.odin"
	if sp3_build build -show-timings "$SP3_DIR/main.odin" -o "$SP3_DIR/prog" >"$TMP/sp3b.out" 2>"$TMP/sp3b.err" &&
	   sp_run_exit "$SP3_DIR/prog" 9 &&
	   grep -q "records match true" "$TMP/sp3b.err" &&
	   grep -q "body-edited file" "$TMP/sp3b.err" &&
	   grep -q "timings: session resume" "$TMP/sp3b.err" &&
	   ! grep -q "session resume.*(rejected)" "$TMP/sp3b.err" &&
	   ! grep -q "timings: sema" "$TMP/sp3b.err"; then
		timeout "$E2E_CMD_TIMEOUT" env ODINC_NO_CACHE=1 "$ODIN_BIN" build "$SP3_DIR/main.odin" -o "$SP3_DIR/prog_ref" >/dev/null 2>&1
		if cmp -s "$SP3_DIR/prog" "$SP3_DIR/prog_ref"; then
			echo "ok   session_dependency_body_edit_resumes"
			pass=$((pass + 1))
		else
			fail_echo "FAIL session_dependency_body_edit_resumes: binary differs from full build" >&2
			fail=$((fail + 1))
		fi
	else
		fail_echo "FAIL session_dependency_body_edit_resumes: dependency body edit did not resume" >&2
		cat "$TMP/sp3b.err" >&2
		fail=$((fail + 1))
	fi
	# Re-seed (the body-edit resume did not save an entry), then change a
	# declaration: the entry must be rejected and the build must still
	# produce the right program.
	sp3_build build "$SP3_DIR/main.odin" -o "$SP3_DIR/prog" >/dev/null 2>&1
	sed -i 's/value :: proc() -> int {/value :: proc(x: int) -> int {/; s/return 8/return x/' "$SP3_DIR/dep/dep.odin"
	sed -i 's/dep.value()/dep.value(9)/' "$SP3_DIR/main.odin"
	if sp3_build build -show-timings "$SP3_DIR/main.odin" -o "$SP3_DIR/prog" >"$TMP/sp3c.out" 2>"$TMP/sp3c.err" &&
	   sp_run_exit "$SP3_DIR/prog" 10 &&
	   grep -q "timings: sema" "$TMP/sp3c.err"; then
		echo "ok   session_dependency_declaration_edit_falls_back"
		pass=$((pass + 1))
	else
		fail_echo "FAIL session_dependency_declaration_edit_falls_back" >&2
		cat "$TMP/sp3c.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL session_dependency_body_edit_resumes: seed build failed" >&2
	cat "$TMP/sp3a.err" >&2
	fail=$((fail + 1))
fi

# Parser robustness: constructs an older frontend used to reject or crash
# on (see docs/parser_corpus_robustness.md). Each case must compile and run.
build_and_run range_two_vars 93 'package main
main :: proc() -> int {
	sum := 0
	for v, i in 2..<5 {
		sum += v * 10 + i
	}
	return sum
}'

build_and_run bitset_array_backing 5 'package main
E :: enum { A, B, C }
Set :: bit_set[E; [4]u64]
main :: proc() -> int {
	s: Set
	s += {.A, .C}
	return (int(.A in s) << 2) | (int(.B in s) << 1) | int(.C in s)
}'

build_and_run compound_literal_after_call 1 'package main
Foo :: struct($n: int) { number: int }
main :: proc() -> int {
	f := Foo(4){number = 1}
	return f.number
}'

build_and_run mixed_struct_literal 3 'package main
Inner :: struct { a, b: int }
Pair :: struct { x: int, using inner: Inner }
main :: proc() -> int {
	p := Pair{1, b = 2}
	return p.x + p.b
}'

build_and_run using_declaration 7 'package main
#+feature using-stmt
Foo :: struct { a: int }
main :: proc() -> int {
	using g := Foo{a = 7}
	return a
}'

build_and_run defer_proc_literal 7 'package main
main :: proc() -> int {
	total := 0
	{
		defer proc(n: ^int) {
			n^ += 6
		}(&total)
		total += 1
	}
	return total
}'

build_and_run else_when 1 'package main
COND :: true
main :: proc() -> int {
	if COND {
		return 1
	} else when !COND {
		return 2
	}
	return 3
}'

build_and_run struct_poly_no_dollar 3 'package main
Wrapper :: struct(T: typeid) { value: T }
main :: proc() -> int {
	w := Wrapper(int){value = 3}
	return w.value
}'

# `**` is expand_values, not a double dereference: the reference compiler
# rejects it on a pointer operand ("Expected a struct or array type to
# 'expand_values'").
expect_reject prefix_star_deref "expand_values" 'package main
main :: proc() -> int {
	inner := 5
	p := &inner
	q := &p
	return **q
}'

build_and_run directory_const 1 'package main
DIR :: #directory
A :: "a" + "b"
B :: "c" + "d"
main :: proc() -> int {
	if DIR == "" || A == "" || B == "" {
		return 0
	}
	return 1
}'

build_and_run foreign_import_no_alias 0 'package main
foreign import "system:m"
main :: proc() -> int { return 0 }'

# `#by_ptr` parameters pass a pointer over the ABI but accept the value too
# (the compiler takes its address). Used by vendor:cgltf/glfw bindings.
build_and_run by_ptr_param_accepts_value_and_pointer 42 'package main
foreign import libc "system:c"
foreign libc {
	time :: proc(#by_ptr t: i64) -> i64 ---
}
main :: proc() -> int {
	x: i64
	r := time(&x)
	if r <= 0 { return 1 }
	if x != r { return 2 }
	y := i64(0)
	r2 := time(y)
	if r2 <= 0 { return 3 }
	return 42
}'

build_and_run asm_local_proc 42 'package main
main :: proc() -> int {
	big :: asm() -> (r: u64) { mov r, 42; }
	return int(big())
}'

build_and_run simd_dynamic_len 1 'package main
main :: proc() -> int {
	a := #simd[?]i32{1, 2, 3, 4}
	return int(simd_extract(a, 0))
}'

# Bit set ordering compares by subset/superset, not by the backing bits.
build_and_run bitset_subset_compare 0 'package main

import "core:os"

F :: enum u64 { a, b, c, d }
S :: distinct bit_set[F; u64]

main :: proc() {
	x := S{.c}
	y := S{.a, .b}
	z := S{.a, .b, .c}
	empty := S{}
	// Subset/superset, not numeric comparison of the backing bits.
	if x >= y { os.exit(1) }
	if y >= x { os.exit(2) }
	if x <= y { os.exit(3) }
	if !(z >= x) { os.exit(4) }
	if !(x <= z) { os.exit(5) }
	if x > z { os.exit(6) }
	if !(z > x) { os.exit(7) }
	if x < y { os.exit(8) }
	if !(empty <= x) { os.exit(9) }
	if !(x >= empty) { os.exit(10) }
	if !(empty < x) { os.exit(11) }
	if !(x > empty) { os.exit(12) }
	if empty < empty { os.exit(13) }
	if !(empty <= empty) { os.exit(14) }
	if x > x { os.exit(15) }
	if !(x >= x) { os.exit(16) }
	if !(x <= x) { os.exit(17) }
	CONST_CHECK()
}

// Constant-folded comparisons must use the same subset/superset rules.
CONST_CHECK :: proc() {
	if (S{.c}) >= (S{.a, .b}) { os.exit(20) }
	if !((S{.a, .b, .c}) >= (S{.c})) { os.exit(21) }
	if (S{.c}) <= (S{.a, .b}) { os.exit(22) }
	if !((S{.c}) <= (S{.a, .b, .c})) { os.exit(23) }
	if (S{}) < (S{}) { os.exit(24) }
	if !((S{}) < (S{.a})) { os.exit(25) }
}'

# A 128-bit bit set is a 2-word value: ordering must still be subset/superset
# over the whole value, not a numeric compare of the limbs (or of the low word
# only, which made {64} < {63} true because both low words are empty).
build_and_run bitset128_subset_compare 0 'package main

import "core:os"

BS :: bit_set[0..<128]
BA :: bit_set[0..<128; [2]u64]
BD :: distinct bit_set[0..<128]

packed :: proc(a, b: BS) -> int {
	r := 0
	if a < b  { r |= 1 }
	if a <= b { r |= 2 }
	if a > b  { r |= 4 }
	if a >= b { r |= 8 }
	if a == b { r |= 16 }
	return r
}

main :: proc() {
	if packed(BS{64}, BS{63}) != 0 { os.exit(1) }
	if packed(BS{63}, BS{64}) != 0 { os.exit(2) }
	if packed(BS{64}, BS{}) != (4|8) { os.exit(3) }
	if packed(BS{}, BS{64}) != (1|2) { os.exit(4) }
	if packed(BS{64, 65}, BS{64, 66}) != 0 { os.exit(5) }
	if packed(BS{64, 65}, BS{64}) != (4|8) { os.exit(6) }
	if packed(BS{64}, BS{64}) != (2|8|16) { os.exit(7) }
	if packed(BS{}, BS{}) != (2|8|16) { os.exit(8) }
	if packed(BS{0, 64, 127}, BS{0, 64}) != (4|8) { os.exit(9) }
	if packed(BS{0, 64}, BS{0, 64, 127}) != (1|2) { os.exit(10) }
	if packed(BS{0}, BS{64}) != 0 { os.exit(11) }
	if packed(BS{64}, BS{0}) != 0 { os.exit(12) }
	if packed(BS{0, 63}, BS{64}) != 0 { os.exit(13) }
	// The same rules for an explicit array backing.
	if (BA{64}) < (BA{63}) { os.exit(14) }
	if (BA{64}) >= (BA{0}) { os.exit(15) }
	if !((BA{0, 64}) >= (BA{64})) { os.exit(16) }
	// Runtime values through the 16-byte parameter ABI.
	x := BS{64}
	y := BS{63}
	if x < y { os.exit(17) }
	if x >= y { os.exit(18) }
	if !(x > BS{}) { os.exit(19) }
	if !(BS{} < x) { os.exit(20) }
	// Distinct bit sets take the same path.
	da := BD{64}
	if da < (BD{63}) { os.exit(21) }
	if !(BD{0, 64} >= da) { os.exit(22) }
}'

# Constant bit_set expressions: comparisons use subset/superset semantics,
# | & ^ + - and `in` cover both words of a 128-bit set (widths 8/64/128,
# enum-backed and integer-backed), matching the oracle.
build_and_run_output bitset_const_exprs 0 $'true true true true true false\ntrue true true true true true false\n131 128 0 130 129 5 253\n9223372036854775811 9223372036854775808\n170141183460469231750134047789593657345 170141183460469231731687303715884105728 0 18446744073709551617 18446744073709551616 18446744073709551616\ntrue true false true false true true true true\n170141183460469231750134047789593657344 true true false' 'package main

import "core:fmt"

S :: enum {a, b, c}
SS :: bit_set[S]
B8 :: bit_set[0..<8]
B64 :: bit_set[0..<64]
BS :: bit_set[0..<128]
RANGE :: bit_set[5..=9]

// Constant bit_set comparisons fold with subset/superset semantics, exactly
// like the runtime path.
C_EQ :: SS{.a, .b} == SS{.b, .a}
C_NE :: SS{.a} != SS{.b}
C_LT :: SS{.a} < SS{.a, .b}
C_LE :: SS{.a, .b} <= SS{.a, .b}
C_GT :: SS{.a, .b} > SS{.a}
C_GE :: SS{.c} >= SS{.a, .b}
W_EQ :: BS{0, 64} == BS{64, 0}
W_NE :: BS{64} != BS{0, 64}
W_LT :: BS{64} < BS{0, 64}
W_GT :: BS{64, 0} > BS{64}
W_LE :: BS{127} <= BS{0, 127}
W_GE :: BS{0, 127} >= BS{127}
W_ZERO :: BS{64} == {}

// Constant | & ^ + - keep both words of a 128-bit bit_set.
O8 :: B8{1, 7} | B8{0}
A8 :: (B8{1, 7} | B8{0}) & B8{7}
X8 :: B8{1} ~ B8{1}
P8 :: B8{1} + B8{7}
M8 :: (B8{1, 7} | B8{0}) - B8{1}
O64 :: B64{0, 63} | B64{1}
A64 :: (B64{0, 63} | B64{1}) & B64{63}
O128 :: BS{64, 127} | BS{0}
A128 :: (BS{64, 127} | BS{0}) & BS{127}
X128 :: BS{64} ~ BS{64}
P128 :: BS{64} + BS{0}
M128 :: (BS{64} | BS{0}) - BS{0}
REUSE :: O128 & BS{64}
EOR :: SS{.c} | SS{.a}
ENOT :: ~B8{1}

// Constant in/not_in looks at bit indexes >= 64.
IN1 :: 64 in BS{64}
IN2 :: 127 in BS{127}
IN3 :: 63 in BS{64}
IN4 :: 7 in B8{7}
IN5 :: 0 in B8{7}
IN6 :: 9 in RANGE{9}
IN7 :: 5 in RANGE{5}
IN8 :: S.c in SS{.c}
IN9 :: 63 not_in BS{64}

main :: proc() {
	fmt.println(C_EQ, C_NE, C_LT, C_LE, C_GT, C_GE)
	fmt.println(W_EQ, W_NE, W_LT, W_GT, W_LE, W_GE, W_ZERO)
	fmt.println(transmute(u8)O8, transmute(u8)A8, transmute(u8)X8, transmute(u8)P8, transmute(u8)M8, transmute(u8)EOR, transmute(u8)ENOT)
	fmt.println(transmute(u64)O64, transmute(u64)A64)
	fmt.println(transmute(u128)O128, transmute(u128)A128, transmute(u128)X128, transmute(u128)P128, transmute(u128)M128, transmute(u128)REUSE)
	fmt.println(IN1, IN2, IN3, IN4, IN5, IN6, IN7, IN8, IN9)
	// The same 128-bit literal built at run time.
	rt := BS{64, 127}
	fmt.println(transmute(u128)rt, 64 in rt, 127 in rt, 63 in rt)
}'

# Runtime bit_set `in` at non-power-of-two widths: loading the set masks it
# with a register scratch, which must not clobber the bit index kept in RCX
# (the mask no longer fits an imm32 when the width exceeds 32 bits in a word).
# 121 members mirror parser2's Token_Kind / SEMICOLON_AFTER (121-bit set).
build_and_run_output bitset_in_wide_masks 0 $'true true true true true true false\ntrue true false\ntrue true false\ntrue true false' 'package main

import "core:fmt"

K :: enum u8 {
	K0, K1, K2, K3, K4, K5, K6, K7, K8, K9, K10, K11, K12, K13, K14, K15,
	K16, K17, K18, K19, K20, K21, K22, K23, K24, K25, K26, K27, K28, K29, K30, K31,
	K32, K33, K34, K35, K36, K37, K38, K39, K40, K41, K42, K43, K44, K45, K46, K47,
	K48, K49, K50, K51, K52, K53, K54, K55, K56, K57, K58, K59, K60, K61, K62, K63,
	K64, K65, K66, K67, K68, K69, K70, K71, K72, K73, K74, K75, K76, K77, K78, K79,
	K80, K81, K82, K83, K84, K85, K86, K87, K88, K89, K90, K91, K92, K93, K94, K95,
	K96, K97, K98, K99, K100, K101, K102, K103, K104, K105, K106, K107, K108, K109, K110, K111,
	K112, K113, K114, K115, K116, K117, K118, K119, K120,
}
KS :: bit_set[K]
SEMI :: KS{.K0, .K63, .K64, .K96, .K97, .K120}

B40 :: bit_set[0..<40]
B97 :: bit_set[0..<97]

contains :: proc(k: K, s: KS) -> bool {
	return k in s
}

main :: proc() {
	fmt.println(contains(.K0, SEMI), contains(.K63, SEMI), contains(.K64, SEMI), contains(.K96, SEMI), contains(.K97, SEMI), contains(.K120, SEMI), contains(.K65, SEMI))
	n := KS{.K70, .K120}
	fmt.println(contains(.K70, n), contains(.K120, n), contains(.K64, n))
	b40 := B40{0, 39}
	fmt.println(0 in b40, 39 in b40, 1 in b40)
	b97 := B97{0, 96}
	fmt.println(0 in b97, 96 in b97, 1 in b97)
}'

# CPU feature detection: cpuid/xgetbv lower to real instructions, and
# feature bits whose hardware path would execute a stubbed llvm.x86
# intrinsic are masked off so the fallback paths stay selected.
build_and_run_output cpuid_xgetbv 0 "cpuid_ok" 'package main

import "base:intrinsics"
import "core:fmt"
import "core:os"

main :: proc() {
	max_leaf, _, _, _ := intrinsics.x86_cpuid(0, 0)
	if max_leaf < 1 {
		fmt.println("cpuid leaf 0 max < 1")
		os.exit(1)
	}
	_, _, ecx1, _ := intrinsics.x86_cpuid(1, 0)
	// AVX/AVX2 hardware paths in core call llvm.x86 intrinsics that odinc does
	// not lower yet; their feature bits are masked off so the fallback paths
	// stay selected. Update this when they are implemented.
	if ecx1 & (1 << 28) != 0 {
		fmt.println("avx reported without a lowered intrinsic")
		os.exit(3)
	}
	_, ebx7, _, _ := intrinsics.x86_cpuid(7, 0)
	if ebx7 & (1 << 5) != 0 {
		fmt.println("avx2 reported without a lowered intrinsic")
		os.exit(4)
	}
	xcr0, _ := intrinsics.x86_xgetbv(0)
	if xcr0 & 1 == 0 {
		fmt.println("xgetbv(0) lost the x87 state bit")
		os.exit(5)
	}
	fmt.println("cpuid_ok")
}'

# AES-NI / GHASH hardware path (falls back to the portable implementation
# on CPUs without it); the known-answer vectors must hold either way.
build_and_run aes_hw_vectors 0 'package main

import "core:crypto/aes"
import "core:os"

main :: proc() {
	// FIPS-197 AES-128 and AES-256 ECB vectors.
	{
		key := [16]byte{0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f}
		plain := [16]byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
		want := [16]byte{0x69, 0xc4, 0xe0, 0xd8, 0x6a, 0x7b, 0x04, 0x30, 0xd8, 0xcd, 0xb7, 0x80, 0x70, 0xb4, 0xc5, 0x5a}
		ctx: aes.Context_ECB
		aes.init_ecb(&ctx, key[:])
		got: [16]byte
		aes.encrypt_ecb(&ctx, got[:], plain[:])
		if got != want { os.exit(1) }
		back: [16]byte
		aes.decrypt_ecb(&ctx, back[:], got[:])
		if back != plain { os.exit(2) }
	}
	{
		key: [32]byte
		for i in 0 ..< 32 { key[i] = byte(i) }
		plain := [16]byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff}
		want := [16]byte{0x8e, 0xa2, 0xb7, 0xca, 0x51, 0x67, 0x45, 0xbf, 0xea, 0xfc, 0x49, 0x90, 0x4b, 0x49, 0x60, 0x89}
		ctx: aes.Context_ECB
		aes.init_ecb(&ctx, key[:])
		got: [16]byte
		aes.encrypt_ecb(&ctx, got[:], plain[:])
		if got != want { os.exit(3) }
	}
	// AES-GCM (also exercises the GHASH path): NIST GCM test case 2, then a
	// seal/open round trip.
	{
		key := [16]byte{}
		iv := [12]byte{}
		plain := [16]byte{}
		want_ct := [16]byte{0x03, 0x88, 0xda, 0xce, 0x60, 0xb6, 0xa3, 0x92, 0xf3, 0x28, 0xc2, 0xb9, 0x71, 0xb2, 0xfe, 0x78}
		want_tag := [16]byte{0xab, 0x6e, 0x47, 0xd4, 0x2c, 0xec, 0x13, 0xbd, 0xf5, 0x3a, 0x67, 0xb2, 0x12, 0x57, 0xbd, 0xdf}
		ctx: aes.Context_GCM
		aes.init_gcm(&ctx, key[:])
		ct: [16]byte
		tag: [16]byte
		aes.seal_gcm(&ctx, ct[:], tag[:], iv[:], nil, plain[:])
		if ct != want_ct || tag != want_tag { os.exit(4) }
		back: [16]byte
		if !aes.open_gcm(&ctx, back[:], iv[:], nil, ct[:], tag[:]) { os.exit(5) }
		if back != plain { os.exit(6) }
	}
}'

build_and_run crc32_hw_matches_bitwise 0 'package main

import "core:hash"
import "core:os"

crc32_bitwise :: proc(data: []byte) -> u32 {
	crc := u32(0xFFFFFFFF)
	for b in data {
		crc ~= u32(b)
		for _ in 0 ..< 8 {
			crc = (crc >> 1) ~ (0xEDB88320 if crc & 1 != 0 else 0)
		}
	}
	return ~crc
}

main :: proc() {
	data: [520]byte
	for i in 0 ..< len(data) {
		data[i] = byte(i * 37 + 11)
	}
	for n in 0 ..= len(data) {
		want := crc32_bitwise(data[:n])
		got := hash.crc32(data[:n])
		if got != want {
			os.exit(1)
		}
	}
	// Seeded and split runs.
	whole := hash.crc32(data[:])
	if hash.crc32(data[123:], hash.crc32(data[:123])) != whole {
		os.exit(2)
	}
}'

build_and_run crc32c_instruction 0 'package main

import "core:os"
import "core:simd/x86"

crc32c_bitwise :: proc(crc: u32, data: []byte) -> u32 {
	c := crc
	for b in data {
		c ~= u32(b)
		for _ in 0 ..< 8 {
			c = (c >> 1) ~ (0x82F63B78 if c & 1 != 0 else 0)
		}
	}
	return c
}

@(enable_target_feature="sse4.2")
main :: proc() {
	data: [64]byte
	for i in 0 ..< len(data) {
		data[i] = byte(i * 7 + 3)
	}
	crc := u32(0xFFFFFFFF)
	for b in data[:16] {
		crc = x86._mm_crc32_u8(crc, b)
	}
	crc = x86._mm_crc32_u16(crc, u16(data[16]) | u16(data[17]) << 8)
	crc = x86._mm_crc32_u32(crc, u32(data[18]) | u32(data[19]) << 8 | u32(data[20]) << 16 | u32(data[21]) << 24)
	raw: [8]byte
	copy(raw[:], data[22:30])
	w := x86._mm_crc32_u64(u64(crc), transmute(u64)raw)
	crc = u32(w)
	if crc != crc32c_bitwise(0xFFFFFFFF, data[:30]) {
		os.exit(1)
	}
	// The well-known CRC32C check value of "123456789".
	c := u32(0xFFFFFFFF)
	for b in transmute([]byte)string("123456789") {
		c = x86._mm_crc32_u8(c, b)
	}
	if ~c != 0xE3069283 {
		os.exit(2)
	}
}'

# pclmulqdq with a non-constant immediate (odinc dispatches at runtime; the
# official compiler rejects it because the LLVM intrinsic marks it immarg).
build_and_run pclmul_runtime_immediate 0 'package main

import "core:os"
import "core:simd"

V :: #simd[2]u64

foreign {
	@(link_name="llvm.x86.pclmulqdq") pclmul :: proc(a, b: V, imm8: u8) -> V ---
}

// Carry-less multiply of 64-bit halves, selected by imm bit 0 (a) and bit 4 (b).
clmul :: proc(a, b: u64) -> u128 {
	p := u128(0)
	for i in 0 ..< 64 {
		if (a >> u64(i)) & 1 != 0 {
			p ~= u128(b) << u64(i)
		}
	}
	return p
}

main :: proc() {
	a := V{0x1111_2222_3333_4444, 0x5555_6666_7777_8888}
	b := V{0x9999_aaaa_bbbb_cccc, 0xdddd_eeee_ffff_0001}
	for imm in ([]u8{0x00, 0x01, 0x10, 0x11, 0xff}) {
		got := pclmul(a, b, imm)
		lo := clmul(simd.extract(a, 0) if imm & 1 == 0 else simd.extract(a, 1), simd.extract(b, 0) if imm & 0x10 == 0 else simd.extract(b, 1))
		if simd.extract(got, 0) != u64(lo) || simd.extract(got, 1) != u64(lo >> 64) {
			os.exit(int(imm) + 1)
		}
	}
}'

# Unused declarations in block bodies: the reference compiler always rejects a
# block body (if/else/for/range) whose only statement is a value declaration,
# one error per declared name. It is NOT a general unused-variable check: plain
# blocks, switch cases, when/defer bodies and the procedure body itself are
# exempt (the full check only exists behind the opt-in -vet flags, which odinc
# does not implement). Names exactly "_" are exempt; "_x" is not.
build_and_run unused_top_level_local_ok 0 'package main
main :: proc() {
	x := 4
	x = 5
}'

build_and_run unused_if_second_stmt_ok 0 'package main
main :: proc() {
	if true {
		x := 4
		y := 5
		_ = y
	}
}'

build_and_run unused_range_var_ok 0 'package main
main :: proc() {
	arr := [2]int{1, 2}
	for v in arr {
	}
}'

build_and_run unused_for_var_ok 0 'package main
main :: proc() {
	for i := 0; i < 3; i += 1 {
	}
}'

build_and_run unused_switch_case_decl_ok 0 'package main
main :: proc() {
	x := 1
	switch x {
	case 1:
		y := 4
	case:
	}
}'

build_and_run unused_when_decl_ok 0 'package main
main :: proc() {
	when true {
		x := 4
	}
}'

build_and_run unused_defer_decl_ok 0 'package main
main :: proc() {
	defer {
		x := 4
	}
}'

build_and_run unused_underscore_assign_ok 0 'package main
main :: proc() {
	if true {
		_ = 4
	}
}'

build_and_run unused_param_ok 0 'package main
f :: proc(a: int) {}
main :: proc() {
	f(1)
}'

build_and_run unused_nested_block_ok 0 'package main
main :: proc() {
	if true {
		{
			x := 4
		}
	}
}'

build_and_run unused_named_return_ok 0 'package main
f :: proc() -> (r: int) {
	return
}
main :: proc() {
	_ = f()
}'

expect_reject unused_if_decl "declared but not used" 'package main
main :: proc() {
	if true {
		x := 4
	}
}'

expect_reject unused_else_decl "declared but not used" 'package main
main :: proc() {
	if false {
	} else {
		x := 4
	}
}'

expect_reject unused_for_body_decl "declared but not used" 'package main
main :: proc() {
	for {
		x := 4
	}
}'

expect_reject unused_range_body_decl "declared but not used" 'package main
main :: proc() {
	arr := [2]int{1, 2}
	for v in arr {
		x := 4
	}
}'

expect_reject unused_multi_decl "declared but not used" 'package main
main :: proc() {
	if true {
		x, y := 1, 2
	}
}'

expect_reject unused_decl_no_value "declared but not used" 'package main
main :: proc() {
	if true {
		x: int
	}
}'

expect_reject unused_underscore_prefix "declared but not used" 'package main
main :: proc() {
	if true {
		_x := 4
	}
}'

expect_reject unused_multi_decl_discard "declared but not used" 'package main
main :: proc() {
	if true {
		x, _ := 1, 2
	}
}'

expect_reject unused_const_decl "declared but not used" 'package main
main :: proc() {
	if true {
		x :: 4
	}
}'

expect_reject unused_typed_init "declared but not used" 'package main
main :: proc() {
	if true {
		x: int = 4
	}
}'
# #run: compile-time procedure execution. The official compiler has no #run,
# so these values are cross-checked by computing the same calls at run time
# (main returns the difference) where possible.
build_and_run run_basic 55 'package main
fib :: proc(n: int) -> int {
	a, b := 0, 1
	for _ in 0..<n { a, b = b, a+b }
	return a
}
X :: #run fib(10)
main :: proc() -> int { return X }'

build_and_run run_matches_runtime 0 'package main
fib :: proc(n: int) -> int {
	a, b := 0, 1
	for _ in 0..<n { a, b = b, a+b }
	return a
}
X :: #run fib(12)
main :: proc() -> int { return fib(12) - X }'

build_and_run run_recursion_and_float 124 'package main
fact :: proc(n: int) -> int {
	if n <= 1 { return 1 }
	return n * fact(n - 1)
}
half :: proc(x: f64) -> f64 { return x / 2 }
A :: #run fact(5)
B :: #run half(9)
main :: proc() -> int { return A + int(B) }'

build_and_run run_bool_when 42 'package main
flag :: proc() -> bool { return true }
when #run flag() {
	X :: 42
} else {
	X :: 0
}
main :: proc() -> int { return X }'

build_and_run run_array_len 30 'package main
fact :: proc(n: int) -> int {
	if n <= 1 { return 1 }
	return n * fact(n - 1)
}
N :: #run fact(4)
Arr :: [N]int
g: int = #run fact(3)
main :: proc() -> int {
	a: Arr
	return len(a) + g
}'

build_and_run run_enum_switch 23 'package main
val :: proc() -> int { return 7 }
E :: enum { A = #run val(), B }
sw :: proc(n: int) -> int {
	r := 0
	switch n {
	case 0:
		r = 1
		fallthrough
	case 1:
		r += 10
	case:
		r += 100
	}
	return r
}
X :: #run sw(0)
main :: proc() -> int {
	if E.A != 7 { return 1 }
	return X + 12
}'

build_and_run run_nested_calls 42 'package main
inner :: proc(x: int) -> int { return x + 1 }
outer :: proc(x: int) -> int { return inner(x) * 2 }
X :: #run outer(20)
main :: proc() -> int { return X }'

# A polymorphic type parameter is a value in expressions (its typeid).
build_and_run poly_param_as_value 42 'package main
g :: proc($E: typeid) -> int {
	ti := type_info_of(E)
	return 2 if ti != nil else 0
}
main :: proc() -> int {
	return g(int) + 40
}'

build_and_run run_type_contexts 42 'package main
val :: proc() -> int { return 4 }
q :: proc(x: int) -> int { return x * 2 }
N :: #run val()
S :: struct {
	a: [N]int,
	b: [#run q(N)]u8,
}
G: [N]int
BS :: bit_set[0..<#run q(4)]
M :: matrix[#run q(1), 2]f32
E :: enum { A = #run val(), B }
P :: proc(x: [#run q(2)]int) -> int { return len(x) }
when #run val() == 4 {
	W :: 1
}
main :: proc() -> int {
	s: S
	g := G
	m: M
	p := P
	if W != 1 { return 1 }
	if E.A != 4 { return 2 }
	return len(s.a) + len(s.b) + len(g) + size_of(m) + p([4]int{}) + size_of(BS) + int(E.B)
}'

build_and_run run_anon_len_const 6 'package main
q :: proc(x: int) -> int { return x * 2 }
N :: 3
S :: struct { b: [#run q(N)]u8 }
main :: proc() -> int {
	s: S
	return len(s.b)
}'

build_and_run run_in_proc_body 42 'package main
fact :: proc(n: int) -> int {
	if n <= 1 { return 1 }
	return n * fact(n - 1)
}
main :: proc() -> int {
	x := #run fact(3)
	return x * 7
}'

build_and_run run_narrow_types 42 'package main
wraps :: proc() -> bool {
	x: u8 = 250
	x += 10
	return x == 4
}
B :: #run wraps()
main :: proc() -> int { return B ? 42 : 1 }'

build_and_run run_named_result 47 'package main
f :: proc() -> (r: int) {
	r = 5
	return
}
g :: proc(n: int) -> (out: int) {
	out = n * 2
	return
}
A :: #run f()
B :: #run g(21)
main :: proc() -> int { return A + B }'

build_and_run run_builtin_operand 9 'package main
A :: #run len([3]int{})
B :: #run int(3.9)
C :: #run min(3, 7)
main :: proc() -> int { return A + B + C }'

build_and_run run_group_overload 9 'package main
half_i :: proc(x: int) -> int { return x / 2 }
half_f :: proc(x: f64) -> f64 { return x / 2 }
half :: proc{ half_i, half_f }
X :: #run half(10)
Y :: #run half(9.0)
main :: proc() -> int { return X + int(Y) }'

expect_reject run_reject_group "'#run' cannot execute procedure group 'amb' (no unique matching overload)" 'package main
amb_a :: proc(x: int) -> int { return x + 1 }
amb_b :: proc(x: int) -> int { return x + 2 }
amb :: proc{ amb_a, amb_b }
X :: #run amb(1)
main :: proc() -> int { return X }'

# The frontend follows the official parser, which only accepts the
# parenthesized form of a directive operand.
build_and_run run_directive 55 'package main
fib :: proc(n: int) -> int {
	a, b := 0, 1
	for _ in 0..<n { a, b = b, a+b }
	return a
}
X :: #run(fib(10))
main :: proc() -> int { return X }'

expect_reject run_reject_foreign "'#run' cannot execute foreign" 'package main
foreign import libc "system:c"
foreign libc { strlen :: proc(s: cstring) -> u64 --- }
X :: #run strlen("hi")
main :: proc() -> int { return int(X) }'

expect_reject run_reject_context "'#run' procedure 'use_ctx' uses the runtime context" 'package main
use_ctx :: proc() -> int {
	context = context
	return 1
}
X :: #run use_ctx()
main :: proc() -> int { return X }'

expect_reject run_reject_struct_result "'#run' result type P is not supported" 'package main
P :: struct { x, y: int }
make_p :: proc() -> P { return P{1, 2} }
X :: #run make_p()
main :: proc() -> int { return X.x }'

build_and_run run_generic 42 'package main
id :: proc($T: typeid, x: T) -> T { return x }
sq :: proc($N: int) -> int { return N * N }
add :: proc($T: typeid, a, b: T) -> T { return a + b }
X :: #run id(int, 3)
Y :: #run sq(5)
Z :: #run add(u8, 7, 7)
main :: proc() -> int { return int(X) + Y + int(Z) }'

expect_reject run_reject_generic_inference "'#run' cannot infer polymorphic parameter" 'package main
first :: proc($T: typeid, x: T) -> T { return x }
f :: proc() -> int { return first(3) }
X :: #run f()
main :: proc() -> int { return X }'

build_and_run run_multi_return 37 'package main
divmod :: proc(a, b: int) -> (q, r: int) {
	return a / b, a % b
}
inner :: proc() -> int {
	q, r := divmod(17, 5)
	return q * 10 + r
}
N :: #run inner()
main :: proc() -> int {
	q, r := #run divmod(17, 5)
	if q != 3 || r != 2 { return 1 }
	return N + q + r
}'

expect_reject run_reject_multi_return "'#run' procedure 'two' returns multiple values" 'package main
two :: proc() -> (int, int) { return 1, 2 }
X :: #run two()
main :: proc() -> int { return X }'

expect_reject run_reject_no_value "'#run' procedure 'nothing' returns no value" 'package main
nothing :: proc() { }
X :: #run nothing()
main :: proc() -> int { return 1 }'

expect_reject run_reject_noncall "'#run' expects a procedure call" 'package main
X :: #run 1 + 2
main :: proc() -> int { return X }'

expect_reject run_reject_global "'#run' cannot access global" 'package main
G := 5
get :: proc() -> int { return G }
X :: #run get()
main :: proc() -> int { return X }'

expect_reject run_reject_nonconstant_arg "'#run' argument 1 must be a compile-time constant" 'package main
f :: proc(x: int) -> int { return x + 1 }
main :: proc() -> int {
	x := 1
	return #run f(x)
}'

expect_reject run_reject_step_budget "'#run' could not execute" 'package main
spin :: proc() -> int {
	for {
	}
	return 0
}
X :: #run spin()
main :: proc() -> int { return X }'

# A procedure group declared in a procedure body: its members are hoisted
# procedures and the group must name the hoisted ones (and not merge with a
# same-named group of another body).
build_and_run nested_proc_group_call 0 'package main
main :: proc() -> int {
	proc_int :: proc(a: int) -> int { return a }
	group :: proc{proc_int}
	x: int = group(1)
	if x != 1 { return 1 }
	return 0
}'

# complex(...)/quaternion(...) constant constructors and the component builtins.
build_and_run complex_quaternion_constants 0 'package main
W :: quaternion(w=1, x=2, y=3, z=4)
C :: complex(1, 2)
R :: real(2+3i)
J :: jmag(3j)
main :: proc() -> int {
	if W.w != 1 || W.x != 2 || W.y != 3 || W.z != 4 { return 1 }
	if real(C) != 1 || imag(C) != 2 { return 2 }
	if R != 2 || J != 3 { return 3 }
	return 0
}'

# simd_approx_recip(_sqrt) and simd_pairwise_add/sub.
build_and_run simd_recip_and_pairwise 0 'package main
import "base:intrinsics"
main :: proc() -> int {
	v: #simd[4]f32 = {1, 2, 3, 4}
	r := intrinsics.simd_approx_recip(v)
	if abs(intrinsics.simd_extract(r, 2) - 1.0/3.0) > 1e-3 { return 1 }
	s := intrinsics.simd_approx_recip_sqrt(v)
	if abs(intrinsics.simd_extract(s, 3) - 1.0/2.0) > 1e-3 { return 2 }
	a: #simd[2]i32 = {10, 3}
	b: #simd[2]i32 = {20, 4}
	if intrinsics.simd_extract(intrinsics.simd_pairwise_add(a, b), 0) != 13 { return 3 }
	if intrinsics.simd_extract(intrinsics.simd_pairwise_sub(a, b), 1) != 16 { return 4 }
	return 0
}'

# llvm.x86.sse2.cvtsd2ss lowers to cvtsd2ss: the low f64 of the second operand
# converts to f32 in the low lane of the first, other lanes unchanged.
build_and_run sse2_cvtsd2ss_intrinsic 0 'package main
import x86 "core:simd/x86"
@(enable_target_feature="sse,sse2")
f :: proc(a: x86.__m128, b: x86.__m128d) -> [4]f32 {
	return transmute([4]f32)x86._mm_cvtsd_ss(a, b)
}
main :: proc() -> int {
	r := f(x86.__m128{1, 2, 3, 4}, x86.__m128d{0.5, 9})
	if r[0] != 0.5 || r[1] != 2 || r[2] != 3 || r[3] != 4 { return 1 }
	return 0
}'

# string16 constants: declared-type constants, slicing and len in UTF-16 units.
build_and_run string16_constant_ops 0 'package main
Latin : string16 : "héllo"
main :: proc() -> int {
	A :: Latin[0:2]
	if len(A) != 2 { return 1 }
	if A[0] != 0x68 || A[1] != 0xE9 { return 2 }
	X : string16 : "日本語"
	if len(X) != 3 { return 3 }
	if X[0] != 0x65E5 { return 4 }
	return 0
}'

# A file-private generic type used as a typeid value: the conversion target
# is the declared base name, not the $file artifact segment.
build_and_run file_private_generic_typeid 0 'package main
@(private="file")
Box :: struct($T: typeid) { x: T }
@(private="file")
Holder :: struct { t: typeid }
main :: proc() -> int {
	h := Holder{Box(int)}
	if h.t != typeid_of(Box(int)) { return 1 }
	return 0
}'

# A union constant built from a conversion of another constant.
build_and_run union_conversion_constant 0 'package main
Inner :: union { int, f32 }
X :: Inner(1)
main :: proc() -> int {
	if v, ok := X.(int); ok && v == 1 { return 0 }
	return 1
}'

# type_integer_to_unsigned/signed preserve the operand endianness.
build_and_run integer_type_procs 0 'package main
import "base:intrinsics"
main :: proc() -> int {
	if typeid_of(intrinsics.type_integer_to_unsigned(i16le)) != typeid_of(u16le) { return 1 }
	if typeid_of(intrinsics.type_integer_to_signed(u32)) != typeid_of(i32) { return 2 }
	return 0
}'

# uint is a distinct type from u64 (same kind and size), and the platform-sized
# integer intrinsics pair int with uint, not with i64/u64.
build_and_run uint_distinct_from_u64 0 'package main
import "base:intrinsics"
main :: proc() -> int {
	if typeid_of(uint) == typeid_of(u64) { return 1 }
	if size_of(uint) != 8 || align_of(uint) != 8 { return 2 }
	if typeid_of(intrinsics.type_integer_to_signed(uint)) != typeid_of(int) { return 3 }
	if typeid_of(intrinsics.type_integer_to_unsigned(int)) != typeid_of(uint) { return 4 }
	if typeid_of(intrinsics.type_integer_to_signed(u64)) != typeid_of(i64) { return 5 }
	if typeid_of(intrinsics.type_integer_to_unsigned(i64)) != typeid_of(u64) { return 6 }
	x: uint = 5
	y: u64 = u64(x) + 1
	if x + 1 != 6 || y != 6 { return 7 }
	return 0
}'

# An integer literal beyond 128 bits converts to f64 from its exact digits, not
# from a saturated 128-bit value.
build_and_run big_integer_literal_to_f64 0 'package main
main :: proc() -> int {
	got := f64(13178926230986450909076205558044537159093795760067206394393)
	want := 13178926230986451052715257756680845840340565023080535031808.0
	if transmute(u64)got != transmute(u64)want { return 1 }
	huge := f64(179769313486231570814527423731704356798070567525844996598917476803157260780028538760589558632766878171540458953514382464234321326889464182768467546703537516986049910576551282076245490090389328944075868508455133942304583236903222948165808559332123348274797826204144723168738177180919299881250404026184124858367)
	if huge != 1.7976931348623157e308 { return 2 }
	return 0
}'

# Untyped complex/quaternion components fold exactly (like 0.1+0.2 == 0.3), and
# the accessors read the stored lanes: a quaternion is laid out [i, j, k, real]
# and a complex has no j/k parts.
build_and_run exact_complex_quaternion_folding 0 'package main
X :: 0.1 + 0.2i
Y :: 0.2 + 0.1i
QX :: 0.1 + 0.2i + 0.3j + 0.4k
QY :: 0.2 + 0.1i + 0.4j + 0.3k
main :: proc() -> int {
	if !(complex128(X + Y) == complex128(0.3 + 0.3i)) { return 1 }
	if !(quaternion256(QX + QY) == quaternion256(0.3 + 0.3i + 0.7j + 0.7k)) { return 2 }
	if !(complex128((0.3 + 0.6i) / 3) == complex128(0.1 + 0.2i)) { return 3 }
	if jmag(3j) != 3 || kmag(3k) != 3 || jmag(3k) != 0 || kmag(3j) != 0 { return 4 }
	if jmag(3i) != 0 || kmag(3i) != 0 { return 5 }
	if real(1+2i+3j+4k) != 1 || imag(1+2i+3j+4k) != 2 || jmag(1+2i+3j+4k) != 3 || kmag(1+2i+3j+4k) != 4 { return 6 }
	return 0
}'

# An integral float is a valid array count.
build_and_run array_count_integral_float 0 'package main
main :: proc() -> int {
	if len([3.0]u8{}) != 3 { return 1 }
	if size_of([3.0]u32) != 12 { return 2 }
	return 0
}'

# type_field_bit_size/offset and the component builtins on plain numerics.
build_and_run bit_field_type_procs 0 'package main
import "base:intrinsics"
BF :: bit_field u32 { a: u8 | 3, b: u16 | 9, c: bool | 1, d: u8 | 7 }
main :: proc() -> int {
	if intrinsics.type_field_bit_size(BF, "a") != 3 { return 1 }
	if intrinsics.type_field_bit_offset(BF, "b") != 3 { return 2 }
	if intrinsics.type_field_bit_offset(BF, "d") != 13 { return 3 }
	if jmag(3) != 0 || kmag(3.5) != 0 { return 4 }
	if real(3) != 3 || imag(3) != 0 { return 5 }
	return 0
}'

# A brace literal argument against a polymorphic record parameter binds its
# poly parameters from the record template's field types.
build_and_run poly_record_literal_field_inference 0 'package main
Pair :: struct($T: typeid) {a, b: T}
second :: proc(p: Pair($T)) -> T { return p.b }
KV :: struct($K, $V: typeid) {k: K, v: V}
value :: proc(kv: KV($K, $V)) -> V { return kv.v }
main :: proc() -> int {
	if second({1, 2}) != 2 { return 1 }
	if second({b = 2.5}) != 2.5 { return 2 }
	if value({"a", 3}) != 3 { return 3 }
	return 0
}'

# A value-polymorphic `$` parameter is the most specific overload for a
# constant argument; it is not viable for a runtime value.
build_and_run proc_group_value_poly_preference 0 'package main
plain_runtime  :: proc(x: int) -> int { return 1 }
plain_constant :: proc($x: int) -> int { return 2 }
plain :: proc{plain_runtime, plain_constant}
main :: proc() -> int {
	if plain(3) != 2 { return 1 }
	v := 3
	if plain(v) != 1 { return 2 }
	return 0
}'

# A composite literal is a value, not a type argument for a `$T: typeid`
# group member.
build_and_run proc_group_typeid_value_arg 0 'package main
pt :: proc($T: typeid/[]$E) -> int { return 1 }
pv :: proc(x: $T/[]$E) -> int { return 2 }
g :: proc{pt, pv}
main :: proc() -> int {
	if g([]int) != 1 { return 1 }
	if g([]int{1, 2}) != 2 { return 2 }
	if g([]int{}) != 2 { return 3 }
	return 0
}'

# A [dynamic] type argument converts to a []$E constraint but is not an exact
# match, so the [dynamic]$E member still outranks the slice member. Picking
# the slice member made slice.to_dynamic return a slice-shaped header: the
# dynamic array lost its capacity and allocator (regression: OLS hover
# crashed indexing an empty field-type list).
build_and_run_output proc_group_typeid_dynamic_over_slice 0 "ok" 'package main
import "core:fmt"
import "core:slice"
which_slice :: proc($T: typeid/[]$E) -> string { return "slice" }
which_dyn :: proc($T: typeid/[dynamic]$E) -> string { return "dynamic" }
which :: proc { which_slice, which_dyn }
g :: proc($E: typeid) -> string { return which([dynamic]E) }
main :: proc() {
	if g(int) != "dynamic" { fmt.print("wrong-group"); return }
	d := slice.to_dynamic([]int{1, 2})
	if len(d) != 2 || cap(d) != 2 { fmt.print("wrong-header"); return }
	fmt.print("ok")
}'
# A type argument must satisfy a group member's container constraint: a
# [dynamic]T does not match `$T/[]$E`, so the [dynamic] member must win even
# when it is declared later. The constraint used to be bound without being
# checked, selecting the slice member and returning a slice as a dynamic array.
build_and_run proc_group_type_constraint_kind 0 'package main
which_slice :: proc($T: typeid/[]$E) -> int { return 1 }
which_dyn :: proc($T: typeid/[dynamic]$E) -> int { return 2 }
which :: proc {which_slice, which_dyn}
gen :: proc($E: typeid) -> int { return which([dynamic]E) }
main :: proc() -> int {
	if gen(int) != 2 { return 1 }
	if which([]int) != 1 { return 2 }
	if which([dynamic]int) != 2 { return 3 }
	return 0
}'

# A `where` condition on a procedure-group member gates it (and its
# duplicate-type check) at group declaration time.
build_and_run proc_group_member_where 0 'package main
a :: proc(x: int) -> int { return 1 }
b :: proc(x: int) -> int { return 2 }
g :: proc{b where false, a}
main :: proc() -> int {
	if g(1) != 1 { return 1 }
	return 0
}'

# A non-exact generic candidate does not displace a plain member.
build_and_run proc_group_plain_over_generic 0 'package main
member_any  :: proc(a: int, b: any) -> int { return 1 }
member_poly :: proc(a: $T, b: T) -> int { return 2 }
group :: proc{member_any, member_poly}
main :: proc() -> int {
	f: f64 = 2.5
	if group(1, f) != 1 { return 1 }
	if group(1, 2) != 2 { return 2 }
	return 0
}'

# A multi-return call argument spreads into one parameter per result, so a
# plain group member with fewer parameters cannot shadow the polymorphic
# member that takes the expansion (regression: test_pr_7848 through
# core:encoding/cbor's `err_conv`).
build_and_run proc_group_multi_return_expansion 0 'package main
E :: union #shared_nil { ^int, ^bool }
plain :: proc(err: E) -> E { return err }
poly  :: proc(v: $T, err: E) -> (T, E) { return v, err }
conv  :: proc {plain, poly}
two :: proc() -> (v: []byte, err: E) { return []byte{7}, nil }
helper :: proc() -> (n: int, err: E) {
	v := conv(two()) or_return
	return len(v), nil
}
main :: proc() -> int {
	n, err := helper()
	if err != nil { return 1 }
	if n != 1 { return 2 }
	return 0
}'

# #soa[N]T equality compares the elements, not the padding between columns.
build_and_run soa_fixed_equality 0 'package main
Q :: struct { a, b: i32, f: f32 }
I :: struct { a, b: i32 }
main :: proc() -> int {
	a, b: #soa[4]Q
	if a != b { return 1 }
	a[2] = {1, 2, 3}
	if !(a != b) { return 2 }
	b[2] = {1, 2, 3}
	if a != b { return 3 }
	l1, l2: #soa[3][2]f32
	l1[1] = {1, 2}
	if !(l1 != l2) { return 4 }
	T :: #soa[1024]I
	x, y := new(T), new(T)
	defer free(x)
	defer free(y)
	x[1023] = {1, 2}
	y[1023] = {1, 2}
	bytes := ([^]u8)(x)
	bytes[offset_of(T, b) - 1] = 0xff
	if x^ != y^ { return 5 }
	m: map[#soa[2]Q]int
	defer delete(m)
	k1, k2: #soa[2]Q
	k1[1] = {3, 4, 5}
	k2[1] = {3, 4, 5}
	m[k1] = 7
	if m[k2] != 7 { return 6 }
	return 0
}'

# #soa inline columns are staggered like the reference layout.
build_and_run soa_layout_stagger 0 'package main
I :: struct { a, b: i32 }
T :: #soa[1024]I
T2 :: #soa[4]I
main :: proc() -> int {
	if offset_of(T, a) != 0 { return 1 }
	if offset_of(T, b) != 4224 { return 2 }
	if size_of(T) != 8320 { return 3 }
	if offset_of(T2, b) != 16 { return 4 }
	if size_of(T2) != 32 { return 5 }
	return 0
}'

# #soa[]T slice literals build their fixed backing array and slice it.
build_and_run soa_slice_literal 0 'package main
P :: struct { x, y: int }
main :: proc() -> int {
	m := #soa[]P{{1, 2}, {3, 4}}
	if len(m) != 2 { return 1 }
	if m[1] != (P{3, 4}) { return 2 }
	if m.x[1] != 3 || m.y[0] != 2 { return 3 }
	n := #soa[]P{1023 = {7, 3}}
	if len(n) != 1024 { return 4 }
	if n[1023] != (P{7, 3}) { return 5 }
	if n.x[0] != 0 { return 6 }
	l := #soa[][2]f32{{1, 2}, {3, 4}}
	if l[1] != ([2]f32{3, 4}) { return 7 }
	empty := #soa[]P{}
	if len(empty) != 0 { return 8 }
	return 0
}'

# Indexing an #soa constant with a constant index.
build_and_run soa_const_index 0 'package main
P :: struct { x, y: int }
FIXED :: #soa[3]P{{1, 2}, {3, 4}, {5, 6}}
INDEXED :: #soa[4]P{2 = {5, 6}}
LANES :: #soa[2][3]f32{{1, 2, 3}, {4, 5, 6}}
main :: proc() -> int {
	ELEM :: FIXED[1]
	if ELEM != (P{3, 4}) { return 1 }
	if FIXED[2] != (P{5, 6}) { return 2 }
	if FIXED[0].y != 2 { return 3 }
	if INDEXED[2] != (P{5, 6}) { return 4 }
	if LANES[1] != ([3]f32{4, 5, 6}) { return 5 }
	if LANES[1][2] != 6 { return 6 }
	return 0
}'

# Multi-value call expansion inside SIMD and matrix literals.
build_and_run multi_value_in_literal 0 'package main
three :: proc() -> (f32, f32, f32) { return 1, 2, 3 }
two :: proc() -> (int, int) { return 7, 8 }
main :: proc() -> int {
	m := matrix[2, 2]f32{three(), 4}
	if m != (matrix[2, 2]f32{1, 2, 3, 4}) { return 1 }
	n := matrix[2, 2]f32{4, three()}
	if n != (matrix[2, 2]f32{4, 1, 2, 3}) { return 2 }
	r := #row_major matrix[2, 3]f32{9, three(), 5, 6}
	if r != (#row_major matrix[2, 3]f32{9, 1, 2, 3, 5, 6}) { return 3 }
	a := #simd[4]int{two(), 5, 6}
	if transmute([4]int)a != ([4]int{7, 8, 5, 6}) { return 4 }
	b := #simd[4]int{5, two(), 6}
	if transmute([4]int)b != ([4]int{5, 7, 8, 6}) { return 5 }
	c := #simd[4]int{two(), 5}
	if transmute([4]int)c != ([4]int{7, 8, 5, 0}) { return 6 }
	return 0
}'

# `#simd[?]T{...}` infers its lane count.
build_and_run simd_inferred_length 0 'package main
import "base:intrinsics"
main :: proc() -> int {
	a := #simd[?]i32{1, 2, 3, 4}
	if len(a) != 4 { return 1 }
	if typeid_of(type_of(a)) != typeid_of(#simd[4]i32) { return 2 }
	if intrinsics.simd_extract(a, 0) != 1 { return 3 }
	b := #simd[?]f32{1.5, 2.5}
	if typeid_of(type_of(b)) != typeid_of(#simd[2]f32) { return 4 }
	if intrinsics.simd_extract(b, 1) != 2.5 { return 5 }
	return 0
}'

# stack_pointer/frame_address/return_address/address_of_return_address.
build_and_run stack_address_builtins 0 'package main
import "base:intrinsics"
within :: proc(addr: rawptr, procedure: rawptr) -> bool {
	return uintptr(procedure) < uintptr(addr) && uintptr(addr) < uintptr(procedure) + 4096
}
leaf_return_address :: #force_no_inline proc() -> rawptr { return intrinsics.return_address() }
return_address_is_in_caller :: #force_no_inline proc() -> bool {
	ra := leaf_return_address()
	return within(ra, rawptr(return_address_is_in_caller))
}
leaf_level1 :: #force_no_inline proc() -> (ra, fa: rawptr) {
	return intrinsics.return_address(1), intrinsics.frame_address(1)
}
mid :: #force_no_inline proc() -> (ra, fa, own_fa: rawptr) {
	own_fa = intrinsics.frame_address()
	ra, fa = leaf_level1()
	return
}
calls_mid :: #force_no_inline proc() -> (ra_ok, fa_ok: bool) {
	ra, fa, own_fa := mid()
	return within(ra, rawptr(calls_mid)), fa == own_fa
}
address_of_return_address_holds_it :: #force_no_inline proc() -> bool {
	slot := intrinsics.address_of_return_address()
	return slot^ == intrinsics.return_address()
}
main :: proc() -> int {
	sp := intrinsics.stack_pointer()
	fa := intrinsics.frame_address()
	if !(uintptr(sp) <= uintptr(fa) && uintptr(fa) - uintptr(sp) < 1 << 16) { return 1 }
	if !return_address_is_in_caller() { return 2 }
	ra_ok, fa_ok := calls_mid()
	if !ra_ok { return 3 }
	if !fa_ok { return 4 }
	if !address_of_return_address_holds_it() { return 5 }
	return 0
}'

# Proc-group overload selection with `&{...}` arguments.
build_and_run proc_group_address_of_literal 0 'package main
S :: struct {x, y: int}
T :: struct {a: f32}
proc_s :: proc(p: ^S) -> int { return p.y }
proc_t :: proc(p: ^T) -> int { return int(p.a) }
proc_string :: proc(s: string) -> int { return -1 }
group :: proc{proc_s, proc_t, proc_string}
main :: proc() -> int {
	if group(&{1, 2}) != 2 { return 1 }
	if group(&{y = 3}) != 3 { return 2 }
	return 0
}'

# A generic type instantiation in a constant value position is its typeid.
build_and_run typeid_generic_type_constant 0 'package main
Box :: struct($T: typeid) { x: T }
Holder :: struct { t: typeid }
CONST_ARRAY :: [2]typeid{Box(int), Box(f32)}
CONST_STRUCT :: Holder{Box(u8)}
main :: proc() -> int {
	if CONST_ARRAY[0] != typeid_of(Box(int)) { return 1 }
	if CONST_ARRAY[1] != typeid_of(Box(f32)) { return 2 }
	if CONST_STRUCT.t != typeid_of(Box(u8)) { return 3 }
	return 0
}'

# soa_unzip returns one slice per element field (an #soa[] view for a
# #soa_split field).
build_and_run soa_unzip_columns 0 'package main
P :: struct { x, y: int, z: f32 }
Split :: struct { a, b: f32 }
Only :: struct { #soa_split v: Split }
main :: proc() -> int {
	backing := #soa[3]P{{1, 2, 3}, {4, 5, 6}, {7, 8, 9}}
	sp := backing[:]
	xs, ys, zs := soa_unzip(sp)
	if len(xs) != 3 || len(ys) != 3 || len(zs) != 3 { return 1 }
	if xs[1] != 4 || ys[2] != 8 || zs[0] != 3 { return 2 }
	o: #soa[2]Only
	o[1] = {{1, 2}}
	only := soa_unzip(o[:])
	if typeid_of(type_of(only)) != typeid_of(#soa[]Split) { return 3 }
	if only[1] != (Split{1, 2}) { return 4 }
	return 0
}'

# Implicit selectors and later arguments decide polymorphic parameters:
# .A takes its enum from a sibling argument, aggregates broadcast a
# selector into their elements, and a typed later argument beats an
# earlier untyped literal.
build_and_run implicit_selector_inference 0 'package main
E :: enum {A, B, C}
E2 :: enum {A, B, C}
second :: proc(a: $T, b: T) -> T { return b }
main :: proc() -> int {
	e := E.C
	if second(.A, e) != E.C { return 1 }
	if second(b = e, a = .A) != E.C { return 2 }
	a: [3]E = .B
	if a != ([3]E{.B, .B, .B}) { return 3 }
	b: [2][2]E = .C
	if b[1][0] != E.C { return 4 }
	x: f32 = 0.5
	if second(1, x) != 0.5 { return 5 }
	v := [2]f32{1, 2}
	if second({3, 4}, v) != v { return 6 }
	return 0
}'

# A ternary whose branches are implicit selectors takes its enum from the
# other operand of a binary operator.
build_and_run ternary_selector_operand_hint 0 'package main
E :: enum {A, B, C}
E2 :: enum {A, B, C}
main :: proc() -> int {
	c := true
	e := E.B
	if ((.B if c else .C) != e) { return 1 }
	c = false
	if ((.A if c else .B) != e) { return 2 }
	return 0
}'

# File-scope `when` branches: a false branch's constants are not visible, the
# taken `else` branch's are.
build_and_run when_else_branch_const 0 'package main
C :: 1
when C == 0 {
	FIRST :: 1
} else {
	SECOND :: 2
}
main :: proc() -> int {
	if SECOND != 2 { return 1 }
	return 0
}'

# Cycles of global `when`s: no choice of branches is consistent (the condition
# of the branch that declares `int` reads `int` itself).
expect_reject when_cycle_contradictory "Contradictory global 'when' conditions" 'package main
when size_of(int) == 8 { int :: i32 }
main :: proc() {}'

# ... and two choices are consistent, so the cycle is ambiguous.
expect_reject when_cycle_ambiguous "Ambiguous global 'when' conditions" 'package main
when size_of(int) == 8 { uint :: u32 }
when size_of(uint) == 8 { int :: i32 }
main :: proc() {}'

# A mutually dependent cycle with exactly one consistent choice still commits
# that choice: `int` keeps its builtin meaning and `Z` is declared.
build_and_run when_cycle_consistent 0 'package main
when size_of(int) == 8 { Y :: 1 }
when Y == 1 { Z :: 1 } else { int :: i32 }
main :: proc() {
	if Z != 1 { panic("Z") }
}'

# The committed choice also scopes the type aliases: the unselected `else`
# branches must not register `int :: i32` / `uint :: u32`, so both stay 8 bytes
# (the official test_issue_global_when_cycle_accepted shape).
build_and_run when_cycle_committed_alias_scope 0 'package main
when size_of(int) == 8 { Y :: 1 }
when Y == 1 { Z :: 1 } else { int :: i32 }
SIZE :: size_of(uint)
when SIZE == 8 { V :: 1 }
when V == 1 { W :: 2 } else { uint :: u32 }
when size_of(rawptr) == 8 { when true { N :: 1 } }
when N != 1 { rawptr :: u32 } else when N == 1 { M :: 3 } else { rawptr :: u16 }
main :: proc() {
	if Z != 1 { panic("Z") }
	if size_of(int) != 8 { panic("int") }
	if SIZE != 8 { panic("SIZE") }
	if W != 2 { panic("W") }
	if M != 3 { panic("M") }
}'

# A `when` / `else when` / `else` chain stays exclusive when the parser
# defers the conditions to sema: every branch carries the chain's accumulated
# condition (!C1 && !C2 && ...), so a taken first branch must still deactivate
# it (one declaration per name survives, the first active one).
build_and_run when_else_chain_first_match 0 'package main
K :: 1
when K == 1 {
	S :: struct { a: u8 }
} else when false {
	S :: struct { a: u16 }
} else {
	S :: struct { a: u32 }
}
main :: proc() {
	if size_of(S) != 1 { panic("S") }
}'
build_and_run_ssa when_else_chain_first_match_ssa 0 'package main
K :: 1
when K == 1 {
	S :: struct { a: u8 }
} else when false {
	S :: struct { a: u16 }
} else {
	S :: struct { a: u32 }
}
main :: proc() {
	if size_of(S) != 1 { panic("S") }
}'

# The plain `else` of a deferred chain is tagged with the accumulated
# exclusion of every earlier branch, not the negation of the previous one:
# with the first branch taken, the poisoned declarations of both later
# branches are never checked.
WHEN_ELSE_CHAIN_EXCLUSIVE='package main
K :: 1
when K == 1 {
	A_MARK :: 1
} else when false {
	B_POISON :: no_such_type_b
} else {
	C_POISON :: no_such_type_c
}
main :: proc() {
	if A_MARK != 1 { panic("A") }
}'
build_and_run when_else_chain_exclusive 0 "$WHEN_ELSE_CHAIN_EXCLUSIVE"
build_and_run_ssa when_else_chain_exclusive_ssa 0 "$WHEN_ELSE_CHAIN_EXCLUSIVE"

# ... and a name declared only in that inactive else branch does not exist.
expect_reject when_else_chain_inactive_name "undeclared identifier 'Q'" 'package main
K :: 1
when K == 1 {
	A :: 1
} else when false {
} else {
	Q :: 2
}
main :: proc() {
	_ = A
	_ = Q
}'

# Nested whens accumulate their enclosing branch condition: the inner
# condition of a copy in an inactive outer branch must not select it.
WHEN_NESTED_BRANCH_CONST_CTX='package main
C :: false
when C {
	L :: 1
	when L == 5 {
		X :: 1
	} else {
		X :: 2
	}
} else {
	L :: 4
	when L != 9 {
		X :: 3
	} else {
		X :: 4
	}
}
main :: proc() {
	if L != 4 { panic("L") }
	if X != 3 { panic("X") }
}'
build_and_run when_nested_branch_const_ctx 0 "$WHEN_NESTED_BRANCH_CONST_CTX"
build_and_run_ssa when_nested_branch_const_ctx_ssa 0 "$WHEN_NESTED_BRANCH_CONST_CTX"

# min/max/clamp take a selector argument's enum type from a sibling argument.
build_and_run min_max_clamp_selector_hint 0 'package main
E :: enum {A, B, C}
E2 :: enum {A, B, C}
main :: proc() -> int {
	e := E.B
	if min(e, .A) != E.A { return 1 }
	if min(.C, e) != E.B { return 2 }
	if max(.A, e, .C) != E.C { return 3 }
	if clamp(.C, .A, e) != E.B { return 4 }
	x: E = min(.B, .C)
	if x != E.B { return 5 }
	return 0
}'

# A nested proc group declared before its members still resolves them.
build_and_run nested_proc_group_forward_members 0 'package main
main :: proc() -> int {
	Bit_Set :: bit_set[enum{A, B, C}]
	group :: proc{proc_0, proc_1, proc_2}
	proc_0 :: proc() -> int { return 0 }
	proc_1 :: proc(Bit_Set) -> int { return 1 }
	proc_2 :: proc(int, Bit_Set) -> int { return 2 }
	if group({.A}) != 1 { return 1 }
	if group(9, {.A}) != 2 { return 2 }
	return 0
}'

# Overload scoring: exact arity beats an empty variadic tail and synthesized
# defaults do not win ties.
build_and_run proc_group_scoring_tiebreaks 0 'package main
main :: proc() -> int {
	{
		proc_exact :: proc(x: int) -> int { return 1 }
		proc_variadic :: proc(x: int, r: ..int) -> int { return 2 }
		group :: proc{proc_exact, proc_variadic}
		if group(1) != 1 { return 1 }
		if group(1, 2, 3) != 2 { return 2 }
	}
	{
		Bit_Set :: bit_set[enum{A, B, C}]
		proc_1 :: proc(a: Bit_Set={.A}) -> int { return 1 }
		proc_2 :: proc(a: Bit_Set={.B}, b: Bit_Set={.C}) -> int { return 2 }
		group :: proc{proc_1, proc_2}
		if group() != 1 { return 3 }
		if group({.A}) != 1 { return 4 }
	}
	{
		proc_f32 :: proc(x: f32) -> int { return 3 }
		proc_f32_d :: proc(x: f32, y: int=0) -> int { return 4 }
		group :: proc{proc_f32, proc_f32_d}
		v: f32
		if group(v) != 3 { return 5 }
	}
	return 0
}'

# An untyped integer constant prefers an integer overload over a float one.
build_and_run proc_group_untyped_int_family 0 'package main
main :: proc() -> int {
	proc_i64 :: proc(i64) -> int { return 1 }
	proc_f64 :: proc(f64) -> int { return 2 }
	group :: proc{proc_i64, proc_f64}
	if group(1) != 1 { return 1 }
	if group(-1) != 1 { return 2 }
	return 0
}'

# Keyed brace literals expected as a slice or dynamic array.
build_and_run keyed_slice_dynamic_literals 0 '#+feature dynamic-literals
package main
main :: proc() -> int {
	x: []u8 = {0=1, 1=2, 2=3}
	if len(x) != 3 || x[1] != 2 { return 1 }
	y: [dynamic]u8 = {2=9}
	if len(y) != 3 || y[0] != 0 || y[2] != 9 { return 2 }
	z := [dynamic]u8{1=5, 0=4}
	if len(z) != 2 || z[0] != 4 || z[1] != 5 { return 3 }
	return 0
}'

# A polymorphic variadic element type is decided by the first typed argument.
build_and_run poly_variadic_first_typed 0 'package main
first :: proc(args: ..$E) -> E { r: E; if len(args) > 0 { r = args[0] }; return r }
main :: proc() -> int {
	y: f32 = 2.5
	#assert(type_of(first(1, y)) == f32)
	if first(1, y) != 1 { return 1 }
	if first(7, 8) != 7 { return 2 }
	#assert(type_of(first(0.5, 2)) == f64)
	return 0
}'

# A `$N` parameter shadows a package-level constant of the same name in array
# lengths: `[2*N]` is resolved per instantiation, never folded at parse time.
build_and_run poly_param_array_len_shadowing 0 'package main
N :: 1024
f :: proc($N: int) -> [2 * N]int {
	a: [2 * N]int
	_ = a
	b: [N + 1]int
	_ = b
	return [2 * N]int{}
}
main :: proc() -> int {
	r := f(5)
	if len(r) != 10 { return 1 }
	if f(3) != ([6]int{}) { return 2 }
	return 0
}'

# A nested generic procedure adapts to a concrete procedure parameter,
# directly and through proc-group scoring.
build_and_run nested_generic_proc_value 0 'package main
main :: proc() -> int {
	f_poly :: proc(x: $T) -> T { return x }
	foo_concrete :: proc(x: int, g: proc(int) -> int) -> int { return g(x) }
	foo_impossible :: proc(x: int, g: proc(int, int) -> string) -> int { return 2 }
	group :: proc{foo_concrete, foo_impossible}
	if foo_concrete(41, f_poly) != 41 { return 1 }
	if group(1, f_poly) != 1 { return 2 }
	g: proc(int) -> int = f_poly
	if g(3) != 3 { return 3 }
	return 0
}'

# An imported integer constant binds a `$` integer parameter.
build_and_run imported_const_int_poly_param 0 'package main
import x86 "core:simd/x86"
prefetch :: proc(p: rawptr, $HINT: i32) where 0 <= HINT, HINT < 8 { }
@(enable_target_feature = "sse")
call_it :: proc() {
	data: [64]u8
	prefetch(&data, x86._MM_HINT_T0)
	x86._mm_prefetch(&data, x86._MM_HINT_ET0)
}
main :: proc() -> int {
	call_it()
	return 0
}'

# An untyped complex literal promotes to a quaternion operand; complex and
# quaternion arithmetic share that promotion.
build_and_run quaternion_complex_literal_promotion 0 'package main
main :: proc() -> int {
	if !(quaternion256(2+3i+0j+0k) == 2+3i) { return 1 }
	if quaternion256(2+3i+0j+0k) == 2+4i { return 2 }
	if !((2+3i) == quaternion256(2+3i+0j+0k)) { return 3 }
	if quaternion256(2+3i+0j+0k) + (2+3i) != quaternion256(4+6i+0j+0k) { return 4 }
	if complex64(1+2i) != 1+2i { return 5 }
	return 0
}'

# Union constants built from string payloads and chained through other
# union constants.
build_and_run union_string_and_chained_constants 0 'package main
U :: union { string, int, f32 }
CS :: U("s")
CI :: U(int(3))
A :: union {B, bool}
B :: union {C, int}
C :: struct{}
Av: A: Bv
Bv: B: Cv
Cv: C: {}
main :: proc() -> int {
	cs := CS
	v, ok := cs.(string)
	if !ok || v != "s" { return 1 }
	ci := CI
	iv, iok := ci.(int)
	if !iok || iv != 3 { return 2 }
	if Av != A(B(C{})) { return 3 }
	return 0
}'

# A union constant keeps its declared type: a variant value with a different
# layout is converted into the declared union instead of being relabeled, and
# implicit element conversions in constant aggregates build the variant image.
build_and_run union_constant_declared_type 0 'package main
A :: union {B, bool}
B :: union {C, int}
C :: struct{}
E :: enum {y}
main :: proc() -> int {
	Av: A: Bv
	Bv: B: Cv
	Cv: C: {}
	if Av != A(B(C{})) { return 1 }
	Y : [E]A : {.y = true}
	if v, ok := Y[.y].(bool); !ok || !v { return 2 }
	X :: struct{x: A}{B(C{})}
	if X.x != A(B(C{})) { return 3 }
	Z : [E]A : {.y = B(C{})}
	if v, ok := Z[.y].(B); !ok || v != B(C{}) { return 4 }
	return 0
}'

# A union global initializer with a string payload records the string's runtime
# descriptor, directly and through a constant reference.
build_and_run union_string_global_initializer 0 'package main
U_G :: union { string, int }
G  := U_G(int(3))
GS := U_G("hello")
GS_CONST :: U_G("hello")
GS2 := GS_CONST
main :: proc() -> int {
	if v, ok := G.(int); !ok || v != 3 { return 1 }
	if v, ok := GS.(string); !ok || v != "hello" { return 2 }
	if v, ok := GS2.(string); !ok || v != "hello" { return 3 }
	return 0
}'

# Equal string literals share one rodata address, so a union static's string
# payload is byte-identical to the same literal built at run time.
build_and_run static_union_string_pointer 0 'package main
VSS :: union { string, int }
main :: proc() -> int {
	@(static) s_str: VSS = "xy"
	s: VSS = "xy"
	a, a_ok := s_str.(string)
	b, b_ok := s.(string)
	if !a_ok || !b_ok || a != b { return 1 }
	if transmute([size_of(VSS)]u8)s_str != transmute([size_of(VSS)]u8)s { return 2 }
	return 0
}'

# Union constants inside enum-keyed arrays, fixed-capacity dynamic arrays and
# promoted struct fields.
build_and_run union_aggregate_constants 0 'package main
Left :: enum { a, b }
Right :: enum { c, d }
Inner :: union { Left, Right }
Outer :: union { Inner, int }
Outer_Index :: enum { first }
main :: proc() -> int {
	INDEXED :: [1]Outer{0 = Inner(Left.a)}
	RANGED :: [1]Outer{0..=0 = Inner(Left.a)}
	ENUMERATED :: [Outer_Index]Outer{.first = Inner(Left.a)}
	FIXED :: [dynamic; 1]Outer{0 = Inner(Left.a)}
	POSITIONAL :: [dynamic; 1]Outer{Inner(Left.a)}
	for u, i in ([?]Outer{INDEXED[0], RANGED[0], ENUMERATED[.first]}) {
		v, ok := u.(Inner)
		if !ok { return 1 + i }
		w, wok := v.(Left)
		if !wok || w != .a { return 10 + i }
	}
	f := FIXED
	if u, ok := f[0].(Inner); !ok {
		return 20
	} else if v, vok := u.(Left); !vok || v != .a {
		return 21
	}
	if u, ok := POSITIONAL[0].(Inner); !ok {
		return 22
	} else if v, vok := u.(Left); !vok || v != .a {
		return 23
	}
	return 0
}'

# An address-of brace literal defers through poly inference and group scoring.
build_and_run addr_brace_literal_inference 0 'package main
main :: proc() -> int {
	S :: struct {x, y: int}
	T :: struct {a: f32}
	proc_s :: proc(p: ^S) -> int { return p.y }
	proc_t :: proc(p: ^T) -> int { return int(p.a) }
	group :: proc{proc_s, proc_t}
	if group(&{a = 4}) != 4 { return 1 }
	poly :: proc(a: $E, p: ^E) -> E { return p^ }
	got := poly(S{}, &{5, 6})
	if got.x != 5 || got.y != 6 { return 2 }
	return 0
}'

# #soa columns promoted through `using` fields and parameters, #soa_split
# field sizes, and columns passed as slices.
build_and_run soa_using_columns_and_split_sizes 0 'package main
import "base:intrinsics"
P :: struct { x, y: f32 }
Holder :: struct { n: int, using ps: #soa[]P }
scale :: proc(using s: #soa[]P, k: f32) -> int {
	for &v in x { v *= k }
	return len(y)
}
sum :: proc(xs: []f32) -> f32 { t: f32; for x in xs { t += x }; return t }
Split_Vec :: struct { x, y, z: f32 }
Split_Particle :: struct {
	#soa_split pos: Split_Vec,
	vel: Split_Vec,
	#soa_split col: [4]u8,
	id: i64,
}
main :: proc() -> int {
	#assert(intrinsics.type_soa_field_sizes(#soa[]Split_Particle)^ == [9]int{4, 4, 4, 12, 1, 1, 1, 1, 8})
	d: #soa[dynamic]P
	defer delete(d)
	append(&d, P{1, 2}, P{3, 4})
	h := Holder{n = 1, ps = d[:]}
	if len(h.x) != 2 || h.y[1] != 4 { return 1 }
	if scale(d[:], 2) != 2 { return 2 }
	if d.x[1] != 6 { return 3 }
	if sum(d.y) != 6 { return 4 }
	return 0
}'

# Integral float constants are array lengths; grouped asm parameters share
# their declared type; abs() folds in constants and when conditions.
build_and_run float_array_lengths_asm_grouped_abs 0 'package main
Halved :: 6.0 / 2.0
add32 :: asm(a, b: u32) -> (r: u32) [a -> r] { add r, b }
main :: proc() -> int {
	if len([Halved]u8{}) != 3 { return 1 }
	if size_of([Halved]u32) != 12 { return 2 }
	if add32(40, 2) != 42 { return 3 }
	when abs(i32(-2147483647)) == 2147483647 { W :: 1 } else { W :: 0 }
	if W != 1 { return 4 }
	if abs(complex(3.0, -4.0)) != 5.0 { return 5 }
	return 0
}'

# A brace literal times a scalar takes the declared result type; type_is_*
# intrinsics resolve type_of(local) operands.
build_and_run binary_brace_scalar_and_type_is 0 'package main
import "base:intrinsics"
V2 :: [2]f32
main :: proc() -> int {
	s: f32 = 2
	u: V2 = {1, 2} * s
	if u != (V2{2, 4}) { return 1 }
	v := V2{1, 2}
	w := {1, 0} + v
	if w != (V2{2, 2}) { return 2 }
	a := #simd[?]i32{1, 2, 3, 4}
	if !intrinsics.type_is_simd_vector(type_of(a)) { return 3 }
	c := [?]i32{1, 2, 3}
	if !intrinsics.type_is_array(type_of(c)) { return 4 }
	return 0
}'

expect_reject when_false_branch_const "undeclared identifier" 'package main
C :: 1
when C == 0 {
	FIRST :: 1
} else {
}
main :: proc() {
	_ = FIRST
}'

# A polymorphic nested procedure's signature may name enclosing locals:
# type_of(n) and [size_of(n)]T resolve when the enclosing body reaches the
# declaration instead of at the flat signature pass.
build_and_run signature_scope_polymorphic 0 'package main
main :: proc() -> int {
	n: i32
	{
		make_array :: proc(x: $T, y: type_of(n)) -> (res: [size_of(n)]T) {
			for &r in res {
				r = x
			}
			_ = y
			return
		}
		a := make_array(f64(1.5), 2)
		b := make_array(u8(7), 2)
		if size_of(a) != 32 { return 1 }
		if size_of(b) != 4 { return 2 }
		if a[3] != 1.5 { return 3 }
		if b[3] != 7 { return 4 }
	}
	return 0
}'

# A nested template shadows a same-named file-level template even when the
# call name resolves to the outer one first.
build_and_run nested_template_shadowing 0 'package main
make_array :: proc($N: int, v: int) -> (r: [N]int) { return }
main :: proc() -> int {
	n: i32
	{
		make_array :: proc(x: $T, y: type_of(n)) -> (res: [size_of(n)]T) { return }
		a := make_array(f64(1.5), 2)
		if size_of(a) != 32 { return 1 }
	}
	return 0
}'

# Accessing a #soa_split field of an #soa value gives the #soa[] view of its
# columns.
build_and_run soa_split_field_view 0 'package main
Split :: struct { a, b: f32 }
Particle :: struct { #soa_split pos: Split, col: [4]u8 }
Nested :: struct { #soa_split p: Particle, w: f64 }
main :: proc() -> int {
	n: #soa[2]Nested
	n[1] = {p = {pos = {5, 6}, col = {1, 2, 3, 4}}, w = 1.5}
	v := n.p
	if typeid_of(type_of(v)) != typeid_of(#soa[]Particle) { return 1 }
	if v[1].pos != (Split{5, 6}) { return 2 }
	if v[1].col[2] != 3 { return 3 }
	v.pos[0].a = 7
	if n[0].p.pos.a != 7 { return 4 }
	pv := v.pos
	if typeid_of(type_of(pv)) != typeid_of(#soa[]Split) { return 5 }
	if pv[1].b != 6 { return 6 }
	return 0
}'

# A field promoted through a `using` POINTER field keeps its indirection:
# selection, implicit struct-to-field conversion and ^Struct upcasts.
build_and_run using_pointer_promotion 0 'package main
A :: struct { using b: ^B, x: int }
B :: struct { using d: D, y: int }
D :: struct { w: int }
take_d :: proc(d: D) -> int { return d.w }
main :: proc() -> int {
	b: B
	b.w = 5
	a: A
	a.b = &b
	if a.w != 5 { return 1 }
	if take_d(a) != 5 { return 2 }
	p := &a
	pd: ^D = p
	if pd.w != 5 { return 3 }
	return 0
}'

# min/max/clamp unify their argument types (constants convert to the other
# operand type); strings compare lexicographically.
build_and_run min_max_type_unification 0 'package main
main :: proc() -> int {
	a := min(1, 2.5)
	if a != 1.0 { return 1 }
	if typeid_of(type_of(a)) != f64 { return 2 }
	b := max(-2, f32(0.25), 1)
	if b != f32(1) { return 3 }
	c := clamp(3, 0.5, 2)
	if c != 2.0 { return 4 }
	s := min("b", "a")
	if s != "a" { return 5 }
	return 0
}'

# Constant conversions: scalar broadcast into an array, diagonal matrix, and a
# typed empty literal selecting its union variant.
build_and_run constant_conversions_aggregate 0 'package main
V :: [3]int
X :: V(1)
M :: matrix[2,2]f32
I :: M(1)
S :: struct { a: int }
U :: union { S }
CU: U : S{}
main :: proc() -> int {
	y := V{1, 1, 1}
	if X != y { return 1 }
	mi := M{1, 0, 0, 1}
	if I != mi { return 2 }
	_, ok := CU.(S)
	if !ok { return 3 }
	return 0
}'

# Booleans compare and switch by truthiness (any non-zero payload is true).
build_and_run bool_truthiness_compare 0 'package main
main :: proc() -> int {
	two: u8 = 2
	b := transmute(bool)two
	if !(b == true) { return 1 }
	if b != true { return 2 }
	arm := 2
	switch b {
	case true:  arm = 1
	case false: arm = 0
	}
	if arm != 1 { return 3 }
	c := transmute(bool)u8(1)
	if !(b == c) { return 4 }
	return 0
}'

# A boolean switch tag is stored at the type's real width (1 byte for bool)
# but was reloaded as a full 8-byte word to normalize it to 0/1: the
# uninitialized upper stack bytes made a `false` payload match `true`
# whenever a previous call had left something non-zero in that slot. This
# is the shape cbor.encode_into_bytes hit for a decoded `\xf4` (false).
build_and_run bool_switch_tag_load_width 0 'package main

import "core:fmt"

U :: union { i64, bool }

enc :: proc(v: U) -> int {
	switch x in v {
	case bool:
		switch x {
		case true:  return 1
		case false: return 0
		}
	case i64:
		return int(x)
	}
	return -1
}

main :: proc() -> int {
	a := enc(U(i64(0x100)))
	b := enc(U(false))
	fmt.println(a, b)
	return b
}'
build_and_run_ssa bool_switch_tag_load_width_ssa 0 'package main

import "core:fmt"

U :: union { i64, bool }

enc :: proc(v: U) -> int {
	switch x in v {
	case bool:
		switch x {
		case true:  return 1
		case false: return 0
		}
	case i64:
		return int(x)
	}
	return -1
}

main :: proc() -> int {
	a := enc(U(i64(0x100)))
	b := enc(U(false))
	fmt.println(a, b)
	return b
}'

# any(x) and cast(any)x box the value like a variable conversion.
build_and_run any_conversion_boxes_value 0 'package main
X :: 5
main :: proc() -> int {
	g := any(1)
	h := cast(any)X
	a := any(1.5)
	if a.id != typeid_of(f64) { return 1 }
	if h.id != typeid_of(int) { return 2 }
	if g.id != typeid_of(int) { return 3 }
	return 0
}'

# A global initialized from a typed constant carries the constant's runtime
# descriptors (string data) into the new global.
build_and_run global_from_typed_constant 0 'package main
S :: struct { name: string }
C: S : S{name = "x"}
g: S = C
main :: proc() -> int {
	if g.name != "x" { return 1 }
	return 0
}'

# A multi-value call argument of a variadic procedure fills the fixed
# parameters and spills into the variadic pack.
build_and_run multi_value_variadic_arg 0 'package main
f :: proc(args: ..any) -> int { return len(args) }
j :: proc() -> (string, int) { return "x", 0 }
main :: proc() -> int {
	if f(j()) != 2 { return 1 }
	return 0
}'

# A procedure taking ^Derived is assignable to a field taking ^Base when
# Derived reaches Base through a `using` field at offset 0.
build_and_run proc_param_covariance 0 'package main
Base :: struct { value: int }
Derived :: struct { using base: Base, extra: int }
impl :: proc(self: ^Derived) -> int { return self.value }
Iface :: struct { foo: proc(self: ^Base) -> int }
main :: proc() -> int {
	i: Iface
	i.foo = impl
	d: Derived
	d.value = 9
	if i.foo(&d.base) != 9 { return 1 }
	return 0
}'

# Globals initialize in dependency order, not source order (also through
# contextless procedures).
build_and_run global_init_dependency_order 0 'package main
init_a := init_b + 1
init_b := init_c * 2
init_c := init_f()
init_f :: proc "contextless" () -> int { return 3 }
init_v := init_p1()
init_p1 :: proc "contextless" () -> int { return init_p2() }
init_p2 :: proc "contextless" () -> int { return init_p3() }
init_p3 :: proc "contextless" () -> int { return init_w }
init_w := init_g()
init_g :: proc "contextless" () -> int { return 42 }
main :: proc() -> int {
	if init_a != 7 { return 1 }
	if init_b != 6 { return 2 }
	if init_c != 3 { return 3 }
	if init_v != 42 { return 4 }
	if init_w != 42 { return 5 }
	return 0
}'

# stdlib example: tests/src/bst.odin (tracking allocator-backed BST).
BST_SRC="$ROOT/tests/src/bst.odin"
if odinc_bin build "$BST_SRC" -o "$TMP/bst_example" >"$TMP/bst_build.out" 2>"$TMP/bst_build.err"; then
	set +e
	timeout 10 "$TMP/bst_example" >"$TMP/bst_run.out" 2>"$TMP/bst_run.err"
	bst_rc=$?
	set -e
	if [[ "$bst_rc" -eq 0 ]] &&
	   grep -q "Inorder: {}  1{}  2{}  3{}  5{}  8" "$TMP/bst_run.out" &&
	   grep -q "Search 3: true" "$TMP/bst_run.out" &&
	   grep -q "Search 9: false" "$TMP/bst_run.out" &&
	   grep -q "After delete 2: {}  1{}  3{}  5{}  8" "$TMP/bst_run.out" &&
	   grep -q "=== 4 allocations not freed: ===" "$TMP/bst_run.out"; then
		echo "ok   bst_example_runs"
		pass=$((pass + 1))
	else
		fail_echo "FAIL bst_example_runs: exit $bst_rc or output mismatch" >&2
		cat "$TMP/bst_run.out" >&2
		cat "$TMP/bst_run.err" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL bst_example_runs: compile failed" >&2
	cat "$TMP/bst_build.err" >&2
	fail=$((fail + 1))
fi


# Frontend check of the example must stay under 150 ms wall clock
# (baseline for the -o:minimal-built compiler binary).
best_check_ms=999999
bst_check_ok=1
for _ in 1 2 3; do
	check_t0=$(date +%s%N)
	if ! odinc_bin check "$BST_SRC" >"$TMP/bst_check.out" 2>"$TMP/bst_check.err"; then
		bst_check_ok=0
		break
	fi
	check_t1=$(date +%s%N)
	check_ms=$(( (check_t1 - check_t0) / 1000000 ))
	if (( check_ms < best_check_ms )); then
		best_check_ms=$check_ms
	fi
done
if (( bst_check_ok == 1 && best_check_ms < 150 )); then
	echo "ok   check_bst_under_150ms (${best_check_ms} ms)"
	pass=$((pass + 1))
else
	fail_echo "FAIL check_bst_under_150ms: failed or took ${best_check_ms} ms" >&2
	cat "$TMP/bst_check.err" >&2
	fail=$((fail + 1))
fi

# A nested asm template shadows a same-named file-private top-level proc;
# a prefix alone on an asm line applies to the next instruction.
build_and_run shadowed_nested_asm_templates 0 'package main
@(private="file")
fill :: proc(buf: []byte, seed: int) { buf[0] = 99 }
@(private="file")
big :: proc() -> int { return 1 }
main :: proc() -> int {
	fill :: asm(p: rawptr, v: u32, n: u64) [p = %rdi, v = %eax, n = %rcx] { cld; rep; stosd }
	big :: asm() -> (r: u64) { mov r, 0x1122334455667788; }
	buf: [6]u32
	fill(&buf[1], 0xA5A5_5A5A, 4)
	if buf != ([6]u32{0, 0xA5A5_5A5A, 0xA5A5_5A5A, 0xA5A5_5A5A, 0xA5A5_5A5A, 0}) { return 1 }
	if big() != 0x1122334455667788 { return 2 }
	return 0
}'

# A nested union type used as a conversion target and map key is the same
# type in both positions.
build_and_run nested_union_conversion_identity 0 'package main
main :: proc() -> int {
	BoneId :: distinct int
	VertexId :: distinct int
	Id :: union { BoneId, VertexId }
	m: map[Id]int
	defer delete(m)
	bone_1: BoneId = 69
	vertex_1: VertexId = 69
	m[bone_1] = 1
	m[vertex_1] = 2
	if !(Id(bone_1) in m) { return 1 }
	if m[Id(bone_1)] != 1 || m[Id(vertex_1)] != 2 { return 2 }
	x := Id(bone_1)
	if type_of(x) != Id { return 3 }
	return 0
}'

# Array-backed wide bit_sets: transmute round-trips and complement masks
# to the named elements.
build_and_run wide_bit_set_transmute_complement 0 'package main
E :: enum u8 { A, B, C, D, E, F, G, H }
Bsa_Arr :: bit_set[E; [4]u64]
main :: proc() -> int {
	if size_of(Bsa_Arr) != 32 { return 1 }
	a := transmute(Bsa_Arr)[4]u64{0b1_0000_0100, 1 << 63, 0, 0}
	if transmute([4]u64)a != ([4]u64{0b1_0000_0100, 1 << 63, 0, 0}) { return 2 }
	if transmute([4]u64)(~a) != ([4]u64{251, 0, 0, 0}) { return 3 }
	s := Bsa_Arr{.A, .C, .E}
	if transmute([4]u64)(~s) != ([4]u64{234, 0, 0, 0}) { return 4 }
	Gap_E :: enum u8 { A = 0, C = 2 }
	Gap :: bit_set[Gap_E; u8]
	g: Gap = {}
	if ~g != (Gap{.A, .C}) { return 5 }
	return 0
}'

# Array-backed wide bit_sets: MEMORY-class ABI (stack params, sret returns),
# per-lane binary ops, subset ordering, and card() through the generic path.
build_and_run wide_bit_set_ops_and_card 0 'package main
import "core:fmt"
E :: enum u8 { A, B, C, D, E, F, G, H }
BS :: bit_set[E; [4]u64]
ident :: proc(s: BS) -> BS { return s }
main :: proc() -> int {
	a := transmute(BS)[4]u64{0, 0, 0, 1 << 63}
	b := transmute(BS)[4]u64{0, 0, 0, 0}
	if a == b { return 1 }
	if ident(a) != a { return 2 }
	if transmute([4]u64)(a | b) != ([4]u64{0, 0, 0, 1 << 63}) { return 3 }
	if transmute([4]u64)(a &~ b) != ([4]u64{0, 0, 0, 1 << 63}) { return 4 }
	if !(b < a) || !(a > b) || (a <= b) { return 5 }
	s := BS{.A, .C, .E}
	if card(s) != 3 { return 6 }
	if card(~s) != 5 { return 7 }
	if card(a) != 1 { return 8 }
	s |= {.B}
	if transmute([4]u64)s != ([4]u64{0b10111, 0, 0, 0}) { return 9 }
	fmt.println("ok")
	return 0
}'

# Wide bit_set constants: a `::` constant, constant operators and a
# file-scope global initializer may all name elements above bit 127 when
# the backing type is wider than 128 bits (M8.127). Covers the 127/128
# boundary, complement masking to the valid range (backing wider than the
# element range), enum elements, and wide sets nested in constant
# structs/arrays.
build_and_run bit_set_wide_const 42 'package main
S :: bit_set[0..<256; [4]u64]
X :: S{127, 128, 200, 255}
Y :: X | S{1}
Z :: ~X
A :: S{200, 1}
B :: S{200}
C1 :: B <= A
C2 :: A == S{200, 1}
C3 :: 200 in A
g: S = X
h: S : {200, 3}
St :: struct { s: S }
W :: St{S{200}}
Arr :: [2]S{S{200}, S{3}}
Small :: bit_set[0..<10; [4]u64]
SX :: Small{9}
SY :: ~SX
E :: enum { EA = 0, EB = 127, EC = 128, ED = 200, EE = 255 }
ES :: bit_set[E; [4]u64]
EX :: ES{.EC, .ED}
EY :: ~EX
main :: proc() -> int {
	if size_of(S) != 32 { return 1 }
	if !(127 in X) || !(128 in X) || !(200 in X) || !(255 in X) { return 2 }
	if 126 in X || 254 in X { return 3 }
	if !(200 in g) || !(127 in g) { return 4 }
	if !(200 in h) || !(3 in h) || (128 in h) { return 5 }
	if !(1 in Y) || !(200 in Y) { return 6 }
	if 200 in Z || 255 in Z || !(0 in Z) || !(254 in Z) { return 7 }
	if !C1 || !C2 || !C3 { return 8 }
	if !(200 in W.s) || (0 in W.s) { return 9 }
	if !(200 in Arr[0]) || !(3 in Arr[1]) { return 10 }
	if !(9 in SX) || (9 in SY) || !(0 in SY) || !(8 in SY) { return 11 }
	if SY != (Small{0, 1, 2, 3, 4, 5, 6, 7, 8}) { return 12 }
	if !(E.EC in EX) || !(E.ED in EX) || (E.EA in EX) { return 13 }
	if EY != (ES{.EA, .EB, .EE}) { return 14 }
	x := X
	if !(200 in x) { return 15 }
	return 42
}'

build_and_run_ssa bit_set_wide_const_ssa 42 'package main
S :: bit_set[0..<256; [4]u64]
X :: S{200, 127}
g: S = X
main :: proc() -> int {
	if !(200 in g) || !(127 in g) { return 1 }
	switch X {
	case S{200, 127}:
		return 42
	case:
		return 2
	}
}'

# Wide bit sets whose storage is not a multiple of 8 bytes (17/20/23-byte
# sets): comparisons, algebra, complement and compound assignment must not
# read or write past the tail chunk; switch dispatches on the full backing
# bytes (pair and memory-class sets alike) and nested aggregates compare
# the set bytes, not the storage address. Both backends must agree.
build_and_run bit_set_wide_tail 42 'package main
S17 :: bit_set[0..<136; [17]u8]
S20 :: bit_set[0..<160; [20]u8]
S23 :: bit_set[0..<184; [23]u8]
S12 :: bit_set[0..<96; [12]u8]
S48 :: bit_set[0..<349; [6]u64]
WF :: struct { s: S17, f: f32 }
GUARD :: struct { s: S17, g: u8, h: u8 }
pick17 :: proc(s: S17) -> int {
	switch s {
	case {}: return 10
	case {1, 130}: return 20
	case: return 30
	}
}
pick12 :: proc(s: S12) -> int {
	switch s {
	case {}: return 10
	case {1, 95}: return 20
	case: return 30
	}
}
pick48 :: proc(s: S48) -> int {
	switch s {
	case {}: return 10
	case {1, 348}: return 20
	case: return 30
	}
}
main :: proc() -> int {
	if size_of(S17) != 17 || size_of(S20) != 20 || size_of(S23) != 23 || size_of(S48) != 48 { return 1 }
	s := S17{1, 130}
	t := S17{1, 130}
	u := S17{1}
	if s != t { return 2 }
	if s == u { return 3 }
	if !(u <= s) { return 4 }
	if s <= u { return 5 }
	if !(u < s) || u > s { return 6 }
	if !(s >= t) || s > t || s < t { return 7 }
	if (s | u) != s { return 8 }
	if (s & u) != u { return 9 }
	if (s - u) != (S17{130}) { return 10 }
	if (s &~ u) != (S17{130}) { return 11 }
	if (s ~ u) != (S17{130}) { return 12 }
	c := ~S17{}
	if !(0 in c) || !(135 in c) || (1 not_in c) { return 13 }
	x20 := S20{1, 159}
	x20b := S20{1, 159}
	y20 := S20{1}
	if x20 != x20b || x20 <= y20 { return 14 }
	if !(y20 <= x20) { return 15 }
	z23 := S23{1, 183}
	w23 := S23{183}
	x23b := S23{1, 183}
	if z23 != x23b { return 160 }
	if z23 == w23 { return 161 }
	if !(w23 <= z23) { return 16 }
	if pick17(S17{}) != 10 { return 17 }
	if pick17(S17{1, 130}) != 20 { return 18 }
	if pick17(S17{1}) != 30 { return 19 }
	if pick17(S17{130}) != 30 { return 20 }
	if pick12(S12{}) != 10 { return 21 }
	if pick12(S12{1, 95}) != 20 { return 22 }
	if pick12(S12{1}) != 30 { return 23 }
	if pick12(S12{95}) != 30 { return 24 }
	if pick48(S48{1, 348}) != 20 { return 25 }
	if pick48(S48{1}) != 30 { return 26 }
	w1 := WF{S17{1, 130}, 1.5}
	w2 := WF{S17{1, 130}, 1.5}
	w3 := WF{S17{1}, 1.5}
	if w1 != w2 { return 27 }
	if w1 == w3 { return 28 }
	a1 := [2]S17{S17{1, 130}, S17{5}}
	a2 := [2]S17{S17{1, 130}, S17{5}}
	a3 := [2]S17{S17{1, 130}, S17{6}}
	if a1 != a2 { return 29 }
	if a1 == a3 { return 30 }
	u1: union { S17, int } = S17{1, 130}
	u2: union { S17, int } = S17{1, 130}
	u3: union { S17, int } = S17{1}
	if u1 != u2 { return 31 }
	if u1 == u3 { return 32 }
	v1 := [2]S48{S48{1, 348}, S48{5}}
	v2 := [2]S48{S48{1, 348}, S48{5}}
	if v1 != v2 { return 33 }
	g := GUARD{S17{1, 130}, 0xAB, 0xCD}
	g.s &~= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 34 }
	if g.s != (S17{1}) { return 35 }
	g.s |= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 36 }
	if g.s != (S17{1, 130}) { return 37 }
	return 42
}'

build_and_run_ssa bit_set_wide_tail_ssa 42 'package main
S17 :: bit_set[0..<136; [17]u8]
S20 :: bit_set[0..<160; [20]u8]
S23 :: bit_set[0..<184; [23]u8]
S12 :: bit_set[0..<96; [12]u8]
S48 :: bit_set[0..<349; [6]u64]
WF :: struct { s: S17, f: f32 }
GUARD :: struct { s: S17, g: u8, h: u8 }
pick17 :: proc(s: S17) -> int {
	switch s {
	case {}: return 10
	case {1, 130}: return 20
	case: return 30
	}
}
pick12 :: proc(s: S12) -> int {
	switch s {
	case {}: return 10
	case {1, 95}: return 20
	case: return 30
	}
}
pick48 :: proc(s: S48) -> int {
	switch s {
	case {}: return 10
	case {1, 348}: return 20
	case: return 30
	}
}
main :: proc() -> int {
	if size_of(S17) != 17 || size_of(S20) != 20 || size_of(S23) != 23 || size_of(S48) != 48 { return 1 }
	s := S17{1, 130}
	t := S17{1, 130}
	u := S17{1}
	if s != t { return 2 }
	if s == u { return 3 }
	if !(u <= s) { return 4 }
	if s <= u { return 5 }
	if !(u < s) || u > s { return 6 }
	if !(s >= t) || s > t || s < t { return 7 }
	if (s | u) != s { return 8 }
	if (s & u) != u { return 9 }
	if (s - u) != (S17{130}) { return 10 }
	if (s &~ u) != (S17{130}) { return 11 }
	if (s ~ u) != (S17{130}) { return 12 }
	c := ~S17{}
	if !(0 in c) || !(135 in c) || (1 not_in c) { return 13 }
	x20 := S20{1, 159}
	x20b := S20{1, 159}
	y20 := S20{1}
	if x20 != x20b || x20 <= y20 { return 14 }
	if !(y20 <= x20) { return 15 }
	z23 := S23{1, 183}
	w23 := S23{183}
	x23b := S23{1, 183}
	if z23 != x23b { return 160 }
	if z23 == w23 { return 161 }
	if !(w23 <= z23) { return 16 }
	if pick17(S17{}) != 10 { return 17 }
	if pick17(S17{1, 130}) != 20 { return 18 }
	if pick17(S17{1}) != 30 { return 19 }
	if pick17(S17{130}) != 30 { return 20 }
	if pick12(S12{}) != 10 { return 21 }
	if pick12(S12{1, 95}) != 20 { return 22 }
	if pick12(S12{1}) != 30 { return 23 }
	if pick12(S12{95}) != 30 { return 24 }
	if pick48(S48{1, 348}) != 20 { return 25 }
	if pick48(S48{1}) != 30 { return 26 }
	w1 := WF{S17{1, 130}, 1.5}
	w2 := WF{S17{1, 130}, 1.5}
	w3 := WF{S17{1}, 1.5}
	if w1 != w2 { return 27 }
	if w1 == w3 { return 28 }
	a1 := [2]S17{S17{1, 130}, S17{5}}
	a2 := [2]S17{S17{1, 130}, S17{5}}
	a3 := [2]S17{S17{1, 130}, S17{6}}
	if a1 != a2 { return 29 }
	if a1 == a3 { return 30 }
	u1: union { S17, int } = S17{1, 130}
	u2: union { S17, int } = S17{1, 130}
	u3: union { S17, int } = S17{1}
	if u1 != u2 { return 31 }
	if u1 == u3 { return 32 }
	v1 := [2]S48{S48{1, 348}, S48{5}}
	v2 := [2]S48{S48{1, 348}, S48{5}}
	if v1 != v2 { return 33 }
	g := GUARD{S17{1, 130}, 0xAB, 0xCD}
	g.s &~= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 34 }
	if g.s != (S17{1}) { return 35 }
	g.s |= S17{130}
	if g.g != 0xAB || g.h != 0xCD { return 36 }
	if g.s != (S17{1, 130}) { return 37 }
	return 42
}'

expect_reject bit_set_wide_const_oob "bit_set element is out of range" 'package main
S :: bit_set[0..<256; [4]u64]
X :: S{256}
main :: proc() {}
'

expect_reject bit_set_enum_wide_no_backing "more than 128 bits" 'package main
E :: enum { A = 0, B = 200 }
S :: bit_set[E]
main :: proc() {}
'

# An untyped brace literal with no bit_set type in context is rejected
# ("Missing type in compound literal"), not defaulted to bit_set[0..=63]
# with out-of-range elements dropped. Typed forms and sibling-operand
# inference (either side) keep working, wide elements included.
expect_reject bit_set_untyped_const_missing_type "Missing type in compound literal" 'package main
X :: {200}
main :: proc() {}
'

expect_reject bit_set_untyped_empty_const_missing_type "Missing type in compound literal" 'package main
X :: {}
main :: proc() {}
'

expect_reject bit_set_untyped_local_missing_type "Missing type in compound literal" 'package main
main :: proc() { x := {1, 2}; _ = x }
'

build_and_run bit_set_sibling_inference_wide 42 'package main
S :: bit_set[0..<256; [4]u64]
X :: S{1} | {200}
Y :: {200} | S{1}
Z :: {200} <= S{200, 1}
main :: proc() -> int {
	x: S = {200}
	if !(200 in X) || !(200 in Y) || !Z || !(200 in x) { return 1 }
	if !(200 in ({200} | S{1})) || !(200 in (S{1} | {200})) { return 2 }
	return 42
}'

# SSE template operands (bound float/#simd parameters and results marshal
# through XMM/YMM registers): scalar typed-memory forms, packed movaps/addps,
# pxor zeroing, pinsrb/pextrb, and a VEX vaddps on a 256-bit vector.
build_and_run asm_simd_template_sse_vex 42 'package main
load32 :: asm(p: ^f32) -> (r: f32) { movss r, [p]:f32 }
addps4 :: asm(a, b: #simd[4]f32) -> (r: #simd[4]f32) { movaps r, a; addps r, b }
zero4 :: asm(a: #simd[4]f32) -> (r: #simd[4]f32) { pxor r, r }
insert_byte :: asm(v: #simd[16]u8, b: u8) -> (r: #simd[16]u8) { movdqa r, v; pinsrb r, b, 3 }
extract_byte :: asm(v: #simd[16]u8) -> (r: u8) { pextrb r, v, 3 }
@(enable_target_feature="avx")
addv :: asm(a, b: #simd[8]f32) -> (r: #simd[8]f32) { vaddps r, a, b }
@(enable_target_feature="avx")
main :: proc() -> int {
	f: f32 = 3.5
	if load32(&f) != 3.5 { return 1 }
	a := #simd[4]f32{1, 2, 3, 4}
	b := #simd[4]f32{0.5, 1, 1.5, 2}
	if transmute([4]f32)addps4(a, b) != ([4]f32{1.5, 3, 4.5, 6}) { return 2 }
	if transmute([4]f32)zero4(a) != ([4]f32{}) { return 3 }
	v := insert_byte(#simd[16]u8{}, 0xC3)
	if extract_byte(v) != 0xC3 { return 4 }
	c := #simd[8]f32{1, 2, 3, 4, 5, 6, 7, 8}
	if transmute([8]f32)addv(c, 0.5) != ([8]f32{1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, 8.5}) { return 5 }
	return 42
}'

# x87 template forms with typed memory widths and stack-op mnemonics.
build_and_run asm_x87_template_memory 42 'package main
round32 :: asm(p: ^f32) { fld [p]:f32; fstp [p]:f32 }
add64 :: asm(p: ^f64, q: ^f64) { fld [p]:f64; fadd [q]:f64; fstp [p]:f64 }
round16 :: asm(p: ^i16) { fild [p]:i16; fistp [p]:i16 }
sub :: asm(p: ^f64, q: ^f64) { fld [p]:f64; fld [q]:f64; fsubp; fstp [p]:f64 }
subr :: asm(p: ^f64, q: ^f64) { fld [p]:f64; fld [q]:f64; fsubrp; fstp [p]:f64 }
div :: asm(p: ^f64, q: ^f64) { fld [p]:f64; fld [q]:f64; fdivp; fstp [p]:f64 }
divr :: asm(p: ^f64, q: ^f64) { fld [p]:f64; fld [q]:f64; fdivrp; fstp [p]:f64 }
main :: proc() -> int {
	f := [2]f32{1.5, 7}
	round32(&f[0])
	if f != ([2]f32{1.5, 7}) { return 1 }
	a, b := 2.25, 0.5
	add64(&a, &b)
	if a != 2.75 { return 2 }
	n := [2]i16{-1234, 99}
	round16(&n[0])
	if n != ([2]i16{-1234, 99}) { return 3 }
	x, y := 10.0, 4.0
	sub(&x, &y)
	if x != 6 { return 4 }
	x = 10
	subr(&x, &y)
	if x != -6 { return 5 }
	x = 10
	div(&x, &y)
	if x != 2.5 { return 6 }
	x = 10
	divr(&x, &y)
	if x != 0.4 { return 7 }
	return 42
}'

# Asm call targets: file-private procedures by name, package-qualified
# foreign targets (PLT), and indirect calls through register/memory/pointer.
build_and_run asm_call_targets_private_and_foreign 42 'package main
import "core:c/libc"
@(private="file")
add_c :: proc "c" (a, b: u64) -> u64 { return a + b }
@(private="file")
add_by_name :: asm(a, b: u64) -> (r: u64) [a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] { call add_c }
@(private="file")
strlen_by_package :: asm(s: cstring) -> (r: uint) [s = %rdi, r = %rax, #volatile, #align_stack] { call libc.strlen }
@(private="file")
add_through_register :: asm(f: rawptr, a, b: u64) -> (r: u64) [f = %r11, a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] { call %r11 }
@(private="file")
add_through_memory :: asm(f: ^rawptr, a, b: u64) -> (r: u64) [a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] { call [f]:u64 }
@(private="file")
add_through_pointer :: asm(f: rawptr, a, b: u64) -> (r: u64) [f = %r11, a = %rdi, b = %rsi, r = %rax, #volatile, #align_stack] { call f }
main :: proc() -> int {
	f := rawptr(add_c)
	if add_by_name(40, 2) != 42 { return 1 }
	if strlen_by_package("hellope") != 7 { return 2 }
	if add_through_register(f, 40, 2) != 42 { return 3 }
	if add_through_memory(&f, 40, 2) != 42 { return 4 }
	if add_through_pointer(f, 40, 2) != 42 { return 5 }
	return 42
}'

# Asm memory operands with RIP-relative labels, displacements, and negated
# index terms ([p - n + disp] has no SIB form and goes through a scratch).
build_and_run asm_mem_disp_negative_index 42 'package main
table :: asm(i: u64) -> (r: u32) [t: u64] { lea t, [.tbl]; mov r, [t + i*4]:u32; jmp .out; .tbl: #byte 1, 0, 0, 0, 2, 0, 0, 0, 3, 0, 0, 0; .out: }
data :: asm() -> (r: u64) { mov r, [.d + 2]:u64; jmp .o; .d: #byte 1, 2, 3, 4, 5, 6, 7, 8, 9, 10; .o: }
at_offset :: asm(p: [^]u64, $n: int) -> (r: u64) { mov r, [p + n] }
below :: asm(p: [^]u64, $n: int) -> (r: u64) { mov r, [p - n + 24] }
below_rt :: asm(p: [^]u64, n: u64) -> (r: u64) { mov r, [p - n*8 + 32] }
adc_rt :: asm(p: [^]u64, n: u64) -> (r: u64) { clc; mov r, 0; adc r, [p - n*8 + 32] }
main :: proc() -> int {
	if table(2) != 3 { return 1 }
	if data() != 0x0A09080706050403 { return 2 }
	a := [4]u64{1, 2, 3, 4}
	if at_offset(raw_data(a[:]), 16) != 3 { return 3 }
	if below(raw_data(a[:]), 8) != 3 { return 4 }
	// A runtime index: the negation goes through a scratch register. The
	// adc also proves the rewrite leaves the flags alone: clc must survive
	// (a `neg` of the non-zero index would set CF and yield 4).
	if below_rt(raw_data(a[:]), 2) != 3 { return 5 }
	if adc_rt(raw_data(a[:]), 2) != 3 { return 6 }
	return 42
}'

# An undeclared callee inside a polymorphic call argument keeps its own
# diagnostic (candidate-trial rollback must not swallow it).
expect_reject asm_poly_arg_undeclared "undeclared procedure 'nosuch_proc'" 'package main
import "core:testing"
main :: proc() { testing.expect_value(nil, nosuch_proc(2), u64(42)) }'

# Constant pointer into a global at an element offset, and a pointer global
# copying another pointer global's value (not its address).
build_and_run global_pointer_value_and_element_deref 42 'package main
VALUES := [3]int{10, 20, 30}
PTR := &VALUES[1]
E := PTR^
Point :: struct { x, y: int }
P0 := Point{1, 2}
P_ptr := &P0
G := P_ptr
main :: proc() -> int {
	if E != 20 { return 1 }
	if G != &P0 { return 2 }
	return 42
}'

# Global initializers that call a procedure mutating a global are dynamic
# (the const interpreter must not fold them into a shadowed local).
build_and_run global_init_mutating_call_dynamic 42 'package main
counter: int
next :: proc "contextless" () -> int { counter += 1; return counter }
A := next()
B := next()
C := A + 10*B
D := next() + 0*C
main :: proc() -> int {
	if A != 1 || B != 2 { return 1 }
	if C != 21 { return 2 }
	if D != 3 { return 3 }
	if counter != 3 { return 4 }
	return 42
}'

# Direct calls to an @(disabled) procedure are dropped, but its value can be
# taken and called indirectly.
build_and_run disabled_proc_call_dropped 42 'package main
@(disabled=true)
disabled_proc :: proc(n: ^int) { n^ += 1 }
main :: proc() -> int {
	n := 0
	disabled_proc(&n)
	if n != 0 { return 1 }
	p := disabled_proc
	p(&n)
	if n != 1 { return 2 }
	return 42
}'

# intrinsics.procedure_of of a polymorphic call: the specialized procedure is a
# concrete value usable through type_of.
build_and_run procedure_of_specialized 42 'package main
import "base:intrinsics"
double :: proc(x: $T) -> T { return x * 2 }
double_int :: intrinsics.procedure_of(double(int(0)))
Holder :: struct { f: type_of(double_int) }
main :: proc() -> int {
	h := Holder{double_int}
	if h.f(4) != 8 { return 1 }
	if double_int(4) != 8 { return 2 }
	return 42
}'

# intrinsics.concatenate: arrays concatenate into one array of the shared
# element type (zero-filled to each array length), slices keep their type.
build_and_run intrinsics_concatenate 42 'package main
import "base:intrinsics"
ARR :: [2]u8{}
X :: intrinsics.concatenate(ARR, [1]u8{1}, [2]u8{}, [3]u8{5, 4, 3})
main :: proc() -> int {
	arr :: intrinsics.concatenate(ARR, [1]u8{1})
	if arr != ([3]u8{0, 0, 1}) { return 1 }
	if X != ([8]u8{0, 0, 1, 0, 0, 5, 4, 3}) { return 2 }
	s := intrinsics.concatenate([]u8{}, []u8{1}, []u8{2, 3})
	if len(s) != 3 || s[0] != 1 || s[2] != 3 { return 3 }
	nested := intrinsics.concatenate(intrinsics.concatenate([0]u8{}, [1]u8{1}), [1]u8{2})
	if nested != ([2]u8{1, 2}) { return 4 }
	return 42
}'

# --- atomic-analysis attributes ------------------------------------------
# @(futex=...), @(futex_parameter=...), @(synchronizes=...) and
# @(synchronizes_shared=...) are validated like the official checker. They do
# not affect code generation.

# The valid uses, mirroring core:sync (a futex parameter may be a pointer to a
# distinct integer type, and the futex word may be named rather than first).
build_and_run atomic_attrs_ok 42 'package main

Futex :: distinct u32

@(futex=.Wait)
futex_wait :: proc(f: ^Futex, expected: u32) -> bool {
	return u32(f^) == expected
}

@(futex=.Wake)
futex_signal :: proc(f: ^Futex) {
	f^ += 1
}

@(futex=.Wait, futex_parameter="word")
named_wait :: proc(timeout: int, word: ^u32) -> bool {
	return timeout > 0 && word^ == 0
}

@(synchronizes=.Acquire)
lock :: proc(m: ^u32) { m^ += 1 }

@(synchronizes_shared=.Release)
shared_unlock :: proc(m: ^u32) { m^ -= 1 }

main :: proc() -> int {
	f: Futex
	if !futex_wait(&f, 0) { return 1 }
	futex_signal(&f)
	if f != 1 { return 2 }
	w: u32
	if !named_wait(1, &w) { return 3 }
	m: u32
	lock(&m)
	shared_unlock(&m)
	if m != 0 { return 4 }
	return 42
}'

expect_reject atomic_futex_bad_value "Expected a constant of type 'intrinsics.Futex_Operation'" 'package main

@(futex="wait") wait :: proc(w: ^u32) {}

main :: proc() {}'

expect_reject atomic_futex_no_value "Expected a constant of type 'intrinsics.Futex_Operation'" 'package main

@(futex) wait :: proc(w: ^u32) {}

main :: proc() {}'

expect_reject atomic_futex_param_not_pointer "must take a pointer to an integer" 'package main

@(futex=.Wait) wait :: proc(word: u32) {}

main :: proc() {}'

expect_reject atomic_futex_param_unknown "which is not a parameter of" 'package main

@(futex=.Wake, futex_parameter="nope") wake :: proc(word: ^u32) {}

main :: proc() {}'

expect_reject atomic_futex_parameter_alone "can only be used with @(futex)" 'package main

@(futex_parameter="word") wait :: proc(word: ^u32) {}

main :: proc() {}'

expect_reject atomic_synchronizes_bad_value "Expected a constant of type 'intrinsics.Atomic_Memory_Order'" 'package main

@(synchronizes) acquire :: proc(m: ^u32) {}

main :: proc() {}'

expect_reject atomic_synchronizes_relaxed "cannot be '.Relaxed', which synchronizes nothing" 'package main

@(synchronizes=.Relaxed) acquire :: proc(m: ^u32) {}

main :: proc() {}'

expect_reject atomic_synchronizes_both "cannot both be used" 'package main

@(synchronizes=.Acquire, synchronizes_shared=.Acquire) both :: proc(m: ^u32) {}

main :: proc() {}'

# Atomic pointer arguments: alignment, #packed storage and @(rodata) writes.
build_and_run atomic_ptr_ok 42 'package main

import "base:intrinsics"

@(rodata) table: [4]u32 = {1, 2, 3, 4}
counter: u32

main :: proc() -> int {
	if intrinsics.atomic_load(&table[0]) != 1 { return 1 }
	intrinsics.atomic_store(&counter, 5)
	if intrinsics.atomic_load(&counter) != 5 { return 2 }
	@(static) @(rodata) k: u32 = 7
	if intrinsics.atomic_load(&k) != 7 { return 3 }
	return 42
}'

expect_reject atomic_rodata_store "'read_only' is @(rodata), which faults when written" 'package main

import "base:intrinsics"

@(rodata) read_only: u32 = 1

main :: proc() {
	intrinsics.atomic_store(&read_only, 2)
}'

expect_reject atomic_misaligned_load "may be misaligned for 'atomic_load' of 'u64'" 'package main

import "base:intrinsics"

narrow: u32

main :: proc() {
	_ = intrinsics.atomic_load((^u64)(&narrow))
}'

expect_reject atomic_packed_field "as it is within a #packed struct" 'package main

import "base:intrinsics"

P :: struct #packed {
	a: u8,
	b: u64,
}
p: P

main :: proc() {
	_ = intrinsics.atomic_load(&p.b)
}'

expect_reject atomic_rodata_local "Only global or @(static) variables can have @(rodata) applied" 'package main

main :: proc() {
	@(rodata) x: int
	_ = x
}'

expect_reject atomic_rodata_parameter "'rodata' does not have any parameters" 'package main

@(rodata=1) g: u32 = 1

main :: proc() {}'

expect_reject atomic_duplicate_attr "Previous declaration of" 'package main

@(futex=.Wait, futex=.Wake) wait :: proc(w: ^u32) {}

main :: proc() {}'
# Range over an #soa element (`a[1]`): the element is a value, not an address, so a plain value loop must not dereference it.
build_and_run soa_element_range 42 'package main

main :: proc() -> int {
	a, _ := make(#soa[dynamic][4]int, 2)
	defer delete(a)
	a[0] = {1, 2, 3, 4}
	a[1] = {5, 6, 7, 8}
	sum := 0
	for v, i in a[1] {
		sum += v * (i + 1)
	}
	if sum != 5*1 + 6*2 + 7*3 + 8*4 { return 1 }
	return 42
}'

# A bit_field keeps its bit-packed size when the program also has #soa types: the aggregate size fixpoint must skip bit_fields (their fields carry bit offsets, not byte offsets).
build_and_run bit_field_size_with_soa 42 'package main

P :: struct { x, y: f32 }

main :: proc() -> int {
	s, _ := make(#soa[dynamic]P, 1)
	defer delete(s)
	s[0] = {1, 2}
	BF :: bit_field u32 { a: bool | 1, b: bool | 1, f: u32 | 30 }
	x := u32(0xDEAD_BEEF)
	v := transmute(BF)x
	if size_of(BF) != 4 { return 1 }
	if transmute(u32)v != x { return 2 }
	if v.a != true || v.f != (x >> 2) { return 3 }
	return 42
}'

# An array length written as fractional float arithmetic (`1.5 + 1.5`) folds to its integral value.
build_and_run array_len_float_arithmetic 42 'package main

main :: proc() -> int {
	Summed :: 1.5 + 1.5
	if len([Summed]u8{}) != 3 { return 1 }
	Scaled :: 1.5 * 2
	if size_of([Scaled]u32) != 12 { return 2 }
	Diff :: 5.5 - 2.5
	if len([Diff]u16{}) != 3 { return 3 }
	return 42
}'

# A `$N: int` bound does not consume a typed value of another integer type (`u8(7)`): the call resolves to the nested generic instead.
build_and_run poly_int_bound_typed_argument 42 'package main

make_array :: #force_no_inline proc($N: int, v: int) -> (r: [N]int) {
	for &e, i in r {
		e = v + i
	}
	return
}

main :: proc() -> int {
	if make_array(8, 3)[0] != 3 { return 1 }
	n: i32
	{
		make_array :: proc(x: $T, y: type_of(n)) -> (res: [size_of(n)]T) {
			for &r in res {
				r = x
			}
			_ = y
			return
		}
		b := make_array(u8(7), 2)
		if len(b) != 4 || b[3] != 7 { return 2 }
	}
	return 42
}'

# Procedure-group call with a constant argument: the member taking a `$` parameter wins over the runtime one, and the consumed type argument belongs to the winning candidate.
build_and_run proc_group_type_and_value_parameter 42 'package main

main :: proc() -> int {
	{
		proc_type  :: proc($T: typeid) -> int { return 1 }
		proc_value :: proc(x: $T)      -> int { return 2 }
		group :: proc{proc_type, proc_value}

		if group(int) != 1 { return 1 }
		if group(7) != 2 { return 2 }
	}
	return 42
}'

# An implicit selector range bound takes its enum from the other bound (`for e in E.A ..= .C`), even with another enum of the same member names in scope.
build_and_run range_bound_selector_sibling 42 'package main

Other :: enum { A, B, C }

main :: proc() -> int {
	E :: enum { A, B, C }
	seen := 0
	for e in E.A ..= .C {
		if e != E(seen) { return 1 }
		seen += 1
	}
	if seen != 3 { return 2 }
	n := 0
	for _ in .A ..< E.C {
		n += 1
	}
	if n != 2 { return 3 }
	return 42
}'

# `c_va_arg` of f16 reads the promoted double and narrows it; the label of its done block is bound so the emitter's fixup resolves.
build_and_run c_vararg_f16 42 'package main
import "base:intrinsics"
import "core:c"

read_h :: proc "c" (#c_vararg args: ..any) -> f16 {
	list: c.va_list
	intrinsics.c_va_start(&list, args)
	defer intrinsics.c_va_end(&list)
	return intrinsics.c_va_arg(&list, f16)
}

read_d :: proc "c" (#c_vararg args: ..any) -> f64 {
	list: c.va_list
	intrinsics.c_va_start(&list, args)
	defer intrinsics.c_va_end(&list)
	return intrinsics.c_va_arg(&list, f64)
}

main :: proc() -> int {
	if read_h(f16(-1.5)) != -1.5 { return 1 }
	if read_d(f16(-1.5)) != -1.5 { return 2 }
	if read_h(f32(2.25)) != f16(2.25) { return 3 }
	return 42
}'

# min(T) / -1 and %% -1 wrap instead of trapping in idiv; unsigned %% is plain %.
build_and_run signed_div_mod_exceptions 42 'package main

no_fold :: #force_no_inline proc(v: $T) -> T { return v }

main :: proc() -> int {
	check :: proc($T: typeid) -> int {
		x, y := no_fold(min(T)), no_fold(T(-1))
		if x / y != min(T) { return 1 }
		if x % y != 0 { return 2 }
		if x / -1 != min(T) { return 3 }
		if x %% y != 0 { return 4 }
		return 0
	}
	if r := check(i8); r != 0 { return 10 + r }
	if r := check(i16); r != 0 { return 20 + r }
	if r := check(i32); r != 0 { return 30 + r }
	if r := check(i64); r != 0 { return 40 + r }

	// unsigned %% is plain %
	if no_fold(max(u64)) %% no_fold(u64(1)) != 0 { return 5 }
	if no_fold(u64(1)) %% no_fold(max(u64)) != 1 { return 6 }
	if no_fold(u64(1)) %% no_fold(u64(1) << 63) != 1 { return 7 }
	return 42
}'

# A map target of a multi-assignment gets a real cell (a missing key is inserted) and the right-hand side is copied before the targets are written.
build_and_run multi_assign_map_target 42 'package main

Large :: struct {
	values: [32]u32,
	tag:    u8,
}

large :: proc(tag: u8) -> (l: Large) {
	for &v, i in l.values {
		v = u32(tag)*1000 + u32(i)
	}
	l.tag = tag
	return
}

large_tagged :: proc(l: Large) -> u8 {
	for v, i in l.values {
		if v != u32(l.tag)*1000 + u32(i) {
			return 0
		}
	}
	return l.tag
}

large_bump :: proc(l: ^Large) -> Large {
	l.tag += 100
	return l^
}

main :: proc() -> int {
	m := make(map[int]Large)
	defer delete(m)
	b := large(5)
	m[0], _ = b, large_bump(&b)
	if large_tagged(m[0]) != 5 { return 1 }
	if b.tag != 105 { return 2 }

	n := make(map[int]int)
	defer delete(n)
	x := 6
	n[0], _ = x, x + 100
	if n[0] != 6 { return 3 }
	return 42
}'

# A multi-assignment #soa element target spans several leaf columns: the value
# is staged in a gather temp and the columns are written back after the store.
build_and_run multi_assign_soa_target 42 'package main

Large :: struct {
	values: [32]u32,
	tag:    u8,
}

large :: proc(tag: u8) -> (l: Large) {
	for &v, i in l.values {
		v = u32(tag)*1000 + u32(i)
	}
	l.tag = tag
	return
}

large_tagged :: proc(l: Large) -> u8 {
	for v, i in l.values {
		if v != u32(l.tag)*1000 + u32(i) {
			return 0
		}
	}
	return l.tag
}

main :: proc() -> int {
	s: #soa[2]Large
	s[0], s[1] = large(14), large(15)
	s[0], s[1] = s[1], s[0]
	if large_tagged(s[0]) != 15 { return 1 }
	if large_tagged(s[1]) != 14 { return 2 }
	return 42
}'


# A multi-assignment copies its right-hand side first: an `any` target boxes the snapshot, not the source variable.
build_and_run multi_assign_any_target 42 'package main

Large :: struct {
	values: [32]u32,
	tag:    u8,
}

large_tagged :: proc(l: Large) -> u8 { return l.tag }

main :: proc() -> int {
	a := Large{tag = 1}
	b := Large{tag = 2}
	v: any
	v, a = a, b
	a, b = b, a
	c := Large{tag = 3}
	a, b, c = c, a, b
	if (^Large)(v.data).tag != 1 { return 1 }
	if large_tagged(a) != 3 { return 2 }
	if large_tagged(b) != 2 { return 3 }
	if large_tagged(c) != 2 { return 4 }
	return 42
}'

# @(deferred_out_by_ptr) runs the release procedure with a pointer to the staged result, for sret and register-returned aggregates alike.
build_and_run deferred_out_by_ptr 42 'package main

Big :: struct { a, b, c, d: int, tag: u8 }

released: [4]int
released_count: int

release :: proc(v: ^Big) {
	released[released_count] = v.a
	released_count += 1
}

@(deferred_out_by_ptr=release)
acquire :: #force_no_inline proc(n: int) -> Big {
	return {a = n}
}

main :: proc() -> int {
	released_count = 0
	{
		y := acquire(2)
		y.a = 200
	}
	if released_count != 1 { return 1 }
	if released[0] != 2 { return 2 }
	return 42
}'

# simd_select selects whole lanes: a b32 mask lane has only its low byte set, so a per-byte selection would mix the two operands.
build_and_run simd_select_bool_mask 42 'package main
import "base:intrinsics"

main :: proc() -> int {
	mask: #simd[4]i32 = {7, 0, -1, 0}
	x:    #simd[4]i32 = {1, 2, 3, 4}
	y:    #simd[4]i32 = {5, 6, 7, 8}
	if transmute([4]i32)intrinsics.simd_select(mask, x, y) != ([4]i32{1, 6, 3, 8}) { return 1 }

	bmask: #simd[4]b32 = {false, true, true, false}
	fx:    #simd[4]f32 = {1.5, 2.5, 3.5, 4.5}
	fy:    #simd[4]f32 = {-1, -2, -3, -4}
	if transmute([4]f32)intrinsics.simd_select(bmask, fx, fy) != ([4]f32{-1, 2.5, 3.5, -4}) { return 2 }
	return 42
}'

# Lane-wise signed %% sign-extends each lane, wraps min/-1 and only floors signed remainders; unsigned %% is plain %.
build_and_run mod_vec_lanes 42 'package main

floor_mod :: proc(a, b: i32) -> i32 {
	r := a % b
	if r != 0 && (r < 0) != (b < 0) {
		r += b
	}
	return r
}

main :: proc() -> int {
	x := [4]i32{max(i32) - 1, -7, 7, 126}
	y := [4]i32{max(i32), 3, -3, 127}
	r := x %% y
	for i in 0 ..< 4 {
		if r[i] != floor_mod(x[i], y[i]) { return 1 + i }
	}
	// unsigned %% is plain %: no floor adjustment
	if max(u64) %% u64(1) != 0 { return 10 }
	if u64(1) %% max(u64) != 1 { return 11 }
	if u64(1) %% (u64(1) << 63) != 1 { return 12 }
	return 42
}'

# string16/cstring16 map keys hash the UTF-16 code units (len*2 bytes) and compare whole code units.
build_and_run map_string16_keys 42 'package main

main :: proc() -> int {
	a: string16 = "abcd"
	b: string16 = "abXY"
	m: map[string16]int
	defer delete(m)
	m[a] = 1
	m[b] = 2
	if m[a] != 1 || m[b] != 2 { return 1 }
	if len(m) != 2 { return 2 }

	mc: map[cstring16]int
	defer delete(mc)
	c: cstring16 = "abcd"
	d: cstring16 = "abXY"
	mc[c] = 1
	mc[d] = 2
	if len(mc) != 2 { return 3 }
	if mc[c] != 1 || mc[d] != 2 { return 4 }

	// hashing covers the UTF-16 code units: the two keys differ
	if m[a] == m[b] && a != b { return 5 }
	return 42
}'

# simd_neg lowers to the unary negation; simd.sqrt keeps the vector type and takes the per-lane square root.
build_and_run simd_neg_and_sqrt_type 42 'package main
import "core:simd"

main :: proc() -> int {
	v: simd.i32x4 = {-1, 2, -3, 4}
	n := simd.neg(v)
	if transmute([4]i32)n != ([4]i32{1, -2, 3, -4}) { return 1 }
	f: simd.f32x4 = {1.0, 4.0, 9.0, 4.0}
	s := simd.sqrt(f)
	want := simd.f32x4{1.0, 2.0, 3.0, 2.0}
	if s != want { return 2 }
	if type_of(s) != simd.f32x4 { return 3 }
	return 42
}'

# @(rodata) storage is in a read-only image and statically initialized.
build_and_run atomic_rodata_init 42 'package main

import "base:intrinsics"

get7 :: proc() -> int { return 7 }
counter: u32 = 7

@(rodata) msg: string = "hello"
@(rodata) pc: ^u32 = &counter
@(rodata) fp: proc() -> int = get7
@(rodata) arr: [4]u32 = {1, 2, 3, 4}
@(rodata) sl: []u32 = arr[:]

main :: proc() -> int {
	if msg != "hello" { return 1 }
	if pc^ != 7 { return 2 }
	if fp() != 7 { return 3 }
	if len(sl) != 4 || sl[2] != 3 { return 4 }
	if intrinsics.atomic_load(&arr[0]) != 1 { return 5 }
	return 42
}'

# A runtime write to @(rodata) faults: in the static image and in the
# dynamically linked one (libc pulls in the dynamic linker path).
build_and_run atomic_rodata_write_faults 139 'package main

@(rodata) x: u32 = 1

main :: proc() {
	p := (^u32)(&x)
	p^ = 2
}'

build_and_run atomic_rodata_write_faults_dynamic 139 'package main

import "core:fmt"

@(rodata) x: u32 = 1

main :: proc() {
	fmt.println("before")
	p := (^u32)(&x)
	p^ = 2
}'

expect_reject atomic_rodata_dynamic_init "must have constant initialization" 'package main

@(rodata) m: map[string]int = {"a" = 1}

main :: proc() {}'

expect_reject atomic_invalid_type "Only an integer, floating-point, boolean, or pointer" 'package main

import "base:intrinsics"

main :: proc() {
	c: complex64
	_ = intrinsics.atomic_load(&c)
}'

expect_reject atomic_invalid_bitset_type "Only an integer, floating-point, boolean, or pointer" 'package main

import "base:intrinsics"

B :: bit_set[0..<128; [2]u64]

main :: proc() {
	b: B
	_ = intrinsics.atomic_load(&b)
}'

# A direct assignment to a @(rodata) variable is rejected like the oracle; a
# write through a pointer (or to a field) still compiles and faults instead.
expect_reject rodata_assign "Assignment to variable 'x' marked as @(rodata) is not allowed" 'package main

@(rodata) x: u32 = 1

main :: proc() {
	x = 2
}'

expect_reject rodata_assign_index "Assignment to variable 't' marked as @(rodata) is not allowed" 'package main

@(rodata) t: [4]u32 = {1, 2, 3, 4}

main :: proc() {
	t[0] = 9
}'

expect_reject rodata_static_local_assign "Assignment to variable 'k' marked as @(rodata) is not allowed" 'package main

main :: proc() {
	@(static) @(rodata) k: u32 = 7
	k = 3
	_ = k
}'

build_and_run rodata_field_write_faults 139 'package main

S :: struct { a: u32, b: u32 }

@(rodata) s: S = {1, 2}

main :: proc() {
	p := &s.a
	p^ = 9
}'

# A generic type's `where` clause is evaluated per instantiation: a false one
# is an error, a true one instantiates normally.
expect_reject generic_struct_where_false "'where' clause evaluated to false" 'package main

A :: struct($N: int) where N > 0 {
	items: [N]int,
}

main :: proc() {
	a: A(0)
	_ = a
}'

# `#simple` promises a struct's bytes (padding included) are its identity:
# equality and hashing compare raw memory, float fields compare by bits, and
# the map key hasher follows. Values pinned against the official compiler.
build_and_run_output simple_attr 0 $'eq-dirty: false
ne-dirty: true
padded|33bbe4adeb36e59c
padded-dirty|6996939ee86faccb
float-nan-simple: true
float-nan-plain: false
float-zero-simple: false
float-zero-plain: true
complex-field|7fab4b7e3cfb695a
map-dirty-key: false 0 10
ti-simple-padded: true
ti-simple-float: true
ti-simple-plain-float: false
reflect-simple-flag: false
intr-simple: true true false' 'package main

import "core:fmt"
import "core:reflect"
import "base:intrinsics"

Padded :: struct #simple { a: u8, b: u32 }
Floats :: struct #simple { x: i32, y: f32 }
Complex_Field :: struct #simple { x: i32, c: complex64 }
Plain_Float :: struct { x: i32, y: f32 }

show :: proc(name: string, ptr: ^$T) {
	h := intrinsics.type_hasher_proc(T)
	fmt.printf("%s|%016x\n", name, u64(h(rawptr(ptr), 7)))
}

main :: proc() {
	p := Padded{a = 1, b = 2}
	raw: [size_of(Padded)]u8
	raw[0] = 1
	raw[4] = 2
	raw[1] = 0xAA
	q := transmute(Padded)raw
	fmt.println("eq-dirty:", p == q)
	fmt.println("ne-dirty:", p != q)
	show("padded", &p)
	show("padded-dirty", &q)

	f := Floats{x = 1, y = transmute(f32)u32(0x7fc0_0000)}
	g := Floats{x = 1, y = transmute(f32)u32(0x7fc0_0000)}
	fmt.println("float-nan-simple:", f == g)
	pf := Plain_Float{1, transmute(f32)u32(0x7fc0_0000)}
	pg := Plain_Float{1, transmute(f32)u32(0x7fc0_0000)}
	fmt.println("float-nan-plain:", pf == pg)
	fmt.println("float-zero-simple:", Floats{0, 0.0} == Floats{0, -0.0})
	fmt.println("float-zero-plain:", Plain_Float{0, 0.0} == Plain_Float{0, -0.0})

	c := Complex_Field{x = 3, c = 1.5 + 2.5i}
	show("complex-field", &c)

	m: map[Padded]int
	defer delete(m)
	m[p] = 10
	_, ok := m[q]
	fmt.println("map-dirty-key:", ok, m[q], m[p])

	fmt.println("ti-simple-padded:", .Simple_Compare in type_info_of(Padded).type_flags)
	fmt.println("ti-simple-float:", .Simple_Compare in type_info_of(Floats).type_flags)
	fmt.println("ti-simple-plain-float:", .Simple_Compare in type_info_of(Plain_Float).type_flags)
	base := reflect.type_info_base(type_info_of(Padded))
	st := base.variant.(^reflect.Type_Info_Struct)
	fmt.println("reflect-simple-flag:", .simple in st.flags)
	fmt.println("intr-simple:", intrinsics.type_is_simple_compare(Padded), intrinsics.type_is_simple_compare(Complex_Field), intrinsics.type_is_simple_compare(Plain_Float))
}'

build_and_run_ssa simple_attr_ssa 0 'package main

import "core:fmt"
import "core:reflect"
import "base:intrinsics"

Padded :: struct #simple { a: u8, b: u32 }
Floats :: struct #simple { x: i32, y: f32 }
Complex_Field :: struct #simple { x: i32, c: complex64 }
Plain_Float :: struct { x: i32, y: f32 }

show :: proc(name: string, ptr: ^$T) {
	h := intrinsics.type_hasher_proc(T)
	fmt.printf("%s|%016x\n", name, u64(h(rawptr(ptr), 7)))
}

main :: proc() {
	p := Padded{a = 1, b = 2}
	raw: [size_of(Padded)]u8
	raw[0] = 1
	raw[4] = 2
	raw[1] = 0xAA
	q := transmute(Padded)raw
	fmt.println("eq-dirty:", p == q)
	fmt.println("ne-dirty:", p != q)
	show("padded", &p)
	show("padded-dirty", &q)

	f := Floats{x = 1, y = transmute(f32)u32(0x7fc0_0000)}
	g := Floats{x = 1, y = transmute(f32)u32(0x7fc0_0000)}
	fmt.println("float-nan-simple:", f == g)
	pf := Plain_Float{1, transmute(f32)u32(0x7fc0_0000)}
	pg := Plain_Float{1, transmute(f32)u32(0x7fc0_0000)}
	fmt.println("float-nan-plain:", pf == pg)
	fmt.println("float-zero-simple:", Floats{0, 0.0} == Floats{0, -0.0})
	fmt.println("float-zero-plain:", Plain_Float{0, 0.0} == Plain_Float{0, -0.0})

	c := Complex_Field{x = 3, c = 1.5 + 2.5i}
	show("complex-field", &c)

	m: map[Padded]int
	defer delete(m)
	m[p] = 10
	_, ok := m[q]
	fmt.println("map-dirty-key:", ok, m[q], m[p])

	fmt.println("ti-simple-padded:", .Simple_Compare in type_info_of(Padded).type_flags)
	fmt.println("ti-simple-float:", .Simple_Compare in type_info_of(Floats).type_flags)
	fmt.println("ti-simple-plain-float:", .Simple_Compare in type_info_of(Plain_Float).type_flags)
	base := reflect.type_info_base(type_info_of(Padded))
	st := base.variant.(^reflect.Type_Info_Struct)
	fmt.println("reflect-simple-flag:", .simple in st.flags)
	fmt.println("intr-simple:", intrinsics.type_is_simple_compare(Padded), intrinsics.type_is_simple_compare(Complex_Field), intrinsics.type_is_simple_compare(Plain_Float))
}'

expect_reject simple_attr_bad_field "'struct #simple' requires all fields to be at least 'nearly simple compare'" 'package main

Bad :: struct #simple { s: string, x: i32 }

main :: proc() {
	b: Bad
	b.x = 3
}'

flush_e2e_jobs

build_and_run generic_struct_where_true 0 'package main

import "core:os"

A :: struct($N: int) where N > 0 {
	items: [N]int,
}

main :: proc() {
	a: A(3)
	if len(a.items) != 3 { os.exit(1) }
}'

# IEEE ordered comparison of a NaN constant is false for <, <=, > and >= (the
# exact comparison has no rational for a NaN and the f64 fallback would answer
# "equal").
build_and_run constant_nan_ordered_comparison 0 'package main

main :: proc() -> int {
	NaN  :: f64(0h7fff_0000_0000_0000)
	NaN2 :: f64(0h7fff_0000_0000_0001)
	if NaN <  NaN  { return 1 }
	if NaN <= NaN  { return 2 }
	if NaN >  NaN  { return 3 }
	if NaN >= NaN  { return 4 }
	if NaN <= NaN2 { return 5 }
	if NaN >= NaN2 { return 6 }
	if NaN == NaN  { return 7 }
	if !(NaN != NaN) { return 8 }
	return 0
}'

# A load intrinsic (unaligned_load, volatile_load, non_temporal_load) produces
# a value, not a place: boxing it into `any` must copy the loaded value, so a
# later write through the source pointer does not change what the `any` sees.
build_and_run any_load_intrinsic_copies 0 'package main

import "base:intrinsics"

Pair :: struct { a, b: u32 }

read_pair :: #force_no_inline proc(p: ^Pair, x: any) -> Pair {
	p.a = 99
	return (^Pair)(x.data)^
}

via_unaligned :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.unaligned_load(p)) }
via_volatile :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.volatile_load(p)) }
via_non_temporal :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.non_temporal_load(p)) }

main :: proc() -> int {
	expected := Pair{1, 2}
	pair := Pair{1, 2}
	if via_unaligned(&pair) != expected { return 1 }
	pair = {1, 2}
	if via_volatile(&pair) != expected { return 2 }
	pair = {1, 2}
	if via_non_temporal(&pair) != expected { return 3 }
	return 0
}'

# Same check through the SSA backend: a memory-class load result is blitted
# into a fresh temporary before it is boxed.
build_and_run_ssa any_load_intrinsic_copies_ssa 0 'package main

import "base:intrinsics"

Pair :: struct { a, b: u32 }

read_pair :: #force_no_inline proc(p: ^Pair, x: any) -> Pair {
	p.a = 99
	return (^Pair)(x.data)^
}

via_unaligned :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.unaligned_load(p)) }
via_volatile :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.volatile_load(p)) }
via_non_temporal :: #force_no_inline proc(p: ^Pair) -> Pair { return read_pair(p, intrinsics.non_temporal_load(p)) }

main :: proc() -> int {
	expected := Pair{1, 2}
	pair := Pair{1, 2}
	if via_unaligned(&pair) != expected { return 1 }
	pair = {1, 2}
	if via_volatile(&pair) != expected { return 2 }
	pair = {1, 2}
	if via_non_temporal(&pair) != expected { return 3 }
	return 0
}'

# Direct emitter: intrinsics.unaligned_store of a 16-byte i128/u128 pair
# value staged only the low word (RAX) into the temp before the byte copy,
# dropping the high word (RDX) -- the high half stored garbage/zero instead
# of the value (found by the SSA Unaligned_Store work, M8.158 follow-up;
# complex128 was unaffected because it takes the aggregate copy path).
# Covers u128/i128 at offsets 0/1/8, a computed negative i128, and a
# complex128 pair.
build_and_run unaligned_store_pair_int128 42 'package main

import "base:intrinsics"

U128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: u128 = transmute(u128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^u128)(base), v)
	if off > 0 && buf[off - 1] != 0xEE { return 1 }
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 2 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	if buf[off + 16] != 0xEE { return 40 }
	return 42
}

I128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: i128 = transmute(i128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^i128)(base), v)
	if off > 0 && buf[off - 1] != 0xEE { return 1 }
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 2 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	if buf[off + 16] != 0xEE { return 40 }
	// A computed runtime value: -12345 has low word 0xFFFFFFFFFFFFCFC7
	// and an all-ones high word.
	intrinsics.unaligned_store((^i128)(rawptr(uintptr(base) + 17)), i128(-12345))
	got := transmute([2]u64)(intrinsics.unaligned_load((^i128)(rawptr(uintptr(base) + 17))))
	if got[0] != 0xFFFFFFFFFFFFCFC7 { return 50 }
	if got[1] != 0xFFFFFFFFFFFFFFFF { return 51 }
	return 42
}

C128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: complex128 = transmute(complex128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^complex128)(base), v)
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 1 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	return 42
}

main :: proc() -> int {
	if U128_Probe(0, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 1 }
	if U128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 2 }
	if U128_Probe(8, 0x8000000000000001, 0x00000000000000FF) != 42 { return 3 }
	if I128_Probe(0, 0x8000000000000001, 0xFFFFFFFFFFFFFFFF) != 42 { return 4 }
	if I128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 5 }
	if I128_Probe(8, 0xFFFFFFFFFFFFCFC7, 0xFFFFFFFFFFFFFFFF) != 42 { return 6 }
	if C128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 7 }
	if C128_Probe(8, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 8 }
	return 42
}'

# Same pair-width stores through the SSA backend (already correct there).
build_and_run_ssa unaligned_store_pair_int128_ssa 42 'package main

import "base:intrinsics"

U128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: u128 = transmute(u128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^u128)(base), v)
	if off > 0 && buf[off - 1] != 0xEE { return 1 }
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 2 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	if buf[off + 16] != 0xEE { return 40 }
	return 42
}

I128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: i128 = transmute(i128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^i128)(base), v)
	if off > 0 && buf[off - 1] != 0xEE { return 1 }
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 2 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	if buf[off + 16] != 0xEE { return 40 }
	intrinsics.unaligned_store((^i128)(rawptr(uintptr(base) + 17)), i128(-12345))
	got := transmute([2]u64)(intrinsics.unaligned_load((^i128)(rawptr(uintptr(base) + 17))))
	if got[0] != 0xFFFFFFFFFFFFCFC7 { return 50 }
	if got[1] != 0xFFFFFFFFFFFFFFFF { return 51 }
	return 42
}

C128_Probe :: #force_no_inline proc(off: int, lo: u64, hi: u64) -> int {
	buf: [64]u8
	for i in 0 ..< len(buf) { buf[i] = 0xEE }
	v: complex128 = transmute(complex128)([2]u64{lo, hi})
	base := rawptr(uintptr(&buf[0]) + uintptr(off))
	intrinsics.unaligned_store((^complex128)(base), v)
	for j in 0 ..< 8 {
		if buf[off + j] != u8(lo >> uint(8 * j)) { return 1 + j }
		if buf[off + 8 + j] != u8(hi >> uint(8 * j)) { return 10 + j }
	}
	return 42
}

main :: proc() -> int {
	if U128_Probe(0, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 1 }
	if U128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 2 }
	if U128_Probe(8, 0x8000000000000001, 0x00000000000000FF) != 42 { return 3 }
	if I128_Probe(0, 0x8000000000000001, 0xFFFFFFFFFFFFFFFF) != 42 { return 4 }
	if I128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 5 }
	if I128_Probe(8, 0xFFFFFFFFFFFFCFC7, 0xFFFFFFFFFFFFFFFF) != 42 { return 6 }
	if C128_Probe(1, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 7 }
	if C128_Probe(8, 0x0123456789ABCDEF, 0xFEDCBA9876543210) != 42 { return 8 }
	return 42
}'

# Direct emitter: typed loads of BE bit sets returned byte-swapped bits
# (found by the M8.162 SSA endian probes, which asserted stored bytes only:
# membership indexed the BE memory image little-endianly, 1-word register
# parameters landed host-order in BE slots, 16-byte stack arguments keyed
# the swap off the bit set's own zero endian flag, and pair binary-op
# results came back swapped). Stored bytes were already correct.
# Covers 1/2/4/8/16-byte backings (1-byte has no BE form), distinct sets,
# locals/globals/struct fields, hand-built BE bytes via pointer load,
# register and stack parameter passage, returns, binary ops stored to
# variables, and LE controls. Expected results verified against the
# reference compiler.
build_and_run be_bitset_load 42 'package main

Letters :: enum {A,B,C,D,E,F,G,H,I,J,K,L,M,N,O,P,Q,R,S,T,U,V,W,X,Y,Z}
Small :: enum {A,B,C,D,E,F,G,H}

BS1 :: bit_set[Small; u8]
BS2BE :: bit_set[Small; u16be]
BS4BE :: bit_set[Letters; u32be]
BS8BE :: bit_set[Letters; u64be]
BS16BE :: bit_set[Letters; u128be]
BS4LE :: bit_set[Letters; u32le]
BS16LE :: bit_set[Letters; u128le]
DBS4 :: distinct bit_set[Letters; u32be]
DBS16 :: distinct bit_set[Letters; u128be]

Holder :: struct { bs: BS4BE, n: u32 }
g4: BS4BE = {.A, .Z}
g16: BS16BE = {.A, .Z}
g_holder: Holder = {bs = {.A, .Z}, n = 7}

scan4 :: proc(bs: BS4BE) -> bool { return .A in bs && .Z in bs && .B not_in bs && bs == BS4BE{.A, .Z} }
scan16 :: proc(bs: BS16BE) -> bool { return .A in bs && .Z in bs && bs == BS16BE{.A, .Z} }
scanD4 :: proc(bs: DBS4) -> bool { return .A in bs && .Z in bs }
scanD16 :: proc(bs: DBS16) -> bool { return .A in bs && .Z in bs }
get4 :: proc() -> BS4BE { return {.A, .Z} }
get16 :: proc() -> BS16BE { return {.A, .Z} }

// Nine integer params first so the bit-set parameter passes on the stack.
stacky4 :: proc(a,b,c,d,e,f,g,h,i: u64, bs: BS4BE) -> bool {
	return a+b+c+d+e+f+g+h+i == 45 && scan4(bs)
}
stacky16 :: proc(a,b,c,d,e,f,g,h,i: u64, bs: BS16BE) -> bool {
	return a+b+c+d+e+f+g+h+i == 45 && scan16(bs)
}

main :: proc() -> int {
	a1: BS1 = {.A, .F}
	if .A not_in a1 || .F not_in a1 || .B in a1 { return 1 }
	a2: BS2BE = {.A, .F}
	if .A not_in a2 || .F not_in a2 || .B in a2 { return 2 }
	raw2 := transmute(^[2]u8)(&a2)
	if raw2[0] != 0 || raw2[1] != 0x21 { return 3 }
	a4: BS4BE = {.A, .Z}
	if .A not_in a4 || .Z not_in a4 || .B in a4 { return 4 }
	a8: BS8BE = {.A, .Z}
	if .A not_in a8 || .Z not_in a8 { return 5 }
	a16: BS16BE = {.A, .Z}
	if .A not_in a16 || .Z not_in a16 { return 6 }
	d4: DBS4 = {.A, .Z}
	if .A not_in d4 || .Z not_in d4 { return 7 }
	d16: DBS16 = {.A, .Z}
	if .A not_in d16 || .Z not_in d16 { return 8 }
	// Hand-built BE bytes: bits {A=0, Z=25} as u32be 02 00 00 01.
	buf4: [4]u8 = {0x02, 0x00, 0x00, 0x01}
	p4 := (^BS4BE)(&buf4[0])^
	if .A not_in p4 || .Z not_in p4 || .B in p4 { return 9 }
	buf8: [8]u8 = {0,0,0,0,2,0,0,1}
	p8 := (^BS8BE)(&buf8[0])^
	if .A not_in p8 || .Z not_in p8 { return 10 }
	buf16: [16]u8
	buf16[12] = 2
	buf16[15] = 1
	p16 := (^BS16BE)(&buf16[0])^
	if .A not_in p16 || .Z not_in p16 { return 11 }
	pd4 := (^DBS4)(&buf4[0])^
	if .A not_in pd4 || .Z not_in pd4 { return 12 }
	pd16 := (^DBS16)(&buf16[0])^
	if .A not_in pd16 || .Z not_in pd16 { return 13 }
	// Globals and a struct-field global.
	if .A not_in g4 || .Z not_in g4 { return 14 }
	if .A not_in g16 || .Z not_in g16 { return 15 }
	if .A not_in g_holder.bs || .Z not_in g_holder.bs || g_holder.n != 7 { return 16 }
	h: Holder = {bs = {.A, .Z}, n = 7}
	if .A not_in h.bs || .Z not_in h.bs { return 17 }
	// Binary-op results stored to variables, with raw BE bytes.
	u16: BS16BE = {.A} | {.Z}
	if .A not_in u16 || .Z not_in u16 || .B in u16 { return 18 }
	raw16 := transmute(^[16]u8)(&u16)
	if raw16[0] != 0 || raw16[12] != 2 || raw16[15] != 1 { return 19 }
	i16: BS16BE = {.A, .Z} & {.Z}
	if .A in i16 || .Z not_in i16 { return 20 }
	u4: BS4BE = {.A} | {.Z}
	raw4 := transmute(^[4]u8)(&u4)
	if raw4[0] != 2 || raw4[1] != 0 || raw4[2] != 0 || raw4[3] != 1 { return 21 }
	c4 := ~u4
	if .A in c4 || .B not_in c4 { return 22 }
	// Parameter and return boundaries (register and stack).
	if !scan4(a4) || !scanD4(d4) || !scan16(a16) || !scanD16(d16) { return 23 }
	if !scan4(get4()) || !scan16(get16()) { return 24 }
	if !stacky4(1,2,3,4,5,6,7,8,9, {.A, .Z}) { return 25 }
	if !stacky16(1,2,3,4,5,6,7,8,9, {.A, .Z}) { return 26 }
	r4 := get4()
	if .A not_in r4 || .Z not_in r4 { return 27 }
	r16 := get16()
	if .A not_in r16 || .Z not_in r16 { return 28 }
	// LE controls.
	l4: BS4LE = {.A, .Z}
	if .A not_in l4 || .Z not_in l4 { return 29 }
	l16: BS16LE = {.A, .Z}
	if .A not_in l16 || .Z not_in l16 { return 30 }
	bufle: [4]u8 = {1, 0, 0, 2}
	ple := (^BS4LE)(&bufle[0])^
	if .A not_in ple || .Z not_in ple { return 31 }
	// Transmute from a runtime BE int value.
	v: u32 = 0x02000001
	t4 := transmute(BS4BE)(u32be(v))
	if .A not_in t4 || .Z not_in t4 { return 32 }
	return 42
}'

# type_table[0] is the invalid type: a zeroed Type_Info with no variant, which
# __type_info_of returns for unknown ids.
build_and_run type_table_zero_variant_nil 0 'package main

import "base:runtime"

main :: proc() -> int {
	unknown := runtime.__type_info_of(transmute(typeid)u64(0x0123_4567_89ab_cdef))
	if unknown != runtime.type_table[0] { return 1 }
	if unknown.variant != nil { return 2 }
	return 0
}'

# Type ids in the emitted image are canonical, so a different type table
# layout (extra registered types) must produce the same bytes.
type_id_shift_stable

flush_e2e_jobs
# An anonymous procedure literal may not declare polymorphic parameters
# (the reference checker rejects it, even when the literal is immediately
# called): only a named declaration is a specialization template.
expect_reject poly_proc_literal_unspecialized "Unspecialized polymorphic procedure literal" 'package main

main :: proc() {
	res := (proc($T: typeid, x: T) -> T {
		return x
	})(int, 42)
	_ = res
}'

# A procedure literal that only uses an enclosing procedure's polymorphic
# parameter is not itself polymorphic: it is checked per instantiation.
build_and_run poly_proc_literal_enclosing_param 0 'package main

import "core:os"

outer :: proc($T: typeid, v: T) -> T {
	f := proc(x: T) -> T { return x }
	return f(v)
}

main :: proc() {
	if outer(int, 7) != 7 { os.exit(1) }
	if outer(f64, 1.5) != 1.5 { os.exit(1) }
}'

# A named nested declaration with polymorphic parameters is a template and
# may be specialized by calls.
build_and_run poly_named_nested_proc_specialized 0 'package main

import "core:os"

main :: proc() {
	f :: proc($T: typeid, x: T) -> T { return x }
	if f(int, 4) != 4 { os.exit(1) }
	if f(string, "a") != "a" { os.exit(1) }
}'

# A second written `$T` in the same procedure declaration redeclares the
# polymorphic parameter (the reference rejects it); a bare reference `T` is
# not a declaration and stays legal.
expect_reject poly_param_redeclared "Redeclaration of 'T' in this scope" 'package main

f :: proc(x: $T, y: $T) {}

main :: proc() {}'

expect_reject poly_param_redeclared_named "Redeclaration of 'T' in this scope" 'package main

f :: proc($T: typeid, x: $T) {}

main :: proc() {}'

expect_reject poly_param_redeclared_array_len "Redeclaration of 'N' in this scope" 'package main

f :: proc(x: [$N]int, y: [$N]int) {}

main :: proc() {}'

expect_reject poly_param_redeclared_struct "Redeclaration of 'T' in this scope" 'package main

S :: struct($T: typeid, $T: typeid) { x: T }

main :: proc() {}'

expect_reject poly_param_redeclared_nested_instantiated "Redeclaration of 'U' in this scope" 'package main

outer :: proc($T: typeid) {
	f :: proc($U: typeid, $U: typeid) {}
}

main :: proc() { outer(int) }'

build_and_run poly_param_bare_reference_valid 0 'package main

import "core:os"

f :: proc(x: $T, y: T) -> T { return y }

main :: proc() {
	if f(int(1), 7) != 7 { os.exit(1) }
	if f(string("a"), "b") != "b" { os.exit(1) }
}'

# A procedure *type* cannot declare polymorphic parameters with `$T` (only a
# named procedure declaration or a generic type parameter list can).
expect_reject proc_type_alias_dollar_param "is not a type" 'package main

F :: proc(x: $T) -> $T

main :: proc() {}'

expect_reject proc_type_distinct_dollar_param "is not a type" 'package main

D :: distinct proc(x: $T) -> $T

main :: proc() {}'

expect_reject proc_type_alias_nested_dollar_param "is not a type" 'package main

F :: proc(cb: proc(x: $T) -> T)

main :: proc() {}'

expect_reject proc_type_alias_unknown_type "NoSuchType" 'package main

F :: proc(x: NoSuchType) -> NoSuchType

main :: proc() {}'

build_and_run proc_type_alias_declared_poly_valid 0 'package main

F :: proc($T: typeid, x: T) -> T

main :: proc() {}'

# A procedure literal cannot declare its own polymorphic parameters; a written
# `$T` in its signature is not a type. A literal merely using an enclosing
# procedure's bare `T` stays valid (poly_proc_literal_enclosing_param above).
expect_reject proc_literal_dollar_param_type "is not a type" 'package main

main :: proc() {
	f := proc(x: $T) -> T { return x }
	_ = f
}'

# Inside an uninstantiated generic procedure the nested literal is not checked
# yet; instantiating the enclosing procedure reports the error.
build_and_run proc_literal_in_generic_uninstantiated 0 'package main

outer :: proc($T: typeid, x: T) {
	f := proc(y: T) -> $T { return y }
	_ = f
}

main :: proc() {}'

expect_reject proc_literal_in_generic_dollar_return "is not a type" 'package main

outer :: proc($T: typeid, x: T) {
	f := proc(y: T) -> $T { return y }
	_ = f
}

main :: proc() { outer(int, 1) }'

expect_reject proc_literal_in_generic_dollar_param "is not a type" 'package main

outer :: proc($T: typeid, x: T) {
	f := proc(y: $T) -> T { return y }
	_ = f
}

main :: proc() { outer(int, 1) }'

build_and_run proc_literal_in_generic_bare_types 0 'package main

import "core:os"

outer :: proc($T: typeid, x: T) {
	f := proc(y: T) -> T { return y }
	if f(x) != x { os.exit(1) }
}

main :: proc() { outer(int, 5) }'

expect_reject nested_named_proc_dollar_return "Undeclared polymorphic parameter" 'package main

main :: proc() {
	inner :: proc(y: int) -> $T { return y }
	_ = inner
}'

# A generic struct instantiation rejects a written `$T` in its fields or
# `where` clause, and a false `where` clause using size_of is evaluated.
expect_reject generic_struct_where_dollar "is not a type" 'package main

S :: struct($T: typeid) where size_of($T) > 0 { x: T }

main :: proc() { _ = S(int){1} }'

expect_reject generic_struct_where_false_sizeof "'where' clause evaluated to false" 'package main

S :: struct($T: typeid) where size_of(T) > 100 { x: T }

main :: proc() { _ = S(int){1} }'

expect_reject generic_struct_field_dollar "is not a type" 'package main

S :: struct($T: typeid) { x: $T }

main :: proc() { _ = S(int){1} }'

expect_reject generic_union_where_dollar "is not a type" 'package main

U :: union($T: typeid) where size_of($T) > 0 { T }

main :: proc() { _ = U(int)(1) }'

build_and_run generic_struct_where_sizeof_valid 0 'package main

import "core:os"

S :: struct($T: typeid) where size_of(T) > 0 { x: T }

main :: proc() {
	s := S(int){42}
	if s.x != 42 { os.exit(1) }
}'

build_and_run generic_struct_where_dollar_uninstantiated 0 'package main

S :: struct($T: typeid) where size_of($T) > 0 { x: T }

main :: proc() {}'

# A default argument expression cannot use `$T` and cannot reference another
# parameter; generic-typed defaults using bare T stay valid.
expect_reject default_arg_dollar_type "is not a type" 'package main

f :: proc($T: typeid, x: T = $T) {}

main :: proc() {}'

expect_reject default_arg_dollar_proc_type "is not a type" 'package main

f :: proc($T: typeid, p: proc() -> T = $T) {}

main :: proc() {}'

expect_reject default_arg_sizeof_dollar "is not a type" 'package main

f :: proc($T: typeid, x: int = size_of($T)) {}

main :: proc() {}'

expect_reject default_arg_param_reference "Default parameter cannot be another parameter" 'package main

f :: proc($T: typeid, y: T, x: T = y) {}

main :: proc() {}'

expect_reject default_arg_param_reference_plain "Default parameter cannot be another parameter" 'package main

f :: proc(a: int, b: int = a) {}

main :: proc() {}'

build_and_run default_arg_generic_typed_valid 0 'package main

import "core:os"

f :: proc($T: typeid, x: T = T(3), n: int = size_of(T)) -> T {
	if n != 8 { os.exit(2) }
	return x
}

main :: proc() {
	if f(int) != 3 { os.exit(1) }
}'

# A global constant whose initializer is a failing generic instantiation must
# report the instantiation error: alias candidates are resolved speculatively,
# and the discarded diagnostics used to leave the constant silently dropped
# (a later use failed with "undeclared identifier" instead).
expect_reject global_const_failed_generic_where "'where' clause evaluated to false" 'package main

A :: struct($N: int) where N > 0 {
	items: [N]int,
}

Y :: A(0)

main :: proc() {}'

expect_reject global_const_failed_generic_arg "generic type 'A' argument 1 must be a constant integer" 'package main

A :: struct($N: int) {
	items: [N]int,
}

Y :: A("x")

main :: proc() {}'

# The same speculative resolution must still accept a global constant that is a
# valid generic instantiation.
build_and_run global_const_generic_instantiation 0 'package main

import "core:os"

A :: struct($N: int) where N > 0 {
	items: [N]int,
}

Y :: A(2)

main :: proc() {
	y: Y
	if len(y.items) != 2 { os.exit(1) }
}'

# Selecting a field, index or swizzle out of a value (a call result) is a value,
# not a place: the reference rejects assigning to or addressing it. Indexing a
# slice field stays addressable (the slice points at memory) and a field of
# pointer type is implicitly dereferenced, so both remain legal.
expect_reject rvalue_field_assign "Cannot assign to 'f().a'" 'package main
S :: struct { a: int }
f :: proc() -> S { return S{} }
main :: proc() { f().a = 5 }'

expect_reject rvalue_nested_field_assign "Cannot assign to 'f().b.c'" 'package main
S2 :: struct { c: int }
S :: struct { b: S2 }
f :: proc() -> S { return S{} }
main :: proc() { f().b.c = 5 }'

expect_reject rvalue_field_address "Cannot take the pointer address of 'f().a'" 'package main
S :: struct { a: int }
f :: proc() -> S { return S{} }
main :: proc() { p := &f().a; _ = p }'

expect_reject rvalue_index_assign "Cannot assign to 'f()\\[0\\]'" 'package main
f :: proc() -> [4]int { return [4]int{} }
main :: proc() { f()[0] = 5 }'

expect_reject rvalue_array_field_index_assign "Cannot assign to 'f().s\\[0\\]'" 'package main
S :: struct { s: [4]int }
f :: proc() -> S { return S{} }
main :: proc() { f().s[0] = 5 }'

expect_reject rvalue_map_field_index_assign "Cannot assign to the value of a map" 'package main
S :: struct { m: map[int]int }
f :: proc() -> S { return S{} }
main :: proc() { f().m[0] = 5 }'

expect_reject rvalue_swizzle_assign "Cannot assign to 'f().v.xy'" 'package main
S :: struct { v: [4]int }
f :: proc() -> S { return S{} }
main :: proc() { f().v.xy = {1, 2} }'

expect_reject swizzle_multilane_address "swizzle intermediate array value" 'package main
main :: proc() { v := [4]int{}; p := &v.xy; _ = p }'

# A multi-lane swizzle has no single address, so a '&' range element variable
# over one cannot be made addressable (by-value iteration is fine).
expect_reject swizzle_range_iter_ref "element variable 'l' cannot be made addressable" 'package main
main :: proc() {
	ll := [4]int{1, 2, 3, 4}
	for &l, i in ll.yz {
		l = l + i
	}
}'

# Slicing an array requires addressable storage; slicing a slice value (or
# through a pointer) does not.
expect_reject rvalue_array_slice "Cannot slice array 'f().s\\[0:2\\]', value is not addressable" 'package main
S :: struct { s: [4]int }
f :: proc() -> S { return S{} }
main :: proc() { _ = f().s[0:2] }'

# A load intrinsic's result is a value, so selections out of it are values too.
expect_reject load_intrinsic_field_assign "Cannot assign to 'volatile_load(p).a'" 'package main
import "base:intrinsics"
S :: struct { a: int }
main :: proc() {
	p := new(S)
	intrinsics.volatile_load(p).a = 5
}'

expect_reject load_intrinsic_index_assign "Cannot assign to 'volatile_load(p)\\[0\\]'" 'package main
import "base:intrinsics"
main :: proc() {
	p := new([4]int)
	intrinsics.volatile_load(p)[0] = 5
}'

expect_reject load_intrinsic_field_address "Cannot take the pointer address of 'volatile_load(p).a'" 'package main
import "base:intrinsics"
S :: struct { a: int }
main :: proc() {
	p := new(S)
	_ = &intrinsics.volatile_load(p).a
}'

# #simd lanes are not addressable storage: [i] and .x/.xy cannot be assignment
# targets (assign, compound assign, address-of), on values and pointers alike.
# Reads stay legal - the lane is read as a value - and multi-pointers to
# vectors index memory like any other multi-pointer. Lanes are written with
# simd.replace.
expect_reject simd_index_assign "Cannot assign to 'v\\[0\\]'" 'package main
main :: proc() { v: #simd[4]int; v[0] = 1; _ = v }'

expect_reject simd_index_compound_assign "Cannot assign to 'v\\[0\\]'" 'package main
main :: proc() { v: #simd[4]int; v[0] += 1; _ = v }'

expect_reject simd_index_address "Cannot take the pointer address of 'v\\[0\\]'" 'package main
main :: proc() { v: #simd[4]int; p := &v[0]; _ = p }'

expect_reject simd_pointer_index_assign "Cannot assign to 'p\\[0\\]'" 'package main
main :: proc() { v: #simd[4]int; p := &v; p[0] = 1; _ = v }'

expect_reject simd_field_assign "Cannot assign to 'v\\.x'" 'package main
main :: proc() { v: #simd[4]int; v.x = 1; _ = v }'

expect_reject simd_field_compound_assign "Cannot assign to 'v\\.x'" 'package main
main :: proc() { v: #simd[4]int; v.x += 1; _ = v }'

expect_reject simd_swizzle_assign "Cannot assign to 'v\\.xy'" 'package main
main :: proc() { v: #simd[4]int; v.xy = 1; _ = v }'

expect_reject simd_field_address "Cannot take the pointer address of 'v\\.x'" 'package main
main :: proc() { v: #simd[4]int; p := &v.x; _ = p }'

build_and_run simd_lane_reads 42 'package main

main :: proc() -> int {
	v := #simd[4]int{1, 2, 3, 4}
	if v[0] != 1 || v[3] != 4 { return 1 }
	if v.x != 1 || v.w != 4 { return 2 }
	xy := v.xy
	if xy[0] != 1 || xy[1] != 2 { return 3 }
	w := simd_replace(v, 2, 9)
	if w.z != 9 { return 4 }
	arr: [2]#simd[4]int
	mp := raw_data(arr[:])
	mp[0] = #simd[4]int{9, 9, 9, 9}
	if mp[0][1] != 9 { return 5 }
	m: matrix[2, 2]f32 = {1, 2, 3, 4}
	if m[0][0] != 1 || m[0].x != 1 { return 6 }
	return 42
}'

# A dynamic array has no data/len/cap fields (the reference only exposes the
# allocator; the others are raw_data(d), len(d) and cap(d)).
expect_reject dynamic_array_len_assign "field access requires a struct or pointer to struct, got \\[dynamic\\]int" 'package main
main :: proc() { d: [dynamic]int; d.len = 5; _ = d }'

expect_reject dynamic_array_cap_assign "field access requires a struct or pointer to struct, got \\[dynamic\\]int" 'package main
main :: proc() { d: [dynamic]int; d.cap = 5; _ = d }'

expect_reject dynamic_array_data_assign "field access requires a struct or pointer to struct, got \\[dynamic\\]int" 'package main
main :: proc() { d: [dynamic]int; d.data = nil; _ = d }'

build_and_run dynamic_array_allocator_field 0 'package main

main :: proc() -> int {
	d: [dynamic]int
	a := d.allocator
	d.allocator = a
	if len(d) != 0 { return 1 }
	return 0
}'

build_and_run rvalue_selection_legal 0 'package main

S :: struct { a: int, s: [4]int, sl: []int, p: ^int }
state: S
x: int
h :: proc() -> ^[4]int { return &state.s }

f :: proc() -> S { return state }
g :: proc() -> ^S { return &state }

main :: proc() -> int {
	state.sl = make([]int, 4)
	state.p = &x
	f().sl[0] = 5
	if state.sl[0] != 5 { return 1 }
	f().sl[0:1][0] = 6
	if state.sl[0] != 6 { return 2 }
	f().p^ = 9
	if x != 9 { return 3 }
	g().a = 4
	if state.a != 4 { return 4 }
	h()[1] = 7
	if state.s[1] != 7 { return 5 }
	p := &f().sl[0]
	p^ = 8
	if state.sl[0] != 8 { return 6 }
	m := map[int]int{}
	m[0] = 1
	pm := &m
	pm[0] = 2
	if m[0] != 2 { return 7 }
	return 0
}'

# cap() is rejected on slices (plain, #soa and through a pointer); arrays,
# dynamic arrays and maps keep their capacity.
expect_reject cap_slice_rejected "'cap' is not supported for '\\[\\]int'" 'package main
main :: proc() { s := []int{1}; _ = cap(s) }'

expect_reject cap_soa_slice_rejected "'cap' is not supported for '#soa\\[\\]S'" 'package main
S :: struct { x: int }
main :: proc() { s: #soa[]S; _ = cap(s) }'

expect_reject cap_pointer_slice_rejected "cap" 'package main
main :: proc() { s: []int; p := &s; _ = cap(p) }'

build_and_run cap_supported_kinds 0 'package main

main :: proc() -> int {
	a := [3]int{}
	d: [dynamic]int
	fd: [dynamic; 4]int
	m: map[int]int
	if cap(a) != 3 || cap(d) != 0 || cap(fd) != 4 || cap(m) != 0 { return 1 }
	return 0
}'

# A shift amount must be an unsigned integer (or an untyped constant, or a
# len/cap result); typed signed amounts, distinct signed types, runes and
# enums are rejected.
expect_reject shift_signed_amount_rejected "Shift amount 'i64(1)' must be an unsigned integer" 'package main
main :: proc() { x := 8; _ = x >> i64(1) }'

expect_reject shift_signed_var_rejected "Shift amount 'n' must be an unsigned integer" 'package main
main :: proc() { x := 8; n: int = 1; _ = x >> n }'

expect_reject shift_enum_amount_rejected "must be an unsigned integer" 'package main
E :: enum { A = 1 }
main :: proc() { x := 8; _ = x >> E.A }'

expect_reject shift_rune_amount_rejected "must be an unsigned integer" 'package main
main :: proc() { x := 8; n: rune = 97; _ = x >> n }'

expect_reject shift_compound_signed_rejected "Shift amount 'n' must be an unsigned integer" 'package main
main :: proc() { x := 8; n: int = 1; x <<= n; _ = x }'

expect_reject shift_typed_const_rejected "Shift amount 'N' must be an unsigned integer" 'package main
N :: i64(1)
main :: proc() { x := 8; _ = x >> N }'

build_and_run shift_sizeof_const_amounts 64 'package main

BITS :: 8 * size_of(u64) - 1

main :: proc() -> int {
	x := u64(1) << 63
	if (x >> BITS) != 1 { return 1 }
	return 64
}'

build_and_run shift_unsigned_amounts 64 'package main

main :: proc() -> int {
	x := 256
	n: uint = 2
	b: byte = 1
	s := "abc"
	if (x >> n) != 64 { return 1 }
	if (x << b) != 512 { return 2 }
	if (x >> 1) != 128 { return 3 }
	if (x >> len(s)) != 32 { return 4 }
	return 64
}'

# nil does not convert to a fixed-capacity dynamic array (inline storage,
# not a header), in comparisons, assignments or through a distinct type.
expect_reject fixed_dyn_nil_compare_rejected "nil" 'package main
main :: proc() { f: [dynamic; 4]int; _ = f == nil }'

expect_reject fixed_dyn_nil_assign_rejected "nil" 'package main
main :: proc() { f: [dynamic; 4]int; f = nil }'

build_and_run dyn_nil_compare_ok 0 'package main

main :: proc() -> int {
	d: [dynamic]int
	if d != nil { return 1 }
	d = nil
	return 0
}'

# --- package identity and reached paths --------------------------------------
# (official tests/issues/test_paths_identity) Two import spellings of the same
# directory - the real name and a symlink to it - are ONE package.
IDENT="$TMP/pkg_identity"
mkdir -p "$IDENT/pkg" "$IDENT/main"
cat > "$IDENT/pkg/pkg.odin" <<'EOF'
package pkg

T :: struct { x: int }
X :: 1
EOF
ln -s pkg "$IDENT/alias"
cat > "$IDENT/main/main.odin" <<'EOF'
package main

import "../pkg"
import alias "../alias"

main :: proc() {
	v: pkg.T = alias.T{x = alias.X}
	assert(v.x == 1)
}
EOF
if odinc_bin build "$IDENT/main/main.odin" -o "$IDENT/main_bin" 2>"$IDENT/err" &&
   run_bin "$IDENT/main_bin"; then
	echo "ok   package_identity_symlink_import"
	pass=$((pass + 1))
else
	fail_echo "FAIL package_identity_symlink_import" >&2
	cat "$IDENT/err" >&2 || true
	fail=$((fail + 1))
fi

# A source file reached through a symlink imports relative to the package
# directory it was named from, not the file's real location.
REACHED="$TMP/pkg_reached"
mkdir -p "$REACHED/d/helper" "$REACHED/src"
cat > "$REACHED/d/helper/helper.odin" <<'EOF'
package helper

H :: 2
EOF
cat > "$REACHED/src/f.odin" <<'EOF'
package main

import "helper"

main :: proc() {
	assert(helper.H == 2)
}
EOF
ln -s ../src/f.odin "$REACHED/d/f.odin"
if odinc_bin build "$REACHED/d/f.odin" -o "$REACHED/bin" 2>"$REACHED/err" &&
   run_bin "$REACHED/bin"; then
	echo "ok   package_reached_through_symlink"
	pass=$((pass + 1))
else
	fail_echo "FAIL package_reached_through_symlink" >&2
	cat "$REACHED/err" >&2 || true
	fail=$((fail + 1))
fi

# The entry package may have any name (the entry point is the `main` proc).
printf '%s\n' 'package not_main

main :: proc() -> int { return 0 }' > "$TMP/entry_package_name.odin"
if odinc_bin build "$TMP/entry_package_name.odin" -o "$TMP/entry_package_name" 2>"$TMP/entry_package_name.err" &&
   run_bin "$TMP/entry_package_name"; then
	echo "ok   entry_package_name"
	pass=$((pass + 1))
else
	fail_echo "FAIL entry_package_name" >&2
	cat "$TMP/entry_package_name.err" >&2 || true
	fail=$((fail + 1))
fi

# A package with no procedures checks with -no-entry-point (as the official
# driver allows for library packages).
printf '%s\n' 'package main' > "$TMP/empty_package.odin"
if odinc_bin check "$TMP/empty_package.odin" -no-entry-point 2>"$TMP/empty_package.err"; then
	echo "ok   empty_package_no_entry_point"
	pass=$((pass + 1))
else
	fail_echo "FAIL empty_package_no_entry_point" >&2
	cat "$TMP/empty_package.err" >&2 || true
	fail=$((fail + 1))
fi
# A build with -no-entry-point on an executable target is compile-only: with no
# entry point nothing can link, and the reference produces no output file. The
# emitter used to assert (main_index >= 0) here.
if odinc_bin build "$TMP/empty_package.odin" -no-entry-point -o "$TMP/empty_package_out" 2>"$TMP/empty_package_build.err"; then
	if [[ -e "$TMP/empty_package_out" ]]; then
		fail_echo "FAIL empty_package_no_entry_point_build: produced an output file" >&2
		fail=$((fail + 1))
	else
		echo "ok   empty_package_no_entry_point_build"
		pass=$((pass + 1))
	fi
else
	fail_echo "FAIL empty_package_no_entry_point_build" >&2
	cat "$TMP/empty_package_build.err" >&2 || true
	fail=$((fail + 1))
fi

# #exists and -collection in path directives: a collection path names a file
# under the collection directory; #exists tests rather than reads.
mkdir -p "$TMP/coll/sub"
printf 'hi\n' > "$TMP/coll/sub/a.txt"
cat > "$TMP/exists_collection.odin" <<'EOF'
package main

A :: #exists("../__no_such_file_anywhere__")
B :: #exists(#file)
C :: #load("foo:sub/a.txt", string)

main :: proc() {
	assert(!A)
	assert(B)
	assert(C == "hi\n")
}
EOF
if odinc_bin build "$TMP/exists_collection.odin" "-collection:foo=$TMP/coll" -o "$TMP/exists_collection" 2>"$TMP/exists_collection.err" &&
   run_bin "$TMP/exists_collection"; then
	echo "ok   exists_and_collection"
	pass=$((pass + 1))
else
	fail_echo "FAIL exists_and_collection" >&2
	cat "$TMP/exists_collection.err" >&2 || true
	fail=$((fail + 1))
fi

# -sandbox-root confines path directives to the named roots.
printf 'data\n' > "$TMP/sandbox_data.txt"
cat > "$TMP/sandboxed.odin" <<'EOF'
package main

A :: #load("sandbox_data.txt")

main :: proc() {
	assert(len(A) == 5)
}
EOF
if odinc_bin build "$TMP/sandboxed.odin" "-sandbox-root:$TMP" -o "$TMP/sandboxed" 2>"$TMP/sandboxed.err" &&
   run_bin "$TMP/sandboxed"; then
	echo "ok   sandbox_root_inside"
	pass=$((pass + 1))
else
	fail_echo "FAIL sandbox_root_inside" >&2
	cat "$TMP/sandboxed.err" >&2 || true
	fail=$((fail + 1))
fi
if odinc_bin check "$TMP/sandboxed.odin" "-sandbox-root:$TMP/coll" >"$TMP/sandboxed_out.err" 2>&1; then
	fail_echo "FAIL sandbox_root_outside: expected rejection" >&2
	fail=$((fail + 1))
elif grep -q "is outside every -sandbox-root" "$TMP/sandboxed_out.err"; then
	echo "ok   sandbox_root_outside (rejected)"
	pass=$((pass + 1))
else
	fail_echo "FAIL sandbox_root_outside: missing diagnostic" >&2
	cat "$TMP/sandboxed_out.err" >&2
	fail=$((fail + 1))
fi

# -build-mode:dll: a shared library exports its @(export) procedures and runs
# its initializer (@(init) and global initialization) when the loader maps it;
# the application links against it and finds it through the default $ORIGIN
# RUNPATH without LD_LIBRARY_PATH.
mkdir -p "$TMP/shlib"
cat > "$TMP/shlib/mylib.odin" <<'EOF'
package mylib

counter: int

@(init)
bump :: proc() {
	counter = 41
}

@(export)
lib_value :: proc "c" () -> i32 {
	return i32(counter) + 1
}

// ODIN_BUILD_MODE is .Dynamic for -build-mode:dll.
@(export)
lib_mode :: proc "c" () -> i32 {
	when ODIN_BUILD_MODE == .Dynamic {
		return 1
	} else {
		return 0
	}
}

// Thread-local globals of a shared object use the module's own TLS block.
@thread_local
tl_counter: int

@(export)
lib_tls :: proc "c" () -> i32 {
	tl_counter += 5
	return i32(tl_counter)
}
EOF
cat > "$TMP/shlib/app.odin" <<'EOF'
package app

foreign import mylib "libmylib.so"

foreign mylib {
	lib_value :: proc "c" () -> i32 ---
	lib_mode  :: proc "c" () -> i32 ---
	lib_tls   :: proc "c" () -> i32 ---
}

main :: proc() {
	assert(lib_value() == 42)
	assert(lib_mode() == 1)
	assert(lib_tls() == 5)
	assert(lib_tls() == 10)
}
EOF
if odinc_bin build "$TMP/shlib/mylib.odin" -build-mode:dll -out:"$TMP/shlib/libmylib.so" 2>"$TMP/shlib/lib.err" &&
   odinc_bin build "$TMP/shlib/app.odin" -out:"$TMP/shlib/app" 2>"$TMP/shlib/app.err" &&
   run_bin "$TMP/shlib/app"; then
	echo "ok   shared_library_export_init"
	pass=$((pass + 1))
else
	fail_echo "FAIL shared_library_export_init" >&2
	cat "$TMP/shlib/lib.err" "$TMP/shlib/app.err" 2>/dev/null >&2 || true
	fail=$((fail + 1))
fi

# -no-rpath: the default $ORIGIN RUNPATH is not written.
if odinc_bin build "$TMP/shlib/app.odin" -no-rpath -out:"$TMP/shlib/app_norpath" 2>"$TMP/shlib/app_norpath.err"; then
	if ! command -v readelf > /dev/null || ! readelf -d "$TMP/shlib/app_norpath" 2>/dev/null | grep -q RUNPATH; then
		echo "ok   shared_library_no_rpath"
		pass=$((pass + 1))
	else
		fail_echo "FAIL shared_library_no_rpath: RUNPATH present" >&2
		fail=$((fail + 1))
	fi
else
	fail_echo "FAIL shared_library_no_rpath: compile failed" >&2
	cat "$TMP/shlib/app_norpath.err" >&2 || true
	fail=$((fail + 1))
fi

# A shared library's initializer stages binary operands in RBX, which is
# callee-saved: the loader keeps its link_map there across the DT_INIT call,
# so a clobbered RBX crashed every odinc-built .so inside call_init before
# any user code ran.
mkdir -p "$TMP/shlib_rbx"
cat > "$TMP/shlib_rbx/mylib.odin" <<'EOF'
package mylib

staged_result: i32

@(init)
init :: proc() {
	a := i32(7)
	b := i32(3)
	c := i32(2)
	// The right operand is not a simple leaf: the left value is staged in RBX.
	staged_result = a + b * c
}

@(export)
lib_value :: proc "c" () -> i32 {
	return staged_result
}
EOF
cat > "$TMP/shlib_rbx/app.odin" <<'EOF'
package app

foreign import mylib "libmylib.so"

foreign mylib {
	lib_value :: proc "c" () -> i32 ---
}

main :: proc() {
	assert(lib_value() == 13)
}
EOF
if odinc_bin build "$TMP/shlib_rbx/mylib.odin" -build-mode:dll -out:"$TMP/shlib_rbx/libmylib.so" 2>"$TMP/shlib_rbx/lib.err" &&
   odinc_bin build "$TMP/shlib_rbx/app.odin" -out:"$TMP/shlib_rbx/app" 2>"$TMP/shlib_rbx/app.err" &&
   run_bin "$TMP/shlib_rbx/app"; then
	echo "ok   shared_library_init_preserves_rbx"
	pass=$((pass + 1))
else
	echo "FAIL shared_library_init_preserves_rbx" >&2
	cat "$TMP/shlib_rbx/lib.err" "$TMP/shlib_rbx/app.err" 2>/dev/null >&2 || true
	fail=$((fail + 1))
fi

# --- Vendor re-audit round regressions -----------------------------------

# A distinct type over a b8-family boolean (vendor:sdl2 declares
# `bool :: distinct b32`) is boolean for '!', '&&' and untyped-bool
# conversions; comparison results stay untyped booleans that adapt to it.
build_and_run_output boolean_b8_family 0 "ok" 'package main
import "core:fmt"
Bool32 :: distinct b32
neg :: proc(x: Bool32) -> Bool32 { return !x }
is_one :: proc() -> Bool32 { return 1 == 1 }
both :: proc(a, b: Bool32) -> Bool32 { return a == a && b == b }
main :: proc() {
	if neg(false) != true { fmt.print("neg"); return }
	if is_one() != true { fmt.print("cmp"); return }
	if both(true, true) != true { fmt.print("and"); return }
	fmt.print("ok")
}'

# Swizzle fields on a distinct array resolve through the underlying array
# (vendor:sdl3 FPoint :: distinct [2]f32, vendor:microui Vec2 :: distinct [2]i32).
build_and_run_output swizzle_distinct_array 0 "ok" 'package main
import "core:fmt"
V3 :: distinct [3]f32
sum :: proc(v: V3) -> f32 { return v.x + v.y + v.z }
main :: proc() {
	v := V3{1, 2, 3}
	if sum(v) != 6 { fmt.print("sum"); return }
	fmt.print("ok")
}'

# type_of() of a swizzle field on an array type (vendor:box3d
# `T :: type_of(Pos{}.x)` with Pos an array).
build_and_run_output type_of_array_swizzle 0 "ok" 'package main
import "core:fmt"
Pos :: [3]f32
conv :: proc(v: f32) -> Pos {
	T :: type_of(Pos{}.x)
	return {T(v), 0, 0}
}
main :: proc() {
	p := conv(2.5)
	if p.x != 2.5 { fmt.print("bad"); return }
	fmt.print("ok")
}'

# #row_major <-> column-major matrix conversions keep the logical elements
# (vendor:raylib `Matrix :: #row_major matrix[4, 4]f32` cast to linalg.Matrix4f32).
build_and_run_output matrix_layout_conversion 0 "ok" 'package main
import "core:fmt"
RM :: #row_major matrix[2,2]f32
CM :: matrix[2,2]f32
main :: proc() {
	m := RM{1, 2, 3, 4} // logical [[1,2],[3,4]]
	c := CM(m)
	if c[0,1] != 2 || c[1,0] != 3 { fmt.print("conv"); return }
	back := RM(c)
	if back[0,1] != 2 || back[1,0] != 3 { fmt.print("back"); return }
	fmt.print("ok")
}'

# Compound assignment with an untyped float constant expression adapts to
# the left operand (vendor:raylib easings `t -= 1.5/2.75`).
build_and_run_output compound_assign_untyped_float 0 "ok" 'package main
import "core:fmt"
f :: proc() -> f32 {
	t: f32 = 10
	t -= 1.5/0.75
	return t
}
main :: proc() {
	if f() != 8 { fmt.print("f"); return }
	fmt.print("ok")
}'

# An integer constant converts to a pointer constant (vendor:directx
# `D3DCOMPILE_STANDARD_FILE_INCLUDE :: (^ID3DInclude)(uintptr(1))`).
build_and_run_output const_uintptr_to_pointer 0 "ok" 'package main
import "core:fmt"
S :: struct { v: int }
X :: (^S)(uintptr(1))
main :: proc() {
	p := X
	if p == nil { fmt.print("nil"); return }
	fmt.print("ok")
}'

# A call through a using-promoted proc-typed field (vendor:fontstash
# `EndState :: proc(using ctx: ^FontContext)` calling `callbackUpdate`).
build_and_run_output using_promoted_proc_call 0 "ok" '#+feature using-stmt
package main
import "core:fmt"
Ctx :: struct {
	n:  int,
	cb: proc(x: int),
}
run :: proc(using ctx: ^Ctx) {
	if cb != nil {
		cb(1)
	}
}
bump :: proc(x: int) {}
main :: proc() {
	c: Ctx
	c.cb = bump
	run(&c)
	fmt.print("ok")
}'

# File-scope #assert constants from different files of one package must not
# collide: token positions restart in every file (vendor:OpenEXRCore has the
# same assert at line 5 of two files).
mkdir -p "$TMP/assert_files"
cat > "$TMP/assert_files/a.odin" <<'ODIN'
package assert_files
#assert(size_of(int) == 8)
ODIN
cat > "$TMP/assert_files/b.odin" <<'ODIN'
package assert_files
#assert(size_of(int) == 8)
ODIN
if odinc_bin check -no-entry-point "$TMP/assert_files" 2>"$TMP/assert_files.err"; then
	echo "ok   file_scope_assert_names_unique"
	pass=$((pass + 1))
else
	fail_echo "FAIL file_scope_assert_names_unique" >&2
	cat "$TMP/assert_files.err" >&2 || true
	fail=$((fail + 1))
fi

# Same-named foreign declarations in several procedure bodies (vendor:wasm/WebGL
# declares _GetActiveAttrib in three procs): the brace-literal argument must be
# retried against each candidate's parameter type.
cat > "$TMP/nested_foreign.odin" <<'ODIN'
package main

foreign import lib "system:foo"

Ctx :: struct { n: int }

f1 :: proc(c: ^Ctx) {
	foreign lib {
		ff :: proc(a: []byte, n: ^int) ---
	}
	ff({}, &c.n)
}

f2 :: proc(c: ^Ctx) {
	foreign lib {
		ff :: proc(a: []byte, n: ^int) ---
	}
	ff({}, &c.n)
}

main :: proc() {
	c: Ctx
	f1(&c)
	f2(&c)
}
ODIN
if odinc_bin check "$TMP/nested_foreign.odin" 2>"$TMP/nested_foreign.err"; then
	echo "ok   nested_foreign_shadowing"
	pass=$((pass + 1))
else
	fail_echo "FAIL nested_foreign_shadowing" >&2
	cat "$TMP/nested_foreign.err" >&2 || true
	fail=$((fail + 1))
fi

# The main package's declarations must not leak into imported packages: an
# imported package's unqualified `len`/`min`/`size_of`/`unreachable` stay the
# builtins even when the main package declares same-named procedures (the
# official compiler scopes them to the main package; src/ir declares
# `unreachable` and core packages call the builtin).
mkdir -p "$TMP/shadow_builtins/shadow_helper"
cat > "$TMP/shadow_builtins/shadow_helper/helper.odin" <<'ODIN'
package shadow_helper

probe :: proc(xs: []int) -> (n, lo, sz: int) {
	return len(xs), min(1, 2), size_of(int)
}

never :: proc() {
	unreachable()
}
ODIN
cat > "$TMP/shadow_builtins/main.odin" <<'ODIN'
package main

import "core:fmt"
import "shadow_helper"

len :: proc(x: int) -> int { return x }
min :: proc(x: int) -> int { return x }
size_of :: proc(x: int) -> int { return x }
unreachable :: proc(x: int) { _ = x }

main :: proc() {
	n, lo, sz := shadow_helper.probe([]int{1, 2, 3})
	fmt.println(n, lo, sz)
	_ = shadow_helper.never
}
ODIN
if odinc_bin build "$TMP/shadow_builtins/main.odin" -o "$TMP/shadow_builtins/bin" 2>"$TMP/shadow_builtins.err" &&
   [ "$(run_bin "$TMP/shadow_builtins/bin")" = "3 1 8" ]; then
	echo "ok   main_package_shadowing_scoped"
	pass=$((pass + 1))
else
	fail_echo "FAIL main_package_shadowing_scoped" >&2
	cat "$TMP/shadow_builtins.err" >&2 || true
	fail=$((fail + 1))
fi

# Value cache: an entry (slot, reg, bits) is valid only while no write touched
# any of its bytes. A 16-byte aggregate copy overlapping an 8-byte cached field
# must invalidate the entry; before the range-aware invalidation the merged
# cache kept it across branches and regex.match returned an empty match.
build_and_run value_cache_overlapping_aggregate_store 0 '
package main

import "core:fmt"
import "core:text/regex"

main :: proc() {
	re, err := regex.create("a")
	assert(err == nil)
	m, ok := regex.match(re, "a")
	assert(ok)
	fmt.println(m.groups, m.pos)
	assert(len(m.groups) == 1 && m.groups[0] == "a")
	assert(m.pos[0] == [2]int{0, 1})
}
'

# A locked atomic stores through an unknown pointer and leaves the old memory
# value in a register: the direct backend's value cache must drop every entry
# then, or a later read of a local is served from the clobbered register (here
# n read back as the old x, 10).
build_and_run value_cache_atomic_invalidates 0 '
package main

import "core:sync"

main :: proc() {
	n := i64(7)
	x := i64(10)
	sync.atomic_add(&x, n)
	n2 := n
	assert(n2 == 7)
	assert(x == 17)

	old := sync.atomic_exchange(&x, i64(3))
	assert(old == 17)
	assert(x == 3)

	prev, ok := sync.atomic_compare_exchange_strong(&x, i64(3), i64(9))
	assert(ok)
	assert(prev == 3)
	assert(x == 9)
	assert(n == 7)
}
'
build_and_run_ssa value_cache_atomic_invalidates 0 '
package main

import "core:sync"

main :: proc() {
	n := i64(7)
	x := i64(10)
	sync.atomic_add(&x, n)
	n2 := n
	assert(n2 == 7)
	assert(x == 17)

	old := sync.atomic_exchange(&x, i64(3))
	assert(old == 17)
	assert(x == 3)

	prev, ok := sync.atomic_compare_exchange_strong(&x, i64(3), i64(9))
	assert(ok)
	assert(prev == 3)
	assert(x == 9)
	assert(n == 7)
}
'

# A local (nested) declaration shadows an unqualified name, never a
# package-qualified one: `strings.join` stays the package member even when a
# nested proc `join` is in scope (the alias rewrite used to match by base name
# alone).
build_and_run nested_proc_does_not_shadow_package_member 0 '
package main

import "core:strings"

main :: proc() {
	join :: proc(x: int) -> int { return x }
	s := strings.join([]string{"a", "b"}, "-")
	assert(s == "a-b")
	assert(join(7) == 7)
}
'

# Aggregate copies of every store width over cached 8-byte scalar slots (the
# invariant of docs/value_cache_merge_soundness.md across 1/2/4/8/16-byte
# copies).
build_and_run value_cache_aggregate_sizes 0 '
package main

Pair :: struct { a: i64, b: i64 }
S1 :: struct { x: u64, t: [1]u8 }
S2 :: struct { x: u64, t: [2]u8 }
S4 :: struct { x: u64, t: [4]u8 }
S8 :: struct { x: u64, t: [8]u8 }
S16 :: struct { x: u64, t: [16]u8 }

main :: proc() {
	p := Pair{1, 2}
	a := p.a
	b := p.b
	p = Pair{3, 4}
	assert(a == 1 && b == 2 && p.a == 3 && p.b == 4)

	s1 := S1{0x1111, {1}}
	x1 := s1.x
	s1 = S1{0x2222, {2}}
	assert(x1 == 0x1111 && s1.x == 0x2222)

	s2 := S2{0x1111, {1, 2}}
	x2 := s2.x
	s2 = S2{0x2222, {3, 4}}
	assert(x2 == 0x1111 && s2.x == 0x2222)

	s4 := S4{0x1111, {1, 2, 3, 4}}
	x4 := s4.x
	s4 = S4{0x2222, {5, 6, 7, 8}}
	assert(x4 == 0x1111 && s4.x == 0x2222)

	s8 := S8{0x1111, {1, 2, 3, 4, 5, 6, 7, 8}}
	x8 := s8.x
	s8 = S8{0x2222, {9, 10, 11, 12, 13, 14, 15, 16}}
	assert(x8 == 0x1111 && s8.x == 0x2222)

	s16 := S16{0x1111, {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}}
	x16 := s16.x
	s16 = S16{0x2222, {17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32}}
	assert(x16 == 0x1111 && s16.x == 0x2222)
}
'
build_and_run_ssa value_cache_aggregate_sizes 0 '
package main

Pair :: struct { a: i64, b: i64 }
S1 :: struct { x: u64, t: [1]u8 }
S2 :: struct { x: u64, t: [2]u8 }
S4 :: struct { x: u64, t: [4]u8 }
S8 :: struct { x: u64, t: [8]u8 }
S16 :: struct { x: u64, t: [16]u8 }

main :: proc() {
	p := Pair{1, 2}
	a := p.a
	b := p.b
	p = Pair{3, 4}
	assert(a == 1 && b == 2 && p.a == 3 && p.b == 4)

	s1 := S1{0x1111, {1}}
	x1 := s1.x
	s1 = S1{0x2222, {2}}
	assert(x1 == 0x1111 && s1.x == 0x2222)

	s2 := S2{0x1111, {1, 2}}
	x2 := s2.x
	s2 = S2{0x2222, {3, 4}}
	assert(x2 == 0x1111 && s2.x == 0x2222)

	s4 := S4{0x1111, {1, 2, 3, 4}}
	x4 := s4.x
	s4 = S4{0x2222, {5, 6, 7, 8}}
	assert(x4 == 0x1111 && s4.x == 0x2222)

	s8 := S8{0x1111, {1, 2, 3, 4, 5, 6, 7, 8}}
	x8 := s8.x
	s8 = S8{0x2222, {9, 10, 11, 12, 13, 14, 15, 16}}
	assert(x8 == 0x1111 && s8.x == 0x2222)

	s16 := S16{0x1111, {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}}
	x16 := s16.x
	s16 = S16{0x2222, {17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32}}
	assert(x16 == 0x1111 && s16.x == 0x2222)
}
'

# Overlapping views of the same storage: union members of 8/4/1 bytes over a
# cached 8-byte view, a bit-field read-modify-write, constant byte writes inside
# a cached word, a replaced slice header, map mutation and #soa columns.
build_and_run overlapping_view_writes 0 '
package main

Flags :: bit_field u32 {
	a: u8 | 4,
	b: u8 | 4,
}

U :: union {
	u64,
	u32,
	u8,
}

V :: struct {
	id:   i64,
	flag: u8,
}

main :: proc() {
	u := U(u64(5))
	x := u.(u64)
	assert(x == 5)
	u = U(u32(3))
	assert(u.(u32) == 3)
	u = U(u8(9))
	assert(u.(u8) == 9)

	f := Flags{a = 1, b = 2}
	v := transmute(u32)f
	f.a = 7
	assert(transmute(u32)f == (v & ~u32(0xF)) | 7)

	arr: [16]u8
	arr[0] = 1
	arr[1] = 2
	arr[2] = 3
	arr[3] = 4
	w := (^u64)(&arr[0])^
	arr[3] = 9
	assert(w == 0x04030201)
	assert((^u64)(&arr[0])^ == 0x09030201)

	a := []int{1, 2, 3}
	b := []int{4, 5}
	l := len(a)
	a = b
	assert(l == 3 && len(a) == 2)

	m := make(map[int]int)
	defer delete(m)
	m[1] = 10
	m[2] = 20
	v1 := m[1]
	m[1] = 11
	m[3] = 30
	assert(v1 == 10 && m[1] == 11 && m[2] == 20 && m[3] == 30)

	soa := make(#soa[]V, 2)
	defer delete(soa)
	soa[0] = V{id = 100, flag = 1}
	i0 := soa[0].id
	f0 := soa[0].flag
	e0 := soa[0]
	soa[0] = V{id = 200, flag = 2}
	assert(i0 == 100 && f0 == 1 && e0.id == 100 && e0.flag == 1)
	assert(soa[0].id == 200 && soa[0].flag == 2)
}
'
build_and_run_ssa overlapping_view_writes 0 '
package main

Flags :: bit_field u32 {
	a: u8 | 4,
	b: u8 | 4,
}

U :: union {
	u64,
	u32,
	u8,
}

V :: struct {
	id:   i64,
	flag: u8,
}

main :: proc() {
	u := U(u64(5))
	x := u.(u64)
	assert(x == 5)
	u = U(u32(3))
	assert(u.(u32) == 3)
	u = U(u8(9))
	assert(u.(u8) == 9)

	f := Flags{a = 1, b = 2}
	v := transmute(u32)f
	f.a = 7
	assert(transmute(u32)f == (v & ~u32(0xF)) | 7)

	arr: [16]u8
	arr[0] = 1
	arr[1] = 2
	arr[2] = 3
	arr[3] = 4
	w := (^u64)(&arr[0])^
	arr[3] = 9
	assert(w == 0x04030201)
	assert((^u64)(&arr[0])^ == 0x09030201)

	a := []int{1, 2, 3}
	b := []int{4, 5}
	l := len(a)
	a = b
	assert(l == 3 && len(a) == 2)

	m := make(map[int]int)
	defer delete(m)
	m[1] = 10
	m[2] = 20
	v1 := m[1]
	m[1] = 11
	m[3] = 30
	assert(v1 == 10 && m[1] == 11 && m[2] == 20 && m[3] == 30)

	soa := make(#soa[]V, 2)
	defer delete(soa)
	soa[0] = V{id = 100, flag = 1}
	i0 := soa[0].id
	f0 := soa[0].flag
	e0 := soa[0]
	soa[0] = V{id = 200, flag = 2}
	assert(i0 == 100 && f0 == 1 && e0.id == 100 && e0.flag == 1)
	assert(soa[0].id == 200 && soa[0].flag == 2)
}
'

# A zero-sized aggregate in a generic procedure. The [10]T array literal of
# zero-sized elements leaves only address computations, so the lea
# address-hold peephole reuses a register for the literal's base. The dead
# write it removed was recorded with a stale start, and the next removal
# resized the code buffer *up*, splicing zero bytes into the instruction
# stream: the loop then ran on a bogus base and stored through r8 = 0
# (segfault in tests/internal test_abi_records under the direct emitter).
# The source is the minimized official abi_many/abi_check shape.
build_and_run zero_sized_generic_many_args 0 'package main

Z :: struct{}

abi_check :: #force_no_inline proc "contextless" (p: ^$T, s: u64, what: string, arg: int) {
	want: T
	_ = want
	_ = p
	_ = s
}

abi_fill :: #force_no_inline proc(p: ^Z, s: u64) {
	_ = p
	_ = s
}

abi_many :: #force_no_inline proc(a0: $T, a1, a2, a3, a4, a5, a6, a7, a8, a9: T) -> T {
	for &arg, i in ([10]T{a0, a1, a2, a3, a4, a5, a6, a7, a8, a9}) {
		abi_check(&arg, u64(i), "many", i)
	}
	r: T
	p := &r
	_ = p
	return r
}

main :: proc() {
	Z0 :: struct{}
	Z1 :: distinct struct{}
	Z2 :: [0]int
	Z3 :: struct { a: [0]int }
	{ v: [10]Z0; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z1; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z2; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z3; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
}
'
build_and_run_ssa zero_sized_generic_many_args_ssa 0 'package main

Z :: struct{}

abi_check :: #force_no_inline proc "contextless" (p: ^$T, s: u64, what: string, arg: int) {
	want: T
	_ = want
	_ = p
	_ = s
}

abi_fill :: #force_no_inline proc(p: ^Z, s: u64) {
	_ = p
	_ = s
}

abi_many :: #force_no_inline proc(a0: $T, a1, a2, a3, a4, a5, a6, a7, a8, a9: T) -> T {
	for &arg, i in ([10]T{a0, a1, a2, a3, a4, a5, a6, a7, a8, a9}) {
		abi_check(&arg, u64(i), "many", i)
	}
	r: T
	p := &r
	_ = p
	return r
}

main :: proc() {
	Z0 :: struct{}
	Z1 :: distinct struct{}
	Z2 :: [0]int
	Z3 :: struct { a: [0]int }
	{ v: [10]Z0; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z1; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z2; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
	{ v: [10]Z3; n := abi_many(v[0], v[1], v[2], v[3], v[4], v[5], v[6], v[7], v[8], v[9]); _ = n }
}
'

flush_e2e_jobs

# Regression: a dead-write drop can remove bytes before the instruction that
# follows it. The start offset recorded for that instruction must be the
# post-drop one: with a stale start the address fold's resize() pointed past
# the end of the code and zero-extended it, splicing garbage between a load's
# operands. Executed through core:odin/parser, parsing a field list that starts
# with a '#' prefix crashed the produced binary.
hash_field_prefix_parse() {
	local name="hash_field_prefix_parse"
	if [[ -z "${ODIN_ROOT:-}" ]]; then
		skip_case "$name" "ODIN_ROOT not set"
		return
	fi
	cat > "$TMP/$name.odin" <<'EOF'
package main

import "core:odin/ast"
import "core:odin/parser"

main :: proc() -> int {
	src := "package test\nfoo :: proc(#const scale: uint) ---\n"
	p := parser.Parser {
		err   = parser.default_error_handler,
		warn  = parser.default_error_handler,
		flags = {.Optional_Semicolons},
	}
	pkg := ast.Package {
		fullpath = "test",
		name     = "test",
		kind     = .Normal,
	}
	file := ast.File {
		fullpath = "test/main.odin",
		src      = src,
		pkg      = &pkg,
	}
	parser.parse_file(&p, &file)
	return 0
}
EOF
	if ! odinc_bin build "$TMP/$name.odin" -o "$TMP/$name" 2>"$TMP/$name.err"; then
		fail_echo "FAIL $name: compile failed" >&2
		cat "$TMP/$name.err" >&2
		fail=$((fail + 1))
		return
	fi
	local got
	if run_bin "$TMP/$name"; then got=0; else got=$?; fi
	if [[ "$got" -ne 0 ]]; then
		fail_echo "FAIL $name: expected exit 0, got $got" >&2
		fail=$((fail + 1))
		return
	fi
	echo "ok   $name (field list starting with a '#' prefix parses)"
	pass=$((pass + 1))
}
hash_field_prefix_parse

# Constant-evaluation regressions found by tools/const_diff_gen.py.
# Each program returns 42 on success and runs with both backends.

# A 128-bit right shift of a positive value whose low word has its sign bit
# set sign-extended from the low word: i128(2^127-1) >> 1 was -1.
CONST_I128_SHIFT='package main
main :: proc() -> int {
	M :: 170141183460469231731687303715884105727
	a := i128(M) >> 87
	if a != 1099511627775 { return 1 }
	b := i128(M) >> 1
	if b != 85070591730234615865843651857942052863 { return 2 }
	c := i128(M) >> 127
	if c != 0 { return 3 }
	d := i128((1 << 64) + 5) >> 1
	if d != 9223372036854775810 { return 4 }
	e := i128(-2) >> 1
	if e != -1 { return 5 }
	f := i32(-5) >> 1
	if f != -3 { return 6 }
	g := i128(1) >> 100
	if g != 0 { return 7 }
	return 42
}'

# min/max compared unsigned 128-bit-backed values as signed; clamp of an
# integer constant was not folded at all.
CONST_MINMAX_CLAMP='package main
main :: proc() -> int {
	a := min(u64(0xFFFFFFFFFFFFFFFF), u64(5))
	if a != 5 { return 1 }
	b := max(u64(0xFFFFFFFFFFFFFFFF), u64(5))
	if b != 0xFFFFFFFFFFFFFFFF { return 2 }
	c := min(u128(0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF), u128(7))
	if c != 7 { return 3 }
	d := clamp(i8(7), i8(20), i8(26))
	if d != 20 { return 4 }
	e := clamp(i32(-5), i32(0), i32(10))
	if e != 0 { return 5 }
	f := clamp(f32(1.5), f32(0), f32(1))
	if f != 1 { return 6 }
	g := max(i128(-170141183460469231731687303715884105728), i128(5))
	if g != 5 { return 7 }
	h := min(i128(-170141183460469231731687303715884105728), i128(5))
	if h != -170141183460469231731687303715884105728 { return 8 }
	return 42
}'

# bit_set difference/and-not of constants were not folded.
CONST_BITSET_ANDNOT='package main
main :: proc() -> int {
	BS :: bit_set[0..<16]
	X :: BS{1, 3}
	Y :: BS{3, 5}
	a := X &~ Y
	if a != (BS{1}) { return 1 }
	b := X - Y
	if b != (BS{1}) { return 2 }
	c := ~X
	if c != (BS{0, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}) { return 3 }
	if !(3 in X) || (2 in X) { return 4 }
	return 42
}'

# int -> float conversion of a 128-bit constant used only the low word.
CONST_INT_TO_FLOAT128='package main
main :: proc() -> int {
	V :: 71734763675149074581018552789
	a := f32(i128(V))
	if transmute(u32)(a) != 0x6f67c99b { return 1 }
	b := f64(i128(V))
	if transmute(u64)(b) != 0x45ecf933625eeded { return 2 }
	c := f32(u128(V))
	if transmute(u32)(c) != 0x6f67c99b { return 3 }
	d := f32(u64(0xFFFFFFFFFFFFFFFF))
	if transmute(u32)(d) != 0x5f800000 { return 4 }
	return 42
}'

# A scalar converted to a distinct matrix type is the diagonal matrix.
CONST_MATRIX_SCALAR='package main
main :: proc() -> int {
	M :: distinct matrix[2,2]f32
	m := M(3)
	if m[0,0] != 3 || m[1,1] != 3 { return 1 }
	if m[0,1] != 0 || m[1,0] != 0 { return 2 }
	I :: distinct matrix[2,2]f32
	i := I(1)
	if i[0,0] != 1 || i[0,1] != 0 || i[1,0] != 0 || i[1,1] != 1 { return 3 }
	return 42
}'

build_and_run const_i128_shift 42 "$CONST_I128_SHIFT"
build_and_run_ssa const_i128_shift 42 "$CONST_I128_SHIFT"
build_and_run const_minmax_clamp 42 "$CONST_MINMAX_CLAMP"
build_and_run_ssa const_minmax_clamp 42 "$CONST_MINMAX_CLAMP"
build_and_run const_bitset_andnot 42 "$CONST_BITSET_ANDNOT"
build_and_run_ssa const_bitset_andnot 42 "$CONST_BITSET_ANDNOT"
build_and_run const_int_to_float128 42 "$CONST_INT_TO_FLOAT128"
build_and_run_ssa const_int_to_float128 42 "$CONST_INT_TO_FLOAT128"
build_and_run const_matrix_scalar 42 "$CONST_MATRIX_SCALAR"
build_and_run_ssa const_matrix_scalar 42 "$CONST_MATRIX_SCALAR"

# Unary '~' of a narrow constant left the bits above the type width set in the
# internal image: '~u32(x)' compared as a negative i64 in 'when' conditions.
CONST_COMPLEMENT_IMAGE='package main
main :: proc() -> int {
	Y :: ~u32(0xa5f8972)
	when Y <= u32(0xf5a0768e) { A :: 1 } else { A :: 2 }
	if A != 1 { return 1 }
	B :: Y == u32(0xf5a0768d)
	if !B { return 2 }
	S :: ~i32(0)
	when S < i32(0) { D :: 1 } else { D :: 2 }
	if D != 1 { return 3 }
	if S != -1 { return 4 }
	W :: ~u8(0x0f)
	if W != 0xf0 { return 5 }
	return 42
}'
build_and_run const_complement_image 42 "$CONST_COMPLEMENT_IMAGE"
build_and_run_ssa const_complement_image 42 "$CONST_COMPLEMENT_IMAGE"

# The sign of an IEEE zero component of a complex constant is part of its
# value: (-1.5+0i)*(-1.5+0i) has -0i.  The exact-rational evaluator has no
# signed zero, so the IEEE image must survive materialization.
CONST_COMPLEX_NEG_ZERO='package main
main :: proc() -> int {
	C :: complex128(-1.5) * complex128(-1.5)
	q := C
	if transmute(u64)(imag(q)) != 0x8000000000000000 { return 1 }
	G: complex128 = C
	if transmute(u64)(imag(G)) != 0x8000000000000000 { return 2 }
	E :: complex64(-1.5) * complex64(-1.5)
	e := E
	if transmute(u32)(imag(e)) != 0x80000000 { return 3 }
	P :: complex128(1.5) * complex128(1.5)
	p := P
	if transmute(u64)(imag(p)) != 0 { return 4 }
	return 42
}'
build_and_run const_complex_neg_zero 42 "$CONST_COMPLEX_NEG_ZERO"
build_and_run_ssa const_complex_neg_zero 42 "$CONST_COMPLEX_NEG_ZERO"

flush_e2e_jobs

# Final summary: a FAIL printed above must never be hidden behind a zero exit
# status (regressions used to slip past "grep -c '^ok'" checks). Quarantined
# known failures are counted separately and listed by name.
quarantined=${#quarantine_hits[@]}
# A FAIL line whose case name is not quarantined is a real failure. The raw
# fail counter is compared too: it also covers a case that incremented it
# without a matching FAIL line.
unexpected_lines=0
if (( ${#fail_labels[@]} > 0 )); then
	for label in "${fail_labels[@]}"; do
		if ! is_quarantined "$label"; then unexpected_lines=$((unexpected_lines + 1)); fi
	done
fi
if (( quarantined > 0 )); then
	echo "e2e summary: quarantined known failures (listed, not failing the run): ${quarantine_hits[*]}"
	stale=()
	for q in "${E2E_QUARANTINE_NAMES[@]}"; do
		hit=0
		for h in "${quarantine_hits[@]}"; do
			if [[ "$h" == "$q" ]]; then hit=1; break; fi
		done
		if (( hit == 0 )); then stale+=("$q"); fi
	done
	if (( ${#stale[@]} > 0 )); then
		echo "e2e summary: stale quarantine entries (case passed; remove them): ${stale[*]}" >&2
	fi
fi
if (( fail > quarantined || unexpected_lines > 0 )); then
	echo "e2e summary: $pass ok, $fail failed, $skipped skipped, $quarantined quarantined - FAIL (exit 1)"
	exit 1
fi
echo "e2e summary: $pass ok, $fail failed, $skipped skipped, $quarantined quarantined - PASS (exit 0)"
exit 0
