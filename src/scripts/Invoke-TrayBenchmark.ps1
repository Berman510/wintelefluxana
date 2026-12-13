<#
.SYNOPSIS
Starts or stops a benchmark session for the tray: the installed Start-Benchmark.ps1 and
Stop-Benchmark.ps1, run elevated so they can read the collector's InfluxDB credentials.

.DESCRIPTION
The tray starts it through the normal UAC prompt after checking that only administrators can change
this folder. Its only input from the user session is the action and, to start, one validated
request (name, notes, game process, length, delay: base64 JSON from ConvertTo-TrayBenchmarkRequest).
The benchmark scripts come from the setup folder named in tray.json next to this script, and run only
if administrators alone can change that folder.

Sessions are saved in the user's %LOCALAPPDATA%\wintelefluxana\benchmarks, where the tray and the CLI
read them, so the account approving the prompt must be the tray's own account (an administrator
whose prompts are approved with a click). A different administrator account is refused: use the
scripts from an elevated PowerShell instead.

With a length, this process waits for it and then stops the session, unless it was stopped
meanwhile (from the tray or the CLI). If Windows restarts first, the session stays "running" on
disk; the tray then shows it as cut short and finishes it as interrupted.

The outcome goes to tray-benchmark.json next to the sessions folder, for the tray to show.

.EXAMPLE
.\Invoke-TrayBenchmark.ps1 -Action Start -Request <base64>
.\Invoke-TrayBenchmark.ps1 -Action Stop                     # completed, or interrupted after a restart
.\Invoke-TrayBenchmark.ps1 -Action Stop -Status aborted     # cancel: kept, marked aborted
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Start', 'Stop')][string]$Action,
    [ValidateLength(0, 4096)][string]$Request,
    [ValidatePattern('^(S-1-5-21-\d+(-\d+)+)?$')][string]$User,      # the account whose tray asked (the tray for every user)
    [ValidateSet('aborted', 'interrupted')][string]$Status
)
$ErrorActionPreference = 'Stop'
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Invoke-TrayBenchmark.ps1 needs administrator rights (the tray asks through UAC).'
}
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force

$appDir = Join-Path $env:LOCALAPPDATA 'wintelefluxana'
$resultFile = Join-Path $appDir 'tray-benchmark.json'
function Write-Outcome([bool]$Ok, [string]$Message, [string]$SessionId) {
    try {
        [void][IO.Directory]::CreateDirectory($appDir)
        Write-Utf8File -Path $resultFile -Content (([ordered]@{ action = $Action; ok = $Ok; message = $Message; session = $SessionId; at = [DateTime]::UtcNow.ToString('o') }) | ConvertTo-Json)
    } catch { Write-Warning "Could not record the outcome for the tray: $_" }
}
function Get-Session([string]$Id) {
    $s = @(Get-BenchmarkSession -Id $Id | Where-Object { $_.id -eq $Id })
    if ($s.Count) { $s[0] } else { $null }
}

try {
    # ---- where things are, all from admin-only places
    $tray = Read-TraySettings -Path (Join-Path $PSScriptRoot 'tray.json')
    if (-not $tray.SetupDir) { throw 'tray.json names no setup folder.' }
    $why = Find-TrayPathProblem -Path $tray.SetupDir
    if ($why) { throw "The setup folder is not protected: $why." }
    $scripts = Join-Path $tray.SetupDir 'scripts'
    foreach ($f in 'Start-Benchmark.ps1', 'Stop-Benchmark.ps1', 'Benchmark.psm1') {
        if (-not (Test-Path -LiteralPath (Join-Path $scripts $f))) { throw "$f is missing from $scripts." }
    }
    $manifest = if ($tray.StatusFile) { Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot (Split-Path -Parent (Split-Path -Parent $tray.StatusFile))) } else { $null }
    if (-not $manifest) { throw 'No wintelefluxana installation is recorded.' }

    # ---- only for the tray's own account: the sessions live in its profile
    $trayUser = Get-TrayAccount -Settings $manifest.settings -Requester $User
    if ($me.User.Value -ne $trayUser) {
        throw ('Benchmarks from the tray run in the tray user''s own account, but the prompt was approved by a different account. ' +
            'Run Start-Benchmark.ps1 / Stop-Benchmark.ps1 from an elevated PowerShell in that account instead.')
    }
    # No link may redirect what this elevated process writes in the user's profile.
    foreach ($c in @($appDir, (Join-Path $appDir 'benchmarks'))) {
        if ([IO.Directory]::Exists($c) -and ([IO.File]::GetAttributes($c) -band [IO.FileAttributes]::ReparsePoint)) { throw "$c is a link or junction." }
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
        Write-Outcome $true "Benchmark started: $($req.name)" $s.id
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
            $done = Get-Session $s.id
            Write-Outcome $true (Get-TrayBenchmarkSummary -Session $done) $s.id
        }
    } else {
        $s = @(Get-BenchmarkSession -Active)[0]
        if (-not $s) { throw 'No benchmark session is running.' }
        $stopArgs = @{ Id = $s.id }
        if ($Status) { $stopArgs.Status = $Status }
        $out = & (Join-Path $scripts 'Stop-Benchmark.ps1') @stopArgs 6>&1 | Out-String
        Write-Verbose $out
        $done = Get-Session $s.id
        $msg = Get-TrayBenchmarkSummary -Session $done
        if ($done.PSObject.Properties['synced'] -and -not $done.synced) { $msg += ' (saved on this PC; not in InfluxDB yet: Stop-Benchmark.ps1 -Resync)' }
        Write-Outcome $true $msg $s.id
    }
    exit 0
} catch {
    Write-Outcome $false $_.Exception.Message $null
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
