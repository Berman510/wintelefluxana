<#
.SYNOPSIS
Shows whether HWiNFO64 is set up for wintelefluxana on this PC. Read-only: changes nothing.

.DESCRIPTION
States: healthy, missing, not-running, waiting-for-login, shm-disabled, shm-possibly-expired
(the free version stops shared memory after 12 hours; also what a closed sensors window looks
like), shm-stale, shm-unavailable. Also shows where HWiNFO is, its version and signature, Auto
Start, and whether PresentMon (game FPS) sensors are published.
Exit code 0 when healthy, 1 otherwise.

.EXAMPLE
.\scripts\Get-HwinfoStatus.ps1
.\scripts\Get-HwinfoStatus.ps1 -HWiNFOPath D:\Tools\HWiNFO
#>
[CmdletBinding()]
param([string]$HWiNFOPath, [switch]$PassThru)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HWiNFO.Setup.psm1') -Force
$s = Get-HwinfoStatus -Path $HWiNFOPath
if ($PassThru) { return $s }
$color = if ($s.State -eq 'healthy') { 'Green' } else { 'Yellow' }
Write-Host "HWiNFO: $($s.State)" -ForegroundColor $color
Write-Host "  $(Get-HwinfoStateMessage -Status $s)"
foreach ($i in $s.Installations) { Write-Host "  $($i.Edition) $($i.Version) at $($i.Path) (signature: $(if ($i.Signed) { 'REALiX, valid' } else { 'NOT valid' }))" }
Write-Host "  Shared Memory Support setting: $(if ($s.Ini.Contains('SensorsSM')) { $s.Ini['SensorsSM'] } else { 'not set' }); Auto Start: $(if ($s.Autostart) { 'on' } elseif ($s.AutostartInfo.Found) { 'found, but would not work' } else { 'not found' }); closing the window: $(if ($s.Ini.Contains('MinimalizeSensorsClose') -and $s.Ini['MinimalizeSensorsClose'] -eq '1') { 'keeps it running' } else { 'quits HWiNFO' }); PresentMon: $($s.PresentMon)"
foreach ($e in $s.AutostartInfo.Entries) { Write-Host "  Auto Start via $($e.Source): $(if ($e.Problems.Count) { $e.Problems -join '; ' } else { 'OK' })" }
if ($s.Session.ConsoleUser) { Write-Host "  Console user: $($s.Session.ConsoleUser)" } else { Write-Host '  Nobody is logged in at the console.' }
exit $(if ($s.State -eq 'healthy') { 0 } else { 1 })
