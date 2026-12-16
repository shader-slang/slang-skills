#!/usr/bin/env bash
# Tests for detach.sh: two runs under one parent directory run one after the
# other, runs under different parents run together, and a run that is stopped
# while it waits for the lock still records an exit status.
#
# Usage: bash scripts/detach.test.sh   (exit 0 = all passed)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/detach-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export DETACH_LOCK_POLL=1

# job <run-dir> <seconds>: a command that logs its start and end times.
job() { bash "$HERE/detach.sh" "$1" -- bash -c 'date +%s.%N > start; sleep "$1"; date +%s.%N > end' job "$2" >/dev/null; }
wait_done() { bash "$HERE/wait-run.sh" "$1" --poll 1 --timeout 30 >/dev/null 2>&1; }
before() { awk -v a="$(cat "$1")" -v b="$(cat "$2")" 'BEGIN { exit !(a <= b) }'; }

echo "detach.sh"
mkdir -p "$T/runs" "$T/other"
(cd "$T/runs" && mkdir A C) # the job writes start/end in its cwd; use run dirs as cwd
(cd "$T/runs/A" && job "$T/runs/A" 3)
sleep 0.5
(cd "$T/runs/C" && job "$T/runs/C" 1)
(cd "$T/other" && mkdir -p X && cd X && job "$T/other/X" 1)
wait_done "$T/runs/A"; wait_done "$T/runs/C"; wait_done "$T/other/X"
check "a second run under the same parent starts after the first has ended" \
  before "$T/runs/A/end" "$T/runs/C/start"
check "the waiting run says so in its log" grep -q 'waiting for the run that holds' "$T/runs/C/run.log"
check "a run under another parent does not wait" before "$T/other/X/start" "$T/runs/A/end"
check "both runs record exit status 0" test "$(cat "$T/runs/A/exit-status")$(cat "$T/runs/C/exit-status")" = 00

mkdir -p "$T/stop/H" "$T/stop/W"
(cd "$T/stop/H" && job "$T/stop/H" 4)
sleep 0.5
(cd "$T/stop/W" && job "$T/stop/W" 1)
sleep 1.5
kill -TERM "$(cat "$T/stop/W/pid")"
wait_done "$T/stop/W"
check "a run stopped while it waits records 143 and never starts" \
  test "$(cat "$T/stop/W/exit-status")" = 143 -a ! -e "$T/stop/W/start"
kill -KILL "$(cat "$T/stop/H/pid")" 2>/dev/null
mkdir -p "$T/stop/N"
(cd "$T/stop/N" && job "$T/stop/N" 0)
wait_done "$T/stop/N"
check "a SIGKILLed holder releases the lock" test -e "$T/stop/N/end"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
