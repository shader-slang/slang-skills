#!/usr/bin/env python3
"""List the bot's open review threads on a PR, and carry out the reviewer's decision on each.

Usage:
  thread-decisions.py list  <repo> <pr> [bot-login]                   > threads.json
  thread-decisions.py apply <repo> <pr> <decisions.json> [bot-login]

`list` prints each unresolved thread the bot started: its id, path, line, whether GitHub marks
it outdated, the diff it was written on, its URL and every comment with its author, so the
reviewer can judge it against the new head and the replies. A thread someone resolved is not
listed and is never touched.

`apply` takes one decision per thread, `[{"thread", "decision", "reply"?}]` with decision
`fixed`, `no_longer_applies` or `still_applies`. It posts the reply, if any, and resolves a fixed
or no-longer-applicable thread; a still-applicable thread stays open. A thread with no decision
is left as it is. Then it marks an earlier bot review outdated only when none of its threads is
open, so a review is hidden once everything it raised is settled and not before.

The group's decision model checks each decision (decide.sh workflow `review-thread`). It sees the
diff the finding was written against and the same place in the file now. In shadow mode it only
records its answer beside the reviewer's. In act mode an answered `still_applies` with confidence
at least its model's VETO_FLOORS entry keeps a thread open that the reviewer would resolve, and
drops the reply:
resolving a finding that still holds hides it from the author, while keeping a settled one open
costs a click.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys

SETTLED = ("fixed", "no_longer_applies")
CONTEXT_LINES = 15
HUNK_LINES = 20
# A still_applies answer below its model's floor does not keep a thread open: lower answers were
# wrong too often on threads that were already fixed. Each decision model has its own confidence
# scale, so each floor was measured for its model on the same fixed threads. A model with no
# measured floor only records its answers, as in shadow mode.
VETO_FLOORS = {
    "openai/gpt-6-luna-decisions": 0.7,
    "nvidia/nemotron-deciffusion/nemotron-deciffusion-8b": 0.85,
}
HUNK_HEADER = re.compile(r"@@ -(\d+)(?:,\d+)? \+(\d+)")
THREAD_FIELDS = """id isResolved isOutdated path line originalLine
      origin: comments(first: 1) { nodes { diffHunk originalCommit { oid } } }
      comments(first: 30) { nodes { author { login } body url pullRequestReview { id } } }"""
DECIDE_SH = os.environ.get("DECIDE_SH", "/app/hooks/lib/decide.sh")
PULL_QUERY = """
query($owner: String!, $name: String!, $pr: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $pr) {
    headRefOid
    reviews(last: 100) { nodes { id isMinimized author { login } } }
    reviewThreads(last: 100) { nodes { """ + THREAD_FIELDS + """ } } } } }"""
REPLY = """mutation($t: ID!, $b: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $t, body: $b}) { comment { id } } }"""
RESOLVE = "mutation($t: ID!) { resolveReviewThread(input: {threadId: $t}) { thread { isResolved } } }"
MINIMIZE = """mutation($t: ID!) {
  minimizeComment(input: {subjectId: $t, classifier: OUTDATED}) { minimizedComment { isMinimized } } }"""
QUESTION = {
    "status": {
        "type": "choice",
        "instructions": "The first comment is a code review finding on the file at the path in the state; "
        "the later comments are replies. code_then is the diff the finding was written against; its last line "
        "is the line the finding is on. code_now is the same place in the file now, empty when it is gone. "
        "Judge the finding against code_now, comparing it with code_then to see what changed.",
        "criteria": {
            "still_applies": "The problem the finding describes is still present in the code now.",
            "fixed": "The code now addresses the problem the finding describes.",
            "no_longer_applies": "The code the finding concerned was removed or rewritten so the problem "
            "cannot arise, or a reply shows the finding was wrong.",
        },
    }
}


def gh(*args: str) -> str:
    return subprocess.run(["gh", *args], capture_output=True, text=True, check=True).stdout


def graphql(query: str, ints: dict | None = None, **strings: str) -> dict:
    """Run a GraphQL query; `strings` go as -f so a value starting with @ is never read as a file."""
    args = ["api", "graphql", "-f", f"query={query}"]
    for k, v in strings.items():
        args += ["-f", f"{k}={v}"]
    for k, v in (ints or {}).items():
        args += ["-F", f"{k}={v}"]
    return json.loads(gh(*args))["data"]


def pull(repo: str, pr: str) -> dict:
    owner, name = repo.split("/", 1)
    return graphql(PULL_QUERY, {"pr": int(pr)}, owner=owner, name=name)["repository"]["pullRequest"]


def login(node: dict) -> str:
    return (node.get("author") or {}).get("login") or ""


def thread_entry(t: dict) -> dict:
    """Return review thread node t as a list entry: where it is, the diff it was written on, and every comment.

    `line` is the thread's line now, or its original line when GitHub no longer places it (`moved`)."""
    comments = t["comments"]["nodes"]
    origin = (t.get("origin") or {}).get("nodes") or [{}]
    return {"thread": t["id"], "path": t["path"], "line": t["line"] or t["originalLine"], "moved": t["line"] is None,
            "outdated": t["isOutdated"], "url": comments[0]["url"], "hunk": origin[0].get("diffHunk") or "",
            "commit": (origin[0].get("originalCommit") or {}).get("oid") or "",
            "comments": [{"author": login(c), "body": c["body"]} for c in comments]}


def bot_threads(p: dict, bot: str) -> list[dict]:
    """Return the unresolved threads whose first comment is the bot's, with every comment."""
    return [thread_entry(t) for t in p["reviewThreads"]["nodes"]
            if not t["isResolved"] and t["comments"]["nodes"] and login(t["comments"]["nodes"][0]) == bot]


def current_line(repo: str, commit: str, head: str, path: str, line: int) -> int | None:
    """Return the line of `path` at `head` that `line` at `commit` became, or None when it cannot be followed.

    A removed line maps to where the lines that replaced it start. Consider a finding on line 18 when a later
    commit adds three lines above it and rewrites it: the result is 21, the first rewritten line, so the model
    sees what the code became. After a force-push the diff does not run forward from `commit`, so the line is
    not followed."""
    if not commit:
        return None
    try:
        diff = json.loads(gh("api", f"repos/{repo}/compare/{commit}...{head}"))
    except (subprocess.CalledProcessError, ValueError):
        return None
    files = diff.get("files") or []
    if diff.get("behind_by") or len(files) >= 300:
        return None
    f = next((f for f in files if path in (f.get("filename"), f.get("previous_filename"))), None)
    if f is None:
        return line
    if "patch" not in f:
        return None
    old = new = 1
    for row in f["patch"].splitlines():
        m = HUNK_HEADER.match(row)
        if m:
            if int(m[1]) > line:
                break
            old, new = int(m[1]), int(m[2])
        elif row.startswith("+"):
            new += 1
        elif not row.startswith("\\"):
            if old == line:
                return new
            old, new = old + 1, new + (not row.startswith("-"))
    return line + new - old


def thread_state(repo: str, head: str, t: dict) -> dict:
    """Return the state the decision model judges thread t by: code_then, the end of the diff the finding was
    written against, and code_now, the same place in the file at head.

    A thread GitHub no longer places is followed through the changes since the finding, so code_now shows
    what the code became rather than whatever now sits at the old line number."""
    line = current_line(repo, t["commit"], head, t["path"], t["line"]) if t["moved"] else t["line"]
    return {"path": t["path"], "line": line, "outdated": t["outdated"],
            "code_then": "\n".join(t["hunk"].splitlines()[-HUNK_LINES:]),
            "code_now": code_near(repo, head, t["path"], line) if line else "", "comments": t["comments"]}


def code_near(repo: str, head: str, path: str, line: int) -> str:
    """Return the numbered lines of `path` at `head` within CONTEXT_LINES of `line`; "" if it is gone."""
    try:
        text = gh("api", f"repos/{repo}/contents/{path}?ref={head}", "-H", "Accept: application/vnd.github.raw")
    except subprocess.CalledProcessError:
        return ""
    lines = text.splitlines()
    lo, hi = max(1, line - CONTEXT_LINES), min(len(lines), line + CONTEXT_LINES)
    return "\n".join(f"{n}: {lines[n - 1]}" for n in range(lo, hi + 1))


def model_status(repo: str, pr: str, head: str, t: dict, mine: str) -> tuple[str | None, float, str]:
    """Return the decision model's status for thread t, its confidence and the model that answered,
    or (None, 0.0, "") when it did not answer."""
    ref = f"{repo}#{pr} {t['path']}:{t['line']}"
    out = subprocess.run(["bash", DECIDE_SH, "review-thread", mine, ref], capture_output=True, text=True, check=False,
                         input=json.dumps({"state": thread_state(repo, head, t), "questions": QUESTION})).stdout
    try:
        reply = json.loads(out)
        answer = reply["answers"]["status"]
        return answer["choice"], float(answer.get("confidence") or 0.0), str(reply.get("model") or "")
    except (ValueError, KeyError, TypeError):
        return None, 0.0, ""


def mutate(query: str, subject: str, **strings: str) -> bool:
    try:
        graphql(query, t=subject, **strings)
        return True
    except subprocess.CalledProcessError as e:
        print(f"thread-decisions: {subject}: {e.stderr.strip()[:200]}", file=sys.stderr)
        return False


def apply(repo: str, pr: str, decisions_path: str, bot: str) -> None:
    with open(decisions_path) as fh:
        decisions = {d["thread"]: d for d in json.load(fh)}
    p = pull(repo, pr)
    mode = "off"
    if os.path.isfile(DECIDE_SH):
        mode = subprocess.run(["bash", DECIDE_SH, "--mode", "review-thread"], capture_output=True, text=True, check=False).stdout.strip()
    resolved = kept = vetoed = 0
    for t in bot_threads(p, bot):
        d = decisions.get(t["thread"])
        if d is None:
            continue
        mine, reply = d["decision"], d.get("reply")
        if mode in ("shadow", "act"):
            model, confidence, model_id = model_status(repo, pr, p["headRefOid"], t, mine)
            floor = VETO_FLOORS.get(model_id)
            if mode == "act" and mine in SETTLED and model == "still_applies" and floor is not None and confidence >= floor:
                mine, reply, vetoed = "still_applies", None, vetoed + 1
        if reply:
            mutate(REPLY, t["thread"], b=reply)
        if mine in SETTLED and mutate(RESOLVE, t["thread"]):
            resolved += 1
        else:
            kept += 1
    p = pull(repo, pr)
    holding = {c["pullRequestReview"]["id"] for t in p["reviewThreads"]["nodes"] if not t["isResolved"]
               for c in t["comments"]["nodes"][:1] if c.get("pullRequestReview")}
    minimized = sum(mutate(MINIMIZE, r["id"]) for r in p["reviews"]["nodes"]
                    if login(r) == bot and not r["isMinimized"] and r["id"] not in holding)
    print(f"thread-decisions: resolved {resolved}, kept {kept} open (the model kept {vetoed}), "
          f"marked {minimized} settled reviews outdated on {repo}#{pr}")


def main(argv: list[str]) -> None:
    if argv[:1] == ["list"] and len(argv) in (3, 4):
        bot = argv[3] if len(argv) == 4 else "nv-slang-bot"
        json.dump(bot_threads(pull(argv[1], argv[2]), bot), sys.stdout, indent=1)
        print()
    elif argv[:1] == ["apply"] and len(argv) in (4, 5):
        apply(argv[1], argv[2], argv[3], argv[4] if len(argv) == 5 else "nv-slang-bot")
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
