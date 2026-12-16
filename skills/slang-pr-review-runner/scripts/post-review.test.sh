#!/usr/bin/env bash
# Tests for post-review.sh line comments: a comment on a diff line is posted on
# the line, one outside the diff or with more than 400 characters of prose moves
# to the body, and a 422 moves every comment to the body. A stub `gh` serves the PR files and saves each review payload.
#
# Usage: bash scripts/post-review.test.sh   (exit 0 = all passed)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/post-review-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub"
cat > "$T/stub/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"
case "$args" in
  *"/files"*)
    # Hunk +10,3: new lines 10 (context), 11 (added), 12 (context).
    echo '{"filename":"src/a.cpp","patch":"@@ -10,2 +10,3 @@\n ctx\n+added\n ctx"}' ;;
  *"--method POST"*)
    n=$(ls "$T_DIR"/payload.* 2>/dev/null | wc -l)
    cp "${args##*--input }" "$T_DIR/payload.$n"
    if [ "${FAIL_FIRST:-0}" = 1 ] && [ "$n" = 0 ]; then echo "HTTP 422: Line could not be resolved" >&2; exit 1; fi
    echo '{"id":77,"html_url":"https://example/r77"}' ;;
esac
STUB
chmod +x "$T/stub/gh"

run() {
  rm -f "$T"/payload.*
  echo "Summary." > "$T/body.md"
  cat > "$T/inline.json" <<'JSON'
[{"path":"src/a.cpp","line":11,"body":"On the diff."},
 {"path":"src/a.cpp","line":40,"body":"Outside the diff."}]
JSON
  LONG=$(printf 'x%.0s' $(seq 1 401))
  CODE=$(printf 'y%.0s' $(seq 1 600))
  jq --arg long "Long $LONG" --arg code "$(printf 'Short note.\n\n```cpp\n%s\n```' "$CODE")" \
    '. + [{path:"src/a.cpp",line:12,body:$long},{path:"src/a.cpp",line:10,body:$code}]' \
    "$T/inline.json" > "$T/inline.tmp" && mv "$T/inline.tmp" "$T/inline.json"
  T_DIR="$T" PATH="$T/stub:$PATH" bash "$HERE/post-review.sh" o/r 1 "$T/body.md" "$T/inline.json" >/dev/null 2>"$T/err"
}

echo "post-review.sh"
run
check "short comments on diff lines are posted on their lines, code blocks not counted" \
  test "$(jq -c '[.comments[] | .line]' "$T/payload.0")" = "[11,10]"
check "the comment outside the diff moves to the body" \
  grep -q 'src/a.cpp:40`\*\*' <(jq -r .body "$T/payload.0")
check "a comment with more than 400 characters of prose moves to the body" \
  grep -q 'src/a.cpp:12`\*\*' <(jq -r .body "$T/payload.0")
check "the reviewer is told which comment was too long" \
  grep -q 'src/a.cpp:12 has 406 characters of prose' "$T/err"

FAIL_FIRST=1 run
check "after a 422 the review is posted again with every comment in the body" \
  test "$(jq -c '[has("comments"), (.body | test("On the diff") and test("Outside the diff"))]' "$T/payload.1")" = "[false,true]"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
