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
    [string]$Title = 'Gaming PC - case display',
    [string]$Uid = 'wintelefluxana-case',
    [switch]$NoPrune,
    [switch]$PresentMon,     # keep the FPS tile even if no profile has PresentMon data
    [string]$Datasource = 'PC Metrics'
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
$Profiles = @($ProfilePath | ForEach-Object { Read-HardwareProfile -Path $_ })
Initialize-DashboardKit -Readings @($Profiles | ForEach-Object { $_.Readings }) -NoPrune:$NoPrune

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

$ids = [ordered]@{}
$ids.CpuTemp = 1; Tile 1 'CPU temp' 'CPU temperature (Tctl/Tdie on AMD, Package on Intel), latest value.' `
    (Live 'max' 'temp' $CPU '^CPU \(Tctl\/Tdie\)$|^CPU Package$') 'celsius' "green:0,orange:80,red:$CPUHOT"
$ids.GpuTemp = 2; Tile 2 'GPU temp' 'GPU core temperature, latest value.' `
    (Live 'max' 'temp' $GPU '^GPU Temperature$') 'celsius' 'green:0,orange:75,red:85'
$ids.Fps = 3; Tile 3 'FPS' 'Frame rate of the game running now (HWiNFO PresentMon, desktop apps excluded). "no game" when none runs.' `
    (Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY time(`$__interval) fill(none)" '' $PM) `
    'none' 'red:0,orange:30,green:60' 'no game'
$ids.CpuLoad = 4; Tile 4 'CPU load' 'Total CPU usage (Windows), latest value.' `
    (Q "SELECT mean(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $TF AND ""instance"" = '_Total' GROUP BY time(`$__interval) fill(null)") 'percent' 'blue:0'
$ids.GpuLoad = 5; Tile 5 'GPU load' 'GPU core load, latest value.' `
    (Live 'max' 'usage' $GPU '^GPU Core Load$|^GPU Utilization$') 'percent' 'blue:0'
$ids.GpuPower = 6; Tile 6 'GPU power' 'GPU board power, latest value.' `
    (Live 'max' 'power' $GPU '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$') 'watt' 'blue:0'
$ids.CpuPower = 7; Tile 7 'CPU power' 'CPU package power (PPT on AMD), latest value.' `
    (Live 'max' 'power' $CPU '^CPU PPT$|^CPU Package Power$') 'watt' 'blue:0'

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
    (& $hide (New-QueryVariable 'host' 'Host' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"'))
    (& $hide (New-QueryVariable 'gpu' 'GPU' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "sensorName" WHERE "host" =~ /^$host$/ AND "sensorName" =~ /^d?GPU \[#[0-9]+\]: /' '/^(d?GPU \[#[0-9]+\]):/' -Refresh 2))
)
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables $variables -From 'now-5m' -Refresh '5s' `
    -Tags @('wintelefluxana', 'case-display', 'kiosk') `
    -Description "Live tiles for a small screen ($Shape layout). Open with ?kiosk&autofitpanels; add &var-host=<PC> when several PCs report. Generated by wintelefluxana."
$dash.graphTooltip = 0
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
Write-Host "Case display dashboard written to $OutFile ($($panels.Count) tiles, $Shape)"
