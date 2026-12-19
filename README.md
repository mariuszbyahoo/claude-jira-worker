# claude-jira-worker

An unattended worker that takes tickets from a Jira queue and has Claude Code implement them, one at a
time, from ticket to merged pull request. You label a ticket, and the worker runs Claude Code headless in
the right repository, waits for CI and merges the PR into `dev`. I use it on a production SaaS, so queued
work moves forward without anyone watching a terminal. Claude writes the code, but plain PowerShell
decides whether it gets merged, and tickets that are unclear, conflicting or failing CI go back to a human
in Jira.

It is built around one setup: the project key, repository map, required workflow names and Jira transition
ids are set in `run.ps1` and `worker-flow.ps1`, so adjust those before using it elsewhere.

## How it works

Picks one `claude-todo` issue from Jira (project KAN) every 3 minutes, selects the repository by its
`repo-*` label, implements it with a headless `claude -p` run and merges its PR into `dev` before the
next issue starts (see *Sequential merge flow*). Runs on Windows (Windows PowerShell
5.1) and macOS (pwsh 7); platform differences are branched on inside the scripts.

## Files

| File | Purpose |
|---|---|
| `run.ps1` | The worker (one run = at most one issue). |
| `worker-lib.ps1` | Helpers shared by `run.ps1` and the tests. |
| `worker-flow.ps1` | Sequential merge flow: auth precheck, stale-run recovery, pending-PR detection, CI wait, rebase pass, merge, Jira transitions. |
| `dispatcher-prompt.md` | Prompt handed to the headless run. |
| `worker-mcp.json` | Empty MCP config used with `--strict-mcp-config`, so no user-level MCP servers load. |
| `env.ps1.example` | Template for `~/.claude-worker/env.ps1` (Jira site, email and token; never committed). |
| `run-hidden.vbs` | **Windows only.** Task Scheduler entry point that starts `run.ps1` without a console window. Not used on macOS. |
| `launchd/*.plist.template` | **macOS only.** LaunchAgent template (every 180 s), rendered by `install.sh`. |
| `install.sh` | **macOS only.** Copies the worker to `~/.claude-worker`, renders the LaunchAgent, prints the `launchctl` command. |

## Install

Windows: copy `run.ps1`, `worker-lib.ps1`, `worker-flow.ps1`, `dispatcher-prompt.md`, `worker-mcp.json` and `run-hidden.vbs`
to `%USERPROFILE%\.claude-worker`, create `env.ps1`, and point the `ClaudeJiraWorker` scheduled task at
`run-hidden.vbs` (every 3 minutes).

macOS: run `./install.sh`, create `~/.claude-worker/env.ps1` from `env.ps1.example`, then run the
`launchctl bootstrap` command that `install.sh` prints. Repositories are expected under
`~/dev/CreativeCookies/<repo>`.

`env.ps1` sets `JIRA_SITE` (host name only, such as `your-site.atlassian.net`), `JIRA_EMAIL` and
`JIRA_TOKEN`. Without a valid `JIRA_SITE` the run logs `JIRA_SITE_INVALID` and exits 1.

## Sequential merge flow

Tickets are processed strictly one at a time, and each PR is merged into `dev` before the next ticket
starts, so every feature branch is cut from a `dev` that already contains the previous ticket.

Each run (one ticket at most):

1. **Prechecks.** File lock, log rotation, `docker info` (`DOCKER_UNAVAILABLE`), then
   `GET /rest/api/3/myself`: a 401 logs `JIRA_AUTH_FAILED` and exits 1 (an anonymous search would
   otherwise come back empty and look like an empty queue). The open PRs into `dev` authored by the gh
   account with head `feat/KAN-<n>-*` are listed for every mapped repo; if gh fails, the run stops.
2. **Stale recovery.** A KAN ticket `In Progress` + `claude-todo` with no open worker PR was left by an
   interrupted run (the lock proves no other run is alive): it goes back to Backlog, `RECOVERED_STALE`
   is logged, and the recovery counts toward the no-progress guard (3 in a row -> `claude-blocked`).
3. **Unmerged PR first.** If an open worker PR exists whose ticket has `claude-done` or `claude-todo`
   (and not `claude-blocked`/`claude-question`), the run handles that PR (step 6) and picks nothing new.
4. **Fresh dev.** Otherwise the next unblocked `claude-todo` ticket is selected; with a clean tree the
   repo does `git fetch`, `git checkout dev`, `git pull --ff-only` (`DEV_SYNC_FAILED` leaves Jira untouched).
5. **Implementation.** Claude implements, opens the PR into `dev` and posts the Jira comment. It does
   **not** transition the ticket or touch labels afterwards, and may not run `gh pr merge`.
6. **Merge step (run.ps1, deterministic).**
   - Conflicts are checked first (GitHub runs no PR workflow on a conflicting PR). `CONFLICTING` ->
     ONE headless Claude rebase pass onto `origin/dev`, keeping both sides, with the full test gate.
     Claude may not push; run.ps1 verifies the result (right branch, clean tree, contains `origin/dev`,
     new commits) and pushes with `--force-with-lease` to that feature branch only. Still conflicting
     afterwards, or the pass failed -> `claude-blocked` + Blocked.
   - Checks are polled for up to 30 min. Required workflow per repo: `PR Build & Unit Tests` (api),
     `PR Build & Test` (client, lustworld). Any failed/cancelled check -> `claude-blocked`, Blocked
     (transition 41), comment with the failing run URL. Timeout -> nothing changes, retried next run;
     3 timeouts in a row -> `claude-blocked`.
   - Label `human-review` -> In Review (transition 2) + `claude-done`; a human merges and moves it to
     Done. Until then the queue waits (the PR stays "unmerged").
   - Otherwise `gh pr merge --merge --match-head-commit <sha>` (merge commit, pinned to the SHA the
     checks ran on), the remote feature branch is deleted, the ticket goes to Done (transition 51),
     `claude-todo` -> `claude-done`, comment `Merged as <sha> by worker`.
7. The next run starts the next ticket from the updated `dev`.

Guarantees: only PRs with base `dev` and head `feat/KAN-*` are merged, only with green checks; nothing
is ever pushed or merged to `master`/`main`; no workflow is dispatched (`gh workflow run` is denied to
the model). A ticket already in the done category is never transitioned again, so an external Done is
not overwritten. Epic tickets (`epic:<name>`) keep the v8 milestone-branch flow unchanged.

## Tests

```
pwsh -NoProfile -File tests/Test-SequentialMerge.ps1     # both OSes; mocked gh/Jira/git/claude
pwsh -NoProfile -File tests/Test-DependencyGate.ps1      # both OSes
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-PromptDelivery.ps1   # Windows only; skips elsewhere
```
