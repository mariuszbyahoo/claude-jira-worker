# claude-jira-worker v10 (Windows PowerShell 5.1 / pwsh 7 on macOS) - strictly sequential tickets
# One run = at most one new ticket:
#   0. nothing runs while the plan's usage limit is in effect (logs/usage-limit.json);
#   1. an open worker PR into dev whose run was cut off before the merge step is handled FIRST; a PR
#      parked for a human (In Review) does not hold the queue;
#   2. otherwise the next unblocked claude-todo ticket is implemented by a headless `claude -p` run,
#      branched from a freshly pulled dev; Claude opens the PR and comments, but does not transition;
#   3. run.ps1 then waits for CI, does at most one Claude conflict pass, applies the merge gate and either
#      merges the PR into dev (merge commit, ticket to Done) or parks / blocks it.
# All status transitions after the PR exists are made here (worker-flow.ps1), never by the model.
# A run that times out or fails has its work saved to logs/ and its clone reset to a clean dev.
# Project settings (Jira key, repositories, workflows, transition ids) come from config.ps1, credentials
# from env.ps1, both next to this script in ~/.claude-worker.
# Requirements: claude CLI, gh CLI (logged in), git, Docker engine.
# Scheduling: Windows Task Scheduler -> run-hidden.vbs; macOS launchd -> worker-loop.sh (see install.sh).
#
# Epic tickets (`epic:<name>`) keep the v8 milestone-branch flow: PR into epic/<name>, Claude merges and
# transitions itself. The sequential dev-merge step does not apply to them.
#
# -KeepOpen: pause at the very end so a manually started window can be read. OFF by default - a
# scheduled run must never block.

param([switch]$KeepOpen)

$WorkerDir = Join-Path $HOME ".claude-worker"
$LogDir    = Join-Path $WorkerDir "logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
. (Join-Path $WorkerDir "worker-lib.ps1")
. (Join-Path $WorkerDir "worker-flow.ps1")
$script:WorkerLogDir = $LogDir

# A run that neither transitions nor ejects its issue would otherwise repeat at every tick forever.
$NoProgressFile  = Join-Path $LogDir "no-progress.json"
$NoProgressLimit = 3
$CiTimeoutFile   = Join-Path $LogDir "ci-timeout.json"
$UsagePauseFile  = Join-Path $LogDir "usage-limit.json"
$MergeGateFile   = Join-Path $LogDir "merge-gate.json"

function Wait-KeepOpen {
    if ($KeepOpen) { Read-Host "[worker] -KeepOpen: press Enter to close" | Out-Null }
}

# Isolation for the headless claude call: no Cloudflare/prod tooling, no remote shells, no merge or push
# to a protected branch, no force-push, and no MCP servers except those in worker-mcp.json (empty). The
# deny list is a guard rail, not a sandbox: it matches command text, so a differently written command can
# pass it. The real boundary is that the worker machine holds no Cloudflare credentials.
$script:WorkerDeniedTools = @(
    "Bash(wrangler:*)", "Bash(npx wrangler:*)", "Bash(cf:*)",
    "Bash(curl:*api.cloudflare.com*)", "Bash(ssh:*)", "Bash(scp:*)",
    "Bash(gh workflow run:*)", "Bash(gh api *merge*)", "Bash(stripe:*)",
    "Bash(git push --force*)", "Bash(git push * --force*)", "Bash(git push -f*)", "Bash(git push * -f*)",
    "Bash(git push * dev)", "Bash(git push * main)", "Bash(git push * master)",
    "Bash(git push * *:dev)", "Bash(git push * *:main)", "Bash(git push * *:master)"
)
$script:McpConfig = Join-Path $WorkerDir "worker-mcp.json"
if (-not (Test-Path $script:McpConfig)) {
    # Not copied over (e.g. an existing Windows install): write the same empty config the repo ships.
    [IO.File]::WriteAllText($script:McpConfig, '{ "mcpServers": {} }' + "`n", $WorkerUtf8)
}
# Turns off Claude Code's commit trailer and PR footer for worker runs.
$script:ClaudeSettings = Join-Path $WorkerDir "worker-settings.json"
if (-not (Test-Path $script:ClaudeSettings)) {
    [IO.File]::WriteAllText($script:ClaudeSettings, '{ "attribution": { "commit": "", "pr": "", "sessionUrl": false }, "includeCoAuthoredBy": false }' + "`n", $WorkerUtf8)
}

# Single instance: exclusive lock file instead of a named mutex (named mutexes are emulated on macOS).
# Holding it also proves that no other worker run is alive (used by the stale-ticket recovery).
$lock = Enter-WorkerLock -Path (Join-Path $WorkerDir "worker.lock")
if (-not $lock) { Write-Host "[worker] another run in progress, exiting"; Wait-KeepOpen; exit 0 }

try {
    # macOS: launchd never rotates StandardOut/ErrorPath. Done under the lock so two ticks never race it.
    if ($IsMacOS) { Invoke-WorkerLogRotation -LogDir $LogDir }

    # Project configuration. Loaded after the libraries, checked before anything reads it; no Jira, gh or
    # git call is made without a valid one. Cleared first, so a missing setting is seen as missing.
    $WorkerProjectKey = $RepoMap = $DefaultRepoLabel = $RequiredWorkflows = $JiraTransition = $null
    $WorkerIgnoredDirt = @()
    $configPath = Join-Path $WorkerDir "config.ps1"
    if (-not (Test-Path $configPath)) {
        Write-WorkerLog "CONFIG_MISSING: no $configPath - copy config.ps1.example to it and edit it" 'Red'
        exit 1
    }
    try {
        . $configPath
        $configError = Get-WorkerConfigError -ProjectKey $WorkerProjectKey -RepoMap $RepoMap -DefaultRepoLabel $DefaultRepoLabel -RequiredWorkflows $RequiredWorkflows -JiraTransition $JiraTransition
    } catch { $configError = "config.ps1 could not be loaded: $($_.Exception.Message -replace '\s+', ' ')" }
    if ($configError) {
        Write-WorkerLog "CONFIG_INVALID: $configError" 'Red'
        exit 1
    }

    # The plan's usage limit: no ticket, no Jira call, until the reset time.
    $pause = Get-UsagePause -Path $UsagePauseFile
    if ($pause) {
        if ($pause.Active) { Write-Host "[worker] usage limit: paused until $($pause.Until.ToLocalTime().ToString('yyyy-MM-dd HH:mm zzz'))"; exit 0 }
        Write-WorkerLog "USAGE_LIMIT_OVER: reset time reached, taking tickets again" 'Cyan'
    }

    . (Join-Path $WorkerDir "env.ps1")

    # Docker preflight, every run, before any Jira call: with the engine down the build/tests would fail
    # and the ticket would be burned. Exit 0 untouched - the scheduler simply retries later.
    $dockerVersion = Get-DockerServerVersion
    if (-not $dockerVersion) {
        Write-Host "[worker] DOCKER_UNAVAILABLE: 'docker info' failed - start Docker Desktop. No Jira issue touched; retry next tick." -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) DOCKER_UNAVAILABLE: docker info failed, run skipped (Jira untouched)"
        exit 0
    }

    # Auth precheck: an anonymous search returns 200 with no issues, which used to read as "queue empty".
    try { $headers = Initialize-WorkerJira } catch {
        Write-WorkerLog "JIRA_SITE_INVALID: $($_.Exception.Message)" 'Red'
        exit 1
    }
    $authState = Test-JiraAuth
    if ($authState -eq 'auth') {
        Write-WorkerLog "JIRA_AUTH_FAILED: /rest/api/3/myself returned 401 - check JIRA_EMAIL/JIRA_TOKEN in env.ps1" 'Red'
        exit 1
    }
    if ($authState -ne 'ok') {
        Write-WorkerLog "JIRA_PRECHECK_FAILED: $($authState -replace '^error: ', '')" 'Red'
        exit 1
    }

    # Open worker PRs into dev. Without this list the worker cannot prove nothing is pending -> stop.
    try {
        $openPrs = @(Get-WorkerOpenPrs -RepoMap $RepoMap -RequiredWorkflows $RequiredWorkflows)
    } catch {
        Write-WorkerLog "GH_PRECHECK_FAILED: $($_.Exception.Message)" 'Red'
        exit 1
    }

    # Interrupted-run recovery: In Progress + claude-todo + no open PR -> Backlog (RECOVERED_STALE).
    try {
        Invoke-StaleRecovery -OpenPrs $openPrs -NoProgressFile $NoProgressFile -NoProgressLimit $NoProgressLimit | Out-Null
    } catch {
        Write-WorkerLog "STALE_RECOVERY_FAILED: $($_.Exception.Message)" 'Red'
    }

    # Step 1: an unfinished worker PR goes first. One that gets parked for a human does not hold the queue.
    $handled = @()
    while ($true) {
        try { $pending = Select-PendingPr -Prs @($openPrs | Where-Object { $handled -notcontains $_.Url }) } catch { exit 1 }
        if (-not $pending) { break }
        Write-WorkerLog "$($pending.IssueKey) PENDING PR #$($pending.Number) ($($pending.Repo)) - finishing it before any new ticket" 'Cyan'
        $outcome = Invoke-PrMergeFlow -Pr $pending -CiTimeoutFile $CiTimeoutFile
        Write-WorkerLog "$($pending.IssueKey) MERGE_STEP outcome=$outcome" 'Cyan'
        if ($outcome -ne 'REVIEW') { exit 0 }
        $handled += $pending.Url
    }

    $jql  = Get-WorkerJql 'labels = claude-todo AND status = Backlog ORDER BY priority DESC, created ASC'
    try {
        $resp = Invoke-Jira -Path "/rest/api/3/search/jql?jql=$jql&maxResults=20&fields=key,labels,summary"
    } catch {
        Write-WorkerLog "JIRA_PRECHECK_FAILED: $($_.Exception.Message)" 'Red'
        exit 1
    }
    if (-not $resp.issues -or $resp.issues.Count -eq 0) { Write-Host "[worker] kolejka pusta"; exit 0 }

    # Dependency gate: first candidate whose `blocked-by-<KEY>-n` blockers are all done.
    $issue = Select-UnblockedIssue -Issues @($resp.issues) -Headers $headers -BaseUrl $JiraBaseUrl
    if (-not $issue) { Write-Host "[worker] kolejka pusta (all blocked)"; exit 0 }
    $issueKey  = $issue.key
    $labels    = @($issue.fields.labels)
    $repoLabel = ($labels | Where-Object { $_ -like "repo-*" } | Select-Object -First 1)
    if (-not $repoLabel) { $repoLabel = $DefaultRepoLabel }

    # v8: opt-in milestone-branch flow. `epic:<name>` -> integration branch `epic/<name>`; the ticket is
    # auto-merged into it unless `no-auto-merge` or `human-review` is present.
    $epicLabel  = ($labels | Where-Object { $_ -like "epic:*" } | Select-Object -First 1)
    $epicBranch = if ($epicLabel) { "epic/" + $epicLabel.Substring(5) } else { $null }
    $autoMerge  = [bool]($epicBranch -and $labels -notcontains "no-auto-merge" -and $labels -notcontains "human-review")

    $repoPath  = $RepoMap[$repoLabel]
    if (-not $repoPath -or -not (Test-Path (Join-Path $repoPath ".git"))) {
        Write-Host "[worker] $issueKey SKIPPED: label '$repoLabel', no clone at '$repoPath'" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey SKIPPED: unknown repo label '$repoLabel' or missing clone at '$repoPath'"
        if ($repoPath) {
            Set-TicketBlocked $issueKey "clone missing at $repoPath for label $repoLabel - clone it on the worker machine and re-queue"
        } else {
            $known = ($RepoMap.Keys | Sort-Object) -join ", "
            Set-TicketBlocked $issueKey "no RepoMap entry for label '$repoLabel' (worker knows $known) - needs a mapping or a different label"
        }
        exit 1
    }

    # Free pre-check: a dirty tree is a human's work in progress; do not start claude, do not touch it.
    $status = Invoke-Git -C $repoPath status --porcelain
    $dirty = @(Get-DirtyEntries $status.Out)
    if ($status.Code -ne 0 -or $dirty.Count) {
        Write-Host "[worker] $issueKey SKIPPED: dirty working tree in $repoPath ($($dirty.Count) entries) - clean it (commit/stash) and re-enable" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey SKIPPED dirty tree ($($dirty.Count) entries)"
        Set-TicketBlocked $issueKey "dirty working tree on the worker machine; a human must clean it"
        exit 1
    }

    # Step 2: branch from a fresh dev. A failed fast-forward (diverged local dev) is a machine problem,
    # not the ticket's: log it and leave Jira untouched, like DOCKER_UNAVAILABLE.
    if (-not $epicBranch) {
        $syncErr = Sync-DevBranch $repoPath
        if ($syncErr) {
            Write-WorkerLog "$issueKey DEV_SYNC_FAILED in ${repoPath}: $syncErr - fix local dev (must fast-forward to origin/dev). Jira untouched." 'Red'
            exit 1
        }
    }

    Set-Location $repoPath
    if ($epicBranch) {
        $epicNote = @"
Epic / milestone-branch flow: this issue belongs to epic branch '$epicBranch'. Do NOT use the standard feat->dev flow - follow the "Epic / milestone-branch flow" section of the dispatcher prompt. Base your feature branch on '$epicBranch' (create '$epicBranch' from origin/dev and push it if it does not exist yet), open the PR with base '$epicBranch', and after the local build+tests pass with no red CI, merge it into '$epicBranch'.
Auto-merge: $autoMerge
(The line above is the exact gate token. If it reads "Auto-merge: False", do NOT merge - leave the PR open against '$epicBranch' for a human and finish as review/done as usual. If it reads "Auto-merge: True", merge per step 6 of the Epic flow.)
Never open a PR into dev/master/main for this issue; the whole epic is promoted to dev in one human-reviewed PR later.
"@
    } else {
        $epicNote = "Epic / milestone-branch flow: none. Use the standard flow - feat off origin/dev (local dev was just fast-forwarded to it), PR into dev. Do NOT transition the issue or change its labels after the PR exists: the dispatcher script waits for CI, merges and transitions."
    }

    # A prompt that cannot be built is an installation problem, not the ticket's: Jira untouched.
    try {
        $prompt = Get-WorkerPrompt -PromptPath (Join-Path $WorkerDir "dispatcher-prompt.md") -IssueKey $issueKey -RepoPath $repoPath -EpicNote $epicNote
    } catch {
        Write-WorkerLog "$issueKey PROMPT_INVALID: $($_.Exception.Message) - claude not started, Jira untouched" 'Red'
        exit 1
    }

    $model = Get-TicketModel -Labels $labels -Default $env:ANTHROPIC_MODEL
    if ($labels -contains 'model-opus' -and $labels -contains 'model-sonnet') {
        Write-WorkerLog "$issueKey MODEL_LABEL_CONFLICT: both model-opus and model-sonnet - using the default" 'DarkYellow'
    }
    $epicLog = if ($epicBranch) { " epic=$epicBranch autoMerge=$autoMerge" } else { "" }
    $modelLog = if ($model) { $model } else { "(claude default)" }
    Write-WorkerLog "$issueKey START repo=$repoLabel ($repoPath) model=$modelLog$epicLog" 'Cyan'

    # Standard flow: merging is run.ps1's job, so the model may not merge at all. Epic flow merges into the
    # epic branch itself, unless a label forbids it.
    $extraDeny = if ($autoMerge) { @() } else { @("Bash(gh pr merge:*)") }
    Set-MergeGate -Path $MergeGateFile -IssueKey $issueKey   # nothing from an earlier run counts
    $run = Invoke-HeadlessClaude -Prompt $prompt -RepoPath $repoPath -Tag $issueKey -ExtraDeniedTools $extraDeny -Model $model
    $jsonl = $run.Jsonl

    # Usage limit: not the ticket's fault. No label changes; save and reset the clone, and put an
    # In Progress ticket back in Backlog so the first run after the reset picks it up again.
    if ($run.UsageLimit) {
        $restore = Restore-DevCheckout -RepoPath $repoPath -Tag $issueKey
        if ($restore.Error) { Write-WorkerLog "$issueKey RESTORE_FAILED in ${repoPath}: $($restore.Error)" 'Red' }
        try {
            $cur = Get-JiraIssue $issueKey
            if ($cur.fields.status.name -eq 'In Progress' -and @($cur.fields.labels) -contains 'claude-todo') {
                Set-IssueTransition $issueKey $JiraTransition.Backlog 'Backlog' | Out-Null
            }
        } catch {
            Write-WorkerLog "$issueKey BACKLOG_RETURN_FAILED: $($_.Exception.Message)" 'Red'
        }
        exit 0
    }

    # A timed-out or failed run is never reported as DONE: save what it left, reset the clone to dev and
    # take the self-eject path, so a human looks at it instead of the next tick silently retrying.
    if ($run.Failure) {
        Write-WorkerLog "$issueKey FAILED cost=$($run.Cost) reason=$($run.Failure) log=$jsonl" 'Red'
        $restore = Restore-DevCheckout -RepoPath $repoPath -Tag $issueKey
        if ($restore.Error) {
            Write-WorkerLog "$issueKey RESTORE_FAILED in ${repoPath}: $($restore.Error)" 'Red'
            $kept = "The clone could NOT be reset to dev: $($restore.Error)."
        } elseif ($restore.Saved.Count) {
            $kept = "The clone is back on a clean dev; its unfinished work is saved on the worker machine: $($restore.Saved -join ', ')."
        } else {
            $kept = "The clone is back on a clean dev; there was no uncommitted work."
        }
        $why = if ($run.TimedOut) { "the run exceeded the $($run.TimeoutMinutes) min limit and its process tree was stopped" } else { "headless claude run failed ($($run.Failure))" }
        Set-TicketBlocked $issueKey "$why. $kept Run log: $jsonl" -TransitionId $JiraTransition.Blocked
        Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $false | Out-Null
        if ($run.TimedOut) { exit 0 }
        exit 1
    }
    Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey DONE cost=$($run.Cost) model=$($run.Model)"

    # Leftovers of a finished run would get the next ticket in this repo refused as "dirty".
    if (@(Get-DirtyEntries (Invoke-Git -C $repoPath status --porcelain).Out).Count) {
        $restore = Restore-DevCheckout -RepoPath $repoPath -Tag $issueKey
        if ($restore.Error) { Write-WorkerLog "$issueKey RESTORE_FAILED in ${repoPath}: $($restore.Error)" 'Red' }
    }

    # Steps 3-4: the PR Claude just opened goes straight into the deterministic merge step.
    if (-not $epicBranch) {
        try {
            $mine = @(Get-WorkerOpenPrs -RepoMap @{ $repoLabel = $repoPath } -RequiredWorkflows $RequiredWorkflows | Where-Object { $_.IssueKey -eq $issueKey })
        } catch {
            $mine = @()
            Write-WorkerLog "$issueKey PR_LOOKUP_FAILED: $($_.Exception.Message) (next run picks the PR up as pending)" 'Red'
        }
        if ($mine.Count) {
            Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $false | Out-Null
            $report = Get-RunReport $run.ResultText
            if ($report.Tests -eq 'GREEN' -and $report.Api) {
                Set-MergeGate -Path $MergeGateFile -IssueKey $issueKey -Sha $mine[0].HeadSha -Api $report.Api
            }
            $outcome = Invoke-PrMergeFlow -Pr $mine[0] -CiTimeoutFile $CiTimeoutFile
            Write-WorkerLog "$issueKey MERGE_STEP outcome=$outcome" 'Cyan'
            exit 0
        }
        Write-WorkerLog "$issueKey NO_PR: run finished without an open PR into dev (question/blocked/verification-only, or a stall)" 'DarkYellow'
    }

    # No-progress guard: still Backlog + claude-todo after the run means nothing happened (no transition,
    # no self-eject). Eject on the Nth consecutive such run; any movement resets the count.
    try {
        $after = Get-JiraIssue $issueKey
        $noProgress = ($after.fields.status.name -eq 'Backlog') -and (@($after.fields.labels) -contains 'claude-todo')
        $n = Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $noProgress
        if ($noProgress) {
            Write-WorkerLog "$issueKey NO_PROGRESS $n/$NoProgressLimit (still Backlog + claude-todo) log=$jsonl" 'Red'
            if ($n -ge $NoProgressLimit) {
                Set-TicketBlocked $issueKey "$n consecutive runs left $issueKey in Backlog with claude-todo (no transition, no eject). Last run log: $jsonl"
                Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $false | Out-Null
            }
        }
    } catch {
        Write-WorkerLog "$issueKey NO_PROGRESS_CHECK_FAILED: $($_.Exception.Message)" 'Red'
    }
}
finally {
    $lock.Dispose()
    Wait-KeepOpen
}
