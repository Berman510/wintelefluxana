<#
.SYNOPSIS
Generates the "Gaming PC Health & Performance" Grafana dashboard (classic JSON model,
Grafana 10+) from one or more hardware profiles (Get-HardwareProfile.ps1).

.DESCRIPTION
The dashboard is hardware-independent: queries match sensors by generic HWiNFO name
patterns (e.g. "^d?GPU \[#n\]:", "^CPU \[#0\]:") instead of model names, and everything is
filtered by the selected host (and GPU). One dashboard therefore serves every PC that reports
to the database.

With -HostName, it is that PC's own dashboard (install.ps1 makes one per PC for a shared Grafana):
the host is fixed (no Host dropdown), the uid comes from the name (Get-PcDashboardUid) unless -Uid is
given, the title ends with the name, and a menu links the All PCs overview
(New-OverviewDashboard.ps1) and the other PCs' dashboards.

Profiles only decide which panels/queries to keep: a query is kept if ANY of the given profiles
has a matching reading. Pass the profiles of all your PCs (-ProfilePath a.json, b.json, or
scripts\Get-ProfileFromInflux.ps1 -AllHosts), or -NoPrune, so a panel needed by one PC is not
dropped because another PC lacks it.

Variables:
  $ds   - the InfluxDB (InfluxQL) datasource
  $host - the Telegraf host tag (every PC reporting HWiNFO data)
  $gpu  - the GPU of that host (HWiNFO "GPU [#n]" / "dGPU [#n]"), for PCs with more than one

With -TransitionMapPath (a PC's own dashboard only), the sensor panels read the PC's 1.x history
and its 2.0 data together (docs/data-model.md, "Transition: reading 1.x history"): one line per
1.x reading of the PC, named as in 1.x, in the 1.x unit, so a range across the upgrade has no gap.

Statistics labelled "sampled" are aggregates of HWiNFO's own short-window values (for example
the 1% low FPS HWiNFO computes over its last few seconds), not exact whole-session values.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Title = 'Gaming PC Health & Performance',
    [string]$Uid   = 'wintelefluxana-gaming',
    [string]$HostName,       # this PC's own dashboard: the host fixed to this Telegraf host tag
    [string]$TransitionMapPath,   # the PC's transition map (Wtf.Collector map-profile): read 1.x history and 2.0 data together
    [switch]$NoPrune,
    [switch]$WireView,       # keep the WireView panels even if no profile has seen one yet
    [switch]$PresentMon,     # keep the gaming panels even if no profile has PresentMon data
    [switch]$FrameCapture,   # benchmarks capture every frame (install.ps1 -FrameCapture): add the exact FPS and frame-time columns
    [string]$Datasource = 'PC Metrics',   # Grafana datasource selected by default in the InfluxDB dropdown
    [ValidateRange(0.001, 3600)][double]$CollectionIntervalSeconds = 10,   # Telegraf [agent] interval (install.ps1 -Interval): telemetry coverage, where graph lines break
    [ValidatePattern('^\d+(ms|s|m)$')][string]$HwinfoInterval = '1s'  # HWiNFO polling interval (install.ps1 -HwinfoInterval): time played per game
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
Import-Module (Join-Path $PSScriptRoot 'DashboardKit.psm1') -Force -Global      # also for the caller when Dashboards.psm1 runs this
$Profiles = @($ProfilePath | ForEach-Object { Read-HardwareProfile -Path $_ })
$hwiv = ConvertTo-IntervalSecond $HwinfoInterval
# Graph lines break where no sample arrived for three collection intervals (PC off or asleep, paused, outages).
$kit = @{ Readings = @($Profiles | ForEach-Object { $_.Readings }); NoPrune = $NoPrune; IntervalSeconds = @($CollectionIntervalSeconds, $hwiv) }
if ($TransitionMapPath) {
    if (-not $HostName) { throw '-TransitionMapPath needs -HostName: a transition map describes one PC' }
    $map = [IO.File]::ReadAllText($TransitionMapPath) | ConvertFrom-Json
    if ($map.schemaVersion -ne 1) { throw "Unsupported transition map schema version '$($map.schemaVersion)' in $TransitionMapPath" }
    $problems = @(Test-TransitionMap $map)
    if ($problems.Count) { throw "The transition map $TransitionMapPath cannot be used: $(($problems | Select-Object -First 5) -join '; ')$(if ($problems.Count -gt 5) { "; and $($problems.Count - 5) more" })" }
    $kit.Transition = @($map.entries)
}
Initialize-DashboardKit @kit
$Readings = @($Profiles | ForEach-Object { $_.Readings })
function AnyProfile([scriptblock]$test) { $NoPrune -or [bool]($Profiles | Where-Object $test | Select-Object -First 1) }
function Has($sel, [string]$rx, [string]$field) { Test-HasReading $sel $rx $field }

# ------------------------------------------------------------------ generic sensor selectors
$GPU   = New-Selector -Rx '^d?GPU \[#\d+\]: ' -Influx '"sensorName" =~ /^${gpu:regex}: /'   # the GPU picked in the $gpu dropdown
# A transition dashboard's dropdown lists the PC's GPUs from its map, by index: 1.x names and 2.0 tags both carry it.
if ($TransitionMapPath) { $GPU = New-Selector -Rx '^d?GPU \[#\d+\]: ' -Influx '"sensorName" =~ /^d?GPU \[#${gpu}\]: /' }
$CPU   = New-Selector -Rx '^CPU \[#0\]: '
$MB    = New-Selector -Rx '\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5})'   # motherboard Super I/O chip
$SYS   = New-Selector -Rx '^System: '
$MEMT  = New-Selector -Rx '^Memory Timings$'
$DIMM  = New-Selector -Rx '^DDR\d DIMM '                          # DDR5 per-DIMM sensors (SPD hub temp, PMIC)
$DIMMT = New-Selector -Rx '^DIMM Temperature Sensor$'            # DDR4 modules with a thermal sensor
$RX_DIMMT = '^DIMM\[\d+\] Temperature'
$SMART = New-Selector -Rx '^S\.M\.A\.R\.T\.: '
$WV    = New-Selector -Rx '(?i)wireview' -Force:$WireView        # Thermal Grizzly WireView Pro II (12V-2x6 per-pin meter)
$NV    = AnyProfile { $_.Gpu.NvidiaSmi }
$PCIE  = AnyProfile { $_.Gpu.HasPcieCounters -or @($_.Gpus | Where-Object HasPcieCounters).Count }
$PM    = $PresentMon -or (AnyProfile { $_.PresentMon.Enabled })
$EXC   = (@($Profiles | ForEach-Object { $_.PresentMon.Exclude }) + @(Get-DefaultPresentMonExclude) | Select-Object -Unique) -join '|'
$GAME  = '"sensorName" =~ /^PresentMon \[.+\.exe\]$/ AND "sensorName" !~ /^PresentMon \[(' + $EXC + ')\.exe\]$/'
$SYSDRIVES = '^(' + ((@($Profiles | ForEach-Object { if ($_.SystemDrive) { $_.SystemDrive } else { 'C:' } }) | Select-Object -Unique | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')$'
$CPUHOT = if (@($Profiles | Where-Object { $_.Cpu.Vendor -ne 'Intel' }).Count -eq 0) { 100 } else { 95 }
$HOSTF = '"host" =~ /^$host$/'
$TF = '$timeFilter AND ' + $HOSTF
$GPUTAG = '("gpu" =~ /^${gpu:regex}: / OR "gpu" = '''')'      # gpu_pcie_health points; older points have no gpu tag
if ($TransitionMapPath) { $GPUTAG = '("gpu" =~ /^d?GPU \[#${gpu}\]: / OR "gpu" = '''')' }
$CRASHSRC = '/^(nvlddmkm|amdkmdag|Display|Microsoft-Windows-WHEA-Logger|Microsoft-Windows-Kernel-Power|EventLog|Application Error|Application Hang)$/'
$RIGHT_V = @{ 'unit' = 'volt'; 'custom.axisPlacement' = 'right' }
$DASHED = [ordered]@{ fill = 'dash'; dash = @(10, 10) }
$OKBAD_MAP = @((ValueMap @{ '0' = @('OK', 'green') }), (RangeMap 0.5 1000000000 'FAIL' 'red' 1))
$FRESH_MAP = @((RangeMap 0.5 1000000000000 'OK' 'green' 0), (ValueMap @{ '0' = @('NO RECENT DATA', 'red') }))
$RX_CPU_TEMP_MAIN = '^CPU \(Tctl\/Tdie\)$|^CPU Package$'
$RX_GPU_POWER     = '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$'
$NOTE_COVERAGE = ' Counts only cover time this PC was reporting: check "Telemetry coverage" and the Collector health row before reading 0 as "nothing happened".'

# ======================================================================== 0. COLLECTOR / PIPELINE HEALTH
$freshDesc = 'Fresh = data from this PC arrived in the last 3 minutes, regardless of the time picker. NO RECENT DATA / "No data" = stale or missing: the collector, HWiNFO or the network is down (compare the two sources: Telegraf fresh + HWiNFO stale = HWiNFO stopped or its shared memory expired; both stale = Telegraf, the PC or the network is down). "Last seen" says how long ago.'
StatP 1001 'Pipeline status (last 3 min)' $freshDesc @(
    Q "SELECT count(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 3m" 'HWiNFO sensors'
    Q "SELECT count(""metrics_gathered"") FROM ""internal_agent"" WHERE $HOSTF AND time > now() - 3m" 'Telegraf collector'
    Q "SELECT count(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $HOSTF AND time > now() - 3m" 'Windows counters'
) 'none' 'red:0,green:1' 'lastNotNull' 'NO DATA' @() 'value_and_name' $FRESH_MAP
StatP 1002 'Last seen' 'Time of the newest point from each source for this PC (searches the last 30 days). Windows events are sparse: days without one are normal.' @(
    Q "SELECT last(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 30d" 'HWiNFO' $true 'table'
    Q "SELECT last(""metrics_gathered"") FROM ""internal_agent"" WHERE $HOSTF AND time > now() - 30d" 'Telegraf' $true 'table'
    Q "SELECT last(""Message"") FROM ""win_eventlog"" WHERE $HOSTF AND time > now() - 30d" 'Windows event' $true 'table'
) 'dateTimeFromNow' 'text:0' 'lastNotNull' 'never (30 d)' @() 'value_and_name' @() '/^Time$/'
StatP 1003 'Telemetry coverage (range)' "Share of the selected time range with Windows counter data from this PC (expects one sample every $CollectionIntervalSeconds s). Below 100% = gaps (PC off or asleep, collector stopped, network/InfluxDB outage beyond the buffer)." @(
    # Samples x interval / length of the selected range (${__from}/${__to}: epoch ms, filled in by Grafana from the dashboard's
    # time range). Exact for any range: no partial first/last time buckets. Not $__range_s: Grafana 13 no longer fills that in for
    # these queries (InfluxDB: "missing parameter: __range_s"). One sample more than fits (a sample on each edge) is shown as 100.
    Q "SELECT count(""System_Up_Time"") * $CollectionIntervalSeconds * 100000 / (`${__to} - `${__from}) FROM ""win_system"" WHERE $TF" 'Coverage'
) 'percent' 'red:0,orange:50,green:95' 'lastNotNull' 'NO DATA' @() 'auto' @([ordered]@{ type = 'range'; options = [ordered]@{ from = 100; to = 1000000; result = [ordered]@{ text = '100%'; color = 'green' } } })
StatP 1004 'Dropped / failed writes (range)' 'Metrics Telegraf discarded because its buffer overflowed during an outage, and failed write attempts to InfluxDB. "not collected" = this PC''s collector does not report its own health (re-run install.ps1).' @(
    Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""metrics_dropped"")) AS ""d"" FROM ""internal_write"" WHERE $TF AND ""output"" =~ /^influxdb/ GROUP BY time(1m), ""output"")" 'Dropped metrics'
    Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""write_errors"")) AS ""d"" FROM ""internal_write"" WHERE $TF AND ""output"" =~ /^influxdb/ GROUP BY time(1m), ""output"")" 'Write errors'
    Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""gather_errors"")) AS ""d"" FROM ""internal_agent"" WHERE $TF GROUP BY time(1m))" 'Gather errors'
) 'none' 'green:0,orange:1,red:1000' 'lastNotNull' 'not collected' @() 'value_and_name'
StatP 1005 'Windows uptime' 'Time since Windows last started (latest value). A reset you did not cause = an unexpected reboot; see Kernel-Power / EventLog 6008 in the event log.' @(
    Q "SELECT last(""System_Up_Time"") FROM ""win_system"" WHERE $TF" 'Uptime'
) 's' 'text:0' 'lastNotNull' 'NO DATA'
TS 1006 'Collector throughput' 'Metrics per second gathered by Telegraf and written to InfluxDB. Written dropping to 0 while gathered continues = InfluxDB/network problem (data is buffered until the buffer is full). Dropped (red) = data lost. A Telegraf restart resets its counters; that is not drawn as a drop.' @(
    Q "SELECT non_negative_derivative(last(""metrics_gathered""), 1s) FROM ""internal_agent"" WHERE $TF GROUP BY time(`$__interval) fill(null)" 'Gathered /s'
    Q "SELECT non_negative_derivative(last(""metrics_written""), 1s) FROM ""internal_write"" WHERE $TF AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval) fill(null)" 'Written /s'
    Q "SELECT non_negative_derivative(last(""metrics_dropped""), 1s) FROM ""internal_write"" WHERE $TF AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval) fill(null)" 'Dropped /s'
) 'short' 0 $null 'green:0' @( (Ov 'byName' 'Dropped /s' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } }) )
TS 1007 'Output buffer fill' 'How full Telegraf''s output buffer is (peak per interval). It fills while InfluxDB is unreachable; at 100% the oldest metrics are dropped. The installer sizes it for about 5 minutes of outage.' @(
    Q "SELECT max(""buffer_size"") * 100 / max(""buffer_limit"") FROM ""internal_write"" WHERE $TF AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval), ""output"" fill(null)" '$tag_output'
) 'percent' 0 100 'green:0,orange:50,red:90'
TS 1008 'HWiNFO samples per interval (0 = gap)' 'Number of HWiNFO temperature values received per interval. Zero or a missing stretch = a gap: HWiNFO closed or its shared memory expired (free version: 12 h), the plugin crashed, or the PC/collector was off.' @(
    Q "SELECT count(""temp"") FROM ""hwinfo"" WHERE $TF GROUP BY time(`$__interval) fill(0)" 'HWiNFO values'
) 'short' 0 $null 'red:0,green:1' @() (TSCustom 'bars' 60)

# ======================================================================== 1. OVERVIEW
# One game per stat, however many were played in the range: the one HWiNFO sampled most (played longest),
# named under the value. Every game is in "Games in this range" (204) and the FPS graph.
$GAMENAME = '^PresentMon \[(.+)\.exe\]$'
# Both stats choose by the same count (samples of the average reading), so they always name the same game.
function Set-TopGameStat([int]$Id) {
    $p = (Get-DashboardPanels)["p$Id"]
    if (-not $p) { return }
    $p.transformations = @(
        [ordered]@{ id = 'merge'; options = [ordered]@{} }
        [ordered]@{ id = 'sortBy'; options = [ordered]@{ sort = @([ordered]@{ field = 'samples'; desc = $true }) } }
        [ordered]@{ id = 'limit'; options = [ordered]@{ limitField = 1 } }
        [ordered]@{ id = 'rowsToFields'; options = [ordered]@{ mappings = @(
            [ordered]@{ fieldName = 'sensorName'; handlerKey = 'field.name' }, [ordered]@{ fieldName = 'fps'; handlerKey = 'field.value' }, [ordered]@{ fieldName = 'samples'; handlerKey = '__ignore' }, [ordered]@{ fieldName = 'Time'; handlerKey = '__ignore' }) } }
        [ordered]@{ id = 'renameByRegex'; options = [ordered]@{ regex = $GAMENAME; renamePattern = '$1' } })
    $p.options.textMode = 'value_and_name'
}
StatP 101 'Game FPS (avg, sampled)' 'Average of HWiNFO''s PresentMon framerate samples over the selected range, for the game played longest in it (named under the value; every game is in "Games in this range"). Desktop apps (dwm, browsers, launchers...) are excluded; if a non-game app shows up here, add it to PresentMon.Exclude in hardware-profile.json and regenerate.' @(
    Q "SELECT mean(""other"") AS ""fps"", count(""other"") AS ""samples"" FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName""" '' $PM 'table'
) 'suffix: FPS' 'red:0,orange:30,green:60' 'lastNotNull' 'no game'
Set-TopGameStat 101
StatP 102 '1% low FPS (sampled)' 'Average of the 1%-low framerate HWiNFO computes over its recent frames, for the game played longest in the range. It approximates, but is NOT, the true 1% low of the whole range (that needs every frame: a benchmark session with frame capture, install.ps1 -FrameCapture, gives exact session values). A big gap to the average FPS means stutter.' @(
    Q "SELECT count(""other"") AS ""samples"" FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName""" '' $PM 'table'
    Q "SELECT mean(""other"") AS ""fps"" FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (1% low)' GROUP BY ""sensorName""" '' $PM 'table'
) 'suffix: FPS' 'red:0,orange:30,green:60' 'lastNotNull' 'no game'
Set-TopGameStat 102
StatP 103 'GPU driver faults' ('GPU driver errors (NVIDIA nvlddmkm / AMD amdkmdag) and display-driver timeouts (Display / TDR) in the range. Non-zero around a crash = the GPU faulted (overclock/undervolt, driver, power delivery, or a game bug that hangs the GPU); it does not by itself say which.' + $NOTE_COVERAGE) @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ /^(nvlddmkm|amdkmdag|Display)$/" 'GPU faults'
) 'none' 'green:0,red:1'
StatP 104 'Hardware errors (WHEA)' ('WHEA-Logger events: errors reported by the hardware (CPU cache/fabric, memory controller, PCIe). Repeated ones while gaming suggest CPU/RAM/fabric overclock, PBO or undervolt instability; a single corrected error is not proof of a fault.' + $NOTE_COVERAGE) @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND ""Source"" = 'Microsoft-Windows-WHEA-Logger'" 'WHEA'
) 'none' 'green:0,red:1'
StatP 105 'App crashes / hangs / power loss' ('Application Error (crash), Application Hang, unexpected shutdown (EventLog 6008) and Kernel-Power 41 (Windows restarted without a clean shutdown: a hard crash, a forced power-off or a power loss - the event alone does not say which).' + $NOTE_COVERAGE) @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND (""Source"" =~ /^(Application Error|Application Hang)$/ OR (""Source"" = 'EventLog' AND ""EventID"" = '6008') OR (""Source"" = 'Microsoft-Windows-Kernel-Power' AND ""EventID"" = '41'))" 'events'
) 'none' 'green:0,orange:1'
StatP 106 'Suspected PCIe recoveries under load' ('GPU PCIe link retrains while the GPU was busy (>= the load threshold) and the link was steady at its reference speed, from fresh readings (Telegraf starlark classifier). Recoveries during link-speed changes, at low load or without enough evidence are counted separately in the GPU row. Non-zero is a lead worth checking (reseat GPU, check riser/slot, try a lower PCIe gen), not proof of a hardware fault.' + $NOTE_COVERAGE) @(
    Q "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $TF AND $GPUTAG" 'under load' $PCIE
) 'none' 'green:0,red:1'
StatP 107 'PCIe link (best in range)' 'Highest PCIe generation and lane width each NVIDIA GPU''s link reached (nvidia-smi, per GPU index). Should be your slot''s maximum (e.g. Gen 5 x16) whenever the GPU was busy; lower at idle is normal power saving.' @(
    Q "SELECT max(""pcie_link_gen_current"") FROM ""nvidia_smi"" WHERE $TF GROUP BY ""index""" 'GPU $tag_index Gen' $NV
    Q "SELECT max(""pcie_link_width_current"") FROM ""nvidia_smi"" WHERE $TF GROUP BY ""index""" 'GPU $tag_index Lanes' $NV
) 'none' 'text:0' 'lastNotNull' 'n/a' @(
    (Ov 'byRegexp' '/Lanes/' @{ 'unit' = 'prefix: x' })
    (Ov 'byRegexp' '/Gen/' @{ 'unit' = 'prefix: Gen ' })
)
StatP 108 'Peak power' 'Highest GPU board power and CPU package power in the range (HWiNFO), and the GPU''s current power limit as reported by the driver (nvidia-smi).' @(
    HV 'max' 'power' $GPU $RX_GPU_POWER 'GPU'
    HV 'max' 'power' $CPU '^CPU PPT$|^CPU Package Power$' 'CPU'
    Q "SELECT last(""power_limit"") FROM ""nvidia_smi"" WHERE $TF" 'GPU power limit' $NV
) 'watt' 'text:0'
BarP 109 'Peak temperatures (range)' 'Highest reading of each key temperature over the selected range. Zoom the time picker to the minutes before a crash to see whether anything was running hot. Colours are general guidance; each part''s own limit is what matters (GPU: see the slowdown line in GPU temperatures).' @(
    HV 'max' 'temp' $GPU '^GPU Temperature$' 'GPU core'
    HV 'max' 'temp' $GPU '^GPU Hot ?Spot Temperature$' 'GPU hot spot'
    HV 'max' 'temp' $GPU '^GPU Memory Junction Temperature$' 'GPU mem junction'
    HV 'max' 'temp' $GPU '^GPU Memory [A-H][01] Temperature$' 'VRAM module (hottest)'
    HV 'max' 'temp' $CPU $RX_CPU_TEMP_MAIN 'CPU'
    HV 'max' 'temp' $CPU '^CPU IOD Hotspot$' 'CPU IOD hotspot'
    HV 'max' 'temp' $DIMM '^SPD Hub Temperature$' 'DIMM (hottest)'
    HV 'max' 'temp' $DIMMT $RX_DIMMT 'DIMM (hottest)'
    HV 'max' 'temp' $MB '^VRM$|^VRM MOS$|^MOS$' 'Motherboard VRM'
    HV 'max' 'temp' $SMART '^Drive Temperature$' 'SSD (hottest)'
    HV 'max' 'temp' $WV '.' 'GPU power connector'
) 'celsius' 0 110 'green:0,orange:80,red:90' @(
    (Ov 'byName' 'GPU power connector' @{ 'thresholds' = (Th 'green:0,orange:60,red:80') })
    (Ov 'byRegexp' '/mem junction|VRAM/' @{ 'thresholds' = (Th 'green:0,orange:90,red:100') })
    (Ov 'byName' 'CPU' @{ 'thresholds' = (Th "green:0,orange:$($CPUHOT - 10),red:$CPUHOT") })
    (Ov 'byName' 'DIMM (hottest)' @{ 'thresholds' = (Th 'green:0,orange:60,red:75') })
    (Ov 'byName' 'SSD (hottest)' @{ 'thresholds' = (Th 'green:0,orange:60,red:70') })
)
BarP 110 'Time spent limited / throttling (range)' 'Percent of the received samples in the range in which each limiter was active. Power limiting and hitting the top of the voltage curve are normal behaviour under heavy load, not faults. Thermal throttling or PROCHOT before a crash points to cooling or VRM problems. (GPU "Reliability Voltage" is reported as always on by modern NVIDIA cards and is not shown.)' @(
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Power'" 'GPU power limit' (Has $GPU '^Performance Limit - Power$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Thermal'" 'GPU thermal limit' (Has $GPU '^Performance Limit - Thermal$' 'other')
    # AMD GPUs (HWiNFO names, as on a captured Radeon): Throttle Reason - Power / Thermal / Current
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Throttle Reason - Power'" 'GPU power limit (AMD)' (Has $GPU '^Throttle Reason - Power$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Throttle Reason - Thermal'" 'GPU thermal limit (AMD)' (Has $GPU '^Throttle Reason - Thermal$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Max Operating Voltage'" 'GPU max voltage limit' (Has $GPU '^Performance Limit - Max Operating Voltage$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (HTC)'" 'CPU thermal throttle (HTC)' (Has $CPU '^Thermal Throttling \(HTC\)$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (PROCHOT CPU)'" 'CPU PROCHOT' (Has $CPU '^Thermal Throttling \(PROCHOT CPU\)$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (PROCHOT EXT)'" 'PROCHOT external (VRM)' (Has $CPU '^Thermal Throttling \(PROCHOT EXT\)$' 'other')
    # Intel reports core throttling per core (P-core 0 Thermal Throttling, ...): share of intervals in which any core throttled.
    Q "SELECT mean(""m"")*100 FROM (SELECT max(""other"") AS ""m"" FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" =~ /^Core Thermal Throttling$|^[PE]-core \d+ Thermal Throttling$/ GROUP BY time(`$__interval)) WHERE `$timeFilter" 'CPU core thermal throttling (any core)' (Has $CPU '^Core Thermal Throttling$|^[PE]-core \d+ Thermal Throttling$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Package/Ring Thermal Throttling'" 'CPU package thermal throttling' (Has $CPU '^Package\/Ring Thermal Throttling$' 'other')
) 'percent' 0 100 'green:0,orange:1,red:10' @(
    (Ov 'byRegexp' '/power limit|max voltage/' @{ 'thresholds' = (Th 'green:0,orange:50,red:101') })
)
GaugeP 111 'Peak VRAM used' 'Highest share of the GPU''s memory in use. Near 100% = VRAM exhaustion, which causes stutter and can crash games.' @(
    HV 'max' 'usage' $GPU '^GPU Memory Usage$' 'VRAM'
) 'percent' 0 100 'green:0,orange:80,red:95'
GaugeP 112 'Peak commit charge' 'Highest Windows commit charge as % of the commit limit (RAM + page file). At ~100% Windows refuses new allocations, so a crash then is consistent with running out of memory (not proof of it: check the game''s own error). If so, enlarge the page file or close background apps.' @(
    HV 'max' 'other' $SYS '^Virtual Memory Load$' 'Commit'
) 'percent' 0 100 'green:0,orange:80,red:90'
GaugeP 113 'Peak RAM used' 'Highest physical memory load in the range.' @(
    HV 'max' 'other' $SYS '^Physical Memory Load$' 'RAM'
) 'percent' 0 100 'green:0,orange:85,red:95'
GaugeP 114 'Peak CPU limit use' 'Highest of PPT / TDC / EDC as % of their limits (AMD). 100% = the CPU is held back by a power/current limit, which is normal boost behaviour, not a fault.' @(
    HV 'max' 'usage' $CPU '^CPU (PPT|TDC|EDC) Limit$' 'Limit'
) 'percent' 0 100 'green:0,orange:90,red:99'
StatP 115 'Peak pin current' 'Highest current on any single 12V-2x6 pin in the range (Thermal Grizzly WireView). The connector is rated about 9.2 A per pin; one pin near or above that while the others are lower means an uneven load - check the cable and connector seating. Informational: it does not replace the WireView''s own protection.' @(
    HV 'max' 'current' $WV '(?i)pin' 'Peak pin'
) 'amp' 'green:0,orange:8.5,red:9.2' 'lastNotNull' 'n/a'

# ======================================================================== 2. GAMING
$fpsCol = { param($n) Ov 'byName' $n @{ 'unit' = 'suffix: FPS'; 'decimals' = 0; 'custom.cellOptions' = [ordered]@{ type = 'color-text' }; 'thresholds' = (Th 'red:0,orange:30,green:60'); 'color' = [ordered]@{ mode = 'thresholds' } } }
TableP 204 'Games in this range' "Every game HWiNFO's PresentMon sensor saw in the selected range, played longest first: time played (an estimate: the number of samples times the interval, $HwinfoInterval; gaps in HWiNFO's data count as not played), and the average of its sampled average and 1%-low FPS. Desktop apps, browsers and launchers are left out." @(
    Q "SELECT count(""other"") * $hwiv / 60 AS ""Played (est. min)"", mean(""other"") AS ""FPS avg"" FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName""" '' $PM 'table'
    Q "SELECT mean(""other"") AS ""1% low FPS"" FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (1% low)' GROUP BY ""sensorName""" '' $PM 'table'
) @(
    (Ov 'byName' 'sensorName' @{ 'displayName' = 'Game'; 'mappings' = @([ordered]@{ type = 'regex'; options = [ordered]@{ pattern = $GAMENAME; result = [ordered]@{ text = '$1'; index = 0 } } }) })
    (Ov 'byName' 'Played (est. min)' @{ 'unit' = 'suffix: min'; 'decimals' = 0 })
    (& $fpsCol 'FPS avg'), (& $fpsCol '1% low FPS')
) @(
    [ordered]@{ id = 'merge'; options = [ordered]@{} }
    [ordered]@{ id = 'organize'; options = [ordered]@{ excludeByName = [ordered]@{ Time = $true }; indexByName = [ordered]@{ sensorName = 0; 'Played (est. min)' = 1; 'FPS avg' = 2; '1% low FPS' = 3 } } }
    [ordered]@{ id = 'sortBy'; options = [ordered]@{ sort = @([ordered]@{ field = 'Played (est. min)'; desc = $true }) } })
# Games: a line breaks after 15 s without frames (loading, menus, alt-tab), or three HWiNFO intervals if longer.
$gameGap = [long][math]::Max(15000, 3000 * $hwiv)
$gameTs = TSCustom 'line' 10 'none' $gameGap 'auto'
TS 201 'FPS (per game, sampled)' 'HWiNFO PresentMon framerate per game (each point is HWiNFO''s value over its recent frames). Presented = frames the game rendered; Displayed = frames actually shown (differs with frame generation/VRR). 1%/0.1% lows here are HWiNFO''s short-window values, not session-wide percentiles. Gaps = the game was not presenting frames (loading, minimised, hung, crashed) - compare with the red event markers.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^Framerate Presented \(avg\)$|^Framerate Presented \(1% low\)$|^Framerate Presented \(0\.1% low\)$|^Framerate Displayed \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'suffix: FPS' 0 $null 'green:0' @() $gameTs
TS 202 'Frame time & pacing (per game, worst per interval)' 'Frame time in ms (lower is better). Avg = typical frame, 99% = the slow frames you feel as stutter, Animation Error = pacing irregularity. Uses the worst sample per interval so spikes are not averaged away; single-frame hitches shorter than HWiNFO''s window can still be smoothed out.' @(
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^Frame Time Presented \(avg\)$|^Frame Time Presented \(99%\)$|^Animation Error \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'ms' 0 $null 'green:0' @() $gameTs
TS 203 'CPU-bound vs GPU-bound (per game)' 'PresentMon per-frame timings (averaged by HWiNFO). GPU Busy close to the frame time = GPU-bound. CPU Busy close to the frame time with GPU Busy well below (GPU Wait rising) = CPU-bound. A CPU Busy spike with flat GPU Busy = CPU/shader-compile/streaming stutter.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^CPU Busy \(avg\)$|^GPU Busy \(avg\)$|^CPU Wait \(avg\)$|^GPU Wait \(avg\)$|^Frame Time Presented \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'ms' 0 $null 'green:0' @() (TSCustom 'line' 0 'none' $gameGap 'auto')

# ======================================================================== 3. GPU
TS 301 'GPU temperatures' 'Core, hot spot and memory-junction temperature (peak per interval). Dashed red: the temperature at which the driver starts slowing the GPU (nvidia-smi), when reported. Hot spot more than ~20 C above core suggests poor paste/mount.' @(
    HQ 'max' 'temp' $GPU '^GPU Temperature$|^GPU Hot ?Spot Temperature$|^GPU Memory Junction Temperature$'
    Q "SELECT last(""temperature_slow_threshold"") FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Slowdown threshold (GPU $tag_index)' $NV
) 'celsius' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/Slowdown/' @{ 'custom.lineStyle' = $DASHED; 'custom.fillOpacity' = 0; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
TS 302 'GPU power' 'Board power and its rails (peak per interval), with the power limit the driver currently enforces (dashed, nvidia-smi). Sitting at the limit is normal under heavy load. "% of TDP" (right axis). Sharp transients just before a black screen/reboot point to PSU or 12V connector issues.' @(
    HQ 'max' 'power' $GPU "$RX_GPU_POWER|^GPU 12VHPWR Power$|^GPU 16-pin HVPWR Power$|^GPU PCIe \+12V Input Power$|^GPU Core \(NVVDD\) Input Power \(sum\)$"
    HQ 'max' 'other' $GPU '^Total GPU Power \[% of TDP\]$'
    Q "SELECT last(""power_limit"") FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Power limit (GPU $tag_index)' $NV
) 'watt' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/% of TDP/' @{ 'unit' = 'percent'; 'custom.axisPlacement' = 'right'; 'custom.lineStyle' = $DASHED })
    (Ov 'byRegexp' '/Power limit/' @{ 'custom.lineStyle' = $DASHED; 'custom.fillOpacity' = 0; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
TS 303 'GPU clocks & core voltage' 'Core/memory clocks (MHz, left) and core voltage (right). With an overclock, crashes often follow the highest clock/voltage points; at stock, a sudden clock collapse marks the fault moment.' @(
    HQ 'mean' 'clock' $GPU '^GPU Clock$|^GPU Effective Clock$|^GPU Memory Clock$|^GPU Video Clock$'
    HQ 'mean' 'volt' $GPU '^GPU Core Voltage$'
) 'suffix: MHz' 0 $null 'green:0' @( (Ov 'byName' 'GPU Core Voltage' $RIGHT_V) )
TS 304 'GPU utilization' 'Core load, memory-controller load, PCIe bus load and D3D usage. Core load well below 100% while FPS is low = CPU-bound or engine-limited.' @(
    HQ 'mean' 'usage' $GPU '^GPU Core Load$|^GPU Memory Controller Load$|^GPU Bus Load$|^GPU D3D Usage$|^GPU Utilization$'
) 'percent' 0 100 'green:0'
TS 305 'VRAM in use' 'Dedicated VRAM in use (peak per interval), with the card''s total memory (dashed, nvidia-smi). Getting close to the total = VRAM exhaustion (stutter, texture pop-in, possible crash).' @(
    HQ 'max' 'other' $GPU '^GPU D3D Memory Dedicated$|^GPU Memory Allocated$'
    Q "SELECT last(""memory_total"") FROM ""nvidia_smi"" WHERE $TF GROUP BY time(`$__interval), ""index"" fill(null)" 'Total VRAM (GPU $tag_index)' $NV
) 'decmbytes' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/Total VRAM/' @{ 'custom.lineStyle' = $DASHED; 'custom.fillOpacity' = 0; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
BarP 306 'VRAM module temps (peak in range)' 'Peak temperature of each memory module. One module much hotter than the rest = thermal pad/contact problem.' @(
    Q "SELECT max(""temp"") FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /^GPU Memory [A-H][01] Temperature$/ GROUP BY ""readingName""" '$tag_readingName' (Has $GPU '^GPU Memory [A-H][01] Temperature$' 'temp')
) 'celsius' 0 110 'green:0,orange:90,red:100'
StateP 307 'GPU limit reasons' 'What caps GPU boost at each moment (red = active, empty = no data). Power = power limit; Thermal = temperature limit; Max Operating Voltage = top of the V/F curve; Utilization = GPU not fully loaded (CPU-bound or menu/loading). AMD GPUs report Throttle Reason - Power / Thermal / Current (current = electrical limit). Power and voltage limits are normal under load. Reliability Voltage is blue: modern NVIDIA cards report it as active all the time, even at idle; it is not a problem.' @(
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /^Performance Limit - (Power|Thermal|Max Operating Voltage|Utilization)$/ GROUP BY time(`$__interval), ""readingName"" fill(null)" '$tag_readingName' (Has $GPU '^Performance Limit - (Power|Thermal|Max Operating Voltage|Utilization)$' 'other')
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /^Throttle Reason - (Power|Thermal|Current)$/ GROUP BY time(`$__interval), ""readingName"" fill(null)" '$tag_readingName' (Has $GPU '^Throttle Reason - (Power|Thermal|Current)$' 'other')
    Q "SELECT max(""other"")*2 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Reliability Voltage' GROUP BY time(`$__interval) fill(null)" 'Reliability Voltage (normal)' (Has $GPU '^Performance Limit - Reliability Voltage$' 'other')
)
$pcieErrRx = '^(Replay Count|Replay Rollover Count|Receiver Errors|Correctable Error Count|Non-Fatal Error Count|Fatal Error Count|Bad TLP Count|Bad DLLP Count|NAKs Received Count|NAKs Sent Count|LCRC Error Count|Unsupported Request Count|PCIe Lane [0-9]+ Errors)$'
TS 308 'GPU PCIe link health' 'Bars: PCIe link recoveries per interval by classification - SUSPECTED under load (red: GPU busy, link steady at its reference speed), during link-speed changes (grey: idle power saving, or a driver reset), at low load (blue), and unclassified (yellow: not enough fresh evidence, e.g. right after a restart or a data gap) - plus actual PCIe error counter increases (orange). Line (right axis): link speed in GT/s. Older data (before the classifier update) only has under load / other.' @(
    Q "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $TF AND $GPUTAG GROUP BY time(`$__interval) fill(null)" 'Suspected (under load)' $PCIE
    Q "SELECT sum(""recoveries_link_transition"") FROM ""gpu_pcie_health"" WHERE $TF AND $GPUTAG GROUP BY time(`$__interval) fill(null)" 'Link speed change / reset' $PCIE
    Q "SELECT sum(""recoveries_low_load"") FROM ""gpu_pcie_health"" WHERE $TF AND $GPUTAG GROUP BY time(`$__interval) fill(null)" 'Low load' $PCIE
    Q "SELECT sum(""recoveries_unclassified"") FROM ""gpu_pcie_health"" WHERE $TF AND $GPUTAG GROUP BY time(`$__interval) fill(null)" 'Unclassified' $PCIE
    Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(max(""other"")) AS ""d"" FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /$pcieErrRx/ GROUP BY time(`$__interval), ""readingName"") WHERE `$timeFilter GROUP BY time(`$__interval) fill(null)" 'PCIe errors (all counters)' (Has $GPU $pcieErrRx 'other')
    HQ 'min' 'other' $GPU '^PCIe Link Speed$' 'Link speed'
) 'short' 0 $null 'green:0' @(
    (Ov 'byName' 'Suspected (under load)' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
    (Ov 'byName' 'Link speed change / reset' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'text' } })
    (Ov 'byName' 'Low load' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'blue' } })
    (Ov 'byName' 'Unclassified' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'yellow' } })
    (Ov 'byName' 'PCIe errors (all counters)' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'orange' } })
    (Ov 'byName' 'Link speed' @{ 'custom.drawStyle' = 'line'; 'custom.fillOpacity' = 0; 'custom.axisPlacement' = 'right'; 'unit' = 'suffix: GT/s'; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'purple' } })
) (TSCustom 'bars' 80)

# ======================================================================== 3b. GPU POWER CONNECTOR (Thermal Grizzly WireView Pro II)
# Reading names as HWiNFO shows them for the WireView Pro II: "Pin 1 Current" .. "Pin 6 Current",
# "Pin N Voltage", "Total Current", "Total Power", "Average Pin Voltage", "Temperature In/Out".
# The device also reports two external temperature probes, PSU capability (cable sense pins),
# fan duty and fault flags; HWiNFO's names for those are not confirmed, so those queries match
# keywords. Queries match loosely (field type + "pin"/"total") so small naming differences still work.
# Note: Grafana override regexes run in the browser (JavaScript): no (?i), use [Xx] classes.
$WVNOTE = ' Software monitoring is informational: it cannot guarantee electrical safety and does not replace the WireView''s own alarms or a correctly seated, rated cable.'
$WVSPREAD = "SELECT max(""spread"") FROM (SELECT max(""current"") - min(""current"") AS ""spread"" FROM ""hwinfo"" WHERE $TF AND $($WV.Influx) AND ""readingName"" =~ /(?i)pin/ GROUP BY time(10s)) WHERE `$timeFilter GROUP BY time(`$__interval) fill(null)"
$wvCustom = TSCustom; $wvCustom.thresholdsStyle = [ordered]@{ mode = 'dashed' }
TS 361 'Pin currents (12V-2x6)' ('Current on each of the six 12V pins (peak per interval). Under load they should sit close together. Dashed lines: ~8.5 A (orange) and the ~9.2 A per-pin rating (red). One pin running far above the rest is how melted connectors start.' + $WVNOTE) @(
    HQ 'max' 'current' $WV '(?i)pin'
) 'amp' 0 $null 'green:0,orange:8.5,red:9.2' @() $wvCustom
TS 368 'Pin power' 'Power through each of the six 12V pins (peak per interval): current times that pin''s voltage, as the WireView reports it. Under load they should sit close together, like the currents.' @(
    HQ 'max' 'power' $WV '(?i)^pin'
) 'watt' 0 $null 'green:0' @() $wvCustom
TS 362 'Pin current imbalance' ('Highest minus lowest pin current at the same moment (worst per interval, compared within 10 s buckets). A few amps of spread under heavy load is common; a large or growing spread points to a worn or badly seated cable/connector.' + $WVNOTE) @(
    Q $WVSPREAD 'Max - min pin current' (Has $WV '(?i)pin' 'current')
) 'amp' 0 $null 'green:0,orange:3,red:5' @() $wvCustom
TS 363 'Connector power & current' 'Total power (left) and current (right) through the GPU power connector as measured by the WireView (peak per interval). It should roughly match the GPU''s own board power reading. The dashed line is the power the PSU cable advertises through its sense pins (600 / 450 / 300 / 150 W): power above it means the cable is being asked for more than it is rated for.' @(
    HQ 'max' 'power' $WV '(?i)total'
    HQ 'max' 'current' $WV '(?i)total'
    HQ 'last' 'power' $WV '(?i)capab|psu|limit'
) 'watt' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/Current/' @{ 'unit' = 'amp'; 'custom.axisPlacement' = 'right' })
    (Ov 'byRegexp' '/[Cc]apab|PSU|[Pp]su|[Ll]imit/' @{ 'custom.lineStyle' = $DASHED; 'custom.fillOpacity' = 0; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
TS 364 'Connector temperatures' 'Every WireView temperature sensor (peak per interval): the two onboard sensors at the connector input and output, plus the external probes if connected (an unconnected probe simply has no line). A steady climb at constant load, or one sensor running well above the others, points to a hot pin or poor contact.' @(
    HQ 'max' 'temp' $WV '.'
) 'celsius' 0 $null 'green:0,orange:60,red:80' @() $wvCustom
TS 365 'Pin voltages' 'Voltage at each 12V pin (lowest per interval). Should stay close to 12 V; sagging below ~11.4 V under load means a weak PSU rail, cable or connector.' @(
    HQ 'min' 'volt' $WV '(?i)pin'
) 'volt' $null $null 'red:0,orange:11.4,green:11.7' @() $wvCustom
StateP 366 'WireView fault flags' ('The WireView''s own protection alarms: chip or probe over-temperature, total over-current, single-wire over-current, over-power and current imbalance (red = active in that interval, empty = no data). Any red here deserves a look at the cable and connector, even if the GPU kept running.' + $WVNOTE) @(
    HQ 'max' 'other' $WV '(?i)fault|alarm|warn|over|imbalance|exceed|limit'
) 'FAULT' -AnyNonZeroBad
TS 367 'WireView fan' 'Duty of the fan header on the WireView (%), if you use it to cool the connector area.' @(
    HQ 'mean' 'usage' $WV '(?i)fan'
) 'percent' 0 100 'green:0'

# ======================================================================== 4. CPU
TS 401 'CPU temperatures' "Control temperature, die/package and per-core temps (peak per interval). This CPU family throttles around $CPUHOT C." @(
    HQ 'max' 'temp' $CPU "$RX_CPU_TEMP_MAIN|^CPU CCD\d \(Tdie\)$|^CPU Die \(average\)$|^CPU IOD Hotspot$|^Core\d+ \(CCD\d\)$|^Core Max$|^CPU IA Cores$|^CPU GT Cores \(Graphics\)$"
) 'celsius' 0 $null "green:0,orange:$($CPUHOT - 10),red:$CPUHOT"
TS 402 'CPU power' 'Package power and its rails (peak per interval).' @(
    HQ 'max' 'power' $CPU '^CPU Package Power$|^CPU Core Power \(SVI\d TFN\)$|^CPU SoC Power \(SVI\d TFN\)$|^CPU PPT$|^IA Cores Power$|^System Agent Power$'
) 'watt' 0 $null 'green:0'
TS 403 'CPU limit headroom (% of limit)' 'How close the CPU is to each limit: PPT (package power), TDC (sustained current), EDC (peak current) and Thermal. 100% = that limit is holding clocks back, which is normal boost behaviour. EDC at 100% exactly at crash times can point at an unstable PBO/Curve Optimizer setting.' @(
    HQ 'max' 'usage' $CPU '^CPU PPT Limit$|^CPU TDC Limit$|^CPU EDC Limit$|^Thermal Limit$'
) 'percent' 0 100 'green:0,orange:90,red:100'
TS 404 'CPU usage: total vs busiest thread' 'Total CPU usage vs the single busiest thread. Busiest thread near 100% while total is low = the game is limited by one main/render thread (classic CPU bottleneck / stutter source).' @(
    Q "SELECT mean(""usage_user"") + mean(""usage_system"") FROM ""cpu"" WHERE $TF AND ""cpu"" = 'cpu-total' GROUP BY time(`$__interval) fill(null)" 'CPU total'
    HQ 'max' 'usage' $CPU '^Max CPU\/Thread Usage$' 'Busiest thread'
) 'percent' 0 100 'green:0'
TS 405 'CPU effective clocks' 'Average and per-core effective clocks, with the global frequency limit where reported. Clocks collapsing well below the limit under load = throttling.' @(
    HQ 'mean' 'clock' $CPU '^Average Effective Clock$|^Core \d+ T0 Effective Clock$|^P-core \d+ T0 Effective Clock$|^E-core \d+ (T0 )?Effective Clock$|^Frequency Limit - Global$'
) 'suffix: MHz' 0 $null 'green:0' @(
    (Ov 'byName' 'Frequency Limit - Global' @{ 'custom.lineStyle' = $DASHED; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
StateP 406 'CPU throttling' 'Red = active, empty = no data. AMD: HTC = thermal throttling; PROCHOT CPU = CPU hit its own hot limit; PROCHOT EXT = the motherboard (usually VRM) told the CPU to throttle. Intel: core/package thermal throttling and critical-temperature flags.' @(
    HQ 'max' 'other' $CPU '^Thermal Throttling \((HTC|PROCHOT CPU|PROCHOT EXT)\)$|^Core Thermal Throttling$|^Package\/Ring Thermal Throttling$|^Core Critical Temperature$|^Package\/Ring Critical Temperature$'
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" =~ /^[PE]-core \d+ Thermal Throttling$/ GROUP BY time(`$__interval) fill(null)" 'Any core thermal throttling' (Has $CPU '^[PE]-core \d+ Thermal Throttling$' 'other')
) 'THROTTLING'

# ======================================================================== 5. MEMORY
TS 501 'System memory pressure' 'Physical RAM load, commit charge (% of commit limit) and page-file usage. Commit charge near 100% can cause "out of memory" game crashes even when RAM looks free; a crash at that point is consistent with it, not proof.' @(
    HQ 'max' 'other' $SYS '^Physical Memory Load$|^Virtual Memory Load$|^Page File Usage$'
) 'percent' 0 100 'green:0,orange:85,red:95' @(
    (Ov 'byName' 'Virtual Memory Load' @{ 'displayName' = 'Commit charge (% of limit)' })
    (Ov 'byName' 'Physical Memory Load' @{ 'displayName' = 'RAM used' })
)
TS 502 'Commit charge vs limit' 'Stacked: committed memory + remaining commit headroom = the commit limit (RAM + page file). When the headroom band shrinks to ~0, allocations fail and games crash.' @(
    HQ 'mean' 'other' $SYS '^Virtual Memory Committed$|^Virtual Memory Available$'
) 'decmbytes' 0 $null 'green:0' @(
    (Ov 'byName' 'Virtual Memory Committed' @{ 'displayName' = 'Committed'; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'orange' } })
    (Ov 'byName' 'Virtual Memory Available' @{ 'displayName' = 'Headroom'; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'text' } })
) (TSCustom 'line' 40 'normal')
TS 503 'DIMM temperatures' 'Temperature per DIMM (peak per interval): DDR5 SPD hub, or the thermal sensor on DDR4 modules that have one. Memory errors become more likely above ~60-70 C, especially with EXPO/XMP or overclocks.' @(
    Q "SELECT max(""temp"") FROM ""hwinfo"" WHERE $TF AND $($DIMM.Influx) AND ""readingName"" = 'SPD Hub Temperature' GROUP BY time(`$__interval), ""sensorName"" fill(null)" '$tag_sensorName' (Has $DIMM '^SPD Hub Temperature$' 'temp')
    HQ 'max' 'temp' $DIMMT $RX_DIMMT
) 'celsius' 0 $null 'green:0,orange:60,red:75'
TS 504 'DIMM voltages' 'On-DIMM PMIC output rails (lowest per interval). VDD/VDDQ should sit at the EXPO/XMP voltage; dips under load can cause memory errors.' @(
    Q "SELECT min(""volt"") FROM ""hwinfo"" WHERE $TF AND $($DIMM.Influx) AND ""readingName"" =~ /^VDD \(SWA\) Voltage$|^VDDQ \(SWB\) Voltage$|^VPP \(SWC\) Voltage$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_readingName - $tag_sensorName' (Has $DIMM '^VDD \(SWA\) Voltage$' 'volt')
) 'volt' $null $null 'green:0'
StateP 505 'DRAM PMIC fault flags' 'DDR5 power-management-chip alarms per DIMM: over-temperature, over-voltage, under-voltage (red = active, empty = no data). Any red = memory power delivery tripped - a strong lead for random crashes.' @(
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($DIMM.Influx) AND ""readingName"" =~ /^PMIC (High Temperature|Over Voltage|Under Voltage)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_readingName - $tag_sensorName' (Has $DIMM '^PMIC (High Temperature|Over Voltage|Under Voltage)$' 'other')
) 'FAULT'
StatP 506 'Memory configuration (latest)' 'Current memory clock (MCLK), memory-controller clock (UCLK), Infinity Fabric clock (FCLK) and primary timings. If these change after a crash, the BIOS reset or EXPO/XMP was disabled.' @(
    HV 'last' 'clock' $MEMT '^Memory Clock$' 'MCLK'
    HV 'last' 'clock' $CPU '^Memory Controller Clock \(UCLK\)$' 'UCLK'
    HV 'last' 'clock' $CPU '^Infinity Fabric Clock \(FCLK\)$' 'FCLK'
    Q "SELECT last(""other"") FROM ""hwinfo"" WHERE $TF AND $($MEMT.Influx) AND ""readingName"" =~ /^(Tcas|Trcd|Trp|Tras|Trc|Trfc|Command Rate)$/ GROUP BY ""readingName""" '$tag_readingName' (Has $MEMT '^(Tcas|Trcd|Trp|Tras)$' 'other')
) 'none' 'text:0' 'lastNotNull' 'n/a' @( (Ov 'byRegexp' '/CLK/' @{ 'unit' = 'suffix: MHz' }) ) 'value_and_name'

# ======================================================================== 6. POWER / BOARD / COOLING
TS 601 '12 V rails (lowest per interval)' 'Lowest 12 V reading per interval at the motherboard and at the GPU. ATX allows 11.4-12.6 V. Dips toward the red zone when GPU power spikes = PSU or cable/connector problem, a common cause of black screens and reboots.' @(
    HQ 'min' 'volt' $MB '^\+?12V$' 'Board +12V'
    HQ 'min' 'volt' $GPU '^GPU 12VHPWR Voltage$|^GPU 16-pin HVPWR Voltage$|^GPU PCIe \+12V Input Voltage$|^GPU 8-pin #\d Input Voltage$'
) 'volt' 11.2 12.8 'red:0,orange:11.4,green:11.6'
TS 602 'CPU / SoC / memory-controller voltages' 'CPU core and SoC/uncore rails from CPU telemetry, plus board-reported Vcore and memory-controller rails. Crashes at idle/light load with low Vcore = Curve Optimizer / undervolt too aggressive.' @(
    HQ 'mean' 'volt' $CPU '^CPU VDDCR_VDD Voltage \(SVI\d TFN\)$|^CPU VDDCR_SOC Voltage \(SVI\d TFN\)$|^CPU VDD_MISC Voltage \(SVI\d TFN\)$|^CPU Core Voltage \(SVI\d TFN\)$|^SoC Voltage \(SVI\d TFN\)$|^Vcore$|^IA Cores Voltage$|^VID$'
    HQ 'mean' 'volt' $MB '^Vcore$|^CPU VDDIO \/ MC$|^CPU NB\/SoC$|^DRAM$|^VTT$|^CPU VDD2$|^VCCSA$|^VCCIO$'
) 'volt' $null $null 'green:0'
TS 603 '5 V / 3.3 V rails (lowest per interval)' 'Secondary PSU rails. ATX allows +/-5%: 4.75-5.25 V and 3.14-3.47 V.' @(
    HQ 'min' 'volt' $MB '^\+?5V$|^\+?3\.3V$|^3VCC$|^3VSB$|^AVCC3?$|^AVSB$|^VSB$'
) 'volt' $null $null 'green:0'
TS 604 'Motherboard / VRM temps' 'Board, CPU-socket, chipset and VRM temperatures (peak per interval). VRM above ~100 C can trigger PROCHOT throttling.' @(
    HQ 'max' 'temp' $MB '^Motherboard$|^CPU$|^VRM$|^VRM MOS$|^MOS$|^Chipset$|^PCH$|^System\d*$|^CPU Socket$'
) 'celsius' 0 $null 'green:0,orange:85,red:100'
TS 605 'Fans & pumps (RPM)' 'Every fan/pump HWiNFO reports (motherboard headers, GPU, fan controllers). A fan or pump dropping to 0 RPM before a thermal crash is the smoking gun (some fans stop at idle on purpose).' @(
    Q "SELECT mean(""fan"") FROM ""hwinfo"" WHERE $TF GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_readingName' ($NoPrune -or [bool]($Readings | Where-Object Field -eq 'fan'))
) 'rpm' 0 $null 'green:0'

# ======================================================================== 6b. OTHER DEVICES
# Any HWiNFO device no panel above is made for (a fan or pump controller, a VRM or chipset sensor, an EC, a battery, a
# device nobody has written panels for yet) gets panels of its own: one per kind of reading, from what the profile
# found. So new hardware appears after a rescan without a flag. Fans are in "Fans & pumps" already; Network and WHEA
# have their own panels.
$RX_COVERED = '^d?GPU \[#\d+\]: |^CPU \[#\d+\]: |' + $MB.Rx + '|^System: |^Memory Timings$|^DDR\d DIMM |^DIMM Temperature Sensor$|' +
    '^S\.M\.A\.R\.T\.: |^Drive: |(?i)wireview|^PresentMon|^Network: |^Windows Hardware Errors'
$KINDS = @(
    @{ Field = 'temp'; Title = 'temperatures'; Unit = 'celsius'; Agg = 'max' }
    @{ Field = 'power'; Title = 'power'; Unit = 'watt'; Agg = 'max' }
    @{ Field = 'volt'; Title = 'voltages'; Unit = 'volt'; Agg = 'mean' }
    @{ Field = 'current'; Title = 'currents'; Unit = 'amp'; Agg = 'max' }
    @{ Field = 'clock'; Title = 'clocks'; Unit = 'rotmhz'; Agg = 'mean' }
    @{ Field = 'usage'; Title = 'load'; Unit = 'percent'; Agg = 'mean' }
    @{ Field = 'other'; Title = 'other readings'; Unit = 'none'; Agg = 'mean' }
)
$otherIds = @(); $nextId = 2001
$otherSensors = @($Readings | Where-Object { $_.Sensor -notmatch $RX_COVERED } | ForEach-Object { $_.Sensor } | Select-Object -Unique | Sort-Object)
foreach ($s in $otherSensors) {
    foreach ($k in $KINDS) {
        $rs = @($Readings | Where-Object { $_.Sensor -eq $s -and $_.Field -eq $k.Field })
        if (-not $rs.Count -or $otherIds.Count -ge 40) { continue }
        # One unit for "other" readings (flow, level, a count) when they share it; otherwise none.
        $units = @($rs | ForEach-Object { "$($_.Unit)" } | Select-Object -Unique)
        $unit = if ($k.Field -ne 'other') { $k.Unit } elseif ($units.Count -eq 1 -and $units[0]) { "suffix: $($units[0])" } else { 'none' }
        $q = "SELECT $($k.Agg)(""$($k.Field)"") FROM ""hwinfo"" WHERE $TF AND ""sensorName"" = '$($s.Replace('\', '\\').Replace("'", "\'"))' GROUP BY time(`$__interval), ""readingName"" fill(null)"
        TS $nextId "${s}: $($k.Title)" "Every $($k.Title) reading HWiNFO reports for $s ($($k.Agg) per interval). Found by the hardware scan; no panel is made for this device otherwise." @(Q $q '$tag_readingName') $unit
        $otherIds += $nextId; $nextId++
    }
}

# ======================================================================== 7. STORAGE
TS 701 'SSD temperatures' 'NVMe/SATA drive temperatures (peak per interval). Most NVMe drives throttle around 70-80 C.' @(
    Q "SELECT max(""temp"") FROM ""hwinfo"" WHERE $TF AND ""sensorName"" =~ /^(S\.M\.A\.R\.T\.|Drive): / AND ""readingName"" =~ /^Drive Temperature( \d)?$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' ($NoPrune -or [bool]($Readings | Where-Object { $_.Sensor -match '^(S\.M\.A\.R\.T\.|Drive): ' -and $_.Reading -match '^Drive Temperature' }))
) 'celsius' 0 $null 'green:0,orange:60,red:70'
TS 702 'Disk I/O (system drive)' 'Read/write throughput on the Windows system drive. Heavy streaming right before a hitch/crash can indicate asset streaming or page-file pressure.' @(
    Q "SELECT non_negative_derivative(mean(""read_bytes""), 1s) FROM ""diskio"" WHERE $TF AND ""name"" =~ /$SYSDRIVES/ GROUP BY time(`$__interval), ""name"" fill(null)" 'Read $tag_name'
    Q "SELECT non_negative_derivative(mean(""write_bytes""), 1s) FROM ""diskio"" WHERE $TF AND ""name"" =~ /$SYSDRIVES/ GROUP BY time(`$__interval), ""name"" fill(null)" 'Write $tag_name'
) 'Bps' 0 $null 'green:0'
StatP 703 'SSD health (SMART)' 'Latest SMART values per drive. Remaining Life / Available Spare should be high; Failure/Warning must read OK.' @(
    Q "SELECT last(""usage"") FROM ""hwinfo"" WHERE $TF AND $($SMART.Influx) AND ""readingName"" =~ /^Drive Remaining Life$|^Drive Available Spare$/ GROUP BY ""sensorName"", ""readingName""" '$tag_readingName' (Has $SMART '^Drive Remaining Life$|^Drive Available Spare$' 'usage')
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($SMART.Influx) AND ""readingName"" =~ /^Drive Failure$|^Drive Warning$/ GROUP BY ""sensorName"", ""readingName""" '$tag_readingName' (Has $SMART '^Drive Failure$|^Drive Warning$' 'other')
) 'percent' 'red:0,orange:10,green:20' 'lastNotNull' 'n/a' @(
    (Ov 'byRegexp' '/Failure|Warning/' @{ 'unit' = 'none'; 'thresholds' = (Th 'green:0,red:0.5'); 'mappings' = $OKBAD_MAP })
) 'value_and_name'

# ======================================================================== 7b. NETWORK
# Physical adapters only: virtual, tunnel and capture adapters would double-count or add noise.
$NETF = '"instance" !~ /(?i)(isatap|teredo|6to4|ip-https|loopback|pseudo|virtual|hyper-v|vethernet|vpn|wan miniport|tap-|wireguard|tailscale|zerotier|npcap|bluetooth|kernel debug|vmware|virtualbox)/'
TS 1101 'Network throughput per adapter' 'Bits per second per physical network adapter: received above the line, sent below it (negative). Virtual adapters (Hyper-V, VPN, loopback...) are hidden, and so are adapters without traffic. A game stuttering while the line spikes points at downloads or streaming competing with the game; lag with a quiet line points at the network or the server, not the PC.' @(
    Q "SELECT mean(""Bytes_Received_persec"") * 8 FROM ""win_net"" WHERE $TF AND $NETF AND ""Bytes_Received_persec"" > 0 GROUP BY time(`$__interval), ""instance"" fill(null)" 'In $tag_instance'
    Q "SELECT mean(""Bytes_Sent_persec"") * 8 FROM ""win_net"" WHERE $TF AND $NETF AND ""Bytes_Sent_persec"" > 0 GROUP BY time(`$__interval), ""instance"" fill(null)" 'Out $tag_instance'
) 'bps' $null $null 'green:0' @(
    (Ov 'byRegexp' '/^Out /' @{ 'custom.transform' = 'negative-Y' })
)
TS 1102 'Network errors & discards' 'Packets per interval that the adapter received or sent with errors, or discarded (for example for lack of buffers). Should stay at 0: errors point at a cable, port, driver or Wi-Fi signal problem; discards at an overloaded adapter or driver.' @(
    Q "SELECT non_negative_difference(max(""e"")) FROM (SELECT ""Packets_Received_Errors"" + ""Packets_Outbound_Errors"" AS ""e"" FROM ""win_net"" WHERE $TF AND $NETF) WHERE `$timeFilter GROUP BY time(`$__interval), ""instance"" fill(null)" 'Errors $tag_instance'
    Q "SELECT non_negative_difference(max(""d"")) FROM (SELECT ""Packets_Received_Discarded"" + ""Packets_Outbound_Discarded"" AS ""d"" FROM ""win_net"" WHERE $TF AND $NETF) WHERE `$timeFilter GROUP BY time(`$__interval), ""instance"" fill(null)" 'Discards $tag_instance'
) 'short' 0 $null 'green:0,red:1' @() (TSCustom 'bars' 60)
StatP 1103 'Network link speed' 'Speed each adapter negotiated with the switch, router or Wi-Fi access point (Windows "Current Bandwidth", latest in range), for adapters that carried traffic. A wired port at 100 Mbit/s instead of 1 Gbit/s or more usually means a damaged cable or a port/driver problem; Wi-Fi rates change with signal. Shown after the collector is upgraded to 1.3.0.' @(
    Q "SELECT last(""Current_Bandwidth"") FROM ""win_net"" WHERE $TF AND $NETF AND ""Current_Bandwidth"" > 0 AND ""Bytes_Received_persec"" > 0 GROUP BY ""instance""" '$tag_instance'
) 'bps' 'orange:0,green:1000000000' 'lastNotNull' 'n/a' @() 'value_and_name'
StatP 1104 'Peak network throughput (range)' 'Highest received and sent rate of any physical adapter in the selected range.' @(
    Q "SELECT max(""Bytes_Received_persec"") * 8 FROM ""win_net"" WHERE $TF AND $NETF" 'Received'
    Q "SELECT max(""Bytes_Sent_persec"") * 8 FROM ""win_net"" WHERE $TF AND $NETF" 'Sent'
) 'bps' 'blue:0' 'max' '0' @() 'value_and_name'

# ======================================================================== 8. EVENT LOG + CHANGES
$tblMap = @([ordered]@{ type = 'value'; options = [ordered]@{
            Critical = [ordered]@{ color = 'dark-red'; index = 0 }; Error = [ordered]@{ color = 'red'; index = 1 }; Warning = [ordered]@{ color = 'orange'; index = 2 } } })
Add-Panel 801 'Windows Event Log (errors, GPU/hardware/power warnings)' 'System and Application errors/criticals, warnings from the GPU driver, Display (TDR), WHEA and Kernel-Power, and boot/shutdown events, newest first. Data_1/Data_2 hold details some drivers do not put in the message. Crash-relevant events are also drawn as red markers on every graph.' @(
    Q "SELECT ""LevelText"" AS ""Level"", ""Channel"" AS ""Log"", ""Source"", ""EventID"", ""Message"", ""Data_1"", ""Data_2"" FROM ""win_eventlog"" WHERE $TF ORDER BY time DESC LIMIT 500" '' $true 'table'
) 'table' ([ordered]@{ showHeader = $true; cellHeight = 'sm'; sortBy = @([ordered]@{ displayName = 'Time'; desc = $true }) }) `
    ([ordered]@{ custom = [ordered]@{ align = 'auto'; cellOptions = [ordered]@{ type = 'auto' }; inspect = $true } }) @(
    (Ov 'byName' 'Level' @{ 'custom.cellOptions' = [ordered]@{ type = 'color-text' }; 'mappings' = $tblMap; 'custom.width' = 80 })
    (Ov 'byName' 'Time' @{ 'custom.width' = 170 })
    (Ov 'byName' 'EventID' @{ 'custom.width' = 80 })
    (Ov 'byName' 'Log' @{ 'custom.width' = 100 })
)
TableP 802 'Configuration changes & notes' 'Changes recorded by Add-Annotation.ps1 (manual notes) and Watch-ConfigChanges.ps1 (detected driver/BIOS/Windows/hardware/power-limit changes), newest first. Also drawn as blue markers on every graph.' @(
    Q "SELECT ""title"" AS ""Change"", ""text"" AS ""Details"", ""kind"" AS ""Kind"", ""category"" AS ""Category"" FROM ""wtf_annotation"" WHERE $TF ORDER BY time DESC LIMIT 200" '' $true 'table'
)

# Benchmark sessions. Sampled FPS comes from HWiNFO in every run. The exact columns are filled only by a
# PresentMon capture of every frame, so they are there only where benchmarks capture (-FrameCapture); a run
# without a capture says "no capture" there. Every column has a width that fits its values (Grafana does not
# size table columns to their content), and long headers wrap. Start and End in the same format.
$bmCols = @(
    @('start_ms', 'Start', 155), @('', 'End', 155), @('session_duration_s', 'Duration', 80), @('benchmark', 'Benchmark', 190), @('session', 'Session', 235)
    @('sampled_fps_avg', 'FPS avg (sampled)', 90), @('sampled_fps_1pct_low', '1% low (sampled)', 90)
    @('fps_avg', 'FPS avg (exact)', 95, 'x'), @('fps_1pct_low', '1% low (exact)', 95, 'x'), @('frametime_p99_ms', 'Frame time p99 ms', 95, 'x'), @('stutters', 'Stutters', 95, 'x')
    @('gpu_temp_max_c', 'GPU max C', 75), @('gpu_power_avg_w', 'GPU W avg', 75), @('cpu_temp_max_c', 'CPU max C', 75), @('coverage_pct', 'Coverage %', 85)
) | Where-Object { $FrameCapture -or $_.Count -lt 4 }
$bmOv = @((Ov 'byRegexp' '.*' @{ 'custom.wrapHeaderText' = $true })) + @(foreach ($c in $bmCols) {
    $p = @{ 'custom.width' = $c[2] }
    if ($c[1] -in 'Start', 'End') { $p.unit = 'dateTimeAsIso'; $p['custom.align'] = 'left' }
    # Results written before 1.7.2 have no start_ms: say so instead of leaving the cell empty (Duration still has it).
    if ($c[1] -eq 'Start') { $p.noValue = 'not recorded' }
    if ($c[1] -eq 'Duration') { $p.unit = 's'; $p.decimals = 0 }
    if ($c.Count -ge 4) { $p.noValue = 'no capture' }
    Ov 'byName' $c[1] $p
})
$bmIndex = [ordered]@{}; $i = 0; foreach ($c in $bmCols) { $bmIndex[$(if ($c[1] -eq 'End') { 'Time' } else { $c[1] })] = $i++ }
$bmSelect = (@($bmCols | Where-Object { $_[0] } | ForEach-Object { """$($_[0])"" AS ""$($_[1])""" })) -join ', '
$bmDesc = 'Completed runs from Start-/Stop-Benchmark.ps1 or the tray, newest first: compare before/after a change. "sampled" values come from HWiNFO, one per second. ' +
    $(if ($FrameCapture) { '"exact" values and the frame-time columns come from a PresentMon capture of every frame; a run without one shows "no capture". Do not compare a sampled value with an exact one. ' }
      else { 'Exact FPS and frame-time columns appear when benchmarks capture every frame (install.ps1 -FrameCapture). ' }) +
    'Differences of 1-3% are normal run-to-run noise. Start says "not recorded" for runs saved before 1.7.2 (End minus Duration is the start). Details and comparisons: Compare-Benchmark.ps1.'
TableP 803 'Benchmark sessions' $bmDesc @(
    Q "SELECT $bmSelect FROM ""wtf_benchmark"" WHERE $TF AND ""status"" = 'completed' ORDER BY time DESC LIMIT 100" '' $true 'table'
) $bmOv @([ordered]@{ id = 'organize'; options = [ordered]@{ renameByName = [ordered]@{ Time = 'End' }; indexByName = $bmIndex } })

# ------------------------------------------------------------------ layout (flow packing, stretches each line to 24 columns)
# Legend and help: a collapsed row at the top (one line until opened).
# Docs of the version that generated this dashboard (its release tag), so an older install does not
# point at instructions for features it lacks; a development checkout links to master.
$verFile = Join-Path (Split-Path -Parent $PSScriptRoot) 'VERSION'
$docVer = if (Test-Path -LiteralPath $verFile) { "$(Get-Content -LiteralPath $verFile -TotalCount 1)".Trim() } else { '' }
$docRef = if ($docVer -match '^\d+\.\d+\.\d+$') { "v$docVer" } else { 'master' }
$docs = "https://github.com/Berman510/wintelefluxana/blob/$docRef/docs"
# Marker colours as symbols (this file stays ASCII): red, blue, purple circles, a grey square and a slate square.
$red, $blue, $purple, $grey, $slate = 0x1F534, 0x1F535, 0x1F7E3, 0x2B1C, 0x2B1B | ForEach-Object { [char]::ConvertFromUtf32($_) }
TextP 1201 'Markers on the graphs' @"
Markers and shaded regions come from the toggles at the top of the dashboard; hover one for details.

| Marker | Meaning |
|---|---|
| $red **Windows crash events** | GPU driver faults and timeouts, WHEA hardware errors, app crashes and hangs, unexpected shutdowns |
| $blue **Configuration changes** | Driver, BIOS, Windows and hardware changes found automatically, and notes you add with ``Add-Annotation.ps1`` |
| $purple **Benchmark sessions** | A purple region from the start to the end of each benchmark run (to a Windows restart, if one cut it short) |
| $purple **Benchmark start and stop** | Off by default: the older start and end lines of each run, with its results (runs before 1.7.0 have only these) |
| $slate **PC off or asleep** | A region from shutdown, crash or sleep to the next start; after a crash it starts when the collector last ran |
| $grey **Collection paused** | A grey region: collection was paused on purpose (tray icon), so the gap is not an outage |

Gaps with no marker mean nothing was collected or nothing reached InfluxDB: the PC was off or asleep, the collector was stopped, HWiNFO was closed or its shared memory expired (HWiNFO Free: 12 hours), the network or InfluxDB was down, or the outage outlasted the buffer. The **Collector & pipeline health** row helps distinguish these possibilities.
"@
TextP 1202 'How to use this dashboard' @"
- **Time range** (top right): every panel, peak and count covers it. Drag across a graph to zoom in.
- **Host** and **GPU** (top left): which PC and graphics card. One dashboard serves all your PCs.
- **Investigating a crash or stutter:** set the range around it, check the **Overview** counts, then follow the markers down through the rows. ``Get-IncidentReport.ps1`` writes the same window up as a report.
- **Did a change help?** Add a note before and after (``Add-Annotation.ps1``) or run benchmark sessions and compare them (``Compare-Benchmark.ps1``).
- A panel saying **No data** has no reading of that kind in the range; panels your hardware never reports are left out.
"@
TextP 1203 'Links' @"
- [Dashboard guide]($docs/dashboard.md): every row explained
- [Full feature list]($docs/features.md)
- [Benchmarks]($docs/benchmarks.md), [change tracking]($docs/annotations.md), [incident reports]($docs/incidents.md)
- [Tray icon]($docs/tray.md), [alerting]($docs/alerting.md)
- [Troubleshooting]($docs/troubleshooting.md)
- [wintelefluxana on GitHub](https://github.com/Berman510/wintelefluxana): releases, issues
"@
$layout = @(
    @{ Title = 'Legend & help: markers, how to use this dashboard, links'; Collapsed = $true; Lines = @(, @(@(1201, 10, 10), @(1202, 9, 10), @(1203, 5, 10))) }
    @{ Title = 'Overview - what happened in this time range'; Lines = @(
            @(@(101, 3, 4), @(102, 3, 4), @(103, 3, 4), @(104, 3, 4), @(105, 3, 4), @(106, 3, 4), @(107, 3, 4), @(108, 3, 4)),
            @(@(109, 6, 9), @(110, 6, 9), @(111, 3, 9), @(112, 3, 9), @(113, 3, 9), @(114, 3, 9), @(115, 3, 9))) }
    @{ Title = 'Collector & pipeline health - is this PC''s telemetry complete?'; Lines = @(
            @(@(1001, 8, 5), @(1002, 7, 5), @(1003, 3, 5), @(1004, 4, 5), @(1005, 2, 5)),
            @(@(1006, 8, 7), @(1007, 8, 7), @(1008, 8, 7))) }
    @{ Title = 'Gaming - frame rate, frame time, CPU vs GPU bound'; Lines = @(@(, @(204, 24, 6)), @(@(201, 12, 9), @(202, 12, 9)), @(, @(203, 24, 8))) }
    @{ Title = 'GPU'; Lines = @(@(@(301, 12, 8), @(302, 12, 8)), @(@(303, 12, 8), @(304, 12, 8)), @(@(305, 12, 8), @(306, 12, 8)), @(@(307, 12, 7), @(308, 12, 7))) }
    @{ Title = 'GPU power connector (WireView)'; Lines = @(@(@(361, 8, 8), @(368, 8, 8), @(362, 8, 8)), @(@(363, 8, 8), @(364, 8, 8), @(365, 8, 8)), @(@(366, 16, 5), @(367, 8, 5))) }
    @{ Title = 'CPU'; Lines = @(@(@(401, 12, 8), @(402, 12, 8)), @(@(403, 12, 8), @(404, 12, 8)), @(@(405, 12, 8), @(406, 12, 8))) }
    @{ Title = 'System memory & DRAM'; Lines = @(@(@(501, 12, 8), @(502, 12, 8)), @(@(503, 8, 8), @(504, 8, 8), @(505, 8, 8)), @(, @(506, 24, 4))) }
    @{ Title = 'Power delivery, motherboard & cooling'; Lines = @(@(@(601, 12, 8), @(602, 12, 8)), @(@(603, 8, 8), @(604, 8, 8), @(605, 8, 8))) }
    @{ Title = 'Storage'; Lines = @(, @(@(701, 8, 7), @(702, 8, 7), @(703, 8, 7))) }
    @{ Title = 'Other devices (found by HWiNFO)'; Lines = @(for ($i = 0; $i -lt $otherIds.Count; $i += 2) { , @($otherIds[$i..([Math]::Min($i + 1, $otherIds.Count - 1))] | ForEach-Object { , @($_, 12, 8) }) }) }
    @{ Title = 'Network - was it lag or the PC?'; Lines = @(@(@(1101, 18, 8), @(1104, 6, 8)), @(@(1102, 18, 6), @(1103, 6, 6))) }
    @{ Title = 'Windows Event Log & configuration changes'; Lines = @(@(, @(801, 24, 11)), @(, @(802, 24, 7))) }
    @{ Title = 'Benchmark sessions'; Lines = @(, @(, @(803, 24, 8))) }
)
$panels = New-DashboardLayout -Layout $layout

# ------------------------------------------------------------------ dashboard
$ds = Get-DsRef
$annotations = @(
    [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'red'; name = 'Windows crash events'
        query = "SELECT ""Message"", ""Data_1"", ""Data_2"", ""Source"", ""EventID"" FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ $CRASHSRC"
        textColumn = 'win_eventlog.Message'; tagsColumn = 'win_eventlog.Source,win_eventlog.EventID' }
    [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'blue'; name = 'Configuration changes'
        query = "SELECT ""title"", ""text"", ""category"" FROM ""wtf_annotation"" WHERE $TF"
        titleColumn = 'wtf_annotation.title'; textColumn = 'wtf_annotation.text'; tagsColumn = 'wtf_annotation.category' }
    [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'purple'; name = 'Benchmark sessions'
        query = "SELECT ""title"", ""text"", ""time_end"", ""benchmark"", ""status"" FROM ""wtf_benchmark_span"" WHERE $TF"
        titleColumn = 'wtf_benchmark_span.title'; textColumn = 'wtf_benchmark_span.text'; tagsColumn = 'wtf_benchmark_span.benchmark,wtf_benchmark_span.status'; timeEndColumn = 'wtf_benchmark_span.time_end' }
    [ordered]@{ datasource = $ds; enable = $false; hide = $false; iconColor = 'purple'; name = 'Benchmark start and stop'
        query = "SELECT ""text"", ""benchmark"", ""status"" FROM ""wtf_benchmark"" WHERE $TF"
        textColumn = 'wtf_benchmark.text'; tagsColumn = 'wtf_benchmark.benchmark,wtf_benchmark.status' }
    [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = '#5c6b7a'; name = 'PC off or asleep'
        query = "SELECT ""title"", ""text"", ""time_end"", ""kind"" FROM ""wtf_downtime"" WHERE $TF"
        titleColumn = 'wtf_downtime.title'; textColumn = 'wtf_downtime.text'; tagsColumn = 'wtf_downtime.kind'; timeEndColumn = 'wtf_downtime.time_end' }
    [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = '#8e8e8e'; name = 'Collection paused'
        query = "SELECT ""title"", ""text"", ""time_end"" FROM ""wtf_collection_pause"" WHERE $TF"
        titleColumn = 'wtf_collection_pause.title'; textColumn = 'wtf_collection_pause.text'; timeEndColumn = 'wtf_collection_pause.time_end' }
)
# Column names: Grafana 13's InfluxDB plugin (grafana-influxdb-datasource, src/response_parser.ts) names each column of
# an annotation query "<measurement>.<field>" and matches titleColumn and timeEndColumn exactly, textColumn and
# tagsColumn by "contains" (tags first). So every mapping carries the full name: with a bare "time_end" every region
# was drawn as a line, and the tag "benchmark" is contained in every "wtf_benchmark_span.*" column, text and end included.
# Grafana's InfluxDB plugin (13.x) runs an annotation's `target`; it builds one from the older
# top-level query/textColumn/tagsColumn only when a `target` exists without a query, so without
# this no marker is drawn. Same shape as the plugin's own conversion, plus rawQuery (otherwise the
# backend builds the query from empty builder fields and InfluxDB rejects it); the top-level fields stay
# for older Grafana versions.
foreach ($an in $annotations) {
    $an.target = [ordered]@{ refId = 'Anno'; query = $an.query; rawQuery = $true; queryType = 'tags'; fromAnnotations = $true
        textColumn = "$($an.textColumn)"; tagsColumn = "$($an.tagsColumn)"; titleColumn = "$($an.titleColumn)"; timeEndColumn = "$($an.timeEndColumn)"; name = $an.name }
}
$tags = @('gaming', 'hwinfo', 'telegraf', 'wintelefluxana')
$links = @()
if ($HostName) {
    if (-not $PSBoundParameters.ContainsKey('Uid')) { $Uid = Get-PcDashboardUid $HostName }
    $Title = "${Title}: $HostName"; $tags += Get-PcDashboardTag; $links = @(New-PcDashboardLink)
}
$variables = @(
    (New-DatasourceVariable $Datasource)
    $(if ($HostName) { New-ConstantVariable 'host' $HostName } else { New-QueryVariable 'host' 'Host' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"' })
    $(if ($TransitionMapPath) {
        # The PC's GPUs from its transition map, not from the database: the list stays when 1.x data has aged out.
        $gpus = @($kit.Transition | Where-Object { $_.sensorName -match '^d?GPU \[#(\d+)\]: (.*)$' } | ForEach-Object {
                [pscustomobject]@{ Index = [int]$Matches[1]; Text = ('GPU ' + $Matches[1] + ' - ' + ($Matches[2] -replace '[,:]', ' ' -replace '\s+', ' ').Trim()) } } |
            Sort-Object Index, { $_.Text.Length } | Group-Object Index | ForEach-Object { [pscustomobject]@{ Text = $_.Group[0].Text; Value = [string]$_.Name } })
        New-CustomVariable 'gpu' 'GPU' $gpus
    } else {
        New-QueryVariable 'gpu' 'GPU' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "sensorName" WHERE "host" =~ /^$host$/ AND "sensorName" =~ /^d?GPU \[#[0-9]+\]: /' '/^(d?GPU \[#[0-9]+\]):/' -Refresh 2
    })
)
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables $variables -Annotations $annotations -Tags $tags -Links $links `
    -Description ('Gaming PC health, performance and troubleshooting (HWiNFO64 + Telegraf + InfluxDB, wintelefluxana). Panels selected from profiles of: ' + (($Profiles | ForEach-Object { $_.ComputerName }) -join ', '))
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
$np = @($panels | Where-Object type -ne 'row').Count
Write-Host "Dashboard written to $OutFile ($np panels)"
