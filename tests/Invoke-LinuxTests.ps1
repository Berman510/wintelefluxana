<#
.SYNOPSIS
Runs the tests of the dashboard generator under PowerShell on Linux, which makes the dashboards of the Linux edition. Used by CI.

.EXAMPLE
pwsh -NoProfile -File tests/Invoke-LinuxTests.ps1 -Part dashboards

Runs every test of its files except the ones in $onlyWindows, each with the reason. One of those that is not found exactly once
fails the run, so a test that was renamed or made to work on Linux cannot stay in the list.
#>
[CmdletBinding()]
param(
    [ValidateSet('all', 'dashboards', 'canvas')][string]$Part = 'all',      # CI runs each part on a machine of its own
    [string]$PesterPath)                                                    # Pester.psd1 to load (default: Pester 5+ from PSModulePath)
$ErrorActionPreference = 'Stop'
if ($PesterPath) { Import-Module $PesterPath -Force } else { Import-Module Pester -MinimumVersion 5.5 -Force }

$parts = [ordered]@{
    dashboards = 'KernelSource', 'SensorProfile', 'SensorChoices', 'SharedPanels', 'Overview', 'DashboardChoice', 'SensorDashboard', 'SensorDashboardChoices'
    canvas     = 'CanvasDashboard', 'PhoneDashboard'
}
$onlyWindows = @(
    @{ Test = 'Get-SensorProfileHostFact.reads the rest from this PC, and finds no nvidia-smi where there is none'; Why = 'it compares with $env:COMPUTERNAME and $env:SystemDrive, which only Windows has' }
    @{ Test = 'Get-SensorProfileHostFact.counts nvidia-smi as there only when it answers'; Why = 'its stand-in for nvidia-smi is a .cmd file' }
    @{ Test = 'New-SensorDashboard: the example PC (LibreHardwareMonitor).is kept in step with examples/sensor-dashboard-lhm.json'
        Why = 'the example was made from a Windows checkout, and the line ends of the generator are inside its texts' }
)
$names = @($parts.Keys | Where-Object { $Part -in 'all', $_ } | ForEach-Object { $parts[$_] })
$c = New-PesterConfiguration
$c.Run.Path = @($names | ForEach-Object { Join-Path $PSScriptRoot "$_.Tests.ps1" })
$c.Run.PassThru = $true

$c.Run.SkipRun = $true                                                      # only look which tests there are
$c.Output.Verbosity = 'None'
$found = Invoke-Pester -Configuration $c
$skip = @(foreach ($w in $onlyWindows) {
        $t = @($found.Tests | Where-Object { $_.ExpandedPath -ceq $w.Test })
        if ($t.Count -gt 1 -or ($Part -in 'all', 'dashboards' -and $t.Count -ne 1)) { throw "$($t.Count) tests are named '$($w.Test)': correct the list in $PSCommandPath." }
        foreach ($x in $t) { Write-Host "Not run on Linux: $($w.Test)`n  because $($w.Why)"; "$($x.ScriptBlock.File):$($x.StartLine)" }
    })

$c.Run.SkipRun = $false
$c.Output.Verbosity = 'Normal'
$c.Filter.ExcludeLine = $skip
$r = Invoke-Pester -Configuration $c
$failed = $r.FailedCount + $r.FailedBlocksCount + $r.FailedContainersCount
$all = @($found.Tests).Count
Write-Host "Tests $all, passed $($r.PassedCount), failed $failed, skipped $($r.SkippedCount), not run on Linux $($skip.Count)"
if ($failed -or $r.PassedCount + $r.SkippedCount + $skip.Count -ne $all) { exit 1 }
exit 0
