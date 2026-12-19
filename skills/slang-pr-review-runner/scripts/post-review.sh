#!/usr/bin/env bash
#
# post-review.sh — post the merged review back to GitHub as a COMMENT-state
# review, with optional inline comments. Always uses event=COMMENT — never
# APPROVE or REQUEST_CHANGES (matches production's policy in
# shader-slang/slang/.github/workflows/claude-pr-review.yml).
#
# Usage: post-review.sh <repo> <pr-number> <body-file> [inline-comments-json]
#   repo:                  owner/name
#   pr-number:             numeric
#   body-file:             path to the markdown body for the review
#   inline-comments-json:  optional path to a file containing a JSON array
#                          of {path, line, body, side?, start_line?, start_side?}
#                          for inline per-line comments
#
# Behavior:
#   - Comments on lines outside the PR diff move into the body under
#     "Other comments" (inline-split.py; also comments too long for a line); if GitHub still answers
#     422, all comments go to the body.
#   - On 403 (token lacks pull_requests:write on this repo): logs and exits
#     non-zero. The wrapping workflow falls back to send_file only.
#   - A POST can fail at the gateway (for example 502) after GitHub has
#     created the review. So before it posts, and again after a failed post,
#     the script looks for a bot review with the same body; if one is there,
#     it reports that review and does not post again.
#   - On any other failure: logs the error body and exits non-zero.
#   - Always followed by a safety-net pass that dismisses any APPROVED or
#     CHANGES_REQUESTED reviews from the bot — production's belt-and-
#     suspenders pattern.
#
# Requires: gh, jq. Token must have pull_requests:write.
set -uo pipefail

REPO="${1:?repo required (owner/name)}"
PR="${2:?pr number required}"
BODY_FILE="${3:?body-file path required}"
INLINE_FILE="${4:-}"
BOT_LOGIN="${BOT_LOGIN:-nv-slang-bot}"

if [ ! -s "$BODY_FILE" ]; then
  echo "post-review.sh: body file $BODY_FILE is empty or missing — refusing to post" >&2
  exit 2
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# build_payload <files.jsonl>: write $WORK/payload.json. Line comments GitHub
# cannot anchor to the diff in <files.jsonl> move into the body (inline-split.py),
# because one unanchorable comment makes GitHub reject the whole review (422).
# event=COMMENT is hard-coded; the inner CLI does not pick the state.
build_payload() {
  cp "$BODY_FILE" "$WORK/body.md"
  echo '[]' > "$WORK/kept.json"
  if [ -n "$INLINE_FILE" ] && [ -s "$INLINE_FILE" ]; then
    python3 "$SCRIPT_DIR/inline-split.py" "$1" "$INLINE_FILE" "$WORK/kept.json" "$WORK/outside.md" >&2 || return 1
    if [ -s "$WORK/outside.md" ]; then
      printf '\n\n### Other comments\n\n' >> "$WORK/body.md"
      cat "$WORK/outside.md" >> "$WORK/body.md"
    fi
  fi
  jq -n --rawfile body "$WORK/body.md" --slurpfile comments "$WORK/kept.json" \
    '{event: "COMMENT", body: $body} + (if ($comments[0] | length) > 0 then {comments: $comments[0]} else {} end)' \
    > "$WORK/payload.json"
}

post_payload() {
  gh api "repos/$REPO/pulls/$PR/reviews" --method POST --input "$WORK/payload.json" >"$RESPONSE_FILE" 2>&1
}

# find_posted_review: print "<id> <url>" of the newest bot review on the PR
# whose body is the body of $WORK/payload.json (trailing whitespace ignored),
# or nothing. The review heading names the round and the commit, so a review
# with the same body is the same post.
find_posted_review() {
  gh api --paginate "repos/$REPO/pulls/$PR/reviews" 2>/dev/null \
    | jq -rs --slurpfile p "$WORK/payload.json" --arg bot "${BOT_LOGIN}[bot]" '
        def norm: sub("\\s+$"; "");
        (add // []) | map(select(.user.login == $bot and ((.body // "") | norm) == ($p[0].body | norm)))
        | last | select(. != null) | "\(.id) \(.html_url)"' 2>/dev/null
}

: > "$WORK/files.jsonl"
if [ -n "$INLINE_FILE" ] && [ -s "$INLINE_FILE" ]; then
  gh api --paginate "repos/$REPO/pulls/$PR/files" --jq '.[] | {filename, patch}' > "$WORK/files.jsonl" 2>/dev/null \
    || : > "$WORK/files.jsonl"
fi
build_payload "$WORK/files.jsonl" || { echo "post-review.sh: cannot read $INLINE_FILE" >&2; exit 2; }

# Post via REST; gh prints non-2xx bodies to stderr. If GitHub still rejects
# the line comments (422), post again with every comment in the body, so the
# review itself always lands.
RESPONSE_FILE="$WORK/response"
POSTED=$(find_posted_review)
if [ -n "$POSTED" ]; then
  echo "post-review.sh: this review is already on the PR, so it is not posted again: id=${POSTED%% *} url=${POSTED#* }"
  STATUS=0
else
  post_payload
  STATUS=$?
  if [ "$STATUS" -ne 0 ] && [ "$(jq 'length' "$WORK/kept.json")" -gt 0 ] && grep -q "422" "$RESPONSE_FILE"; then
    echo "post-review.sh: GitHub rejected the line comments; posting them in the body" >&2
    build_payload /dev/null && post_payload
    STATUS=$?
  fi
  [ "$STATUS" -ne 0 ] && POSTED=$(find_posted_review)
fi
if [ -n "$POSTED" ] && [ "$STATUS" -ne 0 ]; then
  echo "post-review.sh: posted review id=${POSTED%% *} url=${POSTED#* } (GitHub answered an error after it created the review)"
elif [ -n "$POSTED" ]; then
  :
elif [ "$STATUS" -eq 0 ]; then
  REVIEW_ID=$(jq -r '.id // empty' "$RESPONSE_FILE")
  REVIEW_URL=$(jq -r '.html_url // empty' "$RESPONSE_FILE")
  echo "post-review.sh: posted review id=$REVIEW_ID url=$REVIEW_URL"
else
  if grep -q "Resource not accessible by integration\|403" "$RESPONSE_FILE"; then
    echo "post-review.sh: 403 — bot token lacks pull_requests:write on $REPO. Skipping post; review will be returned via send_file only." >&2
    exit 3
  fi
  echo "post-review.sh: post failed (exit $STATUS):" >&2
  cat "$RESPONSE_FILE" >&2
  exit "$STATUS"
fi

# --- Safety net: dismiss any APPROVED / CHANGES_REQUESTED reviews from
# the bot. The CLI is instructed to use COMMENT only, but prompt-level
# constraints aren't mechanically enforced. This step guarantees no bot
# review can affect merge eligibility (matches production's pattern).
DISMISSED=0
for r in $(gh api "repos/$REPO/pulls/$PR/reviews" \
            --jq ".[] | select(.user.login==\"${BOT_LOGIN}[bot]\" and (.state==\"APPROVED\" or .state==\"CHANGES_REQUESTED\")) | .id" 2>/dev/null); do
  if gh api -X PUT "repos/$REPO/pulls/$PR/reviews/$r/dismissals" \
       -f message="Bot reviews must be COMMENT-state only; auto-dismissed by post-review.sh." >/dev/null 2>&1; then
    DISMISSED=$((DISMISSED + 1))
  fi
done

if [ "$DISMISSED" -gt 0 ]; then
  echo "post-review.sh: safety-net dismissed $DISMISSED non-COMMENT bot reviews on $REPO#$PR"
fi
