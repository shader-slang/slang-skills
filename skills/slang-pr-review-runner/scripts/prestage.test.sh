#!/usr/bin/env bash
# Tests for prestage.sh: the full PR diff by default, and only the commits after
# <since-sha> when it is given. A stub `gh` answers the PR and compare calls, so
# no network or GitHub access is involved.
#
# Usage: bash scripts/prestage.test.sh   (exit 0 = all passed)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/prestage-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub"
git init -q "$T/repo"
git -C "$T/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
cat > "$T/stub/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  "pr view 7 -R o/r --json headRefOid"*) echo newhead ;;
  "pr view 7 -R o/r --json files"*) echo full/file.cpp ;;
  "pr diff 7 -R o/r") echo "full pr diff" ;;
  *"repos/o/r/compare/oldhead...newhead --jq"*) echo range/file.cpp ;;
  *"repos/o/r/compare/oldhead...newhead") echo "range diff" ;;
  *) echo "unexpected gh $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$T/stub/gh"
run() { PATH="$T/stub:$PATH" bash "$HERE/prestage.sh" o/r 7 "$T/repo" "" "$@" > /dev/null; }

echo "prestage.sh:"
run
check "full: the diff is the PR diff" grep -qx "full pr diff" "$T/repo/tmp/pr-diff.patch"
check "full: the paths are the PR's" grep -qx "full/file.cpp" "$T/repo/tmp/pr-files.txt"
run oldhead
check "since: the diff is the range diff" grep -qx "range diff" "$T/repo/tmp/pr-diff.patch"
check "since: the paths are the range's" grep -qx "range/file.cpp" "$T/repo/tmp/pr-files.txt"
check "since: context.json keeps the PR number and head" \
  python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); sys.exit(0 if c["pr"]==7 and c["head_sha"]=="newhead" else 1)' "$T/repo/tmp/context.json"

echo
echo "prestage.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
