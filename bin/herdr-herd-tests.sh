#!/bin/sh
# Tests for bin/herdr-herd against a stub hc, so no core is contacted.
#
# Run with: sh bin/herdr-herd-tests.sh

set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
script=$root/bin/herdr-herd
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT HUP INT TERM

failures=0

# The stub answers ls and get from files the tests write, and records
# every mutating call in calls.log.
cat >"$work/hc" <<'STUB'
#!/bin/sh
case "$1" in
ls) cat "$STUB_STATE/ls.json" ;;
get) cat "$STUB_STATE/$2.json" ;;
label | send)
	command=$1
	shift
	printf '%s %s\n' "$command" "$*" >>"$STUB_STATE/calls.log"
	printf '{}\n'
	;;
*)
	printf 'stub hc: unexpected %s\n' "$*" >&2
	exit 64
	;;
esac
STUB
chmod +x "$work/hc"

# state TERMINALS... — each argument is TERMINAL=HERD|STATUS. An empty HERD
# means the terminal carries no herd label; STATUS defaults to idle.
# Terminals are named after their address, except t9, which has only a
# title.
state() {
	: >"$work/calls.log"
	printf '{"terminals":[' >"$work/ls.json"
	sep=
	for pair in "$@"; do
		terminal=${pair%%=*}
		rest=${pair#*=}
		herd=${rest%%|*}
		status=${rest#*|}
		[ "$status" != "$rest" ] || status=idle
		printf '%s{"address":"%s"}' "$sep" "$terminal" >>"$work/ls.json"
		labels='"ws":"w"'
		[ -z "$herd" ] || labels="$labels,\"herd\":\"$herd\""
		if [ "$terminal" = t9 ]; then
			name='"title":"Fix the parser"'
		else
			name="\"name\":\"a-$terminal\""
		fi
		printf '{"address":"%s","argv":["claude"],"labels":{%s},"status":{"state":"%s"},%s}\n' \
			"$terminal" "$labels" "$status" "$name" >"$work/$terminal.json"
		sep=,
	done
	printf ']}\n' >>"$work/ls.json"
}

run() {
	terminal=$1
	shift
	PATH="$work:$PATH" STUB_STATE="$work" HC_TERMINAL_ID="$terminal" \
		HC_BIN_PATH="$work/hc" "$script" "$@"
}

check() {
	label=$1
	want=$2
	got=$3
	if [ "$want" = "$got" ]; then
		printf 'ok   %s\n' "$label"
	else
		printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$label" "$want" "$got"
		failures=$((failures + 1))
	fi
}

state "t1=refactor" "t2=refactor" "t9=refactor" "t3="

check "of reads this terminal's herd" \
	"refactor" "$(run t1 of)"
check "of is empty for a terminal in no herd" \
	"" "$(run t3 of)"
check "peers leave out the caller" \
	"t2         a-t2
t9         Fix the parser" "$(run t1 peers)"
check "members list the whole herd" \
	"t1         a-t1
t2         a-t2
t9         Fix the parser" "$(run t1 members refactor)"
check "list groups members under their herd" \
	"refactor
  t1         a-t1                             idle
  t2         a-t2                             idle
  t9         Fix the parser                   idle" "$(run t1 list)"

run t3 join refactor >/dev/null
check "join sets the herd label" \
	"label t3 herd=refactor" "$(cat "$work/calls.log")"

state "t1=refactor"
run t1 leave >/dev/null
check "leave removes the herd label" \
	"label t1 herd=" "$(cat "$work/calls.log")"

state "t1=refactor" "t2=refactor|working" "t3=refactor"
run t1 say hello >/dev/null 2>&1
check "say reaches the idle peers only, by terminal" \
	"send t3 [refactor] hello" "$(cat "$work/calls.log")"

state "t1=refactor" "t2=other" "t3=refactor"
run t1 tell t3 hi there >/dev/null
check "tell sends to a member of the caller's herd" \
	"send t3 hi there" "$(cat "$work/calls.log")"

# A refusal exits non-zero, which `set -e' would otherwise make fatal here.
status() {
	code=0
	"$@" >/dev/null 2>&1 || code=$?
	printf '%s' "$code"
}

state "t1=refactor" "t2=other"
check "a herd name with whitespace is refused" \
	"1" "$(status run t1 join 'two words')"
check "a refused join labels nothing" "" "$(cat "$work/calls.log")"
check "telling a terminal of another herd is refused" "1" "$(status run t1 tell t2 hi)"
check "a refused tell sends nothing" "" "$(cat "$work/calls.log")"

state "t1="
check "leaving no herd is refused" "1" "$(status run t1 leave)"

check "an unknown command is refused" "1" "$(status run t1 stampede)"

outside() {
	env -u HC_TERMINAL_ID PATH="$work:$PATH" STUB_STATE="$work" \
		HC_BIN_PATH="$work/hc" "$script" of
}
check "a caller outside a terminal names one" "1" "$(status outside)"

if [ "$failures" -eq 0 ]; then
	printf '\nall checks passed\n'
else
	printf '\n%d check(s) failed\n' "$failures"
	exit 1
fi
