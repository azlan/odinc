#!/usr/bin/env bash
# Chunked differential harness for long official Odin test suites.
#
# tools/mk_official_test.py merges an official tests/core/<pkg> directory into
# one program. This driver splits that program into N chunks, builds and runs
# each chunk with the official compiler (oracle) and with odinc, then compares
# the concatenated output. Long suites (compress: 691 s oracle + 1306 s odinc
# across 16 chunks) exceed a single-run timeout, where a timeout hides both the
# tests that already passed and the first failing test. Chunks make those
# suites auditable: each chunk has its own timeout, exit codes and diff.
# tools/official_chunks_compress_result.md is a full compress run.
#
# Usage: tools/official_chunks.sh [options] <official-test-dir>
#
# Options:
#   --chunks N          number of chunks (default 8)
#   --timeout SECS      per chunk run timeout (default 900)
#   --build-timeout S   per chunk build timeout (default 300)
#   --timings FILE      per-test timings for balanced chunks
#   --timing-pass       run the oracle chunks once with MERGE_TIME and merge
#                       per-test timings into --timings FILE (default
#                       <workdir>/timings.tsv), then rerun with --timings FILE
#                       to get balanced chunks
#   --only LIST         chunk numbers to run, 1-based, e.g. 1,3,5-8
#   --jobs N            chunks processed in parallel (default 1)
#   --workdir DIR       artifact directory (default /var/tmp/official_chunks/<name>)
#   --odin PATH         official odin binary (default $ODIN or odin in PATH)
#   --odin-root PATH    official Odin checkout (default $ODIN_ROOT)
#   --odinc PATH        odinc binary (default <repo>/bin/odinc)
#   --strict            exit 1 when a chunk diverges (default: informational)
#   --no-cache          rebuild chunk binaries instead of reusing them
#   --refresh           regenerate chunk sources (e.g. after timings changed)
#   -h, --help          show this help
#
# Per chunk the workdir keeps: tree/.../chunk_KofN.odin (mirrored next to the
# test assets so #load keeps working), a shared manifest.tsv with the test
# order and chunk assignment, cached oracle/odinc binaries keyed by
# source+binary hash, build logs and *.out/*.err. Output of a run is one line
# per chunk (build/run exit code, wall time, match), then the diff summary.
#
# Examples:
#   # audit pass with 8 count-balanced chunks, keeping per-test timings:
#   tools/official_chunks.sh --chunks 8 --timing-pass \
#       /home/server/code/Odin/tests/core/compress
#   # balanced rerun of only chunks 1-4, two at a time:
#   tools/official_chunks.sh --chunks 8 --timings /var/tmp/official_chunks/compress/timings.tsv \
#       --only 1-4 --jobs 2 /home/server/code/Odin/tests/core/compress
#
# Requires bash, python3, timeout and diff. Exit: 0 when the chunks agree (or
# without --strict on divergence), 1 on divergence with --strict, 2 on a
# harness/setup error.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)

CHUNKS=8
TIMEOUT=900
BUILD_TIMEOUT=300
TIMINGS=""
TIMING_PASS=0
ONLY=""
JOBS=1
WORKDIR=""
ODIN_BIN="${ODIN:-}"
ODIN_ROOT_DIR="${ODIN_ROOT:-}"
ODINC="$ROOT/bin/odinc"
STRICT=0
NO_CACHE=0
REFRESH=0
DIR=""

usage() {
	awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
}

while [ $# -gt 0 ]; do
	case "$1" in
	--chunks) CHUNKS="$2"; shift ;;
	--timeout) TIMEOUT="$2"; shift ;;
	--build-timeout) BUILD_TIMEOUT="$2"; shift ;;
	--timings) TIMINGS="$2"; shift ;;
	--timing-pass) TIMING_PASS=1 ;;
	--only) ONLY="$2"; shift ;;
	--jobs) JOBS="$2"; shift ;;
	--workdir) WORKDIR="$2"; shift ;;
	--odin) ODIN_BIN="$2"; shift ;;
	--odin-root) ODIN_ROOT_DIR="$2"; shift ;;
	--odinc) ODINC="$2"; shift ;;
	--strict) STRICT=1 ;;
	--no-cache) NO_CACHE=1 ;;
	--refresh) REFRESH=1 ;;
	-h | --help) usage; exit 0 ;;
	-*) echo "official_chunks: unknown option '$1' (try --help)" >&2; exit 2 ;;
	*) DIR="$1" ;;
	esac
	shift
done

if [ -z "$DIR" ] || [ ! -d "$DIR" ]; then
	echo "official_chunks: expected an official test directory (try --help)" >&2
	exit 2
fi
if [ "$TIMING_PASS" = 1 ] && [ -z "$TIMINGS" ]; then
	echo "official_chunks: --timing-pass needs --timings FILE" >&2
	exit 2
fi
for tool in python3 timeout diff sha256sum; do
	command -v "$tool" >/dev/null 2>&1 || { echo "official_chunks: missing $tool" >&2; exit 2; }
done
if [ -z "$ODIN_BIN" ]; then
	ODIN_BIN=$(command -v odin 2>/dev/null || true)
fi
if [ -z "$ODIN_BIN" ] || [ ! -x "$ODIN_BIN" ]; then
	echo "official_chunks: no official odin binary (use --odin or \$ODIN)" >&2
	exit 2
fi
if [ -z "$ODIN_ROOT_DIR" ]; then
	candidate=$(cd "$(dirname "$ODIN_BIN")" && pwd)
	if [ -d "$candidate/core" ]; then ODIN_ROOT_DIR="$candidate"; fi
fi
if [ -n "$ODIN_ROOT_DIR" ]; then export ODIN_ROOT="$ODIN_ROOT_DIR"; fi
if [ ! -x "$ODINC" ]; then
	echo "official_chunks: odinc not found at '$ODINC' (run ./build.sh or use --odinc)" >&2
	exit 2
fi

if [[ $DIR == "$ODIN_ROOT_DIR"/* ]]; then
	rel=${DIR#"$ODIN_ROOT_DIR"/}
else
	rel=$(basename "$DIR")
fi
name=${rel#tests/core/}
name=${name//\//_}
if [ -z "$WORKDIR" ]; then
	WORKDIR="/var/tmp/official_chunks/$name"
fi
mkdir -p "$WORKDIR" || exit 2

# #load paths resolve relative to the merged source file, and official tests
# use both "vector.bin" (same dir) and "../assets/..." (sibling of the test
# dir). Mirror the test dir's ancestor tree with symlinks and put the merged
# sources inside it, so every relative path resolves like at the original spot.
if [[ -n "$ODIN_ROOT_DIR" && $DIR == "$ODIN_ROOT_DIR"/* ]]; then
	MIRROR_ANCHOR="$ODIN_ROOT_DIR"
else
	MIRROR_ANCHOR=$(dirname "$DIR")
fi
MIRROR="$WORKDIR/tree"
mirror_rel=${DIR#"$MIRROR_ANCHOR"/}
mirror_dst="$MIRROR"
mirror_src="$MIRROR_ANCHOR"
while [ -n "$mirror_rel" ]; do
	mkdir -p "$mirror_dst"
	comp=${mirror_rel%%/*}
	if [ "$comp" = "$mirror_rel" ]; then mirror_rest=""; else mirror_rest=${mirror_rel#*/}; fi
	for entry in "$mirror_src"/*; do
		[ -e "$entry" ] || continue
		[ "$(basename "$entry")" = "$comp" ] && continue
		ln -sfn "$entry" "$mirror_dst/$(basename "$entry")"
	done
	mkdir -p "$mirror_dst/$comp"
	mirror_dst="$mirror_dst/$comp"
	mirror_src="$mirror_src/$comp"
	mirror_rel="$mirror_rest"
done
for entry in "$DIR"/*; do
	[ -e "$entry" ] || continue
	case "$entry" in *.odin) continue ;; esac
	ln -sfn "$entry" "$mirror_dst/$(basename "$entry")"
done
SRC_DIR="$mirror_dst"

expand_only() {
	local spec=${1//,/ } tok a b i out=""
	for tok in $spec; do
		case "$tok" in
		*-*)
			a=${tok%-*}
			b=${tok#*-}
			for ((i = a; i <= b; i++)); do out+=" $i"; done
			;;
		*) out+=" $tok" ;;
		esac
	done
	echo "$out"
}

if [ -n "$ONLY" ]; then
	RAN_SPEC=$(expand_only "$ONLY")
else
	RAN_SPEC=$(seq 1 "$CHUNKS" | tr '\n' ' ')
fi
RAN=()
for k in $RAN_SPEC; do
	if ! [[ $k =~ ^[0-9]+$ ]] || [ "$k" -lt 1 ] || [ "$k" -gt "$CHUNKS" ]; then
		echo "official_chunks: bad chunk number '$k' (1..$CHUNKS)" >&2
		exit 2
	fi
	RAN+=("$k")
done
if [ ${#RAN[@]} -eq 0 ]; then
	echo "official_chunks: no chunks selected" >&2
	exit 2
fi

hash_key() { sha256sum | cut -d' ' -f1; }

gen_chunk() { # k source [timed:0|1]
	local k=$1 src=$2 timed=${3:-0}
	if [ "$REFRESH" = 0 ] && [ -s "$src" ] && { [ -z "$TIMINGS" ] || [ ! "$TIMINGS" -nt "$src" ]; }; then
		return 0
	fi
	local args=(--chunk "$k" "$CHUNKS" --manifest "$WORKDIR/manifest.tsv")
	[ -n "$TIMINGS" ] && args+=(--timings "$TIMINGS")
	if [ "$timed" = 1 ]; then
		MERGE_TIME=1 python3 "$ROOT/tools/mk_official_test.py" "${args[@]}" "$DIR" "$src" >"${src%.odin}.gen" 2>&1
	else
		python3 "$ROOT/tools/mk_official_test.py" "${args[@]}" "$DIR" "$src" >"${src%.odin}.gen" 2>&1
	fi
}

chunk_src() { # k [timed]
	local suffix=""
	[ "${2:-0}" = 1 ] && suffix=".timed"
	echo "$SRC_DIR/chunk_${1}of${CHUNKS}${suffix}.odin"
}

# Generate the selected chunk sources up front, sequentially: generation writes
# the shared manifest and is cheap compared to building/running.
prepare_sources() { # [timed]
	local timed=${1:-0} k src
	for k in "${RAN[@]}"; do
		src=$(chunk_src "$k" "$timed")
		gen_chunk "$k" "$src" "$timed"
		if [ ! -s "$src" ]; then
			echo "official_chunks: failed to generate $src:" >&2
			cat "${src%.odin}.gen" >&2
		fi
	done
}

# build_cached <k> <tag> <mode:oracle|odinc> <compiler> [timed]
# Prints: cached | ok | fail. Binary at <workdir>/<tag>_<k>.bin.
build_cached() {
	local k=$1 tag=$2 mode=$3 compiler=$4 timed=${5:-0}
	local src
	src=$(chunk_src "$k" "$timed")
	local key
	key=$({ sha256sum "$src"; sha256sum "$compiler"; printf '%s\n' "${ODIN_ROOT:-}"; } | hash_key)
	local kf="$WORKDIR/${tag}_${k}.key" bf="$WORKDIR/${tag}_${k}.bin" log="$WORKDIR/${tag}_${k}.build.log"
	if [ "$NO_CACHE" = 0 ] && [ -x "$bf" ] && [ -f "$kf" ] && [ "$(cat "$kf")" = "$key" ]; then
		printf 'cached'
		return 0
	fi
	local tmp="$bf.tmp.$$"
	if [ "$mode" = oracle ]; then
		timeout "$BUILD_TIMEOUT" "$compiler" build "$src" -file -out:"$tmp" >"$log" 2>&1
	else
		ODINC_NO_CACHE=1 timeout "$BUILD_TIMEOUT" "$compiler" build "$src" -o "$tmp" >"$log" 2>&1
	fi
	if [ $? -eq 0 ] && [ -x "$tmp" ]; then
		mv "$tmp" "$bf"
		printf '%s\n' "$key" >"$kf"
		printf 'ok'
	else
		rm -f "$tmp"
		printf 'fail'
		return 1
	fi
}

run_bin() { # timeout bin out err -> "rc secs"
	local t=$1 bin=$2 out=$3 err=$4 start end rc
	start=$(date +%s)
	timeout "$t" "$bin" >"$out" 2>"$err"
	rc=$?
	end=$(date +%s)
	printf '%s %s' "$rc" "$((end - start))"
}

run_chunk() { # k
	local k=$1
	local src
	src=$(chunk_src "$k")
	if [ ! -s "$src" ]; then
		printf '%s\tgen_fail\t-\t0\t-\t-\t0\tDIFF\n' "$k" >"$WORKDIR/chunk_${k}.status"
		return
	fi
	local ob or_ osec cb cr csec match=-
	ob=$(build_cached "$k" oracle oracle "$ODIN_BIN") || ob=fail
	or_=skip
	osec=0
	if [ "$ob" != fail ]; then
		read -r or_ osec <<<"$(run_bin "$TIMEOUT" "$WORKDIR/oracle_${k}.bin" "$WORKDIR/oracle_${k}.out" "$WORKDIR/oracle_${k}.err")"
	fi
	cb=$(build_cached "$k" odinc odinc "$ODINC") || cb=fail
	cr=skip
	csec=0
	if [ "$cb" != fail ]; then
		read -r cr csec <<<"$(run_bin "$TIMEOUT" "$WORKDIR/odinc_${k}.bin" "$WORKDIR/odinc_${k}.out" "$WORKDIR/odinc_${k}.err")"
	fi
	if [ "$ob" = fail ] || [ "$cb" = fail ]; then
		match=DIFF
	elif [ "$or_" != skip ] && [ "$cr" != skip ]; then
		if cmp -s "$WORKDIR/oracle_${k}.out" "$WORKDIR/odinc_${k}.out"; then
			match=match
		else
			match=DIFF
		fi
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$k" "$ob" "$or_" "$osec" "$cb" "$cr" "$csec" "$match" >"$WORKDIR/chunk_${k}.status"
}

run_timing_chunk() { # k
	local k=$1
	local src
	src=$(chunk_src "$k" 1)
	if [ ! -s "$src" ]; then
		printf '%s\tgen_fail\n' "$k" >"$WORKDIR/timing_${k}.status"
		return
	fi
	local tb
	tb=$(build_cached "$k" timing oracle "$ODIN_BIN" 1) || tb=fail
	if [ "$tb" = fail ]; then
		printf '%s\tbuild_fail\n' "$k" >"$WORKDIR/timing_${k}.status"
		return
	fi
	local rc secs
	read -r rc secs <<<"$(run_bin "$TIMEOUT" "$WORKDIR/timing_${k}.bin" "$WORKDIR/timing_${k}.out" "$WORKDIR/timing_${k}.err")"
	printf '%s\t%s\t%s\n' "$k" "$rc" "$secs" >"$WORKDIR/timing_${k}.status"
}

pool() { # function chunk...
	local fn=$1
	shift
	local running=0 k
	for k in "$@"; do
		"$fn" "$k" &
		running=$((running + 1))
		if [ "$running" -ge "$JOBS" ]; then
			wait -n
			running=$((running - 1))
		fi
	done
	wait
}

start_all=$(date +%s)

if [ "$TIMING_PASS" = 1 ]; then
	echo "official_chunks: $name timing pass on ${#RAN[@]}/${CHUNKS} chunks (oracle only, MERGE_TIME)"
	prepare_sources 1
	pool run_timing_chunk "${RAN[@]}"
	tmp="$TIMINGS.tmp.$$"
	{
		[ -f "$TIMINGS" ] && cat "$TIMINGS"
		for k in "${RAN[@]}"; do
			grep -h '^TIME ' "$WORKDIR/timing_${k}.err" 2>/dev/null | awk '{ printf "%s\t%.9f\n", $2, $3 / 1000000000 }'
		done
	} | awk -F'\t' 'NF >= 2 && $2 != "" { t[$1] = $2 } END { for (n in t) printf "%s\t%s\n", n, t[n] }' | sort >"$tmp"
	mv "$tmp" "$TIMINGS"
	echo "official_chunks: $(wc -l <"$TIMINGS") per-test timings in $TIMINGS"
	echo "official_chunks: rerun with --timings $TIMINGS for balanced chunks"
fi

echo "official_chunks: $name, ${#RAN[@]}/${CHUNKS} chunks, jobs=$JOBS, workdir=$WORKDIR"
prepare_sources 0
pool run_chunk "${RAN[@]}"
total_secs=$(( $(date +%s) - start_all ))

# ---------------------------------------------------------------------------
# Summary

printf '%-7s %-26s %-26s %s\n' CHUNK ORACLE ODINC MATCH
otot=0 ctot=0 ofail=0 cfail=0 mismatches=() ran=()
for k in "${RAN[@]}"; do
	if [ ! -f "$WORKDIR/chunk_${k}.status" ]; then
		printf '%-7s %s\n' "$k/$CHUNKS" "no status (chunk crashed?)"
		mismatches+=("$k")
		continue
	fi
	IFS=$'\t' read -r _ ob or_ osec cb cr csec match <"$WORKDIR/chunk_${k}.status"
	ran+=("$k")
	[ "$osec" != "-" ] && otot=$((otot + osec))
	[ "$csec" != "-" ] && ctot=$((ctot + csec))
	[ -f "$WORKDIR/oracle_${k}.out" ] && ofail=$((ofail + $(grep -c '^FAILTEST' "$WORKDIR/oracle_${k}.out" || true)))
	[ -f "$WORKDIR/odinc_${k}.out" ] && cfail=$((cfail + $(grep -c '^FAILTEST' "$WORKDIR/odinc_${k}.out" || true)))
	[ "$match" = DIFF ] && mismatches+=("$k")
	printf '%-7s %-26s %-26s %s\n' "$k/$CHUNKS" "build $ob  run $or_ ${osec}s" "build $cb  run $cr ${csec}s" "$match"
done

# Concatenate chunk output in chunk order and diff it.
: >"$WORKDIR/oracle.all.out"
: >"$WORKDIR/odinc.all.out"
for k in "${ran[@]}"; do
	cat "$WORKDIR/oracle_${k}.out" >>"$WORKDIR/oracle.all.out" 2>/dev/null
	cat "$WORKDIR/odinc_${k}.out" >>"$WORKDIR/odinc.all.out" 2>/dev/null
done
diff -u "$WORKDIR/oracle.all.out" "$WORKDIR/odinc.all.out" >"$WORKDIR/diff.txt"
diff_lines=$(wc -l <"$WORKDIR/diff.txt")

echo
echo "oracle: ${#ran[@]} chunks, ${otot}s wall, $ofail failing tests"
echo "odinc:  ${#ran[@]} chunks, ${ctot}s wall, $cfail failing tests"
if [ ${#mismatches[@]} -eq 0 ]; then
	echo "diff: outputs identical across all chunks ($diff_lines diff lines)"
	echo "$name CHUNKED PASS (${#ran[@]}/${#RAN[@]} chunks, total ${total_secs}s)"
	exit 0
fi
echo "diff: ${#mismatches[@]} mismatching chunk(s): ${mismatches[*]} ($diff_lines diff lines, see $WORKDIR/diff.txt)"
first=${mismatches[0]}
echo "first mismatch: chunk $first/$CHUNKS"
diff -u "$WORKDIR/oracle_${first}.out" "$WORKDIR/odinc_${first}.out" 2>/dev/null | head -10
if [ -s "$WORKDIR/odinc_${first}.err" ]; then
	echo "odinc stderr (first lines):"
	grep -m 5 -E 'FAILTEST|panic|Error|error' "$WORKDIR/odinc_${first}.err" 2>/dev/null || head -5 "$WORKDIR/odinc_${first}.err"
fi
echo "$name CHUNKED DIFF (${#mismatches[@]}/${#ran[@]} chunks differ, total ${total_secs}s)"
[ "$STRICT" = 1 ] && exit 1
exit 0
