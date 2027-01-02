<#
.SYNOPSIS
Generates the "All PCs" overview dashboard: every PC that reports to the database side by side, with
links to each PC's own dashboard (classic JSON model, Grafana 10+).

.DESCRIPTION
With a shared Grafana, install.ps1 sends each PC its own dashboard (New-Dashboard.ps1 -HostName, or
New-SensorDashboard.ps1 for 2.0), built from that PC's hardware. This overview is shared by all of them:
it shows only what every PC has (when each last sent data, CPU and GPU temperature, load and power, game
FPS, crash and fault events), one line per PC, so it needs no hardware profile and never loses a panel
when another PC installs. Its menu and the list at the top open each PC's dashboard (Grafana finds them
by the tag the per-PC dashboards carry, so the links work behind a proxy too).

1.x PCs write the measurement hwinfo, 2.0 PCs write wtf_sensor and wtf_collector_health. A panel that
reads sensors asks both: query A the 1.x data, query B the 2.0 data. A query on a measurement the
database does not have answers with nothing, not with an error. InfluxDB cannot merge two measurements
into one series, so the panel's transformations do: one row, tile or line per PC, also for a PC that was
upgraded from 1.x to 2.0 (tests/grafana-data runs them with Grafana's own code).

-IncludeLinux adds what Linux PCs have under other names: their CPU load, and games without .exe in the name. A Linux PC's setup
makes the overview with it. All PCs share the one overview, and the last one to send it decides what is in it.

The uid and title are not those of the 1.x overview (wintelefluxana-overview): a 1.x installer on the same
Grafana sends that one, which reads 1.x data only, and would replace this one. The title differs too, because
older Grafana versions refuse two dashboards of one title in a folder.

.EXAMPLE
.\New-OverviewDashboard.ps1 -OutFile ..\output\overview.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Title = 'All PCs',
    [string]$Uid = 'wintelefluxana-overview2',
    [string]$Datasource = 'PC Metrics',
    [double[]]$IntervalSeconds = @(10, 1),   # this install's Telegraf and HWiNFO intervals: where graph lines break
    [switch]$IncludeLinux       # Linux PCs report to this database too (source "kernel")
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
Initialize-DashboardKit -NoPrune -IntervalSeconds $IntervalSeconds     # only readings every PC has: nothing to prune

$HOSTF = '"host" =~ /^$host$/'
$TF = '$timeFilter AND ' + $HOSTF
$BYHOST = 'GROUP BY time($__interval), "host" fill(null)'
$CPU0 = '"sensorName" =~ /^CPU \[#0\]: /'
$GPU0 = '"sensorName" =~ /^d?GPU \[#0\]: /'        # the first GPU of each PC
$EXC = (Get-DefaultPresentMonExclude) -join '|'
$GAME = '"sensorName" =~ /^PresentMon \[.+\.exe\]$/ AND "sensorName" !~ /^PresentMon \[(' + $EXC + ')\.exe\]$/'
$CRASHSRC = '/^(nvlddmkm|amdkmdag|Display|Microsoft-Windows-WHEA-Logger|Microsoft-Windows-Kernel-Power|EventLog|Application Error|Application Hang)$/'
$FRESH_MAP = @((RangeMap 0.5 1000000000000 'OK' 'green' 0), (ValueMap @{ '0' = @('NO RECENT DATA', 'red') }))
# The same selections in 2.0 data (docs/data-model.md): the first CPU and GPU, the process tag for games.
$CPU0_2 = '"component" = ''cpu'' AND "cpuIndex" = ''0'''
$GPU0_2 = '"component" = ''gpu'' AND "gpuIndex" = ''0'''
$GAME_2 = '"process" =~ /\.exe$/ AND "process" !~ /^(' + $EXC + ')\.exe$/'
if ($IncludeLinux) { $GAME_2 = '("source" = ''kernel'' OR (' + $GAME_2 + '))' }
$LOAD_KERNEL = "$CPU0_2 AND ""reading"" = 'cpu_total_usage' AND ""source"" = 'kernel'"
function PerPc([string]$agg, [string]$field, [string]$sensor, [string]$readings, [string]$where2) {
    Q "SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $TF AND $sensor AND ""readingName"" =~ /$readings/ $BYHOST" '$tag_host'
    Q "SELECT $agg(""value"") FROM ""wtf_sensor"" WHERE $TF AND $where2 $BYHOST" '$tag_host'
}

# ------------------------------------------------------------------ one row, tile or line per PC out of both queries
# Every series arrives with its host as its name (the alias). seriesToRows puts them all in one table (time, PC,
# value), also when there is only one series, which Merge would leave as it is.
function Step([string]$id, $options = [ordered]@{}) { [ordered]@{ id = $id; options = $options } }
function SortStep([string[]]$fields) { Step 'sortBy' ([ordered]@{ sort = @($fields | ForEach-Object { [ordered]@{ field = $_ } }) }) }
function GroupStep([string[]]$by, [string]$of, [string]$how) {
    $f = [ordered]@{}; foreach ($b in $by) { $f[$b] = [ordered]@{ operation = 'groupby'; aggregations = @() } }
    $f[$of] = [ordered]@{ operation = 'aggregate'; aggregations = @($how) }
    Step 'groupBy' ([ordered]@{ fields = $f })
}
function MatrixStep([string]$value) { Step 'groupingToMatrix' ([ordered]@{ columnField = 'Metric'; rowField = 'Time'; valueField = $value; emptyValue = 'null' }) }
# Graphs: a PC has a null in one query for each interval it has a value in the other (before and after its upgrade);
# lastNotNull keeps the value, and keeps a null where neither has one, so gaps stay gaps. Then one column per PC.
$LINES = @((Step 'seriesToRows'), (GroupStep 'Time', 'Metric' 'Value' 'lastNotNull'), (SortStep 'Time', 'Metric'), (MatrixStep 'Value (lastNotNull)'))
# Tiles: one numeric column per PC, the stat panel takes the higher of the two queries' counts.
$TILES = @((Step 'seriesToRows'), (SortStep 'Metric'), (MatrixStep 'Value'))
# Table: the newer of the two times.
$LASTSEEN = @((Step 'seriesToRows'), (GroupStep 'Metric' 'Time' 'max'),
    (Step 'organize' ([ordered]@{ excludeByName = [ordered]@{}; indexByName = [ordered]@{ Metric = 0; 'Time (max)' = 1 }; renameByName = [ordered]@{ Metric = 'PC'; 'Time (max)' = 'Last data' } })), (SortStep 'PC'))

$tag = Get-PcDashboardTag
$script:list = [ordered]@{ id = 1; type = 'dashlist'; title = 'Dashboards of each PC'
    description = 'Each PC''s own dashboards, made by its install from its hardware. They are in the folder WTFA, in a folder named after the PC. A PC that is not listed has not sent its dashboard to this Grafana (install.ps1 -Upgrade -GrafanaUrl ..., or import its output\dashboard.json).' + $(if ($IncludeLinux) { ' On a Linux PC, run setup again.' })
    options = [ordered]@{ showStarred = $false; showRecentlyViewed = $false; showSearch = $true; showHeadings = $false; maxItems = 50; query = ''; tags = @($tag); keepTime = $true; includeVars = $false } }
# One row per PC with its newest values, out of one query per column and generation: without the time, the PC's name is all
# that the answers have in common, and Merge joins them by it. A PC is on 1.x or on 2.0 at any one moment.
$NOW5 = "$HOSTF AND time > now() - 5m"; $BYPC = 'GROUP BY "host"'
$cols = @(
    , @('Collecting', "SELECT count(""temp"") AS ""Collecting"" FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 3m $BYPC"); , @('Collecting', "SELECT sum(""written"") AS ""Collecting"" FROM ""wtf_collector_health"" WHERE $HOSTF AND time > now() - 3m $BYPC")
    foreach ($c in @(@('CPU', 'temp', $CPU0, '^CPU \(Tctl\/Tdie\)$|^CPU Package$', "$CPU0_2 AND ""reading"" = 'cpu_package_temperature'"), @('GPU', 'temp', $GPU0, '^GPU Temperature$', "$GPU0_2 AND ""reading"" = 'gpu_temperature'"),
            @('GPU load', 'usage', $GPU0, '^GPU Core Load$|^GPU Utilization$', "$GPU0_2 AND ""reading"" = 'gpu_core_usage'"))) {
        , @($c[0], "SELECT last(""$($c[1])"") AS ""$($c[0])"" FROM ""hwinfo"" WHERE $NOW5 AND $($c[2]) AND ""readingName"" =~ /$($c[3])/ $BYPC"); , @($c[0], "SELECT last(""value"") AS ""$($c[0])"" FROM ""wtf_sensor"" WHERE $NOW5 AND $($c[4]) $BYPC")
    }
    , @('CPU load', "SELECT last(""Percent_Processor_Time"") AS ""CPU load"" FROM ""win_cpu"" WHERE $NOW5 AND ""instance"" = '_Total' $BYPC")
    if ($IncludeLinux) { , @('CPU load', "SELECT last(""value"") AS ""CPU load"" FROM ""wtf_sensor"" WHERE $NOW5 AND $LOAD_KERNEL $BYPC") }
    , @('Game FPS', "SELECT last(""other"") AS ""Game FPS"" FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 1m AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' $BYPC"); , @('Game FPS', "SELECT last(""value"") AS ""Game FPS"" FROM ""wtf_sensor"" WHERE $HOSTF AND time > now() - 1m AND ""component"" = 'other' AND ""reading"" = 'framerate_presented_avg' AND $GAME_2 $BYPC")
    , @('Crashes and faults', "SELECT count(""Message"") AS ""Crashes and faults"" FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ $CRASHSRC $BYPC")
)
$order = [ordered]@{ host = 0; Collecting = 1; CPU = 2; GPU = 3; 'CPU load' = 4; 'GPU load' = 5; 'Game FPS' = 6; 'Crashes and faults' = 7 }
$units = @(foreach ($u in @('CPU', 'celsius'), @('GPU', 'celsius'), @('CPU load', 'percent'), @('GPU load', 'percent'), @('Game FPS', 'none')) { Ov 'byName' $u[0] ([ordered]@{ unit = $u[1]; decimals = 0 }) })
TableP 4 'Each PC now' 'Each PC''s newest values (last 5 minutes; frame rate: last minute), and its crashes and faults in the selected range. Click a PC for its folder and dashboards. An empty field: no value. A PC that sent nothing in the last 5 minutes has at most its crashes here: "Last data from each PC" lists it.' @(
    foreach ($c in $cols) { Q $c[1] '' $true 'table' }
) @(@(Ov 'byName' 'PC' ([ordered]@{ links = @([ordered]@{ title = 'Dashboards of this PC'; url = 'dashboards?query=${__value.text}' }) })
        Ov 'byName' 'Collecting' ([ordered]@{ mappings = @((RangeMap 0.5 1000000000000 'Yes' 'green' 0), (ValueMap @{ '0' = @('No readings', 'red') })); 'custom.cellOptions' = [ordered]@{ type = 'color-text' } })) + $units) @(
    (Step 'organize' ([ordered]@{ excludeByName = [ordered]@{ Time = $true } })), (Step 'merge'), (Step 'organize' ([ordered]@{ indexByName = $order; renameByName = [ordered]@{ host = 'PC' } })), (SortStep 'PC'))
TableP 2 'Last data from each PC (30 days)' 'When each PC last sent sensor data. A PC missing here sent nothing in 30 days.' @(
    Q "SELECT last(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 30d GROUP BY ""host""" '$tag_host'
    Q "SELECT last(""written"") FROM ""wtf_collector_health"" WHERE $HOSTF AND ""written"" > 0 AND time > now() - 30d GROUP BY ""host""" '$tag_host'
) @() $LASTSEEN
StatP 3 'Collecting now (last 3 min)' 'OK = sensor data from that PC arrived in the last 3 minutes. NO RECENT DATA = the 2.0 collector on that PC runs but has written no readings in that time. Only PCs that sent something recently are shown; the table beside it lists the others.' @(
    Q "SELECT count(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 3m GROUP BY ""host""" '$tag_host'
    Q "SELECT sum(""written"") FROM ""wtf_collector_health"" WHERE $HOSTF AND time > now() - 3m GROUP BY ""host""" '$tag_host'
) 'none' 'red:0,green:1' 'max' 'NO DATA' @() 'value_and_name' $FRESH_MAP
TS 10 'CPU temperature' 'Per PC: Tctl/Tdie on AMD, Package on Intel (peak per interval).' @(PerPc 'max' 'temp' $CPU0 '^CPU \(Tctl\/Tdie\)$|^CPU Package$' "$CPU0_2 AND ""reading"" = 'cpu_package_temperature'") 'celsius'
TS 11 'GPU temperature' 'Per PC, its first GPU: core temperature (peak per interval).' @(PerPc 'max' 'temp' $GPU0 '^GPU Temperature$' "$GPU0_2 AND ""reading"" = 'gpu_temperature'") 'celsius'
TS 12 'CPU load' $(if ($IncludeLinux) { 'Per PC: total CPU usage.' } else { 'Per PC: total CPU usage (Windows).' }) @(
    Q "SELECT mean(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $TF AND ""instance"" = '_Total' $BYHOST" '$tag_host'
    if ($IncludeLinux) { Q "SELECT mean(""value"") FROM ""wtf_sensor"" WHERE $TF AND $LOAD_KERNEL $BYHOST" '$tag_host' }
) 'percent' 0 100
TS 13 'GPU load' 'Per PC, its first GPU: core load.' @(PerPc 'max' 'usage' $GPU0 '^GPU Core Load$|^GPU Utilization$' "$GPU0_2 AND ""reading"" = 'gpu_core_usage'") 'percent' 0 100
TS 14 'GPU power' 'Per PC, its first GPU: board power (peak per interval).' @(PerPc 'max' 'power' $GPU0 '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$' "$GPU0_2 AND ""reading"" =~ /^(gpu_power|total_board_power_tbp_power|gpu_asic_power)`$/") 'watt' 0
TS 15 'CPU power' 'Per PC: package power (PPT on AMD; peak per interval).' @(PerPc 'max' 'power' $CPU0 '^CPU PPT$|^CPU Package Power$' "$CPU0_2 AND ""reading"" =~ /^(cpu_ppt_power|cpu_package_power)`$/") 'watt' 0
TS 16 'Game FPS (sampled)' $(if ($IncludeLinux) { 'Per PC: the frame rate of games (desktop apps excluded). Gaps = no game running, or a PC whose game readings are off.' } else { 'Per PC: the frame rate PresentMon reports for games (desktop apps excluded). Gaps = no game running, or a PC whose game readings are off.' }) @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' $BYHOST" '$tag_host'
    Q "SELECT mean(""value"") FROM ""wtf_sensor"" WHERE $TF AND ""component"" = 'other' AND ""reading"" = 'framerate_presented_avg' AND $GAME_2 $BYHOST" '$tag_host'
) 'none' 0
TableP 17 'Crash and fault events (range)' ('Per PC: GPU driver faults, hardware errors (WHEA), app crashes and hangs, unexpected restarts in the selected range. Open the PC''s dashboard for which ones and when.' + $(if ($IncludeLinux) { ' From the Windows event log: a Linux PC has none here.' })) @(
    Q "SELECT count(""Message"") AS ""events"" FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ $CRASHSRC GROUP BY ""host""" '' $true 'table'
) @() @([ordered]@{ id = 'organize'; options = [ordered]@{ excludeByName = [ordered]@{ Time = $true }; renameByName = [ordered]@{ host = 'PC' } } })

$p = Get-DashboardPanels
$p['p1'] = $script:list
$p['p3'].transformations = $TILES
foreach ($id in @(10, 11, 13, 14, 15, 16) + @(if ($IncludeLinux) { 12 })) { $p["p$id"].transformations = $LINES }
$panels = New-DashboardLayout @(
    @{ Title = 'PCs'; Lines = @(@(, @(4, 24, 7)), @(@(1, 9, 8), @(2, 8, 8), @(3, 7, 8))) }
    @{ Title = 'Side by side (one line per PC)'; Lines = @(@(@(10, 1, 8), @(11, 1, 8)), @(@(12, 1, 8), @(13, 1, 8)), @(@(14, 1, 8), @(15, 1, 8)), @(@(16, 1, 8), @(17, 1, 8))) }
)
# A PC with the 2.0 collector that has written no reading yet has a health line only.
$hostVar = New-QueryVariable 'host' 'PCs' 'SHOW TAG VALUES FROM "hwinfo", "wtf_sensor", "wtf_collector_health" WITH KEY = "host"' -Multi -IncludeAll
$hostVar.current = [ordered]@{ selected = $true; text = @('All'); value = @('$__all') }
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables @((New-DatasourceVariable $Datasource), $hostVar) `
    -Tags @('wintelefluxana', $tag) -Links @(New-PcDashboardLink) -From 'now-24h' -Refresh '1m' `
    -Description 'Every PC that reports to this database, side by side (wintelefluxana). Each PC has its own dashboard for the details.'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
Write-Host "Overview dashboard written to $OutFile ($(@($panels | Where-Object type -ne 'row').Count) panels)"
