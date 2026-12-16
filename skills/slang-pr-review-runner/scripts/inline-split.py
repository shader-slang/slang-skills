#!/usr/bin/env python3
"""Split review line comments into those GitHub can anchor and those it cannot.

Usage: inline-split.py <files.jsonl> <comments.json> <kept.json> <outside.md>

files.jsonl holds one {"filename", "patch"} object per line, as printed by
`gh api --paginate repos/R/pulls/N/files --jq '.[] | {filename, patch}'`.
comments.json is the array post-review.sh received: {path, line, body, side?,
start_line?, start_side?}. GitHub rejects a whole review with 422 when any one
comment sits on a line outside the PR diff, so a comment is kept only when its
line (and start_line) are new-side lines of one hunk of that file's patch.
The others go to outside.md as `**path:line**` sections, which post-review.sh
appends to the review body. Consider a finding on a caller three files away
from the change: it still reaches the author, in the body instead of on a line.

A line comment is a short note on one line, so a comment with more than
PROSE_LIMIT characters of prose (text outside fenced code blocks) also goes to
outside.md, and stderr names it so the reviewer can shorten it next time.
"""
from __future__ import annotations

import json
import re
import sys

HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
FENCE = re.compile(r"^ {0,3}(```|~~~).*?^ {0,3}\1[^\n]*$", re.MULTILINE | re.DOTALL)
PROSE_LIMIT = 400


def right_lines(patch):
    """Return {new-side line number: hunk index} for every added or context line of a patch."""
    lines, hunk, new = {}, -1, 0
    for text in (patch or "").splitlines():
        m = HUNK.match(text)
        if m:
            hunk, new = hunk + 1, int(m.group(1))
        elif hunk >= 0 and text[:1] in ("+", " "):
            lines[new] = hunk
            new += 1
    return lines


def anchorable(c, files):
    """Return whether GitHub can place comment c on the new side of the diff."""
    lines = files.get(c.get("path"))
    if lines is None or c.get("side", "RIGHT") != "RIGHT" or c.get("line") not in lines:
        return False
    start = c.get("start_line")
    return start is None or (start < c["line"] and lines.get(start) == lines[c["line"]])


def prose_length(body):
    """Return the number of characters in body outside fenced code blocks."""
    return len(FENCE.sub("", body or "").strip())


def where(c):
    """Return the `path:line` or `path:start-line` label of comment c."""
    if c.get("start_line"):
        return f"{c.get('path')}:{c['start_line']}-{c.get('line')}"
    return f"{c.get('path')}:{c.get('line')}"


def main(files_path, comments_path, kept_path, outside_path):
    files = {}
    with open(files_path) as fh:
        for row in fh:
            if row.strip():
                f = json.loads(row)
                files[f["filename"]] = right_lines(f.get("patch"))
    with open(comments_path) as fh:
        comments = json.load(fh)
    kept, outside, long = [], [], 0
    for c in comments:
        n = prose_length(c.get("body"))
        if n > PROSE_LIMIT:
            print(f"inline-split: {where(c)} has {n} characters of prose (limit {PROSE_LIMIT}); "
                  "moved to the review body. Keep a line comment to a short note.", file=sys.stderr)
            long += 1
        (kept if n <= PROSE_LIMIT and anchorable(c, files) else outside).append(c)
    with open(kept_path, "w") as fh:
        json.dump(kept, fh)
    with open(outside_path, "w") as fh:
        for c in outside:
            fh.write(f"**`{where(c)}`**\n\n{c.get('body', '').strip()}\n\n")
    print(f"inline-split: {len(kept)} on a line, {len(outside)} in the body ({long} too long)")


if __name__ == "__main__":
    main(*sys.argv[1:5])
