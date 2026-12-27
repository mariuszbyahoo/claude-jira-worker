# claude-jira-worker

An unattended worker for developers with a Jira backlog: it takes labelled tickets one at a time, has Claude
Code implement them, and merges each pull request into `dev` only if a deterministic PowerShell gate allows it.

## Why

- **One ticket at a time.** A run takes at most one new ticket, under a file lock, and in the standard flow
  the branch is cut from a freshly pulled `dev` that already contains what the worker merged before.
- **A script decides the merge, not the model.** In the standard flow Claude opens the PR and may not run
  `gh pr merge`. PowerShell waits for CI, applies the merge gate and pins the merge to the head it checked.
- **Risky changes wait for a human.** Migrations, public API contract changes, deployment and CI files or a
  lowered coverage threshold park the PR in review, and the queue goes on.
- **Built to run unattended.** A hard time limit per run, timeouts on every `git`, `gh`, `docker` and Jira
  call, a pause when the plan's usage limit is hit, and recovery of tickets left behind by interrupted runs.
- **Windows and macOS.** Windows PowerShell 5.1 or `pwsh` 7; platform differences are branched on inside the
  scripts.

## One tick

A tick is one execution of `run.ps1`. On Windows, Task Scheduler starts it every 3 minutes; on macOS,
`worker-loop.sh` waits 3 minutes after one tick ends before starting the next.

```mermaid
flowchart TD
    T([Tick]) --> P{"Prechecks: lock, usage pause,<br/>Docker, Jira auth, gh"}
    P -->|any fails| X([Exit, retry next tick])
    P -->|pass| S["Stale recovery:<br/>In Progress without a PR goes to Backlog"]
    S --> U{Unfinished worker PR?}
    U -->|yes| CI
    U -->|no| K{"Unblocked claude-todo<br/>ticket in Backlog?"}
    K -->|no| X
    K -->|yes| R{"Clone present and clean,<br/>dev up to date?"}
    R -->|"no clone or dirty tree"| B[Blocked for a human]
    R -->|dev cannot fast-forward| X
    R -->|yes| C["Headless claude run:<br/>implement, test, open PR"]
    C -->|usage limit| L["Save work, reset clone,<br/>pause until the limit resets"]
    C -->|timeout or failure| B
    C -->|"no PR into dev, or epic ticket"| N["No-progress check:<br/>3 idle runs block the ticket"]
    C -->|PR into dev| CI{"Conflicts, then CI wait"}
    CI -->|"still conflicting after one Claude pass, or CI red"| B
    CI -->|CI not finished in 30 min| W["Retry next tick,<br/>blocked after 3 timeouts"]
    CI -->|green| G{Merge gate}
    G -->|allowed| M([Merged into dev, ticket Done])
    G -->|risky| H([Parked: In Review])
    G -->|tests not confirmed| B
    H -.->|"old PR only: go on to the queue"| K
```

## What a night looks like

Twelve consecutive lines from `~/.claude-worker/logs/summary.log`: two tickets merged, one parked for a
human. Clone paths and commit hashes are redacted.

```text
2026-12-27T01:00:47 KAN-269 START repo=repo-client (<path>) model=opus
2026-12-27T01:10:08 KAN-269 DONE cost=1.2424302 model=claude-opus-5-6
2026-12-27T01:10:24 KAN-269 MERGED PR #61 into dev as <sha>; ticket -> Done
2026-12-27T01:10:24 KAN-269 MERGE_STEP outcome=MERGED
2026-12-27T01:13:34 KAN-270 START repo=repo-client (<path>) model=opus
2026-12-27T01:23:50 KAN-270 DONE cost=1.034869 model=claude-opus-5-6
2026-12-27T01:23:59 KAN-270 REVIEW PR #62 green, parked for a human: label human-review
2026-12-27T01:23:59 KAN-270 MERGE_STEP outcome=REVIEW
2026-12-27T01:27:10 KAN-271 START repo=repo-api (<path>) model=opus
2026-12-27T01:41:27 KAN-271 DONE cost=2.0756764 model=claude-opus-5-6
2026-12-27T01:41:43 KAN-271 MERGED PR #157 into dev as <sha>; ticket -> Done
2026-12-27T01:41:43 KAN-271 MERGE_STEP outcome=MERGED
```

## Requirements

| Needed | Why |
|---|---|
| PowerShell: `pwsh` 7 on macOS, Windows PowerShell 5.1 on Windows | Runs the worker. |
| `git` | Syncs `dev`, saves and resets unfinished work, pushes a conflict resolution. |
| GitHub account and `gh`, logged in | Lists the worker's PRs, reads their files and checks, merges them and deletes the merged branch. The headless run opens PRs with it. |
| Claude Code CLI (`claude`), logged in | Implements the ticket (`claude -p`) and resolves merge conflicts. |
| Docker engine | `docker info` must succeed before any ticket is touched, so that builds and tests can run. |
| Jira Cloud site, account email and API token | REST API v3: reading the queue, comments, labels and status transitions. |
| `curl` | The headless run is told to use it for Jira. |
| .NET SDK and `npm` | The headless run is told to build and test with `dotnet` and `npm`. Adjust `dispatcher-prompt.md` and the conflict prompt in `worker-flow.ps1` for another stack. |
| Node 20 installed with `nvm` (macOS) | `install.sh` stops without it and puts it first on the job's `PATH`. |
| `launchd`, `caffeinate`, `plutil` (macOS) | Scheduling, keeping the Mac awake, checking the rendered plist. All ship with macOS. |
| Task Scheduler and Windows Script Host (Windows) | Start `run.ps1` through `run-hidden.vbs` without a window. |

Each repository also needs a GitHub `origin` remote, a `dev` branch and a `pull_request` workflow whose name
matches `$RequiredWorkflows`. The Jira workflow needs the statuses `Backlog`, `In Progress`, `In Review`,
`Blocked` and `Done`.

## Quick start

The worker is built around one setup. Change these values before the first tick on any other project:

| Value | Where | Default |
|---|---|---|
| Jira project key | The JQL and `feat/KAN-*` patterns in `run.ps1`, `worker-flow.ps1`, `worker-lib.ps1`, and the text of `dispatcher-prompt.md` | `KAN` |
| Repository map and default label | `$RepoMap`, `$DefaultRepoLabel` in `run.ps1` | `repo-api`, `repo-client`, `repo-lustworld` (the last one on macOS only) |
| Required CI workflow per repository | `$RequiredWorkflows` in `run.ps1` | `PR Build & Unit Tests`, `PR Build & Test` |
| Jira transition ids | `$JiraTransition` in `worker-flow.ps1` | Specific to one Jira project |
| Paths the merge gate parks | `Get-PrContentBlockers` in `worker-flow.ps1` | See *Merge gate* |
| LaunchAgent label (macOS) | `LABEL` in `install.sh`, the `Label` key and file name of the template in `launchd/` | `com.mariusz.claude-jira-worker` |

To list the transition ids of a ticket (`curl` asks for the API token):

```bash
curl -u you@example.com https://your-site.atlassian.net/rest/api/3/issue/KAN-1/transitions
```

### macOS

1. Install the tools from *Requirements*, then log in to GitHub.

   ```bash
   gh auth login
   ```

2. Start Claude Code once and log in.

   ```bash
   claude
   ```

3. Install Node 20.

   ```bash
   nvm install 20
   ```

4. Clone the worker.

   ```bash
   git clone https://github.com/mariuszbyahoo/claude-jira-worker.git
   ```

5. Enter the clone.

   ```bash
   cd claude-jira-worker
   ```

6. Edit the values in the table above. Clone the target repositories under `~/dev/CreativeCookies/<repo>`, or
   change `$CcRoot` and `$RepoMap` in `run.ps1`.
7. Install into `~/.claude-worker`. Run this again after every change: the worker runs the installed copy.

   ```bash
   ./install.sh
   ```

8. Create `env.ps1`. `-n` keeps an existing one.

   ```bash
   cp -n env.ps1.example ~/.claude-worker/env.ps1
   ```

9. Fill in `env.ps1` (see *Variables in env.ps1*).

   ```bash
   open -e ~/.claude-worker/env.ps1
   ```

10. In Jira, give a ticket in `Backlog` the label `claude-todo` and a `repo-*` label.
11. Enable the job.

    ```bash
    launchctl enable gui/$(id -u)/com.mariusz.claude-jira-worker
    ```

12. Load it. The first tick runs at once.

    ```bash
    launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mariusz.claude-jira-worker.plist
    ```

13. Watch the ticks.

    ```bash
    tail -f ~/.claude-worker/logs/loop.log
    ```

The job's `PATH` is set in the plist template, because `launchd` does not read shell profiles. Edit it if your
tools are installed elsewhere.

### Windows

1. Install the tools from *Requirements*, then log in to GitHub.

   ```powershell
   gh auth login
   ```

2. Start Claude Code once and log in.

   ```powershell
   claude
   ```

3. Clone the worker.

   ```powershell
   git clone https://github.com/mariuszbyahoo/claude-jira-worker.git
   ```

4. Enter the clone.

   ```powershell
   cd claude-jira-worker
   ```

5. Edit the values in the table above. The Windows `$RepoMap` in `run.ps1` holds absolute paths under `E:\dev`.
6. Create the worker folder.

   ```powershell
   New-Item -ItemType Directory -Force "$env:USERPROFILE\.claude-worker"
   ```

7. Copy the worker files. Run this again after every change.

   ```powershell
   Copy-Item run.ps1, worker-lib.ps1, worker-flow.ps1, dispatcher-prompt.md, worker-mcp.json, worker-settings.json, run-hidden.vbs "$env:USERPROFILE\.claude-worker"
   ```

8. Create `env.ps1`. Skip this step if you already have one, because it would be overwritten.

   ```powershell
   Copy-Item env.ps1.example "$env:USERPROFILE\.claude-worker\env.ps1"
   ```

9. Fill in `env.ps1` (see *Variables in env.ps1*).

   ```powershell
   notepad "$env:USERPROFILE\.claude-worker\env.ps1"
   ```

10. In Jira, give a ticket in `Backlog` the label `claude-todo` and a `repo-*` label.
11. Run the first tick by hand and read its output.

    ```powershell
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:USERPROFILE\.claude-worker\run.ps1"
    ```

12. In Task Scheduler, create a task named `ClaudeJiraWorker` that repeats every 3 minutes, with the program
    `wscript.exe` and the full path of `run-hidden.vbs` in the worker folder as its argument.

## Jira labels

| Label | Set by | Effect |
|---|---|---|
| `claude-todo` | You | Queues the ticket. It is picked while in `Backlog`, by priority, then age. |
| `claude-done` | Worker | The PR was merged or parked. Epic and verification-only runs set it themselves. |
| `claude-blocked` | Worker or headless run | A human has to look. The worker explains why in a comment. To re-queue, restore `claude-todo` and `Backlog`. |
| `claude-question` | Headless run | Waiting for a decision asked in a `QUESTION:` comment. Reply with an `ANSWER:` comment and swap the label back to `claude-todo`. |
| `human-review`, `no-auto-merge` | You | The PR is never merged by the worker. |
| `repo-api`, `repo-client`, `repo-lustworld` | You | Selects the repository (`$RepoMap`). Without a `repo-*` label it is `repo-api`; an unmapped or uncloned one blocks the ticket. |
| `model-opus`, `model-sonnet` | You | Overrides `ANTHROPIC_MODEL` for this ticket. With both, the default is used. |
| `blocked-by-KAN-<n>` | You | Not picked until `KAN-<n>` is in a done status. |
| `epic:<name>` | You | Milestone-branch flow into `epic/<name>` (see *Limits of the protection*). |

## Variables in env.ps1

`env.ps1` lives in `~/.claude-worker` and starts as a copy of `env.ps1.example`. Never commit it.

| Variable | Meaning |
|---|---|
| `JIRA_SITE` | Host name only, such as `your-site.atlassian.net`. Without it the run logs `JIRA_SITE_INVALID` and exits 1. |
| `JIRA_EMAIL`, `JIRA_TOKEN` | Jira REST credentials. |
| `ANTHROPIC_MODEL` | Model for every ticket, such as `opus`. A ticket label `model-opus` or `model-sonnet` overrides it. |
| `WORKER_RUN_TIMEOUT_MINUTES` | Hard limit for one headless run. Optional, default 60. |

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
| `worker-loop.sh` | **macOS only.** Runs `run.ps1` with 3 minutes between ticks for as long as the LaunchAgent is loaded. |
| `launchd/com.mariusz.claude-jira-worker.plist.template` | **macOS only.** LaunchAgent template (`caffeinate` + `worker-loop.sh`), rendered by `install.sh`. |
| `install.sh` | **macOS only.** Copies the worker to `~/.claude-worker`, renders the LaunchAgent, prints the `launchctl` commands. |

## Running on macOS

The job is a loop under `caffeinate -is`, so the Mac does not idle-sleep while it is loaded. No power
setting is changed. Closing the lid still puts the machine to sleep. The pause between ticks is
`WORKER_INTERVAL_SECONDS` (default 180), read by `worker-loop.sh`.

**Start**

```bash
launchctl enable gui/$(id -u)/com.mariusz.claude-jira-worker
```

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.mariusz.claude-jira-worker.plist
```

**Restart**

```bash
launchctl kickstart -k gui/$(id -u)/com.mariusz.claude-jira-worker
```

**Stop** (and stay stopped after the next login)

```bash
launchctl bootout gui/$(id -u)/com.mariusz.claude-jira-worker
```

```bash
launchctl disable gui/$(id -u)/com.mariusz.claude-jira-worker
```

## Logs

Logs are in `~/.claude-worker/logs/`:

| File | Content |
|---|---|
| `summary.log` | One line per event: start, done, failed, merged, parked, blocked, usage limit. Read this first. |
| `loop.log` | macOS: `tick start` / `tick end exit=N` for every tick. |
| `launchd.out.log`, `launchd.err.log` | macOS: console output of the ticks. |
| `run-<stamp>-<ticket>.jsonl`, `.err` | Full event stream of each headless run (pruned after 14 days on macOS). |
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

## Merge gate

Labels and PR content are read after CI is green.

| Condition | Result |
|---|---|
| Label `human-review` or `no-auto-merge` | parked |
| A file in a `migrations/` folder, or a `.sql` file outside the top-level `e2e/`, `test/`, `tests/` | parked |
| A file in `contract/` or `docs/api/`, or the run reported `API_CONTRACT: CHANGED` | parked |
| A file in `deploy/` or `provisioning/` (except `.md`), or in `.github/` | parked |
| A coverage `minimum` in `test-coverage-thresholds.json` lowered or removed | parked |
| AI attribution in added lines, PR title, body or commits; `[skip ci]` in the title, body or commits | parked |
| The changed files cannot be listed, or there are 3000 or more | parked |
| No green `LOCAL_TESTS` and `API_CONTRACT` report for this exact head | `claude-blocked` |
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

| Test file | Runs on | What it covers |
|---|---|---|
| `tests/Test-SequentialMerge.ps1` | Windows, macOS | The merge flow, with mocked `gh`, Jira, `git` and `claude`. |
| `tests/Test-Unattended.ps1` | Windows (helpers), macOS and Linux (all) | Timeout, usage limit, model, parking. On macOS and Linux it also runs the real `run.ps1` in a temporary HOME against real temporary git repos, with a fake `claude` and mocked Jira and `gh`. |
| `tests/Test-DependencyGate.ps1` | Windows, macOS | `blocked-by` gate and the Docker preflight. |
| `tests/Test-PromptDelivery.ps1` | Windows (skips elsewhere) | The prompt reaches a child process intact. |

macOS:

```bash
pwsh -NoProfile -File tests/Test-SequentialMerge.ps1
pwsh -NoProfile -File tests/Test-Unattended.ps1
pwsh -NoProfile -File tests/Test-DependencyGate.ps1
```

Windows:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-SequentialMerge.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Unattended.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-DependencyGate.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-PromptDelivery.ps1
```
