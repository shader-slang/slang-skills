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
"""
from __future__ import annotations

import json
import re
import sys

HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")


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


def main(files_path, comments_path, kept_path, outside_path):
    files = {}
    with open(files_path) as fh:
        for row in fh:
            if row.strip():
                f = json.loads(row)
                files[f["filename"]] = right_lines(f.get("patch"))
    with open(comments_path) as fh:
        comments = json.load(fh)
    kept = [c for c in comments if anchorable(c, files)]
    outside = [c for c in comments if not anchorable(c, files)]
    with open(kept_path, "w") as fh:
        json.dump(kept, fh)
    with open(outside_path, "w") as fh:
        for c in outside:
            where = f"{c.get('path')}:{c.get('line')}"
            if c.get("start_line"):
                where = f"{c.get('path')}:{c['start_line']}-{c.get('line')}"
            fh.write(f"**`{where}`**\n\n{c.get('body', '').strip()}\n\n")
    print(f"inline-split: {len(kept)} on the diff, {len(outside)} outside it")


if __name__ == "__main__":
    main(*sys.argv[1:5])
