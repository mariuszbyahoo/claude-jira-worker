# Proves the worker prompt reaches a native child process intact - WITHOUT calling the Claude API.
# The built prompt is delivered to a tiny compiled receiver (standing in for claude.exe) that reports
# the length / SHA-256 of what it got. The OLD delivery (argv) must fail; the NEW one (stdin) must pass.
#   powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-PromptDelivery.ps1
#   pwsh -NoProfile -File tests\Test-PromptDelivery.ps1
# Windows-only: it tests Windows argv parsing (CommandLineToArgvW) and compiles its receiver with the C#
# compiler of the .NET Framework. Skipped elsewhere.
# Exit code 0 only if old-fails AND new-passes AND the no-progress counter behaves.
# ASCII-only on purpose (PS 5.1 reads BOM-less .ps1 as ANSI): non-ASCII test chars are built from code points.

$ErrorActionPreference = 'Stop'
if (-not (($PSVersionTable.PSEdition -eq 'Desktop') -or $IsWindows)) {
    Write-Host "SKIPPED: Test-PromptDelivery.ps1 is Windows-only (Windows argv parsing, receiver compiled with the .NET Framework); nothing to test on this OS."
    exit 0
}
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $root 'worker-lib.ps1')
. (Join-Path $PSScriptRoot 'config.fixture.ps1')

$EmDash = [string][char]0x2014
$PlL    = [string][char]0x0142                       # l-stroke
$PlRepo = 'C:\repos\Za' + [char]0x017C + [char]0x00F3 + $PlL + [char]0x0107 + '-test'   # "Zazolc" with diacritics

$failures = New-Object System.Collections.Generic.List[string]
function Check([string]$name, [bool]$ok, [string]$detail) {
    $tag = if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("[{0}] {1} :: {2}" -f $tag, $name, $detail)
    if (-not $ok) { $script:failures.Add($name) }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("cjw-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $recv = Join-Path $work 'recv.exe'
    $source = @'
using System; using System.IO; using System.Text; using System.Security.Cryptography;
public static class Recv {
    public static int Main(string[] args) {
        string s;
        if (args.Length > 0) { s = args[0]; }
        else {
            using (var r = new StreamReader(Console.OpenStandardInput(), new UTF8Encoding(false))) s = r.ReadToEnd();
            // PowerShell terminates piped text with one newline; that is not part of the prompt
            if (s.EndsWith("\r\n")) s = s.Substring(0, s.Length - 2); else if (s.EndsWith("\n")) s = s.Substring(0, s.Length - 1);
        }
        string sha = BitConverter.ToString(SHA256.Create().ComputeHash(Encoding.UTF8.GetBytes(s))).Replace("-", "");
        string tail = s.Length > 40 ? s.Substring(s.Length - 40) : s;
        var t = new StringBuilder();
        foreach (char c in tail) { if (c < 32 || c > 126) t.AppendFormat("\\u{0:X4}", (int)c); else t.Append(c); }
        Console.WriteLine("argc=" + args.Length + "|len=" + s.Length + "|sha=" + sha
            + "|emdash=" + (s.IndexOf('\u2014') >= 0) + "|pl=" + (s.IndexOf('\u0142') >= 0) + "|tail=" + t);
        return 0;
    }
}
'@
    if ($PSVersionTable.PSEdition -eq 'Desktop') { Add-Type -OutputType ConsoleApplication -OutputAssembly $recv -TypeDefinition $source }
    else {
        # PowerShell 7 cannot build an .exe with Add-Type; use the C# compiler that ships with Windows.
        $cs = Join-Path $work 'recv.cs'
        [IO.File]::WriteAllText($cs, $source, $WorkerUtf8)
        $built = & "$env:windir\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo "/out:$recv" $cs 2>&1 | Out-String
        if (-not (Test-Path $recv)) { throw "receiver not compiled: $built" }
    }
    function Parse([string]$line) {
        $h = @{}; foreach ($kv in $line.Split('|')) { $i = $kv.IndexOf('='); $h[$kv.Substring(0, $i)] = $kv.Substring($i + 1) }; return $h
    }
    function Sha([string]$s) {
        $b = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($s))
        return ([BitConverter]::ToString($b) -replace '-', '')
    }

    # The exact prompt run.ps1 builds, with a Polish repo path so a diacritic is in it.
    $epicNote = "Epic / milestone-branch flow: none. Use the standard flow - feat off origin/dev, PR into dev, a human merges."
    $prompt = Get-WorkerPrompt -PromptPath (Join-Path $root 'dispatcher-prompt.md') -IssueKey 'KAN-TEST' -RepoPath $PlRepo -EpicNote $epicNote
    $want = Sha $prompt
    Write-Host ("PowerShell {0} | built prompt: {1} chars, {2} double quotes, em-dash={3}, l-stroke={4} | default `$OutputEncoding={5}" -f `
        $PSVersionTable.PSVersion, $prompt.Length, ($prompt.ToCharArray() | Where-Object { $_ -eq '"' }).Count,
        $prompt.Contains($EmDash), $prompt.Contains($PlL), $OutputEncoding.WebName)

    # 1. OLD: prompt as an argv parameter (what `claude -p $prompt` did). Legacy = how PowerShell up to 7.2
    #    builds the command line; 5.1 knows no other way and ignores the variable.
    $r = Parse (& { $PSNativeCommandArgumentPassing = 'Legacy'; & $recv $prompt })
    $oldArgvOk = ($r.len -eq "$($prompt.Length)") -and ($r.sha -eq $want)
    Write-Host "OLD argv   -> received $($r.len)/$($prompt.Length) chars, argc=$($r.argc), ends with: ...$($r.tail)"

    # 2. OLD: stdin but PS 5.1 default encodings (shows why Fix 2 is needed; no-op on PS 7 where default is UTF-8)
    $r2 = Parse ($prompt | & $recv)
    $oldEncOk = ($r2.sha -eq $want) -and ($r2.emdash -eq 'True') -and ($r2.pl -eq 'True')
    Write-Host "OLD stdin, default encoding -> len=$($r2.len) em-dash=$($r2.emdash) l-stroke=$($r2.pl) sha-match=$($r2.sha -eq $want)"

    # 3. OLD: reading the prompt file without -Encoding UTF8
    $oldRead = Get-Content (Join-Path $root 'dispatcher-prompt.md') -Raw
    $oldReadOk = $oldRead.Contains($EmDash)
    Write-Host "OLD Get-Content without -Encoding -> em-dash present=$oldReadOk"

    # 4. NEW: stdin instead of argv (Set-WorkerUtf8 + pipe). run.ps1 now writes stdin itself through
    #    Invoke-NativeProcess; Test-Unattended.ps1 covers that path.
    Set-WorkerUtf8
    $r3 = Parse ($prompt | & $recv)
    Write-Host "NEW stdin + UTF-8 -> received $($r3.len)/$($prompt.Length) chars, argc=$($r3.argc), em-dash=$($r3.emdash), l-stroke=$($r3.pl), ends with: ...$($r3.tail)"

    Check 'old argv delivery is broken (test detects the bug)'  (-not $oldArgvOk) "received $($r.len) of $($prompt.Length) chars"
    Check 'new stdin delivery: length matches'                   ($r3.len -eq "$($prompt.Length)") "$($r3.len) == $($prompt.Length)"
    Check 'new stdin delivery: SHA-256 matches'                  ($r3.sha -eq $want) $r3.sha
    Check 'new stdin delivery: prompt arrived as stdin, no argv'  ($r3.argc -eq '0') "argc=$($r3.argc)"
    Check 'new stdin delivery: em-dash survived'                 ($r3.emdash -eq 'True') ''
    Check 'new stdin delivery: Polish l-stroke survived'         ($r3.pl -eq 'True') ''
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        Check 'PS5.1 old default stdin encoding is broken'       (-not $oldEncOk) "em-dash=$($r2.emdash) l-stroke=$($r2.pl)"
        Check 'PS5.1 old Get-Content without -Encoding is broken' (-not $oldReadOk) ''
    }

    # 5. No-progress counter (state file in the temp dir, not logs/)
    $st = Join-Path $work 'no-progress.json'
    $seq = @(
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-1' -NoProgress $true),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-2' -NoProgress $true),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-1' -NoProgress $true),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-1' -NoProgress $true),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-1' -NoProgress $false),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-1' -NoProgress $true),
        (Update-NoProgressCount -StatePath $st -IssueKey 'KAN-2' -NoProgress $true)
    ) -join ','
    Check 'no-progress counter: per-key, reaches 3, resets on progress' ($seq -eq '1,1,2,3,0,1,2') $seq
}
finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}

if ($failures.Count) { Write-Host "RESULT: FAILED ($($failures.Count))"; exit 1 }
Write-Host "RESULT: ALL PASSED"; exit 0
