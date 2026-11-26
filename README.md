# claude-jira-worker

Picks one `claude-todo` issue from Jira (project KAN) every 3 minutes, selects the repository by its
`repo-*` label and implements it with a headless `claude -p` run. Runs on Windows (Windows PowerShell
5.1) and macOS (pwsh 7); platform differences are branched on inside the scripts.

## Files

| File | Purpose |
|---|---|
| `run.ps1` | The worker (one run = at most one issue). |
| `worker-lib.ps1` | Helpers shared by `run.ps1` and the tests. |
| `dispatcher-prompt.md` | Prompt handed to the headless run. |
| `worker-mcp.json` | Empty MCP config used with `--strict-mcp-config`, so no user-level MCP servers load. |
| `env.ps1.example` | Template for `~/.claude-worker/env.ps1` (Jira email + token; never committed). |
| `run-hidden.vbs` | **Windows only.** Task Scheduler entry point that starts `run.ps1` without a console window. Not used on macOS. |
| `launchd/*.plist.template` | **macOS only.** LaunchAgent template (every 180 s), rendered by `install.sh`. |
| `install.sh` | **macOS only.** Copies the worker to `~/.claude-worker`, renders the LaunchAgent, prints the `launchctl` command. |

## Install

Windows: copy `run.ps1`, `worker-lib.ps1`, `dispatcher-prompt.md`, `worker-mcp.json` and `run-hidden.vbs`
to `%USERPROFILE%\.claude-worker`, create `env.ps1`, and point the `ClaudeJiraWorker` scheduled task at
`run-hidden.vbs` (every 3 minutes).

macOS: run `./install.sh`, create `~/.claude-worker/env.ps1` from `env.ps1.example`, then run the
`launchctl bootstrap` command that `install.sh` prints. Repositories are expected under
`~/dev/CreativeCookies/<repo>`.

## Tests

```
pwsh -NoProfile -File tests/Test-DependencyGate.ps1      # both OSes
powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-PromptDelivery.ps1   # Windows only; skips elsewhere
```
