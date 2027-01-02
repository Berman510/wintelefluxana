<#
.SYNOPSIS
Generates the "case display" Grafana dashboard: a few large live tiles for a small screen inside
the PC case, a wall tablet or a kiosk (classic JSON model, Grafana 10+).

.DESCRIPTION
A separate dashboard next to the full one (its own uid), not a mode of it: the full dashboard stays
as it is for investigating. Tiles show the latest value with a short sparkline, readable from a
distance: CPU and GPU temperature, game FPS, CPU and GPU load, GPU and CPU power. Tiles whose
readings no profiled PC has are dropped, as on the full dashboard.

-Shape picks the arrangement; open the dashboard with "?kiosk&autofitpanels" so the tiles fill the
screen whatever its exact resolution:
  Wide   one row of tiles: bar screens such as 1920x480 or 1280x400
  Tall   one column: the same screens mounted upright (480x1920)
  Small  two rows: 800x480, 1024x600 and similar small panels, tablets

-Tiles chooses which tiles and their order (default: all, in the order above).

The profiles are 1.x ones (HWiNFO, measurement hwinfo) or 2.0 ones (SchemaVersion 2, SensorProfile.psm1: the 2.0
collector's wtf_sensor), not a mix; nor Linux PCs (source "kernel") with Windows PCs. From 2.0 profiles a tile is made when its reading had a value in the scan.

The two generations have different uids, because they read different data and 1.x PCs share one case display on a
shared Grafana: wintelefluxana-case for 1.x, wintelefluxana-case2 for 2.0. With -HostName (2.0 profiles only) it is
that PC's own: the host is fixed, the uid comes from the name (Get-PcCaseDisplayUid) unless -Uid is given, and the
title ends with the name.

.EXAMPLE
.\New-CaseDisplayDashboard.ps1 -ProfilePath ..\output\hardware-profile.json -OutFile ..\output\case-display.json -Shape Wide
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [ValidateSet('Wide', 'Tall', 'Small')][string]$Shape = 'Wide',
    [ValidateSet('CpuTemp', 'GpuTemp', 'Fps', 'CpuLoad', 'GpuLoad', 'GpuPower', 'CpuPower')][string[]]$Tiles =
        @('CpuTemp', 'GpuTemp', 'Fps', 'CpuLoad', 'GpuLoad', 'GpuPower', 'CpuPower'),
    [string]$Title = 'Case Display',
    [string]$Uid = 'wintelefluxana-case',       # 2.0 profiles: wintelefluxana-case2, or the PC's own with -HostName
    [string]$HostName,       # 2.0 profiles: this PC's own case display, the host fixed to this Telegraf host tag
    [switch]$NoPrune,
    [switch]$PresentMon,     # keep the FPS tile even if no profile has PresentMon data
    [string]$Datasource = 'PC Metrics',
    [string]$ChoicesPath     # 2.0 profiles: sensor-choices.json (docs/sensor-choices.md). What is not collected has no tile, or the next best reading; what is hidden from the main dashboard stays
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
$sensorProfiles = @($ProfilePath | Where-Object { (Get-ProfileSchemaVersion -Path $_) -ge 2 }).Count
if ($sensorProfiles -and $sensorProfiles -ne $ProfilePath.Count) { throw 'The profiles are a mix of 1.x and 2.0 hardware profiles: their data has different names, so make one case display for each.' }
if ($sensorProfiles -and $NoPrune) { throw '-NoPrune needs a 1.x hardware profile: from a 2.0 one, tiles are made only from the readings it lists.' }
if ($HostName -and -not $sensorProfiles) { throw '-HostName needs a 2.0 hardware profile: the 1.x case display is shared by all PCs (add &var-host=<PC> to its address).' }
if ($sensorProfiles -and -not $PSBoundParameters.ContainsKey('Uid')) { $Uid = if ($HostName) { Get-PcCaseDisplayUid $HostName } else { 'wintelefluxana-case2' } }
if ($HostName) { $Title = "${Title}: $HostName" }
$Profiles = @($ProfilePath | ForEach-Object { if ($sensorProfiles) { Read-SensorProfile -Path $_ } else { Read-HardwareProfile -Path $_ } })
$KERNEL = $sensorProfiles -and (Test-KernelProfile $Profiles)
$kitReadings = @(if (-not $sensorProfiles) { $Profiles | ForEach-Object { $_.Readings } })
Initialize-DashboardKit -Readings $kitReadings -NoPrune:$NoPrune

# Same sensor patterns as the full dashboard (New-Dashboard.ps1), so both always agree.
$GPU = New-Selector -Rx '^d?GPU \[#\d+\]: ' -Influx '"sensorName" =~ /^${gpu:regex}: /'
$CPU = New-Selector -Rx '^CPU \[#0\]: '
$PM  = $NoPrune -or $PresentMon -or [bool]($Profiles | Where-Object { $_.PresentMon.Enabled } | Select-Object -First 1)
$EXC = (@($Profiles | ForEach-Object { $_.PresentMon.Exclude }) + @(Get-DefaultPresentMonExclude) | Select-Object -Unique) -join '|'
$GAME = '"sensorName" =~ /^PresentMon \[.+\.exe\]$/ AND "sensorName" !~ /^PresentMon \[(' + $EXC + ')\.exe\]$/'
$CPUHOT = if (@($Profiles | Where-Object { $_.Cpu.Vendor -ne 'Intel' }).Count -eq 0) { 100 } else { 95 }
$TF = '$timeFilter AND "host" =~ /^$host$/'

# One series per tile (no GROUP BY readingName): CPUs that report both "CPU PPT" and "CPU Package
# Power" still give one value.
function Live([string]$agg, [string]$field, $sel, [string]$rx) {
    Q "SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $TF AND $($sel.Influx) AND ""readingName"" =~ /$rx/ GROUP BY time(`$__interval) fill(null)" '' (Test-HasReading $sel $rx $field)
}
function Tile([int]$id, [string]$title, [string]$desc, $query, [string]$unit, [string]$th, [string]$noValue = 'n/a', $decimals = 0) {
    $d = [ordered]@{ unit = $unit; noValue = $noValue; decimals = $decimals; thresholds = (Th $th); color = [ordered]@{ mode = 'thresholds' } }
    $o = [ordered]@{ reduceOptions = (Reduce 'lastNotNull'); orientation = 'auto'; textMode = 'value'; wideLayout = $true; colorMode = 'value'
        graphMode = 'area'; justifyMode = 'center'; showPercentChange = $false }
    Add-Panel $id $title $desc @($query) 'stat' $o $d
}

# What each tile shows: one series.
if ($sensorProfiles) {
    Import-Module (Join-Path $PSScriptRoot 'SensorQuery.psm1') -Force       # queries on wtf_sensor; after DashboardKit
    Import-Module (Join-Path $PSScriptRoot 'SensorChoices.psm1')           # without -Force, which would take it from an installer that uses it
    $off = @(if ($ChoicesPath) { (Read-SensorChoice -Path $ChoicesPath).NotCollected })
    Initialize-SensorQuery -SensorProfile $Profiles -TimeFilter $TF -Hide $off
    function LiveSensor([string]$component, [string]$unit, [string[]]$reading) {
        $sets = @(Get-FirstSensorSet $component $unit $reading)
        if (-not $sets.Count) { return Q '' '' $false }
        foreach ($s in $sets) { SetQ $s 'SELECT max("value") FROM "wtf_sensor" WHERE {where} GROUP BY time($__interval) fill(null)' }
    }
    $hasFps = $PresentMon -or [bool]@(Get-ProfileGameReading $Profiles | Where-Object { $_.reading -ceq 'framerate_presented_avg' -and $_.unit -ceq 'fps' }).Count
    if ($off -ccontains 'presentmon|framerate_presented_avg|fps') { $hasFps = $false }
    $live = @{
        CpuTemp  = LiveSensor 'cpu' 'celsius' 'cpu_package_temperature', 'core_max_temperature'
        GpuTemp  = LiveSensor 'gpu' 'celsius' 'gpu_temperature'
        # The highest of what runs: an app next to the game must not be averaged into its frame rate.
        Fps      = Q "SELECT max(""value"") FROM ""wtf_sensor"" WHERE $TF AND ""component"" = 'other' AND ""reading"" = 'framerate_presented_avg' AND ""unit"" = 'fps' AND $(Get-GameFilter $Profiles) GROUP BY time(`$__interval) fill(none)" '' $hasFps
        GpuLoad  = LiveSensor 'gpu' 'percent' 'gpu_core_usage'
        GpuPower = LiveSensor 'gpu' 'watt' 'gpu_power', 'gpu_core_power'
        CpuPower = LiveSensor 'cpu' 'watt' 'cpu_ppt_power', 'cpu_package_power'
    }
} else {
    $live = @{
        CpuTemp  = Live 'max' 'temp' $CPU '^CPU \(Tctl\/Tdie\)$|^CPU Package$'
        GpuTemp  = Live 'max' 'temp' $GPU '^GPU Temperature$'
        Fps      = Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY time(`$__interval) fill(none)" '' $PM
        GpuLoad  = Live 'max' 'usage' $GPU '^GPU Core Load$|^GPU Utilization$'
        GpuPower = Live 'max' 'power' $GPU '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$'
        CpuPower = Live 'max' 'power' $CPU '^CPU PPT$|^CPU Package Power$'
    }
}
$fpsFrom = if ($sensorProfiles) { 'PresentMon' } else { 'HWiNFO PresentMon' }
$cpuLoad = if ($KERNEL) { LiveSensor 'cpu' 'percent' 'cpu_total_usage' }
    else { Q "SELECT mean(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $TF AND ""instance"" = '_Total' GROUP BY time(`$__interval) fill(null)" }

$ids = [ordered]@{}
$ids.CpuTemp = 1; Tile 1 'CPU temp' 'CPU temperature (Tctl/Tdie on AMD, Package on Intel), latest value.' $live.CpuTemp 'celsius' "green:0,orange:80,red:$CPUHOT"
$ids.GpuTemp = 2; Tile 2 'GPU temp' 'GPU core temperature, latest value.' $live.GpuTemp 'celsius' 'green:0,orange:75,red:85'
$ids.Fps = 3; Tile 3 'FPS' "Frame rate of the game running now$(if (-not $KERNEL) { " ($fpsFrom, desktop apps excluded)" }). ""no game"" when none runs." $live.Fps 'none' 'red:0,orange:30,green:60' 'no game'
$ids.CpuLoad = 4; Tile 4 'CPU load' $(if ($KERNEL) { 'Total CPU usage, latest value.' } else { 'Total CPU usage (Windows), latest value.' }) $cpuLoad 'percent' 'blue:0'
$ids.GpuLoad = 5; Tile 5 'GPU load' 'GPU core load, latest value.' $live.GpuLoad 'percent' 'blue:0'
$ids.GpuPower = 6; Tile 6 'GPU power' $(if ($sensorProfiles) { 'GPU power (its core''s where the board''s is not reported), latest value.' } else { 'GPU board power, latest value.' }) $live.GpuPower 'watt' 'blue:0'
$ids.CpuPower = 7; Tile 7 'CPU power' 'CPU package power (PPT on AMD), latest value.' $live.CpuPower 'watt' 'blue:0'

# ------------------------------------------------------------------ layout: no row headers, tiles fill 24 columns per line
$all = Get-DashboardPanels
$chosen = @($Tiles | Select-Object -Unique | ForEach-Object { $all["p$($ids[$_])"] } | Where-Object { $_ })
if (-not $chosen.Count) { throw 'None of the chosen tiles has readings on the profiled PCs.' }
$perLine, $h = switch ($Shape) { 'Wide' { $chosen.Count, 9 } 'Tall' { 1, 5 } 'Small' { [int][math]::Ceiling($chosen.Count / 2), 8 } }
$panels = @(); $y = 0
for ($i = 0; $i -lt $chosen.Count; $i += $perLine) {
    $line = @($chosen[$i..([math]::Min($i + $perLine, $chosen.Count) - 1)]); $x = 0
    for ($j = 0; $j -lt $line.Count; $j++) {
        $w = [int][math]::Round(($j + 1) * 24 / $line.Count) - $x     # spread the remainder: 7 tiles = 3,4,3,4,3,4,3
        $p = $line[$j]; $p.gridPos = [ordered]@{ h = $h; w = $w; x = $x; y = $y }; $p.interval = '10s'
        $panels += $p; $x += $w
    }
    $y += $h
}

$hide = { param($v) $v.hide = 2; $v }
$variables = @(
    (& $hide (New-DatasourceVariable $Datasource))
    $(if ($sensorProfiles) {
        if ($HostName) { New-ConstantVariable 'host' $HostName } else { & $hide (New-QueryVariable 'host' 'Host' 'SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"') }
        Get-GpuVariable $Profiles | ForEach-Object { & $hide $_ }
    } else {
        & $hide (New-QueryVariable 'host' 'Host' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"')
        & $hide (New-QueryVariable 'gpu' 'GPU' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "sensorName" WHERE "host" =~ /^$host$/ AND "sensorName" =~ /^d?GPU \[#[0-9]+\]: /' '/^(d?GPU \[#[0-9]+\]):/' -Refresh 2)
    })
)
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables $variables -From 'now-5m' -Refresh '5s' `
    -Tags @('wintelefluxana', 'case-display', 'kiosk') `
    -Description "Live tiles for a small screen ($Shape layout). Open with ?kiosk&autofitpanels$(if (-not $HostName) { '; add &var-host=<PC> when several PCs report' }). Generated by wintelefluxana."
$dash.graphTooltip = 0
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
Write-Host "Case display dashboard written to $OutFile ($($panels.Count) tiles, $Shape)"
