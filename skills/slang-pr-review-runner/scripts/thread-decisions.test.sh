#!/usr/bin/env bash
# Tests for thread-decisions.py (and cleanup.sh --decisions, which runs it): list shows the
# bot's open threads; apply replies, resolves only settled threads, minimizes only reviews
# with no open thread, and in act mode lets the decision model keep a thread open. The model
# sees a moved thread where its line is now. A stub `gh` answers from a fixture that reflects
# earlier resolves, and logs every mutation.
#
# Usage: bash scripts/thread-decisions.test.sh   (exit 0 = all passed)
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PASS=0
FAIL=0
check() { local name="$1"; shift; if "$@"; then PASS=$((PASS + 1)); echo "  ok   $name"; else FAIL=$((FAIL + 1)); echo "  FAIL $name"; fi; }

T="$(mktemp -d "${TMPDIR:-/tmp}/thread-decisions-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/stub"
cat > "$T/stub/gh" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
log = os.environ["GH_LOG"]
fields = {}
for i, a in enumerate(args):
    if a in ("-f", "-F"):
        k, _, v = args[i + 1].partition("=")
        fields[k] = v
q = fields.get("query", "")
done = open(log).read().split("\n") if os.path.exists(log) else []
def out(line):
    with open(log, "a") as fh:
        fh.write(line + "\n")
if args[:2] == ["api", "repos/o/r/contents/src/a.cpp?ref=HEAD1"]:
    print("\n".join(f"code line {n}" for n in range(1, 60)))
elif args[:2] == ["api", "repos/o/r/compare/C0...HEAD1"]:
    print(json.dumps({"behind_by": int(os.environ.get("FORCE_PUSHED", "0")), "files": [{"filename": "src/a.cpp",
        "patch": "@@ -10,2 +10,5 @@\n ten\n+n1\n+n2\n+n3\n eleven\n@@ -18,1 +21,2 @@\n-old\n+new\n+new2"}]}))
elif "reviewThreads(last" in q:
    def thread(tid, review, author, resolved=False, replies=(), line=20):
        comments = [{"author": {"login": author}, "body": f"finding {tid}", "url": f"https://x/{tid}",
                     "pullRequestReview": {"id": review}}]
        comments += [{"author": {"login": "human"}, "body": r, "url": "u", "pullRequestReview": {"id": "RH"}} for r in replies]
        return {"id": tid, "isResolved": resolved or f"resolve {tid}" in done, "isOutdated": line is None,
                "path": "src/a.cpp", "line": line, "originalLine": 18, "comments": {"nodes": comments},
                "origin": {"nodes": [{"diffHunk": f"@@ -16,3 +16,3 @@\n ctx\n-was\n+finding line {tid}",
                                      "originalCommit": {"oid": "C0"}}]}}
    def review(rid, author, minimized=False):
        return {"id": rid, "isMinimized": minimized or f"minimize {rid}" in done, "author": {"login": author}}
    print(json.dumps({"data": {"repository": {"pullRequest": {
        "headRefOid": "HEAD1",
        "reviews": {"nodes": [review("R1", "nv-slang-bot"), review("R2", "nv-slang-bot"), review("R3", "human"),
                              review("R4", "nv-slang-bot", minimized=True), review("R5", "nv-slang-bot")]},
        "reviewThreads": {"nodes": [thread("T1", "R1", "nv-slang-bot", replies=["Fixed it"]), thread("T2", "R1", "nv-slang-bot", line=None),
                                    thread("T3", "R2", "nv-slang-bot"), thread("T4", "R3", "human"),
                                    thread("T5", "R2", "nv-slang-bot", resolved=True)]}}}}}))
elif "addPullRequestReviewThreadReply" in q:
    out(f"reply {fields['t']} {fields['b']}")
    print('{"data": {}}')
elif "resolveReviewThread" in q:
    out(f"resolve {fields['t']}")
    print('{"data": {}}')
elif "minimizeComment" in q:
    out(f"minimize {fields['t']}")
    print('{"data": {}}')
else:
    sys.exit(f"stub gh: unexpected {args}")
STUB
cat > "$T/stub/decide.sh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = --mode ]; then echo "$DECIDE_MODE"; exit 0; fi
REQ=$(cat)
echo "decide $1 $2 $3 line=$(jq -r .state.line <<< "$REQ") code=$(jq -r '.state.code_now | split("\n") | length' <<< "$REQ")" \
  "then=$(jq -r '.state.code_then | split("\n") | last' <<< "$REQ")" >> "$GH_LOG"
jq -cn --arg c "$DECIDE_ANSWER" --argjson p "${DECIDE_CONF:-0.99}" --arg m "${DECIDE_MODEL_ID:-openai/gpt-6-luna-decisions}" \
  '{answered: true, model: $m, answers: {status: {type: "choice", choice: $c, confidence: $p}}}'
STUB
chmod +x "$T/stub/gh"
cat > "$T/decisions.json" <<'JSON'
[{"thread": "T1", "decision": "fixed", "reply": "Fixed in abc1234."},
 {"thread": "T2", "decision": "no_longer_applies", "reply": "@author the function is gone."},
 {"thread": "T3", "decision": "still_applies"}]
JSON

# run <name> <decide mode> <decide answer> <command...>
run() {
  local n="$1" mode="$2" answer="$3"; shift 3
  : > "$T/$n.log"
  GH_LOG="$T/$n.log" PATH="$T/stub:$PATH" DECIDE_SH="$T/stub/${mode:+decide.sh}" DECIDE_MODE="$mode" \
    DECIDE_ANSWER="$answer" "$@" > "$T/$n.out" 2>&1
}
did() { grep -qxF "$2" "$T/$1.log"; }
didnt() { ! grep -qF "$2" "$T/$1.log"; }

echo "thread-decisions.py:"
run list "" "" python3 "$HERE/thread-decisions.py" list o/r 7
check "list: the bot's open threads only" bash -c '[ "$(jq -c "[.[].thread]" "$0")" = "[\"T1\",\"T2\",\"T3\"]" ]' "$T/list.out"
check "list: every comment of a thread" bash -c '[ "$(jq -r ".[0].comments[1].body" "$0")" = "Fixed it" ]' "$T/list.out"

run off "" "" python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "off: replies to a fixed thread" did off "reply T1 Fixed in abc1234."
check "off: a reply starting with @ is sent as text" did off "reply T2 @author the function is gone."
check "off: resolves fixed and no-longer-applicable threads" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "resolve T2" "$0"' "$T/off.log"
check "off: keeps a still-applicable thread open" didnt off "resolve T3"
check "off: minimizes a review whose threads are all settled" did off "minimize R1"
check "off: minimizes a review with no threads" did off "minimize R5"
check "off: keeps a review that holds an open thread" didnt off "minimize R2"
check "off: leaves a human review and a minimized one" bash -c '! grep -qE "minimize R(3|4)" "$0"' "$T/off.log"
check "off: asks no model" didnt off "decide"

run shadow shadow still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "shadow: asks the model about each decided thread, with the code" bash -c '[ "$(grep -c "^decide review-thread .* code=31 " "$0")" = 3 ]' "$T/shadow.log"
check "shadow: passes the reviewer's decision, the ref and the diff the finding was on" did shadow "decide review-thread fixed o/r#7 src/a.cpp:20 line=20 code=31 then=+finding line T1"
check "shadow: a moved thread is judged where its line is now" grep -q "^decide review-thread no_longer_applies o/r#7 src/a.cpp:18 line=21 code=31 " "$T/shadow.log"
FORCE_PUSHED=1 run pushed shadow still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "shadow: after a force-push a moved thread has no code now" grep -q "^decide review-thread no_longer_applies o/r#7 src/a.cpp:18 line=null code=0 " "$T/pushed.log"
check "shadow: the model's answer changes nothing" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "minimize R1" "$0"' "$T/shadow.log"

run act act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: the model keeps a thread open the reviewer would resolve" bash -c '! grep -qE "resolve T(1|2)" "$0"' "$T/act.log"
check "act: and drops its reply" didnt act "reply T1"
check "act: the review holding it stays" didnt act "minimize R1"
check "act: reports what the model kept" grep -q "the model kept 2" "$T/act.out"

DECIDE_CONF=0.1 run unsure act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: a veto below the confidence floor lets the resolve through" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "resolve T2" "$0"' "$T/unsure.log"

NEMO=nvidia/nemotron-deciffusion/nemotron-deciffusion-8b
DECIDE_CONF=0.8 run lunafloor act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: each model has its own floor (0.8 clears the first model's)" bash -c '! grep -qE "resolve T(1|2)" "$0"' "$T/lunafloor.log"
DECIDE_MODEL_ID=$NEMO DECIDE_CONF=0.8 run nemolow act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: (but not the second model's)" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "resolve T2" "$0"' "$T/nemolow.log"
DECIDE_MODEL_ID=$NEMO DECIDE_CONF=0.9 run nemohigh act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: the second model vetoes above its own floor" bash -c '! grep -qE "resolve T(1|2)" "$0"' "$T/nemohigh.log"
DECIDE_MODEL_ID=other/model DECIDE_CONF=0.99 run unmeasured act still_applies python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: a model with no measured floor never vetoes" bash -c 'grep -qx "resolve T1" "$0" && grep -qx "resolve T2" "$0"' "$T/unmeasured.log"

run agree act fixed python3 "$HERE/thread-decisions.py" apply o/r 7 "$T/decisions.json"
check "act: an agreeing model lets the resolve through" did agree "resolve T1"

echo "cleanup.sh --decisions:"
run cleanup "" "" bash "$HERE/cleanup.sh" --decisions "$T/decisions.json" o/r 7
check "runs the decisions" bash -c 'grep -qx "resolve T1" "$0" && ! grep -qx "resolve T3" "$0"' "$T/cleanup.log"

echo
echo "thread-decisions.test.sh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
