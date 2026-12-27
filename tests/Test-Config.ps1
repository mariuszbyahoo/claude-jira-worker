# Project configuration (config.ps1): validation, project-key helpers, prompt token, template, no
# project-specific literals in the worker. No network, no claude/gh/Jira/docker.
# Test-Unattended.ps1 runs the real run.ps1 with missing, invalid and other-project configurations.
#   macOS:   pwsh -NoProfile -File tests/Test-Config.ps1
#   Windows: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-Config.ps1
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
# Runs a block and turns an exception into a value, so one missing function does not end the suite.
function Try-Get([scriptblock]$Block) { try { & $Block } catch { "THREW: $($_.Exception.Message)" } }

$tmp = Join-Path ([IO.Path]::GetTempPath()) ("config-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

# ================================================================ 1. validation
function New-Config {
    @{
        ProjectKey        = 'ABC'
        RepoMap           = @{ 'repo-api' = '/x/api'; 'repo-web' = '/x/web' }
        DefaultRepoLabel  = 'repo-api'
        RequiredWorkflows = @{ 'repo-api' = 'API build'; 'repo-web' = 'Web build' }
        JiraTransition    = @{ Backlog = '1'; InProgress = '2'; InReview = '3'; Blocked = '4'; Done = '5' }
    }
}
function Get-ErrorFor([scriptblock]$Change) {
    $c = New-Config
    if ($Change) { $null = & $Change $c }
    return (Try-Get { Get-WorkerConfigError @c })
}
$e = Get-ErrorFor $null
Check 'valid: accepted' ($null -eq $e) "$e"
foreach ($k in 'AB', 'A1', 'MY_PROJ2') {
    $e = Get-ErrorFor { param($c) $c.ProjectKey = $k }
    Check "valid: project key '$k'" ($null -eq $e) "$e"
}
$cases = @(
    @('project key missing',              'WorkerProjectKey',               { param($c) $c.ProjectKey = $null }),
    @('project key lower case',           'WorkerProjectKey',               { param($c) $c.ProjectKey = 'abc' }),
    @('project key one letter',           'WorkerProjectKey',               { param($c) $c.ProjectKey = 'A' }),
    @('project key starts with a digit',  'WorkerProjectKey',               { param($c) $c.ProjectKey = '1AB' }),
    @('project key with a regex',         'WorkerProjectKey',               { param($c) $c.ProjectKey = 'AB.*' }),
    @('project key with JQL',             'WorkerProjectKey',               { param($c) $c.ProjectKey = 'ABC OR project = X' }),
    @('project key with a newline',       'WorkerProjectKey',               { param($c) $c.ProjectKey = "ABC`n" }),
    @('RepoMap missing',                  'RepoMap',                        { param($c) $c.RepoMap = $null }),
    @('RepoMap empty',                    'RepoMap',                        { param($c) $c.RepoMap = @{} }),
    @('RepoMap not a hashtable',          'RepoMap',                        { param($c) $c.RepoMap = '/x/api' }),
    @('DefaultRepoLabel missing',         'DefaultRepoLabel',               { param($c) $c.DefaultRepoLabel = $null }),
    @('DefaultRepoLabel not in RepoMap',  'DefaultRepoLabel.*repo-other',   { param($c) $c.DefaultRepoLabel = 'repo-other' }),
    @('RequiredWorkflows missing',        'RequiredWorkflows',              { param($c) $c.RequiredWorkflows = $null }),
    @('RequiredWorkflows lacks a repo',   'RequiredWorkflows.*repo-web',    { param($c) $c.RequiredWorkflows.Remove('repo-web') }),
    @('RequiredWorkflows entry empty',    'RequiredWorkflows.*repo-web',    { param($c) $c.RequiredWorkflows['repo-web'] = ' ' }),
    @('JiraTransition missing',           'JiraTransition',                 { param($c) $c.JiraTransition = $null }),
    @('JiraTransition with an extra key', 'JiraTransition.*Testing',        { param($c) $c.JiraTransition['Testing'] = '9' })
)
foreach ($name in 'Backlog', 'InProgress', 'InReview', 'Blocked', 'Done') {
    $cases += , @("JiraTransition lacks $name", "JiraTransition.*$name", [scriptblock]::Create("param(`$c) `$c.JiraTransition.Remove('$name')"))
    $cases += , @("JiraTransition $name empty", "JiraTransition.*$name", [scriptblock]::Create("param(`$c) `$c.JiraTransition['$name'] = ''"))
}
foreach ($c in $cases) {
    $e = Get-ErrorFor $c[2]
    Check "invalid: $($c[0])" ($e -is [string] -and $e -notlike 'THREW:*' -and $e -match $c[1]) "$e"
}

# ================================================================ 2. one JQL helper, one key-pattern helper
$WorkerProjectKey = 'ABC'
$j = Try-Get { Get-WorkerJql 'labels = claude-todo AND status = Backlog' }
Check 'jql: project from the configuration, URL-escaped' ($j -eq [uri]::EscapeDataString('project = ABC AND labels = claude-todo AND status = Backlog')) "$j"
$p = Try-Get { Get-IssueKeyPattern }
Check 'pattern: matches an ABC key only' ('ABC-12' -cmatch "^$p$" -and 'KAN-12' -cnotmatch "^$p$" -and 'abc-12' -cnotmatch "^$p$" -and 'ABCD-1' -cnotmatch "^$p$") "$p"
$WorkerProjectKey = 'A.C'
$p = Try-Get { Get-IssueKeyPattern }
Check 'pattern: the key is regex-escaped' ('A.C-1' -cmatch "^$p$" -and 'ABC-1' -cnotmatch "^$p$") "$p"
$WorkerProjectKey = $null
$p = Try-Get { Get-IssueKeyPattern }
Check 'pattern: no project key -> throws, never matches everything' ("$p" -like 'THREW:*WorkerProjectKey*') "$p"

# ================================================================ 3. files that do not count as dirt
$WorkerIgnoredDirt = @('ignored-media.bin')
Check 'dirt: a listed file is ignored, others count' (@(Get-DirtyEntries "?? ignored-media.bin`n M a.cs").Count -eq 1)
foreach ($none in @(@(, @()), @(, $null))) {
    $WorkerIgnoredDirt = $none[0]
    $n = @(Get-DirtyEntries "?? new.txt`n M a.cs").Count
    Check 'dirt: with nothing ignored every entry counts' ($n -eq 2) "entries=$n"
}

# ================================================================ 4. prompt token
$WorkerProjectKey = 'ABC'
$template = Join-Path $tmp 'prompt.md'
[IO.File]::WriteAllText($template, 'Key {{PROJECT_KEY}}, JQL project = {{PROJECT_KEY}}.', $WorkerUtf8)
$t = Try-Get { Get-WorkerPrompt -PromptPath $template -IssueKey 'ABC-1' -RepoPath '/x' -EpicNote 'none' }
Check 'prompt: every token replaced' ($t.StartsWith('Key ABC, JQL project = ABC.')) $t.Substring(0, [Math]::Min(60, $t.Length))
[IO.File]::WriteAllText($template, 'Key {{PROJECT_KEY}}, {{OTHER_TOKEN}}.', $WorkerUtf8)
$t = Try-Get { Get-WorkerPrompt -PromptPath $template -IssueKey 'ABC-1' -RepoPath '/x' -EpicNote 'none' }
Check 'prompt: a leftover token throws and is named' ($t -like 'THREW:*{{OTHER_TOKEN}}*') $t
$WorkerProjectKey = $null
[IO.File]::WriteAllText($template, 'Key {{PROJECT_KEY}}.', $WorkerUtf8)
$t = Try-Get { Get-WorkerPrompt -PromptPath $template -IssueKey 'ABC-1' -RepoPath '/x' -EpicNote 'none' }
Check 'prompt: no project key -> throws' ($t -like 'THREW:*{{PROJECT_KEY}}*') $t
$WorkerProjectKey = 'ABC'
$t = Try-Get { Get-WorkerPrompt -PromptPath (Join-Path $root 'dispatcher-prompt.md') -IssueKey 'ABC-1' -RepoPath '/x' -EpicNote 'none' }
Check 'prompt: the shipped prompt names the configured project' ($t -cmatch 'project key `ABC`' -and $t -cmatch 'project = ABC AND labels = claude-todo' -and $t -notmatch '\{\{')

# ================================================================ 5. nothing project-specific in the worker
foreach ($f in 'run.ps1', 'worker-flow.ps1', 'worker-lib.ps1', 'dispatcher-prompt.md', 'config.ps1.example') {
    $path = Join-Path $root $f
    $text = if (Test-Path $path) { Get-Content $path -Raw -Encoding UTF8 } else { $null }
    foreach ($literal in 'KAN', 'CreativeCookies', 'lustworld', 'E:\dev', 'MyHub', 'myhub', 'gource') {
        Check "literals: no '$literal' in $f" ($text -and -not $text.Contains($literal))
    }
}

# ================================================================ 6. load order (static; Test-Unattended.ps1 runs it)
$src = Get-Content (Join-Path $root 'run.ps1') -Raw
$iConfig = $src.IndexOf('. $configPath')
$iCheck  = $src.IndexOf('Get-WorkerConfigError')
Check 'run.ps1: libraries, then config.ps1, then its validation' ($iConfig -gt $src.IndexOf('"worker-flow.ps1"') -and $iCheck -gt $iConfig)
Check 'run.ps1: validated before env.ps1, docker, Jira and gh' ($iCheck -gt 0 -and $iCheck -lt $src.IndexOf('"env.ps1"') -and $iCheck -lt $src.IndexOf('Get-DockerServerVersion') -and $iCheck -lt $src.IndexOf('Initialize-WorkerJira') -and $iCheck -lt $src.IndexOf('Get-WorkerOpenPrs'))
foreach ($f in 'worker-lib.ps1', 'worker-flow.ps1') {
    $set = @([regex]::Matches((Get-Content (Join-Path $root $f) -Raw), '(?m)^\s*\$(script:)?(WorkerProjectKey|RepoMap|DefaultRepoLabel|RequiredWorkflows|JiraTransition|WorkerIgnoredDirt)\s*=') | ForEach-Object { $_.Value.Trim() })
    Check "${f}: no default that could overwrite the configuration" ($set.Count -eq 0) ($set -join ' ')
}

# ================================================================ 7. config.ps1.example, .gitignore, install.sh
$example = Join-Path $root 'config.ps1.example'
if (Test-Path $example) {
    $copy = Join-Path $tmp 'example.ps1'
    Copy-Item $example $copy
    $bytes = [IO.File]::ReadAllBytes($example)
    Check 'example: ASCII-only (PowerShell 5.1)' (@($bytes | Where-Object { $_ -gt 127 }).Count -eq 0)
    $WorkerProjectKey = $RepoMap = $DefaultRepoLabel = $RequiredWorkflows = $JiraTransition = $WorkerIgnoredDirt = $null
    . $copy
    $c = @{ ProjectKey = $WorkerProjectKey; RepoMap = $RepoMap; DefaultRepoLabel = $DefaultRepoLabel; RequiredWorkflows = $RequiredWorkflows; JiraTransition = $JiraTransition }
    Check 'example: project key ABC, two repositories, nothing ignored' ($WorkerProjectKey -ceq 'ABC' -and $RepoMap.Keys.Count -eq 2 -and $null -ne $WorkerIgnoredDirt -and @($WorkerIgnoredDirt).Count -eq 0)
    $e = Try-Get { Get-WorkerConfigError @c }
    Check 'example: refused until the transition ids are filled in' ($e -match 'JiraTransition' -and $e -notlike 'THREW:*') "$e"
    foreach ($k in @($JiraTransition.Keys)) { $JiraTransition[$k] = '1' }
    $e = Try-Get { Get-WorkerConfigError @c }
    Check 'example: valid once they are' ($null -eq $e) "$e"
} else { Check 'example: config.ps1.example exists' $false }
Check '.gitignore: config.ps1 is never committed' (@(Get-Content (Join-Path $root '.gitignore')) -contains 'config.ps1')

if ($IsMacOS) {
    # The real install.sh in a temporary HOME. It never loads the job; plutil only checks the file.
    $h = Join-Path $tmp 'home'
    $node = Join-Path $h '.nvm/versions/node/v20.0.0/bin'
    New-Item -ItemType Directory -Force -Path $node | Out-Null
    [IO.File]::WriteAllText((Join-Path $node 'node'), "#!/bin/sh`n", $WorkerUtf8)
    & chmod +x (Join-Path $node 'node')
    $savedHome = $env:HOME
    try {
        $env:HOME = $h
        $first = Invoke-NativeProcess -FilePath 'bash' -Arguments @((Join-Path $root 'install.sh'))
        $w = Join-Path $h '.claude-worker'
        $made = Test-Path (Join-Path $w 'config.ps1')
        [IO.File]::WriteAllText((Join-Path $w 'config.ps1'), '# mine', $WorkerUtf8)
        $second = Invoke-NativeProcess -FilePath 'bash' -Arguments @((Join-Path $root 'install.sh'))
    } finally { $env:HOME = $savedHome }
    Check 'install: template copied, config.ps1 not created, reported missing' ($first.Code -eq 0 -and (Test-Path (Join-Path $w 'config.ps1.example')) -and -not $made -and $first.Out -match 'Missing: \S*config\.ps1 ') "$($first.Out) $($first.Err)"
    Check 'install: an existing config.ps1 is kept and not reported' ($second.Code -eq 0 -and (Get-Content (Join-Path $w 'config.ps1') -Raw) -eq '# mine' -and $second.Out -notmatch 'Missing: \S*config\.ps1 ') "$($second.Out) $($second.Err)"
}

Remove-Item -Recurse -Force $tmp
Write-Host ""
if ($failures.Count) { Write-Host "FAILED: $($failures.Count) -> $($failures -join '; ')"; exit 1 }
Write-Host "ALL PASS"
exit 0
