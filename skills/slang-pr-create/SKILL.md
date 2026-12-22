---
allowed-tools: Bash Read Write Edit Grep Glob
argument-hint: '[--repo owner/repo-or-url-or-remote] [--no-draft] [--wsl]'
description: Create and publish a GitHub pull request for Slang work. The branch is pushed to origin (normally the user's fork), and the PR opens in the upstream repository (the parent of origin, or origin itself when it is not a fork) unless the user names another repository or remote. The PR is assigned to the authenticated account and is a draft only for shader-slang/* targets, unless the user asks otherwise. The title, the body and the detailed PR comment follow the PR rules of the target repository (AGENTS.md, CONTRIBUTING.md, the PR template). Use for any Slang-related PR creation request, including shader-slang/* targets when the user does not name this skill. Under WSL it uses Windows-hosted tools unless --wsl is given.
name: slang-pr-create
required-capabilities: shell git github-cli file-read
---
# Slang PR Create

Open a focused PR from the current branch. Push the branch to `origin` and open the PR in the
target repository.

**Usage**: `/slang-pr-create [--repo owner/repo-or-url-or-remote] [--no-draft] [--wsl]`

## Rules

- **Target.** With no argument, the target is the parent of `origin` when `origin` is a fork, else
  `origin`. An explicit `owner/repo`, GitHub URL or remote name is the target; `origin` given
  explicitly means `origin` itself. `upstream` with no `upstream` remote means
  `shader-slang/<origin repo name>`. If an explicit target does not resolve, stop. Do not fall back
  to a default.
- **Draft.** A `shader-slang/*` PR is a draft unless the user passes `--no-draft` or asks for a
  ready PR. Other targets are ready for review.
- **Assignee.** Assign `@me` (the account that `gh` uses). Assign nobody else unless asked.
- **Label.** Use at most one compatibility label: `pr: breaking change` when the change clearly
  breaks compatibility, `pr: non-breaking` when the user says so or it is clear. If unclear, use
  neither. Apply a label only if the target repository has it; never create labels.
- **WSL.** Under WSL, use `git.exe` and `gh.exe` unless the user passes `--wsl`. If they are
  missing, stop and tell the user to install them or rerun with `--wsl`.
- **Text.** Load `slang-ste-writing` before you write the title and both descriptions. Claims
  follow the Code craft rules of `slang-code-writer`. Use the terms of `slang-glossary`.
- **Format.** The target repository owns the PR format. Its rules decide the title, the body (the
  merge commit message) and what goes in a PR comment instead. This skill adds no format of its own.

## Workflow

1. Select the tools and the scratch files. Use `$GIT`, `$GH` and `clean_line` in every later step.

   ```bash
   ARGS=" ${ARGUMENTS:-} "
   USE_WSL_TOOLS=false; case "$ARGS" in *" --wsl "*) USE_WSL_TOOLS=true ;; esac
   DRAFT=true; case "$ARGS" in *" --no-draft "*) DRAFT=false ;; esac
   is_wsl() { [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; }
   choose_tool() {
     t="$1"; if is_wsl && [ "$USE_WSL_TOOLS" = false ]; then t="$1.exe"; fi
     command -v "$t" >/dev/null 2>&1 && { echo "$t"; return 0; }
     echo "Missing tool: $t. Install it, or rerun with --wsl for the native WSL tool." >&2; return 1
   }
   GIT="$(choose_tool git)" || exit 1
   GH="$(choose_tool gh)" || exit 1
   clean_line() { tr -d '\r'; }
   # Scratch files live outside the worktree. gh.exe needs a Windows path.
   git_file() {
     p="$("$GIT" rev-parse --git-path "$1" | clean_line)"
     case "$p" in *\\*|[A-Za-z]:*) is_wsl && p="$(wslpath -u "$p")" ;; esac; echo "$p"
   }
   gh_path() { if [ "${GH%.exe}" != "$GH" ]; then wslpath -w "$1"; else echo "$1"; fi; }
   BODY_FILE="$(git_file slang-pr-body.md)"; DETAIL_FILE="$(git_file slang-pr-detail.md)"
   ```

2. Resolve the target, its default branch and the draft setting. Then check access by reading the
   target repository. Do not use `gh auth status` (see `slang-github`).

   ```bash
   TARGET_ARG=""
   set -- $ARGS
   while [ $# -gt 0 ]; do
     case "$1" in
       --wsl|--no-draft) ;;
       --repo) shift; case "${1:-}" in ""|--*) echo "Missing value for --repo"; exit 1 ;; esac
               TARGET_ARG="$1" ;;
       --repo=*) TARGET_ARG="${1#--repo=}"
                 [ -n "$TARGET_ARG" ] || { echo "Missing value for --repo"; exit 1; } ;;
       *) [ -n "$TARGET_ARG" ] || TARGET_ARG="$1" ;;
     esac
     shift
   done
   ORIGIN_URL="$("$GIT" remote get-url origin 2>/dev/null | clean_line)"
   case "$TARGET_ARG" in
     "") [ -n "$ORIGIN_URL" ] || { echo "No target given and no origin remote"; exit 1; }
         REPO="$("$GH" repo view "$ORIGIN_URL" --json isFork,parent,nameWithOwner --jq \
           'if .isFork and .parent then "\(.parent.owner.login)/\(.parent.name)" else .nameWithOwner end' \
           | clean_line)" ;;
     */*|http://*|https://*|git@github.com:*) REPO="$TARGET_ARG" ;;
     *) if "$GIT" remote get-url "$TARGET_ARG" >/dev/null 2>&1; then
          REPO="$("$GIT" remote get-url "$TARGET_ARG" | clean_line)"
        elif [ "$TARGET_ARG" = upstream ] && [ -n "$ORIGIN_URL" ]; then
          N="${ORIGIN_URL%/}"; N="${N##*/}"; REPO="shader-slang/${N%.git}"
        else
          echo "Cannot resolve the PR target: $TARGET_ARG"; exit 1
        fi ;;
   esac
   REPO="$("$GH" repo view "$REPO" --json nameWithOwner --jq .nameWithOwner | clean_line)"
   [ -n "$REPO" ] || { echo "Cannot resolve the PR target repository"; exit 1; }
   "$GH" api "repos/$REPO" --jq .id || exit 1
   BASE="$("$GH" repo view "$REPO" --json defaultBranchRef --jq .defaultBranchRef.name | clean_line)"
   BRANCH="$("$GIT" branch --show-current | clean_line)"
   case "$REPO" in shader-slang/*) ;; *) DRAFT=false ;; esac
   ```

3. Run `"$GIT" status --short`. If it prints anything, stop. Show the files to the user and ask
   which option to use. Do not commit, stash, discard or push before the user chooses.
   1. Commit all changes: ask for a message, then `"$GIT" add -A && "$GIT" commit -m "<message>"`.
   2. Commit only the staged changes (only if there are staged files): `"$GIT" commit -m "<message>"`.
   3. Stash: `"$GIT" stash push -m "slang-pr-create stash"`, then continue from HEAD.
   4. Abort.

4. Keep the current branch if it is a topic branch. If HEAD is detached or on the default branch,
   make a topic branch from the latest commit subject. You can ask the user for a name when no
   single subject describes the change.

   ```bash
   if [ -z "$BRANCH" ] || [ "$BRANCH" = "$BASE" ]; then
     NEW="$("$GIT" log -1 --pretty=%s | clean_line | tr '[:upper:]' '[:lower:]' \
       | sed -E 's/[^a-z0-9]+/-/g; s/^-+//' | cut -c1-50 | sed -E 's/-+$//')"
     [ -n "$NEW" ] || NEW="slang-pr-$("$GIT" rev-parse --short HEAD | clean_line)"
     C="$NEW"; n=1
     while "$GIT" show-ref --verify --quiet "refs/heads/$C"; do n=$((n + 1)); C="$NEW-$n"; done
     "$GIT" switch -c "$C" || exit 1
     echo "HEAD was on $BASE; created topic branch $C." >&2; BRANCH="$C"
   fi
   ```

5. Check that the branch has commits that are not on the target default branch. If the log is
   empty, stop and report that there is nothing to open.

   ```bash
   "$GIT" fetch "https://github.com/$REPO.git" "$BASE"
   "$GIT" log --oneline FETCH_HEAD..HEAD
   ```

6. Push to `origin`. If there is no `origin`, use the branch's remote, then the first remote. If a
   push is denied, stop. Do not create a fork or add a remote without asking. If the remote branch
   has other work, publish under a new name.

   ```bash
   PUSH_REMOTE=origin
   "$GIT" remote get-url origin >/dev/null 2>&1 \
     || PUSH_REMOTE="$("$GIT" config --get "branch.$BRANCH.remote" | clean_line)"
   [ -n "$PUSH_REMOTE" ] || PUSH_REMOTE="$("$GIT" remote | clean_line | head -n 1)"
   [ -n "$PUSH_REMOTE" ] || { echo "No push remote. Ask before you add one."; exit 1; }
   PR_HEAD="$BRANCH"
   if ! OUT="$("$GIT" push -u "$PUSH_REMOTE" "HEAD:refs/heads/$PR_HEAD" 2>&1)"; then
     echo "$OUT" >&2
     echo "$OUT" | grep -Eiq 'non-fast-forward|fetch first|stale info|already exists|remote contains work' \
       || exit 1
     NEW="$BRANCH-$("$GIT" rev-parse --short HEAD | clean_line)"; PR_HEAD="$NEW"; n=1
     while "$GIT" ls-remote --exit-code --heads "$PUSH_REMOTE" "$PR_HEAD" >/dev/null 2>&1; do
       n=$((n + 1)); PR_HEAD="$NEW-$n"
     done
     echo "Push was rejected; publishing as $PUSH_REMOTE/$PR_HEAD." >&2
     "$GIT" push -u "$PUSH_REMOTE" "HEAD:refs/heads/$PR_HEAD" || exit 1
   fi
   HEAD_REPO="$("$GH" repo view "$("$GIT" remote get-url --push "$PUSH_REMOTE" | clean_line)" \
     --json nameWithOwner --jq .nameWithOwner | clean_line)"
   HEAD_REF="$PR_HEAD"; [ "$HEAD_REPO" = "$REPO" ] || HEAD_REF="${HEAD_REPO%%/*}:$PR_HEAD"
   ```

7. Find the issues that the PR fixes or relates to. First ask GitHub which open issues link this
   branch:

   ```bash
   "$GH" api graphql --paginate --slurp -F owner="${REPO%/*}" -F name="${REPO#*/}" -f query='
   query($owner: String!, $name: String!, $endCursor: String) {
     repository(owner: $owner, name: $name) {
       issues(first: 100, states: OPEN, after: $endCursor) {
         nodes { number repository { nameWithOwner }
                 linkedBranches(first: 20) { nodes { ref { name } } } }
         pageInfo { hasNextPage endCursor }
       } } }' | jq -r --arg b "$BRANCH" '[.[].data.repository.issues.nodes[]
     | select(any(.linkedBranches.nodes[]?; .ref.name == $b))
     | "\(.repository.nameWithOwner)#\(.number)"] | unique | .[]'
   ```

   Without `jq`, read the JSON by hand. If GitHub lists no issue, use the references that the user
   gave, or numbers from clear local evidence (branch name, commit message, task context). Use only
   references you are sure of; a missing reference does not stop the PR. Write `#123` for the
   target repository and `owner/repo#123` for another one. Put each issue in one group:
   - Fixed (the PR fully fixes it): `Fixes #123`.
   - Related (it stays open): `Related to #123`. Do not use a closing keyword.

8. Read the PR rules of the target repository from its default branch (fetched in step 5): the PR
   section of `AGENTS.md`, then `CONTRIBUTING.md` and `.github/PULL_REQUEST_TEMPLATE.md`.

   ```bash
   for doc in AGENTS.md CONTRIBUTING.md .github/PULL_REQUEST_TEMPLATE.md; do
     "$GIT" show "FETCH_HEAD:$doc" 2>/dev/null | clean_line
   done
   ```

   Write the title and the body in `$BODY_FILE` by those rules. Put the issue lines of step 7 where
   the rules or the template put them; omit them when no reference is known. Where the rules ask for
   an AI-assistance line, write it; it replaces a separate attribution line. A repository with no
   PR rules gets a body of at most 1,000 characters: what changes, why, and the issue lines.

9. Write in `$DETAIL_FILE`, as Markdown, what the rules move out of the body. For shader-slang/slang
   that is the process report: a reason for every change, a code trace for each fix in a chain, and
   the input-shape answer of the Problem-solving method in `slang-code-writer`. Start it with
   `_Detailed description. It is a comment so that it stays out of the merge commit message._`
   Keep it well below the GitHub limit of 65,536 characters. With nothing to move, leave the file
   empty and post no comment. `slang-pr-resolve-comments` later adds a `## Reviewer directives`
   section to this comment.

10. Run the checker on both files, and the repository's own PR text check when it has one
    (`extras/pr_text_lint.py` in shader-slang/slang). Fix each real finding and run them again.

    ```bash
    python3 -I "<slang-ste-writing-dir>/scripts/ste_check.py" "$BODY_FILE"
    [ -s "$DETAIL_FILE" ] && python3 -I "<slang-ste-writing-dir>/scripts/ste_check.py" "$DETAIL_FILE"
    if "$GIT" cat-file -e FETCH_HEAD:extras/pr_text_lint.py 2>/dev/null; then
      "$GIT" show FETCH_HEAD:extras/pr_text_lint.py > "$(git_file pr_text_lint.py)"
      python3 -I "$(git_file pr_text_lint.py)" --title "<title>" --body-file "$BODY_FILE"
    fi
    ```

11. Create the PR, then post the detailed comment. Set `COMPAT_LABEL` by the label rule.

    ```bash
    COMPAT_LABEL=""   # "pr: breaking change", "pr: non-breaking", or empty
    LABEL_ARGS=()
    if [ -n "$COMPAT_LABEL" ]; then
      if "$GH" label list --repo "$REPO" --limit 1000 --json name --jq '.[].name' | clean_line \
           | grep -Fxq "$COMPAT_LABEL"; then
        LABEL_ARGS=(--label "$COMPAT_LABEL")
      else
        echo "$REPO has no label '$COMPAT_LABEL'; creating the PR without it." >&2
      fi
    fi
    DRAFT_ARGS=(); [ "$DRAFT" = true ] && DRAFT_ARGS=(--draft)
    PR_URL="$("$GH" pr create --repo "$REPO" --base "$BASE" --head "$HEAD_REF" \
      --title "<title>" --body-file "$(gh_path "$BODY_FILE")" --assignee @me \
      "${DRAFT_ARGS[@]}" "${LABEL_ARGS[@]}" | clean_line)" || exit 1
    echo "$PR_URL"
    [ -s "$DETAIL_FILE" ] && { "$GH" pr comment "$PR_URL" --body-file "$(gh_path "$DETAIL_FILE")" \
      || echo "The detailed comment failed. Retry: $GH pr comment $PR_URL --body-file $(gh_path "$DETAIL_FILE")" >&2; }
    ```

    In native Windows PowerShell, run the same `git.exe` and `gh.exe` commands in the same order.

12. Report the PR URL, the target and base, the head branch and its repository, any renamed push,
    the assignee, the labels, the body length, whether the comment was posted, and the validation
    that ran. If creation fails because of the push remote or the target, explain the failure and
    ask before you add remotes or change the push destination.
