<#
.SYNOPSIS
Watches a benchmark's frame capture while it runs, and ends it before it fills the disk.

.DESCRIPTION
Started by Start-Benchmark.ps1 (elevated, hidden) next to the PresentMon of a session. It takes over the
Windows job PresentMon runs in, so PresentMon ends when this script does, however that happens. Every few
seconds it checks the size of the capture CSV and the free space where it is written. When the CSV
passes -MaxCaptureMB, free space drops below 1 GB, or the capture goes on past its time limit, it ends that
PresentMon (only the session's own copy, started when its record says) and leaves the reason in the capture folder, where
Stop-Benchmark.ps1 reports it with the results. It exits by itself when PresentMon does.

Everything it uses comes from the session id: the admin-only capture folder and the record in it,
never the session file.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Id,
    [ValidateRange(10, 102400)][int]$MaxCaptureMB = 4096,
    [ValidateRange(1, 300)][int]$IntervalSeconds = 5
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FrameCapture.psm1') -Force
if (-not (Test-WtfElevated)) { throw 'The capture watcher runs elevated (started by Start-Benchmark.ps1).' }
$cap = Get-BenchmarkCapture -Id $Id            # throws for anything that is not a session id
$why = $null
$rec = Read-BenchmarkCaptureRecord -Capture $cap -Problem ([ref]$why)
if (-not $rec) { throw "No capture to watch for ${Id}: $why." }
if ("$($rec.id)" -cne $Id) { throw "The capture record in $($cap.Directory) is for another session." }
$job = Enter-BenchmarkCaptureWatch -Capture $cap -Record $rec
try { $reason = Invoke-BenchmarkCaptureWatch -Capture $cap -Record $rec -MaxBytes ([long]$MaxCaptureMB * 1MB) -IntervalSeconds $IntervalSeconds }
finally { $job.Dispose() }
if ($reason) { Write-Warning "Frame capture of $Id ended early: $reason." }
