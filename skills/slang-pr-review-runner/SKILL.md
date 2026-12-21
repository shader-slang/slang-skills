---
name: slang-pr-review-runner
license: MIT
description: "Reproduces the shader-slang/slang production PR-review bot (anthropics/claude-code-action@v1 + .github/workflows/claude-pr-review.yml) locally. Same claude CLI, same user prompt, same system-prompt append, same model, same six .claude/agents/* subagents, same deepwiki MCP. The inner CLI produces final-review.md; the wrapping workflow optionally posts it back to GitHub as a COMMENT-state review (event=COMMENT only, never APPROVE/REQUEST_CHANGES) when the orchestrator authorizes (via webhook trigger). Mirrors production's pre-cleanup (minimize prior bot reviews, resolve threads) and post-safety-net (dismiss any non-COMMENT bot reviews). Helper scripts: cleanup.sh (pre), post-review.sh (post). In an open-weights NanoClaw group (NANOCLAW_MODEL_WEIGHTS=open) the same prompt runs on OpenCode with the group's model instead of the claude CLI. Used by the /slang-pr-review workflow."
provides: [code.review]
argument-hint: "[--mode pr|branch|patch] [--pr N|--branch ref|--patch path] [--repo owner/name] [--since sha] [--max-budget-usd $]"
allowed-tools: Bash Read Write Edit Grep Glob mcp__deepwiki__ask_question mcp__nanoclaw__send_message mcp__nanoclaw__send_file
---

# Slang PR Review

Bridges the `/slang-pr-review` workflow's *what* (review this PR) to the *how* (faithful reproduction of the production review pipeline). All scripts live alongside this file; the workflow is responsible for the protocol.

## Pick a script

| Script | Used in workflow Step | What it does |
|---|---|---|
| `scripts/install.sh` | Preflight | Idempotent install of `claude` CLI and `slang/` checkout. Safe to re-run. In an open-weights group it checks for `opencode` and installs no `claude`. |
| `scripts/compose-and-run.sh` | Reviewer A | Top-level entry. Constructs prompt + flags + MCP config from the input mode and invokes `claude --print`. Writes a transcript directory under `transcripts/`. Returns `final-review.md`. With `--detach` it validates the flags, starts the run through `detach.sh`, prints the run directory and returns at once. |
| `scripts/detach.sh` | (called by compose-and-run.sh and run-clarity.sh with `--detach`) | `detach.sh <run-dir> -- <command...>`: starts the command in its own session (setsid + nohup, stdin `/dev/null`, stdout+stderr to `<run-dir>/run.log`), records `<run-dir>/pid` and, when the command ends, `<run-dir>/exit-status`. Runs that share a parent directory (such as `runs/A-…` and `runs/C-…`) run one at a time: a second run waits for the lock `<parent>/.run.lock`. Prints the run directory. |
| `scripts/wait-run.sh` | Wait (after a detached dispatch) | `wait-run.sh <run-dir> [--timeout S] [--poll S] [--tail N]`: blocks until `<run-dir>/exit-status` appears and exits with that code, printing the last `--tail` lines (default 40) of `run.log` on a nonzero code. Exits 124 when `--timeout` (default 1200 s) passes with the run still going (call again), 125 when the recorded pid is gone with no status (the run died), 2 on usage error. |
| `scripts/repro.sh` | (called by compose-and-run.sh) | The actual `claude` CLI invocation. Mirrors production byte-for-byte, with `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` exported so the six reviewer subagents run in the foreground. |
| `scripts/review-engine.sh` | (sourced by compose-and-run.sh, repro.sh, install.sh and the clarity runner) | `review_engine` prints `opencode` when `NANOCLAW_MODEL_WEIGHTS=open`, else `claude`; `require_review_engine` fails when the chosen CLI (or, for OpenCode, `OPENCODE_MODEL`) is missing. There is no override and no fallback from OpenCode to Claude. |
| `scripts/opencode-review.py` | (called by repro.sh and run-clarity.sh in an open-weights group) | Runs the prompt with `opencode run` on the group's model and writes the same outputs as the Claude path. See **Open-weights groups** below. |
| `scripts/review-engine.test.sh` | (tests) | `bash scripts/review-engine.test.sh`: engine choice, and both paths end to end with stub `claude`/`opencode`/`gh` in a throwaway checkout. |
| `scripts/prestage.sh` | (called by compose-and-run.sh, pr mode) | Writes `tmp/pr-diff.patch`, `tmp/pr-files.txt` and `tmp/context.json` before the inner CLI starts, as production's pre-stage step does; fails on a phantom PR or an empty diff. |
| `scripts/prestage.test.sh` | (tests) | `bash scripts/prestage.test.sh`: the full PR diff by default, only the commits after `--since` otherwise, with a stub `gh`. |
| `scripts/claude-md-excludes.sh` | (called by repro.sh) | Prints the `--settings` JSON (`claudeMdExcludes`) that drops every `CLAUDE.md` above the checkout. Reviewer C's `run-clarity.sh` applies the same exclusion. |
| `scripts/devin-fetch.sh` | Reviewer B | Drives `agent-browser` to load `app.devin.ai/review/...`, polls for analysis completion (clicking the "View results" card when the analysis finishes while the page is open, then reloading once so the per-category counts render), captures commit-status freshness, expands the Vulnerabilities / Bugs / Flags / Informational panels, clicks each vulnerability, bug and flag row to read its comment card (full body, including the "Learn more" part; a body it cannot read is written as `BODY-MISSING`), and extracts the AI analysis + vulnerabilities + bugs + flags + informational findings to `devin-flags.md`. Default timeout 30 minutes (`--max-minutes`). On timeout it writes `devin-page.txt` and the done-signal booleans into `devin-error.txt` so a renamed panel is diagnosable from the artifacts. Exits 2 on auth-wall, 3 on timeout, 4 on browser-launch-failure (transient — stale Chrome profile lock; the script clears it and retries once first) — workflow treats 2/3/4 as best-effort skip. |
| `scripts/cleanup.sh` | Pre-cleanup (before posting) | Minimizes prior bot review bodies as `OUTDATED`, resolves prior bot review threads, minimizes prior bot tracking comments. Targets `nv-slang-bot` only (configurable). With `--decisions <json>` (passed through by `post-back.sh`) it runs `thread-decisions.py apply` instead. Mirrors the "Clean up previous Claude reviews" step in production's claude-pr-review.yml. Best-effort — errors swallowed. |
| `scripts/post-review.sh` | Post (gated) | Posts the merged review as a `COMMENT`-state review (event=COMMENT only). With a line-comments file (`post-back.sh --inline <json>`: an array of `{path, line, body, start_line?}`), posts each comment on its line; `inline-split.py` moves a comment whose line is not in the PR diff, or with more than 400 characters of prose outside code blocks, into the body (and names a too-long one on stderr), and a 422 moves them all there, so the review always lands. Before it posts, and after a failed post, it looks for a bot review with the same body, because a gateway 502 can hide a review GitHub created; if one is there it reports that review instead of posting again. On 403 (token lacks pull_requests:write), exits 3 so the wrapping workflow falls back to send_file. After posting, dismisses any APPROVED/CHANGES_REQUESTED reviews from the bot as a safety net (mirrors production's "Dismiss unauthorized bot approvals" step). |
| `scripts/detach.test.sh` | (tests) | `bash scripts/detach.test.sh`: runs under one parent wait for each other, runs under other parents do not, a run stopped while waiting records 143, and a killed holder frees the lock. |
| `scripts/cleanup.test.sh` | (tests) | `bash scripts/cleanup.test.sh`: default cleanup against a stub `gh`. |
| `scripts/thread-decisions.py` | Later rounds (before posting) | `list <repo> <pr>` prints the bot's unresolved threads with their path, line and every reply, for the reviewer to decide each one: `fixed`, `no_longer_applies` or `still_applies`. `apply <repo> <pr> <decisions.json>` posts each decision's reply, resolves the fixed and no-longer-applicable threads, and minimizes an earlier bot review only once none of its threads is open. In a NanoClaw container the group's decision model (`decide.sh`, workflow `review-thread`) checks each decision against the file at the PR head: shadow mode records its answer, act mode keeps open a thread it says still applies. |
| `scripts/thread-decisions.test.sh` | (tests) | `bash scripts/thread-decisions.test.sh`: list, apply, the minimize rule, shadow and act against a stub `gh` and `decide.sh`, and `cleanup.sh --decisions`. |
| `scripts/post-back.sh` | Post-back (orchestration wrapper) | Convenience wrapper the workflow calls when it has decided to post: runs `cleanup.sh` then `post-review.sh` in sequence. One invocation, one exit code. Use this from the workflow rather than calling the two scripts manually. After a post, in a NanoClaw container with `NANOCLAW_DECISIONS=shadow`, it also starts `shadow-findings.py` detached and does not wait for it. |
| `scripts/shadow-findings.py` | (started by post-back.sh) | Shadow only: sends each finding of the posted body (a block under a `` `path:line` `` header), with the reviewed diff's hunk at that line, to NanoClaw's `decide.sh` as workflow `review-finding` with outcome `posted`: is it a real defect, how severe, and did this PR introduce it. The answers go to `decisions.jsonl` and `<body dir>/shadow-findings/run.log`; nothing reaches the posted review. |
| `scripts/shadow-findings.test.sh` | (tests) | `bash scripts/shadow-findings.test.sh`: finding split, hunk window and questions with a stub `decide.sh`; post-back.sh starts the check only after a post with the flag on. |
| `scripts/summarize.py` | Summarize | Parses `stream.jsonl` and per-subagent `task_notification.output_file`s. Emits severity counts, per-subagent cost, drift signals. The drift detector now flags submitted reviews with state ≠ COMMENT (formerly: any GitHub-write tool attempt). |

## Modes

All three modes produce `final-review.md`. Whether the merged review is then POSTED to GitHub is a separate decision made by the wrapping `/slang-pr-review` workflow — webhook-triggered runs (where a human tagged `@nv-slang-bot review` on the PR) post; chat-triggered runs return via `send_file` only.

### `--mode pr` (most common)
`gh pr diff <PR> -R <REPO>` is the source of "what to review". With `--since <sha>` the source is only the PR's commits after `<sha>` (GitHub's compare diff `<sha>...<head>`), for an incremental review after an earlier round.

### `--mode branch`
`git diff <base>..<branch>` is the source.

### `--mode patch`
A unified diff (or markdown attachment containing one) is applied to a temp branch on the local `slang/` checkout. `git diff <temp_branch>` becomes the review target. After the run, the temp branch is deleted; `slang/master` is untouched.

## Equivalence with production — and the deliberate gaps

The skill is pinned to a specific commit of `anthropics/claude-code-action` (`reference/claude-code-action.lock`). What the reviewer **sees** is byte-equivalent to production:

- ✅ Same model, same six `.claude/agents/*` subagents, same `REVIEW.md` protocol
- ✅ Same user prompt (the action passes the workflow's `prompt` input verbatim)
- ✅ Same `system-prompt-append.txt`
- ✅ Same `deepwiki` MCP server
- ✅ Same pre-staged `tmp/` artifacts (`prestage.sh`)
- ✅ Same instruction files (`claudeMdExcludes` drops every `CLAUDE.md` above the checkout)

What the reviewer **can do** deliberately diverges from production:

- ❌ **TRAILER differs** — production tells the model to post the review via GitHub MCP; this skill tells the model to output the markdown and stop. The wrapping workflow does the posting via `post-review.sh` (REST `POST /pulls/<n>/reviews` with event=COMMENT). Findings shouldn't change; the final assistant turn does.
- ❌ **MCP server set excludes `mcp-server-github`** — we use `gh api` and `gh api graphql` via Bash for both reads and writes. Equivalent capability, fewer dependencies.

- ❌ **`--setting-sources project`** — production also loads `user` and `local`; in the container those belong to the coworker.
- ❌ **CLI version** — production installs the release pinned by the action (see the lock); here the NanoClaw image's `claude` runs.

The inner CLI's tool allowlist now permits `gh api repos/*/pulls/*` and `gh api graphql*` so the wrapping workflow's helper scripts can run inside the same container session. Posting itself goes through `post-review.sh` rather than the inner CLI directly.

`reference/validate.sh` compares the newest `reference/runs/run-<id>.log` with this skill: user prompt, system-prompt append and model byte-exact; tool allowlist equal modulo the two divergences above; MCP server names equal. When it fails, follow `reference/README.md`.

If production changes drive different *findings* (e.g. a new subagent, a REVIEW.md protocol change), pull those into the local `slang/` checkout — the skill reads `REVIEW.md` and `.claude/agents/*` live, not from `prompt-templates/`.

## Open-weights groups

A NanoClaw group with `weights=open` (`ncl groups config update --weights open`) may call open-weights models only, and its container carries `NANOCLAW_MODEL_WEIGHTS=open` and the group's OpenCode model in `OPENCODE_MODEL`. For such a group `repro.sh` (and Reviewer C's `run-clarity.sh`) hand the prompt to `scripts/opencode-review.py`, which runs `opencode run --pure --format json` instead of `claude --print`. Closed groups and developer machines keep the Claude path above unchanged.

What stays the same: `prompt.txt` byte for byte, the run directory, `--detach`/`wait-run.sh`, `final-review.md`, `tool-uses.jsonl` (one `{"name", "input"}` object per call; OpenCode names the dispatch tool `task`), `subagents/<call>.output`, the post-run guards and the posting step.

How each Claude input maps:

| Claude path | OpenCode path |
|---|---|
| `--model` (`ANTHROPIC_DEFAULT_OPUS_MODEL`) | `OPENCODE_MODEL`, the group's model. `--model` may only name that model (with or without the provider prefix, e.g. `nvidia/zai-org/glm-5.3`); any other value is refused. Subagents run on the same model (their `model:` line is dropped). Small model: `OPENCODE_SMALL_MODEL`, else the main model. |
| endpoint and credential | The coworker's own provider settings (`OPENCODE_PROVIDER`, `OPENCODE_BASE_URL`), with the runner's placeholder key; the gateway supplies the credential. On the Chat Completions transport each model sends `max_completion_tokens` (`OPENCODE_MODEL_OUTPUT_LIMIT`, else 32,000): with only OpenCode's `max_tokens`, the endpoint ends each response at 4096 tokens and the step that writes the review stops with no text. |
| `--allowed-tools` | Permission rules: `"*": "deny"`, then allow what Claude Code runs without a prompt (read, list, glob, grep, task, skill, todowrite) and each allowlist entry (`Bash(git diff*)` → `bash: {"git diff*": "allow"}`, `Write(tmp/**)` → `edit: {"tmp/**": "allow"}`, `mcp__deepwiki__ask_question` → `deepwiki_ask_question`). No rule is `ask`, because `opencode run` rejects an ask and would end the run; a denied call returns an error and the run goes on (`continue_loop_on_deny`). |
| `.claude/agents/*.md` (read by Claude Code) | Registered as OpenCode subagents with the same name, description and prompt; each agent's `tools:` line becomes its permission rules. |
| `CLAUDE.md` and its `@` imports, `claudeMdExcludes` | `instructions`: the checkout's `CLAUDE.md` files and the files they import inside the checkout, then `AGENTS.md`. Nothing from above the checkout or the home directory is loaded. |
| `--append-system-prompt` | The same text as an instruction file, `<run-dir>/system-prompt-append.txt`. |
| (none) | `<run-dir>/opencode-engine-notes.md`: one instruction file that names the OpenCode tool for each Claude tool the instructions mention (Agent → `task`). |
| `--mcp-config` | `mcp`: http/sse servers become `remote`, stdio servers `local`. |
| `--setting-sources project` (an evaluation container's managed settings still apply, so the eval sandbox gate runs) | `--pure` (no plugins, so not the coworker's hook bridge); in an evaluation container, instead, only the gate plugin that `NANOCLAW_NESTED_OPENCODE_PLUGIN` names, which runs the same managed-settings gate. A temporary `XDG_CONFIG_HOME` (seeded with a copy of the image's OpenCode plugin package, so OpenCode installs nothing, and removed after the run), a private `XDG_DATA_HOME` under `<run-dir>/opencode/`, `OPENCODE_DISABLE_PROJECT_CONFIG`, `OPENCODE_DISABLE_EXTERNAL_SKILLS` with `skills.paths` set to the checkout's `.claude/skills`, and a config that replaces the coworker server's `OPENCODE_CONFIG_CONTENT`. |
| `--max-turns` | The build agent's `steps`. |
| `--max-budget-usd` | No OpenCode equivalent. The value is logged; the gateway's per-agent budget bounds the spend. |
| `stream.jsonl` (stream-json) | `stream.jsonl` holds OpenCode's JSON events (`text`, `tool_use`, `step_start`, `step_finish`, `error`), then a `result` record in Claude's shape with the cost and tokens of every session of the run, subagents included; `total_cost_usd` is null when the coworker's config prices no model. `summarize.py` reads both formats. OpenCode's own session store and logs are in `<run-dir>/opencode/data/`. |

## Gotchas

- **The diff is pre-staged.** `prestage.sh` writes `tmp/pr-diff.patch`, `tmp/pr-files.txt` and `tmp/context.json` before the inner CLI starts. If REVIEW.md Step 1 reports them missing or mismatched, re-run; do not let the model regenerate them.
- **Subagent output files cleared by container restart.** `task_notification.output_file` paths in `stream.jsonl` point to `/tmp/...` — these vanish on restart. `compose-and-run.sh` includes a post-exit hook that copies them into `<run_dir>/subagents/<task_id>.output` before they're cleared.
- **gh auth needs `pull_requests:write` on the target repo to post.** Read access is enough for the inner CLI's `gh pr diff`. Posting via `post-review.sh` requires the App installation token to grant `pull_requests:write`. On 403, `post-review.sh` exits 3 and the workflow falls back to `send_file` only — graceful degrade.
- **Reviews are always `event=COMMENT`.** Never `APPROVE` or `CHANGES_REQUESTED` — bots shouldn't gate human merges. `post-review.sh`'s safety net dismisses any non-COMMENT review the inner CLI accidentally submits, mirroring production's "Dismiss unauthorized bot approvals" step.
- **Cleanup targets the bot identity only.** Default `BOT_LOGIN=nv-slang-bot` — production's auto-reviews from `claude` / `github-actions` are deliberately left untouched, so this skill coexists with the upstream `claude-pr-review.yml` workflow without hiding its output.
- **Long runs are detached; the caller polls.** A review takes 60–95 minutes, longer than one Bash tool call may last, and a backgrounded job is killed with its process group when the call times out. `--detach` puts the run in its own session so no tool timeout reaches it, and `wait-run.sh` is the only way the caller should wait: call it in a loop with a `--timeout` well under the tool limit (20 minutes is the default) until it returns something other than 124. Read `final-review.md` only after `wait-run.sh` exited 0; the run's own stdout/stderr is in `<run-dir>/run.log`.
- **Reviewer subagents run in the foreground.** In print mode the CLI waits for a backgrounded subagent only up to an idle ceiling (`CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS`, ten minutes by default) and then ends the session with the text it has — one run shipped a 113-byte review that way. `repro.sh` exports `CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1` so every `Agent` dispatch blocks until it returns; the minimum-output guard in `compose-and-run.sh` stays as the backstop.
- **The inner CLI is the image's `claude`.** `install.sh` installs one only when none is on PATH. Keep `~/.local/bin` last on PATH. In an open-weights group it is the image's `opencode`, and a missing `opencode` is an error, never a reason to run `claude`.
- **Ancestor `CLAUDE.md` files are excluded.** `repro.sh` passes `--settings` from `claude-md-excludes.sh` so the coworker document never reaches the reviewers; `INNER_CLAUDE_SETTINGS` overrides it. Keep the exclusion in the runner, not in the checkout.
- **Editing local REVIEW.md is for iteration only.** A/B-test changes to `/workspace/agent/slang/REVIEW.md` stay local; never push from the coworker. A real proposal goes via a separate PR to shader-slang/slang.
- **Devin scrape is brittle.** `devin-fetch.sh` keeps selectors minimal (heading text, the Bugs/Flags/Vulnerabilities headers, the Commits tab). The Vulnerabilities, Bugs and Flags headers are accordion toggles that can start open, so the script clicks only the ones with `aria-expanded="false"`. A sidebar row holds only title, kind and location; the body is in the comment card that a click on the row opens, found by its title line; Informational rows exist only as button DOM nodes (not in `innerText`), so the script clicks them and harvests the rows directly. When expanding it never clicks a finding's `Post to GitHub` sibling (that would post to the PR). DOM changes upstream will break it; the script fails gracefully and the workflow treats Reviewer B as best-effort. Run `node scripts/devin-fetch.test.mjs` after changing the page logic; it runs the script's own page expressions against fake pages.
- **Chrome-launch failures are transient, not deterministic.** Chrome launches fine in the container without a dbus session bus. A `Failed to launch Chrome` / `without writing DevToolsActivePort` / `SingletonLock` error means a stale profile under `/tmp/agent-browser-*` from a prior crash. `devin-fetch.sh` closes the daemon, clears the profile dirs, and retries `open` once; a failure that survives the retry exits **4** (transient, retry later). Do not describe it as a "deterministic environment failure" — re-running the review usually succeeds.
- **DONE detection tolerates a lingering "in progress" banner.** Devin's "PR analysis in progress" text can flicker back on a fully-rendered page. The done-check only lets it veto when the positive signals (the analysis heading in either spelling, "Devin's AI analysis" or "Devin's analysis", or a "Read explanation" walkthrough button, plus a Vulnerabilities/Bugs/Flags summary or a settled checks rail such as `Checks 9/9`) are absent. A partial rail such as `Checks 12/22` is not a verdict signal, because CI can still be running while the findings sit behind "View results". The poll requires the done state to hold across two consecutive polls, so a transient banner does not cause a false timeout while a genuine re-analysis (new head commit) keeps the poll waiting.
- **The first anonymous visit starts the analysis, and a finishing analysis shows a "View results" card.** Devin analyses a public PR on demand the first time its review page is opened. When the analysis finishes while the page is open, the sidebar replaces the per-category counts with "Analysis complete" + a "View results" button, and the counts never render on their own. The done-check clicks that button once and accepts "Analysis complete" as a summary signal; before expanding the panels the script reloads the page once if the counts are still missing, since a fresh load of a finished analysis renders them straight away.
