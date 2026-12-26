# Project Agent Preferences (`claude-jira-worker`)

## Terminal Command Output Format
- Always provide all required `zsh` / PowerShell commands together in **one single copy-pasteable batch** (one fenced code block), rather than splitting commands across multiple sections or snippets.
- **macOS `zsh` safety:** Do **not** put `#` comment lines inside copy-pasteable `zsh` batches (interactive macOS `zsh` disables `INTERACTIVE_COMMENTS` by default and fails with `zsh: parse error` on parentheses or special characters in comments). Keep command batches pure, directly executable commands (or omit comments completely).

## Engineering Workflow: Test-Driven Development (TDD)
- Work like a disciplined **Test-Driven Development (TDD)** software engineer on every new feature, refactor, or bug fix.
- **Tests first (test sketches before implementation):** Before implementing any new functionality, first write focused tests (test sketches specifying the expected contracts, edge cases, and failure modes) that fail initially and serve as the specification the production code will fulfill.
- Follow the **Red -> Green -> Refactor** cycle:
  1. **Red:** Add or update unit tests in `tests/Test-*.ps1` defining the intended behavior and verify they fail for the expected reason.
  2. **Green:** Write the minimal, clean PowerShell/shell code required to make the tests pass.
  3. **Refactor:** Clean up structure, cross-platform compatibility (Windows PowerShell 5.1 + macOS `pwsh` 7), and readability while keeping the full test suite green.
- Keep unit tests fast, deterministic, and 100% offline (mock `Invoke-Jira`, `Invoke-Gh`, `Invoke-Git`, `Invoke-HeadlessClaude`, `Invoke-RestMethod`, `docker`, and `Wait-Seconds`).
- **PowerShell 5.1 compatibility guardrails:**
  - Keep `worker-lib.ps1`, `worker-flow.ps1`, and `tests/*.ps1` **ASCII-only** (PowerShell 5.1 decodes BOM-less `.ps1` files using the ANSI codepage).
  - Always read UTF-8 files with `-Encoding UTF8` (`Get-Content ... -Encoding UTF8`) and deliver prompts to native processes on **stdin** (`Invoke-NativeProcess -InputText`), never via argv.

## System Reference Maintenance Policy
- `docs/SYSTEM_REFERENCE.md` (gitignored, local-only) is the single source of truth documenting 100% of scripts, functions, parameters, Jira workflow transitions/labels, runtime paths, launchd/Task Scheduler templates, and tests in `claude-jira-worker`.
- **Mandatory sync rule:** Whenever ANY script, function signature, behavior, Jira transition/label, `RepoMap` / `RequiredWorkflows` entry, environment variable, prompt rule in `dispatcher-prompt.md`, or test harness in `claude-jira-worker` is added, modified, or removed, update `docs/SYSTEM_REFERENCE.md` in the same change so coverage and accuracy remain at 100%.
- **Shared Docs Export Rule (Mandatory):** After completing any task and updating `AGENTS.md` or `docs/SYSTEM_REFERENCE.md` (or `SYSTEM_REFERENCE.md` at repo root if located there), automatically copy the updated file(s) into `~/dev/AI-dev/RootFolderDocs/` using the exact naming convention `"<project_name>|<FILENAME>.md"` (for example: `"job-hunter|AGENTS.md"`, `"job-hunter|SYSTEM_REFERENCE.md"`). Always create `~/dev/AI-dev/RootFolderDocs/` if it does not exist and always double-quote destination paths containing `|` in shell commands.
- **Safe Markdown Edit Guardrail:** Never run global find-and-replace on generic Markdown separators like `---` or `|`. Always anchor edits with unique surrounding context (heading or exact table row), verify that Markdown table separators (`|---|---|`) and horizontal rules (`---`) remain intact after editing, and double-check that updated tool/test counts and symbols stay consistent across sections.

## Safety & Unified MCP Workflow (`sdlc-rag-mcp`)
- **Non-negotiable worker safety invariants:**
  - Never print, commit, or log `$env:JIRA_TOKEN` or contents of `env.ps1`.
  - Keep `worker-mcp.json` (`{ "mcpServers": {} }`) empty and `--strict-mcp-config` enabled on headless `claude -p` runs so user-level MCP servers never load inside unattended runs.
  - Never push or merge directly to `master`/`main` or bypass the `--match-head-commit` / green-CI gate in `Invoke-PrMergeFlow`.
  - Never overwrite a Jira ticket whose `statusCategory.key == 'done'`.
- **When `sdlc-rag-mcp` is connected (`project="claude-jira-worker"` if profiled):**
  - Call `search_project` before broad edits to locate relevant functions, prompt rules, and tests.
  - Call `summarize_log_issues` / `triage_logs` when diagnosing runtime failures in `~/.claude-worker/logs/`.
  - Call `reindex_project` after code changes and `docs/SYSTEM_REFERENCE.md` updates.

## Closed-Loop SDLC Workflow (`sdlc-rag-mcp`, when profiled in `sdlc-rag-mcp`)
- **Closed-Loop SDLC Protocol (Mandatory for bugs, runtime issues, and features):**
  1. **Diagnose:** On runtime failures, run `summarize_log_issues(project)` / `triage_logs(project)` (and `query_project_state` when inspecting SQLite state).
  2. **Locate:** Always call `search_project(project, query, top_k=3..6)` before editing instead of scanning whole directories.
  3. **Preview / AutoFix:** For log-driven bugs, run `run_autofix_cycle(project, dry_run=True)` first to propose a minimal exact-match diff and 4-case `subTest` contract test. Run `dry_run=False` on an isolated `autofix/*` branch only after user confirmation (or explicit instruction).
  4. **Verify:** Run the offline test suite (`python -m unittest discover -s tests -v` or PS tests).
  5. **Close the Loop:** After a green fix, call `record_resolution(...)` to store the root cause in `.cache/runbook.db`, sync `docs/SYSTEM_REFERENCE.md` + export to `~/dev/AI-dev/RootFolderDocs/`, and call `reindex_project(project)` so ChromaDB stays current.
