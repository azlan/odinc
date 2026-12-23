# Shared process sweep for tests/run.sh and tests/e2e.sh.
#
# Every process a suite starts inherits ODINC_SUITE_TOKEN in its environment,
# and the incremental daemons are plain forks of a compiler client, so they
# carry it too. A sweep signals only odinc-family processes (this checkout's
# compiler binary, or a copy of it) that carry the caller's token. A concurrent
# suite, another agent's session, or the unit-test children of a sibling suite
# are never touched, even though they run the same binary path.
#
# Callers set ODIN_BIN and ODINC_SUITE_TOKEN (a value unique to one run), then
# call sweep_odinc TERM|KILL.
sweep_odinc() {
	local sig="$1" d pid cmd exe line
	for d in /proc/[0-9]*; do
		pid="${d##*/}"
		cmd="$( { tr '\0' ' ' < "$d/cmdline"; } 2>/dev/null )" || continue
		[[ -n "$cmd" ]] || continue
		if [[ "$cmd" != "$ODIN_BIN" && "$cmd" != "$ODIN_BIN "* ]]; then
			# A copy of the compiler (the e2e daemon tests run one from $TMP).
			exe="$(readlink "$d/exe" 2>/dev/null)" || continue
			[[ "${exe##*/}" == odinc* ]] || continue
		fi
		while IFS= read -r line; do
			if [[ "$line" == "ODINC_SUITE_TOKEN=$ODINC_SUITE_TOKEN" ]]; then
				kill "-$sig" "$pid" 2>/dev/null || true
				break
			fi
		done < <( { tr '\0' '\n' < "$d/environ"; } 2>/dev/null )
	done
	return 0
}
