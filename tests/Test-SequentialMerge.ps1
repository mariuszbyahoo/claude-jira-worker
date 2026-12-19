# Sequential merge flow - dry-run harness, no network, no git, no claude.
# Jira (Invoke-Jira), gh (Invoke-Gh), git (Invoke-Git), the headless run (Invoke-HeadlessClaude) and
# sleeping (Wait-Seconds) are replaced by script-scope functions after worker-flow.ps1 is dot-sourced.
#   macOS:   pwsh -NoProfile -File tests/Test-SequentialMerge.ps1
#   Windows: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-SequentialMerge.ps1
# Exit code 0 only if every check passes. ASCII-only on purpose.

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'worker-lib.ps1')
. (Join-Path $root 'worker-flow.ps1')

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("seqmerge-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:WorkerLogDir = $tmp

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    $tag = if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("[{0}] {1} :: {2}" -f $tag, $name, $detail)
    if (-not $ok) { $script:failures.Add($name) }
}

# ---------------------------------------------------------------- Jira mock
$StatusById = @{ '11' = @('Backlog', 'new'); '31' = @('In Progress', 'indeterminate'); '2' = @('In Review', 'indeterminate'); '41' = @('Blocked', 'indeterminate'); '51' = @('Done', 'done') }
function New-Ticket([string]$status, [string]$cat, [string[]]$labels) { @{ Status = $status; Cat = $cat; Labels = [System.Collections.Generic.List[string]]@($labels) } }
function Reset-Jira {
    $script:Tickets     = @{}
    $script:Transitions = New-Object System.Collections.Generic.List[object]
    $script:Comments    = New-Object System.Collections.Generic.List[object]
    $script:JiraCalls   = New-Object System.Collections.Generic.List[string]
    $script:MyselfMode  = 'ok'
    $script:SearchKeys  = @()
}
function Invoke-Jira {
    param([string]$Method = 'Get', [string]$Path, [object]$Body)
    $script:JiraCalls.Add("$Method $Path")
    if ($Path -eq '/rest/api/3/myself') {
        switch ($script:MyselfMode) {
            'ok'  { return [pscustomobject]@{ accountId = 'abc' } }
            '401' { throw "Response status code does not indicate success: 401 (Unauthorized)." }
            '500' { throw "Response status code does not indicate success: 500 (Internal Server Error)." }
        }
    }
    if ($Path -like '/rest/api/3/search/jql*') {
        return [pscustomobject]@{ issues = @($script:SearchKeys | ForEach-Object { [pscustomobject]@{ key = $_ } }) }
    }
    if ($Path -notmatch '^/rest/api/3/issue/(KAN-\d+)(.*)$') { throw "unexpected Jira call $Method $Path" }
    $k = $Matches[1]; $rest = $Matches[2]
    $t = $script:Tickets[$k]
    if (-not $t) { throw "404 $k" }
    if ($Method -eq 'Get') {
        return [pscustomobject]@{ fields = [pscustomobject]@{ labels = @($t.Labels); status = [pscustomobject]@{ name = $t.Status; statusCategory = [pscustomobject]@{ key = $t.Cat } } } }
    }
    if ($Method -eq 'Post' -and $rest -eq '/transitions') {
        $id = $Body.transition.id
        $script:Transitions.Add([pscustomobject]@{ Key = $k; Id = $id })
        $t.Status = $StatusById[$id][0]; $t.Cat = $StatusById[$id][1]
        return
    }
    if ($Method -eq 'Post' -and $rest -eq '/comment') {
        $script:Comments.Add([pscustomobject]@{ Key = $k; Text = $Body.body.content[0].content[0].text }); return
    }
    if ($Method -eq 'Put' -and $rest -eq '') {
        foreach ($op in $Body.update.labels) {
            # Read the keys by index: $op.add on a hashtable would resolve to the Hashtable.Add method.
            if ($op.ContainsKey('remove')) { [void]$t.Labels.Remove($op['remove']) }
            if ($op.ContainsKey('add') -and -not $t.Labels.Contains($op['add'])) { $t.Labels.Add($op['add']) }
        }
        return
    }
    throw "unexpected Jira call $Method $Path"
}

# ---------------------------------------------------------------- gh / git / claude mocks
function Reset-Gh {
    $script:GhCalls        = New-Object System.Collections.Generic.List[string]
    $script:PrList         = '[]'
    $script:PrState        = 'OPEN'
    $script:PrBase         = 'dev'
    $script:PrHead         = 'feat/KAN-5-thing'
    $script:HeadSha        = 'aaa111'
    $script:MergeSha       = 'mmm999'
    $script:MergeableSeq   = New-Object System.Collections.Generic.Queue[string]
    $script:MergeableLast  = 'MERGEABLE'
    $script:ChecksJson     = '[{"name":"Build solution + unit tests","state":"SUCCESS","bucket":"pass","link":"https://gh/run/1","workflow":"PR Build & Unit Tests"}]'
    $script:ChecksAfterRebase = $null
    $script:MergeExit      = 0
    $script:GitCalls       = New-Object System.Collections.Generic.List[string]
    $script:HeadSeq        = New-Object System.Collections.Generic.Queue[string]
    $script:ClaudeCalls    = New-Object System.Collections.Generic.List[object]
    $script:ClaudeResult   = 'REBASE_OK'
    $script:Rebased        = $false
}
function New-Res([string]$out = '', [int]$code = 0, [string]$err = '') { [pscustomobject]@{ Out = $out; Err = $err; Code = $code } }
function Invoke-Gh {
    $line = $args -join ' '
    $script:GhCalls.Add($line)
    if ($line -like 'pr list*') { return New-Res $script:PrList }
    if ($line -like 'pr view*') {
        $m = if ($script:MergeableSeq.Count) { $script:MergeableSeq.Dequeue() } else { $script:MergeableLast }
        $mc = if ($script:PrState -eq 'MERGED') { @{ oid = $script:MergeSha } } else { $null }
        return New-Res (@{ state = $script:PrState; mergeable = $m; headRefOid = $script:HeadSha; headRefName = $script:PrHead; baseRefName = $script:PrBase; url = 'https://gh/pr/5'; mergeCommit = $mc } | ConvertTo-Json -Compress)
    }
    if ($line -like 'pr checks*') {
        $j = if ($script:Rebased -and $script:ChecksAfterRebase) { $script:ChecksAfterRebase } else { $script:ChecksJson }
        return New-Res $j
    }
    if ($line -like 'pr merge*') {
        if ($script:MergeExit -eq 0) { $script:PrState = 'MERGED'; return New-Res '' } else { return New-Res '' 1 'Pull request is not mergeable' }
    }
    if ($line -like 'api -X DELETE*') { return New-Res '' }
    throw "unexpected gh call: $line"
}
function Invoke-Git {
    $line = $args -join ' '
    $script:GitCalls.Add($line)
    if ($line -like '*remote get-url origin') { return New-Res 'https://github.com/owner/repo.git' }
    if ($line -like '*rev-parse --abbrev-ref HEAD') { return New-Res $script:PrHead }
    if ($line -like '*rev-parse HEAD') { return New-Res $(if ($script:HeadSeq.Count) { $script:HeadSeq.Dequeue() } else { 'zzz' }) }
    if ($line -like '* push *') { $script:Rebased = $true; $script:HeadSha = 'bbb222'; return New-Res '' }
    return New-Res ''
}
function Invoke-HeadlessClaude {
    param([string]$Prompt, [string]$RepoPath, [string]$Tag, [string[]]$ExtraDeniedTools)
    $script:ClaudeCalls.Add([pscustomobject]@{ Tag = $Tag; Deny = ($ExtraDeniedTools -join ',') })
    return [pscustomobject]@{ Failure = $null; Cost = 0; Jsonl = 'x.jsonl'; ResultText = $script:ClaudeResult }
}
function Wait-Seconds([int]$Seconds) { }

function New-Pr { [pscustomobject]@{ IssueKey = 'KAN-5'; Number = 5; Url = 'https://gh/pr/5'; HeadRefName = $script:PrHead; HeadSha = 'aaa111'; Repo = 'owner/repo'; RepoPath = $tmp; RepoLabel = 'repo-api'; RequiredWorkflow = 'PR Build & Unit Tests' } }
function Reset-All { Reset-Jira; Reset-Gh; Remove-Item (Join-Path $tmp '*.json') -ErrorAction SilentlyContinue }

# ================================================================ 1. auth precheck
Reset-All
Check 'auth: /myself 200 -> ok'      ((Test-JiraAuth) -eq 'ok')
$script:MyselfMode = '401'
Check 'auth: /myself 401 -> auth'    ((Test-JiraAuth) -eq 'auth')
$script:MyselfMode = '500'
$a = Test-JiraAuth
Check 'auth: /myself 500 -> error (not auth, not empty queue)' ($a -like 'error:*') $a

# ================================================================ 2. picks unmerged PR first
Reset-All
New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'repo/.git') | Out-Null
$script:PrList = '[{"number":9,"url":"u9","headRefName":"feat/KAN-9-x","headRefOid":"s9"},{"number":4,"url":"u4","headRefName":"feat/KAN-4-y","headRefOid":"s4"},{"number":7,"url":"u7","headRefName":"fix/manual","headRefOid":"s7"},{"number":5,"url":"u5","headRefName":"feat/KAN-5-z","headRefOid":"s5"}]'
$script:Tickets['KAN-4'] = New-Ticket 'Blocked' 'indeterminate' @('claude-blocked')
$script:Tickets['KAN-5'] = New-Ticket 'In Review' 'indeterminate' @('claude-done')
$script:Tickets['KAN-9'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$prs = @(Get-WorkerOpenPrs -RepoMap @{ 'repo-api' = (Join-Path $tmp 'repo') } -RequiredWorkflows @{ 'repo-api' = 'PR Build & Unit Tests' })
Check 'open PRs: only feat/KAN-* heads, sorted by number' ((($prs | ForEach-Object { $_.Number }) -join ',') -eq '4,5,9') (($prs | ForEach-Object { $_.Number }) -join ',')
Check 'open PRs: gh asked for base dev, open, @me' ($script:GhCalls[0] -like 'pr list -R owner/repo --base dev --state open --author @me*') $script:GhCalls[0]
Check 'open PRs: required workflow carried' ($prs[0].RequiredWorkflow -eq 'PR Build & Unit Tests')
$p = Select-PendingPr -Prs $prs
Check 'pending: blocked ticket skipped, oldest claude-done PR picked' ($p.IssueKey -eq 'KAN-5') "picked=$($p.IssueKey)"
$script:Tickets['KAN-5'].Labels = [System.Collections.Generic.List[string]]@('claude-question')
$p = Select-PendingPr -Prs $prs
Check 'pending: claude-todo + open PR (interrupted after PR) is pending too' ($p.IssueKey -eq 'KAN-9') "picked=$($p.IssueKey)"
Check 'pending: none -> $null' ($null -eq (Select-PendingPr -Prs @()))

# ================================================================ 3. green -> merged + Done
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo', 'repo-api')
$o = Invoke-PrMergeFlow -Pr (New-Pr) -CiTimeoutFile (Join-Path $tmp 'ci.json')
$merge = @($script:GhCalls | Where-Object { $_ -like 'pr merge*' })
Check 'green: outcome MERGED' ($o -eq 'MERGED') $o
Check 'green: gh pr merge --merge pinned to head sha' ($merge.Count -eq 1 -and $merge[0] -eq 'pr merge 5 -R owner/repo --merge --match-head-commit aaa111') ($merge -join ' | ')
Check 'green: remote feature branch deleted' (@($script:GhCalls | Where-Object { $_ -eq 'api -X DELETE repos/owner/repo/git/refs/heads/feat/KAN-5-thing' }).Count -eq 1)
Check 'green: transition 51 (Done)' ((($script:Transitions | ForEach-Object { $_.Id }) -join ',') -eq '51') (($script:Transitions | ForEach-Object { $_.Id }) -join ',')
Check 'green: labels claude-todo -> claude-done' ((($script:Tickets['KAN-5'].Labels | Sort-Object) -join ',') -eq 'claude-done,repo-api') ($script:Tickets['KAN-5'].Labels -join ',')
Check 'green: comment "Merged as <sha> by worker"' (@($script:Comments | Where-Object { $_.Text -like 'Merged as mmm999 by worker*' }).Count -eq 1)
Check 'green: no claude call' ($script:ClaudeCalls.Count -eq 0)

# external Done wins: ticket already Done when the worker merges -> no transition
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'Done' 'done' @('claude-done')
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'external Done: merged without any transition' ($o -eq 'MERGED' -and $script:Transitions.Count -eq 0) "outcome=$o transitions=$($script:Transitions.Count)"

# ================================================================ 4. red CI -> blocked
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:ChecksJson = '[{"name":"Build solution + unit tests","state":"FAILURE","bucket":"fail","link":"https://gh/run/77","workflow":"PR Build & Unit Tests"},{"name":"Integration","state":"SUCCESS","bucket":"pass","link":"x","workflow":"PR Build & Unit Tests"}]'
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'red CI: outcome BLOCKED_CI' ($o -eq 'BLOCKED_CI') $o
Check 'red CI: never merged' (@($script:GhCalls | Where-Object { $_ -like 'pr merge*' }).Count -eq 0)
Check 'red CI: label claude-blocked, claude-todo gone' (($script:Tickets['KAN-5'].Labels -join ',') -eq 'claude-blocked') ($script:Tickets['KAN-5'].Labels -join ',')
Check 'red CI: transition 41 (Blocked)' ((($script:Transitions | ForEach-Object { $_.Id }) -join ',') -eq '41')
Check 'red CI: comment has failing run URL' (@($script:Comments | Where-Object { $_.Text -like '*https://gh/run/77*' }).Count -eq 1)

# pending checks never finish -> CI_TIMEOUT, ticket untouched, counter increments
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:ChecksJson = '[{"name":"b","state":"IN_PROGRESS","bucket":"pending","link":"x","workflow":"PR Build & Unit Tests"}]'
$saved = $CiTimeoutMinutes; $CiTimeoutMinutes = 0
$o = Invoke-PrMergeFlow -Pr (New-Pr) -CiTimeoutFile (Join-Path $tmp 'ci.json')
$CiTimeoutMinutes = $saved
Check 'CI timeout: outcome CI_TIMEOUT, no merge, no transition' ($o -eq 'CI_TIMEOUT' -and $script:Transitions.Count -eq 0 -and -not ($script:GhCalls -like 'pr merge*')) $o

# only another workflow reported so far -> still pending (required workflow must report)
$v = Get-ChecksVerdict -Checks @([pscustomobject]@{ name = 'lint'; bucket = 'pass'; workflow = 'Other' }) -RequiredWorkflow 'PR Build & Unit Tests'
Check 'checks: required workflow missing -> pending' ($v.Verdict -eq 'pending') $v.Verdict

# ================================================================ 5. conflict -> exactly one rebase pass
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:MergeableSeq.Enqueue('UNKNOWN'); $script:MergeableSeq.Enqueue('CONFLICTING')
$script:HeadSeq.Enqueue('aaa111'); $script:HeadSeq.Enqueue('bbb222')
$o = Invoke-PrMergeFlow -Pr (New-Pr)
$push = @($script:GitCalls | Where-Object { $_ -like '* push *' })
Check 'conflict: rebased once then MERGED' ($o -eq 'MERGED' -and $script:ClaudeCalls.Count -eq 1) "outcome=$o claude=$($script:ClaudeCalls.Count)"
Check 'conflict: rebase run may not push or merge' ($script:ClaudeCalls[0].Deny -eq 'Bash(git push:*),Bash(gh pr merge:*)') $script:ClaudeCalls[0].Deny
Check 'conflict: only push is force-with-lease to the feature branch' ($push.Count -eq 1 -and $push[0] -like '*push --force-with-lease=refs/heads/feat/KAN-5-thing:aaa111 origin HEAD:refs/heads/feat/KAN-5-thing') ($push -join ' | ')
Check 'conflict: merge pinned to the rebased head' (@($script:GhCalls | Where-Object { $_ -like 'pr merge*--match-head-commit bbb222' }).Count -eq 1)

# second conflict after the rebase pass -> blocked, still only one claude call
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:MergeableLast = 'CONFLICTING'
$script:HeadSeq.Enqueue('aaa111'); $script:HeadSeq.Enqueue('bbb222')
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'conflict twice: BLOCKED_CONFLICT after a single rebase pass' ($o -eq 'BLOCKED_CONFLICT' -and $script:ClaudeCalls.Count -eq 1) "outcome=$o claude=$($script:ClaudeCalls.Count)"
Check 'conflict twice: claude-blocked + transition 41' ($script:Tickets['KAN-5'].Labels.Contains('claude-blocked') -and (($script:Transitions | ForEach-Object { $_.Id }) -join ',') -eq '41')

# rebase pass gives up -> blocked, nothing pushed
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:MergeableLast = 'CONFLICTING'; $script:ClaudeResult = "tried`nREBASE_FAILED: tests red"
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'rebase gave up: BLOCKED_CONFLICT, no push' ($o -eq 'BLOCKED_CONFLICT' -and -not ($script:GitCalls -like '* push *')) $o
Check 'rebase gave up: reason in the Jira comment' (@($script:Comments | Where-Object { $_.Text -like '*tests red*' }).Count -eq 1)

# ================================================================ 6. human-review -> stops at review
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo', 'human-review')
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'human-review: outcome REVIEW' ($o -eq 'REVIEW') $o
Check 'human-review: not merged' (@($script:GhCalls | Where-Object { $_ -like 'pr merge*' }).Count -eq 0)
Check 'human-review: transition 2 (In Review) + claude-done' ((($script:Transitions | ForEach-Object { $_.Id }) -join ',') -eq '2' -and $script:Tickets['KAN-5'].Labels.Contains('claude-done') -and -not $script:Tickets['KAN-5'].Labels.Contains('claude-todo'))
$c = $script:Comments.Count
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'human-review: next run is idempotent (no 2nd transition/comment)' ($o -eq 'REVIEW' -and $script:Transitions.Count -eq 1 -and $script:Comments.Count -eq $c)

# ================================================================ guards
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:PrBase = 'master'
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'guard: PR into master is refused, nothing merged' ($o -eq 'REFUSED' -and -not ($script:GhCalls -like 'pr merge*')) $o
Reset-All
$script:Tickets['KAN-5'] = New-Ticket 'In Review' 'indeterminate' @('claude-done')
$script:PrState = 'MERGED'
$o = Invoke-PrMergeFlow -Pr (New-Pr)
Check 'human merged first: ALREADY_MERGED -> Done, no merge call' ($o -eq 'ALREADY_MERGED' -and $script:Tickets['KAN-5'].Status -eq 'Done' -and -not ($script:GhCalls -like 'pr merge*')) $o

# ================================================================ 7. stale In Progress recovery
Reset-All
$script:Tickets['KAN-7'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:Tickets['KAN-5'] = New-Ticket 'In Progress' 'indeterminate' @('claude-todo')
$script:SearchKeys = @('KAN-7', 'KAN-5')
$np = Join-Path $tmp 'np.json'
$rec = @(Invoke-StaleRecovery -OpenPrs @((New-Pr)) -NoProgressFile $np -NoProgressLimit 3)
Check 'stale: only the ticket without an open PR is recovered' (($rec -join ',') -eq 'KAN-7') ($rec -join ',')
Check 'stale: KAN-7 -> Backlog (transition 11)' ($script:Tickets['KAN-7'].Status -eq 'Backlog' -and (($script:Transitions | ForEach-Object { "$($_.Key):$($_.Id)" }) -join ',') -eq 'KAN-7:11')
Check 'stale: KAN-5 (has PR) untouched' ($script:Tickets['KAN-5'].Status -eq 'In Progress')
Check 'stale: RECOVERED_STALE in summary.log' ((Get-Content (Join-Path $tmp 'summary.log') -Raw) -match 'KAN-7 RECOVERED_STALE')
Check 'stale: JQL asks for In Progress + claude-todo' (@($script:JiraCalls | Where-Object { $_ -like '*search/jql*claude-todo*In%20Progress*' }).Count -eq 1)
$script:Tickets['KAN-7'].Status = 'In Progress'; Invoke-StaleRecovery -OpenPrs @() -NoProgressFile $np | Out-Null
$script:Tickets['KAN-7'].Status = 'In Progress'; Invoke-StaleRecovery -OpenPrs @() -NoProgressFile $np | Out-Null
Check 'stale: 3rd recovery of the same ticket ejects it (no endless loop)' ($script:Tickets['KAN-7'].Labels.Contains('claude-blocked'))

# ================================================================ JIRA_SITE
$savedSite = $env:JIRA_SITE
foreach ($c in @(@('example.atlassian.net', 'plain host'), @(' https://example.atlassian.net/ ', 'pasted URL'))) {
    $env:JIRA_SITE = $c[0]
    Initialize-WorkerJira | Out-Null
    Check "JIRA_SITE: base URL from $($c[1])" ($script:JiraBaseUrl -eq 'https://example.atlassian.net') $script:JiraBaseUrl
    Check "JIRA_SITE: bare host left for the prompt, $($c[1])" ($env:JIRA_SITE -eq 'example.atlassian.net')
}
foreach ($bad in @('', 'example.atlassian.net/x', 'user@example.com')) {
    $env:JIRA_SITE = $bad
    $threw = $false
    try { Initialize-WorkerJira | Out-Null } catch { $threw = "$_" -match 'JIRA_SITE' }
    Check "JIRA_SITE: '$bad' is refused" $threw
}
$env:JIRA_SITE = $savedSite
foreach ($f in @('run.ps1', 'worker-flow.ps1', 'worker-lib.ps1', 'dispatcher-prompt.md')) {
    Check "${f}: no hardcoded Jira site" ((Get-Content (Join-Path $root $f) -Raw) -notmatch 'https?://[\w-]+\.atlassian\.net')
}

# ================================================================ run.ps1 wiring (static: run.ps1 needs HOME paths + env.ps1)
$src = Get-Content (Join-Path $root 'run.ps1') -Raw
function Pos([string]$needle) { $src.IndexOf($needle) }
Check 'run.ps1: auth precheck before the queue search'      ((Pos 'Test-JiraAuth') -gt 0 -and (Pos 'Test-JiraAuth') -lt (Pos "labels = claude-todo AND status = Backlog"))
Check 'run.ps1: JIRA_SITE_INVALID stops the run'             ($src -match 'JIRA_SITE_INVALID')
Check 'run.ps1: JIRA_AUTH_FAILED on 401'                     ($src -match 'JIRA_AUTH_FAILED')
Check 'run.ps1: stale recovery + pending PR before the search' ((Pos 'Invoke-StaleRecovery -OpenPrs') -lt (Pos 'Select-PendingPr') -and (Pos 'Select-PendingPr') -lt (Pos "labels = claude-todo AND status = Backlog"))
Check 'run.ps1: pending PR handled -> exit before new ticket' ($src -match '(?s)if \(\$pending\) \{.*?Invoke-PrMergeFlow.*?exit 0')
Check 'run.ps1: dev fast-forwarded before the claude run'    ((Pos 'Sync-DevBranch $repoPath') -gt 0 -and (Pos 'Sync-DevBranch $repoPath') -lt (Pos 'Invoke-HeadlessClaude -Prompt $prompt'))
Check 'run.ps1: lock, docker, rotation, strict MCP kept'     ($src -match 'Enter-WorkerLock' -and $src -match 'DOCKER_UNAVAILABLE' -and $src -match 'Invoke-WorkerLogRotation' -and (Get-Content (Join-Path $root 'worker-flow.ps1') -Raw) -match '--strict-mcp-config')
Check 'prompt: Claude no longer transitions after the PR'    ((Get-Content (Join-Path $root 'dispatcher-prompt.md') -Raw) -match 'do NOT transition the issue and do NOT change its labels once the PR exists')

Remove-Item -Recurse -Force $tmp
Write-Host ""
if ($failures.Count) { Write-Host "FAILED: $($failures.Count) -> $($failures -join '; ')"; exit 1 }
Write-Host "ALL PASS"
exit 0
