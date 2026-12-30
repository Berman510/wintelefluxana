<#
.SYNOPSIS
Starts or stops a benchmark session for the tray, or measures another program it recorded: the installed Start-Benchmark.ps1 and
Stop-Benchmark.ps1, run elevated so they can read the collector's InfluxDB credentials.

.DESCRIPTION
The tray starts it through the normal UAC prompt after checking that only administrators can change
this folder. Its only input from the user session is the action and one validated request, as base64 JSON: to start,
name, notes, game process, length and delay (ConvertFrom-TrayBenchmarkRequest); to choose, a session and a program's name
(ConvertFrom-TrayBenchmarkChoice), which must be in that session's capture.
The benchmark scripts come from the setup folder named in tray.json next to this script, and run only
if administrators alone can change that folder.

Whichever account approves the prompt, the sessions and the outcome go to the store of the tray's account,
%ProgramData%\wintelefluxana\users\<SID> (Get-TrayUserStore), which only administrators can change and
that account can read. Nothing here writes in a profile, whose programs run without administrator rights and could
change the files or redirect the folder. A session there (started without administrator rights, or before 2.0.1) is
shown by the tray, and stopped from PowerShell (Stop-Benchmark.ps1).

With a length, this process waits for it and then stops the session, unless it was stopped
meanwhile (from the tray or the CLI). If Windows restarts first, the session stays "running" on
disk; the tray then shows it as cut short and finishes it as interrupted.

The outcome goes to tray-benchmark.json next to the sessions folder, for the tray to show. When the store itself
cannot be used, nothing is written, and the exit code says that it failed.

.EXAMPLE
.\Invoke-TrayBenchmark.ps1 -Action Start -Request <base64>
.\Invoke-TrayBenchmark.ps1 -Action Stop                     # completed, or interrupted after a restart
.\Invoke-TrayBenchmark.ps1 -Action Stop -Status aborted     # cancel: kept, marked aborted
.\Invoke-TrayBenchmark.ps1 -Action Choose -Request <base64>  # a finished session: measure another recorded program
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Start', 'Stop', 'Choose')][string]$Action,
    [ValidateLength(0, 4096)][string]$Request,
    [ValidatePattern('^(S-1-(5-21|12-1)-\d+(-\d+)+)?\z')][string]$User,      # the account whose tray asked (the tray for every user)
    [ValidateSet('aborted', 'interrupted')][string]$Status
)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Invoke-TrayBenchmark.ps1 needs administrator rights (the tray asks through UAC).'
}
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force

$resultFile = $null         # not before its folder has been created and checked: a refused place is not written to, also not to say so
$trayUser = $null
function Write-Outcome([bool]$Ok, [string]$Message, [string]$SessionId) {
    if (-not $resultFile) { Write-Warning "No outcome for the tray: its store cannot be used. $Message"; return }
    try {
        $json = ([ordered]@{ action = $Action; ok = $Ok; message = $Message; session = $SessionId; at = [DateTime]::UtcNow.ToString('o') }) | ConvertTo-Json
        Write-AtomicBytes -Path $resultFile -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($json)) -Security (New-TrayStoreSecurity -Sid $trayUser)
    } catch { Write-Warning "Could not record the outcome for the tray: $_" }
}
function Get-Session([string]$Id) {
    $s = @(Get-BenchmarkSession -Id $Id | Where-Object { $_.id -eq $Id })
    if ($s.Count) { $s[0] } else { $null }
}
$notHere = 'One started without administrator rights is stopped from a PowerShell without them (.\scripts\Stop-Benchmark.ps1), one from before version 2.0.1 from an elevated PowerShell with -ImportFromProfile.'

function Write-Result([string]$Id) {
    $done = Get-Session $Id
    $msg = Get-TrayBenchmarkSummary -Session $done
    if ($done.PSObject.Properties['captureProblem'] -and $done.captureProblem) { $msg += " (no exact FPS: $($done.captureProblem))" }
    if ($done.PSObject.Properties['synced'] -and -not $done.synced) { $msg += ' (saved on this PC; not in InfluxDB yet: Stop-Benchmark.ps1 -Resync)' }
    Write-Outcome $true $msg $Id
}

try {
    # ---- where things are, all from admin-only places. The store of the tray's account first: refusals go there too.
    $tray = Read-TraySettings -Path (Join-Path $PSScriptRoot 'tray.json')
    if (-not $tray.StatusFile) { throw 'tray.json names no status file.' }
    $dataRoot = Split-Path -Parent (Split-Path -Parent $tray.StatusFile)
    $manifest = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $dataRoot)
    if (-not $manifest) { throw 'No wintelefluxana installation is recorded.' }
    $trayUser = Get-TrayAccount -Settings $manifest.settings -Requester $User
    $store = Initialize-TrayUserStore -DataRoot $dataRoot -Sid $trayUser
    $resultFile = Join-Path $store 'tray-benchmark.json'
    $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $store 'benchmarks'       # this process, and the scripts it calls

    if (-not $tray.SetupDir) { throw 'tray.json names no setup folder.' }
    $why = Find-TrayPathProblem -Path $tray.SetupDir
    if ($why) { throw "The setup folder is not protected: $why." }
    $scripts = Join-Path $tray.SetupDir 'scripts'
    foreach ($f in 'Start-Benchmark.ps1', 'Stop-Benchmark.ps1', 'Benchmark.psm1') {
        if (-not (Test-Path -LiteralPath (Join-Path $scripts $f))) { throw "$f is missing from $scripts." }
    }
    Import-Module (Join-Path $scripts 'Benchmark.psm1') -Force

    if ($Action -eq 'Start') {
        if (-not $Request) { throw 'No benchmark request.' }
        $req = ConvertFrom-TrayBenchmarkRequest -Encoded $Request
        $pause = Read-TrayCollectionState -Path (Join-Path (Split-Path -Parent $tray.StatusFile) 'collection.json')
        if ($pause.Paused) { throw 'Collection is paused: resume it first, or the session would have no data.' }
        $startArgs = @{ Name = $req.name; DelaySeconds = $req.delaySeconds }
        if ($req.notes) { $startArgs.Notes = $req.notes }
        if ($req.game) { $startArgs.Game = $req.game }
        $out = & (Join-Path $scripts 'Start-Benchmark.ps1') @startArgs 6>&1 | Out-String
        Write-Verbose $out
        $s = @(Get-BenchmarkSession -Active)[0]
        if (-not $s) { throw 'The session did not start.' }
        $noExact = if ($s.PSObject.Properties['captureProblem']) { "$($s.captureProblem)" }
        Write-Outcome $true $(if ($noExact) { "The benchmark '$($req.name)' runs without exact FPS: $noExact" } else { "Benchmark started: $($req.name)" }) $s.id
        if ($req.durationSeconds) {
            # Wait for the length, then stop it, unless it was stopped meanwhile.
            $start = ConvertTo-LocalTime $s.start
            while (((Get-Date) - $start).TotalSeconds -lt $req.durationSeconds) {
                Start-Sleep -Seconds 1
                $now = Get-Session $s.id
                if (-not $now -or $now.status -ne 'running') { exit 0 }     # stopped meanwhile: that stop reports the result
            }
            $out = & (Join-Path $scripts 'Stop-Benchmark.ps1') -Id $s.id 6>&1 | Out-String
            Write-Verbose $out
            Write-Result $s.id
        }
    } elseif ($Action -eq 'Choose') {
        if (-not $Request) { throw 'No benchmark request.' }
        $req = ConvertFrom-TrayBenchmarkChoice -Encoded $Request
        $s = Get-Session $req.session
        if (-not $s) { throw "No session '$($req.session)' that the tray can change. $notHere" }
        if ($s.status -eq 'running') { throw 'That benchmark is still running.' }
        $out = & (Join-Path $scripts 'Stop-Benchmark.ps1') -Id $s.id -App $req.app 6>&1 | Out-String
        Write-Verbose $out
        Write-Result $s.id
    } else {
        $s = @(Get-BenchmarkSession -Active)[0]
        if (-not $s) { throw "No benchmark session is running that the tray can stop. $notHere" }
        $stopArgs = @{ Id = $s.id }
        if ($Status) { $stopArgs.Status = $Status }
        $out = & (Join-Path $scripts 'Stop-Benchmark.ps1') @stopArgs 6>&1 | Out-String
        Write-Verbose $out
        Write-Result $s.id
    }
    exit 0
} catch {
    Write-Outcome $false $_.Exception.Message $null
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
