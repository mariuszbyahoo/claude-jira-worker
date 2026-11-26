# claude-jira-worker v8 (Windows PowerShell 5.1 / pwsh 7 on macOS) - multi-repo + live output w konsoli
# Pobiera 1 ticket `claude-todo` z Jiry, wybiera repo po labelu `repo-*`, implementuje headlessowo
# i streamuje przebieg (tool cally, teksty) na zywo do terminala. Surowe eventy: logs\run-*.jsonl
# Wymagania: claude CLI, gh CLI (zalogowany), git (Git for Windows on Windows), Docker engine.
# Scheduling: Windows Task Scheduler -> run-hidden.vbs; macOS launchd -> launchd/ (see install.sh).
#
# v8 - OPT-IN milestone-branch flow. A ticket labelled `epic:<name>` is built on the shared
# integration branch `epic/<name>` and auto-merged into it (gate: local build+tests green, no red CI),
# so co-dependent tickets stack without a human merge between them. Tickets WITHOUT `epic:*` keep the
# unchanged feat->dev + human-merge flow. `no-auto-merge` forces the human path even inside an epic
# (use it for migration-bearing / irreversible tickets). The final epic/<name> -> dev PR is a human's.
#
# -KeepOpen: pause at the very end so a manually started window can be read. OFF by default - the
# 3-min scheduled task (run-hidden.vbs / the launchd agent) must never block.

param([switch]$KeepOpen)

$WorkerDir = Join-Path $HOME ".claude-worker"
$LogDir    = Join-Path $WorkerDir "logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
. (Join-Path $WorkerDir "worker-lib.ps1")

# A run that neither transitions nor ejects its issue would otherwise repeat at every tick forever.
$NoProgressFile  = Join-Path $LogDir "no-progress.json"
$NoProgressLimit = 3

function Wait-KeepOpen {
    if ($KeepOpen) { Read-Host "[worker] -KeepOpen: press Enter to close" | Out-Null }
}

if ($WorkerIsWindows) {
    $RepoMap = @{
        "repo-api"    = "E:\dev\CreativeCookies.VideoHosting\CreativeCookies.VideoHosting"
        "repo-client" = "E:\dev\CreativeCookies.VideoHosting\CreativeCookies.VideoHosting.ClientApp"
    }
} else {
    # macOS layout: ~/dev/CreativeCookies/<repo>. A mapped repo without a clone is self-ejected below.
    $CcRoot  = Join-Path (Join-Path $HOME "dev") "CreativeCookies"
    $RepoMap = @{
        "repo-api"       = Join-Path $CcRoot "CreativeCookies.VideoHosting"
        "repo-client"    = Join-Path $CcRoot "CreativeCookies.VideoHosting.ClientApp"
        "repo-lustworld" = Join-Path $CcRoot "lustworld-client"
    }
}
$DefaultRepoLabel = "repo-api"

# Isolation for the headless claude call: no Cloudflare/prod tooling, no remote shells, and no MCP
# servers except those in worker-mcp.json (empty), so no user-level MCP servers load. The deny list is a
# guard rail, not a sandbox - the real boundary is that the worker machine holds no Cloudflare credentials.
$WorkerDeniedTools = @(
    "Bash(wrangler:*)", "Bash(npx wrangler:*)", "Bash(cf:*)",
    "Bash(curl:*api.cloudflare.com*)", "Bash(ssh:*)", "Bash(scp:*)"
)
$McpConfig = Join-Path $WorkerDir "worker-mcp.json"
if (-not (Test-Path $McpConfig)) {
    # Not copied over (e.g. an existing Windows install): write the same empty config the repo ships.
    [IO.File]::WriteAllText($McpConfig, '{ "mcpServers": {} }' + "`n", $WorkerUtf8)
}

function Trunc([string]$s, [int]$n = 160) {
    if (-not $s) { return "" }
    $s = $s -replace "\s+", " "
    if ($s.Length -le $n) { return $s } else { return $s.Substring(0, $n) + "..." }
}

# Self-eject: an unbuildable ticket must leave the queue after ONE skip, otherwise it is re-selected
# by every 3-min tick and wedges the whole queue. Removes `claude-todo`, adds `claude-blocked` and
# leaves a short comment with the reason. Never prints or logs $env:JIRA_TOKEN.
function Set-TicketBlocked {
    param(
        [Parameter(Mandatory = $true)][string]$IssueKey,
        [Parameter(Mandatory = $true)][string]$Reason
    )
    try {
        $pair    = "{0}:{1}" -f $env:JIRA_EMAIL, $env:JIRA_TOKEN
        $a       = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pair))
        $headers = @{ Authorization = "Basic $a" }
        $base    = "https://myhub-byoc-saas.atlassian.net/rest/api/3/issue/$IssueKey"

        $labelBody = @{
            update = @{ labels = @( @{ remove = "claude-todo" }, @{ add = "claude-blocked" } ) }
        } | ConvertTo-Json -Depth 6 -Compress
        Invoke-RestMethod -Method Put -Uri $base -Headers $headers -ContentType "application/json" -Body $labelBody | Out-Null

        $commentBody = @{
            body = @{
                type    = "doc"
                version = 1
                content = @( @{ type = "paragraph"; content = @( @{ type = "text"; text = "claude-jira-worker: skipped and un-queued. $Reason" } ) } )
            }
        } | ConvertTo-Json -Depth 12 -Compress
        Invoke-RestMethod -Method Post -Uri "$base/comment" -Headers $headers -ContentType "application/json" -Body $commentBody | Out-Null

        Write-Host "[worker] $IssueKey EJECTED: claude-todo -> claude-blocked ($Reason)" -ForegroundColor Yellow
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $IssueKey BLOCKED: $Reason"
    } catch {
        Write-Host "[worker] $IssueKey EJECT_FAILED: $($_.Exception.Message)" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $IssueKey EJECT_FAILED: $($_.Exception.Message)"
    }
}

# Single instance: exclusive lock file instead of a named mutex (named mutexes are emulated on macOS).
$lock = Enter-WorkerLock -Path (Join-Path $WorkerDir "worker.lock")
if (-not $lock) { Write-Host "[worker] another run in progress, exiting"; Wait-KeepOpen; exit 0 }

try {
    # macOS: launchd never rotates StandardOut/ErrorPath. Done under the lock so two ticks never race it.
    if ($IsMacOS) { Invoke-WorkerLogRotation -LogDir $LogDir }

    . (Join-Path $WorkerDir "env.ps1")

    # Docker preflight, every run, before any Jira call: with the engine down the build/tests would fail
    # and the ticket would be burned. Exit 0 untouched - the 3-min scheduler simply retries later.
    $dockerVersion = Get-DockerServerVersion
    if (-not $dockerVersion) {
        Write-Host "[worker] DOCKER_UNAVAILABLE: 'docker info' failed - start Docker Desktop. No Jira issue touched; retry next tick." -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) DOCKER_UNAVAILABLE: docker info failed, run skipped (Jira untouched)"
        exit 0
    }

    $pair = "{0}:{1}" -f $env:JIRA_EMAIL, $env:JIRA_TOKEN
    $auth = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pair))
    $jql  = [uri]::EscapeDataString('project = KAN AND labels = claude-todo AND status = Backlog ORDER BY priority DESC, created ASC')
    $uri  = "https://myhub-byoc-saas.atlassian.net/rest/api/3/search/jql?jql=$jql&maxResults=20&fields=key,labels,summary"
    try {
        $resp = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Basic $auth" }
    } catch {
        Write-Host "[worker] JIRA_PRECHECK_FAILED: $($_.Exception.Message)" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) JIRA_PRECHECK_FAILED: $($_.Exception.Message)"
        exit 1
    }
    if (-not $resp.issues -or $resp.issues.Count -eq 0) { Write-Host "[worker] kolejka pusta"; exit 0 }

    # Dependency gate: first candidate whose `blocked-by-KAN-n` blockers are all done.
    $issue = Select-UnblockedIssue -Issues @($resp.issues) -Headers @{ Authorization = "Basic $auth" } -BaseUrl "https://myhub-byoc-saas.atlassian.net"
    if (-not $issue) { Write-Host "[worker] kolejka pusta (all blocked)"; exit 0 }
    $issueKey  = $issue.key
    $repoLabel = ($issue.fields.labels | Where-Object { $_ -like "repo-*" } | Select-Object -First 1)
    if (-not $repoLabel) { $repoLabel = $DefaultRepoLabel }

    # v8: opt-in milestone-branch flow. `epic:<name>` -> integration branch `epic/<name>`; the ticket is
    # auto-merged into it unless `no-auto-merge` is also present (migration/irreversible => human merge).
    $epicLabel  = ($issue.fields.labels | Where-Object { $_ -like "epic:*" } | Select-Object -First 1)
    $epicBranch = if ($epicLabel) { "epic/" + $epicLabel.Substring(5) } else { $null }
    $autoMerge  = [bool]($epicBranch -and -not ($issue.fields.labels -contains "no-auto-merge"))

    $repoPath  = $RepoMap[$repoLabel]
    if (-not $repoPath -or -not (Test-Path (Join-Path $repoPath ".git"))) {
        Write-Host "[worker] $issueKey SKIPPED: label '$repoLabel', brak klona '$repoPath'" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey SKIPPED: unknown repo label '$repoLabel' or missing clone at '$repoPath'"
        if ($repoPath) {
            Set-TicketBlocked $issueKey "clone missing at $repoPath for label $repoLabel - clone it on the worker machine and re-queue"
        } else {
            $known = ($RepoMap.Keys | Sort-Object) -join ", "
            Set-TicketBlocked $issueKey "no RepoMap entry for label '$repoLabel' (worker knows $known) - needs a mapping or a different label"
        }
        exit 1
    }

    # darmowy pre-check: brudne drzewo => skip bez odpalania claude (chroni przed petla BLOCKED)
    $dirty = (git -C $repoPath status --porcelain) | Where-Object { $_ -notmatch 'gource\.ppm|myhub-history\.mp4' }
    if ($dirty) {
        Write-Host "[worker] $issueKey SKIPPED: dirty working tree in $repoPath ($(@($dirty).Count) entries) - clean it (commit/stash) and re-enable" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey SKIPPED dirty tree ($(@($dirty).Count) entries)"
        Set-TicketBlocked $issueKey "dirty working tree on the worker machine; a human must clean it"
        exit 1
    }

    Set-Location $repoPath
    $stamp   = Get-Date -Format "yyyyMMdd-HHmmss"
    $jsonl   = Join-Path $LogDir "run-$stamp-$issueKey.jsonl"
    $errFile = Join-Path $LogDir "run-$stamp-$issueKey.err"
    if ($epicBranch) {
        $epicNote = @"
Epic / milestone-branch flow: this issue belongs to epic branch '$epicBranch'. Do NOT use the standard feat->dev flow - follow the "Epic / milestone-branch flow" section of the dispatcher prompt. Base your feature branch on '$epicBranch' (create '$epicBranch' from origin/dev and push it if it does not exist yet), open the PR with base '$epicBranch', and after the local build+tests pass with no red CI, merge it into '$epicBranch'.
Auto-merge: $autoMerge
(The line above is the exact gate token. If it reads "Auto-merge: False", do NOT merge - leave the PR open against '$epicBranch' for a human and finish as review/done as usual. If it reads "Auto-merge: True", merge per step 6 of the Epic flow.)
Never open a PR into dev/master/main for this issue; the whole epic is promoted to dev in one human-reviewed PR later.
"@
    } else {
        $epicNote = "Epic / milestone-branch flow: none. Use the standard flow - feat off origin/dev, PR into dev, a human merges."
    }

    $prompt  = Get-WorkerPrompt -PromptPath (Join-Path $WorkerDir "dispatcher-prompt.md") -IssueKey $issueKey -RepoPath $repoPath -EpicNote $epicNote

    $epicLog = if ($epicBranch) { " epic=$epicBranch autoMerge=$autoMerge" } else { "" }
    Write-Host "[worker] $issueKey START repo=$repoLabel ($repoPath)$epicLog" -ForegroundColor Cyan
    Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey START repo=$repoLabel$epicLog"

    $finalCost   = "?"
    $resultEvent = $null
    # Prompt goes in on stdin, NOT as an argument - see Set-WorkerUtf8 in worker-lib.ps1.
    Set-WorkerUtf8
    $prompt | claude -p `
        --permission-mode acceptEdits `
        --allowedTools "Read,Edit,Write,Glob,Grep,Bash" `
        --disallowedTools ($WorkerDeniedTools -join ",") `
        --strict-mcp-config --mcp-config $McpConfig `
        --max-turns 150 `
        --output-format stream-json --verbose `
        2>> $errFile | ForEach-Object {
            Add-Content $jsonl $_
            try { $e = $_ | ConvertFrom-Json } catch { return }
            switch ($e.type) {
                'system' {
                    if ($e.subtype -eq 'init') { Write-Host "[init] model=$($e.model) cwd=$($e.cwd)" -ForegroundColor DarkCyan }
                }
                'assistant' {
                    foreach ($c in $e.message.content) {
                        if ($c.type -eq 'text' -and $c.text) {
                            Write-Host (Trunc $c.text 400) -ForegroundColor White
                        } elseif ($c.type -eq 'tool_use') {
                            $inp = ""
                            try { $inp = Trunc (($c.input | ConvertTo-Json -Compress -Depth 4)) 160 } catch {}
                            Write-Host "[tool] $($c.name) $inp" -ForegroundColor Yellow
                        }
                    }
                }
                'user' {
                    foreach ($c in $e.message.content) {
                        if ($c.type -eq 'tool_result') {
                            $txt = ""
                            if ($c.content -is [string]) { $txt = $c.content }
                            elseif ($c.content) { $txt = ($c.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join " " }
                            $color = if ($c.is_error) { 'Red' } else { 'DarkGray' }
                            Write-Host "  -> $(Trunc $txt 200)" -ForegroundColor $color
                        }
                    }
                }
                'result' {
                    $resultEvent = $e
                    $finalCost = $e.total_cost_usd
                    $color = if ($e.subtype -eq 'success') { 'Green' } else { 'Red' }
                    Write-Host "[result] $($e.subtype) cost=`$$($e.total_cost_usd) turns=$($e.num_turns)" -ForegroundColor $color
                    if ($e.result) { Write-Host (Trunc $e.result 600) -ForegroundColor $color }
                }
            }
        }
    $claudeExit = $LASTEXITCODE

    if ((Test-Path $errFile) -and (Get-Item $errFile).Length -gt 0) {
        Write-Host "[stderr] --- $errFile ---" -ForegroundColor Red
        Get-Content $errFile | Select-Object -Last 20 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    }

    # A failed headless run is never reported as DONE: log it and take the self-eject path, so a human
    # looks at it instead of the next tick silently retrying. The no-progress guard is skipped (reset).
    $failure = Get-RunFailureReason -ResultEvent $resultEvent -ExitCode $claudeExit
    if ($failure) {
        Write-Host "[worker] $issueKey RUN_FAILED: $failure" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey FAILED cost=$finalCost reason=$failure log=$jsonl"
        Set-TicketBlocked $issueKey "headless claude run failed ($failure). Run log on the worker machine: $jsonl"
        Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $false | Out-Null
        exit 1
    }
    Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey DONE cost=$finalCost"

    # No-progress guard: still Backlog + claude-todo after the run means nothing happened (no transition,
    # no self-eject). Eject on the Nth consecutive such run; any movement resets the count.
    try {
        $after = Invoke-RestMethod -Uri "https://myhub-byoc-saas.atlassian.net/rest/api/3/issue/${issueKey}?fields=status,labels" -Headers @{ Authorization = "Basic $auth" }
        $noProgress = ($after.fields.status.name -eq 'Backlog') -and (@($after.fields.labels) -contains 'claude-todo')
        $n = Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $noProgress
        if ($noProgress) {
            Write-Host "[worker] $issueKey NO_PROGRESS $n/$NoProgressLimit (still Backlog + claude-todo)" -ForegroundColor Red
            Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey NO_PROGRESS $n/$NoProgressLimit log=$jsonl"
            if ($n -ge $NoProgressLimit) {
                Set-TicketBlocked $issueKey "$n consecutive runs left $issueKey in Backlog with claude-todo (no transition, no eject). Last run log: $jsonl"
                Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $issueKey -NoProgress $false | Out-Null
            }
        }
    } catch {
        Write-Host "[worker] $issueKey NO_PROGRESS_CHECK_FAILED: $($_.Exception.Message)" -ForegroundColor Red
        Add-Content (Join-Path $LogDir "summary.log") "$(Get-Date -Format s) $issueKey NO_PROGRESS_CHECK_FAILED: $($_.Exception.Message)"
    }
}
finally {
    $lock.Dispose()
    Wait-KeepOpen
}
