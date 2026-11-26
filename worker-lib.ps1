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

function Get-WorkerPrompt {
    param(
        [Parameter(Mandatory = $true)][string]$PromptPath,
        [Parameter(Mandatory = $true)][string]$IssueKey,
        [Parameter(Mandatory = $true)][string]$RepoPath,
        [Parameter(Mandatory = $true)][string]$EpicNote
    )
    # -Encoding UTF8: without it PS 5.1 reads the UTF-8 file as ANSI and mangles every em-dash.
    return (Get-Content $PromptPath -Raw -Encoding UTF8) + @"

## This run (set by the dispatcher script)
Process ONLY issue $IssueKey. Skip the JQL search in step 1 - the issue is already selected.
Repository for this issue: '$RepoPath' (your current working directory). All git/build/test/PR work happens in this repository.
$EpicNote
"@
}

# Per-issue count of consecutive runs that left the issue untouched (still Backlog + claude-todo).
# State is a small JSON object { "KAN-1": 2, ... }. -NoProgress:$false removes the key (reset).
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

# Docker preflight: the worker's builds/tests need a running Docker engine. Returns the server version,
# or $null if the CLI is missing or the daemon is down (docker info exits non-zero).
function Get-DockerServerVersion {
    $ErrorActionPreference = 'Continue'
    try {
        $v = & docker info --format '{{.ServerVersion}}' 2>$null
        if ($LASTEXITCODE -eq 0 -and $v) { return ([string]($v | Select-Object -First 1)).Trim() }
    } catch {}   # docker not on PATH
    return $null
}

# Dependency gate: every label `blocked-by-KAN-n` names a blocker issue.
function Get-IssueBlockers {
    param([object[]]$Labels)
    return @($Labels | ForEach-Object { if ($_ -cmatch '^blocked-by-(KAN-\d+)$') { $Matches[1] } })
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
                $bi     = Invoke-RestMethod -Uri "$BaseUrl/rest/api/3/issue/${b}?fields=status" -Headers $Headers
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
