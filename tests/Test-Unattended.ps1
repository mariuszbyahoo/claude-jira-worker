# Unattended-night safety: run timeout, usage limit, ticket model, parked PRs, clone restore.
# No network beyond 127.0.0.1, no real claude/gh/Jira/docker.
#   part 1 (both OSes): pure helpers
#   part 2 (macOS/Linux): real child processes, a real stalled HTTP server, real temporary git repos
#   part 3 (macOS/Linux): the real run.ps1 end to end in a temporary HOME, with a fake `claude` and
#                         `docker` on PATH and Jira/gh mocked through env.ps1
#   macOS:   pwsh -NoProfile -File tests/Test-Unattended.ps1
#   Windows: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Unattended.ps1
# Exit code 0 only if every check passes. ASCII-only on purpose.

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'worker-lib.ps1')
. (Join-Path $root 'worker-flow.ps1')

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    $tag = if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("[{0}] {1} :: {2}" -f $tag, $name, $detail)
    if (-not $ok) { $script:failures.Add($name) }
}
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("unattended-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
$script:WorkerLogDir = $tmp

# ================================================================ 1. helpers
Check 'timeout: default 60 min'              ((Get-RunTimeoutMinutes $null) -eq 60 -and (Get-RunTimeoutMinutes '') -eq 60)
Check 'timeout: configured value'            ((Get-RunTimeoutMinutes '90') -eq 90 -and (Get-RunTimeoutMinutes '0.5') -eq 0.5)
Check 'timeout: nonsense falls back'         ((Get-RunTimeoutMinutes 'abc') -eq 60 -and (Get-RunTimeoutMinutes '0') -eq 60 -and (Get-RunTimeoutMinutes '-5') -eq 60)

Check 'model: default from ANTHROPIC_MODEL'  ((Get-TicketModel -Labels @('repo-api') -Default 'opus') -eq 'opus')
Check 'model: model-sonnet overrides'        ((Get-TicketModel -Labels @('model-sonnet') -Default 'opus') -eq 'sonnet')
Check 'model: model-opus overrides'          ((Get-TicketModel -Labels @('model-opus') -Default 'sonnet') -eq 'opus')
Check 'model: both labels -> default'        ((Get-TicketModel -Labels @('model-opus', 'model-sonnet') -Default 'opus') -eq 'opus')
Check 'model: no default, no label -> empty' ((Get-TicketModel -Labels @() -Default $null) -eq '')

$now = [DateTimeOffset]::Parse('2026-12-08T12:00:00Z')
function Ev([string]$text, $err = $true, $status = 429) { [pscustomobject]@{ type = 'result'; subtype = 'success'; is_error = $err; api_error_status = $status; result = $text } }
$rejected = [pscustomobject]@{ status = 'rejected'; resetsAt = $now.AddHours(3).ToUnixTimeSeconds(); rateLimitType = 'five_hour' }
$allowed  = [pscustomobject]@{ status = 'allowed_warning'; resetsAt = $now.AddHours(3).ToUnixTimeSeconds(); rateLimitType = 'five_hour' }
# The exact result text and event shape seen in real worker logs.
$seenText = "You've hit your 5-hour limit " + [char]0x00B7 + " resets 5pm (Europe/Warsaw) " + [char]0x00B7 + " out of usage credits"

$l = Get-UsageLimit -ResultEvent (Ev $seenText) -RateLimit $rejected -Now $now
Check 'limit: rejected event -> wait until its resetsAt' ($l.Until -eq $now.AddHours(3)) "$($l.Until)"
$l = Get-UsageLimit -ResultEvent (Ev $seenText) -RateLimit $null -Now $now
Check 'limit: no event -> reset time read from the message (5pm Warsaw = 16:00Z)' ($l.Until -eq [DateTimeOffset]::Parse('2026-12-08T16:00:00Z')) "$($l.Until)"
$l = Get-UsageLimit -ResultEvent (Ev "You've hit your weekly limit, resets Dec 10, 9am (Europe/Warsaw)") -Now $now
Check 'limit: dated reset in the message' ($l.Until -eq [DateTimeOffset]::Parse('2026-12-10T08:00:00Z')) "$($l.Until)"
$l = Get-UsageLimit -ResultEvent (Ev "Claude AI usage limit reached|$($now.AddHours(2).ToUnixTimeSeconds())") -Now $now
Check 'limit: epoch in the message' ($l.Until -eq $now.AddHours(2)) "$($l.Until)"
$l = Get-UsageLimit -ResultEvent (Ev "You've hit your usage limit") -Now $now
Check 'limit: no reset time -> 60 minutes' ($l.Until -eq $now.AddMinutes(60)) "$($l.Until) $($l.Source)"
$l = Get-UsageLimit -ResultEvent (Ev $seenText) -RateLimit ([pscustomobject]@{ status = 'rejected'; resetsAt = 1; rateLimitType = 'x' }) -Now $now
Check 'limit: a reset time in the past is not used' ($l.Until -gt $now) "$($l.Until)"
Check 'limit: a successful run is never a limit' ($null -eq (Get-UsageLimit -ResultEvent (Ev 'we hit your usage limit code path' $false $null) -RateLimit $rejected -Now $now))
Check 'limit: another API error is not a limit' ($null -eq (Get-UsageLimit -ResultEvent (Ev "API Error: Can't reach the API server (ENOTFOUND)" $true $null) -RateLimit $allowed -Now $now))
Check 'limit: max turns is not a limit' ($null -eq (Get-UsageLimit -ResultEvent ([pscustomobject]@{ subtype = 'error_max_turns'; is_error = $true }) -RateLimit $allowed -Now $now))
Check 'limit: no result event and nothing rejected' ($null -eq (Get-UsageLimit -ResultEvent $null -RateLimit $allowed -Now $now))

$pf = Join-Path $tmp 'usage-limit.json'
Set-UsagePause -Path $pf -Until $now.AddHours(1)
Check 'pause: active before the reset' ((Get-UsagePause -Path $pf -Now $now).Active)
Check 'pause: over after the reset, file removed' ((-not (Get-UsagePause -Path $pf -Now $now.AddHours(2)).Active) -and -not (Test-Path $pf))
Check 'pause: none without a file' ($null -eq (Get-UsagePause -Path $pf))

$r = Get-RunReport "Done.`r`n`r`n**LOCAL_TESTS: GREEN**`r`n``API_CONTRACT: UNCHANGED``"
Check 'report: both lines read, markdown tolerated' ($r.Tests -eq 'GREEN' -and $r.Api -eq 'UNCHANGED') "$($r.Tests)/$($r.Api)"
$r = Get-RunReport "I will write LOCAL_TESTS: GREEN once the tests pass."
Check 'report: a mention inside a sentence does not count' ($null -eq $r.Tests)
Check 'report: RED wins over GREEN' ((Get-RunReport "LOCAL_TESTS: GREEN`nLOCAL_TESTS: RED").Tests -eq 'RED')

Check 'quoting (PS 5.1 path)' ((ConvertTo-NativeArgument 'a b') -eq '"a b"' -and (ConvertTo-NativeArgument 'plain') -eq 'plain' -and (ConvertTo-NativeArgument 'say "x"') -eq '"say \"x\""')

if ($WorkerIsWindows) {
    Write-Host "SKIPPED: parts 2 and 3 need sh and a POSIX process table."
} else {

# ================================================================ 2. processes, HTTP, git
function Alive([int]$id) { [bool](Get-Process -Id $id -ErrorAction SilentlyContinue | Where-Object { -not $_.HasExited }) }
function New-Script([string]$path, [string]$body) {
    [IO.File]::WriteAllText($path, "#!/bin/sh`n" + $body.Replace("`r", ''), $WorkerUtf8)
    & chmod +x $path
}

$text = "Za" + [char]0x017C + [char]0x00F3 + [char]0x0142 + " `"quoted`" " + [char]0x2014 + "`nsecond line"
$p = Invoke-NativeProcess -FilePath 'cat' -InputText $text -TimeoutSec 30
Check 'process: stdin and stdout are UTF-8, quotes and newlines intact' ($p.Out -eq $text -and $p.Code -eq 0) $p.Out

$pids = Join-Path $tmp 'pids'
New-Script (Join-Path $tmp 'hang.sh') "sleep 60 &`necho `$! > $pids`necho `$`$ >> $pids`necho started`nwait`n"
$t0 = Get-Date
$lines = New-Object System.Collections.Generic.List[string]
$p = Invoke-NativeProcess -FilePath (Join-Path $tmp 'hang.sh') -TimeoutSec 3 -OnLine { param($l) $lines.Add($l) }
$took = ((Get-Date) - $t0).TotalSeconds
$ids = @(Get-Content $pids | ForEach-Object { [int]$_ })
Start-Sleep -Milliseconds 500
Check 'process: timeout reported' ($p.TimedOut -and $p.Code -eq 124 -and $p.Err -match 'timed out') "code=$($p.Code)"
Check 'process: returns shortly after the limit' ($took -lt 20) "$took s"
Check 'process: lines seen before the timeout were streamed' ($lines -contains 'started')
Check 'process: parent and child are both dead' (-not (Alive $ids[0]) -and -not (Alive $ids[1])) "child=$($ids[0]) parent=$($ids[1])"

$p = Invoke-NativeProcess -FilePath 'definitely-not-a-program' -TimeoutSec 5
Check 'process: missing program -> code 127, no throw' ($p.Code -eq 127)

# the macOS loop: keeps ticking after a failed tick and records the tick's real exit code
$loopDir = Join-Path $tmp 'loop'
New-Item -ItemType Directory -Path (Join-Path $loopDir 'bin') | Out-Null
Copy-Item (Join-Path $root 'worker-loop.sh') $loopDir
New-Script (Join-Path $loopDir 'bin/pwsh') "echo `"ran `$*`"`nexit 3`n"
$savedPath = $env:PATH
$env:PATH = "$(Join-Path $loopDir 'bin')$([IO.Path]::PathSeparator)$savedPath"
$env:WORKER_INTERVAL_SECONDS = '1'
$p = Invoke-NativeProcess -FilePath 'sh' -Arguments @((Join-Path $loopDir 'worker-loop.sh')) -TimeoutSec 4
$env:PATH = $savedPath; Remove-Item env:WORKER_INTERVAL_SECONDS
Check 'loop: ticks repeat after a failure, exit code logged' (@($p.Out -split "`n" | Where-Object { $_ -match 'tick end exit=3' }).Count -ge 2) $p.Out
Check 'loop: run.ps1 next to the script is what runs, output in launchd.out.log' ((Get-Content (Join-Path $loopDir 'logs/launchd.out.log') -Raw) -match 'ran -NoProfile -File \S*loop/run\.ps1')

$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$savedTimeout = $JiraTimeoutSeconds; $JiraTimeoutSeconds = 2
$script:JiraBaseUrl = "http://127.0.0.1:$($listener.LocalEndpoint.Port)"
$script:JiraHeaders = @{}
$t0 = Get-Date
$threw = $false
try { Invoke-Jira -Path '/rest/api/3/myself' | Out-Null } catch { $threw = $true }
$took = ((Get-Date) - $t0).TotalSeconds
$listener.Stop(); $JiraTimeoutSeconds = $savedTimeout
Check 'jira: a server that never answers ends in an error, not a hang' ($threw -and $took -lt 20) "$took s"

foreach ($v in 'GIT_AUTHOR_NAME', 'GIT_COMMITTER_NAME') { Set-Item "env:$v" 'worker-test' }
foreach ($v in 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_EMAIL') { Set-Item "env:$v" 'worker-test' }
function G([string]$repo) { $r = Invoke-Git -C $repo @args; if ($r.Code -ne 0) { throw "git $args : $($r.Err)" }; return $r.Out }
function New-Repo([string]$origin, [string]$clone) {
    Invoke-Git init --bare --initial-branch=dev $origin | Out-Null
    Invoke-Git clone $origin $clone | Out-Null
    Set-Content (Join-Path $clone 'tracked.txt') 'original'
    G $clone checkout -B dev | Out-Null
    G $clone add tracked.txt | Out-Null
    G $clone commit -m init | Out-Null
    G $clone push -u origin dev | Out-Null
}

$repo = Join-Path $tmp 'repo'
New-Repo (Join-Path $tmp 'origin.git') $repo
G $repo checkout -b feat/KAN-1-x | Out-Null
Set-Content (Join-Path $repo 'committed.txt') 'commit on the branch, never pushed'
G $repo add committed.txt | Out-Null
G $repo commit -m work | Out-Null
Set-Content (Join-Path $repo 'tracked.txt') 'uncommitted edit'
Set-Content (Join-Path $repo 'untracked.txt') 'new file'
Set-Content (Join-Path $repo 'gource.ppm') 'keep me'
$res = Restore-DevCheckout -RepoPath $repo -Tag 'KAN-1'
$patch = @($res.Saved | Where-Object { $_ -like '*.patch' })[0]
Check 'restore: no error' (-not $res.Error) $res.Error
Check 'restore: clone is on dev, clean, tracked file back' ((G $repo rev-parse --abbrev-ref HEAD) -eq 'dev' -and (Get-Content (Join-Path $repo 'tracked.txt')) -eq 'original' -and -not (Test-Path (Join-Path $repo 'untracked.txt')))
Check 'restore: diff holds the edit and the new file' ((Get-Content $patch -Raw) -match 'uncommitted edit' -and (Get-Content $patch -Raw) -match 'new file')
Check 'restore: unpushed commit saved as a patch' (@(Get-ChildItem $tmp -Directory -Filter '*-commits' | Get-ChildItem).Count -eq 1)
Check 'restore: the feature branch itself is kept' ((G $repo log --format=%s -1 feat/KAN-1-x) -eq 'work')
Check 'restore: ignored media file untouched and not in the diff' ((Test-Path (Join-Path $repo 'gource.ppm')) -and (Get-Content $patch -Raw) -notmatch 'keep me')

Set-Content (Join-Path $repo 'tracked.txt') 'committed straight on dev'
G $repo commit -am oops | Out-Null
$res = Restore-DevCheckout -RepoPath $repo -Tag 'KAN-2'
$backup = @(G $repo branch --list 'worker-backup/KAN-2-*' --format='%(refname:short)')
Check 'restore: a commit on local dev is moved to a backup branch' (-not $res.Error -and $backup.Count -eq 1 -and (G $repo rev-parse dev) -eq (G $repo rev-parse origin/dev)) "$($res.Error) $backup"

# ================================================================ 3. run.ps1 end to end
$h = Join-Path $tmp 'home'
$worker = Join-Path $h '.claude-worker'
$logs = Join-Path $worker 'logs'
$fake = Join-Path $tmp 'fake'
$bin = Join-Path $fake 'bin'
foreach ($d in $logs, $bin, (Join-Path $h 'dev/CreativeCookies')) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
foreach ($f in 'run.ps1', 'worker-lib.ps1', 'worker-flow.ps1', 'dispatcher-prompt.md', 'worker-mcp.json', 'worker-settings.json') { Copy-Item (Join-Path $root $f) $worker }
$api = Join-Path $h 'dev/CreativeCookies/CreativeCookies.VideoHosting'
New-Repo (Join-Path $tmp 'origin-api.git') $api
Set-Content (Join-Path $api 'gource.ppm') 'keep me'

New-Script (Join-Path $bin 'docker') "echo 29.0.0`n"
New-Script (Join-Path $bin 'claude') @'
printf '%s\n' "$@" > "$FAKE_DIR/argv.txt"
cat > "$FAKE_DIR/prompt.txt"
key=$(sed -n 's/^Process ONLY issue \(KAN-[0-9]*\)\..*/\1/p' "$FAKE_DIR/prompt.txt")
echo "$key" >> "$FAKE_DIR/runs.txt"
: > "$FAKE_DIR/inprogress-$key"
echo '{"type":"system","subtype":"init","model":"fake-model"}'
case "$(cat "$FAKE_DIR/mode")" in
  hang)
    echo 'uncommitted edit' >> tracked.txt; echo 'new file' > untracked.txt
    sleep 300 & echo $! > "$FAKE_DIR/child.pid"; echo $$ > "$FAKE_DIR/claude.pid"; wait ;;
  limit)
    echo 'half done' >> tracked.txt
    printf '{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":%s,"rateLimitType":"five_hour"}}\n' $(($(date +%s)+3600))
    printf '%s\n' '{"type":"result","subtype":"success","is_error":true,"api_error_status":429,"stop_reason":"stop_sequence","terminal_reason":"api_error","result":"You have hit your 5-hour limit"}'
    exit 1 ;;
  ok)
    echo "$key" >> "$FAKE_DIR/opened.txt"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","terminal_reason":"completed","total_cost_usd":0,"result":"done\nLOCAL_TESTS: GREEN\nAPI_CONTRACT: UNCHANGED"}' ;;
  untested)
    echo "$key" >> "$FAKE_DIR/opened.txt"
    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","terminal_reason":"completed","total_cost_usd":0,"result":"done"}' ;;
esac
'@

# env.ps1 is dot-sourced after the libraries, so these functions replace Jira and gh.
[IO.File]::WriteAllText((Join-Path $worker 'env.ps1'), @'
$env:JIRA_SITE = 'example.atlassian.net'
$env:JIRA_EMAIL = 'worker-test'
$env:JIRA_TOKEN = 'not-a-token'
$env:ANTHROPIC_MODEL = 'opus'
$env:WORKER_RUN_TIMEOUT_MINUTES = '0.1'
$FakeState = Join-Path $env:FAKE_DIR 'state.json'
function Get-State {
    $s = Get-Content $FakeState -Raw | ConvertFrom-Json -AsHashtable
    foreach ($k in @($s.tickets.Keys)) {
        $m = Join-Path $env:FAKE_DIR "inprogress-$k"
        if (Test-Path $m) { $s.tickets[$k].status = 'In Progress'; $s.tickets[$k].cat = 'indeterminate'; Remove-Item $m; Save-State $s }
    }
    return $s
}
function Save-State($s) { $s | ConvertTo-Json -Depth 8 | Set-Content $FakeState }
function Invoke-Jira {
    param([string]$Method = 'Get', [string]$Path, [object]$Body)
    Add-Content (Join-Path $env:FAKE_DIR 'jira-calls.txt') "$Method $Path"
    if ($Path -eq '/rest/api/3/myself') { return [pscustomobject]@{ accountId = 'abc' } }
    $s = Get-State
    if ($Path -like '/rest/api/3/search/jql*') {
        $want = if ($Path -like '*In%20Progress*') { 'In Progress' } else { 'Backlog' }
        $keys = @($s.tickets.Keys | Sort-Object | Where-Object { $s.tickets[$_].status -eq $want -and $s.tickets[$_].labels -contains 'claude-todo' })
        return [pscustomobject]@{ issues = @($keys | ForEach-Object { [pscustomobject]@{ key = $_; fields = [pscustomobject]@{ labels = @($s.tickets[$_].labels) } } }) }
    }
    $null = $Path -match '^/rest/api/3/issue/(KAN-\d+)([^?]*)'
    $k = $Matches[1]; $rest = $Matches[2]; $t = $s.tickets[$k]
    if ($Method -eq 'Get') { return [pscustomobject]@{ fields = [pscustomobject]@{ labels = @($t.labels); status = [pscustomobject]@{ name = $t.status; statusCategory = [pscustomobject]@{ key = $t.cat } } } } }
    if ($rest -eq '/transitions') {
        $map = @{ '11' = @('Backlog', 'new'); '2' = @('In Review', 'indeterminate'); '41' = @('Blocked', 'indeterminate'); '51' = @('Done', 'done') }
        $t.status = $map[$Body.transition.id][0]; $t.cat = $map[$Body.transition.id][1]
    } elseif ($rest -eq '/comment') {
        $s.comments += "$k $($Body.body.content[0].content[0].text)"
    } else {
        foreach ($op in $Body.update.labels) {
            if ($op.ContainsKey('remove')) { $t.labels = @($t.labels | Where-Object { $_ -ne $op['remove'] }) }
            if ($op.ContainsKey('add') -and $t.labels -notcontains $op['add']) { $t.labels = @($t.labels) + $op['add'] }
        }
    }
    Save-State $s
}
function Invoke-RestMethod { param([string]$Uri) throw "no network in tests: $Uri" }
function Get-RepoSlug([string]$RepoPath) { return 'owner/repo' }
function Invoke-Gh {
    $line = $args -join ' '
    Add-Content (Join-Path $env:FAKE_DIR 'gh-calls.txt') $line
    $s = Get-State
    $ok = { param($o) [pscustomobject]@{ Out = $o; Err = ''; Code = 0 } }
    if ($line -like 'pr list*') {
        $keys = @($s.prs)
        $opened = Join-Path $env:FAKE_DIR 'opened.txt'
        if (Test-Path $opened) { $keys += @(Get-Content $opened) }
        $list = @($keys | Sort-Object -Unique | Where-Object { $_ -and $s.merged -notcontains $_ } | ForEach-Object {
            $n = [int]($_ -replace '\D'); @{ number = $n; url = "u$n"; headRefName = "feat/$_-x"; headRefOid = "sha$n" } })
        return & $ok (ConvertTo-Json -InputObject $list -Compress)
    }
    if ($line -like 'api --paginate*') { return & $ok '{"filename":"src/a.cs","patch":"+x"}' }
    if ($line -like 'api -X DELETE*') { return & $ok '' }
    $n = [int]$args[2]
    if ($line -like 'pr view*title,body,commits') { return & $ok '{"title":"t","body":"b","commits":[]}' }
    if ($line -like 'pr view*') {
        $done = $s.merged -contains "KAN-$n"
        $o = @{ state = $(if ($done) { 'MERGED' } else { 'OPEN' }); mergeable = 'MERGEABLE'; headRefOid = "sha$n"; headRefName = "feat/KAN-$n-x"; baseRefName = 'dev'; url = "u$n"; mergeCommit = $(if ($done) { @{ oid = "merge$n" } }) }
        return & $ok ($o | ConvertTo-Json -Compress)
    }
    if ($line -like 'pr checks*') { return & $ok '[{"name":"b","bucket":"pass","link":"l","workflow":"PR Build & Unit Tests"}]' }
    if ($line -like 'pr merge*') { $s.merged = @($s.merged) + "KAN-$n"; Save-State $s; return & $ok '' }
    throw "unexpected gh call: $line"
}
'@, $WorkerUtf8)

function Set-Scenario([hashtable]$tickets, [string]$mode, [string[]]$prs = @()) {
    Get-ChildItem $fake -File | Remove-Item -Force
    Get-ChildItem $logs | Remove-Item -Recurse -Force
    @{ tickets = $tickets; comments = @(); merged = @(); prs = $prs } | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $fake 'state.json')
    Set-Content (Join-Path $fake 'mode') $mode
}
function T([string[]]$labels = @('claude-todo', 'repo-api'), [string]$status = 'Backlog') {
    @{ status = $status; cat = $(if ($status -eq 'Backlog') { 'new' } else { 'indeterminate' }); labels = $labels }
}
function Invoke-Worker {
    $saved = $env:HOME, $env:PATH
    try {
        $env:HOME = $h; $env:PATH = "$bin$([IO.Path]::PathSeparator)$($saved[1])"; $env:FAKE_DIR = $fake
        $out = & pwsh -NoProfile -File (Join-Path $worker 'run.ps1') 2>&1 | Out-String
        return @{ Out = $out; Code = $LASTEXITCODE }
    } finally { $env:HOME, $env:PATH = $saved }
}
function State { Get-Content (Join-Path $fake 'state.json') -Raw | ConvertFrom-Json -AsHashtable }
function Lines([string]$name) { $f = Join-Path $fake $name; if (Test-Path $f) { @(Get-Content $f) } else { @() } }
function Summary { Get-Content (Join-Path $logs 'summary.log') -Raw -ErrorAction SilentlyContinue }
function Repo-Clean { (G $api rev-parse --abbrev-ref HEAD) -eq 'dev' -and -not @(Get-DirtyEntries (G $api status --porcelain)).Count }

# --- empty queue: skip, no claude
Set-Scenario @{} 'ok'
$r = Invoke-Worker
Check 'e2e empty queue: exit 0, says so, claude not started' ($r.Code -eq 0 -and $r.Out -match 'kolejka pusta' -and (Lines 'runs.txt').Count -eq 0) $r.Out

# --- hard timeout
Set-Scenario @{ 'KAN-1' = (T); 'KAN-2' = (T) } 'hang'
$r = Invoke-Worker
$s = State
$k1 = $s.tickets['KAN-1']
Check 'e2e timeout: exit 0 and logged' ($r.Code -eq 0 -and (Summary) -match 'KAN-1 FAILED .*timeout after 0.1 min') "$($r.Code) $(Summary)"
Check 'e2e timeout: claude and its child are dead' (-not (Alive ([int](Lines 'claude.pid')[0])) -and -not (Alive ([int](Lines 'child.pid')[0])))
Check 'e2e timeout: ticket claude-blocked, status Blocked' ($k1.labels -contains 'claude-blocked' -and $k1.labels -notcontains 'claude-todo' -and $k1.status -eq 'Blocked') "$($k1.labels) $($k1.status)"
Check 'e2e timeout: comment says why' (@($s.comments | Where-Object { $_ -match 'KAN-1 .*exceeded the 0.1 min limit' }).Count -eq 1) ($s.comments -join ' | ')
$patches = @(Get-ChildItem $logs -Filter 'saved-*-KAN-1.patch')
Check 'e2e timeout: uncommitted diff saved in the log folder' ($patches.Count -eq 1 -and (Get-Content $patches[0] -Raw) -match 'uncommitted edit' -and (Get-Content $patches[0] -Raw) -match 'new file')
Check 'e2e timeout: clone is a clean dev again, ignored file kept' ((Repo-Clean) -and (Test-Path (Join-Path $api 'gource.ppm')))
Set-Content (Join-Path $fake 'mode') 'ok'
$r = Invoke-Worker
Check 'e2e timeout: the next run takes the next ticket and finishes it' (((Lines 'runs.txt') -join ',') -eq 'KAN-1,KAN-2' -and (State).tickets['KAN-2'].status -eq 'Done') "$((Lines 'runs.txt') -join ',') $(Summary)"

# --- usage limit
Set-Scenario @{ 'KAN-1' = (T); 'KAN-2' = (T) } 'limit'
$r = Invoke-Worker
$s = State
Check 'e2e limit: exit 0 and logged with the reset time' ($r.Code -eq 0 -and (Summary) -match 'USAGE_LIMIT \(KAN-1\).*no ticket is taken until') (Summary)
Check 'e2e limit: no label changed on any ticket, no comment' (($s.tickets['KAN-1'].labels -join ',') -eq 'claude-todo,repo-api' -and ($s.tickets['KAN-2'].labels -join ',') -eq 'claude-todo,repo-api' -and $s.comments.Count -eq 0) "$($s.tickets['KAN-1'].labels) / $($s.comments)"
Check 'e2e limit: the interrupted ticket is back in Backlog' ($s.tickets['KAN-1'].status -eq 'Backlog') $s.tickets['KAN-1'].status
Check 'e2e limit: clone is a clean dev, half-done work saved' ((Repo-Clean) -and @(Get-ChildItem $logs -Filter 'saved-*-KAN-1.patch').Count -eq 1)
$calls = (Lines 'jira-calls.txt').Count
$r = Invoke-Worker
Check 'e2e limit: while paused no ticket, no Jira call, no claude' ($r.Out -match 'usage limit: paused until' -and (Lines 'jira-calls.txt').Count -eq $calls -and (Lines 'runs.txt').Count -eq 1) $r.Out
Set-Content (Join-Path $logs 'usage-limit.json') '{"until":1}'
Set-Content (Join-Path $fake 'mode') 'ok'
$r = Invoke-Worker
Check 'e2e limit: after the reset the same ticket runs again' (((Lines 'runs.txt') -join ',') -eq 'KAN-1,KAN-1' -and (State).tickets['KAN-1'].status -eq 'Done' -and (Summary) -match 'USAGE_LIMIT_OVER') (Summary)

# --- model per ticket
Set-Scenario @{ 'KAN-1' = (T) } 'ok'
$null = Invoke-Worker
$argv = (Lines 'argv.txt') -join ' '
Check 'e2e model: default is ANTHROPIC_MODEL from env.ps1' ($argv -match '--model opus\b') $argv
Check 'e2e model: attribution settings passed to claude' ($argv -match '--settings \S*worker-settings\.json')
Check 'e2e model: merge and protected pushes denied' ($argv -match 'Bash\(gh pr merge:\*\)' -and $argv -match 'Bash\(git push \* dev\)')
Set-Scenario @{ 'KAN-1' = (T @('claude-todo', 'repo-api', 'model-sonnet')) } 'ok'
$null = Invoke-Worker
Check 'e2e model: model-sonnet label overrides it' (((Lines 'argv.txt') -join ' ') -match '--model sonnet\b') ((Lines 'argv.txt') -join ' ')

# --- merge, no-auto-merge, missing test report
Set-Scenario @{ 'KAN-1' = (T) } 'ok'
$null = Invoke-Worker
Check 'e2e merge: green and reported -> merged, Done' ((State).merged -contains 'KAN-1' -and (State).tickets['KAN-1'].status -eq 'Done') (Summary)
Set-Scenario @{ 'KAN-1' = (T @('claude-todo', 'repo-api', 'no-auto-merge')) } 'ok'
$null = Invoke-Worker
Check 'e2e no-auto-merge: not merged, In Review' (-not @((Lines 'gh-calls.txt') | Where-Object { $_ -like 'pr merge*' }).Count -and (State).tickets['KAN-1'].status -eq 'In Review') (Summary)
Set-Scenario @{ 'KAN-1' = (T) } 'untested'
$null = Invoke-Worker
Check 'e2e no test report: not merged, claude-blocked' (-not @((Lines 'gh-calls.txt') | Where-Object { $_ -like 'pr merge*' }).Count -and (State).tickets['KAN-1'].labels -contains 'claude-blocked') (Summary)

# --- a human-review PR is parked and the queue goes on in the same run
Set-Scenario @{ 'KAN-1' = (T @('claude-todo', 'repo-api', 'human-review') 'In Progress'); 'KAN-2' = (T @('claude-todo', 'repo-api', 'blocked-by-KAN-1')); 'KAN-3' = (T) } 'ok' @('KAN-1')
function Invoke-Blockers { }
# blockers are read with Invoke-RestMethod; answer it from the state file
Add-Content (Join-Path $worker 'env.ps1') @'

function Invoke-RestMethod {
    param([string]$Uri, [hashtable]$Headers)
    if ($Uri -notmatch '/issue/(KAN-\d+)\?fields=status$') { throw "no network in tests: $Uri" }
    $t = (Get-State).tickets[$Matches[1]]
    return [pscustomobject]@{ fields = [pscustomobject]@{ status = [pscustomobject]@{ name = $t.status; statusCategory = [pscustomobject]@{ key = $t.cat } } } }
}
'@
$r = Invoke-Worker
$s = State
Check 'e2e park: the human-review PR goes to In Review, unmerged' ($s.tickets['KAN-1'].status -eq 'In Review' -and $s.merged -notcontains 'KAN-1') (Summary)
Check 'e2e park: the same run takes the next free ticket, not the blocked one' (((Lines 'runs.txt') -join ',') -eq 'KAN-3' -and $s.tickets['KAN-2'].status -eq 'Backlog') "$((Lines 'runs.txt') -join ',') $(Summary)"
$before = @((Summary) -split "`n" | Where-Object { $_ -match 'KAN-1' }).Count
$r = Invoke-Worker
Check 'e2e park: later runs do not touch or log the parked PR' (@((Summary) -split "`n" | Where-Object { $_ -match 'KAN-1' }).Count -eq $before)
}

Remove-Item -Recurse -Force $tmp
Write-Host ""
if ($failures.Count) { Write-Host "FAILED: $($failures.Count) -> $($failures -join '; ')"; exit 1 }
Write-Host "ALL PASS"
exit 0
