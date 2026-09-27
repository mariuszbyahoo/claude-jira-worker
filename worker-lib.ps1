# worker-lib.ps1 - helpers shared by run.ps1 and tests\Test-PromptDelivery.ps1.
# Keep this file ASCII-only: PowerShell 5.1 decodes a BOM-less .ps1 as the ANSI codepage.

$WorkerUtf8 = New-Object System.Text.UTF8Encoding $false

# The prompt is handed to claude on STDIN, never as an argv parameter. Windows argv parsing
# (CommandLineToArgvW) toggles quoting on every embedded double quote, so the first space seen in the
# unquoted state ends the argument and the rest of the prompt is silently dropped. stdin is not parsed.
# PS 5.1 defaults would still corrupt it: $OutputEncoding (bytes written to a native process) is ASCII,
# and [Console]::OutputEncoding (decoding claude's stream-json back) is the OEM codepage. Both -> UTF-8.
# Sets the variables in the CALLER's scope so the script that calls this gets them.
function Set-WorkerUtf8 {
    Set-Variable -Name OutputEncoding -Value $WorkerUtf8 -Scope 1
    try { [Console]::OutputEncoding = $WorkerUtf8 } catch {}   # no console attached: nothing to render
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
