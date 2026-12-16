#!/usr/bin/env bash
# Tests for post-review.sh line comments: a comment on a diff line is posted on
# the line, one outside the diff moves to the body, a 422 moves every comment to
# the body, and the threads the review opened are recorded. A stub `gh` serves
# the PR files and threads and saves each review payload.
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
  *reviewThreads*)
    echo '{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
      {"id":"T_old","comments":{"nodes":[{"path":"src/a.cpp","line":10,"url":"u0","pullRequestReview":{"databaseId":5}}]}},
      {"id":"T_new","comments":{"nodes":[{"path":"src/a.cpp","line":11,"url":"u1","pullRequestReview":{"databaseId":77}}]}}]}}}}}' ;;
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
  T_DIR="$T" PATH="$T/stub:$PATH" bash "$HERE/post-review.sh" o/r 1 "$T/body.md" "$T/inline.json" >/dev/null 2>&1
}

echo "post-review.sh"
run
check "the comment on a diff line is posted on its line" \
  test "$(jq -c '[.comments[] | .line]' "$T/payload.0")" = "[11]"
check "the comment outside the diff moves to the body" \
  grep -q 'src/a.cpp:40`\*\*' <(jq -r .body "$T/payload.0")
check "only the threads this review opened are recorded" \
  test "$(cut -f1,2 "$T/inline.json.threads.tsv")" = "$(printf 'T_new\tsrc/a.cpp:11')"

FAIL_FIRST=1 run
check "after a 422 the review is posted again with every comment in the body" \
  test "$(jq -c '[has("comments"), (.body | test("On the diff") and test("Outside the diff"))]' "$T/payload.1")" = "[false,true]"

echo "passed $PASS, failed $FAIL"
[ "$FAIL" -eq 0 ]
