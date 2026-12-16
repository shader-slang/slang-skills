#!/usr/bin/env bash
# Tests for shadow-findings.py and the post-back.sh step that starts it: each
# finding of a posted body goes to decide.sh with its text and diff hunk, and
# post-back.sh starts the check only after a post with NANOCLAW_DECISIONS=shadow.
# A stub decide.sh logs each request and a stub `gh` answers the post.
#
# Usage: bash scripts/shadow-findings.test.sh   (exit 0 = all passed)
set -u
unset NANOCLAW_DECISIONS  # each post() below sets the flag it tests
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/shadow-findings-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub" "$T/hooks/lib" "$T/run"
cat > "$T/hooks/lib/decide.sh" <<'STUB'
#!/usr/bin/env bash
python3 -c 'import json,sys; print(json.dumps({"args": sys.argv[1:], "request": json.load(sys.stdin)}))' "$@" >> "$DECIDE_LOG"
echo '{"answered": true}'
STUB
cat > "$T/stub/gh" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *"--method POST"*) [ -n "${GH_DENY:-}" ] && { echo "HTTP 403"; exit 1; }; echo '{"id": 1, "html_url": "u"}' ;;
  *graphql*) echo '{}' ;;
esac
STUB
chmod +x "$T/stub/gh"
cat > "$T/run/github-review.md" <<'BODY'
**Verdict**: 🔴 Has issues — 1 bug(s)

| Severity | Location | Finding |
|----------|----------|---------|
| 🔴 Bug | `src/a.cpp:3` | Wrong value |

### `tests/c.slang:80`

🟡 **Gap**: Line 80 of a new file

### Inline comments

**`src/a.cpp:3`**

🔴 **Bug**: Wrong value

**Suggested fix**: return the old value at `src/a.cpp:4`.

<details><summary>Clarity (1)</summary>

**`tests/b.slang:20` — Expected values are unexplained**

> Say why the buffer holds 6.

</details>

All three reviewers completed this round.
BODY
cat > "$T/run/pr-diff.reference" <<'DIFF'
diff --git a/src/a.cpp b/src/a.cpp
--- a/src/a.cpp
+++ b/src/a.cpp
@@ -1,3 +1,4 @@
 int a() {
-  return 1;
+  int x = 2;
+  return x;
 }
diff --git a/tests/c.slang b/tests/c.slang
--- /dev/null
+++ b/tests/c.slang
@@ -0,0 +1,100 @@
DIFF
i=1; while [ "$i" -le 100 ]; do echo "+line $i" >> "$T/run/pr-diff.reference"; i=$((i + 1)); done

calls() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }
# has <log> <call> <text>: the state sent in that call (0-based) contains <text>.
has() { python3 -c 'import json,sys; s=json.loads(open(sys.argv[1]).read().splitlines()[int(sys.argv[2])])["request"]["state"]; sys.exit(0 if sys.argv[3] in s else 1)' "$@"; }
# hasnt <log> <call> <text>: that call was made and its state does not contain <text>.
hasnt() { [ "$(calls "$1")" -gt "$2" ] && ! has "$@"; }
# The finding at tests/c.slang:80 gets the hunk header and new lines 55 to 100 only.
around_line_80() { has "$1" 0 '@@ -0,0 +1,100 @@' && has "$1" 0 '+line 55' && has "$1" 0 '+line 100' && hasnt "$1" 0 '+line 54'; }

echo "shadow-findings.py:"
DECIDE_LOG="$T/direct.log" python3 "$HERE/shadow-findings.py" "$T/run/github-review.md" "$T/hooks/lib/decide.sh" > "$T/direct.out"
check "one call per finding, none for the table row or the inline path" test "$(calls "$T/direct.log")" = 3
check "workflow review-finding, outcome posted, the location as ref" \
  python3 -c 'import json,sys; a=[json.loads(l)["args"] for l in open(sys.argv[1])]; sys.exit(0 if all(x[:2] == ["review-finding", "posted"] for x in a) and a[0][2] == "tests/c.slang:80" else 1)' "$T/direct.log"
check "three questions, each with instructions" \
  python3 -c 'import json,sys; q=json.loads(open(sys.argv[1]).readline())["request"]["questions"]; sys.exit(0 if sorted(q) == ["introduced_by_pr", "real_defect", "severity"] and all(v["instructions"] for v in q.values()) and q["severity"]["criteria"] == ["nit", "minor", "major", "blocker"] else 1)' "$T/direct.log"
check "a heading finding ends at the next heading of its level" hasnt "$T/direct.log" 0 'Inline comments'
check "a long hunk is cut to the lines around the finding" around_line_80 "$T/direct.log"
check "state has the location and the whole finding" has "$T/direct.log" 1 $'src/a.cpp:3:\n\n**`src/a.cpp:3`**\n\n🔴 **Bug**: Wrong value\n\n**Suggested fix**'
check "state has the hunk around the line" has "$T/direct.log" 1 '+  return x;'
check "a finding ends where the clarity section starts" hasnt "$T/direct.log" 1 'Clarity (1)'
check "a clarity item ends at </details>" hasnt "$T/direct.log" 2 'All three reviewers'
check "a line outside the diff says so" has "$T/direct.log" 2 'no hunk of the reviewed diff covers this line'
check "one run-log line per finding" test "$(grep -c '"answered": true' "$T/direct.out")" = 3

# Line comments (post-back.sh --inline): src/a.cpp:3 repeats a body finding, tests/c.slang:90 is new.
cat > "$T/run/inline.json" <<'JSON'
[{"path": "src/a.cpp", "line": 3, "body": "Wrong value"},
 {"path": "tests/c.slang", "line": 90, "body": "This check never runs."},
 {"path": "no-line.cpp", "body": "skipped"}]
JSON
refs() { python3 -c 'import json,sys; print(" | ".join(json.loads(l)["args"][2] for l in open(sys.argv[1])))' "$1"; }
DECIDE_LOG="$T/inline.log" python3 "$HERE/shadow-findings.py" "$T/run/github-review.md" "$T/hooks/lib/decide.sh" o/r 7 "$T/run/inline.json" > /dev/null
check "line comments are findings; a body finding at the same line is asked once" test "$(calls "$T/inline.log")" = 4
check "each ref names the repository, PR and line" test "$(refs "$T/inline.log")" = "o/r#7 src/a.cpp:3 | o/r#7 tests/c.slang:90 | o/r#7 tests/c.slang:80 | o/r#7 tests/b.slang:20"
check "a line comment's state has its text and hunk" has "$T/inline.log" 1 'This check never runs.'

echo "post-back.sh:"
post() { PATH="$T/stub:$PATH" NANOCLAW_HOOKS_DIR="$T/hooks" DECIDE_LOG="$T/post.log" bash "$HERE/post-back.sh" o/r 7 "$T/run/github-review.md" > /dev/null 2>&1; }
post
check "flag off: posts and starts nothing" test $? = 0 -a ! -e "$T/run/shadow-findings"
NANOCLAW_DECISIONS=shadow GH_DENY=1 post
check "post refused: exit 3 and starts nothing" test $? = 3 -a ! -e "$T/run/shadow-findings"
NANOCLAW_DECISIONS=shadow post
check "shadow: the post still exits 0" test $? = 0
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "$T/run/shadow-findings/exit-status" ] && break; sleep 1; done
check "shadow: the detached check asks about each finding" test "$(calls "$T/post.log")" = 3
check "shadow: the ref names the repository and PR" test "$(refs "$T/post.log" | cut -d' ' -f1)" = "o/r#7"

echo
echo "shadow-findings.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
