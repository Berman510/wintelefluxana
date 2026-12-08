<#
.SYNOPSIS
Discovers this PC's HWiNFO sensors and writes a hardware profile (JSON) that
New-TelegrafConfig.ps1 and New-Dashboard.ps1 use to tailor their output.

.DESCRIPTION
The profile is plain JSON on purpose: if detection picks the wrong sensor
(e.g. the wrong GPU), edit the profile and re-run the generators.
#>
[CmdletBinding()]
param(
    [string]$OutFile
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HWiNFO.psm1') -Force

# Escapes a literal for use inside an InfluxQL /regex/ (Go RE2) AND a .NET regex.
function ConvertTo-RegexLiteral([string]$s) { [regex]::Replace($s, '[\\.+*?()|\[\]{}^$/]', { param($m) '\' + $m.Value }) }
function Select-Names($readings, [string]$sensorRx) { @($readings | Where-Object { $_.SensorName -match $sensorRx } | Select-Object -ExpandProperty SensorName -Unique) }
function New-Selector([string[]]$names) {
    # One exact sensor -> equality filter; several -> anchored alternation regex.
    if (-not $names -or $names.Count -eq 0) { return $null }
    $rx = '^(' + (($names | ForEach-Object { ConvertTo-RegexLiteral $_ }) -join '|') + ')$'
    [ordered]@{ Names = @($names); Regex = $rx }
}

$all = Get-HwinfoReadings
if (-not $all -or $all.Count -eq 0) { throw 'HWiNFO shared memory contains no readings. Is the HWiNFO sensors window running?' }

# --- GPU: the discrete GPU with the most readings (iGPUs are ignored) -------------------------
$gpuCandidates = $all | Where-Object { $_.SensorName -match '^(dGPU|GPU) \[#\d+\]' -and $_.SensorName -notmatch '^iGPU' } |
    Group-Object SensorName | Where-Object { $_.Group.ReadingName -contains 'GPU Temperature' } | Sort-Object Count -Descending
$gpuName = if ($gpuCandidates) { $gpuCandidates[0].Name } else { $null }
$gpuVendor = if ($gpuName -match 'NVIDIA|GeForce|RTX|Quadro') { 'NVIDIA' } elseif ($gpuName -match 'AMD|Radeon') { 'AMD' } elseif ($gpuName -match 'Intel|Arc') { 'Intel' } else { 'Unknown' }
$gpuReadings = @($all | Where-Object SensorName -eq $gpuName)
$vramMB = $null; $powerLimitW = $null
$nvsmi = Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'
$hasNvSmi = ($gpuVendor -eq 'NVIDIA') -and (Test-Path $nvsmi)
if ($hasNvSmi) {
    try {
        $q = (& $nvsmi --query-gpu=memory.total,power.default_limit --format=csv,noheader,nounits | Select-Object -First 1) -split ','
        $vramMB = [int][double]$q[0].Trim(); $powerLimitW = [int][double]$q[1].Trim()
    } catch { Write-Warning "nvidia-smi query failed: $_" }
}
if (-not $vramMB) {
    $alloc = ($gpuReadings | Where-Object ReadingName -eq 'GPU Memory Allocated').Value
    $avail = ($gpuReadings | Where-Object ReadingName -eq 'GPU Memory Available').Value
    if ($alloc -and $avail) { $vramMB = [int]($alloc + $avail) }
}

# --- CPU / board / memory / storage -----------------------------------------------------------
$cpuNames   = Select-Names $all '^CPU \[#0\]:'
$cpuMain    = $cpuNames | Where-Object { $_ -notmatch ':\s*(Enhanced|C-State Residency|DTS|Performance Limit Reasons)$' } | Select-Object -First 1
$cpuVendor  = if ($cpuMain -match 'AMD|Ryzen|EPYC|Threadripper') { 'AMD' } elseif ($cpuMain -match 'Intel|Core|Xeon') { 'Intel' } else { 'Unknown' }
$boardNames = Select-Names $all '\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5}).*\)$'
$systemName = Select-Names $all '^System:' | Select-Object -First 1
$timingName = Select-Names $all '^Memory Timings$' | Select-Object -First 1
$dimmNames  = Select-Names $all '^DDR\d DIMM'
$smartNames = Select-Names $all '^S\.M\.A\.R\.T\.:'
$driveNames = Select-Names $all '^Drive:'
$hasPresentMon = [bool](Select-Names $all '^PresentMon \[')

$profile = [ordered]@{
    GeneratedBy   = 'wintelefluxana/scripts/Get-HardwareProfile.ps1'
    GeneratedAt   = (Get-Date).ToString('s')
    ComputerName  = $env:COMPUTERNAME
    SystemDrive   = $env:SystemDrive
    Gpu = [ordered]@{
        Sensor          = $gpuName
        ShortName       = if ($gpuName) { ($gpuName -replace '^d?GPU \[#\d+\]:\s*', '') -replace '^(NVIDIA|AMD)\s+', '' -replace '^GeForce\s+', '' } else { $null }
        Vendor          = $gpuVendor
        NvidiaSmi       = $hasNvSmi
        VramMB          = $vramMB
        PowerLimitW     = $powerLimitW
        HasPcieCounters = [bool]($gpuReadings | Where-Object ReadingName -eq 'Recovery Count')
    }
    Cpu = [ordered]@{
        Vendor    = $cpuVendor
        ShortName = if ($cpuMain) { $cpuMain -replace '^CPU \[#0\]:\s*', '' -replace '^(AMD|Intel)\s+', '' } else { $null }
        Sensors   = New-Selector $cpuNames
    }
    Board       = New-Selector $boardNames
    System      = New-Selector @($systemName | Where-Object { $_ })
    MemTimings  = New-Selector @($timingName | Where-Object { $_ })
    Dimms       = New-Selector $dimmNames
    Smart       = New-Selector $smartNames
    Drives      = New-Selector $driveNames
    PresentMon  = [ordered]@{
        Enabled = $hasPresentMon
        # Apps that present frames but are not games. Edit freely; regex alternation of exe names without ".exe".
        Exclude = @('dwm','explorer','ApplicationFrameHost','ShellHost','SearchHost','StartMenuExperienceHost','LockApp','SystemSettings',
                    'TextInputHost','smartscreen','backgroundTaskHost','StoreDesktopExtension','csrss','audiodg','WindowsTerminal','powershell','pwsh',
                    'firefox','chrome','msedge','msedgewebview2','opera','brave','vivaldi','Discord','Slack','Teams','ms-teams','Spotify','Code','claude',
                    '1Password','steamwebhelper','Steam','EpicWebHelper','EpicGamesLauncher','Battle\.net','EADesktop','EACefSubProcess','Link2EA',
                    'Launcher','REDlauncher','SocialClubHelper','RockstarService','GalaxyClient','UbisoftConnect','upc','Overwolf','obs64',
                    'lghub','lghub_software_manager','iCUE','SignalRgb','FanControl','HWiNFO64','MSIAfterburner','RTSS','RadeonSoftware',
                    'NVIDIA App','NVIDIA Overlay','aquasuite','vlc','mpc-hc64','CrashReportClient','Vortex')
    }
    # Every reading HWiNFO currently exposes; New-Dashboard.ps1 uses this to drop panels/queries
    # for readings this machine does not have.
    Readings = @($all | Sort-Object SensorName, ReadingName | ForEach-Object {
        [ordered]@{ Sensor = $_.SensorName; Reading = $_.ReadingName; Field = $_.Type; Unit = $_.Unit } })
}

$json = $profile | ConvertTo-Json -Depth 10
if ($OutFile) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutFile) | Out-Null
    [IO.File]::WriteAllText($OutFile, $json, (New-Object Text.UTF8Encoding $false))
    Write-Host "Hardware profile written to $OutFile"
    Write-Host ("  GPU : {0} ({1}, VRAM {2} MB, power limit {3} W, nvidia-smi: {4})" -f $profile.Gpu.Sensor, $profile.Gpu.Vendor, $profile.Gpu.VramMB, $profile.Gpu.PowerLimitW, $profile.Gpu.NvidiaSmi)
    Write-Host ("  CPU : {0} ({1} sensors)" -f $profile.Cpu.ShortName, @($profile.Cpu.Sensors.Names).Count)
    Write-Host ("  Board: {0}" -f ($(if ($profile.Board) { $profile.Board.Names -join ', ' } else { 'not found' })))
    Write-Host ("  DIMMs: {0}  SMART drives: {1}  PresentMon: {2}" -f @($profile.Dimms.Names).Count, @($profile.Smart.Names).Count, $profile.PresentMon.Enabled)
} else { $json }
