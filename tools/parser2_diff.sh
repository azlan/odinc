#!/usr/bin/env bash
# Differential parser harness for the experimental parser2 port.
#
# Compares, per file:
#   oracle      official Odin compiler (odin check <file> -file -no-entry-point)
#   parser2     src/parser2, the experimental port of the official parser
#   production  src/parser, the parser used by the default odinc pipeline
#
# The oracle runs the full official frontend. A file that fails only in the
# checker (no "Syntax Error" in the output) still counts as parse-accepted;
# such rows are shown as ACCEPT* so the distinction stays visible.
#
# Usage: tools/parser2_diff.sh [options]
#   --full            use the whole official corpus instead of sampling it
#   --sample N        official files to sample (default 100)
#   --no-official     skip the official Odin tests/core corpus
#   --no-own          skip the repo corpus (src/** and tests/src)
#   --no-production   skip the production parser (faster; parser2 only)
#   --corpus PATH     add a file or directory to the corpus (repeatable)
#   --jobs N          parallel workers (default: nproc)
#   --all             print every file in the table, not only mismatches
#   --quiet           print only the summary
#   --dump DIR        copy divergent files + diagnostics into DIR
#   --report FILE     write the summary as markdown to FILE
#   --odin PATH       official Odin binary (default: $ODIN, odin in PATH,
#                     or $ODIN_ROOT/odin)
#   --odin-root PATH  official Odin checkout (default: $ODIN_ROOT or the
#                     directory containing the odin binary)
#   --driver PATH     reuse a prebuilt parser2_diff driver
#   --timeout SECS    per-file oracle timeout (default 30)
#   --parse-timeout SECS  per-file parser timeout (default 10)
#   --no-cache        do not reuse the official-compiler oracle cache
#   --keep            keep the temporary directory
#
# Output: a compact per-file table (mismatches by default) and a summary with
# the four oracle/parser2 agreement buckets plus category counts.
set -uo pipefail

SELF="$0"
ROOT=$(cd "$(dirname "$SELF")/.." && pwd)
ORIGINAL_ARGS=$(printf ' %q' "$@")

JOBS=$(nproc 2>/dev/null || echo 4)
SAMPLE=100
FULL=0
USE_OFFICIAL=1
USE_OWN=1
USE_PRODUCTION=1
SHOW_ALL=0
QUIET=0
DUMP_DIR=""
REPORT_FILE=""
ODIN_BIN="${ODIN:-}"
ODIN_ROOT_DIR="${ODIN_ROOT:-}"
DRIVER=""
TIMEOUT=30
PARSE_TIMEOUT=10
KEEP=0
NO_CACHE=0
CACHE_DIR="${PARSER2_DIFF_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/parser2_diff}"
EXTRA_CORPUS=()

while [ $# -gt 0 ]; do
	case "$1" in
	--full) FULL=1 ;;
	--sample) SAMPLE="$2"; shift ;;
	--no-official) USE_OFFICIAL=0 ;;
	--no-own) USE_OWN=0 ;;
	--no-production) USE_PRODUCTION=0 ;;
	--corpus) EXTRA_CORPUS+=("$2"); shift ;;
	--jobs) JOBS="$2"; shift ;;
	--all) SHOW_ALL=1 ;;
	--quiet) QUIET=1 ;;
	--dump) DUMP_DIR="$2"; shift ;;
	--report) REPORT_FILE="$2"; shift ;;
	--odin) ODIN_BIN="$2"; shift ;;
	--odin-root) ODIN_ROOT_DIR="$2"; shift ;;
	--driver) DRIVER="$2"; shift ;;
	--timeout) TIMEOUT="$2"; shift ;;
	--parse-timeout) PARSE_TIMEOUT="$2"; shift ;;
	--no-cache) NO_CACHE=1 ;;
	--keep) KEEP=1 ;;
	-h | --help)
		awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$SELF"
		exit 0
		;;
	*)
		echo "parser2_diff: unknown option '$1' (try --help)" >&2
		exit 2
		;;
	esac
	shift
done

# ---------------------------------------------------------------------------
# Tool discovery

if [ -z "$ODIN_BIN" ]; then
	ODIN_BIN=$(command -v odin 2>/dev/null || true)
fi
if [ -z "$ODIN_BIN" ] || [ ! -x "$ODIN_BIN" ]; then
	echo "parser2_diff: no official odin binary found (set --odin or \$ODIN)" >&2
	exit 2
fi

if [ -z "$ODIN_ROOT_DIR" ]; then
	candidate=$(cd "$(dirname "$ODIN_BIN")" && pwd)
	if [ -d "$candidate/core" ] && [ -d "$candidate/tests" ]; then
		ODIN_ROOT_DIR="$candidate"
	fi
fi
export ODIN_ROOT="$ODIN_ROOT_DIR"

if [ "$USE_OFFICIAL" = 1 ] && [ -z "$ODIN_ROOT_DIR" ]; then
	echo "parser2_diff: warning: ODIN_ROOT not found; skipping the official corpus" >&2
	USE_OFFICIAL=0
fi

TMP_BASE="${PARSER2_DIFF_TMPDIR:-/tmp/opencode}"
mkdir -p "$TMP_BASE"
TMP=$(mktemp -d "$TMP_BASE/parser2_diff.XXXXXX") || exit 1
cleanup() {
	if [ "$KEEP" = 1 ]; then
		echo "parser2_diff: kept temp dir $TMP"
	else
		rm -rf "$TMP"
	fi
}
trap cleanup EXIT

mkdir -p "$TMP/paths" "$TMP/oracle" "$TMP/parser"

# ---------------------------------------------------------------------------
# Build the driver

if [ -z "$DRIVER" ]; then
	DRIVER="$TMP/parser2_diff_driver"
	if ! "$ODIN_BIN" build "$ROOT/tools/parser2_diff" -out:"$DRIVER" -o:minimal >"$TMP/build.log" 2>&1; then
		echo "parser2_diff: failed to build the driver:" >&2
		cat "$TMP/build.log" >&2
		exit 1
	fi
elif [ ! -x "$DRIVER" ]; then
	echo "parser2_diff: driver '$DRIVER' is not executable" >&2
	exit 2
fi

# Fingerprints of the sources each parser mode depends on. Used to cache parse
# results: editing parser2 invalidates only the parser2 entries (the official
# oracle cache is independent of both).
source_fingerprint() {
	find "$@" -name '*.odin' -type f 2>/dev/null | sort |
		xargs -r stat -c '%n %s %Y' | sha256sum | cut -d' ' -f1
}
COMMON_PARSER_SOURCES=(
	"$ROOT/src/lexer" "$ROOT/src/lexer2" "$ROOT/src/ast" "$ROOT/src/source" "$ROOT/src/diag"
	"$ROOT/tools/parser2_diff/main.odin"
)
FP_P2=$(source_fingerprint "${COMMON_PARSER_SOURCES[@]}" "$ROOT/src/parser2")
FP_PROD=$(source_fingerprint "${COMMON_PARSER_SOURCES[@]}" "$ROOT/src/parser")

# ---------------------------------------------------------------------------
# Corpus

{
	if [ "$USE_OWN" = 1 ] && [ -d "$ROOT/src" ]; then
		find "$ROOT/src" -name '*.odin' -type f 2>/dev/null
	fi
	if [ "$USE_OWN" = 1 ] && [ -d "$ROOT/tests/src" ]; then
		find "$ROOT/tests/src" -name '*.odin' -type f 2>/dev/null
	fi
	if [ ${#EXTRA_CORPUS[@]} -gt 0 ]; then
		for entry in "${EXTRA_CORPUS[@]}"; do
			if [ -d "$entry" ]; then
				find "$entry" -name '*.odin' -type f 2>/dev/null
			elif [ -f "$entry" ]; then
				printf '%s\n' "$entry"
			else
				echo "parser2_diff: warning: corpus entry '$entry' does not exist" >&2
			fi
		done
	fi
} | sort -u >"$TMP/corpus_repo.txt"

if [ "$USE_OFFICIAL" = 1 ]; then
	find "$ODIN_ROOT_DIR/tests" "$ODIN_ROOT_DIR/core" -name '*.odin' -type f 2>/dev/null |
		sort -u >"$TMP/corpus_official_all.txt"
else
	: >"$TMP/corpus_official_all.txt"
fi

if [ "$FULL" = 1 ]; then
	cp "$TMP/corpus_official_all.txt" "$TMP/corpus_official.txt"
else
	# Deterministic stride sample over the sorted corpus: spreads over
	# tests/ and core/ without depending on shuf's RNG.
	awk -v n="$SAMPLE" '
		{ lines[NR] = $0 }
		END {
			if (n <= 0 || n >= NR) { for (i = 1; i <= NR; i++) print lines[i]; exit }
			step = NR / n
			for (i = 1; i <= n; i++) print lines[int((i - 1) * step) + 1]
		}' "$TMP/corpus_official_all.txt" >"$TMP/corpus_official.txt"
fi

cat "$TMP/corpus_repo.txt" "$TMP/corpus_official.txt" | awk '!seen[$0]++' >"$TMP/corpus.txt"
COUNT=$(wc -l <"$TMP/corpus.txt")
if [ "$COUNT" -eq 0 ]; then
	echo "parser2_diff: empty corpus" >&2
	exit 1
fi

idx=0
while IFS= read -r path; do
	printf '%s\n' "$path" >"$TMP/paths/$idx"
	printf '%s\n' "$idx" >>"$TMP/indices.txt"
	idx=$((idx + 1))
done <"$TMP/corpus.txt"

# ---------------------------------------------------------------------------
# Workers, run in background subshells by the job pool below.

flatten() {
	tr '\t\r\n' '   ' | cut -c1-240
}

oracle_one() {
	local idx=$1 path out code status msg key=""
	path=$(<"$TMP/paths/$idx")
	if [ "$NO_CACHE" = 0 ]; then
		key=$({ sha256sum "$path" 2>/dev/null; stat -c '%n %s %Y' "$ODIN_BIN" 2>/dev/null; printf '%s\n' "$ODIN_ROOT"; } | sha256sum | cut -d' ' -f1)
		if [ -n "$key" ] && [ -f "$CACHE_DIR/$key" ]; then
			cp "$CACHE_DIR/$key" "$TMP/oracle/$idx"
			return
		fi
	fi
	out=$(timeout "$TIMEOUT" "$ODIN_BIN" check "$path" -file -no-entry-point 2>&1)
	code=$?
	if [ "$code" -eq 0 ]; then
		status=ACCEPT
		msg=""
	elif [ "$code" -eq 124 ] || [ "$code" -eq 137 ]; then
		status=TIMEOUT
		msg="oracle timed out after ${TIMEOUT}s"
	elif grep -q "Syntax Error" <<<"$out"; then
		status=REJECT
		msg=$(grep -m1 "Syntax Error" <<<"$out" | sed 's/.*Syntax Error: /Syntax Error: /')
	else
		# The file parsed; only the checker failed. Still parse-accepted.
		status=ACCEPT_CHECK
		msg=$(grep -m1 "Error:" <<<"$out" | sed 's/.*Error: /Error: /')
	fi
	[ -z "$msg" ] && msg="-"
	printf '%s\t%s\n' "$status" "$(printf '%s' "$msg" | flatten)" >"$TMP/oracle/$idx"
	if [ -n "$key" ]; then
		mkdir -p "$CACHE_DIR"
		cp "$TMP/oracle/$idx" "$CACHE_DIR/.tmp.$key.$$"
		mv "$CACHE_DIR/.tmp.$key.$$" "$CACHE_DIR/$key"
	fi
}

parser_one() { # idx mode
	local idx=$1 mode=$2 path out code err fp key=""
	path=$(<"$TMP/paths/$idx")
	fp=$FP_PROD
	if [ "$mode" = parser2 ]; then
		fp=$FP_P2
	fi
	if [ "$NO_CACHE" = 0 ]; then
		key=$({ printf '%s %s\n' "$fp" "$PARSE_TIMEOUT"; sha256sum "$path" 2>/dev/null; } | sha256sum | cut -d' ' -f1)
		if [ -f "$CACHE_DIR/parser/$key" ]; then
			cp "$CACHE_DIR/parser/$key" "$TMP/parser/$idx.$mode"
			return
		fi
	fi
	out=$(timeout "$PARSE_TIMEOUT" "$DRIVER" "$mode" "$path" 2>"$TMP/parser/$idx.$mode.err")
	code=$?
	if [ "$code" -eq 0 ] && [ -n "$out" ]; then
		printf '%s\n' "$out" >"$TMP/parser/$idx.$mode"
	else
		if [ "$code" -eq 124 ]; then
			err="parser timed out after ${PARSE_TIMEOUT}s"
		else
			err="driver crashed (exit $code)"
		fi
		if [ -s "$TMP/parser/$idx.$mode.err" ]; then
			err="$err: $(head -c 200 "$TMP/parser/$idx.$mode.err" | flatten)"
		fi
		printf -- '-1\t0\t%s\t%s\n' "$err" "$path" >"$TMP/parser/$idx.$mode"
	fi
	if [ -n "$key" ]; then
		mkdir -p "$CACHE_DIR/parser"
		cp "$TMP/parser/$idx.$mode" "$CACHE_DIR/parser/.tmp.$key.$$"
		mv "$CACHE_DIR/parser/.tmp.$key.$$" "$CACHE_DIR/parser/$key"
	fi
}

p2_one() { parser_one "$1" parser2; }
prod_one() { parser_one "$1" production; }

run_pool() { # specs of the form worker_function:index
	local running=0 spec worker idx
	for spec in "$@"; do
		worker=${spec%%:*}
		idx=${spec##*:}
		"$worker" "$idx" &
		running=$((running + 1))
		if [ "$running" -ge "$JOBS" ]; then
			wait -n
			running=$((running - 1))
		fi
	done
	wait
}

mapfile -t INDICES <"$TMP/indices.txt"

[ "$QUIET" = 1 ] || echo "parser2_diff: $COUNT files, $JOBS jobs (oracle + parser2$([ "$USE_PRODUCTION" = 1 ] && echo " + production parser"))"
SPECS=()
for idx in "${INDICES[@]}"; do
	SPECS+=("oracle_one:$idx" "p2_one:$idx")
	if [ "$USE_PRODUCTION" = 1 ]; then
		SPECS+=("prod_one:$idx")
	fi
done
run_start=$(date +%s%N)
run_pool "${SPECS[@]}"
total_ms=$(( ($(date +%s%N) - run_start) / 1000000 ))
[ "$QUIET" = 1 ] || echo "parser2_diff: parsers+oracle finished in ${total_ms}ms"

# ---------------------------------------------------------------------------
# Join

: >"$TMP/joined.tsv"
for idx in "${INDICES[@]}"; do
	path=$(<"$TMP/paths/$idx")
	ostatus=MISSING omsg="-"
	lex=0 p2=0 p2msg="-"
	plex=0 prod=0 prodmsg="-"
	IFS=$'\t' read -r ostatus omsg <"$TMP/oracle/$idx" || true
	IFS=$'\t' read -r lex p2 p2msg _ <"$TMP/parser/$idx.parser2" || true
	if [ "$USE_PRODUCTION" = 1 ]; then
		IFS=$'\t' read -r plex prod prodmsg _ <"$TMP/parser/$idx.production" || true
	else
		plex=2 prod=0 prodmsg="-"
	fi
	printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
		"$idx" "$ostatus" "$lex" "$p2" "$prod" \
		"$p2msg" "$prodmsg" "$omsg" "$path" "$plex" >>"$TMP/joined.tsv"
done

# ---------------------------------------------------------------------------
# Table

oracle_label() {
	case "$1" in
	ACCEPT) echo ok ;;
	ACCEPT_CHECK) echo ok\* ;;
	REJECT) echo REJECT ;;
	TIMEOUT) echo TIMEOUT ;;
	*) echo "$1" ;;
	esac
}

p2_label() {
	local lex=$1 p2=$2
	if [ "$lex" = -1 ]; then echo CRASH
	elif [ "$lex" = 0 ]; then echo lex
	elif [ "$p2" = 1 ]; then echo ok
	else echo FAIL
	fi
}

relpath() {
	local path=$1
	if [[ $path == "$ROOT"/* ]]; then
		printf '%s' "${path#"$ROOT"/}"
	elif [ -n "$ODIN_ROOT_DIR" ] && [[ $path == "$ODIN_ROOT_DIR"/* ]]; then
		printf '%s' "${path#"$ODIN_ROOT_DIR"/}"
	else
		printf '%s' "$path"
	fi
}

prod_label() {
	local lex=$1 prod=$2
	if [ "$lex" = 2 ]; then echo -
	elif [ "$lex" = 0 ]; then echo lex
	elif [ "$lex" = -1 ]; then echo CRASH
	elif [ "$prod" = 1 ]; then echo ok
	else echo FAIL
	fi
}

is_divergent() {
	local ostatus=$1 lex=$2 p2=$3
	[ "$lex" = -1 ] && return 0
	[ "$ostatus" = TIMEOUT ] && return 0
	case "$ostatus" in
	ACCEPT | ACCEPT_CHECK) [ "$p2" = 1 ] || return 0 ;;
	REJECT) [ "$p2" = 0 ] || return 0 ;;
	esac
	return 1
}

if [ "$QUIET" = 0 ]; then
	printf '%-8s %-5s %-5s %s\n' ORACLE P2 PROD FILE
	while IFS=$'\t' read -r idx ostatus lex p2 prod p2msg prodmsg omsg path plex; do
		if [ "$SHOW_ALL" = 1 ] || is_divergent "$ostatus" "$lex" "$p2"; then
			rel=$(relpath "$path")
			ogl=$(oracle_label "$ostatus")
			detail=""
			case "$ostatus" in
			REJECT) [ "$omsg" != "-" ] && detail="oracle: $omsg" ;;
			TIMEOUT) [ "$omsg" != "-" ] && detail="oracle: $omsg" ;;
			*) [ "$p2msg" != "-" ] && detail="p2: $p2msg" ;;
			esac
			printf '%-8s %-5s %-5s %s%s\n' "$ogl" "$(p2_label "$lex" "$p2")" \
				"$(prod_label "$plex" "$prod")" "$rel" \
				"${detail:+  [$detail]}"
		fi
	done <"$TMP/joined.tsv"
	echo
fi

# ---------------------------------------------------------------------------
# Summary

summarize() {
	awk -F'\t' '
	function bucket(o, lex, p2) {
		if (lex == -1) return "crash"
		if (lex == 0) return "lexer_reject"
		if (o == "TIMEOUT" || o == "MISSING") return "oracle_timeout"
		if (o == "ACCEPT" || o == "ACCEPT_CHECK") return p2 ? "aa" : "ar"
		return p2 ? "ra" : "rr"
	}
	function pbucket(o, lex, prod) {
		if (lex != 1) return ""
		if (o == "ACCEPT" || o == "ACCEPT_CHECK") return prod ? "aa" : "ar"
		return prod ? "ra" : "rr"
	}
	{
		b = bucket($2, $3, $4)
		c[b]++
		if ($10 == -1) pc_crash++
		bp = pbucket($2, $10, $5)
		if (bp != "") pc[bp]++
		if ($2 == "ACCEPT_CHECK") checks++
		if ($2 == "ACCEPT") clean++
		total++
	}
	END {
		printf "files                 %d\n", total
		printf "oracle accept (check-clean) %d\n", clean
		printf "oracle accept (check-errors, parse ok) %d\n", checks
		printf "\n"
		printf "oracle vs parser2\n"
		printf "  accept/accept       %5d  agree\n", c["aa"]
		printf "  accept/reject       %5d  INCOMPLETE (parser2 rejects valid code)\n", c["ar"]
		printf "  reject/accept       %5d  UNSOUND (parser2 accepts invalid code)\n", c["ra"]
		printf "  reject/reject       %5d  agree\n", c["rr"]
		printf "  lexer rejects       %5d  (not attributable to parser2)\n", c["lexer_reject"]
		printf "  parser2 crash       %5d\n", c["crash"]
		printf "  oracle timeout      %5d\n", c["oracle_timeout"]
		acc = c["aa"] + c["ar"]
		if (acc > 0) printf "  parser2 accept rate on oracle-accepted: %d/%d (%.1f%%)\n", c["aa"], acc, 100.0 * c["aa"] / acc
		printf "\n"
		printf "oracle vs production parser (same corpus)\n"
		printf "  accept/accept       %5d\n", pc["aa"]
		printf "  accept/reject       %5d\n", pc["ar"]
		printf "  reject/accept       %5d\n", pc["ra"]
		printf "  reject/reject       %5d\n", pc["rr"]
		printf "  production crash    %5d\n", pc_crash
		pacc = pc["aa"] + pc["ar"]
		if (pacc > 0) printf "  production accept rate on oracle-accepted: %d/%d (%.1f%%)\n", pc["aa"], pacc, 100.0 * pc["aa"] / pacc
	}' "$TMP/joined.tsv"
}

summarize | tee "$TMP/summary.txt"

# Category lists: what the parser2 agent should look at next.
cat_lists() {
	{
		echo
		echo "top parser2 diagnostics on INCOMPLETE files (oracle accepts, parser2 rejects)"
		awk -F'\t' '$2 == "ACCEPT" || $2 == "ACCEPT_CHECK" { if ($4 == 0 && $3 == 1) print $6 }' "$TMP/joined.tsv" |
			sed -E 's/^[0-9]+:[0-9]+ //; s/[0-9]+/N/g' | cut -c1-80 |
			sort | uniq -c | sort -rn | head -15
		echo
		echo "top oracle diagnostics on UNSOUND files (oracle rejects, parser2 accepts)"
		awk -F'\t' '$2 == "REJECT" && $4 == 1 && $3 == 1 { print $8 }' "$TMP/joined.tsv" |
			sed -E 's/[0-9]+/N/g' | cut -c1-80 |
			sort | uniq -c | sort -rn | head -15
		echo
		echo "UNSOUND files (oracle rejects, parser2 accepts)"
		awk -F'\t' '$2 == "REJECT" && $4 == 1 && $3 == 1 {printf "  %s  [%s]\n", $9, $8}' "$TMP/joined.tsv" |
			head -20
		echo
		echo "files where a parser crashed (per-file process isolation)"
		awk -F'\t' '$3 == -1 {printf "  %s  [parser2: %s]\n", $9, $6} $10 == -1 {printf "  %s  [production: %s]\n", $9, $7}' "$TMP/joined.tsv" |
			head -20
		echo
		echo "INCOMPLETE files by corpus area"
		awk -v root="$ROOT" -v oroot="$ODIN_ROOT_DIR" -F'\t' '
			$2 == "ACCEPT" || $2 == "ACCEPT_CHECK" {
				if ($4 != 0 || $3 != 1) next
				p = $9
				if (index(p, root "/") == 1) p = substr(p, length(root) + 2)
				else if (oroot != "" && index(p, oroot "/") == 1) p = substr(p, length(oroot) + 2)
				n = split(p, parts, "/")
				if (n >= 2) print parts[1] "/" parts[2]
				else print parts[1]
			}' "$TMP/joined.tsv" |
			sort | uniq -c | sort -rn | head -15
	} | tee -a "$TMP/summary.txt"
}
cat_lists

# ---------------------------------------------------------------------------
# Dump divergent files

if [ -n "$DUMP_DIR" ]; then
	mkdir -p "$DUMP_DIR"
	: >"$DUMP_DIR/manifest.txt"
	n=0
	while IFS=$'\t' read -r idx ostatus lex p2 prod p2msg prodmsg omsg path plex; do
		if ! is_divergent "$ostatus" "$lex" "$p2"; then
			continue
		fi
		slug=$(printf '%s' "${path#/}" | tr '/ ' '__')
		slug=${slug%.odin}
		dst="$DUMP_DIR/$(printf '%04d' "$n")_$slug"
		cp "$path" "$dst.odin"
		{
			echo "file: $path"
			echo "oracle: $ostatus $omsg"
			echo "parser2: $(p2_label "$lex" "$p2") $p2msg"
			echo "production: $(prod_label "$lex" "$prod") $prodmsg"
		} >"$dst.txt"
		printf '%s\t%s\t%s\t%s\n' "$path" "$ostatus" "$p2" "$p2msg" >>"$DUMP_DIR/manifest.txt"
		n=$((n + 1))
	done <"$TMP/joined.tsv"
	echo "parser2_diff: dumped $n divergent files to $DUMP_DIR"
fi

# ---------------------------------------------------------------------------
# Markdown report

if [ -n "$REPORT_FILE" ]; then
	mkdir -p "$(dirname "$REPORT_FILE")"
	{
		echo "# parser2 differential report"
		echo
		echo "Generated: $(date -u '+%Y-%m-%d %H:%M UTC')"
		echo
		echo 'Command:'
		echo
		echo '```sh'
		echo "tools/parser2_diff.sh$ORIGINAL_ARGS"
		echo '```'
		echo
		echo 'Summary:'
		echo
		echo '```'
		cat "$TMP/summary.txt"
		echo '```'
		echo
		echo "Corpus: $COUNT files (repo corpus: $USE_OWN, official sample: $([ "$USE_OFFICIAL" = 1 ] && echo "$(wc -l <"$TMP/corpus_official.txt")" || echo 0))."
		echo
		echo "Notes:"
		echo
		echo "- Oracle is \`odin check <file> -file -no-entry-point\`. \`ok*\` (ACCEPT_CHECK) means the"
		echo "  file parsed but semantic checking failed (expected for single files pulled out of"
		echo "  a package); it still counts as parse-accepted."
		echo "- Import-path resolution errors (\`Syntax Error: Path does not exist\`) are reported by"
		echo "  the official parser but are loader concerns, not grammar: parser2 does not resolve"
		echo "  imports, so these show up as UNSOUND even though the file's syntax is valid."
		echo "- Each parser runs in its own process per file, so crashes are attributed to the"
		echo "  file and parser that caused them; production-parser crashes listed above are"
		echo "  pre-existing heap-corruption bugs in src/parser, independent of parser2."
		echo "- Results are cached under \`$CACHE_DIR\` keyed by file content and"
		echo "  parser source fingerprints; use \`--no-cache\` to force a fresh run."
	} >"$REPORT_FILE"
	echo "parser2_diff: wrote report to $REPORT_FILE"
fi

# Non-zero exit when parser2 diverges from the oracle in either direction?
# Keep it informational: always exit 0 unless the harness itself failed.
exit 0
