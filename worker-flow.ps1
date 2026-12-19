# worker-flow.ps1 - sequential merge flow for run.ps1: auth precheck, stale-run recovery, pending-PR
# detection and the deterministic CI-wait / rebase / merge / Jira-transition step.
# Keep this file ASCII-only (PowerShell 5.1 reads a BOM-less .ps1 as the ANSI codepage).
#
# Every outside call goes through one of the small wrappers below (Invoke-Jira, Invoke-Gh, Invoke-Git,
# Invoke-HeadlessClaude, Wait-Seconds). The tests redefine those wrappers; nothing else needs mocking.
#
# Safety rules enforced here, not by the model:
#   - only PRs with base 'dev' and head 'feat/KAN-<n>-*' are ever merged, and only with green checks;
#   - the merge pins the head SHA the checks ran on (--match-head-commit);
#   - the only force-push is --force-with-lease to that PR's own feature branch after a rebase pass;
#   - a done-category ticket is never transitioned again (an external Done always wins).

$JiraBaseUrl = $null   # set by Initialize-WorkerJira from JIRA_SITE (env.ps1 is loaded after this file)

# KAN workflow transition ids (read from the issue transitions endpoint, 2026-12-07).
$JiraTransition = @{ Backlog = "11"; InProgress = "31"; InReview = "2"; Blocked = "41"; Done = "51" }

$CiTimeoutMinutes   = 30
$CiPollSeconds      = 30
$CiTimeoutLimit     = 3      # consecutive runs whose CI never finished -> claude-blocked
$MergeablePolls     = 10     # GitHub computes mergeability lazily; UNKNOWN for a few seconds
$MergeablePollSecs  = 15

# ---------------------------------------------------------------------------------------------------
# Wrappers (mocked by tests)

function Invoke-Jira {
    param([string]$Method = 'Get', [Parameter(Mandatory = $true)][string]$Path, [object]$Body)
    $p = @{ Method = $Method; Uri = "$JiraBaseUrl$Path"; Headers = $script:JiraHeaders }
    if ($null -ne $Body) { $p.ContentType = 'application/json'; $p.Body = ($Body | ConvertTo-Json -Depth 12 -Compress) }
    return Invoke-RestMethod @p
}

# Runs gh; returns { Out = stdout text; Err = stderr text; Code = exit code }. Never throws.
function Invoke-Gh {
    $ErrorActionPreference = 'Continue'
    $all = & gh @args 2>&1
    $code = $LASTEXITCODE
    $out = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Out = $out; Err = $err; Code = $code }
}

function Invoke-Git {
    $ErrorActionPreference = 'Continue'
    $all = & git @args 2>&1
    $code = $LASTEXITCODE
    $out = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] }) -join "`n"
    $err = @($all | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Out = $out; Err = $err; Code = $code }
}

function Wait-Seconds([int]$Seconds) { Start-Sleep -Seconds $Seconds }

function Write-WorkerLog {
    param([Parameter(Mandatory = $true)][string]$Line, [string]$Color = 'Gray')
    Write-Host "[worker] $Line" -ForegroundColor $Color
    if ($script:WorkerLogDir) { Add-Content (Join-Path $script:WorkerLogDir "summary.log") "$(Get-Date -Format s) $Line" }
}

# Builds the base URL and auth headers from JIRA_SITE, JIRA_EMAIL and JIRA_TOKEN. JIRA_SITE is cleaned in
# place, because the headless run inherits it and uses it as a bare host name.
function Initialize-WorkerJira {
    $site = "$env:JIRA_SITE".Trim() -replace '^https?://', '' -replace '/+$', ''
    if ($site -notmatch '^[A-Za-z0-9.-]+$') { throw "JIRA_SITE is missing or not a host name - set it in env.ps1, e.g. your-site.atlassian.net" }
    $env:JIRA_SITE = $site
    $script:JiraBaseUrl = "https://$site"
    $pair = "{0}:{1}" -f $env:JIRA_EMAIL, $env:JIRA_TOKEN
    $script:JiraHeaders = @{ Authorization = "Basic " + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($pair)) }
    return $script:JiraHeaders
}

# ---------------------------------------------------------------------------------------------------
# Jira helpers

function Get-HttpStatusCode($ErrorRecord) {
    try { $c = $ErrorRecord.Exception.Response.StatusCode; if ($null -ne $c) { return [int]$c } } catch {}
    if ("$($ErrorRecord.Exception.Message)" -match '\b(401|403|404|5\d\d)\b') { return [int]$Matches[1] }
    return 0
}

# GET /myself. Anonymous search returns 200 + zero issues, so a dead token looked like an empty queue;
# /myself returns 401 instead. Returns 'ok', 'auth' (401) or 'error: <message>'.
function Test-JiraAuth {
    try {
        $me = Invoke-Jira -Path "/rest/api/3/myself"
        if (-not $me -or -not $me.accountId) { return "auth" }
        return "ok"
    } catch {
        if ((Get-HttpStatusCode $_) -eq 401) { return "auth" }
        return "error: $($_.Exception.Message)"
    }
}

function Get-JiraIssue([string]$IssueKey) {
    return Invoke-Jira -Path "/rest/api/3/issue/${IssueKey}?fields=status,labels"
}

function Add-IssueComment([string]$IssueKey, [string]$Text) {
    $body = @{ body = @{ type = "doc"; version = 1; content = @( @{ type = "paragraph"; content = @( @{ type = "text"; text = $Text } ) } ) } }
    Invoke-Jira -Method Post -Path "/rest/api/3/issue/$IssueKey/comment" -Body $body | Out-Null
}

function Set-IssueLabels([string]$IssueKey, [string[]]$Add = @(), [string[]]$Remove = @()) {
    $ops = @()
    foreach ($l in $Remove) { $ops += @{ remove = $l } }
    foreach ($l in $Add) { $ops += @{ add = $l } }
    if (-not $ops.Count) { return }
    Invoke-Jira -Method Put -Path "/rest/api/3/issue/$IssueKey" -Body @{ update = @{ labels = $ops } } | Out-Null
}

# Transitions unless the issue is already in the done category (an external Done is never overwritten)
# or already in the target status. Returns $true if a transition was made.
function Set-IssueTransition([string]$IssueKey, [string]$TransitionId, [string]$TargetName) {
    $cur = Get-JiraIssue $IssueKey
    $st = $cur.fields.status
    if ($st.statusCategory.key -eq 'done') {
        Write-WorkerLog "$IssueKey keep status '$($st.name)' (done category, not moving to $TargetName)" 'DarkYellow'
        return $false
    }
    if ($TargetName -and $st.name -eq $TargetName) { return $false }
    Invoke-Jira -Method Post -Path "/rest/api/3/issue/$IssueKey/transitions" -Body @{ transition = @{ id = $TransitionId } } | Out-Null
    return $true
}

# Self-eject: claude-todo/claude-done -> claude-blocked plus a comment, optionally a transition
# (Blocked for red CI / failed rebase). Never prints or logs $env:JIRA_TOKEN.
function Set-TicketBlocked {
    param(
        [Parameter(Mandatory = $true)][string]$IssueKey,
        [Parameter(Mandatory = $true)][string]$Reason,
        [string]$TransitionId
    )
    try {
        Set-IssueLabels $IssueKey -Add @('claude-blocked') -Remove @('claude-todo', 'claude-done')
        Add-IssueComment $IssueKey "claude-jira-worker: skipped and un-queued. $Reason"
        if ($TransitionId) { Set-IssueTransition $IssueKey $TransitionId 'Blocked' | Out-Null }
        Write-WorkerLog "$IssueKey BLOCKED: $Reason" 'Yellow'
    } catch {
        Write-WorkerLog "$IssueKey EJECT_FAILED: $($_.Exception.Message)" 'Red'
    }
}

# ---------------------------------------------------------------------------------------------------
# GitHub helpers

function Get-RepoSlug([string]$RepoPath) {
    $r = Invoke-Git -C $RepoPath remote get-url origin
    if ($r.Code -ne 0) { return $null }
    if ($r.Out.Trim() -match 'github\.com[:/]([^/]+/[^/]+?)(\.git)?$') { return $Matches[1] }
    return $null
}

# Open PRs into dev authored by the gh account, head 'feat/KAN-<n>-*', across every mapped repo with a
# clone. Throws if gh fails: without this list the worker cannot prove nothing is pending.
function Get-WorkerOpenPrs {
    param([Parameter(Mandatory = $true)][hashtable]$RepoMap, [hashtable]$RequiredWorkflows = @{})
    $prs = @()
    foreach ($label in ($RepoMap.Keys | Sort-Object)) {
        $path = $RepoMap[$label]
        if (-not $path -or -not (Test-Path (Join-Path $path ".git"))) { continue }
        $slug = Get-RepoSlug $path
        if (-not $slug) { throw "cannot read the GitHub remote of $path" }
        $r = Invoke-Gh pr list -R $slug --base dev --state open --author '@me' --limit 100 --json 'number,url,headRefName,headRefOid'
        if ($r.Code -ne 0) { throw "gh pr list -R $slug failed: $($r.Err)" }
        foreach ($p in @($r.Out | ConvertFrom-Json)) {
            if ($p.headRefName -cmatch '^feat/(KAN-\d+)-') {
                $prs += [pscustomobject]@{
                    IssueKey = $Matches[1]; Number = [int]$p.number; Url = $p.url; HeadRefName = $p.headRefName
                    HeadSha = $p.headRefOid; Repo = $slug; RepoPath = $path; RepoLabel = $label
                    RequiredWorkflow = $RequiredWorkflows[$label]
                }
            }
        }
    }
    return @($prs | Sort-Object Number)
}

# The PR the worker must finish before picking anything new: an open worker PR whose ticket carries
# claude-done or claude-todo (a run cut off between "PR opened" and "merged") and is not ejected.
function Select-PendingPr {
    param([object[]]$Prs)
    foreach ($pr in $Prs) {
        try { $issue = Get-JiraIssue $pr.IssueKey } catch {
            Write-WorkerLog "$($pr.IssueKey) PR #$($pr.Number) issue lookup failed: $($_.Exception.Message)" 'Red'
            throw
        }
        $labels = @($issue.fields.labels)
        if ($labels -contains 'claude-blocked' -or $labels -contains 'claude-question') { continue }
        if ($labels -contains 'claude-done' -or $labels -contains 'claude-todo') {
            $pr | Add-Member -NotePropertyName Issue -NotePropertyValue $issue -Force
            return $pr
        }
    }
    return $null
}

# Interrupted-run recovery. Called while holding the worker lock, so no other worker run is alive.
# A KAN ticket In Progress + claude-todo with no open worker PR was stranded by a killed run: move it
# back to Backlog (the queue's JQL only sees Backlog) and count it against the no-progress guard.
function Invoke-StaleRecovery {
    param([object[]]$OpenPrs, [string]$NoProgressFile, [int]$NoProgressLimit = 3)
    $jql = [uri]::EscapeDataString('project = KAN AND labels = claude-todo AND status = "In Progress"')
    $resp = Invoke-Jira -Path "/rest/api/3/search/jql?jql=$jql&maxResults=50&fields=key,labels,status"
    $withPr = @($OpenPrs | ForEach-Object { $_.IssueKey })
    $recovered = @()
    foreach ($i in @($resp.issues)) {
        if (-not $i) { continue }
        if ($withPr -contains $i.key) { continue }
        Invoke-Jira -Method Post -Path "/rest/api/3/issue/$($i.key)/transitions" -Body @{ transition = @{ id = $JiraTransition.Backlog } } | Out-Null
        Add-IssueComment $i.key "claude-jira-worker: RECOVERED_STALE - found In Progress with claude-todo and no open PR (an interrupted run). Moved back to Backlog for a fresh attempt."
        Write-WorkerLog "$($i.key) RECOVERED_STALE: In Progress + claude-todo, no open PR -> Backlog" 'Yellow'
        $recovered += $i.key
        if ($NoProgressFile) {
            $n = Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $i.key -NoProgress $true
            if ($n -ge $NoProgressLimit) {
                Set-TicketBlocked $i.key "$n consecutive runs ended without a PR or a status change (last one recovered from In Progress)."
                Update-NoProgressCount -StatePath $NoProgressFile -IssueKey $i.key -NoProgress $false | Out-Null
            }
        }
    }
    return $recovered
}

function Get-PrState($Pr) {
    $r = Invoke-Gh pr view $Pr.Number -R $Pr.Repo --json 'state,mergeable,headRefOid,headRefName,baseRefName,url,mergeCommit'
    if ($r.Code -ne 0) { throw "gh pr view #$($Pr.Number) failed: $($r.Err)" }
    return ($r.Out | ConvertFrom-Json)
}

# 'MERGEABLE' | 'CONFLICTING' | 'UNKNOWN' (still unknown after the polls)
function Wait-PrMergeable($Pr) {
    for ($i = 0; $i -lt $MergeablePolls; $i++) {
        $s = Get-PrState $Pr
        if ($s.mergeable -and $s.mergeable -ne 'UNKNOWN') { return $s.mergeable }
        Wait-Seconds $MergeablePollSecs
    }
    return 'UNKNOWN'
}

# Classifies one snapshot of `gh pr checks --json`. 'red' (any failed/cancelled check, with its link),
# 'green' (the required workflow reported and everything finished green) or 'pending'.
function Get-ChecksVerdict {
    param([object[]]$Checks, [string]$RequiredWorkflow)
    $bad = @($Checks | Where-Object { $_.bucket -eq 'fail' -or $_.bucket -eq 'cancel' })
    if ($bad.Count) { return [pscustomobject]@{ Verdict = 'red'; Link = $bad[0].link; Name = "$($bad[0].workflow) / $($bad[0].name)" } }
    $req = @($Checks | Where-Object { -not $RequiredWorkflow -or $_.workflow -eq $RequiredWorkflow })
    $pending = @($Checks | Where-Object { $_.bucket -eq 'pending' })
    if ($req.Count -and -not $pending.Count) { return [pscustomobject]@{ Verdict = 'green'; Link = $null; Name = $null } }
    return [pscustomobject]@{ Verdict = 'pending'; Link = $null; Name = $null }
}

# Polls the PR's checks until green/red or the timeout. 'No checks reported' (workflow not queued yet)
# and gh's pending exit code 8 both count as pending.
function Wait-PrChecks($Pr) {
    $deadline = (Get-Date).AddMinutes($CiTimeoutMinutes)
    while ($true) {
        $r = Invoke-Gh pr checks $Pr.Number -R $Pr.Repo --json 'name,state,bucket,link,workflow'
        $checks = @()
        if ($r.Out) { try { $checks = @($r.Out | ConvertFrom-Json) } catch { $checks = @() } }
        if ($r.Code -ne 0 -and $r.Code -ne 8 -and -not $checks.Count -and $r.Err -notmatch 'no checks reported') {
            throw "gh pr checks #$($Pr.Number) failed: $($r.Err)"
        }
        $v = Get-ChecksVerdict -Checks $checks -RequiredWorkflow $Pr.RequiredWorkflow
        if ($v.Verdict -ne 'pending') { return $v }
        if ((Get-Date) -ge $deadline) { return [pscustomobject]@{ Verdict = 'timeout'; Link = $null; Name = $null } }
        Wait-Seconds $CiPollSeconds
    }
}

# ---------------------------------------------------------------------------------------------------
# Rebase pass: Claude rebases the feature branch onto origin/dev and runs the test gate, WITHOUT
# pushing. This function then verifies the result and does the single allowed force-push itself.

function Get-RebasePrompt($Pr) {
    return @"
You are an unattended worker. No human is watching. Repository: current working directory.
Task: the pull request $($Pr.Url) (branch '$($Pr.HeadRefName)', issue $($Pr.IssueKey)) conflicts with 'dev'. Rebase it.

1. You are on branch '$($Pr.HeadRefName)', identical to origin/$($Pr.HeadRefName). Run: git fetch origin && git rebase origin/dev
2. Resolve every conflict by KEEPING BOTH SIDES: dev's changes (other tickets that were merged meanwhile) and this branch's changes. Never drop either side's behaviour; adapt this branch's code to dev where they overlap. Regenerate lock files / generated files instead of hand-merging them.
3. Full test gate after the rebase: backend 'dotnet build' and 'dotnet test' (Docker is running), frontend 'npm ci' + build + tests if a frontend is in this repo. Fix anything the rebase broke.
4. Leave the result as commits on '$($Pr.HeadRefName)' with a clean working tree and no rebase in progress.
5. Do NOT push. Do NOT touch any other branch. Do NOT comment on Jira or GitHub. Do NOT add AI attribution to commits.
6. If you cannot resolve the conflicts or the tests stay red: run 'git rebase --abort' (if a rebase is in progress), 'git checkout $($Pr.HeadRefName)', 'git reset --hard origin/$($Pr.HeadRefName)', and end your reply with the line REBASE_FAILED: <one-line reason>.
7. On success end your reply with the line REBASE_OK.
"@
}

# Returns $null on success, otherwise a reason.
function Invoke-RebasePass($Pr) {
    $path = $Pr.RepoPath
    $b = $Pr.HeadRefName
    if ($b -cnotmatch '^feat/KAN-\d+-') { return "refusing to rebase non-feature branch '$b'" }
    $st = Invoke-Git -C $path status --porcelain
    if ($st.Code -ne 0 -or $st.Out.Trim()) { return "working tree of $path is not clean" }
    foreach ($a in @(@('fetch', 'origin'), @('checkout', '-B', $b, "origin/$b"))) {
        $r = Invoke-Git -C $path @a
        if ($r.Code -ne 0) { return "git $($a -join ' ') failed: $($r.Err)" }
    }
    $before = (Invoke-Git -C $path rev-parse HEAD).Out.Trim()

    $run = Invoke-HeadlessClaude -Prompt (Get-RebasePrompt $Pr) -RepoPath $path -Tag "$($Pr.IssueKey)-rebase" -ExtraDeniedTools @("Bash(git push:*)", "Bash(gh pr merge:*)")
    if ($run.Failure) { return "rebase run failed ($($run.Failure)), log $($run.Jsonl)" }
    if ("$($run.ResultText)" -match 'REBASE_FAILED:\s*(.+)') { return "rebase pass gave up: $($Matches[1].Trim())" }

    $cur = (Invoke-Git -C $path rev-parse --abbrev-ref HEAD).Out.Trim()
    if ($cur -ne $b) { return "after the rebase pass HEAD is on '$cur', expected '$b'" }
    $st = Invoke-Git -C $path status --porcelain
    if ($st.Out.Trim()) { return "rebase pass left a dirty tree" }
    if ((Invoke-Git -C $path merge-base --is-ancestor origin/dev HEAD).Code -ne 0) { return "branch does not contain origin/dev after the rebase pass" }
    $after = (Invoke-Git -C $path rev-parse HEAD).Out.Trim()
    if ($after -eq $before) { return "rebase pass produced no new commits" }

    $push = Invoke-Git -C $path push "--force-with-lease=refs/heads/${b}:$before" origin "HEAD:refs/heads/$b"
    if ($push.Code -ne 0) { return "push --force-with-lease to $b failed: $($push.Err)" }
    Write-WorkerLog "$($Pr.IssueKey) REBASED PR #$($Pr.Number) onto origin/dev ($before -> $after)" 'Cyan'
    return $null
}

# ---------------------------------------------------------------------------------------------------
# Finishing a merged PR on the Jira side (also used when a human merged it first).

function Complete-MergedIssue($Pr, [string]$MergeSha, [bool]$ByWorker) {
    $k = $Pr.IssueKey
    Set-IssueTransition $k $JiraTransition.Done 'Done' | Out-Null
    Set-IssueLabels $k -Add @('claude-done') -Remove @('claude-todo')
    if ($ByWorker) { Add-IssueComment $k "Merged as $MergeSha by worker ($($Pr.Url) into dev)." }
}

# The deterministic per-PR step. Returns one of:
#   MERGED, REVIEW, BLOCKED_CI, BLOCKED_CONFLICT, CI_TIMEOUT, ALREADY_MERGED, CLOSED, REFUSED, ERROR
function Invoke-PrMergeFlow {
    param([Parameter(Mandatory = $true)]$Pr, [string]$CiTimeoutFile)
    $k = $Pr.IssueKey
    try {
        $s = Get-PrState $Pr
        if ($s.baseRefName -ne 'dev' -or $s.headRefName -cnotmatch '^feat/KAN-\d+-') {
            Write-WorkerLog "$k REFUSED PR #$($Pr.Number): base '$($s.baseRefName)' head '$($s.headRefName)' (worker merges only feat/KAN-* into dev)" 'Red'
            return 'REFUSED'
        }
        if ($s.state -eq 'MERGED') {
            Complete-MergedIssue $Pr $s.mergeCommit.oid $false
            Write-WorkerLog "$k ALREADY_MERGED PR #$($Pr.Number) ($($s.mergeCommit.oid)); ticket closed" 'Green'
            return 'ALREADY_MERGED'
        }
        if ($s.state -ne 'OPEN') { Write-WorkerLog "$k PR #$($Pr.Number) is $($s.state); nothing to do" 'DarkYellow'; return 'CLOSED' }

        $issue = Get-JiraIssue $k
        $humanReview = @($issue.fields.labels) -contains 'human-review'
        $rebased = $false
        $mergeRetried = $false

        while ($true) {
            # Conflicts first: GitHub does not run pull_request workflows for a conflicting PR, and checks
            # left over from before the conflict would look green.
            $m = Wait-PrMergeable $Pr
            if ($m -eq 'CONFLICTING') {
                if ($rebased) {
                    Set-TicketBlocked $k "PR $($Pr.Url) still conflicts with dev after one rebase pass - a human must resolve it." -TransitionId $JiraTransition.Blocked
                    return 'BLOCKED_CONFLICT'
                }
                Write-WorkerLog "$k PR #$($Pr.Number) CONFLICTING with dev -> one rebase pass" 'Yellow'
                $why = Invoke-RebasePass $Pr
                $rebased = $true
                if ($why) {
                    Set-TicketBlocked $k "PR $($Pr.Url) conflicts with dev and the rebase pass failed: $why" -TransitionId $JiraTransition.Blocked
                    return 'BLOCKED_CONFLICT'
                }
                Wait-Seconds $CiPollSeconds   # let GitHub register the new head and queue the workflow
                continue
            }

            $v = Wait-PrChecks $Pr
            if ($v.Verdict -eq 'timeout') {
                $n = if ($CiTimeoutFile) { Update-NoProgressCount -StatePath $CiTimeoutFile -IssueKey $k -NoProgress $true } else { 1 }
                Write-WorkerLog "$k CI_TIMEOUT PR #$($Pr.Number): checks not finished after $CiTimeoutMinutes min ($n/$CiTimeoutLimit)" 'Red'
                if ($n -ge $CiTimeoutLimit) {
                    Set-TicketBlocked $k "CI on $($Pr.Url) did not finish within $CiTimeoutMinutes min on $n consecutive runs." -TransitionId $JiraTransition.Blocked
                    Update-NoProgressCount -StatePath $CiTimeoutFile -IssueKey $k -NoProgress $false | Out-Null
                }
                return 'CI_TIMEOUT'
            }
            if ($CiTimeoutFile) { Update-NoProgressCount -StatePath $CiTimeoutFile -IssueKey $k -NoProgress $false | Out-Null }
            if ($v.Verdict -eq 'red') {
                Set-TicketBlocked $k "CI is red on $($Pr.Url) ($($v.Name)). Failing run: $($v.Link)" -TransitionId $JiraTransition.Blocked
                return 'BLOCKED_CI'
            }

            # green
            if ($humanReview) {
                $moved = Set-IssueTransition $k $JiraTransition.InReview 'In Review'
                Set-IssueLabels $k -Add @('claude-done') -Remove @('claude-todo')
                if ($moved) { Add-IssueComment $k "CI green on $($Pr.Url). Label human-review: left for a human to merge into dev and move to Done." }
                Write-WorkerLog "$k REVIEW PR #$($Pr.Number) green, human-review -> waiting for a human merge" 'Cyan'
                return 'REVIEW'
            }

            $head = (Get-PrState $Pr).headRefOid
            $mr = Invoke-Gh pr merge $Pr.Number -R $Pr.Repo --merge --match-head-commit $head
            if ($mr.Code -ne 0) {
                if ($mr.Err -match 'not mergeable|conflict' -and -not $mergeRetried) { $mergeRetried = $true; continue }
                Set-TicketBlocked $k "gh pr merge failed on $($Pr.Url): $($mr.Err)" -TransitionId $JiraTransition.Blocked
                return 'ERROR'
            }
            $after = Get-PrState $Pr
            $sha = $after.mergeCommit.oid
            if ($after.state -ne 'MERGED') {
                Set-TicketBlocked $k "gh pr merge returned success but $($Pr.Url) is $($after.state)." -TransitionId $JiraTransition.Blocked
                return 'ERROR'
            }
            $del = Invoke-Gh api -X DELETE "repos/$($Pr.Repo)/git/refs/heads/$($Pr.HeadRefName)"
            if ($del.Code -ne 0) { Write-WorkerLog "$k branch delete failed for $($Pr.HeadRefName): $($del.Err)" 'DarkYellow' }
            Complete-MergedIssue $Pr $sha $true
            Write-WorkerLog "$k MERGED PR #$($Pr.Number) into dev as $sha; ticket -> Done" 'Green'
            return 'MERGED'
        }
    } catch {
        Write-WorkerLog "$k MERGE_FLOW_ERROR PR #$($Pr.Number): $($_.Exception.Message)" 'Red'
        return 'ERROR'
    }
}

# ---------------------------------------------------------------------------------------------------
# Headless claude run with live console output. Raw events go to logs/run-<stamp>-<tag>.jsonl.
# Uses $script:WorkerDeniedTools, $script:McpConfig, $script:WorkerLogDir set by run.ps1.
# Returns { Failure = $null or reason; Cost; Jsonl; ResultText }.

function Format-Trunc([string]$s, [int]$n = 160) {
    if (-not $s) { return "" }
    $s = $s -replace "\s+", " "
    if ($s.Length -le $n) { return $s } else { return $s.Substring(0, $n) + "..." }
}

function Invoke-HeadlessClaude {
    param([Parameter(Mandatory = $true)][string]$Prompt, [Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Tag, [string[]]$ExtraDeniedTools = @())
    $stamp   = Get-Date -Format "yyyyMMdd-HHmmss"
    $jsonl   = Join-Path $script:WorkerLogDir "run-$stamp-$Tag.jsonl"
    $errFile = Join-Path $script:WorkerLogDir "run-$stamp-$Tag.err"
    $script:LastResultEvent = $null
    Push-Location $RepoPath
    try {
        # Prompt goes in on stdin, NOT as an argument - see Set-WorkerUtf8 in worker-lib.ps1.
        Set-WorkerUtf8
        $Prompt | claude -p `
            --permission-mode acceptEdits `
            --allowedTools "Read,Edit,Write,Glob,Grep,Bash" `
            --disallowedTools ((@($script:WorkerDeniedTools) + $ExtraDeniedTools) -join ",") `
            --strict-mcp-config --mcp-config $script:McpConfig `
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
                                Write-Host (Format-Trunc $c.text 400) -ForegroundColor White
                            } elseif ($c.type -eq 'tool_use') {
                                $inp = ""
                                try { $inp = Format-Trunc (($c.input | ConvertTo-Json -Compress -Depth 4)) 160 } catch {}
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
                                Write-Host "  -> $(Format-Trunc $txt 200)" -ForegroundColor $color
                            }
                        }
                    }
                    'result' {
                        $script:LastResultEvent = $e
                        $color = if ($e.subtype -eq 'success') { 'Green' } else { 'Red' }
                        Write-Host "[result] $($e.subtype) cost=`$$($e.total_cost_usd) turns=$($e.num_turns)" -ForegroundColor $color
                        if ($e.result) { Write-Host (Format-Trunc $e.result 600) -ForegroundColor $color }
                    }
                }
            }
        $exit = $LASTEXITCODE
    } finally { Pop-Location }

    if ((Test-Path $errFile) -and (Get-Item $errFile).Length -gt 0) {
        Write-Host "[stderr] --- $errFile ---" -ForegroundColor Red
        Get-Content $errFile | Select-Object -Last 20 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    }
    $ev = $script:LastResultEvent
    return [pscustomobject]@{
        Failure    = (Get-RunFailureReason -ResultEvent $ev -ExitCode $exit)
        Cost       = $(if ($ev) { $ev.total_cost_usd } else { "?" })
        Jsonl      = $jsonl
        ResultText = $(if ($ev) { [string]$ev.result } else { "" })
    }
}

# ---------------------------------------------------------------------------------------------------
# Fresh dev before branching (dirty tree is checked by the caller first).

function Sync-DevBranch([string]$RepoPath) {
    foreach ($a in @(@('fetch', 'origin'), @('checkout', 'dev'), @('pull', '--ff-only', 'origin', 'dev'))) {
        $r = Invoke-Git -C $RepoPath @a
        if ($r.Code -ne 0) { return "git $($a -join ' ') failed: $($r.Err)" }
    }
    return $null
}
