<#
.SYNOPSIS
Builds the synthetic hardware profiles in tests/fixtures/profiles (synthetic-*.json).

.DESCRIPTION
These are NOT captures from real PCs. They exist so that hardware nobody here owns still goes
through every generator (Telegraf config, dashboard, case display) in the tests:

  synthetic-intel-radeon.json      Intel Core i7-14700K (P- and E-cores, DTS and limit-reason sensors),
                                   AMD Radeon RX 7900 XTX (Total Board Power, GPU Utilization, no PCIe
                                   error counters, no nvidia-smi), Intel UHD 770 iGPU without a
                                   temperature, DDR5, a game running under PresentMon.
  synthetic-laptop-intel-igpu.json Intel Core Ultra 7 155H laptop: integrated Arc graphics only (which
                                   HWiNFO shows without a GPU temperature, so the profile has no GPU),
                                   no Super I/O chip, soldered LPDDR5X (no DIMM sensors), a battery,
                                   PresentMon inactive (only desktop apps).

Reading names follow HWiNFO's naming (sensor "CPU [#0]: <model>: DTS" and so on). Where a vendor
uses the same layout as the real captured profiles (System, Drive, S.M.A.R.T., Memory Timings,
PresentMon, and the Intel CPU sensors from the Core i9-12900K in v1-rtx4080-intel.json), the names
are taken from those. Replace a synthetic profile with a sanitized real one
(scripts/Get-HardwareProfile.ps1, then Protect-ProfileIdentity) when such hardware is available.

.EXAMPLE
.\tests\fixtures\New-SyntheticProfiles.ps1
#>
[CmdletBinding()]
param([string]$OutDir)
$ErrorActionPreference = 'Stop'
if (-not $OutDir) { $OutDir = Join-Path $PSScriptRoot 'profiles' }    # ($PSScriptRoot is empty in a param default in Windows PowerShell)
Import-Module (Join-Path $PSScriptRoot '..\..\src\scripts\HardwareProfile.psm1') -Force
$deg = [string][char]0xB0 + 'C'

function New-Reading([string]$sensor, [string]$type, [string]$unit, [string[]]$names) {
    foreach ($n in $names) { [pscustomobject]@{ SensorName = $sensor; ReadingName = $n; Type = $type; Unit = $unit; Value = 1.0 } }
}
function Get-CommonReadings([string]$system, [string]$drive) {
    New-Reading "System: $system" 'other' 'MB' 'Page File Total', 'Page File Used', 'Physical Memory Available', 'Physical Memory Used', 'Virtual Memory Available', 'Virtual Memory Committed'
    New-Reading "System: $system" 'other' '%' 'Page File Usage', 'Physical Memory Load', 'Virtual Memory Load'
    New-Reading "Drive: $drive" 'usage' '%' 'Read Activity', 'Total Activity', 'Write Activity'
    New-Reading "Drive: $drive" 'other' 'MB/s' 'Read Rate', 'Write Rate'
    New-Reading "Drive: $drive" 'other' 'GB' 'Read Total', 'Write Total'
    New-Reading "S.M.A.R.T.: $drive" 'usage' '%' 'Drive Available Spare', 'Drive Remaining Life'
    New-Reading "S.M.A.R.T.: $drive" 'temp' $deg 'Drive Temperature', 'Drive Temperature 2'
    New-Reading "S.M.A.R.T.: $drive" 'other' 'Yes/No' 'Drive Failure', 'Drive Warning'
    New-Reading "S.M.A.R.T.: $drive" 'other' 'GB' 'Total Host Reads', 'Total Host Writes'
    New-Reading 'Memory Timings' 'clock' 'MHz' 'Memory Clock'
    New-Reading 'Memory Timings' 'other' 'x' 'Memory Clock Ratio'
    New-Reading 'Memory Timings' 'other' 'T' 'Tcas', 'Trcd', 'Trp', 'Tras', 'Trc', 'Trfc', 'Command Rate'
    New-Reading 'Windows Hardware Errors (WHEA)' 'other' '' 'Total Errors'
}
function Get-PresentMonReadings([string]$exe) {
    $s = "PresentMon [$exe]"
    New-Reading $s 'other' 'FPS' 'Framerate Presented (avg)', 'Framerate Presented (1% low)', 'Framerate Presented (0.1% low)', 'Framerate Displayed (avg)', 'Framerate Displayed (1% low)'
    New-Reading $s 'other' 'ms' 'Frame Time Presented (avg)', 'Frame Time Presented (99%)', 'Frame Time Displayed (1% high)', 'GPU Busy (avg)', 'GPU Wait (avg)', 'CPU Busy (avg)', 'CPU Wait (avg)', 'Animation Error (avg)'
}
function Get-IntelCpuReadings([string]$model, [int]$pCores, [bool]$pHt, [int]$eCores, [int]$lpECores) {
    $c = "CPU [#0]: Intel $model"
    $usage = @(); $clock = @(); $temps = @()
    foreach ($i in 0..($pCores - 1)) {
        $usage += "P-core $i T0 Usage"; if ($pHt) { $usage += "P-core $i T1 Usage" }
        $clock += "P-core $i Clock", "P-core $i T0 Effective Clock"; $temps += "P-core $i"
    }
    foreach ($i in $pCores..($pCores + $eCores - 1)) { $usage += "E-core $i T0 Usage"; $clock += "E-core $i Clock", "E-core $i T0 Effective Clock"; $temps += "E-core $i" }
    if ($lpECores) { foreach ($i in ($pCores + $eCores)..($pCores + $eCores + $lpECores - 1)) { $usage += "LP E-core $i T0 Usage"; $clock += "LP E-core $i Clock" } }
    # DTS: every core has its own flags (as captured on a Core i9-12900K); there is no all-core flag.
    $flags = foreach ($n in $temps) { "$n Thermal Throttling"; "$n Critical Temperature"; "$n Power Limit Exceeded" }
    $dist = foreach ($n in $temps) { "$n Distance to TjMAX" }
    New-Reading $c 'usage' '%' (@($usage) + 'Max CPU/Thread Usage', 'Total CPU Usage', 'Total CPU Utility')
    New-Reading $c 'clock' 'MHz' (@($clock) + 'Bus Clock', 'Ring/LLC Clock', 'Average Effective Clock')
    New-Reading "${c}: DTS" 'temp' $deg (@($temps) + @($dist) + 'Core Max', 'CPU Package')
    New-Reading "${c}: DTS" 'other' 'Yes/No' (@($flags) + 'Package/Ring Thermal Throttling', 'Package/Ring Critical Temperature', 'Package/Ring Power Limit Exceeded')
    New-Reading "${c}: Enhanced" 'temp' $deg 'CPU Package', 'CPU IA Cores', 'CPU GT Cores (Graphics)'
    New-Reading "${c}: Enhanced" 'volt' 'V' 'VDDQ TX Voltage'
    New-Reading "${c}: Enhanced" 'power' 'W' 'CPU Package Power', 'IA Cores Power', 'System Agent Power', 'Rest-of-Chip Power', 'GT Cores Power', 'PL1 Power Limit (Static)', 'PL2 Power Limit (Static)'
    New-Reading "${c}: Performance Limit Reasons" 'other' 'Yes/No' 'IA: PROCHOT', 'IA: Thermal Event', 'IA: Max Turbo Limit', 'IA: Package-Level RAPL/PBM PL1', 'IA: Package-Level RAPL/PBM PL2,PL3', 'IA: VR TDC', 'RING: PROCHOT', 'RING: Thermal Event'
    New-Reading "${c}: C-State Residency" 'usage' '%' 'Package C2 Residency', 'Package C3 Residency', 'Package C6 Residency', 'Package C8 Residency', 'Core C0 Residency (avg)', 'Core C7 Residency (avg)'
}

function Save-Profile([string]$name, [string]$computer, [object[]]$readings, [bool]$smi) {
    $p = ConvertTo-HardwareProfile -Readings $readings -ComputerName $computer -SystemDrive 'C:' -NvidiaSmiAvailable $smi `
        -Os ([ordered]@{ Caption = 'Microsoft Windows 11 Pro'; Version = '10.0.26200'; Build = 26200 }) -GeneratorVersion 'synthetic'
    $p.GeneratedBy = 'wintelefluxana/tests/fixtures/New-SyntheticProfiles.ps1 (synthetic: not a captured PC)'
    $p.GeneratedAt = '2026-12-08T00:00:00Z'        # fixed, so rebuilding changes nothing
    $problems = @(Test-HardwareProfile -Profile ([pscustomobject]$p | ConvertTo-Json -Depth 10 | ConvertFrom-Json))
    if ($problems.Count) { throw "$name is not a valid profile: $($problems -join '; ')" }
    $json = ($p | ConvertTo-Json -Depth 10) -replace "`r?`n", "`r`n"
    [IO.File]::WriteAllText((Join-Path $OutDir $name), $json + "`r`n", (New-Object Text.UTF8Encoding $false))
    Write-Host "$name : $(@($readings).Count) readings"
}

# ------------------------------------------------------------------ Intel CPU + AMD Radeon desktop
$board = 'MSI MAG Z790 TOMAHAWK WIFI (MS-7D91) (Nuvoton NCT6687D)'
$dgpu = 'dGPU [#0]: AMD Radeon RX 7900 XTX'
$desktop = @(
    Get-CommonReadings 'MSI MS-7D91' 'WD_BLACK SN850X 2000GB (XXXXXXXXXXXX) [C:]'
    Get-IntelCpuReadings 'Core i7-14700K' 8 $true 12 0
    New-Reading $board 'temp' $deg 'CPU', 'System', 'MOS', 'PCH', 'CPU Socket'
    New-Reading $board 'volt' 'V' '+12V', '+5V', '+3.3V', 'CPU Vcore', 'CPU SA', 'CPU AUX', 'DRAM', 'CPU VDD2'
    New-Reading $board 'fan' 'RPM' 'CPU', 'Pump Fan', 'System Fan 1', 'System Fan 2'
    New-Reading 'DDR5 DIMM [#0]: Kingston KF560C36-16 (P0 CHANNEL A/DIMM 2)' 'temp' $deg 'SPD Hub Temperature'
    New-Reading 'DDR5 DIMM [#0]: Kingston KF560C36-16 (P0 CHANNEL A/DIMM 2)' 'volt' 'V' 'VDD (SWA) Voltage', 'VDDQ (SWB) Voltage', 'VPP (SWC) Voltage'
    New-Reading 'DDR5 DIMM [#2]: Kingston KF560C36-16 (P0 CHANNEL B/DIMM 2)' 'temp' $deg 'SPD Hub Temperature'
    New-Reading 'DDR5 DIMM [#2]: Kingston KF560C36-16 (P0 CHANNEL B/DIMM 2)' 'volt' 'V' 'VDD (SWA) Voltage', 'VDDQ (SWB) Voltage', 'VPP (SWC) Voltage'
    New-Reading $dgpu 'temp' $deg 'GPU Temperature', 'GPU Memory Junction Temperature', 'GPU Hot Spot Temperature'
    New-Reading $dgpu 'volt' 'V' 'GPU Core Voltage (VDDCR_GFX)', 'GPU Memory Voltage (MVDD)'
    New-Reading $dgpu 'fan' 'RPM' 'GPU Fan'
    New-Reading $dgpu 'power' 'W' 'GPU ASIC Power', 'Total Board Power (TBP)', 'GPU Core Power (VDDCR_GFX)'
    New-Reading $dgpu 'clock' 'MHz' 'GPU Clock', 'GPU Clock (Effective)', 'GPU Memory Clock', 'GPU SoC Clock'
    New-Reading $dgpu 'usage' '%' 'GPU Utilization', 'GPU D3D Usage', 'GPU Memory Controller Utilization', 'GPU Fan PWM'
    New-Reading $dgpu 'other' 'MB' 'GPU Memory Usage', 'GPU D3D Memory Dedicated', 'GPU D3D Memory Dynamic'
    New-Reading $dgpu 'other' 'GT/s' 'PCIe Link Speed'
    New-Reading $dgpu 'other' 'Yes/No' 'Throttle Reason - Power', 'Throttle Reason - Thermal', 'Throttle Reason - Current'
    New-Reading 'iGPU [#1]: Intel UHD Graphics 770' 'usage' '%' 'GPU D3D Usage', 'GPU Video Decode 0 Usage'
    New-Reading 'iGPU [#1]: Intel UHD Graphics 770' 'clock' 'MHz' 'GPU Clock'
    New-Reading 'Network: Intel Ethernet Controller I226-V - Ethernet' 'other' 'KB/s' 'Current DL rate', 'Current UP rate'
    Get-PresentMonReadings 'dwm.exe'
    Get-PresentMonReadings 'game.exe'
)
Save-Profile 'synthetic-intel-radeon.json' 'TEST-INTELRADEON-PC' $desktop $false

# ------------------------------------------------------------------ Intel laptop, integrated graphics only
$laptop = @(
    Get-CommonReadings 'Dell XPS 14 9440' 'Micron 2550 NVMe 1TB (XXXXXXXXXXXX) [C:]'
    Get-IntelCpuReadings 'Core Ultra 7 155H' 6 $true 8 2
    New-Reading 'iGPU [#0]: Intel Arc Graphics' 'usage' '%' 'GPU D3D Usage', 'GPU Video Decode 0 Usage', 'GPU Compute Usage'
    New-Reading 'iGPU [#0]: Intel Arc Graphics' 'clock' 'MHz' 'GPU Clock'
    New-Reading 'iGPU [#0]: Intel Arc Graphics' 'power' 'W' 'GPU Power'
    New-Reading 'iGPU [#0]: Intel Arc Graphics' 'other' 'MB' 'GPU D3D Memory Dedicated', 'GPU D3D Memory Dynamic'
    New-Reading 'Battery: BYD DELL 2V5KH' 'other' '%' 'Charge Level', 'Wear Level'
    New-Reading 'Battery: BYD DELL 2V5KH' 'power' 'W' 'Charge Rate'
    New-Reading 'Battery: BYD DELL 2V5KH' 'volt' 'V' 'Battery Voltage'
    New-Reading 'Dell EC' 'temp' $deg 'CPU', 'Ambient', 'SODIMM', 'Other'
    New-Reading 'Dell EC' 'fan' 'RPM' 'CPU Fan', 'Video Fan'
    New-Reading 'Network: Intel Wi-Fi 7 BE200 320MHz - Wi-Fi' 'other' 'KB/s' 'Current DL rate', 'Current UP rate'
    Get-PresentMonReadings 'dwm.exe'
    Get-PresentMonReadings 'explorer.exe'
)
Save-Profile 'synthetic-laptop-intel-igpu.json' 'TEST-LAPTOP-PC' $laptop $false
