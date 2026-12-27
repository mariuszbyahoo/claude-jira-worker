# Dependency gate + Docker preflight - pure unit checks, no network, no Docker.
# Invoke-RestMethod and docker are replaced by script-scope functions (functions win over cmdlets/exes).
#   Windows: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-DependencyGate.ps1
#   macOS:   pwsh -NoProfile -File tests/Test-DependencyGate.ps1
# Exit code 0 only if every check passes. ASCII-only on purpose (see Test-PromptDelivery.ps1).

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'worker-lib.ps1')
. (Join-Path $PSScriptRoot 'config.fixture.ps1')

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$name, [bool]$ok, [string]$detail) {
    $tag = if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("[{0}] {1} :: {2}" -f $tag, $name, $detail)
    if (-not $ok) { $script:failures.Add($name) }
}

# ---- Invoke-RestMethod mock: blocker statuses keyed by issue, every call recorded ----
$script:Statuses = @{}
$script:Calls    = New-Object System.Collections.Generic.List[object]
function Invoke-RestMethod {
    param([string]$Uri, [hashtable]$Headers, [string]$Method = 'Get')
    $script:Calls.Add([pscustomobject]@{ Uri = $Uri; Method = $Method; Auth = $Headers.Authorization })
    if ($Uri -notmatch '/issue/([A-Z]+-\d+)\?fields=status$') { throw "unexpected call: $Method $Uri" }
    $s = $script:Statuses[$Matches[1]]
    if (-not $s) { throw "404 Not Found" }
    return [pscustomobject]@{ fields = [pscustomobject]@{ status = [pscustomobject]@{ name = $s[0]; statusCategory = [pscustomobject]@{ key = $s[1] } } } }
}
function New-Issue([string]$key, [string[]]$labels) {
    [pscustomobject]@{ key = $key; fields = [pscustomobject]@{ labels = $labels; summary = "s" } }
}
function Run-Gate([object[]]$issues) {
    $script:Calls.Clear()
    $out = Select-UnblockedIssue -Issues $issues -Headers @{ Authorization = 'Basic dGVzdA==' } -BaseUrl 'https://x.test' 6>&1
    $picked = @($out | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] -and $_ -isnot [string] })
    $logs   = @($out | Where-Object { $_ -is [System.Management.Automation.InformationRecord] } | ForEach-Object { "$_" })
    return @{ Picked = $(if ($picked.Count) { $picked[0].key } else { $null }); Logs = $logs }
}

$script:Statuses = @{
    'KAN-1' = @('Done', 'done')
    'KAN-2' = @('In Progress', 'indeterminate')
    'KAN-3' = @('Backlog', 'new')
    'KAN-4' = @('Closed', 'done')
}

# 1. label parsing
$b = (Get-IssueBlockers @('repo-api', 'blocked-by-KAN-12', 'blocked-by-KAN-3', 'blocked-by-kan-4', 'xblocked-by-KAN-5', 'blocked-by-KAN-6x', 'epic:foo')) -join ','
Check 'blockers: only exact ^blocked-by-(KAN-\d+)$ labels' ($b -eq 'KAN-12,KAN-3') $b
Check 'blockers: no labels -> none' (@(Get-IssueBlockers $null).Count -eq 0) ''

# 2. no blockers -> first issue, zero lookups
$r = Run-Gate @((New-Issue 'KAN-10' @('repo-api')), (New-Issue 'KAN-11' @()))
Check 'no blockers: first candidate picked'      ($r.Picked -eq 'KAN-10') "picked=$($r.Picked)"
Check 'no blockers: no blocker GETs'             ($script:Calls.Count -eq 0) "calls=$($script:Calls.Count)"

# 3. first blocked, second eligible
$r = Run-Gate @((New-Issue 'KAN-10' @('blocked-by-KAN-2')), (New-Issue 'KAN-11' @('blocked-by-KAN-1', 'blocked-by-KAN-4')))
Check 'skip blocked, pick next eligible'         ($r.Picked -eq 'KAN-11') "picked=$($r.Picked)"
Check 'skip log line format'                     ($r.Logs -contains '[worker] KAN-10 SKIP blocked-by KAN-2 (In Progress)') ($r.Logs -join ' | ')
Check 'one GET per blocker'                      ($script:Calls.Count -eq 3) "calls=$($script:Calls.Count)"
Check 'only GETs, no writes to Jira'             (@($script:Calls | Where-Object { $_.Method -ne 'Get' }).Count -eq 0) ''
Check 'blocker GET uses the passed Basic auth'   (@($script:Calls | Where-Object { $_.Auth -ne 'Basic dGVzdA==' }).Count -eq 0) ''
Check 'blocker GET url'                          ($script:Calls[0].Uri -eq 'https://x.test/rest/api/3/issue/KAN-2?fields=status') $script:Calls[0].Uri

# 4. mixed: one done + one not done -> blocked (statusCategory decides, not status name)
$r = Run-Gate @((New-Issue 'KAN-10' @('blocked-by-KAN-1', 'blocked-by-KAN-3')))
Check 'any unresolved blocker blocks'            ($null -eq $r.Picked) "picked=$($r.Picked)"
Check 'unresolved blocker logged'                ($r.Logs -contains '[worker] KAN-10 SKIP blocked-by KAN-3 (Backlog)') ($r.Logs -join ' | ')

# 5. status 'Closed' with category done counts as resolved
$r = Run-Gate @((New-Issue 'KAN-10' @('blocked-by-KAN-4')))
Check 'statusCategory done = resolved'           ($r.Picked -eq 'KAN-10') "picked=$($r.Picked)"

# 6. blocker lookup fails (404) -> treated as unresolved, not a crash
$r = Run-Gate @((New-Issue 'KAN-10' @('blocked-by-KAN-99')), (New-Issue 'KAN-11' @()))
Check 'failed blocker lookup blocks the issue'   ($r.Picked -eq 'KAN-11') "picked=$($r.Picked)"
Check 'failed lookup logged'                     (@($r.Logs | Where-Object { $_.StartsWith('[worker] KAN-10 SKIP blocked-by KAN-99 (lookup failed:') }).Count -eq 1) ($r.Logs -join ' | ')

# 7. all blocked -> $null; empty input -> $null
$r = Run-Gate @((New-Issue 'KAN-10' @('blocked-by-KAN-2')), (New-Issue 'KAN-11' @('blocked-by-KAN-3')))
Check 'all blocked -> none eligible'             ($null -eq $r.Picked) "picked=$($r.Picked) logs=$($r.Logs.Count)"
$r = Run-Gate @()
Check 'empty candidate list -> none'             ($null -eq $r.Picked) ''

# 8. another project key: its own labels count, KAN-shaped ones do not
$WorkerProjectKey = 'ABC'
$script:Statuses['ABC-2'] = @('In Progress', 'indeterminate')
$b = (Get-IssueBlockers @('blocked-by-ABC-2', 'blocked-by-KAN-2', 'blocked-by-ABCD-3', 'blocked-by-abc-4')) -join ','
Check 'project ABC: only blocked-by-ABC-<n> labels'  ($b -eq 'ABC-2') $b
$r = Run-Gate @((New-Issue 'ABC-10' @('blocked-by-ABC-2')), (New-Issue 'ABC-11' @('blocked-by-KAN-2')))
Check 'project ABC: blocked ticket skipped, KAN-shaped label ignored' ($r.Picked -eq 'ABC-11' -and $script:Calls.Count -eq 1) "picked=$($r.Picked) calls=$($script:Calls.Count)"

# ---- docker mock (docker is called through Invoke-NativeProcess, which bounds it in time) ----
function Invoke-NativeProcess {
    param([string]$FilePath, [object[]]$Arguments, [double]$TimeoutSec)
    switch ($script:DockerMode) {
        'up'      { return [pscustomobject]@{ Out = '27.3.1'; Err = ''; Code = 0 } }
        'down'    { return [pscustomobject]@{ Out = ''; Err = 'Cannot connect'; Code = 1 } }
        'missing' { return [pscustomobject]@{ Out = ''; Err = 'docker not found on PATH'; Code = 127 } }
    }
}
$script:DockerMode = 'up';      $v = Get-DockerServerVersion
Check 'docker up -> server version'              ($v -eq '27.3.1') "v=$v"
$script:DockerMode = 'down';    $v = Get-DockerServerVersion
Check 'docker daemon down -> $null'              ($null -eq $v) "v=$v"
$script:DockerMode = 'missing'; $v = Get-DockerServerVersion
Check 'docker CLI missing -> $null'              ($null -eq $v) "v=$v"

# ---- run.ps1 wiring (static: run.ps1 hard-codes HOME paths and env.ps1, so it is not executed here) ----
$src = Get-Content (Join-Path $root 'run.ps1') -Raw
$iDocker = $src.IndexOf('Get-DockerServerVersion')
$iSearch = $src.IndexOf('search/jql')
Check 'run.ps1: docker preflight before the Jira search' (($iDocker -gt 0) -and ($iDocker -lt $iSearch)) "docker@$iDocker search@$iSearch"
Check 'run.ps1: maxResults=20'                    ($src -match 'maxResults=20&') ''
Check 'run.ps1: uses Select-UnblockedIssue'       ($src -match 'Select-UnblockedIssue') ''
Check 'run.ps1: all-blocked message'              ($src -match [regex]::Escape('kolejka pusta (all blocked)')) ''

if ($failures.Count) { Write-Host "RESULT: FAILED ($($failures.Count))"; exit 1 }
Write-Host "RESULT: ALL PASSED"; exit 0
