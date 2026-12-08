<#
.SYNOPSIS
Discovers this PC's HWiNFO sensors and writes a hardware profile (JSON) that
New-TelegrafConfig.ps1 and New-Dashboard.ps1 use to tailor their output.

.DESCRIPTION
The profile is plain JSON on purpose: if detection picks the wrong sensor
(e.g. the wrong GPU), edit the profile and re-run the generators. The format is
versioned (SchemaVersion, see scripts\HardwareProfile.psm1); older profiles are
migrated automatically when read.
#>
[CmdletBinding()]
param(
    [string]$OutFile,
    [int]$MaxAgeSeconds = 60,      # refuse HWiNFO data older than this (HWiNFO hung or sensors window closed)
    [switch]$Redact                # remove drive serial numbers and the computer name (for sharing the file)
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HWiNFO.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force

$snap = Get-HwinfoSnapshot
$all = @($snap.Readings)
if ($all.Count -eq 0) { throw 'HWiNFO shared memory contains no readings. Is the HWiNFO sensors window running?' }
if ($snap.PollTime -gt 0) {
    $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $snap.PollTime
    if ($age -gt $MaxAgeSeconds) { throw "HWiNFO's shared memory was last updated $age s ago: HWiNFO is not polling sensors. Open its sensors window and re-run." }
}
$dupes = @($all | Group-Object { "$($_.SensorName)|$($_.ReadingName)" } | Where-Object Count -gt 1)
if ($dupes.Count) { Write-Verbose "$($dupes.Count) sensor/reading labels appear more than once (they share one series in InfluxDB): $(($dupes | Select-Object -First 5 -ExpandProperty Name) -join '; ')" }

$smiRows = @(); $hasSmi = $false
$nvsmi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
if (Test-Path $nvsmi) {
    try {
        $lines = Invoke-Native -Exe $nvsmi -Arguments @('--query-gpu=index,name,memory.total,power.default_limit', '--format=csv,noheader,nounits') -What 'nvidia-smi' -Quiet
        $smiRows = @($lines | Where-Object { $_ -match ',' } | ForEach-Object {
            $c = $_ -split ',\s*'
            [pscustomobject]@{ Index = [int]$c[0]; Name = $c[1].Trim(); MemoryMB = $(try { [int][double]$c[2] } catch { $null }); PowerLimitW = $(try { [int][double]$c[3] } catch { $null }) } })
        $hasSmi = $smiRows.Count -gt 0
    } catch { Write-Warning "nvidia-smi query failed: $_" }
}
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$hwProfile = ConvertTo-HardwareProfile -Readings $all -ComputerName $env:COMPUTERNAME -SystemDrive $env:SystemDrive `
    -NvidiaSmiGpus $smiRows -NvidiaSmiAvailable $hasSmi -Architecture $env:PROCESSOR_ARCHITECTURE -GeneratorVersion (Get-WtfVersion) `
    -Os $(if ($os) { [ordered]@{ Caption = $os.Caption; Version = $os.Version; Build = $os.BuildNumber } } else { $null })
if ($hwProfile.Gpu.Vendor -eq 'NVIDIA' -and $smiRows.Count -gt 1 -and $null -eq $hwProfile.Gpu.NvidiaSmiIndex) {
    Write-Warning 'Several NVIDIA GPUs with the same name: could not tell which nvidia-smi index is the HWiNFO GPU. Set Gpu.NvidiaSmiIndex in the profile if needed.'
}

if ($Redact) { $hwProfile = Protect-ProfileIdentity -Profile $hwProfile }
$json = $hwProfile | ConvertTo-Json -Depth 10
if ($OutFile) {
    Write-Utf8File -Path $OutFile -Content $json
    Write-Host "Hardware profile written to $OutFile"
    Write-Host ("  GPU : {0} ({1}, VRAM {2} MB, power limit {3} W, nvidia-smi: {4}{5})" -f $hwProfile.Gpu.Sensor, $hwProfile.Gpu.Vendor, $hwProfile.Gpu.VramMB, $hwProfile.Gpu.PowerLimitW, $hwProfile.Gpu.NvidiaSmi, $(if ($null -ne $hwProfile.Gpu.NvidiaSmiIndex) { " #$($hwProfile.Gpu.NvidiaSmiIndex)" }))
    if (@($hwProfile.Gpus).Count -gt 1) { Write-Host ("  Other GPUs: {0}" -f ((@($hwProfile.Gpus) | Where-Object { $_.Sensor -ne $hwProfile.Gpu.Sensor } | ForEach-Object { $_.Sensor }) -join ', ')) }
    Write-Host ("  CPU : {0} ({1} sensors)" -f $hwProfile.Cpu.ShortName, @($hwProfile.Cpu.Sensors.Names).Count)
    Write-Host ("  Board: {0}" -f ($(if ($hwProfile.Board) { $hwProfile.Board.Names -join ', ' } else { 'not found' })))
    Write-Host ("  Memory: {0}, DIMM sensors: {1}  SMART drives: {2}  PresentMon: {3}  WireView: {4}" -f $hwProfile.Memory.Type, @($hwProfile.Dimms.Names).Count, @($hwProfile.Smart.Names).Count, $hwProfile.PresentMon.State, $hwProfile.WireView.Detected)
} else { $json }
