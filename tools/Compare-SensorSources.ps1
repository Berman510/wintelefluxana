<#
.SYNOPSIS
Compares an LHM sensor dump (from Wtf.Collector --out) with the readings HWiNFO64 currently
publishes to shared memory, reading by reading: coverage per component, matched values and
their differences, and the readings only one source has.

.DESCRIPTION
Phase 1 evidence for the 2.0 sensor-source decision (docs/roadmap.md, "Prototype and decision").
The two sources name the same quantities differently and cover different hardware, so the
comparison works in three passes per component (CPU, GPUs, board, memory, SSD, add-on devices,
network adapters):

Components come from LHM's HardwareType (Cpu, GpuNvidia/GpuAmd/GpuIntel, Motherboard/SuperIO/
EmbeddedController, Memory, Storage, Network, Cooler, Psu, Battery) and, on the HWiNFO side, from
the sensor name; no machine-specific names are involved. Intel Arc A/B/Pro cards are discrete GPUs,
other Intel GPUs integrated (the rule of LhmMapper.IsIntegratedGpu). Matching is a deterministic
global assignment: all candidate pairs of a component and family are scored, sorted (best first,
ties by ordinal names) and taken from the top, so the report does not depend on input order.

1. Side-by-side counts by reading family (temperature, voltage, fan, clock, power, load,
   current, data-like, timing) - where coverage differs, the gap is visible at a glance.
2. A conservative automatic match inside each family: readings whose normalized names share
   enough words are paired, and their values compared with a per-family tolerance (the two
   sources poll at different instants, so small differences are expected, especially under
   load). Pairs are reported with their difference; a pair outside tolerance is flagged.
3. The readings no match was found for, on either side - the gaps a 2.0 install would notice,
   and (for LHM) the virtual network adapters the 2.0 data model will filter out.

HWiNFO must be running with shared memory enabled (Settings > "Shared Memory Support"); the
snapshot is read once through src/scripts/HWiNFO.psm1, the same reader the 1.x collector uses.
The LHM dump is a point-in-time snapshot, so values drift a little against the live HWiNFO
readings; the report header records both capture times for that reason.

LHM carries no unit per sensor (units follow its sensor type: Temperature C, Voltage V,
Fan RPM, Clock MHz, Power W, Load %, Current A); the report says so rather than guessing.

.EXAMPLE
.\tools\Compare-SensorSources.ps1 -LhmDump $env:TEMP\wtfa-lhm-dump-elevated.json
Writes the report next to the dump (sensor-comparison.md) and prints the summary.

.EXAMPLE
.\tools\Compare-SensorSources.ps1 -LhmDump dump.json -HwinfoOut hwinfo.json -ReportOut report.md
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$LhmDump,      # Wtf.Collector JSON dump (elevated run recommended)
    [string]$HwinfoSnapshot,                     # offline HWiNFO snapshot (JSON); default: read HWiNFO live
    [string]$HwinfoOut,                          # optional: save the HWiNFO snapshot as JSON too
    [string]$ReportOut                           # default: sensor-comparison.md next to the dump
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath $LhmDump)) { throw "LHM dump not found: $LhmDump" }
if ($HwinfoSnapshot -and -not (Test-Path -LiteralPath $HwinfoSnapshot)) { throw "HWiNFO snapshot not found: $HwinfoSnapshot" }
if (-not $ReportOut) { $ReportOut = Join-Path (Split-Path -Parent $LhmDump) 'sensor-comparison.md' }

Import-Module (Join-Path $PSScriptRoot 'SensorComparison.psm1') -Force
$lhm = Get-Content -LiteralPath $LhmDump -Raw | ConvertFrom-Json
if ($HwinfoSnapshot) {
    $hwSnap = Get-Content -LiteralPath $HwinfoSnapshot -Raw | ConvertFrom-Json
    if ($hwSnap -is [array]) {
        # A bare array of readings: no capture time or version.
        $hwSnap = [pscustomobject]@{ Readings = $hwSnap; PollTime = $null; Version = $null; Revision = $null }
    }
    elseif ($null -eq $hwSnap.PSObject.Properties['Readings']) {
        throw "HWiNFO snapshot has no Readings: $HwinfoSnapshot"
    }
} else {
    Import-Module (Join-Path $repo 'src\scripts\HWiNFO.psm1') -Force
    $hwSnap = Get-HwinfoSnapshot
}

if ($HwinfoOut) {
    [pscustomobject]@{
        PollTime = $hwSnap.PollTime; Version = $hwSnap.Version; Revision = $hwSnap.Revision
        Readings = @($hwSnap.Readings | Select-Object SensorName, SensorNameOrig, ReadingName, ReadingNameOrig, Type, Unit, Value)
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $HwinfoOut -Encoding utf8
}

$result = Get-SensorComparison -Lhm $lhm -Hwinfo $hwSnap
$report = [System.Collections.Generic.List[string]]::new()
$report.Add('# Sensor source comparison: LHM vs HWiNFO')
$report.Add('')
$report.Add("Generated $((Get-Date).ToString('u')) by tools/Compare-SensorSources.ps1 (phase 1 evidence, docs/roadmap.md).")
$report.Add('')
$report.AddRange([string[]]$result.Lines)
$report | Set-Content -LiteralPath $ReportOut -Encoding utf8

$t = $result.Totals
Write-Host "Report written to $ReportOut"
Write-Host "Matched: $($t.Matched) (close $($t.Close), differ $($t.Differ), units differ $($t.UnitsDiffer)) | HWiNFO-only: $($t.HwOnly) | LHM-only: $($t.LhmOnly) (+ $($t.Virtual) virtual adapters)"
foreach ($line in $result.Summary) { Write-Host $line }
