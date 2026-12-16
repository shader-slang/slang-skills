#!/usr/bin/env python3
"""Ask the group's decision model about each finding of a posted review, in shadow mode.

Usage: shadow-findings.py <posted-body.md> <decide.sh> [<repo> <pr> [<line-comments.json>]]

post-back.sh starts this detached after a post when NANOCLAW_DECISIONS=shadow. A finding is a
block that starts at a header naming `path:line` in backticks, as Reviewer A's inline comments
(**`src/x.cpp:12`**) and the clarity items do. decide.sh (workflow `review-finding`, outcome
`posted`) gets the finding, its location and the diff hunk there, and records the answers in
decisions.jsonl; the run log gets one line per finding. The review is already posted, so no
answer changes it. The line comments post-back.sh posted with --inline (`{path, line, body}`) are
findings too; a body finding at the same path and line is the same finding and is asked once.
With the repository and PR, each call's ref is `<repo>#<pr> <path>:<line>`, which names the
finding in decisions.jsonl.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

HEAD_RE = re.compile(r"^(?:(#{2,6})\s+[^`\n]*|\*\*[^*`\n]*)`([^`\s]+?):(\d+)(?:[-–:]\d+)?`")
HUNK_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@", re.MULTILINE)
CONTEXT_LINES = 25
QUESTIONS = {
    "real_defect": {
        "type": "noul",
        "instructions": "The finding describes a real defect in the code this pull request changes, "
        "not a style preference, a wording nit or a speculative concern.",
    },
    "severity": {
        "type": "score",
        "instructions": "How serious the problem the finding describes would be if it is real.",
        "criteria": ["nit", "minor", "major", "blocker"],
    },
    "introduced_by_pr": {
        "type": "noul",
        "instructions": "The problem the finding describes is introduced by this pull request's diff, "
        "not already present in the code before it.",
    },
}


def findings(body: str) -> list[tuple[str, int, str]]:
    """(path, line, text) for each finding of `body`. A finding ends at the next finding
    header, at a heading of its level or above, or at either end of the collapsed clarity
    section (a `<details>` or `</details>` line)."""
    out, where, cur, level = [], None, [], 0
    for line in body.splitlines():
        head, heading = HEAD_RE.match(line), re.match(r"^(#{1,6})\s", line)
        ends = head or line.startswith(("<details", "</details>")) or (heading and len(heading.group(1)) <= level)
        if where and ends:
            out.append((*where, "\n".join(cur).strip()))
            where = None
        if head:
            where, cur = (head.group(2), int(head.group(3))), [line]
            # A bold header sits below every heading level, so any heading ends its finding.
            level = len(head.group(1)) if head.group(1) else 7
        elif where:
            cur.append(line)
    if where:
        out.append((*where, "\n".join(cur).strip()))
    return out


def hunk_around(diff: str, path: str, line: int) -> str:
    """The header of the hunk of `diff` that covers new-side `line` of `path`, and
    CONTEXT_LINES diff lines each side of that line; "" when no hunk covers it."""
    for section in re.split(r"^(?=diff --git )", diff, flags=re.MULTILINE):
        name = re.match(r"diff --git a/\S+ b/(\S+)", section)
        if not name or name.group(1) != path:
            continue
        hunks = list(HUNK_RE.finditer(section))
        for i, h in enumerate(hunks):
            if not int(h.group(1)) <= line < int(h.group(1)) + int(h.group(2) or 1):
                continue
            lines = section[h.start() : hunks[i + 1].start() if i + 1 < len(hunks) else None].splitlines()
            # The new-side lines of a hunk are its context and added lines, numbered from its start.
            new = [j for j, text in enumerate(lines) if j and not text.startswith(("-", "\\"))]
            at = new[line - int(h.group(1))]
            return "\n".join([lines[0], *lines[max(1, at - CONTEXT_LINES) : at + CONTEXT_LINES + 1]])
    return ""


def line_comments(path: str) -> list[tuple[str, int, str]]:
    """(path, line, text) for each line comment of a post-back.sh --inline file; [] without one."""
    try:
        comments = json.loads(Path(path).read_text(encoding="utf-8")) if path else []
    except (OSError, ValueError):
        return []
    return [(c["path"], int(c["line"]), f"**`{c['path']}:{c['line']}`**\n\n{c['body']}")
            for c in comments if isinstance(c, dict) and c.get("path") and str(c.get("line", "")).isdigit() and c.get("body")]


def main(body_path: str, decide: str, repo: str = "", pr: str = "", inline: str = "") -> None:
    # compose-and-run.sh keeps the diff it reviewed in the run directory, beside the body.
    diff_file = Path(body_path).resolve().parent / "pr-diff.reference"
    diff = diff_file.read_text(encoding="utf-8", errors="replace") if diff_file.exists() else ""
    asked = line_comments(inline)
    seen = {(path, line) for path, line, _ in asked}
    asked += [f for f in findings(Path(body_path).read_text(encoding="utf-8", errors="replace")) if f[:2] not in seen]
    for path, line, text in asked:
        hunk = hunk_around(diff, path, line) or "(no hunk of the reviewed diff covers this line)"
        state = f"Review finding at {path}:{line}:\n\n{text[:4000]}\n\nDiff hunk at that line:\n\n{hunk[:3000]}"
        request = json.dumps({"state": state, "questions": QUESTIONS})
        ref = f"{repo}#{pr} {path}:{line}" if repo and pr else f"{path}:{line}"
        try:
            proc = subprocess.run(["bash", decide, "review-finding", "posted", ref], input=request,
                                  capture_output=True, text=True, timeout=120, check=False)
            print(f"{path}:{line} {proc.stdout.strip()}", flush=True)
        except (OSError, subprocess.SubprocessError) as err:
            print(f"{path}:{line} decide.sh failed: {err}", flush=True)


if __name__ == "__main__":
    main(*sys.argv[1:6])
