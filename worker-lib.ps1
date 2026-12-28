# worker-lib.ps1 - helpers shared by run.ps1 and tests\Test-PromptDelivery.ps1.
# Keep this file ASCII-only: PowerShell 5.1 decodes a BOM-less .ps1 as the ANSI codepage.

$WorkerUtf8 = New-Object System.Text.UTF8Encoding $false

# Platform flag. $IsWindows only exists from PowerShell 6 on; on Windows PowerShell 5.1 it is $null,
# so a bare `if ($IsWindows)` would take the non-Windows branch there. Desktop edition == Windows.
$WorkerIsWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or [bool]$IsWindows

# The prompt is handed to claude on STDIN, never as an argv parameter. Windows argv parsing
# (CommandLineToArgvW) toggles quoting on every embedded double quote, so the first space seen in the
# unquoted state ends the argument and the rest of the prompt is silently dropped. stdin is not parsed.
# PS 5.1 defaults would still corrupt it: $OutputEncoding (bytes written to a native process) is ASCII,
# and [Console]::OutputEncoding (decoding claude's stream-json back) is the OEM codepage. Both -> UTF-8.
# Both are Windows-only problems: pwsh on macOS/Linux already defaults to UTF-8 without BOM.
# Sets the variables in the CALLER's scope so the script that calls this gets them.
function Set-WorkerUtf8 {
    if ($WorkerIsWindows) {
        Set-Variable -Name OutputEncoding -Value $WorkerUtf8 -Scope 1
        try { [Console]::OutputEncoding = $WorkerUtf8 } catch {}   # no console attached: nothing to render
    }
    if ($PSVersionTable.PSVersion -ge [version]'7.3') {
        # belt-and-braces only; the stdin pipe is what makes delivery correct on 5.1 too
        Set-Variable -Name PSNativeCommandArgumentPassing -Value 'Standard' -Scope 1
    }
}

# {{PROJECT_KEY}} in the prompt file becomes the configured key. Throws if any {{TOKEN}} is left, so claude
# is never started with a half-filled prompt.
function Get-WorkerPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$PromptPath,
        [Parameter(Mandatory = $true)][string]$IssueKey,
        [Parameter(Mandatory = $true)][string]$RepoPath,
        [Parameter(Mandatory = $true)][string]$EpicNote
    )
    # -Encoding UTF8: without it PS 5.1 reads the UTF-8 file as ANSI and mangles every em-dash.
    $text = Get-Content $PromptPath -Raw -Encoding UTF8
    if ($WorkerProjectKey) { $text = $text.Replace('{{PROJECT_KEY}}', $WorkerProjectKey) }
    if ($text -match '\{\{[^{}\r\n]*\}\}') { throw "unsubstituted token $($Matches[0]) in $PromptPath" }
    return $text + @"

## This run (set by the dispatcher script)
Process ONLY issue $IssueKey. Skip the JQL search in step 1 - the issue is already selected.
Repository for this issue: '$RepoPath' (your current working directory). All git/build/test/PR work happens in this repository.
$EpicNote
"@
}

# ---------------------------------------------------------------------------------------------------
# Project configuration (config.ps1, loaded by run.ps1)

# $null for a usable configuration, otherwise the first problem found. The workflow entry has to be
# non-empty because an empty name would accept any green check as the required one.
function Get-WorkerConfigError {
    param([object]$ProjectKey, [object]$RepoMap, [object]$DefaultRepoLabel, [object]$RequiredWorkflows, [object]$JiraTransition)
    if ("$ProjectKey" -cnotmatch '^[A-Z][A-Z0-9_]+\z') { return "WorkerProjectKey '$ProjectKey' is not a Jira project key (capital letters, digits, _)" }
    if ($RepoMap -isnot [hashtable] -or $RepoMap.Keys.Count -eq 0) { return 'RepoMap must be a hashtable with at least one repository' }
    if (-not $RepoMap.ContainsKey("$DefaultRepoLabel")) { return "DefaultRepoLabel '$DefaultRepoLabel' is not a RepoMap key" }
    if ($RequiredWorkflows -isnot [hashtable]) { return 'RequiredWorkflows must be a hashtable' }
    foreach ($label in ($RepoMap.Keys | Sort-Object)) {
        if (-not "$($RequiredWorkflows[$label])".Trim()) { return "RequiredWorkflows has no entry for '$label'" }
    }
    if ($JiraTransition -isnot [hashtable]) { return 'JiraTransition must be a hashtable' }
    $names = @('Backlog', 'InProgress', 'InReview', 'Blocked', 'Done')
    foreach ($name in $names) {
        if (-not "$($JiraTransition[$name])".Trim()) { return "JiraTransition.$name is missing or empty" }
    }
    foreach ($name in $JiraTransition.Keys) {
        if ($names -notcontains $name) { return "JiraTransition has an unknown entry '$name'" }
    }
    return $null
}

# URL-escaped JQL limited to the configured project. The only place that names the project in a query.
function Get-WorkerJql([Parameter(Mandatory = $true)][string]$Condition) {
    return [uri]::EscapeDataString("project = $WorkerProjectKey AND $Condition")
}

# Regex for an issue key of the configured project, without anchors. The only source of such a pattern.
function Get-IssueKeyPattern {
    if (-not $WorkerProjectKey) { throw 'WorkerProjectKey is not set' }
    return [regex]::Escape($WorkerProjectKey) + '-\d+'
}

# The elements of a JSON array, one by one. PowerShell 5.1 emits the whole array as one object, so
# @($json | ConvertFrom-Json) would hold a single element there.
function ConvertFrom-JsonList([string]$Json) {
    $value = $Json | ConvertFrom-Json
    foreach ($item in $value) { $item }
}

# Per-issue count of consecutive runs that left the issue untouched (still Backlog + claude-todo).
# State is a small JSON object { "ABC-1": 2, ... }. -NoProgress:$false removes the key (reset).
# Returns the issue's count after the update.
function Update-NoProgressCount {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)][string]$IssueKey,
        [Parameter(Mandatory = $true)][bool]$NoProgress
    )
    $state = @{}
    if (Test-Path $StatePath) {
        try {
            $obj = Get-Content $StatePath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($obj) { $obj.PSObject.Properties | ForEach-Object { $state[$_.Name] = [int]$_.Value } }
        } catch {}   # corrupt state = start over; worst case the guard fires 2 runs later
    }
    if ($NoProgress) { $state[$IssueKey] = 1 + [int]$state[$IssueKey] } else { $state.Remove($IssueKey) }
    Set-Content -Path $StatePath -Value ($state | ConvertTo-Json -Compress) -Encoding UTF8
    return [int]$state[$IssueKey]
}

# ---------------------------------------------------------------------------------------------------
# Native processes with a hard timeout. Every git, gh, docker and claude call goes through this, so no
# child can stall the worker forever.

# Quoting for Windows PowerShell 5.1, whose ProcessStartInfo has no ArgumentList.
function ConvertTo-NativeArgument([string]$Value) {
    if ($Value -ne '' -and $Value -notmatch '[\s"]') { return $Value }
    $v = [regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $v = [regex]::Replace($v, '(\\+)$', '$1$1')
    return '"' + $v + '"'
}

# Kills the process and every descendant.
function Stop-ProcessTree($Process) {
    try {
        if ($Process.GetType().GetMethod('Kill', [type[]]@([bool]))) { $Process.Kill($true) }
        else { & taskkill /PID $Process.Id /T /F | Out-Null }
    } catch {}   # already gone
    try { $null = $Process.WaitForExit(10000) } catch {}
}

# Runs a program in the current location. $InputText is written to stdin as UTF-8, $OnLine is called for
# each stdout line as it arrives. Returns { Out; Err; Code; TimedOut }; on timeout the whole process tree
# is killed and Code is 124. Never throws for a failing program.
function Invoke-NativeProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [object[]]$Arguments = @(),
        [double]$TimeoutSec = 120,
        [string]$InputText,
        [scriptblock]$OnLine
    )
    $cmd = Get-Command -Name $FilePath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $cmd) { return [pscustomobject]@{ Out = ''; Err = "$FilePath not found on PATH"; Code = 127; TimedOut = $false } }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $cmd.Source
    $psi.WorkingDirectory = (Get-Location).ProviderPath
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $WorkerUtf8
    $psi.StandardErrorEncoding = $WorkerUtf8
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'   # a credential prompt would hang
    $list = @(foreach ($a in $Arguments) { foreach ($x in @($a)) { [string]$x } })
    if ($psi.PSObject.Properties['ArgumentList']) { foreach ($x in $list) { $psi.ArgumentList.Add($x) } }
    else { $psi.Arguments = (@($list | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' ') }

    $proc = [System.Diagnostics.Process]::Start($psi)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $errTask = $proc.StandardError.ReadToEndAsync()
    try {
        if ($InputText) {
            $bytes = $WorkerUtf8.GetBytes($InputText)
            $null = $proc.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length).Wait(30000)
        }
        $proc.StandardInput.Close()
    } catch {}   # the child exited without reading stdin

    $out = New-Object System.Collections.Generic.List[string]
    $timedOut = $false
    $exitedAt = $null
    $lineTask = $proc.StandardOutput.ReadLineAsync()
    while ($true) {
        if ($lineTask.Wait(100)) {
            $text = $lineTask.Result
            if ($null -eq $text) { break }
            $out.Add($text)
            if ($OnLine) { $null = & $OnLine $text }
            $lineTask = $proc.StandardOutput.ReadLineAsync()
        } elseif ($proc.HasExited) {
            # A grandchild can keep the pipe open after the program ended; do not wait for it forever.
            if (-not $exitedAt) { $exitedAt = Get-Date } elseif (((Get-Date) - $exitedAt).TotalSeconds -ge 10) { break }
        }
        if ((Get-Date) -ge $deadline) { $timedOut = $true; break }
    }
    if (-not $timedOut) {
        $left = [int][Math]::Max(0, ($deadline - (Get-Date)).TotalMilliseconds)
        if (-not $proc.WaitForExit($left)) { $timedOut = $true }
    }
    if ($timedOut) { Stop-ProcessTree $proc }
    $err = ''
    if ($errTask.Wait(5000)) { $err = [string]$errTask.Result }
    $code = if ($timedOut) { 124 } else { $proc.ExitCode }
    if ($timedOut) { $err = "$FilePath timed out after $TimeoutSec s. $err" }
    $proc.Dispose()
    return [pscustomobject]@{ Out = ($out -join "`n"); Err = $err.TrimEnd(); Code = $code; TimedOut = $timedOut }
}

# Invoke-RestMethod has no timeout by default. PowerShell 7.4+ needs a second parameter for a response
# that stalls after it started.
function Get-HttpTimeoutParams([int]$Seconds = 30) {
    $p = @{ TimeoutSec = $Seconds }
    $c = Get-Command Invoke-RestMethod -ErrorAction SilentlyContinue
    if ($c.Parameters -and $c.Parameters.ContainsKey('OperationTimeoutSeconds')) { $p.OperationTimeoutSeconds = $Seconds }
    return $p
}

# ---------------------------------------------------------------------------------------------------
# Per-run settings

function Get-RunTimeoutMinutes([string]$Value, [double]$Default = 60) {
    $n = 0.0
    $ok = [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$n)
    if ($ok -and $n -gt 0) { return $n }
    return $Default
}

# `model-opus` / `model-sonnet` override the default (ANTHROPIC_MODEL) for one ticket. Both at once is a
# mistake on the ticket: the default is used.
function Get-TicketModel {
    param([object[]]$Labels, [string]$Default)
    $opus = @($Labels) -contains 'model-opus'
    $sonnet = @($Labels) -contains 'model-sonnet'
    if ($opus -and -not $sonnet) { return 'opus' }
    if ($sonnet -and -not $opus) { return 'sonnet' }
    return "$Default".Trim()
}

# ---------------------------------------------------------------------------------------------------
# Plan usage limit

# Time zone for an IANA name such as Europe/Warsaw. .NET Framework (PowerShell 5.1) only knows the Windows
# names, so there the ICU library of Windows translates it first. Throws for an unknown zone.
function Get-TimeZoneByName([string]$Name) {
    try { return [TimeZoneInfo]::FindSystemTimeZoneById($Name) }
    catch { if ($PSVersionTable.PSEdition -ne 'Desktop') { throw } }
    if (-not ('ClaudeJiraWorker.Icu' -as [type])) {
        Add-Type -Namespace ClaudeJiraWorker -Name Icu -MemberDefinition @'
[DllImport("icu.dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
public static extern int ucal_getWindowsTimeZoneID(string id, int len, System.Text.StringBuilder winId, int capacity, out int status);
'@
    }
    $winId = New-Object System.Text.StringBuilder 128
    $status = 0
    $null = [ClaudeJiraWorker.Icu]::ucal_getWindowsTimeZoneID($Name, $Name.Length, $winId, $winId.Capacity, [ref]$status)
    return [TimeZoneInfo]::FindSystemTimeZoneById($winId.ToString())
}

# "resets 5pm (Europe/Warsaw)" or "resets Dec 29, 5pm (Europe/Warsaw)" -> DateTimeOffset, else $null.
function Get-ResetTimeFromText {
    param([string]$Text, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $rx = '(?i)resets\s+(?:(?<mon>[a-z]{3})\s+(?<day>\d{1,2}),?\s+(?:at\s+)?)?(?<h>\d{1,2})(?::(?<m>\d{2}))?\s*(?<ap>am|pm)\s*\((?<tz>[^)]+)\)'
    if ($Text -notmatch $rx) { return $null }
    $g = $Matches
    try {
        $tz = Get-TimeZoneByName $g['tz']
        $hour = [int]$g['h'] % 12
        if ($g['ap'] -eq 'pm') { $hour += 12 }
        $today = [TimeZoneInfo]::ConvertTime($Now, $tz)
        if ($g['mon']) {
            $month = [datetime]::ParseExact($g['mon'], 'MMM', [Globalization.CultureInfo]::InvariantCulture).Month
            $local = New-Object DateTime($today.Year, $month, [int]$g['day'], $hour, [int]$g['m'], 0)
        } else {
            $local = $today.Date.AddHours($hour).AddMinutes([int]$g['m'])
        }
        $utc = [DateTimeOffset][TimeZoneInfo]::ConvertTimeToUtc([DateTime]::SpecifyKind($local, 'Unspecified'), $tz)
        if (-not $g['mon'] -and $utc -le $Now) { $utc = $utc.AddDays(1) }
        if ($g['mon'] -and $utc -lt $Now.AddDays(-1)) { $utc = $utc.AddYears(1) }
        return $utc
    } catch { return $null }   # unknown time zone or impossible date
}

# $null unless a run failed because the plan's limit is reached. Otherwise { Until; Source; Message }.
# $ResultEvent is the stream-json `result` event, $RateLimit the last `rate_limit_event.rate_limit_info`.
function Get-UsageLimit {
    param([object]$ResultEvent, [object]$RateLimit, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [int]$FallbackMinutes = 60)
    if ($ResultEvent -and $ResultEvent.subtype -eq 'success' -and $ResultEvent.is_error -ne $true) { return $null }
    $rejected = [bool]($RateLimit -and $RateLimit.status -eq 'rejected')
    $text = if ($ResultEvent) { [string]$ResultEvent.result } else { '' }
    $said = [bool]($ResultEvent -and $ResultEvent.is_error -eq $true -and
        ("$($ResultEvent.api_error_status)" -eq '429' -or $text -match '(?i)(hit your [^\r\n]{0,40}limit|usage limit reached|out of extra usage)'))
    if (-not ($rejected -or $said)) { return $null }

    $until = $null
    if ($rejected -and $RateLimit.resetsAt) { $until = [DateTimeOffset]::FromUnixTimeSeconds([long]$RateLimit.resetsAt) }
    if (-not $until -and $text -match '(?i)usage limit reached\|(\d{9,11})') { $until = [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]) }
    if (-not $until) { $until = Get-ResetTimeFromText -Text $text -Now $Now }
    $source = 'reset time given by the CLI'
    # A time in the past, or further off than a weekly window, is not usable.
    if (-not $until -or $until -le $Now -or $until -gt $Now.AddDays(8)) {
        $until = $Now.AddMinutes($FallbackMinutes)
        $source = "no usable reset time, waiting $FallbackMinutes min"
    }
    $message = if ($text) { $text } else { "rate limit rejected ($($RateLimit.rateLimitType))" }
    return [pscustomobject]@{ Until = $until; Source = $source; Message = $message }
}

function Set-UsagePause {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][DateTimeOffset]$Until)
    Set-Content -Path $Path -Value (@{ until = $Until.ToUnixTimeSeconds() } | ConvertTo-Json -Compress) -Encoding UTF8
}

# $null when there is no pause. Otherwise { Until; Active }; an expired pause file is removed.
function Get-UsagePause {
    param([Parameter(Mandatory = $true)][string]$Path, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    if (-not (Test-Path $Path)) { return $null }
    try { $until = [DateTimeOffset]::FromUnixTimeSeconds([long](Get-Content $Path -Raw | ConvertFrom-Json).until) }
    catch { Remove-Item $Path -Force; return $null }
    $active = $until -gt $Now
    if (-not $active) { Remove-Item $Path -Force }
    return [pscustomobject]@{ Until = $until; Active = $active }
}

# ---------------------------------------------------------------------------------------------------
# Merge gate: what the implementation run reported, pinned to the PR head it left behind.

# The last lines the dispatcher prompt asks for: LOCAL_TESTS: GREEN|RED, API_CONTRACT: UNCHANGED|CHANGED.
function Get-RunReport([string]$Text) {
    $tests = $null
    $api = $null
    if ($Text -match '(?m)^[\s*`]*LOCAL_TESTS:\s*GREEN[\s*`.]*\r?$') { $tests = 'GREEN' }
    if ($Text -match '(?m)^[\s*`]*LOCAL_TESTS:\s*RED\b') { $tests = 'RED' }
    if ($Text -match '(?m)^[\s*`]*API_CONTRACT:\s*(UNCHANGED|CHANGED)[\s*`.]*\r?$') { $api = $Matches[1].ToUpperInvariant() }
    return [pscustomobject]@{ Tests = $tests; Api = $api }
}

function Read-MergeGates([string]$Path) {
    $state = @{}
    if (Test-Path $Path) {
        try {
            $obj = Get-Content $Path -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($obj) { $obj.PSObject.Properties | ForEach-Object { $state[$_.Name] = $_.Value } }
        } catch {}   # corrupt state = nothing is confirmed, so nothing is merged
    }
    return $state
}

# Records that the run left local tests green on $Sha. Without -Sha the record is removed.
function Set-MergeGate {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$IssueKey, [string]$Sha, [string]$Api)
    $state = Read-MergeGates $Path
    if ($Sha) { $state[$IssueKey] = @{ sha = $Sha; api = $Api } } else { $state.Remove($IssueKey) }
    Set-Content -Path $Path -Value ($state | ConvertTo-Json -Compress) -Encoding UTF8
}

function Get-MergeGate {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$IssueKey)
    return (Read-MergeGates $Path)[$IssueKey]
}

# Docker preflight: the worker's builds/tests need a running Docker engine. Returns the server version,
# or $null if the CLI is missing or the daemon is down (docker info exits non-zero).
function Get-DockerServerVersion {
    $r = Invoke-NativeProcess -FilePath 'docker' -Arguments @('info', '--format', '{{.ServerVersion}}') -TimeoutSec 60
    if ($r.Code -eq 0 -and $r.Out.Trim()) { return ($r.Out.Trim() -split "`n")[0].Trim() }
    return $null
}

# Dependency gate: every label `blocked-by-<KEY>-n` names a blocker issue.
function Get-IssueBlockers {
    param([object[]]$Labels)
    $pattern = '^blocked-by-(' + (Get-IssueKeyPattern) + ')$'
    return @($Labels | ForEach-Object { if ($_ -cmatch $pattern) { $Matches[1] } })
}

# Returns the first issue (in the given order) whose blockers all have statusCategory.key == 'done',
# or $null if every issue is blocked. One GET per blocker; a failed lookup counts as unresolved.
# Skipped issues are only logged - never relabelled or ejected.
function Select-UnblockedIssue {
    param(
        [object[]]$Issues,
        [Parameter(Mandatory = $true)][hashtable]$Headers,
        [Parameter(Mandatory = $true)][string]$BaseUrl
    )
    foreach ($issue in $Issues) {
        $blocked = $false
        foreach ($b in (Get-IssueBlockers $issue.fields.labels)) {
            try {
                $limit  = Get-HttpTimeoutParams
                $bi     = Invoke-RestMethod -Uri "$BaseUrl/rest/api/3/issue/${b}?fields=status" -Headers $Headers @limit
                $done   = $bi.fields.status.statusCategory.key -eq 'done'
                $status = $bi.fields.status.name
            } catch {
                $done   = $false
                $status = "lookup failed: $($_.Exception.Message)"
            }
            if (-not $done) {
                Write-Host "[worker] $($issue.key) SKIP blocked-by $b ($status)" -ForegroundColor DarkYellow
                $blocked = $true
            }
        }
        if (-not $blocked) { return $issue }
    }
    return $null
}

# Single-instance lock, same code on Windows and macOS: an exclusive (FileShare None) handle on a lock
# file, held for the whole run. A second opener gets an IOException -> $null, and the caller exits 0.
# The OS drops the lock when the process dies, so a crashed run never leaves a stale lock behind.
# Release with $lock.Dispose(). The file itself is left in place on purpose (deleting it races).
function Enter-WorkerLock {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        return [IO.File]::Open($Path, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } catch [System.IO.IOException] {
        return $null
    }
}

# Classifies the end of a headless `claude -p --output-format stream-json` run. Returns $null for a
# normal finish, otherwise a short reason. A run is FAILED when there is no final `result` event, or it
# has is_error=true, or its subtype is not 'success' (error_max_turns, error_during_execution, ...), or
# it stopped for a reason other than end_turn (max_tokens, refusal, ...), or its terminal_reason is not
# 'completed', or claude exited non-zero. Field values checked against claude 2.1.331 stream-json.
function Get-RunFailureReason {
    param(
        [object]$ResultEvent,
        [int]$ExitCode = 0
    )
    if (-not $ResultEvent) { return "no final result event in the stream (claude exit code $ExitCode)" }
    $why = @()
    if ($ResultEvent.is_error -eq $true) { $why += "is_error=true" }
    if ($ResultEvent.subtype -ne 'success') { $why += "subtype=$($ResultEvent.subtype)" }
    if ($ResultEvent.stop_reason -and $ResultEvent.stop_reason -ne 'end_turn') { $why += "stop_reason=$($ResultEvent.stop_reason)" }
    if ($ResultEvent.terminal_reason -and $ResultEvent.terminal_reason -ne 'completed') { $why += "terminal_reason=$($ResultEvent.terminal_reason)" }
    if ($ExitCode -ne 0) { $why += "exit code $ExitCode" }
    if ($why.Count) { return ($why -join ", ") }
    return $null
}

# Log housekeeping (run.ps1 calls it on macOS only, where launchd appends to its stdout/stderr files
# forever). Each named log over -MaxBytes is renamed to <name>.1, replacing the previous .1; run-*.jsonl
# and run-*.err older than -MaxAgeDays are deleted. A rotated launchd log is still written by the current
# run (open handle follows the rename); the next tick starts a fresh file. Never throws.
function Invoke-WorkerLogRotation {
    param(
        [Parameter(Mandatory = $true)][string]$LogDir,
        [long]$MaxBytes = 5MB,
        [int]$MaxAgeDays = 14,
        [string[]]$Names = @('launchd.out.log', 'launchd.err.log', 'summary.log')
    )
    foreach ($n in $Names) {
        try {
            $f = Join-Path $LogDir $n
            if ((Test-Path $f) -and (Get-Item $f).Length -gt $MaxBytes) { Move-Item -Path $f -Destination "$f.1" -Force }
        } catch { Write-Host "[worker] LOG_ROTATE_FAILED ${n}: $($_.Exception.Message)" }
    }
    try {
        $cutoff = (Get-Date).AddDays(-$MaxAgeDays)
        Get-ChildItem -Path $LogDir -File -ErrorAction SilentlyContinue |
            Where-Object { ($_.Name -like 'run-*.jsonl' -or $_.Name -like 'run-*.err') -and $_.LastWriteTime -lt $cutoff } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    } catch { Write-Host "[worker] LOG_PRUNE_FAILED: $($_.Exception.Message)" }
}
