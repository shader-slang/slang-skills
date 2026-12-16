#!/usr/bin/env bash
# Tests for cleanup.sh: the default cleans every earlier bot review, thread and
# comment; --reviews-only minimizes the reviews and resolves only the threads
# named by --resolve-thread. A stub `gh` answers the query and logs mutations.
#
# Usage: bash scripts/cleanup.test.sh   (exit 0 = all passed)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/cleanup-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub"
cat > "$T/stub/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *"owner="*)
    cat <<'JSON'
{"data":{"repository":{"pullRequest":{
 "reviews":{"nodes":[{"id":"R1","author":{"login":"nv-slang-bot"},"state":"COMMENTED"},{"id":"R2","author":{"login":"human"},"state":"COMMENTED"}]},
 "reviewThreads":{"nodes":[{"id":"T1","isResolved":false,"comments":{"nodes":[{"author":{"login":"nv-slang-bot"}}]}},{"id":"T2","isResolved":false,"comments":{"nodes":[{"author":{"login":"nv-slang-bot"}}]}}]},
 "comments":{"nodes":[{"id":"C1","author":{"login":"nv-slang-bot"},"isMinimized":false}]}}}}}
JSON
    ;;
  *minimizeComment*) echo "minimize ${args#*id=}" | cut -d' ' -f1-2 >> "$GH_LOG" ;;
  *resolveReviewThread*) echo "resolve ${args#*id=}" | cut -d' ' -f1-2 >> "$GH_LOG" ;;
esac
STUB
chmod +x "$T/stub/gh"
run() { : > "$T/$1.log"; local n="$1"; shift; GH_LOG="$T/$n.log" PATH="$T/stub:$PATH" bash "$HERE/cleanup.sh" "$@" o/r 7 > /dev/null; }
did() { grep -qx "$2" "$T/$1.log"; }
didnt() { ! grep -qx "$2" "$T/$1.log"; }

echo "cleanup.sh:"
run default
check "default: minimizes the bot review" did default "minimize R1"
check "default: leaves a human review" didnt default "minimize R2"
check "default: resolves every bot thread" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "resolve T2" "$0"' "$T/default.log"
check "default: minimizes the bot comment" did default "minimize C1"
run only --reviews-only --resolve-thread T2
check "reviews-only: minimizes the bot review" did only "minimize R1"
check "reviews-only: resolves the named thread" did only "resolve T2"
check "reviews-only: leaves an unnamed thread" didnt only "resolve T1"
check "reviews-only: leaves the bot comment" didnt only "minimize C1"

echo
echo "cleanup.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
