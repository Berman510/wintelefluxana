<#
.SYNOPSIS
Generates a PC's 2.0 "PC Health & Performance" Grafana dashboard (classic JSON model, Grafana 10+)
from its 2.0 hardware profile (hardware-profile.json with SchemaVersion 2, SensorProfile.psm1).

.DESCRIPTION
The 2.0 counterpart of New-Dashboard.ps1, with the same rows and look. It reads the measurement wtf_sensor
(docs/data-model.md), which the 2.0 collector writes from LibreHardwareMonitor or HWiNFO alike, so a PC needs
only one of them. A Linux PC's collector writes the same measurement (source "kernel"). What only Windows records (the event log,
changes, nvidia-smi) is left out for it, and the texts fit Linux. The profile's source decides, not where this runs.

The panels come from the readings the profile lists, and only from those:
- A panel is made when at least one of its readings had a value when the PC's sensors were scanned
  (hasValue). Its other readings are in its queries, so they appear once they report.
- Fan controllers, power meters, power supplies and other devices get panels of their own.
- Every reading without a place above is in the collapsed row "All other sensors", by part and unit. Readings
  that never had a value and share no panel with one that did are listed there by name.

With -HostName, it is that PC's own dashboard: the host is fixed (no Host dropdown), the uid comes from the name
(Get-PcDashboardUid -Sensor) unless -Uid is given, the title ends with the name, and a menu links the All PCs
overview and the other PCs' dashboards. It never has the uid of the PC's 1.x dashboard, so it does not replace it.
-LinkHistory adds a menu with the 1.x dashboards, for a PC that was upgraded from 1.x.

With the profiles of several PCs (-ProfilePath a.json, b.json), a panel is kept when any of them has a reading for it.

-ChoicesPath (sensor-choices.json, docs/sensor-choices.md) leaves out the sensors that are not collected or hidden, and the
hidden panels. The rest stays as it is without choices: no other sensor moves to another panel or gets another name.
-CatalogPath writes what there is to choose from: every sensor and every panel, whatever is off.

Variables:
  $ds   - the InfluxDB (InfluxQL) datasource
  $host - the Telegraf host tag
  $gpu  - the GPU by its index (gpuIndex); left out when the PC has no GPU readings

.EXAMPLE
.\New-SensorDashboard.ps1 -ProfilePath ..\output\hardware-profile.json -OutFile ..\output\dashboard.json -HostName MY-GAMING-PC
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Title = 'PC Health & Performance',
    [string]$Uid   = 'wintelefluxana-gaming2',
    [string]$HostName,       # this PC's own dashboard: the host fixed to this Telegraf host tag
    [switch]$LinkHistory,    # this PC was upgraded from 1.x: link the 1.x dashboards, which keep its history
    [switch]$FrameCapture,   # benchmarks capture every frame (install.ps1 -FrameCapture): add the exact FPS and frame-time columns
    [string]$Datasource = 'PC Metrics',   # Grafana datasource selected by default in the InfluxDB dropdown
    [ValidateRange(0.001, 3600)][double]$CollectionIntervalSeconds = 10,  # Telegraf [agent] interval, which is also how often the 2.0 collector reads the sensors
    [string]$ChoicesPath,    # sensor-choices.json; no such file: nothing is off. One that cannot be used is an error
    [string]$CatalogPath     # where to write the list of sensors and panels to choose from
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global      # also for the caller, as in New-Dashboard.ps1
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global
Import-Module (Join-Path $PSScriptRoot 'SharedPanels.psm1') -Force      # panels that do not depend on the sensor source; after DashboardKit
Import-Module (Join-Path $PSScriptRoot 'SensorQuery.psm1') -Force       # queries on wtf_sensor; after DashboardKit
Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SensorChoices.psm1')       # without -Force, which would take it from an installer that uses it
. (Join-Path $PSScriptRoot 'ReadingSchema.ps1')       # $ReadingComponents
$Profiles = @($ProfilePath | ForEach-Object { Read-SensorProfile -Path $_ })
$HOSTF = '"host" =~ /^$host$/'
$TF = '$timeFilter AND ' + $HOSTF
$KERNEL = Test-KernelProfile $Profiles
function T([string]$Windows, [string]$Linux) { if ($KERNEL) { $Linux } else { $Windows } }
$choices = if ($ChoicesPath) { Read-SensorChoice -Path $ChoicesPath } else { New-SensorChoice }
$hide = @($choices.NotCollected) + @($choices.HiddenSensors)
Initialize-DashboardKit -TimeFilter $TF -IntervalSeconds $CollectionIntervalSeconds -HiddenPanel $choices.HiddenPanels
Initialize-SensorQuery -SensorProfile $Profiles -TimeFilter $TF -Hide $hide

$NV     = [bool]@($Profiles | Where-Object { $_.Gpu.NvidiaSmi }).Count
$CPUHOT = if (@($Profiles | Where-Object { $_.Cpu.Vendor -ne 'Intel' }).Count -eq 0) { 100 } else { 95 }
$DASHED = [ordered]@{ fill = 'dash'; dash = @(10, 10) }
$REDLINE = [ordered]@{ 'custom.lineStyle' = $DASHED; 'custom.fillOpacity' = 0; color = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } }
$OKBAD_MAP = @((ValueMap @{ '0' = @('OK', 'green') }), (RangeMap 0.5 1000000000 'FAIL' 'red' 1))
$FRESH_MAP = @((RangeMap 0.5 1000000000000 'OK' 'green' 0), (ValueMap @{ '0' = @('NO RECENT DATA', 'red') }))
# A Thermal Grizzly WireView is an add-on with LibreHardwareMonitor and an "other" device with HWiNFO.
$WIREVIEW = '(?i)wireview'
function WV([string]$Unit, [string]$Reading) {
    foreach ($component in 'addon', 'other') { $s = SR $component $Unit $Reading -Sensor $WIREVIEW; if ($s.HasValue) { return $s } }
    SR 'addon' $Unit $Reading -Sensor $WIREVIEW
}
# A limit drawn next to sensors it is compared with: on its own, once those are hidden, it is no reason for a panel.
function Limit($Query) { $Query.Weak = $true; $Query }

# ======================================================================== 0. COLLECTOR / PIPELINE HEALTH
StatP 1001 'Pipeline status (last 3 min)' 'Fresh = data from this PC arrived in the last 3 minutes, regardless of the time picker. NO RECENT DATA / "No data" = stale or missing. Telegraf fresh and sensors stale = the sensor source gave no values; both stale = Telegraf, the PC or the network is down. "Last seen" says how long ago.' @(
    Q "SELECT sum(""written"") FROM ""wtf_collector_health"" WHERE $HOSTF AND time > now() - 3m" 'Sensors'
    Q "SELECT count(""metrics_gathered"") FROM ""internal_agent"" WHERE $HOSTF AND time > now() - 3m" 'Telegraf collector'
    Q "SELECT count(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $HOSTF AND time > now() - 3m" 'Windows counters' (-not $KERNEL)
) 'none' 'red:0,green:1' 'lastNotNull' 'NO DATA' @() 'value_and_name' $FRESH_MAP
StatP 1002 'Last seen' ('Time of the newest point from each source for this PC (searches the last 30 days).' + (T ' Windows events are sparse: days without one are normal.' '')) @(
    Q "SELECT last(""written"") FROM ""wtf_collector_health"" WHERE $HOSTF AND ""written"" > 0 AND time > now() - 30d" 'Sensors' $true 'table'
    Q "SELECT last(""metrics_gathered"") FROM ""internal_agent"" WHERE $HOSTF AND time > now() - 30d" 'Telegraf' $true 'table'
    Q "SELECT last(""Message"") FROM ""win_eventlog"" WHERE $HOSTF AND time > now() - 30d" 'Windows event' (-not $KERNEL) 'table'
) 'dateTimeFromNow' 'text:0' 'lastNotNull' 'never (30 d)' @() 'value_and_name' @() '/^Time$/'
Set-TimeFieldName 1002 $(if ($KERNEL) { 'Sensors', 'Telegraf' } else { 'Sensors', 'Telegraf', 'Windows event' })
Add-CollectorPanel -TimeFilter $TF -CollectionIntervalSeconds $CollectionIntervalSeconds -Kernel:$KERNEL
TS 1008 'Sensor values per interval (0 = gap)' 'Number of sensor values the collector wrote per interval. Zero or a missing stretch = a gap: the sensor source gave no values, or the PC or collector was off.' @(
    Q "SELECT sum(""written"") FROM ""wtf_collector_health"" WHERE $TF GROUP BY time(`$__interval) fill(0)" 'Sensor values'
) 'short' 0 $null 'red:0,green:1' @() (TSCustom 'bars' 60)

# ======================================================================== 1. OVERVIEW
# Frame rates (PresentMon on Windows): a stored series' sensor carries the process name, so queries select by component, reading,
# unit and process. The profile lists the kinds of readings only.
$gameIds = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)      # kind of reading -> its id for choices
foreach ($r in Get-ProfileGameReading $Profiles) { $gameIds["$($r.component)|$($r.unit)|$($r.reading)"] = Get-SensorChoiceId -Reading $r }
$gameKinds = @($gameIds.Keys)
$GAMES = Get-GameFilter $Profiles
$gamesPlaced = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
function GameHas([string]$Unit, [string]$Reading) { $gameKinds -ccontains "other|$Unit|$Reading" }
function GameShown([string]$Kind) { $hide -cnotcontains $gameIds[$Kind] }
function GameQ([string]$Component, [string]$Unit, [string[]]$Reading, [string]$Query, [string]$Alias = '', [string]$Format = 'time_series') {
    <# A query on readings of the games, with {where} where its filter goes. Dropped when all of them are hidden. #>
    $kinds = @($Reading | ForEach-Object { "$Component|$Unit|$_" })
    foreach ($k in $kinds) { $null = $gamesPlaced.Add($k) }
    $shown = @($Reading | Where-Object { GameShown "$Component|$Unit|$_" })
    $where = if ($shown.Count) { "$TF AND ""component"" = $(ConvertTo-InfluxText $Component) AND $(Get-SensorMatch 'reading' $shown) AND ""unit"" = $(ConvertTo-InfluxText $Unit) AND $GAMES" }
    $q = Q $Query.Replace('{where}', $where) $Alias ([bool]$shown.Count) $Format
    $q.Sensors = @($kinds | ForEach-Object { $gameIds[$_] }); $q.Cut = $shown.Count -lt $Reading.Count
    $q
}
function GameGraph([string]$Agg, [string]$Unit, [Collections.IDictionary]$Labels) {
    foreach ($r in $Labels.Keys) {
        if (GameHas $Unit $r) { GameQ 'other' $Unit $r "SELECT $Agg(""value"") FROM ""wtf_sensor"" WHERE {where} GROUP BY time(`$__interval), ""process"" fill(null)" "`$tag_process $($Labels[$r])" }
    }
}
$FPS = 'framerate_presented_avg'; $LOW = 'framerate_presented_1_low'
$hasFps = GameHas 'fps' $FPS; $hasLow = $hasFps -and (GameHas 'fps' $LOW)
# How long a game was played is the number of its samples: of the FPS, or of the 1% low when the FPS are hidden.
$countLow = $hasLow -and -not (GameShown "other|fps|$FPS")
# One game per stat, however many were played in the range: the one with the most samples (played longest), named under
# the value. Every game is in "Games in this range" (204) and the FPS graph.
$GAMENAME = '^(.+)\.exe$'
function Set-TopGameStat([int]$Id) {
    $p = (Get-DashboardPanels)["p$Id"]
    if (-not $p) { return }
    $p.transformations = @(
        [ordered]@{ id = 'merge'; options = [ordered]@{} }
        [ordered]@{ id = 'sortBy'; options = [ordered]@{ sort = @([ordered]@{ field = 'samples'; desc = $true }) } }
        [ordered]@{ id = 'limit'; options = [ordered]@{ limitField = 1 } }
        [ordered]@{ id = 'rowsToFields'; options = [ordered]@{ mappings = @(
            [ordered]@{ fieldName = 'process'; handlerKey = 'field.name' }, [ordered]@{ fieldName = 'fps'; handlerKey = 'field.value' }, [ordered]@{ fieldName = 'samples'; handlerKey = '__ignore' }, [ordered]@{ fieldName = 'Time'; handlerKey = '__ignore' }) } }
        [ordered]@{ id = 'renameByRegex'; options = [ordered]@{ regex = $GAMENAME; renamePattern = '$1' } })
    $p.options.textMode = 'value_and_name'
}
StatP 101 'Game FPS (sampled)' (T 'Average of the framerate samples (PresentMon) over the selected range, for the game played longest in it (named under the value; every game is in "Games in this range"). Desktop apps (dwm, browsers, launchers...) are excluded; if a non-game app shows up here, add it to PresentMon.Exclude in hardware-profile.json and regenerate.' `
        'Average of the framerate samples over the selected range, for the game played longest in it (named under the value; every game is in "Games in this range").') @(
    if ($hasFps) { GameQ 'other' 'fps' $FPS 'SELECT mean("value") AS "fps", count("value") AS "samples" FROM "wtf_sensor" WHERE {where} GROUP BY "process"' '' 'table' }
) 'suffix: FPS' 'red:0,orange:30,green:60' 'lastNotNull' 'no game'
Set-TopGameStat 101
StatP 102 '1% low FPS (sampled)' ('Average of the sampled 1%-low framerate (each sample covers the last few seconds), for the game played longest in the range. It approximates, but is NOT, the true 1% low of the whole range (that needs every frame' + (T ': a benchmark session with frame capture gives exact session values' ': a benchmark gives the exact value') + '). A big gap to the average FPS means stutter.') @(
    if ($hasLow) {
        foreach ($r in @($FPS) + @(if ($countLow) { $LOW })) { Limit (GameQ 'other' 'fps' $r 'SELECT count("value") AS "samples" FROM "wtf_sensor" WHERE {where} GROUP BY "process"' '' 'table') }
        GameQ 'other' 'fps' $LOW 'SELECT mean("value") AS "fps" FROM "wtf_sensor" WHERE {where} GROUP BY "process"' '' 'table'
    }
) 'suffix: FPS' 'red:0,orange:30,green:60' 'lastNotNull' 'no game'
Set-TopGameStat 102
if ($KERNEL) {
    # What the kernel counts of it. Crashes and driver faults are in the system log, which is not collected yet.
    StatP 104 'PCIe errors, GPU link' ('Errors the kernel counted on the graphics cards'' PCIe links (AER: correctable, non-fatal and fatal ones). Should be 0. Repeated ones point to the card''s seating, a riser cable or the slot; a single corrected error is not proof of a fault.' + (Get-CoverageNote)) @(
        Get-LinkErrorQuery 'GPU $tag_gpuIndex' -PerGpu
    ) 'none' 'green:0,red:1'
} else { Add-CrashStatPanel -TimeFilter $TF }
Add-NvidiaLinkPanel -TimeFilter $TF -HasNvidiaSmi $NV
StatP 108 'Peak power' ('Highest GPU and CPU package power in the range' + (T ', and the GPU''s current power limit as reported by the driver (nvidia-smi)' '') + '. A GPU that does not report its board power shows its core''s.') @(
    SVal 'max' (SR 'gpu' 'watt' 'gpu_power') 'GPU'
    Get-FirstSensorSet 'gpu' 'watt' 'gpu_power', 'gpu_core_power' | Where-Object { $_.Names -ccontains 'gpu_core_power' } | ForEach-Object { SVal 'max' $_ 'GPU core' }
    Get-FirstSensorSet 'cpu' 'watt' 'cpu_ppt_power', 'cpu_package_power' | ForEach-Object { SVal 'max' $_ 'CPU' }
    Limit (Q "SELECT last(""power_limit"") FROM ""nvidia_smi"" WHERE $TF" 'GPU power limit' $NV)
) 'watt' 'text:0'
$RX_DRIVE_TEMP = 'drive_temperature|drive_temperature_\d+_temperature|temperature_\d+_temperature'
$RX_WV_TEMP = '(?!.*(limit|threshold)).+'
BarP 109 'Peak temperatures (range)' ('Highest reading of each key temperature over the selected range. Zoom the time picker to the minutes before a crash to see whether anything was running hot. Colours are general guidance; each part''s own limit is what matters' + (T ' (GPU: see the slowdown line in GPU temperatures)' '') + '.') @(
    SVal 'max' (SR 'gpu' 'celsius' 'gpu_temperature') 'GPU core'
    SVal 'max' (SR 'gpu' 'celsius' 'gpu_hot_spot_temperature') 'GPU hot spot'
    SVal 'max' (SR 'gpu' 'celsius' 'gpu_memory_junction_temperature') 'GPU mem junction'
    SVal 'max' (SR 'gpu' 'celsius' 'gpu_memory_chip_temperature') 'VRAM module (hottest)'
    SVal 'max' (SR 'cpu' 'celsius' 'cpu_package_temperature') 'CPU'
    SVal 'max' (SR 'cpu' 'celsius' 'cpu_iod_hotspot_temperature') 'CPU IOD hotspot'
    SVal 'max' (SR 'dimm' 'celsius' 'dimm_temperature') 'DIMM (hottest)'
    SVal 'max' (SR 'board' 'celsius' 'board_temperature' @{ probe = 'vrm|vrm_mos|mos' }) 'Motherboard VRM'
    SVal 'max' (SR 'drive' 'celsius' 'drive_temperature') 'SSD (hottest)'
    SVal 'max' (WV 'celsius' $RX_WV_TEMP) 'GPU power connector'
) 'celsius' 0 110 'green:0,orange:80,red:90' @(
    (Ov 'byName' 'GPU power connector' @{ 'thresholds' = (Th 'green:0,orange:60,red:80') })
    (Ov 'byRegexp' '/mem junction|VRAM/' @{ 'thresholds' = (Th 'green:0,orange:90,red:100') })
    (Ov 'byName' 'CPU' @{ 'thresholds' = (Th "green:0,orange:$($CPUHOT - 10),red:$CPUHOT") })
    (Ov 'byName' 'DIMM (hottest)' @{ 'thresholds' = (Th 'green:0,orange:60,red:75') })
    (Ov 'byName' 'SSD (hottest)' @{ 'thresholds' = (Th 'green:0,orange:60,red:70') })
)
# Yes/no readings: 1 while active. HWiNFO gives them the unit "Yes/No" (count), or none.
function Flag([string]$Component, [string]$Reading, [string]$Sensor) {
    foreach ($unit in 'count', 'none') { $s = SR $Component $unit $Reading -Sensor $Sensor; if ($s.HasValue) { $s } }
}
$RX_CORE_THROTTLE = 'core_thermal_throttling|(lp_)?[pe]_core_\d+_thermal_throttling'
$q = @(
    Flag 'gpu' 'performance_limit_power' | ForEach-Object { SVal 'mean' $_ 'GPU power limit' '*100' }
    Flag 'gpu' 'performance_limit_thermal' | ForEach-Object { SVal 'mean' $_ 'GPU thermal limit' '*100' }
    Flag 'gpu' 'throttle_reason_power' | ForEach-Object { SVal 'mean' $_ 'GPU power limit (AMD)' '*100' }
    Flag 'gpu' 'throttle_reason_thermal' | ForEach-Object { SVal 'mean' $_ 'GPU thermal limit (AMD)' '*100' }
    Flag 'gpu' 'performance_limit_max_operating_voltage' | ForEach-Object { SVal 'mean' $_ 'GPU max voltage limit' '*100' }
    Flag 'cpu' 'thermal_throttling_htc' | ForEach-Object { SVal 'mean' $_ 'CPU thermal throttle (HTC)' '*100' }
    Flag 'cpu' 'thermal_throttling_prochot_cpu' | ForEach-Object { SVal 'mean' $_ 'CPU PROCHOT' '*100' }
    Flag 'cpu' 'thermal_throttling_prochot_ext' | ForEach-Object { SVal 'mean' $_ 'PROCHOT external (VRM)' '*100' }
    # Intel reports core throttling per core: share of intervals in which any core throttled.
    Flag 'cpu' $RX_CORE_THROTTLE | ForEach-Object {
        SetQ $_ 'SELECT mean("m")*100 FROM (SELECT max("value") AS "m" FROM "wtf_sensor" WHERE {where} GROUP BY time($__interval)) WHERE $timeFilter' 'CPU core thermal throttling (any core)' }
    Flag 'cpu' 'package_ring_thermal_throttling' | ForEach-Object { SVal 'mean' $_ 'CPU package thermal throttling' '*100' }
)
BarP 110 'Time spent limited / throttling (range)' 'Percent of the received samples in the range in which each limiter was active. Power limiting and hitting the top of the voltage curve are normal behaviour under heavy load, not faults. Thermal throttling or PROCHOT before a crash points to cooling or VRM problems. (GPU "Reliability Voltage" is reported as always on by modern NVIDIA cards and is not shown.)' $q 'percent' 0 100 'green:0,orange:1,red:10' @(
    (Ov 'byRegexp' '/power limit|max voltage/' @{ 'thresholds' = (Th 'green:0,orange:50,red:101') })
)
GaugeP 111 'Peak VRAM used' 'Highest share of the GPU''s memory in use. Near 100% = VRAM exhaustion, which causes stutter and can crash games.' @(
    SVal 'max' (SR 'gpu' 'percent' 'gpu_memory_usage') 'VRAM'
) 'percent' 0 100 'green:0,orange:80,red:95'
GaugeP 112 'Peak commit charge' 'Highest Windows commit charge as % of the commit limit (RAM + page file). At ~100% Windows refuses new allocations, so a crash then is consistent with running out of memory (not proof of it: check the game''s own error). If so, enlarge the page file or close background apps.' @(
    SVal 'max' (SR 'system' 'percent' 'system_virtual_memory_load') 'Commit'
) 'percent' 0 100 'green:0,orange:80,red:90'
GaugeP 113 'Peak RAM used' 'Highest physical memory load in the range.' @(
    SVal 'max' (SR 'system' 'percent' 'system_memory_load') 'RAM'
) 'percent' 0 100 'green:0,orange:85,red:95'
GaugeP 114 'Peak CPU limit use' 'Highest of PPT / TDC / EDC as % of their limits (AMD). 100% = the CPU is held back by a power/current limit, which is normal boost behaviour, not a fault.' @(
    SVal 'max' (SR 'cpu' 'percent' 'cpu_(ppt|tdc|edc)_limit_usage') 'Limit'
) 'percent' 0 100 'green:0,orange:90,red:99'
StatP 115 'Peak pin current' 'Highest current on any single 12V-2x6 pin in the range (Thermal Grizzly WireView). The connector is rated about 9.2 A per pin; one pin near or above that while the others are lower means an uneven load - check the cable and connector seating. Informational: it does not replace the WireView''s own protection.' @(
    SVal 'max' (WV 'ampere' 'pin_\d+_current') 'Peak pin'
) 'amp' 'green:0,orange:8.5,red:9.2' 'lastNotNull' 'n/a'

# ======================================================================== 2. GAMING
$fpsCol = { param($n) Ov 'byName' $n ([ordered]@{ 'unit' = 'suffix: FPS'; 'decimals' = 0; 'custom.cellOptions' = [ordered]@{ type = 'color-text' }; 'thresholds' = (Th 'red:0,orange:30,green:60'); 'color' = [ordered]@{ mode = 'thresholds' } }) }
TableP 204 'Games in this range' "Every game $(T 'PresentMon saw' 'that ran') in the selected range, played longest first: time played (an estimate: the number of samples times the collection interval, $CollectionIntervalSeconds s; gaps in the data count as not played), and the average of its sampled average and 1%-low FPS.$(T ' Desktop apps, browsers and launchers are left out.' '')" @(
    $played = "count(""value"") * $CollectionIntervalSeconds / 60 AS ""Played (est. min)"", "
    if ($hasFps) { GameQ 'other' 'fps' $FPS "SELECT ${played}mean(""value"") AS ""FPS avg"" FROM ""wtf_sensor"" WHERE {where} GROUP BY ""process""" '' 'table' }
    if ($hasLow) { GameQ 'other' 'fps' $LOW "SELECT $(if ($countLow) { $played })mean(""value"") AS ""1% low FPS"" FROM ""wtf_sensor"" WHERE {where} GROUP BY ""process""" '' 'table' }
) @(
    (Ov 'byName' 'process' ([ordered]@{ 'displayName' = 'Game'; 'mappings' = @([ordered]@{ type = 'regex'; options = [ordered]@{ pattern = $GAMENAME; result = [ordered]@{ text = '$1'; index = 0 } } }) }))
    (Ov 'byName' 'Played (est. min)' ([ordered]@{ 'unit' = 'suffix: min'; 'decimals' = 0 }))
    (& $fpsCol 'FPS avg'), (& $fpsCol '1% low FPS')
) @(
    [ordered]@{ id = 'merge'; options = [ordered]@{} }
    [ordered]@{ id = 'organize'; options = [ordered]@{ excludeByName = [ordered]@{ Time = $true }; indexByName = [ordered]@{ process = 0; 'Played (est. min)' = 1; 'FPS avg' = 2; '1% low FPS' = 3 } } }
    [ordered]@{ id = 'sortBy'; options = [ordered]@{ sort = @([ordered]@{ field = 'Played (est. min)'; desc = $true }) } })
# Games: a line breaks after 15 s without frames (loading, menus, alt-tab), or three collection intervals if longer.
$gameGap = [long][math]::Max(15000, 3000 * $CollectionIntervalSeconds)
$gameTs = TSCustom 'line' 10 'none' $gameGap 'auto'
TS 201 'FPS (per game, sampled)' ('Framerate per game (' + (T 'PresentMon; ' '') + 'each point is a value over the game''s recent frames). Presented = frames the game rendered; Displayed = frames actually shown (differs with frame generation/VRR). The 1%/0.1% lows here cover a few seconds each, they are not session-wide percentiles. Gaps = the game was not presenting frames (loading, minimised, hung, crashed)' + (T ' - compare with the red event markers.' '.')) @(
    GameGraph 'mean' 'fps' ([ordered]@{ framerate_presented_avg = 'Presented (avg)'; framerate_presented_1_low = 'Presented (1% low)'; framerate_presented_0_1_low = 'Presented (0.1% low)'; framerate_displayed_avg = 'Displayed (avg)' })
) 'suffix: FPS' 0 $null 'green:0' @() $gameTs
TS 202 'Frame time & pacing (per game, worst per interval)' ('Frame time in ms (lower is better). Avg = typical frame, 99% = the slow frames you feel as stutter' + (T ', Animation Error = pacing irregularity' '') + '. Uses the worst sample per interval so spikes are not averaged away; short single-frame hitches can still be smoothed out.') @(
    GameGraph 'max' 'ms' ([ordered]@{ frame_time_presented_avg = 'Frame time (avg)'; frame_time_presented_99 = 'Frame time (99%)'; animation_error_avg = 'Animation error (avg)' })
) 'ms' 0 $null 'green:0' @() $gameTs
TS 203 'CPU-bound vs GPU-bound (per game)' (T 'PresentMon per-frame timings (averaged). GPU Busy close to the frame time = GPU-bound. CPU Busy close to the frame time with GPU Busy well below (GPU Wait rising) = CPU-bound. A CPU Busy spike with flat GPU Busy = CPU/shader-compile/streaming stutter.' `
        'Per-frame timings (averaged). GPU Busy close to the frame time = the GPU is the limit. Well below it = something else is: the CPU, V-Sync or a frame rate limit. CPU Busy, CPU Wait and GPU Wait are not measured on Linux yet.') @(
    GameGraph 'mean' 'ms' ([ordered]@{ cpu_busy_avg = 'CPU Busy'; gpu_busy_avg = 'GPU Busy'; cpu_wait_avg = 'CPU Wait'; gpu_wait_avg = 'GPU Wait'; frame_time_presented_avg = 'Frame time' })
) 'ms' 0 $null 'green:0' @() (TSCustom 'line' 0 'none' $gameGap 'auto')

# ======================================================================== 3. GPU
TS 301 'GPU temperatures' ('Core, hot spot and memory-junction temperature (peak per interval).' + (T ' Dashed red: the temperature at which the driver starts slowing the GPU (nvidia-smi), when reported.' '') + ' Hot spot more than ~20 C above core suggests poor paste/mount.') @(
    SQ 'max' (SR 'gpu' 'celsius' 'gpu_temperature') 'GPU core'
    SQ 'max' (SR 'gpu' 'celsius' 'gpu_hot_spot_temperature') 'Hot spot'
    SQ 'max' (SR 'gpu' 'celsius' 'gpu_memory_junction_temperature') 'Memory junction'
    SQ 'max' (SR 'gpu' 'celsius' 'gpu_vr_soc_temperature') 'SoC voltage regulator'
    Limit (Q "SELECT last(""temperature_slow_threshold"") FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Slowdown threshold (GPU $tag_index)' ($NV -and (SR 'gpu' 'celsius' '.*').HasValue))
) 'celsius' 0 $null 'green:0' @( (Ov 'byRegexp' '/Slowdown/' $REDLINE) )
TS 302 'GPU power' ((T 'Board power and its rails (peak per interval)' 'Board power (peak per interval)') + (T ', with the power limit the driver currently enforces (dashed, nvidia-smi)' '') + '. Sitting at the limit is normal under heavy load. "% of TDP" (right axis)' + (T '' ' = share of the power limit') + '. Sharp transients just before a black screen/reboot point to PSU or 12V connector issues.') @(
    SQ 'max' (SR 'gpu' 'watt' 'gpu_power') 'GPU power'
    SQ 'max' (SR 'gpu' 'watt' 'gpu_core_power') 'Core'
    SQ 'max' (SR 'gpu' 'watt' 'gpu_soc_power') 'SoC'
    SQ 'max' (SR 'gpu' 'watt' 'gpu_12vhpwr_power|gpu_16_pin_hvpwr_power') '12V-2x6 connector'
    SQ 'max' (SR 'gpu' 'watt' 'gpu_pcie_12v_input_power') 'PCIe slot 12 V'
    SQ 'max' (SR 'gpu' 'watt' 'gpu_core_nvvdd_input_power_sum_power') 'Core (NVVDD) input'
    SQ 'max' (SR 'gpu' 'percent' 'gpu_power_percent_of_tdp') '% of TDP'
    Limit (Q "SELECT last(""power_limit"") FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Power limit (GPU $tag_index)' ($NV -and (SR 'gpu' 'watt' '.*').HasValue))
) 'watt' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/% of TDP/' ([ordered]@{ 'unit' = 'percent'; 'custom.axisPlacement' = 'right'; 'custom.lineStyle' = $DASHED }))
    (Ov 'byRegexp' '/Power limit/' $REDLINE)
)
TS 303 'GPU clocks & core voltage' 'Core/memory clocks (MHz, left) and voltage (right). With an overclock, crashes often follow the highest clock/voltage points; at stock, a sudden clock collapse marks the fault moment.' @(
    SQ 'mean' (SR 'gpu' 'mhz' 'gpu_core_clock') 'Core clock'
    SQ 'mean' (SR 'gpu' 'mhz' 'gpu_effective_clock') 'Effective clock'
    SQ 'mean' (SR 'gpu' 'mhz' 'gpu_memory_clock') 'Memory clock'
    SQ 'mean' (SR 'gpu' 'mhz' 'gpu_video_clock') 'Video clock'
    SQ 'mean' (SR 'gpu' 'mhz' 'gpu_soc_clock') 'SoC clock'
    SQ 'mean' (SR 'gpu' 'volt' 'gpu_core_voltage') 'Core voltage'
    SQ 'mean' (SR 'gpu' 'volt' 'gpu_soc_voltage') 'SoC voltage'
) 'suffix: MHz' 0 $null 'green:0' @( (Ov 'byRegexp' '/voltage/' ([ordered]@{ 'unit' = 'volt'; 'custom.axisPlacement' = 'right' })) )
TS 304 'GPU utilization' ((T 'Core load, memory-controller load, PCIe bus load and video engine use.' 'Core load, memory-controller load and video engine use.') + ' Core load well below 100% while FPS is low = CPU-bound or engine-limited.') @(
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_core_usage') 'Core load'
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_memory_controller_usage') 'Memory controller load'
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_bus_usage') 'Bus load'
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_d3d_usage') 'D3D usage'
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_video_engine_usage') 'Video engine load'
) 'percent' 0 100 'green:0'
$vram = SR 'gpu' 'bytes' 'gpu_memory_used|gpu_d3d_dedicated_memory_used|gpu_memory_usage'
$vramTotal = SR 'gpu' 'bytes' 'gpu_memory_total'
TS 305 'VRAM in use' 'GPU memory in use (peak per interval), with the total (dashed). Getting close to the total = VRAM exhaustion (stutter, texture pop-in, possible crash).' @(
    SQ 'max' (SR 'gpu' 'bytes' 'gpu_memory_used') 'Memory used'
    SQ 'max' (SR 'gpu' 'bytes' 'gpu_memory_usage') 'Memory in use'
    SQ 'max' (SR 'gpu' 'bytes' 'gpu_d3d_dedicated_memory_used') 'Dedicated memory used (D3D)'
    if ($vram.HasValue) {
        SQ 'last' $vramTotal 'Total VRAM'
        # nvidia-smi gives MiB.
        Limit (Q "SELECT last(""memory_total"") * 1048576 FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Total VRAM (GPU $tag_index)' ($NV -and -not $vramTotal.HasValue))
    }
) 'bytes' 0 $null 'green:0' @( (Ov 'byRegexp' '/Total VRAM/' $REDLINE) )
BarP 306 'VRAM module temps (peak in range)' 'Peak temperature of each memory module. One module much hotter than the rest = thermal pad/contact problem.' @(
    SVal 'max' (SR 'gpu' 'celsius' 'gpu_memory_chip_temperature') 'Module $tag_chip' -PerInstance
) 'celsius' 0 110 'green:0,orange:90,red:100'
$limits = [ordered]@{ performance_limit_power = 'Power'; performance_limit_thermal = 'Thermal'; performance_limit_max_operating_voltage = 'Max operating voltage'; performance_limit_utilization = 'Utilization'
    throttle_reason_power = 'Throttle: power'; throttle_reason_thermal = 'Throttle: thermal'; throttle_reason_current = 'Throttle: current' }
$q = @(
    foreach ($r in $limits.Keys) { Flag 'gpu' $r | ForEach-Object { SQ 'max' $_ $limits[$r] } }
    Flag 'gpu' 'performance_limit_reliability_voltage' | ForEach-Object { SQ 'max' $_ 'Reliability voltage (normal)' '*2' }
)
StateP 307 'GPU limit reasons' 'What caps GPU boost at each moment (red = active, empty = no data). Power = power limit; Thermal = temperature limit; Max operating voltage = top of the V/F curve; Utilization = GPU not fully loaded (CPU-bound or menu/loading). AMD GPUs report throttling by power, temperature or current (electrical limit). Power and voltage limits are normal under load. Reliability voltage is blue: modern NVIDIA cards report it as active all the time, even at idle; it is not a problem.' $q
TS 309 'GPU PCIe traffic' 'Data moved over the GPU''s PCIe link per second: received by the GPU (Rx) and sent by it (Tx). It shows how busy the link is, not whether it has errors.' @(
    SQ 'mean' (SR 'gpu' 'bytes_per_second' 'gpu_pcie_rx_rate') 'Rx'
    SQ 'mean' (SR 'gpu' 'bytes_per_second' 'gpu_pcie_tx_rate') 'Tx'
) 'Bps' 0 $null 'green:0'

# ======================================================================== 3b. GPU POWER CONNECTOR (Thermal Grizzly WireView Pro II)
$WVNOTE = ' Software monitoring is informational: it cannot guarantee electrical safety and does not replace the WireView''s own alarms or a correctly seated, rated cable.'
$wvCustom = TSCustom; $wvCustom.thresholdsStyle = [ordered]@{ mode = 'dashed' }
$pins = WV 'ampere' 'pin_\d+_current'
$q = @(SQ 'max' $pins)
TS 361 'Pin currents (12V-2x6)' ('Current on each of the six 12V pins (peak per interval). Under load they should sit close together. Dashed lines: ~8.5 A (orange) and the ~9.2 A per-pin rating (red). One pin running far above the rest is how melted connectors start.' + $WVNOTE) $q 'amp' 0 $null 'green:0,orange:8.5,red:9.2' @(Get-NameOverride $q) $wvCustom
$q = @(SQ 'max' (WV 'watt' 'pin_\d+_power'))
TS 368 'Pin power' 'Power through each of the six 12V pins (peak per interval): current times that pin''s voltage, as the WireView reports it. Under load they should sit close together, like the currents.' $q 'watt' 0 $null 'green:0' @(Get-NameOverride $q) $wvCustom
$spread = SetQ $pins 'SELECT max("spread") FROM (SELECT max("value") - min("value") AS "spread" FROM "wtf_sensor" WHERE {where} GROUP BY time(10s)) WHERE $timeFilter GROUP BY time($__interval) fill(null)' 'Max - min pin current'
# One pin alone has nothing to compare: neither one the PC has, nor the last one that is not hidden.
$spread.Need = $spread.Need -and @($pins.Shown.Reading | Select-Object -Unique).Count -gt 1; $spread.Cut = $spread.Cut -and $pins.Names.Count -gt 1
TS 362 'Pin current imbalance' ('Highest minus lowest pin current at the same moment (worst per interval, compared within 10 s buckets). A few amps of spread under heavy load is common; a large or growing spread points to a worn or badly seated cable/connector.' + $WVNOTE) $spread 'amp' 0 $null 'green:0,orange:3,red:5' @() $wvCustom
TS 363 'Connector power & current' 'Total power (left) and current (right) through the GPU power connector as measured by the WireView (peak per interval). It should roughly match the GPU''s own board power reading.' @(
    SQ 'max' (WV 'watt' 'total_power') 'Total power'
    SQ 'max' (WV 'ampere' 'total_current') 'Total current'
) 'watt' 0 $null 'green:0' @( (Ov 'byName' 'Total current' ([ordered]@{ 'unit' = 'amp'; 'custom.axisPlacement' = 'right' })) )
$q = @(SQ 'max' (WV 'celsius' $RX_WV_TEMP))
TS 364 'Connector temperatures' 'Every WireView temperature sensor (peak per interval): the two onboard sensors at the connector input and output, plus the external probes if connected (an unconnected probe simply has no line). A steady climb at constant load, or one sensor running well above the others, points to a hot pin or poor contact.' $q 'celsius' 0 $null 'green:0,orange:60,red:80' @(Get-NameOverride $q) $wvCustom
$q = @(SQ 'min' (WV 'volt' '.*pin_.*voltage'))
TS 365 'Pin voltages' 'Voltage at each 12V pin (lowest per interval). Should stay close to 12 V; sagging below ~11.4 V under load means a weak PSU rail, cable or connector.' $q 'volt' $null $null 'red:0,orange:11.4,green:11.7' @(Get-NameOverride $q) $wvCustom
$q = @(foreach ($component in 'addon', 'other') { Flag $component '.*(fault|alarm|warn|over|imbalance|exceed).*' $WIREVIEW | ForEach-Object { SQ 'max' (Join-SameName $_) } })     # HWiNFO lists each alarm twice
StateP 366 'WireView fault flags' ('The WireView''s own protection alarms: chip or probe over-temperature, total over-current, single-wire over-current, over-power and current imbalance (red = active in that interval, empty = no data). Any red here deserves a look at the cable and connector, even if the GPU kept running.' + $WVNOTE) $q 'FAULT' -AnyNonZeroBad -overrides @(Get-NameOverride $q)
$q = @(SQ 'mean' (WV 'percent' '.*fan.*'))
TS 367 'WireView fan' 'Duty of the fan header on the WireView (%), if you use it to cool the connector area.' $q 'percent' 0 100 'green:0' @(Get-NameOverride $q)

# ======================================================================== 4. CPU
$q = @(
    SQ 'max' (SR 'cpu' 'celsius' 'cpu_package_temperature') 'CPU package'
    SQ 'max' (SR 'cpu' 'celsius' 'cpu_ccd_temperature') 'CCD $tag_ccd'
    SQ 'max' (SR 'cpu' 'celsius' 'cpu_die_average_temperature') 'Die (average)'
    SQ 'max' (SR 'cpu' 'celsius' 'cpu_iod_hotspot_temperature') 'IOD hotspot'
    SQ 'max' (SR 'cpu' 'celsius' 'cpu_core_temperature') 'Core $tag_coreIndex'
    SQ 'max' (SR 'cpu' 'celsius' 'core_max_temperature|core_average_temperature|cpu_ia_cores_temperature|cpu_gt_cores_graphics_temperature|(lp_)?[pe]_core_\d+_temperature')
)
TS 401 'CPU temperatures' "Control temperature, die/package and per-core temps (peak per interval). This CPU family throttles around $CPUHOT C." $q 'celsius' 0 $null "green:0,orange:$($CPUHOT - 10),red:$CPUHOT" @(Get-NameOverride $q)
$q = @(
    SQ 'max' (SR 'cpu' 'watt' 'cpu_package_power') 'Package'
    SQ 'max' (SR 'cpu' 'watt' 'cpu_ppt_power') 'PPT'
    SQ 'max' (SR 'cpu' 'watt' 'cpu_(core|soc)_power_svi\d_tfn_power|ia_cores_power|system_agent_power|cpu_(cores|memory|graphics|platform)_power')
)
TS 402 'CPU power' (T 'Package power and its rails (peak per interval).' 'CPU package power (peak per interval).') $q 'watt' 0 $null 'green:0' @(Get-NameOverride $q)
TS 403 'CPU limit headroom (% of limit)' 'How close the CPU is to each limit: PPT (package power), TDC (sustained current), EDC (peak current) and Thermal. 100% = that limit is holding clocks back, which is normal boost behaviour. EDC at 100% exactly at crash times can point at an unstable PBO/Curve Optimizer setting.' @(
    SQ 'max' (SR 'cpu' 'percent' 'cpu_ppt_limit_usage') 'PPT'
    SQ 'max' (SR 'cpu' 'percent' 'cpu_tdc_limit_usage') 'TDC'
    SQ 'max' (SR 'cpu' 'percent' 'cpu_edc_limit_usage') 'EDC'
    SQ 'max' (SR 'cpu' 'percent' 'thermal_limit_usage') 'Thermal'
) 'percent' 0 100 'green:0,orange:90,red:100'
TS 404 'CPU usage: total vs busiest thread' 'Total CPU usage vs the single busiest thread. Busiest thread near 100% while total is low = the game is limited by one main/render thread (classic CPU bottleneck / stutter source).' @(
    if ($KERNEL) { SQ 'mean' (SR 'cpu' 'percent' 'cpu_total_usage') 'CPU total' }
    else { Q "SELECT mean(""usage_user"") + mean(""usage_system"") FROM ""cpu"" WHERE $TF AND ""cpu"" = 'cpu-total' GROUP BY time(`$__interval) fill(null)" 'CPU total' }
    SQ 'max' (SR 'cpu' 'percent' 'cpu_max_thread_usage') 'Busiest thread'
) 'percent' 0 100 'green:0'
$effective = SR 'cpu' 'mhz' 'cpu_average_effective_clock|cpu_core_effective_clock|cpu_thread_effective_clock|(lp_)?[pe]_core_\d+_(t0_)?effective_clock'
$q = if ($effective.HasValue) {
    SQ 'mean' (SR 'cpu' 'mhz' 'cpu_average_effective_clock') 'Average'
    SQ 'mean' (SR 'cpu' 'mhz' 'cpu_core_effective_clock') 'Core $tag_coreIndex'
    SQ 'mean' (SR 'cpu' 'mhz' 'cpu_thread_effective_clock' @{ thread = '0' }) 'Core $tag_coreIndex T$tag_thread'
    SQ 'mean' (SR 'cpu' 'mhz' '(lp_)?[pe]_core_\d+_(t0_)?effective_clock')
} else {
    SQ 'mean' (SR 'cpu' 'mhz' 'cpu_average_clock') 'Average'
    SQ 'mean' (SR 'cpu' 'mhz' 'cpu_core_clock') 'Core $tag_coreIndex'
    SQ 'mean' (SR 'cpu' 'mhz' '(lp_)?[pe]_core_\d+_clock')
}
$q = @($q) + @(SQ 'mean' (SR 'cpu' 'mhz' 'frequency_limit_global_clock') 'Frequency limit')
TS 405 $(if ($effective.HasValue) { 'CPU effective clocks' } else { 'CPU clocks' }) 'Average and per-core clocks (effective ones, which count idle time, where reported), with the global frequency limit where reported. Clocks collapsing well below the limit under load = throttling.' $q 'suffix: MHz' 0 $null 'green:0' (@((Ov 'byName' 'Frequency limit' $REDLINE)) + @(Get-NameOverride $q))
$throttle = [ordered]@{ thermal_throttling_htc = 'Thermal throttling (HTC)'; thermal_throttling_prochot_cpu = 'PROCHOT (CPU)'; thermal_throttling_prochot_ext = 'PROCHOT (external)'
    package_ring_thermal_throttling = 'Package/ring thermal throttling'; core_critical_temperature = 'Core critical temperature'; package_ring_critical_temperature = 'Package/ring critical temperature' }
$q = @(
    foreach ($r in $throttle.Keys) { Flag 'cpu' $r | ForEach-Object { SQ 'max' $_ $throttle[$r] } }
    Flag 'cpu' $RX_CORE_THROTTLE | ForEach-Object { SetQ $_ 'SELECT max("value") FROM "wtf_sensor" WHERE {where} GROUP BY time($__interval) fill(null)' 'Any core thermal throttling' }
)
StateP 406 'CPU throttling' 'Red = active, empty = no data. AMD: HTC = thermal throttling; PROCHOT CPU = CPU hit its own hot limit; PROCHOT external = the motherboard (usually VRM) told the CPU to throttle. Intel: core/package thermal throttling and critical-temperature flags.' $q 'THROTTLING'

# ======================================================================== 5. MEMORY
TS 501 'System memory pressure' (T 'Physical RAM load, commit charge (% of commit limit) and page-file usage. Commit charge near 100% can cause "out of memory" game crashes even when RAM looks free; a crash at that point is consistent with it, not proof.' `
        'RAM and swap in use. With both nearly full the system ends programs to free memory, often the game; a crash at that point is consistent with it, not proof.') @(
    SQ 'max' (SR 'system' 'percent' 'system_memory_load') 'RAM used'
    SQ 'max' (SR 'system' 'percent' 'system_virtual_memory_load') 'Commit charge (% of limit)'
    SQ 'max' (SR 'system' 'percent' 'page_file_usage') (T 'Page file used' 'Swap used')
) 'percent' 0 100 'green:0,orange:85,red:95'
TS 502 'Commit charge vs limit' 'Stacked: committed memory + remaining commit headroom = the commit limit (RAM + page file). When the headroom band shrinks to ~0, allocations fail and games crash.' @(
    SQ 'mean' (SR 'system' 'bytes' 'system_virtual_memory_used') 'Committed'
    SQ 'mean' (SR 'system' 'bytes' 'system_virtual_memory_available') 'Headroom'
) 'bytes' 0 $null 'green:0' @(
    (Ov 'byName' 'Committed' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'orange' } })
    (Ov 'byName' 'Headroom' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'text' } })
) (TSCustom 'line' 40 'normal')
TS 503 'DIMM temperatures' 'Temperature per DIMM (peak per interval). Memory errors become more likely above ~60-70 C, especially with EXPO/XMP or overclocks.' @(
    SQ 'max' (SR 'dimm' 'celsius' 'dimm_temperature') 'DIMM $tag_dimmSlot'
) 'celsius' 0 $null 'green:0,orange:60,red:75'
TS 504 'DIMM voltages' 'On-DIMM PMIC output rails (lowest per interval). VDD/VDDQ should sit at the EXPO/XMP voltage; dips under load can cause memory errors.' @(
    SQ 'min' (SR 'dimm' 'volt' 'dimm_voltage' @{ rail = 'vdd|vddq|vpp' }) 'DIMM $tag_dimmSlot $tag_rail'
) 'volt' $null $null 'green:0'
$pmic = [ordered]@{ pmic_high_temperature = 'high temperature'; pmic_over_voltage = 'over voltage'; pmic_under_voltage = 'under voltage' }
$q = @(foreach ($r in $pmic.Keys) { Flag 'dimm' $r | ForEach-Object { SQ 'max' $_ "DIMM `$tag_dimmSlot $($pmic[$r])" } })
StateP 505 'DRAM PMIC fault flags' 'DDR5 power-management-chip alarms per DIMM: over-temperature, over-voltage, under-voltage (red = active, empty = no data). Any red = memory power delivery tripped - a strong lead for random crashes.' $q 'FAULT'
$timings = [ordered]@{ tcas = 'tCAS'; trcd = 'tRCD'; trp = 'tRP'; tras = 'tRAS'; trc = 'tRC'; trfc = 'tRFC'; command_rate = 'Command rate' }
$q = @(
    SVal 'last' (SR 'memory' 'mhz' 'memory_clock') 'MCLK'
    SVal 'last' (SR 'cpu' 'mhz' 'memory_controller_clock_uclk_clock') 'UCLK'
    SVal 'last' (SR 'cpu' 'mhz' 'infinity_fabric_clock_fclk_clock') 'FCLK'
    foreach ($r in $timings.Keys) { Flag 'memory' $r | ForEach-Object { SVal 'last' $_ $timings[$r] } }
)
StatP 506 'Memory configuration (latest)' 'Current memory clock (MCLK), memory-controller clock (UCLK), Infinity Fabric clock (FCLK) and primary timings. If these change after a crash, the BIOS reset or EXPO/XMP was disabled.' $q 'none' 'text:0' 'lastNotNull' 'n/a' @( (Ov 'byRegexp' '/CLK/' @{ 'unit' = 'suffix: MHz' }) ) 'value_and_name'

# ======================================================================== 6. POWER / BOARD / COOLING
$q = @(
    SQ 'min' (SR 'board' 'volt' 'board_voltage' @{ rail = '12v' }) 'Board +12V'
    SQ 'min' (SR 'gpu' 'volt' 'gpu_12vhpwr_voltage|gpu_16_pin_hvpwr_voltage|gpu_pcie_12v_input_voltage|gpu_8_pin_\d+_input_voltage')
)
TS 601 '12 V rails (lowest per interval)' ('Lowest 12 V reading per interval at the motherboard' + (T ' and at the GPU' '') + '. ATX allows 11.4-12.6 V. Dips toward the red zone when GPU power spikes = PSU or cable/connector problem, a common cause of black screens and reboots.') $q 'volt' 11.2 12.8 'red:0,orange:11.4,green:11.6' @(Get-NameOverride $q)
$q = @(
    SQ 'mean' (SR 'cpu' 'volt' 'cpu_(vddcr_vdd|vddcr_soc|vdd_misc|core)_voltage_svi\d_tfn_voltage|(core|soc)_svi\d_tfn_voltage|soc_voltage_svi\d_tfn_voltage|vcore_voltage|cpu_core_voltage|ia_cores_voltage')
    SQ 'mean' (SR 'board' 'volt' 'board_voltage' @{ rail = 'vcore|cpu_vddio_mc|cpu_nb_soc|cpu_soc|dram|vtt|cpu_vdd2|vccsa|vccio' }) 'Board $tag_rail'
)
TS 602 'CPU / SoC / memory-controller voltages' ((T 'CPU core and SoC/uncore rails from CPU telemetry, plus board-reported Vcore and memory-controller rails.' 'CPU, SoC and memory-controller rails as the motherboard reports them.') + ' Crashes at idle/light load with low Vcore = Curve Optimizer / undervolt too aggressive.') $q 'volt' $null $null 'green:0' @(Get-NameOverride $q)
$q = @(SQ 'min' (SR 'board' 'volt' 'board_voltage' @{ rail = '5v|3_3v|3vcc|3vsb|avcc3?|avsb|vsb' }) '$tag_rail')
TS 603 '5 V / 3.3 V rails (lowest per interval)' 'Secondary PSU rails. ATX allows +/-5%: 4.75-5.25 V and 3.14-3.47 V.' $q 'volt' $null $null 'green:0' @(Get-NameOverride $q)
$q = @(SQ 'max' (SR 'board' 'celsius' 'board_temperature') '$tag_probe')
TS 604 'Motherboard / VRM temps' 'Every temperature the motherboard''s sensor chip reports (peak per interval), under the names the sensor source gives them; which spot a numbered one measures depends on the board, and an unused input can show a constant value. VRM above ~100 C can trigger PROCHOT throttling.' $q 'celsius' 0 $null 'green:0,orange:85,red:100' @(Get-NameOverride $q)
$q = @(
    SQ 'mean' (SR 'board' 'rpm' 'board_fan_speed') '$tag_header'
    SQ 'mean' (SR 'gpu' 'rpm' 'gpu_fan_speed' -AllGpus) 'GPU $tag_gpuIndex fan $tag_fan'
    foreach ($component in $ReadingComponents) {
        $rest = @(Get-UnplacedSensor | Where-Object { $_.Component -ceq $component -and $_.Unit -ceq 'rpm' })
        if ($rest.Count) { SQ 'mean' (SR $component 'rpm' ((@($rest.Reading | Select-Object -Unique | ForEach-Object { [regex]::Escape($_) })) -join '|') -AllGpus) '$tag_sensor $tag_reading' }
    }
)
TS 605 'Fans & pumps (RPM)' 'Every fan/pump the sensors report (motherboard headers, GPU, fan controllers). A fan or pump dropping to 0 RPM before a thermal crash is the smoking gun (some fans stop at idle on purpose).' $q 'rotrpm' 0 $null 'green:0' @(Get-NameOverride $q)
$q = @(
    SQ 'mean' (SR 'board' 'percent' 'board_fan_duty') '$tag_header'
    SQ 'mean' (SR 'gpu' 'percent' 'gpu_fan_duty' -AllGpus) 'GPU $tag_gpuIndex fan $tag_fan'
)
TS 606 'Fan duty (%)' 'How hard the motherboard and the GPU drive each fan header (their control signal, not the fan''s speed).' $q 'percent' 0 100 'green:0' @(Get-NameOverride $q)

# ======================================================================== 7. STORAGE
$q = @(SQ 'max' (SR 'drive' 'celsius' $RX_DRIVE_TEMP) '$tag_driveId')
TS 701 'SSD temperatures' 'NVMe/SATA drive temperatures (peak per interval). Most NVMe drives throttle around 70-80 C.' $q 'celsius' 0 $null 'green:0,orange:60,red:70' @(Get-NameOverride $q)
if ($KERNEL) {
    $q = @(
        SQ 'mean' (SR 'drive' 'bytes_per_second' 'drive_rate' @{ op = 'read' }) 'Read $tag_driveId'
        SQ 'mean' (SR 'drive' 'bytes_per_second' 'drive_rate' @{ op = 'write' }) 'Write $tag_driveId'
    )
    TS 702 'Disk I/O' 'Read/write throughput per drive. Heavy streaming right before a hitch/crash can indicate asset streaming or swapping.' $q 'Bps' 0 $null 'green:0' @(Get-NameOverride $q)
} else { Add-DiskIoPanel -TimeFilter $TF -SystemDrive @($Profiles | ForEach-Object { if ($_.SystemDrive) { $_.SystemDrive } else { 'C:' } }) }
$q = @(
    SVal 'last' (SR 'drive' 'percent' 'drive_remaining_life') '$tag_driveId Remaining life' -PerInstance
    SVal 'last' (SR 'drive' 'percent' 'drive_available_spare') '$tag_driveId Available spare' -PerInstance
    Flag 'drive' 'drive_failure' | ForEach-Object { SVal 'max' $_ '$tag_driveId Failure' -PerInstance }
    Flag 'drive' 'drive_warning' | ForEach-Object { SVal 'max' $_ '$tag_driveId Warning' -PerInstance }
)
StatP 703 'SSD health (SMART)' 'Latest SMART values per drive. Remaining life and available spare should be high; Failure and Warning, where the sensor source reports them, must read OK.' $q 'percent' 'red:0,orange:10,green:20' 'lastNotNull' 'n/a' (@(
    (Ov 'byRegexp' '/ (Failure|Warning)$/' ([ordered]@{ 'unit' = 'none'; 'thresholds' = (Th 'green:0,red:0.5'); 'mappings' = $OKBAD_MAP }))
) + @(Get-NameOverride $q)) 'value_and_name'

# ======================================================================== 7b. NETWORK, 8. EVENT LOG + CHANGES
if ($KERNEL) {
    # The collector's own readings, physical adapters only. Link speed, the event log and changes are not collected yet.
    TS 1101 'Network throughput per adapter' 'Bits per second per network adapter: received above the line, sent below it (negative). A game stuttering while the line spikes points at downloads or streaming competing with the game; lag with a quiet line points at the network or the server, not the PC.' @(
        SQ 'mean' (SR 'network' 'bytes_per_second' 'nic_rate' @{ op = 'download' }) 'In $tag_nicName' '*8'
        SQ 'mean' (SR 'network' 'bytes_per_second' 'nic_rate' @{ op = 'upload' }) 'Out $tag_nicName' '*8'
    ) 'bps' $null $null 'green:0' @( (Ov 'byRegexp' '/^Out /' @{ 'custom.transform' = 'negative-Y' }) )
    TS 1102 'Network errors & discards' 'Packets per interval that the adapter received or sent with errors, or dropped. Should stay at 0: errors point at a cable, port, driver or Wi-Fi signal problem; discards at an overloaded adapter or driver.' @(
        foreach ($r in @('nic_errors_total', 'Errors'), @('nic_discards_total', 'Discards')) {
            SetQ (SR 'network' 'count' $r[0]) 'SELECT non_negative_difference(max("value")) FROM "wtf_sensor" WHERE {where} GROUP BY time($__interval), "nicName" fill(null)' "$($r[1]) `$tag_nicName" }
    ) 'short' 0 $null 'green:0,red:1' @() (TSCustom 'bars' 60)
    StatP 1104 'Peak network throughput (range)' 'Highest received and sent rate of any network adapter in the selected range.' @(
        SVal 'max' (SR 'network' 'bytes_per_second' 'nic_rate' @{ op = 'download' }) 'Received' '*8'
        SVal 'max' (SR 'network' 'bytes_per_second' 'nic_rate' @{ op = 'upload' }) 'Sent' '*8'
    ) 'bps' 'blue:0' 'max' '0' @() 'value_and_name'
} else {
    Add-NetworkPanel -TimeFilter $TF
    Add-EventLogPanel -TimeFilter $TF
}
Add-BenchmarkPanel -TimeFilter $TF -FrameCapture:$FrameCapture -Kernel:$KERNEL -SampledSource '"sampled" values come from the PC''s sensors; a PC whose sensors report no frame rates has none.'
# A PC with HWiNFO as its source has HWiNFO's own reasons for a gap.
if (@($Profiles | Where-Object { $_.Source -ceq 'hwinfo' }).Count) { Add-HelpPanel } else { Add-HelpPanel -SensorGap 'the sensors gave no values' -Kernel:$KERNEL }

# ======================================================================== 9. OTHER DEVICES
# A device no panel above is made for (a fan or pump controller, a power supply, a battery, one nobody has written panels
# for yet) gets panels of its own, one per unit. More than 40 of them go to "All other sensors".
$KINDS = [ordered]@{
    celsius = @('temperatures', 'celsius', 'max'); watt = @('power', 'watt', 'max'); volt = @('voltages', 'volt', 'mean'); ampere = @('currents', 'amp', 'max')
    rpm = @('fan speeds', 'rotrpm', 'mean'); mhz = @('clocks', 'suffix: MHz', 'mean'); percent = @('load and levels', 'percent', 'mean'); bytes = @('data', 'bytes', 'mean')
    bytes_per_second = @('data rates', 'Bps', 'mean'); fps = @('frame rates', 'suffix: FPS', 'mean'); ms = @('times (ms)', 'ms', 'max'); s = @('times (s)', 's', 'max')
    count = @('counts and other readings', 'none', 'max'); none = @('readings without a unit', 'none', 'max')
}
$lineOf = { param([int[]]$Ids) for ($i = 0; $i -lt $Ids.Count; $i += 2) { , @($Ids[$i..([Math]::Min($i + 1, $Ids.Count - 1))] | ForEach-Object { , @($_, 12, 8) }) } }
$psuIds = @(); $deviceIds = @(); $nextId = 2001; $hiddenId = 2101
foreach ($d in Get-SensorDevice -Component 'psu', 'addon', 'battery', 'other') {
    foreach ($unit in $KINDS.Keys) {
        $set = Get-DeviceSensorSet $d $unit
        if (-not $set.HasValue) { continue }
        $key = "device|$($d.Component)|$($d.Sensor)|$unit"
        # Hiding one renumbers no other. One hidden while there were fewer devices stays hidden, also when it is not among the 40 now.
        if ($nextId -gt 2040 -and -not (Test-PanelHidden $key)) { continue }
        $id = if ($nextId -gt 2040) { $hiddenId } else { $nextId }
        $what, $gUnit, $agg = $KINDS[$unit]
        $q = @(SQ $agg $set)
        TS $id "$($d.Name): $what" "Every reading of $($d.Name) in this unit that has no other panel ($agg per interval). Found by the sensor scan." $q $gUnit $null $null 'green:0' @(Get-NameOverride $q) -key $key
        if ($d.Component -ceq 'psu') { $psuIds += $id } else { $deviceIds += $id }
        if ($id -eq $nextId) { $nextId++ } else { $hiddenId++ }
    }
}

# ======================================================================== 10. ALL OTHER SENSORS
$PARTS = [ordered]@{ cpu = 'CPU'; gpu = 'GPU'; board = 'Motherboard'; memory = 'Memory'; dimm = 'DIMM'; drive = 'Drive'; system = (T 'Windows memory' 'System memory'); network = 'Network'; addon = 'Add-on device'
    psu = 'Power supply'; battery = 'Battery'; other = 'Other device' }
$restIds = @(); $nextId = 3001
foreach ($component in $ReadingComponents) {
    foreach ($unit in $KINDS.Keys) {
        $sets = @(Get-RemainingSensorSet $component $unit)
        if (-not $sets.Count) { continue }
        $what, $gUnit, $agg = $KINDS[$unit]
        $several = @($sets | ForEach-Object { $_.Items.Sensor } | Select-Object -Unique).Count -gt 1 -and $component -cne 'gpu'
        $q = @(foreach ($set in $sets) { SQ $agg $set $(if ($several) { '$tag_sensor $tag_reading' }) })
        TS $nextId "$($PARTS[$component]): $what" "Readings without a panel of their own ($agg per interval), under the source's names where it has one for them (in the database: measurement wtf_sensor, component $component, unit $unit). They are drawn as the sensor source reports them: whether a value is good or bad depends on the reading, and some are fixed limits or ratings." $q $gUnit $null $null 'green:0' @(Get-NameOverride $q) -key "rest|$component|$unit"
        $restIds += $nextId; $nextId++
    }
}
foreach ($unit in $KINDS.Keys) {
    $rest = @($gameKinds | Select-Object -Unique | Where-Object { $_ -clike "*|$unit|*" -and -not $gamesPlaced.Contains($_) } | Group-Object { $_.Split('|')[0] })
    if (-not $rest.Count) { continue }
    TS $nextId "Games: other $($KINDS[$unit][0])" "$(T 'PresentMon' 'Frame rate') readings without a panel of their own ($($KINDS[$unit][2]) per interval), per game." @(
        foreach ($g in $rest) {
            $names = @($g.Group | ForEach-Object { $_.Split('|')[2] })
            GameQ $g.Name $unit $names "SELECT $($KINDS[$unit][2])(""value"") FROM ""wtf_sensor"" WHERE {where} GROUP BY time(`$__interval), ""process"", ""reading"" fill(null)" '$tag_process $tag_reading'
        }) $KINDS[$unit][1] $null $null 'green:0' @() $gameTs -key "games|$unit"
    $restIds += $nextId; $nextId++
}
# Readings no panel covers: none of the ones they would share a panel with had a value. The panel is about these, also
# when some are hidden or others are listed because the ones that had a value are hidden.
$silent = @(Get-UnplacedSensor)
$list = @(Get-SilentSensor -Record (Get-PanelRecord))
# There only because of other choices, it is not one to choose, but hidden before it stays hidden.
if ($silent.Count -or ($list.Count -and -not (Test-PanelHidden 'p3900'))) {
    $names = @($list | ForEach-Object {
            $device = Get-SensorDisplayName $_.SensorName
            $text = $(if ($_.ReadingName) { ConvertTo-PanelText $_.ReadingName } else { $_.Reading })
            [regex]::Replace("- $(if ($device) { $device } else { $_.Component }): $text ($($_.Unit))", '(?<!^)[\\`*_\[\]<>|#~&]', { param($m) '\' + $m.Value })
        } | Select-Object -Unique)
    TextP 3900 'Sensors without a value yet' $(if ($names.Count) { "These sensors are there, but gave no value when this PC was scanned (a probe that is not connected, for example), so they have no graph. " +
        "Once they report, scan the hardware again to add them.`n`n" + ($names -join "`n") }) @($silent | ForEach-Object { $_.Id })
}

# ------------------------------------------------------------------ layout (flow packing, stretches each line to 24 columns)
$layout = @(
    @{ Title = (T 'Legend & help: markers, how to use this dashboard, links' 'Help: gaps, how to use this dashboard, links'); Collapsed = $true; Fixed = $true; Lines = @(, @(@(1201, 10, 10), @(1202, 9, 10), @(1203, 5, 10))) }
    @{ Title = 'Overview - what happened in this time range'; Lines = @(
            @(@(101, 4, 4), @(102, 4, 4), @(103, 4, 4), @(104, 4, 4), @(105, 4, 4), @(107, 4, 4)),
            @(@(109, 9, 9), @(110, 9, 9), @(108, 6, 9)),
            @(@(111, 4, 6), @(112, 4, 6), @(113, 4, 6), @(114, 4, 6), @(115, 4, 6))) }
    @{ Title = 'Collector & pipeline health - is this PC''s telemetry complete?'; Lines = @(
            @(@(1001, 7, 5), @(1002, 6, 5), @(1003, 4, 5), @(1004, 4, 5), @(1005, 3, 5)),
            @(@(1006, 8, 7), @(1007, 8, 7), @(1008, 8, 7))) }
    @{ Title = 'Gaming - frame rate, frame time, CPU vs GPU bound'; Lines = @(@(, @(204, 24, 6)), @(@(201, 12, 9), @(202, 12, 9)), @(, @(203, 24, 8))) }
    @{ Title = 'GPU'; Lines = @(@(@(301, 12, 8), @(302, 12, 8)), @(@(303, 12, 8), @(304, 12, 8)), @(@(305, 12, 8), @(309, 12, 8)), @(@(306, 12, 7), @(307, 12, 7))) }
    @{ Title = 'GPU power connector (WireView)'; Lines = @(@(@(361, 8, 8), @(368, 8, 8), @(362, 8, 8)), @(@(363, 8, 8), @(364, 8, 8), @(365, 8, 8)), @(@(366, 16, 7), @(367, 8, 7))) }
    @{ Title = 'CPU'; Lines = @(@(@(401, 12, 8), @(402, 12, 8)), @(@(403, 12, 8), @(404, 12, 8)), @(@(405, 12, 8), @(406, 12, 8))) }
    @{ Title = 'System memory & DRAM'; Lines = @(@(@(501, 12, 8), @(502, 12, 8)), @(@(503, 8, 8), @(504, 8, 8), @(505, 8, 8)), @(, @(506, 24, 4))) }
    @{ Title = 'Power delivery, motherboard & cooling'; Lines = @(@(@(601, 12, 8), @(602, 12, 8)), @(@(603, 12, 8), @(604, 12, 8)), @(@(605, 12, 8), @(606, 12, 8))) + @(& $lineOf $psuIds) }
    @{ Title = 'Storage'; Lines = @(, @(@(701, 8, 7), @(702, 8, 7), @(703, 8, 7))) }
    @{ Title = 'Other devices'; Lines = @(& $lineOf $deviceIds) }
    @{ Title = 'Network - was it lag or the PC?'; Lines = @(@(@(1101, 18, 8), @(1104, 6, 8)), @(@(1102, 18, 6), @(1103, 6, 6))) }
    @{ Title = 'Windows Event Log & configuration changes'; Lines = @(@(, @(801, 24, 11)), @(, @(802, 24, 7))) }
    @{ Title = 'Benchmark sessions'; Lines = @(, @(, @(803, 24, 8))) }
    @{ Title = 'All other sensors, by part and unit'; Collapsed = $true; Lines = @(& $lineOf $restIds) + @(, @(, @(3900, 24, 8))) }
)
$panels = @(New-DashboardLayout -Layout $layout)

# ------------------------------------------------------------------ dashboard
$tags = @('gaming', 'telegraf', 'wintelefluxana')
$links = @()
if ($HostName) {
    if (-not $PSBoundParameters.ContainsKey('Uid')) { $Uid = Get-PcDashboardUid $HostName -Sensor }
    $Title = "${Title}: $HostName"; $tags += Get-PcDashboardTag; $links = @(New-PcDashboardLink)
}
if ($LinkHistory) { $links += New-HistoryDashboardLink }
$variables = @(
    (New-DatasourceVariable $Datasource)
    $(if ($HostName) { New-ConstantVariable 'host' $HostName } else { New-QueryVariable 'host' 'Host' 'SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"' })
    Get-GpuVariable $Profiles
)
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables $variables -Annotations @(Get-DashboardAnnotation -TimeFilter $TF -Kernel:$KERNEL) -Tags $tags -Links $links `
    -Description ('Gaming PC health, performance and troubleshooting (wintelefluxana 2.0 sensor collector + Telegraf + InfluxDB). Panels selected from profiles of: ' + (($Profiles | ForEach-Object { $_.ComputerName }) -join ', '))
Set-StableOrder $dash
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
if ($CatalogPath) {
    $kinds = @{}; foreach ($r in Get-ProfileGameReading $Profiles) { $kinds[(Get-SensorChoiceId -Reading $r)] = $r }
    $catalog = [ordered]@{ schemaVersion = 1; sensors = [object[]]@(Get-SensorCatalog -GameKind $kinds); sections = [object[]]@(Get-PanelSection -Layout $layout) }
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($CatalogPath))) | Out-Null
    [IO.File]::WriteAllText($CatalogPath, ($catalog | ConvertTo-Json -Depth 8 -Compress), (New-Object Text.UTF8Encoding $false))
}
$np = @($panels | ForEach-Object { $_; $_.panels } | Where-Object { $_ -and $_.type -ne 'row' }).Count
Write-Host "Dashboard written to $OutFile ($np panels)"
