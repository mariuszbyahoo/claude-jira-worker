# worker-flow.ps1 - sequential merge flow for run.ps1: auth precheck, stale-run recovery, pending-PR
# detection and the deterministic CI-wait / conflict / gate / merge / Jira-transition step.
# Keep this file ASCII-only (PowerShell 5.1 reads a BOM-less .ps1 as the ANSI codepage).
#
# Every outside call goes through one of the small wrappers below (Invoke-Jira, Invoke-Gh, Invoke-Git,
# Invoke-HeadlessClaude, Wait-Seconds). The tests redefine those wrappers; nothing else needs mocking.
#
# Project settings ($WorkerProjectKey, $JiraTransition, $WorkerIgnoredDirt) come from config.ps1, which
# run.ps1 loads after this file. They have no defaults here.
#
# Safety rules enforced here, not by the model:
#   - only PRs with base 'dev' and head 'feat/<KEY>-<n>-*' are ever merged, and only with green checks;
#   - never merged: human-review or no-auto-merge tickets, migrations, public API contract changes,
#     deployment/server files, a lowered coverage threshold, AI attribution, [skip ci];
#   - never merged: a head on which the implementation run did not report green local tests;
#   - the merge pins the head SHA the checks ran on (--match-head-commit);
#   - nothing is ever force-pushed (a conflict is resolved by merging dev into the feature branch);
#   - a done-category ticket is never transitioned again (an external Done always wins).

$JiraBaseUrl = $null   # set by Initialize-WorkerJira from JIRA_SITE (env.ps1 is loaded after this file)

$CiTimeoutMinutes   = 30
$CiPollSeconds      = 30
$CiTimeoutLimit     = 3      # consecutive runs whose CI never finished -> claude-blocked
$MergeablePolls     = 10     # GitHub computes mergeability lazily; UNKNOWN for a few seconds
$MergeablePollSecs  = 15

$JiraTimeoutSeconds = 30
$GhTimeoutSeconds   = 120
$GitTimeoutSeconds  = 300

# ---------------------------------------------------------------------------------------------------
# Wrappers (mocked by tests)

function Invoke-Jira {
    param([string]$Method = 'Get', [Parameter(Mandatory = $true)][string]$Path, [object]$Body)
    $p = @{ Method = $Method; Uri = "$JiraBaseUrl$Path"; Headers = $script:JiraHeaders }
    if ($null -ne $Body) { $p.ContentType = 'application/json'; $p.Body = ($Body | ConvertTo-Json -Depth 12 -Compress) }
    $limit = Get-HttpTimeoutParams $JiraTimeoutSeconds
    return Invoke-RestMethod @p @limit
}

# Runs gh; returns { Out = stdout text; Err = stderr text; Code = exit code }. Never throws.
function Invoke-Gh {
    return Invoke-NativeProcess -FilePath 'gh' -Arguments $args -TimeoutSec $GhTimeoutSeconds
}

# Note: PowerShell swallows a literal `--` here, so callers do not use it.
function Invoke-Git {
    return Invoke-NativeProcess -FilePath 'git' -Arguments $args -TimeoutSec $GitTimeoutSeconds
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
# (Blocked for red CI / failed conflict pass / timeout). Never prints or logs $env:JIRA_TOKEN.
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

# Open PRs into dev authored by the gh account, head 'feat/<KEY>-<n>-*', across every mapped repo with
# a clone. Throws if gh fails: without this list the worker cannot prove nothing is pending.
function Get-WorkerOpenPrs {
    param([Parameter(Mandatory = $true)][hashtable]$RepoMap, [hashtable]$RequiredWorkflows = @{})
    $prs = @()
    $head = '^feat/(' + (Get-IssueKeyPattern) + ')-'
    foreach ($label in ($RepoMap.Keys | Sort-Object)) {
        $path = $RepoMap[$label]
        if (-not $path -or -not (Test-Path (Join-Path $path ".git"))) { continue }
        $slug = Get-RepoSlug $path
        if (-not $slug) { throw "cannot read the GitHub remote of $path" }
        $r = Invoke-Gh pr list -R $slug --base dev --state open --author '@me' --limit 100 --json 'number,url,headRefName,headRefOid'
        if ($r.Code -ne 0) { throw "gh pr list -R $slug failed: $($r.Err)" }
        foreach ($p in @(ConvertFrom-JsonList $r.Out)) {
            if ($p.headRefName -cmatch $head) {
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

# The PR the worker must finish before picking anything new: a claude-todo ticket whose run was cut off
# between "PR opened" and "merged". Not pending:
#   - claude-blocked / claude-question, or a ticket already in the done category;
#   - a parked PR (claude-done + In Review): a human merges it, the queue goes on;
#   - claude-todo back in Backlog: unfinished work (usage limit, re-queued by a human) - the queue picks
#     the ticket again and the run continues on the branch.
function Select-PendingPr {
    param([object[]]$Prs)
    foreach ($pr in $Prs) {
        try { $issue = Get-JiraIssue $pr.IssueKey } catch {
            Write-WorkerLog "$($pr.IssueKey) PR #$($pr.Number) issue lookup failed: $($_.Exception.Message)" 'Red'
            throw
        }
        $labels = @($issue.fields.labels)
        $status = $issue.fields.status
        if ($labels -contains 'claude-blocked' -or $labels -contains 'claude-question') { continue }
        if ($status.statusCategory.key -eq 'done') { continue }
        if ($labels -contains 'claude-todo') {
            if ($status.name -eq 'Backlog') { continue }
        } elseif ($labels -contains 'claude-done') {
            if ($status.name -eq 'In Review') { continue }
        } else { continue }
        $pr | Add-Member -NotePropertyName Issue -NotePropertyValue $issue -Force
        return $pr
    }
    return $null
}

# Interrupted-run recovery. Called while holding the worker lock, so no other worker run is alive.
# A project ticket In Progress + claude-todo with no open worker PR was stranded by a killed run: move it
# back to Backlog (the queue's JQL only sees Backlog) and count it against the no-progress guard.
function Invoke-StaleRecovery {
    param([object[]]$OpenPrs, [string]$NoProgressFile, [int]$NoProgressLimit = 3)
    $jql = Get-WorkerJql 'labels = claude-todo AND status = "In Progress"'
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
        if ($r.Out) { try { $checks = @(ConvertFrom-JsonList $r.Out) } catch { $checks = @() } }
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
# What the worker never merges, read from the PR itself. Returns the reasons (empty = nothing found).
# Throws if GitHub cannot be read, so an unreadable PR is never merged.

$AttributionPattern = '(?i)(co-authored-by:.*(claude|anthropic)|generated (with|by) \[?claude|noreply@anthropic\.com)'

function Get-PrContentBlockers($Pr) {
    $r = Invoke-Gh api --paginate "repos/$($Pr.Repo)/pulls/$($Pr.Number)/files?per_page=100" --jq '.[] | {filename, previous_filename, patch} | @json'
    if ($r.Code -ne 0) { throw "cannot list the files of PR #$($Pr.Number): $($r.Err)" }
    $files = @($r.Out -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
    $why = [ordered]@{}
    if (-not $files.Count) { $why['files'] = 'the changed files could not be listed' }
    if ($files.Count -ge 3000) { $why['size'] = 'too many changed files to check' }
    foreach ($f in $files) {
        foreach ($n in @($f.filename, $f.previous_filename)) {
            if (-not $n) { continue }
            # A .sql file counts wherever it is, except test data under e2e/ or tests/.
            if ($n -match '(?i)(^|/)migrations?/' -or ($n -match '(?i)\.sql$' -and $n -notmatch '(?i)^(e2e|tests?)/')) { $why['migration'] = "database migration ($n)" }
            if ($n -match '(?i)(^|/)contract/' -or $n -match '(?i)(^|/)docs/api/') { $why['api'] = "public API contract change ($n)" }
            if ($n -match '(?i)^(deploy|provisioning)/' -and $n -notmatch '(?i)\.md$') { $why['server'] = "deployment or server files ($n)" }
            if ($n -match '(?i)^\.github/') { $why['server'] = "CI or deployment workflow ($n)" }
        }
        $lines = @("$($f.patch)" -split "`n")
        if (@($lines | Where-Object { $_ -match '^\+' -and $_ -match $AttributionPattern }).Count) {
            $why['attribution'] = "AI attribution added in $($f.filename)"
        }
        if ($f.filename -match '(^|/)test-coverage-thresholds\.json$') {
            $min = '"minimum"\s*:\s*([0-9]+(\.[0-9]+)?)'
            $old = @($lines | Where-Object { $_ -match "^-.*$min" } | ForEach-Object { $null = $_ -match $min; [double]$Matches[1] })
            $new = @($lines | Where-Object { $_ -match "^\+.*$min" } | ForEach-Object { $null = $_ -match $min; [double]$Matches[1] })
            $lowered = -not $f.patch
            for ($i = 0; $i -lt $old.Count; $i++) { if ($i -ge $new.Count -or $new[$i] -lt $old[$i]) { $lowered = $true } }
            if ($lowered) { $why['coverage'] = "coverage threshold lowered or removed ($($f.filename))" }
        }
    }
    $v = Invoke-Gh pr view $Pr.Number -R $Pr.Repo --json 'title,body,commits'
    if ($v.Code -ne 0) { throw "gh pr view #$($Pr.Number) failed: $($v.Err)" }
    $meta = $v.Out | ConvertFrom-Json
    $text = @($meta.title, $meta.body)
    foreach ($c in @($meta.commits)) {
        $text += $c.messageHeadline; $text += $c.messageBody
        foreach ($a in @($c.authors)) { $text += $a.email }
    }
    $all = $text -join "`n"
    if ($all -match $AttributionPattern) { $why['attribution-meta'] = 'AI attribution in the PR title, body or commits' }
    if ($all -match '(?i)\[(skip ci|ci skip)\]') { $why['skipci'] = '[skip ci] in the PR or a commit' }
    return @($why.Values)
}

# ---------------------------------------------------------------------------------------------------
# Conflict pass: Claude merges origin/dev into the feature branch and runs the test gate, WITHOUT
# pushing. This function then verifies the result and does a normal (fast-forward) push itself.

function Get-ConflictPrompt($Pr) {
    return @"
You are an unattended worker. No human is watching. Repository: current working directory.
Task: the pull request $($Pr.Url) (branch '$($Pr.HeadRefName)', issue $($Pr.IssueKey)) conflicts with 'dev'. Merge dev into it.

1. You are on branch '$($Pr.HeadRefName)', identical to origin/$($Pr.HeadRefName). Run: git fetch origin && git merge --no-edit origin/dev
2. Resolve every conflict by KEEPING BOTH SIDES: dev's changes (other tickets that were merged meanwhile) and this branch's changes. Never drop either side's behaviour; adapt this branch's code to dev where they overlap. Regenerate lock files / generated files instead of hand-merging them.
3. Full test gate after the merge, one build or test command at a time: backend 'dotnet build' and 'dotnet test' (Docker is running), frontend 'npm ci' + build + the full test suite if a frontend is in this repo. Fix anything the merge broke. Never lower a coverage threshold.
4. Commit the merge and any fix on '$($Pr.HeadRefName)'. Leave a clean working tree and no merge in progress.
5. Do NOT push. Do NOT rebase, amend or rewrite history. Do NOT touch any other branch. Do NOT comment on Jira or GitHub. No AI attribution anywhere. No command on any server, nothing in Stripe or Cloudflare.
6. If you cannot resolve the conflicts or the tests stay red: run 'git merge --abort' (if a merge is in progress) and end your reply with the line CONFLICT_FAILED: <one-line reason>.
7. On success end your reply with the line CONFLICT_OK.
"@
}

# Returns $null on success, 'USAGE_LIMIT' when the plan limit stopped the run, otherwise a reason.
function Invoke-ConflictPass($Pr, [string]$Model) {
    $path = $Pr.RepoPath
    $b = $Pr.HeadRefName
    if ($b -cnotmatch "^feat/$(Get-IssueKeyPattern)-") { return "refusing to touch non-feature branch '$b'" }
    $st = Invoke-Git -C $path status --porcelain
    if ($st.Code -ne 0 -or @(Get-DirtyEntries $st.Out).Count) { return "working tree of $path is not clean" }
    foreach ($a in @(@('fetch', 'origin'), @('checkout', '-B', $b, "origin/$b"))) {
        $r = Invoke-Git -C $path @a
        if ($r.Code -ne 0) { return "git $($a -join ' ') failed: $($r.Err)" }
    }
    $before = (Invoke-Git -C $path rev-parse HEAD).Out.Trim()

    $run = Invoke-HeadlessClaude -Prompt (Get-ConflictPrompt $Pr) -RepoPath $path -Tag "$($Pr.IssueKey)-conflict" -Model $Model -ExtraDeniedTools @("Bash(git push:*)", "Bash(gh pr merge:*)")

    $why = $null
    if ($run.UsageLimit) { $why = 'USAGE_LIMIT' }
    elseif ($run.Failure) { $why = "conflict run failed ($($run.Failure)), log $($run.Jsonl)" }
    elseif ("$($run.ResultText)" -match 'CONFLICT_FAILED:\s*(.+)') { $why = "conflict pass gave up: $($Matches[1].Trim())" }
    elseif ("$($run.ResultText)" -notmatch 'CONFLICT_OK') { $why = "conflict run did not report CONFLICT_OK" }
    if (-not $why) {
        $cur = (Invoke-Git -C $path rev-parse --abbrev-ref HEAD).Out.Trim()
        $st = Invoke-Git -C $path status --porcelain
        $after = (Invoke-Git -C $path rev-parse HEAD).Out.Trim()
        if ($cur -ne $b) { $why = "after the conflict pass HEAD is on '$cur', expected '$b'" }
        elseif (@(Get-DirtyEntries $st.Out).Count) { $why = "conflict pass left a dirty tree" }
        elseif ((Invoke-Git -C $path merge-base --is-ancestor origin/dev HEAD).Code -ne 0) { $why = "branch does not contain origin/dev after the conflict pass" }
        elseif ((Invoke-Git -C $path merge-base --is-ancestor $before HEAD).Code -ne 0) { $why = "conflict pass rewrote history" }
        elseif ($after -eq $before) { $why = "conflict pass produced no new commits" }
        else {
            $push = Invoke-Git -C $path push origin "HEAD:refs/heads/$b"
            if ($push.Code -ne 0) { $why = "push to $b failed: $($push.Err)" }
        }
    }
    if ($why) {
        $restore = Restore-DevCheckout -RepoPath $path -Tag "$($Pr.IssueKey)-conflict"
        if ($restore.Error) { Write-WorkerLog "$($Pr.IssueKey) RESTORE_FAILED in ${path}: $($restore.Error)" 'Red' }
        return $why
    }
    # The run tested the merged head: move the gate to it, if the old head had been confirmed.
    if ($script:WorkerLogDir) {
        $gateFile = Join-Path $script:WorkerLogDir 'merge-gate.json'
        $gate = Get-MergeGate -Path $gateFile -IssueKey $Pr.IssueKey
        if ($gate -and $gate.sha -eq $before) { Set-MergeGate -Path $gateFile -IssueKey $Pr.IssueKey -Sha $after -Api $gate.api }
    }
    Write-WorkerLog "$($Pr.IssueKey) MERGED_DEV into PR #$($Pr.Number) ($before -> $after)" 'Cyan'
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
#   MERGED, REVIEW (parked for a human), BLOCKED_CI, BLOCKED_CONFLICT, BLOCKED_TESTS, CI_TIMEOUT,
#   USAGE_LIMIT, ALREADY_MERGED, CLOSED, REFUSED, ERROR
function Invoke-PrMergeFlow {
    param([Parameter(Mandatory = $true)]$Pr, [string]$CiTimeoutFile)
    $k = $Pr.IssueKey
    try {
        $s = Get-PrState $Pr
        if ($s.baseRefName -ne 'dev' -or $s.headRefName -cnotmatch "^feat/$(Get-IssueKeyPattern)-") {
            Write-WorkerLog "$k REFUSED PR #$($Pr.Number): base '$($s.baseRefName)' head '$($s.headRefName)' (worker merges only feat/$WorkerProjectKey-* into dev)" 'Red'
            return 'REFUSED'
        }
        if ($s.state -eq 'MERGED') {
            Complete-MergedIssue $Pr $s.mergeCommit.oid $false
            Write-WorkerLog "$k ALREADY_MERGED PR #$($Pr.Number) ($($s.mergeCommit.oid)); ticket closed" 'Green'
            return 'ALREADY_MERGED'
        }
        if ($s.state -ne 'OPEN') { Write-WorkerLog "$k PR #$($Pr.Number) is $($s.state); nothing to do" 'DarkYellow'; return 'CLOSED' }

        $model = Get-TicketModel -Labels @((Get-JiraIssue $k).fields.labels) -Default $env:ANTHROPIC_MODEL
        $conflictPassed = $false
        $mergeRetried = $false

        while ($true) {
            # Conflicts first: GitHub does not run pull_request workflows for a conflicting PR, and checks
            # left over from before the conflict would look green.
            $m = Wait-PrMergeable $Pr
            if ($m -eq 'CONFLICTING') {
                if ($conflictPassed) {
                    Set-TicketBlocked $k "PR $($Pr.Url) still conflicts with dev after one conflict pass - a human must resolve it." -TransitionId $JiraTransition.Blocked
                    return 'BLOCKED_CONFLICT'
                }
                Write-WorkerLog "$k PR #$($Pr.Number) CONFLICTING with dev -> one conflict pass" 'Yellow'
                $why = Invoke-ConflictPass $Pr $model
                $conflictPassed = $true
                if ($why -eq 'USAGE_LIMIT') { return 'USAGE_LIMIT' }
                if ($why) {
                    Set-TicketBlocked $k "PR $($Pr.Url) conflicts with dev and the conflict pass failed: $why" -TransitionId $JiraTransition.Blocked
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

            # Green. Labels are read again now: a human may have added one while CI ran. The head is read
            # before the content checks, so the merge is pinned to what was checked.
            $labels = @((Get-JiraIssue $k).fields.labels)
            $head = (Get-PrState $Pr).headRefOid
            $gate = $null
            if ($script:WorkerLogDir) { $gate = Get-MergeGate -Path (Join-Path $script:WorkerLogDir 'merge-gate.json') -IssueKey $k }
            $tested = [bool]($gate -and $gate.sha -eq $head)

            $reasons = @()
            if ($labels -contains 'human-review') { $reasons += 'label human-review' }
            if ($labels -contains 'no-auto-merge') { $reasons += 'label no-auto-merge' }
            $reasons += @(Get-PrContentBlockers $Pr)
            if ($tested -and $gate.api -eq 'CHANGED') { $reasons += 'the run reports a public API contract change' }
            if ($reasons.Count) {
                $note = $reasons -join '; '
                if (-not $tested) { $note += '; local tests were NOT confirmed by the run' }
                $moved = Set-IssueTransition $k $JiraTransition.InReview 'In Review'
                Set-IssueLabels $k -Add @('claude-done') -Remove @('claude-todo')
                if ($moved) { Add-IssueComment $k "CI green on $($Pr.Url). Not merged by the worker ($note): left for a human to merge into dev and move to Done." }
                Write-WorkerLog "$k REVIEW PR #$($Pr.Number) green, parked for a human: $note" 'Cyan'
                return 'REVIEW'
            }
            if (-not $tested -or -not $gate.api) {
                Set-TicketBlocked $k "PR $($Pr.Url) left open: the run did not report green local tests and the API contract state for head $head (interrupted run, or commits added after it). Check it and merge by hand, or re-queue." -TransitionId $JiraTransition.Blocked
                return 'BLOCKED_TESTS'
            }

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
# Uses $script:WorkerDeniedTools, $script:McpConfig, $script:ClaudeSettings, $script:WorkerLogDir set by
# run.ps1. Hard timeout: WORKER_RUN_TIMEOUT_MINUTES (default 60); the process tree is killed.
# Returns { Failure = $null or reason; TimedOut; TimeoutMinutes; UsageLimit; Model; Cost; Jsonl; ResultText }.

function Format-Trunc([string]$s, [int]$n = 160) {
    if (-not $s) { return "" }
    $s = $s -replace "\s+", " "
    if ($s.Length -le $n) { return $s } else { return $s.Substring(0, $n) + "..." }
}

function Write-ClaudeEvent([string]$Line, [hashtable]$Seen) {
    try { $e = $Line | ConvertFrom-Json } catch { return }
    switch ($e.type) {
        'system' {
            if ($e.subtype -eq 'init') { $Seen.Model = $e.model; Write-Host "[init] model=$($e.model) cwd=$($e.cwd)" -ForegroundColor DarkCyan }
        }
        'rate_limit_event' { $Seen.RateLimit = $e.rate_limit_info }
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
            $Seen.Result = $e
            $color = if ($e.subtype -eq 'success' -and -not $e.is_error) { 'Green' } else { 'Red' }
            Write-Host "[result] $($e.subtype) cost=`$$($e.total_cost_usd) turns=$($e.num_turns)" -ForegroundColor $color
            if ($e.result) { Write-Host (Format-Trunc $e.result 600) -ForegroundColor $color }
        }
    }
}

function Invoke-HeadlessClaude {
    param([Parameter(Mandatory = $true)][string]$Prompt, [Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Tag, [string[]]$ExtraDeniedTools = @(), [string]$Model)
    $stamp   = Get-Date -Format "yyyyMMdd-HHmmss"
    $jsonl   = Join-Path $script:WorkerLogDir "run-$stamp-$Tag.jsonl"
    $errFile = Join-Path $script:WorkerLogDir "run-$stamp-$Tag.err"
    $minutes = Get-RunTimeoutMinutes $env:WORKER_RUN_TIMEOUT_MINUTES
    $cli = @(
        '-p',
        '--permission-mode', 'acceptEdits',
        '--allowedTools', 'Read,Edit,Write,Glob,Grep,Bash',
        '--disallowedTools', ((@($script:WorkerDeniedTools) + $ExtraDeniedTools) -join ','),
        '--strict-mcp-config', '--mcp-config', $script:McpConfig,
        '--settings', $script:ClaudeSettings,
        '--max-turns', '150',
        '--output-format', 'stream-json', '--verbose'
    )
    if ($Model) { $cli += @('--model', $Model) }
    $seen = @{ Result = $null; RateLimit = $null; Model = $null }
    Push-Location $RepoPath
    try {
        # Prompt goes in on stdin, NOT as an argument (argv parsing on Windows would cut it).
        $proc = Invoke-NativeProcess -FilePath 'claude' -Arguments $cli -InputText $Prompt -TimeoutSec ($minutes * 60) -OnLine {
            param($line)
            Add-Content -Path $jsonl -Value $line -Encoding UTF8
            Write-ClaudeEvent $line $seen
        }
    } finally { Pop-Location }

    if ($proc.Err) {
        Add-Content -Path $errFile -Value $proc.Err -Encoding UTF8
        Write-Host "[stderr] --- $errFile ---" -ForegroundColor Red
        Get-Content $errFile | Select-Object -Last 20 | ForEach-Object { Write-Host $_ -ForegroundColor Red }
    }
    $ev = $seen.Result
    $failure = if ($proc.TimedOut) { "timeout after $minutes min" } else { Get-RunFailureReason -ResultEvent $ev -ExitCode $proc.Code }
    $limit = if ($failure) { Get-UsageLimit -ResultEvent $ev -RateLimit $seen.RateLimit } else { $null }
    if ($limit) {
        Set-UsagePause -Path (Join-Path $script:WorkerLogDir 'usage-limit.json') -Until $limit.Until
        Write-WorkerLog "USAGE_LIMIT ($Tag): $($limit.Message) - no ticket is taken until $($limit.Until.ToLocalTime().ToString('yyyy-MM-dd HH:mm zzz')) ($($limit.Source))" 'Yellow'
    }
    return [pscustomobject]@{
        Failure        = $failure
        TimedOut       = [bool]($proc.TimedOut -and -not $limit)
        TimeoutMinutes = $minutes
        UsageLimit     = $limit
        Model          = $seen.Model
        Cost           = $(if ($ev) { $ev.total_cost_usd } else { "?" })
        Jsonl          = $jsonl
        ResultText     = $(if ($ev) { [string]$ev.result } else { "" })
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

# `git status --porcelain` output -> the entries that count as dirt. Without ignored files nothing may be
# skipped: an empty pattern would match every line and make each tree look clean.
function Get-DirtyEntries([string]$Porcelain) {
    $skip = @($WorkerIgnoredDirt | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_) }) -join '|'
    return @($Porcelain -split "`n" | Where-Object { $_.Trim() -and (-not $skip -or $_ -notmatch $skip) })
}

# After a run that started on a clean tree: saves everything it left behind into the log folder, then
# returns the clone to a clean dev equal to origin/dev. Nothing is thrown away unless it was saved first.
# Returns { Error = $null or reason; Saved = paths written }.
function Restore-DevCheckout {
    param([Parameter(Mandatory = $true)][string]$RepoPath, [Parameter(Mandatory = $true)][string]$Tag)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $prefix = Join-Path $script:WorkerLogDir "saved-$stamp-$Tag"
    $saved = @()
    function Fail($why) { return [pscustomobject]@{ Error = $why; Saved = $saved } }

    $st = Invoke-Git -C $RepoPath status --porcelain
    if ($st.Code -ne 0) { return (Fail "git status failed: $($st.Err)") }
    if (@(Get-DirtyEntries $st.Out).Count) {
        $add = @('add', '-A', '.') + @($WorkerIgnoredDirt | Where-Object { $_ } | ForEach-Object { ":(exclude)$_" })
        $r = Invoke-Git -C $RepoPath @add
        if ($r.Code -ne 0) { return (Fail "git add failed, tree left as is: $($r.Err)") }
        $patch = "$prefix.patch"
        $r = Invoke-Git -C $RepoPath diff --cached --binary "--output=$patch" HEAD
        if ($r.Code -ne 0 -or -not (Test-Path $patch)) { return (Fail "could not save the diff, tree left as is: $($r.Err)") }
        $saved += $patch
    }
    $ahead = Invoke-Git -C $RepoPath log --format=%H origin/dev..HEAD
    if ($ahead.Code -eq 0 -and $ahead.Out.Trim()) {
        $dir = "$prefix-commits"
        $r = Invoke-Git -C $RepoPath format-patch -o $dir origin/dev..HEAD
        if ($r.Code -ne 0) { return (Fail "could not save the commits, tree left as is: $($r.Err)") }
        $saved += $dir
    }
    Invoke-Git -C $RepoPath rebase --abort | Out-Null   # fails harmlessly when none is in progress
    Invoke-Git -C $RepoPath merge --abort | Out-Null
    foreach ($a in @(@('reset', '--hard', 'HEAD'), @('checkout', 'dev'))) {
        $r = Invoke-Git -C $RepoPath @a
        if ($r.Code -ne 0) { return (Fail "git $($a -join ' ') failed: $($r.Err)") }
    }
    # Commits made straight on local dev would break every later fast-forward: keep them on a backup branch.
    $local = Invoke-Git -C $RepoPath log --format=%H origin/dev..dev
    if ($local.Code -eq 0 -and $local.Out.Trim()) {
        $backup = "worker-backup/$Tag-$stamp"
        foreach ($a in @(@('branch', $backup, 'dev'), @('reset', '--hard', 'origin/dev'))) {
            $r = Invoke-Git -C $RepoPath @a
            if ($r.Code -ne 0) { return (Fail "git $($a -join ' ') failed: $($r.Err)") }
        }
        $saved += "branch $backup"
    }
    $st = Invoke-Git -C $RepoPath status --porcelain
    $head = (Invoke-Git -C $RepoPath rev-parse --abbrev-ref HEAD).Out.Trim()
    if (@(Get-DirtyEntries $st.Out).Count -or $head -ne 'dev') { return (Fail "clone is still not a clean dev (on '$head')") }
    $what = if ($saved.Count) { "saved: $($saved -join ', ')" } else { "nothing to save" }
    Write-WorkerLog "$Tag RESTORED clean dev in $RepoPath ($what)" 'Yellow'
    return [pscustomobject]@{ Error = $null; Saved = $saved }
}
