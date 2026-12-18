#!/usr/bin/env bash
# Standard SSA backend benchmark for odinc.
#
# Reports, in markdown (or JSON with --json):
#   1. compile speed + SSA coverage for bst, the official core:slice test and
#      the self-host build, for the direct and the SSA backend;
#   2. runtime quality (retired instructions) of the SSA-emitted code for the
#      micro cases (fib(30), call-heavy loop, 20-value loop, 20-value straight
#      line) built direct / SSA+linear-scan / SSA+all-spilled.
#
# Everything is measured with tools the repo already needs: the built
# bin/odinc, the official Odin checkout at $ODIN_ROOT and `perf stat -e
# instructions:u`. Instruction counts are load-independent, wall times are
# not (this machine is shared): trust the ratios, not the absolute ms.
#
# Usage:
#   tools/ssa_bench.sh [--quick] [--full] [--json] [--runs N]
#                      [--workloads bst,slice,selfhost,micro] [--keep]
#
#   --quick      bst only (the e2e gate workload)
#   --full       all workloads, best of 5 instead of 3
#   --json       print one JSON object instead of markdown
#   --runs N     measured runs per compile workload/backend (default 3)
#   --workloads  comma-separated subset of bst,slice,selfhost,micro
#   --keep       keep the temporary work directory (binaries + logs)
#
# The report is written to stdout; progress and failures go to stderr:
#   TMPDIR=/var/tmp tools/ssa_bench.sh --full > docs/ssa_bench.md
#
# Set TMPDIR to a disk-backed directory when /tmp is a small tmpfs.
# ODIN_ROOT must point at an official Odin checkout (auto-detected at
# /home/server/code/Odin when unset and present).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ODINC="$ROOT/bin/odinc"
RUNS=3
QUICK=0
FULL=0
JSON=0
KEEP=0
WORKLOADS="bst,slice,selfhost,micro"

while (($#)); do
	case "$1" in
	--quick) QUICK=1 ;;
	--full) FULL=1 ;;
	--json) JSON=1 ;;
	--keep) KEEP=1 ;;
	--runs)
		RUNS="${2:-}"
		shift
		;;
	--runs=*) RUNS="${1#*=}" ;;
	--workloads)
		WORKLOADS="${2:-}"
		shift
		;;
	--workloads=*) WORKLOADS="${1#*=}" ;;
	-h | --help)
		awk 'NR > 1 { if ($0 !~ /^#/) exit; sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}"
		exit 0
		;;
	*)
		echo "ssa_bench: unknown argument '$1' (try --help)" >&2
		exit 2
		;;
	esac
	shift
done

if ((QUICK)); then
	WORKLOADS="bst"
fi
if ((FULL)); then
	RUNS=5
fi
if ! [[ "$RUNS" =~ ^[0-9]+$ ]] || ((RUNS < 1)); then
	echo "ssa_bench: --runs needs a positive integer, got '$RUNS'" >&2
	exit 2
fi

log() { echo "ssa_bench: $*" >&2; }

[[ -x "$ODINC" ]] || {
	echo "ssa_bench: $ODINC is missing - build it first with ./build.sh" >&2
	exit 1
}
if [[ -z "${ODIN_ROOT:-}" ]]; then
	if [[ -d /home/server/code/Odin ]]; then
		ODIN_ROOT=/home/server/code/Odin
		log "ODIN_ROOT not set, using $ODIN_ROOT"
	else
		echo "ssa_bench: ODIN_ROOT is not set (needed to compile programs importing core)" >&2
		exit 1
	fi
fi
export ODIN_ROOT
export ODINC_NO_CACHE=1

PERF="$(command -v perf || true)"
if [[ -z "$PERF" ]]; then
	log "perf not found: instruction counts will be reported as '-'"
fi

WORK="${TMPDIR:-/tmp}/ssa_bench.$$"
mkdir -p "$WORK/bin" "$WORK/micro" "$WORK/logs"
avail_kb="$(df -Pk "$WORK" 2>/dev/null | awk 'NR == 2 { print $4 }')"
if [[ "$avail_kb" =~ ^[0-9]+$ ]] && ((avail_kb < 1048576)); then
	log "WARNING: less than 1 GiB free under $WORK; set TMPDIR to a disk-backed directory (e.g. TMPDIR=/var/tmp)"
fi
if ((KEEP)); then
	trap 'log "kept work directory: $WORK"' EXIT
else
	trap 'rm -rf "$WORK"' EXIT
fi

want() { [[ ",$WORKLOADS," == *",$1,"* ]]; }

# ---------------------------------------------------------------------------
# measurement helpers
# ---------------------------------------------------------------------------

# min_int <current-or-empty> <candidate>
min_int() {
	if [[ -z "$1" ]]; then
		printf '%s' "$2"
	elif (($2 < $1)); then
		printf '%s' "$2"
	else
		printf '%s' "$1"
	fi
}

# perf_run <perfout> <log> <command...>
# Runs the command, writes its stderr to <log>, perf's CSV to <perfout>.
# Returns the command's exit status.
perf_run() {
	local perfout="$1" logfile="$2"
	shift 2
	local rc=0
	if [[ -n "$PERF" ]]; then
		"$PERF" stat -e instructions:u -x, -o "$perfout" "$@" >/dev/null 2>"$logfile" || rc=$?
	else
		"$@" >/dev/null 2>"$logfile" || rc=$?
	fi
	return "$rc"
}

# instructions_of <perfout>: first instructions:u count, empty if unavailable.
instructions_of() {
	[[ -f "$1" ]] || return 0
	awk -F, '$3 == "instructions:u" { gsub(/ /, "", $1); if ($1 ~ /^[0-9]+$/) { print $1; exit } }' "$1"
}

# parse_ssa <log>: sets P_EMIT P_FALL P_VREG P_SPILL P_INREG (empty for direct).
parse_ssa() {
	local line
	line="$(sed -nE 's/.*ssa backend: ([0-9]+) proc\(s\) emitted, ([0-9]+) fell back to direct, ([0-9]+) vreg\(s\), ([0-9]+) spilled, ([0-9]+) in register\(s\).*/\1 \2 \3 \4 \5/p' "$1" | tail -1)"
	P_EMIT="" P_FALL="" P_VREG="" P_SPILL="" P_INREG=""
	if [[ -n "$line" ]]; then
		read -r P_EMIT P_FALL P_VREG P_SPILL P_INREG <<<"$line"
	fi
}

fmt_instr() {
	if [[ -z "$1" ]]; then
		echo "-"
	elif (($1 >= 1000000)); then
		awk -v n="$1" 'BEGIN { printf "%.1f M", n / 1e6 }'
	else
		echo "$1"
	fi
}

fmt_pct() {
	if [[ -n "$1" && -n "$2" ]] && (($1 + $2 > 0)); then
		awk -v a="$1" -v b="$2" 'BEGIN { printf "%.1f%%", 100 * a / (a + b) }'
	else
		echo "-"
	fi
}

fmt_ratio() {
	if [[ -n "$1" && -n "$2" ]] && (($2 > 0)); then
		awk -v a="$1" -v b="$2" 'BEGIN { printf "%.2fx", a / b }'
	else
		echo "-"
	fi
}

json_num() {
	if [[ -n "$1" ]]; then printf '%s' "$1"; else printf 'null'; fi
}
json_str() { printf '"%s"' "$1"; }
json_num_or_str() {
	if [[ "$1" =~ ^-?[0-9]+$ ]]; then printf '%s' "$1"; else json_str "$1"; fi
}
json_ratio() {
	if [[ -n "$1" && -n "$2" ]] && (($2 > 0)); then
		awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f", a / b }'
	else
		printf 'null'
	fi
}

join_by() {
	local sep="$1"
	shift
	local out="" first=1 x
	for x in "$@"; do
		if ((first)); then
			out="$x"
			first=0
		else
			out+="$sep$x"
		fi
	done
	printf '%s' "$out"
}

# ---------------------------------------------------------------------------
# environment
# ---------------------------------------------------------------------------
DATE_STR="$(date -u '+%Y-%m-%d %H:%M UTC')"
ODINC_VERSION="$("$ODINC" version 2>/dev/null | head -1 || true)"
GIT_REV="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
CPU="$(awk -F': ' '/^model name/ { print $2; exit }' /proc/cpuinfo 2>/dev/null || true)"
[[ -n "$CPU" ]] || CPU="unknown CPU"
CORES="$(nproc 2>/dev/null || echo '?')"
KERNEL="$(uname -sr)"

log "compiler $ODINC_VERSION ($GIT_REV), runs=$RUNS, workloads=$WORKLOADS"

# ---------------------------------------------------------------------------
# 1. compile speed + coverage
# ---------------------------------------------------------------------------
declare -A C_WALL C_INSTR C_EMIT C_FALL C_VREG C_SPILL C_INREG C_RC
COMPILE_NAMES=()
COMPILE_SOURCES=()

SLICE_SRC="${ODINC_BENCH_SLICE_SRC:-/tmp/opencode/offtests2/slice.odin}"

resolve_slice() {
	if [[ -f "$SLICE_SRC" ]]; then
		return 0
	fi
	local official="$ODIN_ROOT/tests/core/slice"
	if [[ -d "$official" ]]; then
		SLICE_SRC="$WORK/slice.odin"
		log "regenerating the official core:slice test into $SLICE_SRC"
		python3 "$ROOT/tools/mk_official_test.py" "$official" "$SLICE_SRC" >&2
		return 0
	fi
	return 1
}

bench_compile() { # <name> <source>
	local name="$1" src="$2" backend key out rc r t0 t1 ms
	for backend in direct ssa; do
		key="$name:$backend"
		out="$WORK/bin/${name}_${backend}"
		local args=(build "$src" -no-cache -show-timings -o "$out")
		if [[ "$backend" == ssa ]]; then
			args+=(-backend:ssa)
		fi
		log "compile $name [$backend]"
		# one warmup run so page-cache effects do not land on the first measured run
		rc=0
		"$ODINC" "${args[@]}" >/dev/null 2>"$WORK/logs/${name}_${backend}.warm.log" || rc=$?
		C_RC[$key]=$rc
		if ((rc != 0)); then
			log "WARNING: $name [$backend] failed to compile (exit $rc), see the log with --keep"
			tail -n 5 "$WORK/logs/${name}_${backend}.warm.log" 2>/dev/null | sed 's/^/  | /' >&2 || true
			continue
		fi
		C_WALL[$key]=""
		for ((r = 1; r <= RUNS; r++)); do
			t0=$(date +%s%N)
			rc=0
			"$ODINC" "${args[@]}" >/dev/null 2>"$WORK/logs/${name}_${backend}.${r}.log" || rc=$?
			t1=$(date +%s%N)
			((rc == 0)) || C_RC[$key]=$rc
			ms=$(((t1 - t0) / 1000000))
			C_WALL[$key]="$(min_int "${C_WALL[$key]:-}" "$ms")"
		done
		perf_run "$WORK/logs/${name}_${backend}.perf" "$WORK/logs/${name}_${backend}.perf.log" \
			"$ODINC" "${args[@]}" || C_RC[$key]=$?
		C_INSTR[$key]="$(instructions_of "$WORK/logs/${name}_${backend}.perf")"
		parse_ssa "$WORK/logs/${name}_${backend}.perf.log"
		C_EMIT[$key]="$P_EMIT"
		C_FALL[$key]="$P_FALL"
		C_VREG[$key]="$P_VREG"
		C_SPILL[$key]="$P_SPILL"
		C_INREG[$key]="$P_INREG"
	done
	COMPILE_NAMES+=("$name")
	COMPILE_SOURCES+=("$src")
}

if want bst; then
	bench_compile bst "$ROOT/tests/src/bst.odin"
fi
if want slice; then
	if resolve_slice; then
		bench_compile slice "$SLICE_SRC"
	else
		log "WARNING: core:slice test file not found (set ODINC_BENCH_SLICE_SRC or ODIN_ROOT); skipping"
	fi
fi
if want selfhost; then
	bench_compile selfhost "$ROOT/cmd/odinc/main.odin"
fi

# ---------------------------------------------------------------------------
# 2. runtime quality of the emitted code
# ---------------------------------------------------------------------------
declare -A R_INSTR R_EXIT R_EMIT R_FALL R_VREG R_SPILL R_INREG R_BUILD_RC
RUNTIME_NAMES=()
RUNTIME_VARIANTS=(direct linear spill)
RUNTIME_AGREE=()

bench_runtime() {
	local prog name variant flags key bin rc
	for prog in "$ROOT"/tools/ssa_bench/runtime/*.odin; do
		[[ -f "$prog" ]] || continue
		name="$(basename "$prog" .odin)"
		RUNTIME_NAMES+=("$name")
		log "runtime $name"
		for variant in "${RUNTIME_VARIANTS[@]}"; do
			key="$name:$variant"
			bin="$WORK/micro/${name}_${variant}"
			flags=()
			case "$variant" in
			direct) ;;
			linear) flags=(-backend:ssa) ;;
			spill) flags=(-backend:ssa -ssa-regalloc:spill) ;;
			esac
			rc=0
			"$ODINC" build "$prog" -no-cache -show-timings ${flags[@]+"${flags[@]}"} -o "$bin" \
				>/dev/null 2>"$WORK/logs/micro_${name}_${variant}.build.log" || rc=$?
			R_BUILD_RC[$key]=$rc
			if ((rc != 0)); then
				log "WARNING: micro $name [$variant] failed to build (exit $rc)"
				continue
			fi
			parse_ssa "$WORK/logs/micro_${name}_${variant}.build.log"
			R_EMIT[$key]="$P_EMIT"
			R_FALL[$key]="$P_FALL"
			R_VREG[$key]="$P_VREG"
			R_SPILL[$key]="$P_SPILL"
			R_INREG[$key]="$P_INREG"
			rc=0
			perf_run "$WORK/logs/micro_${name}_${variant}.perf" "$WORK/logs/micro_${name}_${variant}.run.log" \
				"$bin" || rc=$?
			R_EXIT[$key]=$rc
			R_INSTR[$key]="$(instructions_of "$WORK/logs/micro_${name}_${variant}.perf")"
		done
		local d="${R_EXIT[$name:direct]:-}" l="${R_EXIT[$name:linear]:-}" s="${R_EXIT[$name:spill]:-}"
		local agree="agree ($d)"
		if [[ "$d" != "$l" || "$d" != "$s" ]]; then
			agree="NO (direct=$d linear=$l spill=$s)"
			log "WARNING: $name exit codes disagree: $agree"
		fi
		RUNTIME_AGREE+=("$agree")
	done
}

if want micro; then
	bench_runtime
fi

# ---------------------------------------------------------------------------
# report
# ---------------------------------------------------------------------------
overall_emit=0
overall_fall=0
for name in "${COMPILE_NAMES[@]+"${COMPILE_NAMES[@]}"}"; do
	for backend in direct ssa; do
		key="$name:$backend"
		if [[ -n "${C_EMIT[$key]:-}" ]]; then
			overall_emit=$((overall_emit + C_EMIT[$key]))
			overall_fall=$((overall_fall + C_FALL[$key]))
		fi
	done
done

if ((JSON)); then
	json_sep=$',\n    '
	compile_entries=()
	for i in "${!COMPILE_NAMES[@]}"; do
		name="${COMPILE_NAMES[$i]}"
		d="$name:direct"
		s="$name:ssa"
		direct_obj="$(printf '{"wall_ms":%s,"instructions":%s,"exit":%s,"procs":null,"fallbacks":null,"coverage_pct":null,"vregs":null,"spilled":null,"in_regs":null}' \
			"$(json_num "${C_WALL[$d]:-}")" "$(json_num "${C_INSTR[$d]:-}")" "$(json_num "${C_RC[$d]:-}")")"
		ssa_obj="$(printf '{"wall_ms":%s,"instructions":%s,"exit":%s,"procs":%s,"fallbacks":%s,"coverage_pct":%s,"vregs":%s,"spilled":%s,"in_regs":%s}' \
			"$(json_num "${C_WALL[$s]:-}")" "$(json_num "${C_INSTR[$s]:-}")" "$(json_num "${C_RC[$s]:-}")" \
			"$(json_num "${C_EMIT[$s]:-}")" "$(json_num "${C_FALL[$s]:-}")" \
			"$(if [[ -n "${C_EMIT[$s]:-}" ]]; then awk -v a="${C_EMIT[$s]}" -v b="${C_FALL[$s]:-0}" 'BEGIN { printf "%.1f", 100 * a / (a + b) }'; else printf null; fi)" \
			"$(json_num "${C_VREG[$s]:-}")" "$(json_num "${C_SPILL[$s]:-}")" "$(json_num "${C_INREG[$s]:-}")")"
		compile_entries+=("$(printf '{"workload":%s,"source":%s,"direct":%s,"ssa":%s,"ratios":{"wall":%s,"instructions":%s}}' \
			"$(json_str "$name")" "$(json_str "${COMPILE_SOURCES[$i]}")" "$direct_obj" "$ssa_obj" \
			"$(json_ratio "${C_WALL[$s]:-}" "${C_WALL[$d]:-}")" "$(json_ratio "${C_INSTR[$s]:-}" "${C_INSTR[$d]:-}")")")
	done
	runtime_entries=()
	for i in "${!RUNTIME_NAMES[@]}"; do
		name="${RUNTIME_NAMES[$i]}"
		variant_obj() {
			local key="$name:$1"
			printf '{"instructions":%s,"exit":%s,"procs":%s,"fallbacks":%s,"vregs":%s,"spilled":%s,"in_regs":%s,"build_exit":%s}' \
				"$(json_num "${R_INSTR[$key]:-}")" "$(json_num "${R_EXIT[$key]:-}")" \
				"$(json_num "${R_EMIT[$key]:-}")" "$(json_num "${R_FALL[$key]:-}")" \
				"$(json_num "${R_VREG[$key]:-}")" "$(json_num "${R_SPILL[$key]:-}")" \
				"$(json_num "${R_INREG[$key]:-}")" "$(json_num "${R_BUILD_RC[$key]:-}")"
		}
		runtime_entries+=("$(printf '{"program":%s,"direct":%s,"ssa_linear":%s,"ssa_spill":%s,"exit_agrees":%s}' \
			"$(json_str "$name")" "$(variant_obj direct)" "$(variant_obj linear)" "$(variant_obj spill)" \
			"$(if [[ "${RUNTIME_AGREE[$i]}" == agree* ]]; then printf true; else printf false; fi)")")
	done
	printf '{\n'
	printf '  "tool": "tools/ssa_bench.sh",\n'
	printf '  "generated": %s,\n' "$(json_str "$DATE_STR")"
	printf '  "odinc": {"version": %s, "git": %s},\n' "$(json_str "$ODINC_VERSION")" "$(json_str "$GIT_REV")"
	printf '  "host": {"cpu": %s, "cores": %s, "kernel": %s},\n' "$(json_str "$CPU")" "$(json_num_or_str "$CORES")" "$(json_str "$KERNEL")"
	printf '  "runs": %s,\n' "$RUNS"
	printf '  "compile": [%s],\n' "$(join_by "$json_sep" "${compile_entries[@]+"${compile_entries[@]}"}")"
	printf '  "runtime": [%s]\n' "$(join_by "$json_sep" "${runtime_entries[@]+"${runtime_entries[@]}"}")"
	printf '}\n'
	exit 0
fi

cat <<EOF
# SSA backend benchmark report

Generated by \`tools/ssa_bench.sh\` on $DATE_STR.

- **odinc**: $ODINC_VERSION ($GIT_REV)
- **host**: $CPU, $CORES cores, $KERNEL
- **runs**: best of $RUNS per compile measurement (wall time); instruction counts from one \`perf stat -e instructions:u\` run per binary
- **flags**: \`-no-cache\`, SSA at the defaults (\`-ssa-regalloc:linear\`, \`-ssa-passes:basic\`); the all-spilled reference adds \`-ssa-regalloc:spill\`
- **regenerate**: \`tools/ssa_bench.sh --full > docs/ssa_bench.md\` (set \`TMPDIR\` to a disk-backed directory if \`/tmp\` is a small tmpfs)

## Summary

EOF

summary_lines=()
for name in "${COMPILE_NAMES[@]+"${COMPILE_NAMES[@]}"}"; do
	d="$name:direct"
	s="$name:ssa"
	summary_lines+=("$(printf '| %s | %s | %s | %s | %s | %s |' "$name" \
		"$(fmt_pct "${C_EMIT[$s]:-}" "${C_FALL[$s]:-}")" \
		"$(fmt_ratio "${C_INSTR[$s]:-}" "${C_INSTR[$d]:-}")" \
		"$(fmt_ratio "${C_WALL[$s]:-}" "${C_WALL[$d]:-}")" \
		"$(fmt_instr "${C_INSTR[$d]:-}")" \
		"$(fmt_instr "${C_INSTR[$s]:-}")")")
done
if ((${#summary_lines[@]})); then
	echo "| workload | SSA coverage | compile cost SSA/direct | wall SSA/direct | direct instr | SSA instr |"
	echo "|---|---|---|---|---|---|"
	printf '%s\n' "${summary_lines[@]}"
	echo
fi
if ((overall_emit + overall_fall > 0)); then
	echo "- Overall SSA coverage across the compile workloads: $(fmt_pct "$overall_emit" "$overall_fall") ($overall_emit of $((overall_emit + overall_fall)) procs)."
fi
if ((${#RUNTIME_NAMES[@]})); then
	runtime_summary=()
	for name in "${RUNTIME_NAMES[@]}"; do
		runtime_summary+=("$name $(fmt_ratio "${R_INSTR[$name:linear]:-}" "${R_INSTR[$name:direct]:-}")/$(fmt_ratio "${R_INSTR[$name:spill]:-}" "${R_INSTR[$name:direct]:-}")")
	done
	echo "- Runtime instruction ratio SSA+linear/SSA+spill vs direct: $(join_by ", " "${runtime_summary[@]}")."
fi
echo
echo "## Compile speed and coverage"
echo
echo "Wall time is the best of $RUNS runs of the whole \`odinc build\` process; instructions are retired user instructions of one run. Coverage is SSA-emitted procedures over SSA-emitted plus fell-back-to-direct."
echo
echo "| workload | backend | wall best-of-$RUNS (ms) | instructions | SSA procs | fell back | coverage | vregs | spilled | in regs |"
echo "|---|---|---|---|---|---|---|---|---|---|"
for name in "${COMPILE_NAMES[@]+"${COMPILE_NAMES[@]}"}"; do
	for backend in direct ssa; do
		key="$name:$backend"
		if [[ "${C_RC[$key]:-0}" != 0 ]]; then
			printf '| %s | %s | FAILED (exit %s) | - | - | - | - | - | - | - |\n' "$name" "$backend" "${C_RC[$key]}"
			continue
		fi
		printf '| %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |\n' "$name" "$backend" \
			"${C_WALL[$key]:--}" "$(fmt_instr "${C_INSTR[$key]:-}")" \
			"${C_EMIT[$key]:--}" "${C_FALL[$key]:--}" "$(fmt_pct "${C_EMIT[$key]:-}" "${C_FALL[$key]:-}")" \
			"${C_VREG[$key]:--}" "${C_SPILL[$key]:--}" "${C_INREG[$key]:--}"
	done
done
echo
for i in "${!COMPILE_NAMES[@]}"; do
	echo "- \`${COMPILE_NAMES[$i]}\`: \`${COMPILE_SOURCES[$i]}\`"
done
echo
echo "## Runtime quality (micro cases)"
echo
echo "Each program is built with the direct emitter, with SSA + linear-scan allocation, and with SSA + the all-spilled reference allocator, then run under \`perf stat -e instructions:u\`. Lower is better; exit codes are the program's result (low 8 bits) and must agree across the three builds."
echo
echo "| program | direct | SSA+linear | SSA+spill | linear/direct | spill/direct | exit codes |"
echo "|---|---|---|---|---|---|---|"
for i in "${!RUNTIME_NAMES[@]}"; do
	name="${RUNTIME_NAMES[$i]}"
	printf '| %s | %s | %s | %s | %s | %s | %s |\n' "$name" \
		"$(fmt_instr "${R_INSTR[$name:direct]:-}")" \
		"$(fmt_instr "${R_INSTR[$name:linear]:-}")" \
		"$(fmt_instr "${R_INSTR[$name:spill]:-}")" \
		"$(fmt_ratio "${R_INSTR[$name:linear]:-}" "${R_INSTR[$name:direct]:-}")" \
		"$(fmt_ratio "${R_INSTR[$name:spill]:-}" "${R_INSTR[$name:direct]:-}")" \
		"${RUNTIME_AGREE[$i]}"
done
echo
echo "SSA coverage and allocation of the micro builds:"
echo
echo "| program | variant | SSA procs | fell back | coverage | vregs | spilled | in regs |"
echo "|---|---|---|---|---|---|---|---|"
for name in "${RUNTIME_NAMES[@]}"; do
	for variant in linear spill; do
		key="$name:$variant"
		printf '| %s | %s | %s | %s | %s | %s | %s | %s |\n' "$name" "$variant" \
			"${R_EMIT[$key]:--}" "${R_FALL[$key]:--}" "$(fmt_pct "${R_EMIT[$key]:-}" "${R_FALL[$key]:-}")" \
			"${R_VREG[$key]:--}" "${R_SPILL[$key]:--}" "${R_INREG[$key]:--}"
	done
done
echo
cat <<'EOF'
## Method

- Compile workloads: `bst` is the e2e gate program, `slice` is the merged
  official `core:slice` test (regenerated with `tools/mk_official_test.py`
  when the cached copy is missing), `selfhost` is `odinc build
  cmd/odinc/main.odin` - the compiler building itself.
- The direct and SSA backends compile the identical source with the same
  frontend, so the instruction ratio isolates backend cost; it is
  load-independent. Wall times are for orientation only on a shared machine.
- The SSA backend falls back per procedure (see `docs/ssa_backend_status.md`),
  so coverage matters as much as cost: a workload can be cheaper simply by
  emitting less through SSA.
- Micro programs live in `tools/ssa_bench/runtime/` and mirror the cases in
  `docs/ssa_backend_status.md`: recursive `fib(30)`, a call-heavy loop, a
  20-live-value loop body and a 20-live-value straight line. Their exit
  codes are compared across backends, and a mismatch is reported, never
  hidden.
EOF
