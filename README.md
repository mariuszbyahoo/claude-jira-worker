# claude-jira-worker

An unattended worker that takes tickets from a Jira queue and has Claude Code implement them, one at a
time, from ticket to merged pull request. You label a ticket, and the worker runs Claude Code headless in
the right repository, waits for CI and merges the PR into `dev`. I use it on a production SaaS, so queued
work moves forward without anyone watching a terminal. Claude writes the code, but plain PowerShell
decides whether it gets merged, and anything unclear, risky, conflicting or failing goes back to a human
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
| `run.ps1` | The worker (one run = at most one new ticket). |
| `worker-lib.ps1` | Helpers: bounded child processes, timeout, model, usage limit, merge-gate state, lock, log rotation. |
| `worker-flow.ps1` | Auth precheck, stale-run recovery, pending-PR detection, CI wait, conflict pass, merge gate, Jira transitions, headless run, clone restore. |
| `dispatcher-prompt.md` | Rules and procedure handed to every headless run. |
| `worker-mcp.json` | Empty MCP config used with `--strict-mcp-config`, so no user-level MCP servers load. |
| `worker-settings.json` | Claude Code settings for worker runs: no commit trailer, no PR footer. |
| `env.ps1.example` | Template for `~/.claude-worker/env.ps1` (Jira credentials, model, time limit; the copy is never committed). |
| `run-hidden.vbs` | **Windows only.** Task Scheduler entry point that starts `run.ps1` without a console window. |
| `worker-loop.sh` | **macOS only.** Runs `run.ps1` every 3 minutes for as long as the LaunchAgent is loaded. |
| `launchd/*.plist.template` | **macOS only.** LaunchAgent template (`caffeinate` + `worker-loop.sh`), rendered by `install.sh`. |
| `install.sh` | **macOS only.** Copies the worker to `~/.claude-worker`, renders the LaunchAgent, prints the `launchctl` commands. |

## Install

Windows: copy `run.ps1`, `worker-lib.ps1`, `worker-flow.ps1`, `dispatcher-prompt.md`, `worker-mcp.json`,
`worker-settings.json` and `run-hidden.vbs` to `%USERPROFILE%\.claude-worker`, create `env.ps1`, and point the
`ClaudeJiraWorker` scheduled task at `run-hidden.vbs` (every 3 minutes).

macOS: run `./install.sh`, create `~/.claude-worker/env.ps1` from `env.ps1.example`, then run the start
command that `install.sh` prints. Repositories are expected under `~/dev/CreativeCookies/<repo>`.
Run `./install.sh` again after every change: the worker runs the copy in `~/.claude-worker`.

`env.ps1` sets:

| Variable | Meaning |
|---|---|
| `JIRA_SITE` | Host name only, such as `your-site.atlassian.net`. Without it the run logs `JIRA_SITE_INVALID` and exits 1. |
| `JIRA_EMAIL`, `JIRA_TOKEN` | Jira REST credentials. |
| `ANTHROPIC_MODEL` | Model for every ticket, such as `opus`. A ticket label `model-opus` or `model-sonnet` overrides it. |
| `WORKER_RUN_TIMEOUT_MINUTES` | Hard limit for one headless run. Optional, default 60. |

## Running it on macOS

The job is a loop under `caffeinate -is`, so the Mac does not idle-sleep while it is loaded. No power
setting is changed. Closing the lid still puts the machine to sleep.

```
launchctl enable gui/$(id -u)/com.mariusz.claude-jira-worker && launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mariusz.claude-jira-worker.plist
launchctl kickstart -k gui/$(id -u)/com.mariusz.claude-jira-worker
launchctl bootout gui/$(id -u)/com.mariusz.claude-jira-worker; launchctl disable gui/$(id -u)/com.mariusz.claude-jira-worker
```

(start, restart, stop). Logs are in `~/.claude-worker/logs/`:

| File | Content |
|---|---|
| `summary.log` | One line per event: start, done, failed, merged, parked, blocked, usage limit. Read this first. |
| `loop.log` | `tick start` / `tick end exit=N` for every tick. |
| `launchd.out.log`, `launchd.err.log` | Console output of the ticks. |
| `run-<stamp>-<ticket>.jsonl`, `.err` | Full event stream of each headless run (pruned after 14 days). |
| `saved-<stamp>-<ticket>.patch`, `-commits/` | Work taken out of a clone before it was reset to `dev`. |
| `usage-limit.json`, `merge-gate.json` | Current usage pause; heads on which a run reported green tests. |

## Sequential merge flow

Tickets are processed strictly one at a time, so every feature branch is cut from a `dev` that already
contains everything the worker has merged.

Each run:

1. **Prechecks.** File lock, log rotation, usage pause, `docker info` (`DOCKER_UNAVAILABLE`), then
   `GET /rest/api/3/myself`: a 401 logs `JIRA_AUTH_FAILED` and exits 1 (an anonymous search would
   otherwise come back empty and look like an empty queue). The open PRs into `dev` authored by the gh
   account with head `feat/KAN-<n>-*` are listed for every mapped repo; if gh fails, the run stops.
2. **Stale recovery.** A KAN ticket `In Progress` + `claude-todo` with no open worker PR was left by an
   interrupted run (the lock proves no other run is alive): it goes back to Backlog, `RECOVERED_STALE`
   is logged, and the recovery counts toward the no-progress guard (3 in a row -> `claude-blocked`).
3. **Unfinished PR first.** An open worker PR whose run was cut off before the merge step is handled now
   (step 6). Parked PRs (`claude-done` + In Review), blocked and question tickets, closed tickets and
   tickets back in Backlog are not "unfinished". If the PR ends up parked, the run goes on to step 4.
4. **Fresh dev.** The next `claude-todo` ticket whose `blocked-by-KAN-<n>` blockers are all done is
   selected; with a clean tree the repo does `git fetch`, `git checkout dev`, `git pull --ff-only`
   (`DEV_SYNC_FAILED` leaves Jira untouched).
5. **Implementation.** Claude implements, opens the PR into `dev` and posts the Jira comment. It does
   **not** transition the ticket or touch labels afterwards, and may not run `gh pr merge`. Its final
   reply reports `LOCAL_TESTS` and `API_CONTRACT`.
6. **Merge step (deterministic).**
   - `CONFLICTING` with `dev` -> ONE headless pass merges `origin/dev` into the feature branch, keeping
     both sides, with the full test gate. Claude may not push; the script verifies the result and does a
     normal push. Still conflicting, or the pass failed -> `claude-blocked` + Blocked.
   - Checks are polled for up to 30 min. Required workflow per repo: `PR Build & Unit Tests` (api),
     `PR Build & Test` (client, lustworld). Any failed or cancelled check -> `claude-blocked`, Blocked,
     comment with the run URL. Timeout -> retried next run; 3 in a row -> `claude-blocked`.
   - The **merge gate** (below) decides between merging, parking and blocking.
   - A merge is `gh pr merge --merge --match-head-commit <sha>`; the remote feature branch is deleted,
     the ticket goes to Done, `claude-todo` -> `claude-done`.

### Merge gate

Labels and PR content are read after CI is green.

| Condition | Result |
|---|---|
| Label `human-review` or `no-auto-merge` | parked |
| A file in a `migrations/` folder, or a `.sql` file outside `e2e/`, `tests/` | parked |
| A file in `contract/` or `docs/api/`, or the run reported `API_CONTRACT: CHANGED` | parked |
| A file in `deploy/`, `provisioning/` (except `.md`) or `.github/` | parked |
| A coverage `minimum` in `test-coverage-thresholds.json` lowered or removed | parked |
| AI attribution in added lines, PR title, body or commits; `[skip ci]` | parked |
| No green `LOCAL_TESTS` reported for this exact head | `claude-blocked` |
| GitHub cannot be read | not merged, retried |

**Parked** means: In Review, `claude-done`, a comment with the reasons, PR left open. A human merges it
and moves the ticket to Done. The queue goes on; only tickets `blocked-by` the parked one wait.

The path rules describe the repositories this worker is used on; adjust them in
`Get-PrContentBlockers` for another layout.

## When a run does not finish

- **Time limit.** After `WORKER_RUN_TIMEOUT_MINUTES` the whole process tree is killed. The uncommitted
  diff and unpushed commits are saved to `logs/`, the clone is reset to a clean `dev`, the ticket gets
  `claude-blocked`, status Blocked and a comment that says why. The next run takes the next ticket.
  A failed run (crash, max turns, API error) is handled the same way.
- **Usage limit.** No label changes and no comment. Work is saved and the clone reset, an `In Progress`
  ticket returns to Backlog, and no run takes a ticket until the reset time the CLI gives (60 minutes if
  it gives none). The next run continues on the existing branch or PR.
- **Hanging calls.** Every `git`, `gh`, `docker` and Jira call has its own timeout.

## Limits of the protection

- The denied tool patterns (merge, push to `dev`/`master`/`main`, force push, wrangler, ssh, stripe)
  match command text. They are a guard rail, not a sandbox. Protect the branches on GitHub where your
  plan allows it, and keep production credentials off the worker machine.
- The merge gate trusts the run's own report for local tests.
- Epic tickets (`epic:<name>`) keep a milestone-branch flow in which Claude itself merges into
  `epic/<name>`; the merge gate above does not apply to them (nothing of theirs reaches `dev` without a
  human PR).

## Tests

```
pwsh -NoProfile -File tests/Test-SequentialMerge.ps1     # both OSes; mocked gh/Jira/git/claude
pwsh -NoProfile -File tests/Test-Unattended.ps1          # timeout, usage limit, model, parking; end to end on macOS/Linux
pwsh -NoProfile -File tests/Test-DependencyGate.ps1      # both OSes
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-PromptDelivery.ps1   # Windows only; skips elsewhere
```

`Test-Unattended.ps1` runs the real `run.ps1` in a temporary HOME against real temporary git repos, with
a fake `claude` and mocked Jira and `gh`.
