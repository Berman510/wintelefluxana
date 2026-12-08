<#
.SYNOPSIS
Generates the "Gaming PC Health & Performance" Grafana dashboard (classic JSON model,
Grafana 10+) from one or more hardware profiles (Get-HardwareProfile.ps1).

.DESCRIPTION
The dashboard is hardware-independent: queries match sensors by generic
HWiNFO name patterns (e.g. "^d?GPU \[#n\]:", "^CPU \[#0\]:") instead of exact
model names, and everything is filtered by the selected host. One dashboard
therefore serves every PC that reports to the database.

Profiles are only used to decide which panels/queries to keep: a query is kept
if ANY of the given profiles has a matching reading. Pass the profiles of all
your PCs (or -NoPrune) so a panel needed by one PC is not dropped because
another PC lacks it.

Variables:
  $ds   - the InfluxDB (InfluxQL) datasource
  $host - the Telegraf host tag (every PC reporting HWiNFO data)
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string[]]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Title = 'Gaming PC Health & Performance',
    [string]$Uid   = 'wintelefluxana-gaming',
    [switch]$NoPrune,
    [switch]$WireView,       # keep the WireView panels even if no profile has seen one yet
    [string]$Datasource = 'PC Metrics'   # Grafana datasource selected by default in the InfluxDB dropdown
)
$ErrorActionPreference = 'Stop'
$Profiles = @($ProfilePath | ForEach-Object { Get-Content $_ -Raw | ConvertFrom-Json })
$P = $Profiles[0]

# ------------------------------------------------------------------ generic sensor selectors
$script:Readings = @($Profiles | ForEach-Object { $_.Readings })
function Gen([string]$rx) { @{ Influx = '"sensorName" =~ /' + $rx + '/'; Rx = $rx } }
function Has($sel, [string]$readingRx, [string]$field) {
    if ($NoPrune) { return $true }
    if (-not $sel) { return $false }
    if ($sel.Force) { return $true }
    [bool]($script:Readings | Where-Object { $_.Sensor -match $sel.Rx -and $_.Reading -match $readingRx -and (-not $field -or $_.Field -eq $field) } | Select-Object -First 1)
}
function AnyProfile([scriptblock]$test) { $NoPrune -or [bool]($Profiles | Where-Object $test | Select-Object -First 1) }

$GPU   = Gen '^d?GPU \[#\d+\]: '                     # discrete GPU ("dGPU" when an iGPU is also present); iGPUs excluded
$CPU   = Gen '^CPU \[#0\]: '
$MB    = Gen '\((Nuvoton|ITE|Fintek|NCT\d|IT\d{4}|F\d{5})'   # motherboard Super I/O chip
$SYS   = Gen '^System: '
$MEMT  = Gen '^Memory Timings$'
$DIMM  = Gen '^DDR\d DIMM '                          # DDR5 per-DIMM sensors (SPD hub temp, PMIC)
$DIMMT = Gen '^DIMM Temperature Sensor$'            # DDR4 modules with a thermal sensor
$RX_DIMMT = '^DIMM\[\d+\] Temperature'
$SMART = Gen '^S\.M\.A\.R\.T\.: '
$WV    = Gen '(?i)wireview'                         # Thermal Grizzly WireView Pro II (12V-2x6 per-pin meter)
$WV.Force = [bool]$WireView
$NV    = AnyProfile { $_.Gpu.NvidiaSmi }
$PCIE  = AnyProfile { $_.Gpu.HasPcieCounters }
$PM    = AnyProfile { $_.PresentMon.Enabled }
$EXC   = (@($Profiles | ForEach-Object { $_.PresentMon.Exclude }) | Select-Object -Unique) -join '|'
$GAME  = '"sensorName" =~ /^PresentMon \[.+\.exe\]$/ AND "sensorName" !~ /^PresentMon \[(' + $EXC + ')\.exe\]$/'
$SYSDRIVE = if ($P.SystemDrive) { $P.SystemDrive } else { 'C:' }
$CPUHOT = if (@($Profiles | Where-Object { $_.Cpu.Vendor -ne 'Intel' }).Count -eq 0) { 100 } else { 95 }
$GPUW = $null; $VRAM = $null                         # per-card limits differ between hosts: no fixed maxima
$TF = '$timeFilter AND "host" =~ /^$host$/'
$GB = 'GROUP BY time($__interval), "readingName" fill(null)'
$CRASHSRC = '/^(nvlddmkm|amdkmdag|Display|Microsoft-Windows-WHEA-Logger|Microsoft-Windows-Kernel-Power|EventLog|Application Error|Application Hang)$/'
$DSREF = [ordered]@{ type = 'influxdb'; uid = '${ds}' }

# ------------------------------------------------------------------ query helpers
# A query object carries .Need: queries with Need = $false are dropped.
function Q([string]$query, [string]$alias = '', [bool]$need = $true, [string]$fmt = 'time_series') {
    $t = [ordered]@{ datasource = $DSREF; refId = 'A' }
    if ($alias) { $t.alias = $alias }
    $t.query = $query; $t.rawQuery = $true; $t.resultFormat = $fmt
    [pscustomobject]@{ Target = $t; Need = $need }
}
# Time-series of agg(field) for a sensor selector + reading regex, one series per reading
function HQ([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias = '$tag_readingName') {
    if (-not $sel) { return Q '' '' $false }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $TF AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/ $GB") $alias (Has $sel $rnRegex $field)
}
# One aggregated value over the whole range (stat / gauge / bar gauge)
function HV([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias) {
    if (-not $sel) { return Q '' '' $false }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $TF AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/") $alias (Has $sel $rnRegex $field)
}
function Th([string]$s) {
    $steps = @()
    foreach ($p in $s.Split(',')) { $c, $v = $p.Split(':'); $steps += [ordered]@{ color = $c; value = $(if ([double]$v -eq 0 -and $steps.Count -eq 0) { $null } else { [double]$v }) } }
    [ordered]@{ mode = 'absolute'; steps = $steps }
}
function Ov([string]$matcher, [string]$opt, [hashtable]$props) {
    $pl = @(); foreach ($k in $props.Keys) { $pl += [ordered]@{ id = $k; value = $props[$k] } }
    [ordered]@{ matcher = [ordered]@{ id = $matcher; options = $opt }; properties = $pl }
}
function TSCustom([string]$draw = 'line', [int]$fill = 10, [string]$stack = 'none', [object]$span = $true, [string]$points = 'never') {
    [ordered]@{ axisBorderShow = $false; axisCenteredZero = $false; axisColorMode = 'text'; axisLabel = ''; axisPlacement = 'auto'
        barAlignment = 0; drawStyle = $draw; fillOpacity = $fill; gradientMode = 'none'
        hideFrom = [ordered]@{ legend = $false; tooltip = $false; viz = $false }; insertNulls = $false; lineInterpolation = 'linear'
        lineWidth = 2; pointSize = 4; scaleDistribution = [ordered]@{ type = 'linear' }; showPoints = $points
        spanNulls = $span; stacking = [ordered]@{ group = 'A'; mode = $stack }; thresholdsStyle = [ordered]@{ mode = 'off' } }
}
function Reduce([string]$calc) { [ordered]@{ values = $false; calcs = @($calc); fields = '' } }

$script:Panels = [ordered]@{}
function Add-Panel([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$type, $options, $defaults, [object[]]$overrides = @()) {
    $kept = @($queries | Where-Object { $_.Need })
    if ($kept.Count -eq 0) { Write-Verbose "skip panel $id '$title' (no matching readings)"; return }
    $i = 0; $targets = @(); foreach ($q in $kept) { $q.Target.refId = [string][char](65 + $i); $i++; $targets += $q.Target }
    $script:Panels["p$id"] = [ordered]@{ id = $id; type = $type; title = $title; description = $desc; datasource = $DSREF
        targets = $targets; fieldConfig = [ordered]@{ defaults = $defaults; overrides = $overrides }; options = $options }
}
function TS([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, $min = $null, $max = $null, [string]$th = 'green:0', [object[]]$overrides = @(), $custom = $null) {
    if (-not $custom) { $custom = TSCustom }
    $d = [ordered]@{ unit = $unit }
    if ($null -ne $min) { $d.min = $min }; if ($null -ne $max) { $d.max = $max }
    $d.thresholds = Th $th; $d.color = [ordered]@{ mode = 'palette-classic' }; $d.custom = $custom
    $opt = [ordered]@{ legend = [ordered]@{ calcs = @('lastNotNull', 'min', 'mean', 'max'); displayMode = 'table'; placement = 'bottom'; showLegend = $true }
        tooltip = [ordered]@{ mode = 'multi'; sort = 'desc' } }
    Add-Panel $id $title $desc $queries 'timeseries' $opt $d $overrides
}
function StatP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, [string]$th, [string]$calc = 'lastNotNull', [string]$noValue = '0', [object[]]$overrides = @(), [string]$textMode = 'auto') {
    $d = [ordered]@{ unit = $unit; noValue = $noValue; thresholds = Th $th; color = [ordered]@{ mode = 'thresholds' }; mappings = @() }
    $opt = [ordered]@{ reduceOptions = Reduce $calc; orientation = 'auto'; textMode = $textMode; wideLayout = $true; colorMode = 'value'
        graphMode = 'none'; justifyMode = 'auto'; showPercentChange = $false }
    Add-Panel $id $title $desc $queries 'stat' $opt $d $overrides
}
function GaugeP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, $min, $max, [string]$th) {
    $d = [ordered]@{ unit = $unit; min = $min; noValue = 'n/a'; thresholds = Th $th; color = [ordered]@{ mode = 'thresholds' } }
    if ($null -ne $max) { $d.max = $max }
    $opt = [ordered]@{ reduceOptions = Reduce 'lastNotNull'; orientation = 'auto'; showThresholdLabels = $false; showThresholdMarkers = $true }
    Add-Panel $id $title $desc $queries 'gauge' $opt $d
}
function BarP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, $min, $max, [string]$th, [object[]]$overrides = @()) {
    $d = [ordered]@{ unit = $unit; min = $min; max = $max; thresholds = Th $th; color = [ordered]@{ mode = 'thresholds' } }
    $opt = [ordered]@{ reduceOptions = Reduce 'lastNotNull'; orientation = 'horizontal'; displayMode = 'gradient'; valueMode = 'color'
        namePlacement = 'left'; showUnfilled = $true; sizing = 'auto'; minVizWidth = 8; minVizHeight = 16 }
    Add-Panel $id $title $desc $queries 'bargauge' $opt $d $overrides
}
# State timeline: 0 = OK (green), 1 = active (red), 2 = "normal, always on" (blue)
function StateP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$onText = 'LIMIT', [switch]$AnyNonZeroBad) {
    $map = @(
        [ordered]@{ type = 'value'; options = [ordered]@{ '0' = [ordered]@{ text = 'OK'; color = 'green'; index = 0 } } },
        [ordered]@{ type = 'range'; options = [ordered]@{ from = 0.5; to = 1.5; result = [ordered]@{ text = $onText; color = 'red'; index = 1 } } },
        [ordered]@{ type = 'range'; options = [ordered]@{ from = 1.5; to = 1000000; result = [ordered]@{ text = 'normal (always on)'; color = 'blue'; index = 2 } } })
    if ($AnyNonZeroBad) { $map = @($map[0], [ordered]@{ type = 'range'; options = [ordered]@{ from = 0.5; to = 1000000000; result = [ordered]@{ text = $onText; color = 'red'; index = 1 } } }) }
    $d = [ordered]@{ thresholds = Th 'green:0,red:0.5,blue:1.5'; color = [ordered]@{ mode = 'thresholds' }; mappings = $map
        custom = [ordered]@{ lineWidth = 0; fillOpacity = 80; hideFrom = [ordered]@{ legend = $false; tooltip = $false; viz = $false } } }
    $opt = [ordered]@{ mergeValues = $true; showValue = 'never'; alignValue = 'left'; rowHeight = 0.8
        legend = [ordered]@{ showLegend = $false; displayMode = 'list'; placement = 'bottom' }; tooltip = [ordered]@{ mode = 'single'; sort = 'none' } }
    Add-Panel $id $title $desc $queries 'state-timeline' $opt $d
}
$RIGHT_V = @{ 'unit' = 'volt'; 'custom.axisPlacement' = 'right' }
$OKBAD_MAP = @([ordered]@{ type = 'value'; options = [ordered]@{ '0' = [ordered]@{ text = 'OK'; color = 'green'; index = 0 } } },
               [ordered]@{ type = 'range'; options = [ordered]@{ from = 0.5; to = 1000000000; result = [ordered]@{ text = 'FAIL'; color = 'red'; index = 1 } } })
$gpuTitle = 'GPU'
$cpuTitle = 'CPU'

# Reading-name regexes that cover both AMD and Intel naming where HWiNFO differs
$RX_CPU_TEMP_MAIN = '^CPU \(Tctl\/Tdie\)$|^CPU Package$'
$RX_GPU_POWER     = '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$'

# ======================================================================== 1. OVERVIEW
StatP 101 'Game FPS (avg)' 'Average presented FPS per game over the selected range (HWiNFO PresentMon). Desktop apps (dwm, browsers, launchers...) are excluded; if a non-game app shows up here, add it to PresentMon.Exclude in hardware-profile.json and regenerate.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName""" '$tag_sensorName' $PM
) 'suffix: FPS' 'red:0,orange:30,green:60' 'mean' 'no game'
StatP 102 '1% low FPS (avg)' 'Average of the 1%-low framerate per game. A big gap to the average FPS means stutter.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (1% low)' GROUP BY ""sensorName""" '$tag_sensorName' $PM
) 'suffix: FPS' 'red:0,orange:30,green:60' 'mean' 'no game'
StatP 103 'GPU driver faults' 'GPU driver errors (NVIDIA nvlddmkm / AMD amdkmdag) and display-driver timeouts (Display / TDR) in the range. Non-zero around a crash = the GPU faulted: GPU overclock/undervolt, driver, power delivery - or a game bug that hangs the GPU.' @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ /^(nvlddmkm|amdkmdag|Display)$/" 'GPU faults'
) 'none' 'green:0,red:1'
StatP 104 'Hardware errors (WHEA)' 'WHEA-Logger events: hardware-reported errors (CPU cache/fabric, memory controller, PCIe). Any here while gaming points at CPU/RAM/fabric overclock or PBO/undervolt instability.' @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND ""Source"" = 'Microsoft-Windows-WHEA-Logger'" 'WHEA'
) 'none' 'green:0,red:1'
StatP 105 'App crashes / hangs / power loss' 'Application Error (crash), Application Hang, unexpected shutdown (EventLog 6008) and Kernel-Power 41 (reboot without clean shutdown = hard crash or power loss).' @(
    Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ /^(Application Error|Application Hang|EventLog|Microsoft-Windows-Kernel-Power)$/" 'events'
) 'none' 'green:0,orange:1'
StatP 106 'PCIe recoveries under load' 'GPU PCIe link retrains while the GPU was >50% busy with the link steady at full speed (computed by the Telegraf starlark processor). Idle recoveries are normal power saving and are not counted. Non-zero = real link instability: reseat GPU, check riser/slot, try a lower PCIe gen in BIOS.' @(
    Q "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $TF" 'under load' $PCIE
) 'none' 'green:0,red:1'
StatP 107 'PCIe link (best in range)' 'Highest PCIe generation and lane width the GPU link reached (nvidia-smi). Should be your slot''s max (e.g. Gen 5 x16) whenever the GPU was busy.' @(
    Q "SELECT max(""pcie_link_gen_current"") FROM ""nvidia_smi"" WHERE $TF" 'Gen' $NV
    Q "SELECT max(""pcie_link_width_current"") FROM ""nvidia_smi"" WHERE $TF" 'Lanes' $NV
) 'none' 'text:0' 'lastNotNull' 'n/a' @(
    (Ov 'byName' 'Lanes' @{ 'unit' = 'prefix: x' })
    (Ov 'byName' 'Gen' @{ 'unit' = 'prefix: Gen ' })
)
StatP 108 'Peak power' "Highest GPU board power and CPU package power in the range.$(if ($GPUW) { " GPU default power limit: $GPUW W." })" @(
    HV 'max' 'power' $GPU $RX_GPU_POWER 'GPU'
    HV 'max' 'power' $CPU '^CPU PPT$|^CPU Package Power$' 'CPU'
) 'watt' $(if ($GPUW) { "green:0,orange:$([int]($GPUW * 0.9)),red:$GPUW" } else { 'green:0' })

BarP 109 'Peak temperatures (range)' 'Highest reading of each key temperature over the selected range. Zoom the time picker to the minutes before a crash to see whether anything was running hot.' @(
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
BarP 110 'Time spent limited / throttling (range)' 'Percent of the range each limiter was active. GPU power/thermal and CPU thermal throttling should normally be ~0% (a little GPU power limiting in heavy scenes is OK). Thermal throttling or PROCHOT before a crash points to cooling or VRM problems. (GPU "Reliability Voltage" is reported as always on by modern NVIDIA cards and is not shown.)' @(
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Power'" 'GPU power limit' (Has $GPU '^Performance Limit - Power$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Thermal'" 'GPU thermal limit' (Has $GPU '^Performance Limit - Thermal$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Max Operating Voltage'" 'GPU max voltage limit' (Has $GPU '^Performance Limit - Max Operating Voltage$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (HTC)'" 'CPU thermal throttle (HTC)' (Has $CPU '^Thermal Throttling \(HTC\)$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (PROCHOT CPU)'" 'CPU PROCHOT' (Has $CPU '^Thermal Throttling \(PROCHOT CPU\)$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Thermal Throttling (PROCHOT EXT)'" 'PROCHOT external (VRM)' (Has $CPU '^Thermal Throttling \(PROCHOT EXT\)$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Core Thermal Throttling'" 'CPU core thermal throttling' (Has $CPU '^Core Thermal Throttling$' 'other')
    Q "SELECT mean(""other"")*100 FROM ""hwinfo"" WHERE $TF AND $($CPU.Influx) AND ""readingName"" = 'Package/Ring Thermal Throttling'" 'CPU package thermal throttling' (Has $CPU '^Package\/Ring Thermal Throttling$' 'other')
) 'percent' 0 100 'green:0,orange:1,red:10'
GaugeP 111 'Peak VRAM used' 'Highest share of the GPU''s memory in use. Near 100% = VRAM exhaustion, which causes stutter and can crash games.' @(
    HV 'max' 'usage' $GPU '^GPU Memory Usage$' 'VRAM'
) 'percent' 0 100 'green:0,orange:80,red:95'
GaugeP 112 'Peak commit charge' 'Highest Windows commit charge as % of the commit limit (RAM + page file). At ~100% Windows refuses new allocations and games crash with out-of-memory errors - enlarge the page file or close background apps.' @(
    HV 'max' 'other' $SYS '^Virtual Memory Load$' 'Commit'
) 'percent' 0 100 'green:0,orange:80,red:90'
GaugeP 113 'Peak RAM used' 'Highest physical memory load in the range.' @(
    HV 'max' 'other' $SYS '^Physical Memory Load$' 'RAM'
) 'percent' 0 100 'green:0,orange:85,red:95'
GaugeP 114 'Peak CPU limit use' 'Highest of PPT / TDC / EDC as % of their limits (AMD). 100% = the CPU is held back by a power/current limit.' @(
    HV 'max' 'usage' $CPU '^CPU (PPT|TDC|EDC) Limit$' 'Limit'
) 'percent' 0 100 'green:0,orange:90,red:99'

StatP 115 'Peak pin current' 'Highest current on any single 12V-2x6 pin in the range (Thermal Grizzly WireView). The connector is rated about 9.2 A per pin; one pin near or above that while the others are lower means an uneven load - check the cable and connector seating.' @(
    HV 'max' 'current' $WV '(?i)pin' 'Peak pin'
) 'amp' 'green:0,orange:8.5,red:9.2' 'lastNotNull' 'n/a'

# ======================================================================== 2. GAMING
$gameTs = TSCustom 'line' 10 'none' 15000 'auto'
TS 201 'FPS (per game)' 'PresentMon framerate per game. Presented = frames the game rendered; Displayed = frames actually shown (differs with frame generation/VRR). Gaps = the game was not presenting frames (loading, minimised, hung, crashed) - compare with the red event markers.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^Framerate Presented \(avg\)$|^Framerate Presented \(1% low\)$|^Framerate Presented \(0\.1% low\)$|^Framerate Displayed \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'suffix: FPS' 0 $null 'green:0' @() $gameTs
TS 202 'Frame time & pacing (per game, worst per interval)' 'Frame time in ms (lower is better). Avg = typical frame, 99% = the slow frames you feel as stutter, Animation Error = pacing irregularity. Uses the worst value per interval so spikes are not averaged away.' @(
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^Frame Time Presented \(avg\)$|^Frame Time Presented \(99%\)$|^Animation Error \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'ms' 0 $null 'green:0' @() $gameTs
TS 203 'CPU-bound vs GPU-bound (per game)' 'PresentMon per-frame timings. GPU Busy close to the frame time = GPU-bound. CPU Busy close to the frame time with GPU Busy well below (GPU Wait rising) = CPU-bound. A CPU Busy spike with flat GPU Busy = CPU/shader-compile/streaming stutter.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" =~ /^CPU Busy \(avg\)$|^GPU Busy \(avg\)$|^CPU Wait \(avg\)$|^GPU Wait \(avg\)$|^Frame Time Presented \(avg\)$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' $PM
) 'ms' 0 $null 'green:0' @() (TSCustom 'line' 0 'none' 15000 'auto')

# ======================================================================== 3. GPU
TS 301 'GPU temperatures' 'Core, hot spot and memory-junction temperature (peak per interval). Hot spot more than ~20 C above core suggests poor paste/mount.' @(
    HQ 'max' 'temp' $GPU '^GPU Temperature$|^GPU Hot ?Spot Temperature$|^GPU Memory Junction Temperature$'
) 'celsius' 0 $null 'green:0,orange:80,red:90'
TS 302 'GPU power' 'Board power and its rails (peak per interval). "% of TDP" (right axis): sustained ~100% = power-limited. Sharp transients just before a black screen/reboot point to PSU or 12V connector issues.' @(
    HQ 'max' 'power' $GPU "$RX_GPU_POWER|^GPU 12VHPWR Power$|^GPU 16-pin HVPWR Power$|^GPU PCIe \+12V Input Power$|^GPU Core \(NVVDD\) Input Power \(sum\)$"
    HQ 'max' 'other' $GPU '^Total GPU Power \[% of TDP\]$'
) 'watt' 0 $null $(if ($GPUW) { "green:0,red:$GPUW" } else { 'green:0' }) @(
    (Ov 'byRegexp' '/% of TDP/' @{ 'unit' = 'percent'; 'custom.axisPlacement' = 'right'; 'custom.lineStyle' = [ordered]@{ fill = 'dash'; dash = @(10, 10) } })
)
TS 303 'GPU clocks & core voltage' 'Core/memory clocks (MHz, left) and core voltage (right). With an overclock, crashes often follow the highest clock/voltage points; at stock, a sudden clock collapse marks the fault moment.' @(
    HQ 'mean' 'clock' $GPU '^GPU Clock$|^GPU Effective Clock$|^GPU Memory Clock$|^GPU Video Clock$'
    HQ 'mean' 'volt' $GPU '^GPU Core Voltage$'
) 'suffix: MHz' 0 $null 'green:0' @( (Ov 'byName' 'GPU Core Voltage' $RIGHT_V) )
TS 304 'GPU utilization' 'Core load, memory-controller load, PCIe bus load and D3D usage. Core load well below 100% while FPS is low = CPU-bound or engine-limited.' @(
    HQ 'mean' 'usage' $GPU '^GPU Core Load$|^GPU Memory Controller Load$|^GPU Bus Load$|^GPU D3D Usage$|^GPU Utilization$'
) 'percent' 0 100 'green:0'
TS 305 'VRAM in use' 'Dedicated VRAM in use (peak per interval). Getting close to the card''s total memory = VRAM exhaustion (stutter, texture pop-in, possible crash); see the Peak VRAM gauge for the percentage.' @(
    HQ 'max' 'other' $GPU '^GPU D3D Memory Dedicated$|^GPU Memory Allocated$'
) 'decmbytes' 0 $VRAM $(if ($VRAM) { "green:0,red:$([int]($VRAM * 0.95))" } else { 'green:0' })
BarP 306 'VRAM module temps (peak in range)' 'Peak temperature of each memory module. One module much hotter than the rest = thermal pad/contact problem.' @(
    Q "SELECT max(""temp"") FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /^GPU Memory [A-H][01] Temperature$/ GROUP BY ""readingName""" '$tag_readingName' (Has $GPU '^GPU Memory [A-H][01] Temperature$' 'temp')
) 'celsius' 0 110 'green:0,orange:90,red:100'
StateP 307 'GPU limit reasons' 'What caps GPU boost at each moment (red = active). Power = power limit; Thermal = temperature limit; Max Operating Voltage = top of the V/F curve (normal briefly at high boost); Utilization = GPU not fully loaded (CPU-bound or menu/loading). Reliability Voltage is blue: modern NVIDIA cards report it as active all the time, even at idle; it is not a problem.' @(
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /^Performance Limit - (Power|Thermal|Max Operating Voltage|Utilization)$/ $GB" '$tag_readingName' (Has $GPU '^Performance Limit - (Power|Thermal|Max Operating Voltage|Utilization)$' 'other')
    Q "SELECT max(""other"")*2 FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" = 'Performance Limit - Reliability Voltage' GROUP BY time(`$__interval) fill(null)" 'Reliability Voltage (normal)' (Has $GPU '^Performance Limit - Reliability Voltage$' 'other')
)
$pcieErrRx = '^(Replay Count|Replay Rollover Count|Receiver Errors|Correctable Error Count|Non-Fatal Error Count|Fatal Error Count|Bad TLP Count|Bad DLLP Count|NAKs Received Count|NAKs Sent Count|LCRC Error Count|Unsupported Request Count|PCIe Lane [0-9]+ Errors)$'
TS 308 'GPU PCIe link health' 'Bars: PCIe link recoveries per interval, split into UNDER LOAD (red - link instability while gaming) and other (grey - normal idle power-saving speed changes, or the driver resetting the GPU after a fault), plus actual PCIe error counts. Line (right axis): link speed in GT/s. Only red bars or non-zero errors are a concern.' @(
    Q "SELECT sum(""recoveries_under_load"") FROM ""gpu_pcie_health"" WHERE $TF GROUP BY time(`$__interval) fill(0)" 'Recoveries UNDER LOAD' $PCIE
    Q "SELECT sum(""recoveries_other"") FROM ""gpu_pcie_health"" WHERE $TF GROUP BY time(`$__interval) fill(0)" 'Recoveries (idle/speed change/reset)' $PCIE
    Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(max(""other"")) AS ""d"" FROM ""hwinfo"" WHERE $TF AND $($GPU.Influx) AND ""readingName"" =~ /$pcieErrRx/ GROUP BY time(`$__interval), ""readingName"") WHERE `$timeFilter GROUP BY time(`$__interval) fill(0)" 'PCIe errors (all counters)' (Has $GPU $pcieErrRx 'other')
    HQ 'min' 'other' $GPU '^PCIe Link Speed$' 'Link speed'
) 'short' 0 $null 'green:0' @(
    (Ov 'byName' 'Recoveries UNDER LOAD' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
    (Ov 'byName' 'Recoveries (idle/speed change/reset)' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'text' } })
    (Ov 'byName' 'PCIe errors (all counters)' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'orange' } })
    (Ov 'byName' 'Link speed' @{ 'custom.drawStyle' = 'line'; 'custom.fillOpacity' = 0; 'custom.axisPlacement' = 'right'; 'unit' = 'suffix: GT/s'; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'blue' } })
) (TSCustom 'bars' 80)

# ======================================================================== 3b. GPU POWER CONNECTOR (Thermal Grizzly WireView Pro II)
# Reading names as HWiNFO shows them for the WireView Pro II: "Pin 1 Current" .. "Pin 6 Current",
# "Pin N Voltage", "Total Current", "Total Power", "Average Pin Voltage", "Temperature In/Out".
# The device also reports two external temperature probes, PSU capability (cable sense pins),
# fan duty and fault flags; HWiNFO's names for those are not confirmed, so those queries match
# keywords. Queries match loosely (field type + "pin"/"total") so small naming differences still work.
# Note: Grafana override regexes run in the browser (JavaScript): no (?i), use [Xx] classes.
# The imbalance query compares pins within 10 s buckets (the default collection interval).
$WVSPREAD = "SELECT max(""spread"") FROM (SELECT max(""current"") - min(""current"") AS ""spread"" FROM ""hwinfo"" WHERE $TF AND $($WV.Influx) AND ""readingName"" =~ /(?i)pin/ GROUP BY time(10s)) WHERE `$timeFilter GROUP BY time(`$__interval) fill(null)"
$wvCustom = TSCustom; $wvCustom.thresholdsStyle = [ordered]@{ mode = 'dashed' }
TS 361 'Pin currents (12V-2x6)' 'Current on each of the six 12V pins (peak per interval). Under load they should sit close together. Dashed lines: ~8.5 A (orange) and the ~9.2 A per-pin rating (red). One pin running far above the rest is how melted connectors start.' @(
    HQ 'max' 'current' $WV '(?i)pin'
) 'amp' 0 $null 'green:0,orange:8.5,red:9.2' @() $wvCustom
TS 362 'Pin current imbalance' 'Highest minus lowest pin current at the same moment (worst per interval). A few amps of spread under heavy load is common; a large or growing spread points to a worn or badly seated cable/connector.' @(
    Q $WVSPREAD 'Max - min pin current' (Has $WV '(?i)pin' 'current')
) 'amp' 0 $null 'green:0,orange:3,red:5' @() $wvCustom
TS 363 'Connector power & current' 'Total power (left) and current (right) through the GPU power connector as measured by the WireView (peak per interval). It should roughly match the GPU''s own board power reading. The dashed line is the power the PSU cable advertises through its sense pins (600 / 450 / 300 / 150 W): power above it means the cable is being asked for more than it is rated for.' @(
    HQ 'max' 'power' $WV '(?i)total'
    HQ 'max' 'current' $WV '(?i)total'
    HQ 'last' 'power' $WV '(?i)capab|psu|limit'
) 'watt' 0 $null 'green:0' @(
    (Ov 'byRegexp' '/Current/' @{ 'unit' = 'amp'; 'custom.axisPlacement' = 'right' })
    (Ov 'byRegexp' '/[Cc]apab|PSU|[Pp]su|[Ll]imit/' @{ 'custom.lineStyle' = [ordered]@{ fill = 'dash'; dash = @(10, 10) }; 'custom.fillOpacity' = 0; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
TS 364 'Connector temperatures' 'Every WireView temperature sensor (peak per interval): the two onboard sensors at the connector input and output, plus the two external probes if you connected them. A steady climb at constant load, or one sensor running well above the others, points to a hot pin or poor contact.' @(
    HQ 'max' 'temp' $WV '.'
) 'celsius' 0 $null 'green:0,orange:60,red:80' @() $wvCustom
TS 365 'Pin voltages' 'Voltage at each 12V pin (lowest per interval). Should stay close to 12 V; sagging below ~11.4 V under load means a weak PSU rail, cable or connector.' @(
    HQ 'min' 'volt' $WV '(?i)pin'
) 'volt' $null $null 'red:0,orange:11.4,green:11.7' @() $wvCustom
StateP 366 'WireView fault flags' 'The WireView''s own protection alarms: chip or probe over-temperature, total over-current, single-wire over-current, over-power and current imbalance (red = active in that interval). Any red here deserves a look at the cable and connector, even if the GPU kept running.' @(
    HQ 'max' 'other' $WV '(?i)fault|alarm|warn|over|imbalance'
) 'FAULT' -AnyNonZeroBad
TS 367 'WireView fan' 'Duty of the fan header on the WireView (%), if you use it to cool the connector area.' @(
    HQ 'mean' 'usage' $WV '(?i)fan'
) 'percent' 0 100 'green:0'

# ======================================================================== 4. CPU
TS 401 'CPU temperatures' "Control temperature, die/package and per-core temps (peak per interval). This CPU throttles around $CPUHOT C." @(
    HQ 'max' 'temp' $CPU "$RX_CPU_TEMP_MAIN|^CPU CCD\d \(Tdie\)$|^CPU Die \(average\)$|^CPU IOD Hotspot$|^Core\d+ \(CCD\d\)$|^Core Max$|^CPU IA Cores$|^CPU GT Cores \(Graphics\)$"
) 'celsius' 0 $null "green:0,orange:$($CPUHOT - 10),red:$CPUHOT"
TS 402 'CPU power' 'Package power and its rails (peak per interval).' @(
    HQ 'max' 'power' $CPU '^CPU Package Power$|^CPU Core Power \(SVI\d TFN\)$|^CPU SoC Power \(SVI\d TFN\)$|^CPU PPT$|^IA Cores Power$|^System Agent Power$'
) 'watt' 0 $null 'green:0'
TS 403 'CPU limit headroom (% of limit)' 'How close the CPU is to each limit: PPT (package power), TDC (sustained current), EDC (peak current) and Thermal. 100% = that limit is holding clocks back. EDC at 100% around crashes can indicate an unstable PBO/Curve Optimizer setting.' @(
    HQ 'max' 'usage' $CPU '^CPU PPT Limit$|^CPU TDC Limit$|^CPU EDC Limit$|^Thermal Limit$'
) 'percent' 0 100 'green:0,orange:90,red:100'
TS 404 'CPU usage: total vs busiest thread' 'Total CPU usage vs the single busiest thread. Busiest thread near 100% while total is low = the game is limited by one main/render thread (classic CPU bottleneck / stutter source).' @(
    Q "SELECT mean(""usage_user"") + mean(""usage_system"") FROM ""cpu"" WHERE $TF AND ""cpu"" = 'cpu-total' GROUP BY time(`$__interval) fill(null)" 'CPU total'
    HQ 'max' 'usage' $CPU '^Max CPU\/Thread Usage$' 'Busiest thread'
) 'percent' 0 100 'green:0'
TS 405 'CPU effective clocks' 'Average and per-core effective clocks, with the global frequency limit where reported. Clocks collapsing well below the limit under load = throttling.' @(
    HQ 'mean' 'clock' $CPU '^Average Effective Clock$|^Core \d+ T0 Effective Clock$|^P-core \d+ T0 Effective Clock$|^E-core \d+ Effective Clock$|^Frequency Limit - Global$'
) 'suffix: MHz' 0 $null 'green:0' @(
    (Ov 'byName' 'Frequency Limit - Global' @{ 'custom.lineStyle' = [ordered]@{ fill = 'dash'; dash = @(10, 10) }; 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } })
)
StateP 406 'CPU throttling' 'Red = active. AMD: HTC = thermal throttling; PROCHOT CPU = CPU hit its own hot limit; PROCHOT EXT = the motherboard (usually VRM) told the CPU to throttle. Intel: core/package thermal throttling and power-limit-exceeded flags.' @(
    HQ 'max' 'other' $CPU '^Thermal Throttling \((HTC|PROCHOT CPU|PROCHOT EXT)\)$|^Core Thermal Throttling$|^Package\/Ring Thermal Throttling$|^Core Critical Temperature$|^Package\/Ring Critical Temperature$'
) 'THROTTLING'

# ======================================================================== 5. MEMORY
TS 501 'System memory pressure' 'Physical RAM load, commit charge (% of commit limit) and page-file usage. Commit charge near 100% is the classic cause of "out of memory" game crashes even when RAM looks free.' @(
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
StateP 505 'DRAM PMIC fault flags' 'DDR5 power-management-chip alarms per DIMM: over-temperature, over-voltage, under-voltage. Any red = memory power delivery tripped - a strong lead for random crashes.' @(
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
TS 605 'Fans & pumps (RPM)' 'Every fan/pump HWiNFO reports (motherboard headers, GPU, fan controllers). A fan or pump dropping to 0 RPM before a thermal crash is the smoking gun.' @(
    Q "SELECT mean(""fan"") FROM ""hwinfo"" WHERE $TF GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_readingName' ([bool]($script:Readings | Where-Object Field -eq 'fan'))
) 'rpm' 0 $null 'green:0'

# ======================================================================== 7. STORAGE
TS 701 'SSD temperatures' 'NVMe/SATA drive temperatures (peak per interval). Most NVMe drives throttle around 70-80 C.' @(
    Q "SELECT max(""temp"") FROM ""hwinfo"" WHERE $TF AND ""sensorName"" =~ /^(S\.M\.A\.R\.T\.|Drive): / AND ""readingName"" =~ /^Drive Temperature( \d)?$/ GROUP BY time(`$__interval), ""sensorName"", ""readingName"" fill(null)" '$tag_sensorName $tag_readingName' ([bool]($script:Readings | Where-Object { $_.Sensor -match '^(S\.M\.A\.R\.T\.|Drive): ' -and $_.Reading -match '^Drive Temperature' }))
) 'celsius' 0 $null 'green:0,orange:60,red:70'
TS 702 "Disk I/O ($SYSDRIVE)" "Read/write throughput on the system drive. Heavy streaming right before a hitch/crash can indicate asset streaming or page-file pressure." @(
    Q "SELECT non_negative_derivative(mean(""read_bytes""), 1s) FROM ""diskio"" WHERE $TF AND ""name"" = '$SYSDRIVE' GROUP BY time(`$__interval) fill(null)" 'Read'
    Q "SELECT non_negative_derivative(mean(""write_bytes""), 1s) FROM ""diskio"" WHERE $TF AND ""name"" = '$SYSDRIVE' GROUP BY time(`$__interval) fill(null)" 'Write'
) 'Bps' 0 $null 'green:0'
StatP 703 'SSD health (SMART)' 'Latest SMART values per drive. Remaining Life / Available Spare should be high; Failure/Warning must read OK.' @(
    Q "SELECT last(""usage"") FROM ""hwinfo"" WHERE $TF AND $($SMART.Influx) AND ""readingName"" =~ /^Drive Remaining Life$|^Drive Available Spare$/ GROUP BY ""sensorName"", ""readingName""" '$tag_readingName' (Has $SMART '^Drive Remaining Life$|^Drive Available Spare$' 'usage')
    Q "SELECT max(""other"") FROM ""hwinfo"" WHERE $TF AND $($SMART.Influx) AND ""readingName"" =~ /^Drive Failure$|^Drive Warning$/ GROUP BY ""sensorName"", ""readingName""" '$tag_readingName' (Has $SMART '^Drive Failure$|^Drive Warning$' 'other')
) 'percent' 'red:0,orange:10,green:20' 'lastNotNull' 'n/a' @(
    (Ov 'byRegexp' '/Failure|Warning/' @{ 'unit' = 'none'; 'thresholds' = (Th 'green:0,red:0.5'); 'mappings' = $OKBAD_MAP })
) 'value_and_name'

# ======================================================================== 8. EVENT LOG
$tblMap = @([ordered]@{ type = 'value'; options = [ordered]@{
            Critical = [ordered]@{ color = 'dark-red'; index = 0 }; Error = [ordered]@{ color = 'red'; index = 1 }; Warning = [ordered]@{ color = 'orange'; index = 2 } } })
Add-Panel 801 'Windows Event Log (errors, GPU/hardware/power warnings)' 'System and Application errors/criticals plus warnings from the GPU driver, Display (TDR), WHEA and Kernel-Power, newest first. Data_1/Data_2 hold details some drivers do not put in the message. Crash-relevant events are also drawn as red markers on every graph.' @(
    Q "SELECT ""LevelText"" AS ""Level"", ""Channel"" AS ""Log"", ""Source"", ""EventID"", ""Message"", ""Data_1"", ""Data_2"" FROM ""win_eventlog"" WHERE $TF ORDER BY time DESC LIMIT 500" '' $true 'table'
) 'table' ([ordered]@{ showHeader = $true; cellHeight = 'sm'; sortBy = @([ordered]@{ displayName = 'Time'; desc = $true }) }) `
    ([ordered]@{ custom = [ordered]@{ align = 'auto'; cellOptions = [ordered]@{ type = 'auto' }; inspect = $true } }) @(
    (Ov 'byName' 'Level' @{ 'custom.cellOptions' = [ordered]@{ type = 'color-text' }; 'mappings' = $tblMap; 'custom.width' = 80 })
    (Ov 'byName' 'Time' @{ 'custom.width' = 170 })
    (Ov 'byName' 'EventID' @{ 'custom.width' = 80 })
    (Ov 'byName' 'Log' @{ 'custom.width' = 100 })
)

# ------------------------------------------------------------------ layout (flow packing, stretches each line to 24 columns)
$layout = @(
    @{ Title = 'Overview - what happened in this time range'; Lines = @(
            @(@(101, 3, 4), @(102, 3, 4), @(103, 3, 4), @(104, 3, 4), @(105, 3, 4), @(106, 3, 4), @(107, 3, 4), @(108, 3, 4)),
            @(@(109, 6, 9), @(110, 6, 9), @(111, 3, 9), @(112, 3, 9), @(113, 3, 9), @(114, 3, 9), @(115, 3, 9))) }
    @{ Title = 'Gaming - frame rate, frame time, CPU vs GPU bound'; Lines = @(@(@(201, 12, 9), @(202, 12, 9)), @(, @(203, 24, 8))) }
    @{ Title = $gpuTitle; Lines = @(@(@(301, 12, 8), @(302, 12, 8)), @(@(303, 12, 8), @(304, 12, 8)), @(@(305, 12, 8), @(306, 12, 8)), @(@(307, 12, 7), @(308, 12, 7))) }
    @{ Title = 'GPU power connector (WireView)'; Lines = @(@(@(361, 12, 8), @(362, 12, 8)), @(@(363, 8, 8), @(364, 8, 8), @(365, 8, 8)), @(@(366, 16, 5), @(367, 8, 5))) }
    @{ Title = $cpuTitle; Lines = @(@(@(401, 12, 8), @(402, 12, 8)), @(@(403, 12, 8), @(404, 12, 8)), @(@(405, 12, 8), @(406, 12, 8))) }
    @{ Title = 'System memory & DRAM'; Lines = @(@(@(501, 12, 8), @(502, 12, 8)), @(@(503, 8, 8), @(504, 8, 8), @(505, 8, 8)), @(, @(506, 24, 4))) }
    @{ Title = 'Power delivery, motherboard & cooling'; Lines = @(@(@(601, 12, 8), @(602, 12, 8)), @(@(603, 8, 8), @(604, 8, 8), @(605, 8, 8))) }
    @{ Title = 'Storage'; Lines = @(, @(@(701, 8, 7), @(702, 8, 7), @(703, 8, 7))) }
    @{ Title = 'Windows Event Log'; Lines = @(, @(, @(801, 24, 11))) }
)
$out = @(); $y = 0; $rowId = 900
foreach ($row in $layout) {
    $lines = @()
    foreach ($line in $row.Lines) {
        $present = @($line | Where-Object { $script:Panels.Contains("p$($_[0])") })
        if ($present.Count) { $lines += , $present }
    }
    if (-not $lines.Count) { continue }
    $out += [ordered]@{ id = ++$rowId; type = 'row'; title = $row.Title; collapsed = $false; panels = @(); gridPos = [ordered]@{ h = 1; w = 24; x = 0; y = $y } }
    $y++
    foreach ($line in $lines) {
        $total = ($line | ForEach-Object { $_[1] } | Measure-Object -Sum).Sum
        $x = 0; $h = 0; $i = 0
        foreach ($it in $line) {
            $i++
            $w = if ($i -eq $line.Count) { 24 - $x } else { [int][math]::Floor($it[1] * 24 / $total) }
            $p = $script:Panels["p$($it[0])"]
            $p.gridPos = [ordered]@{ h = $it[2]; w = $w; x = $x; y = $y }
            $out += $p; $x += $w; $h = [math]::Max($h, $it[2])
        }
        $y += $h
    }
}

# ------------------------------------------------------------------ dashboard
$dash = [ordered]@{
    annotations = [ordered]@{ list = @(
            [ordered]@{ builtIn = 1; datasource = [ordered]@{ type = 'grafana'; uid = '-- Grafana --' }; enable = $true; hide = $true
                iconColor = 'rgba(0, 211, 255, 1)'; name = 'Annotations & Alerts'; type = 'dashboard' },
            [ordered]@{ datasource = $DSREF; enable = $true; hide = $false; iconColor = 'red'; name = 'Windows crash events'
                query = "SELECT ""Message"", ""Data_1"", ""Data_2"", ""Source"", ""EventID"" FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ $CRASHSRC"
                textColumn = 'Message'; tagsColumn = 'Source,EventID' }) }
    description = 'Gaming PC health, performance and troubleshooting (HWiNFO64 + Telegraf + InfluxDB, wintelefluxana). Panels selected from profiles of: ' + (($Profiles | ForEach-Object { $_.ComputerName }) -join ', ')
    editable = $true; fiscalYearStartMonth = 0; graphTooltip = 1; links = @(); liveNow = $false
    panels = $out
    refresh = '10s'; schemaVersion = 39; tags = @('gaming', 'hwinfo', 'telegraf', 'wintelefluxana')
    templating = [ordered]@{ list = @(
            [ordered]@{ name = 'ds'; label = 'InfluxDB'; type = 'datasource'; query = 'influxdb'; current = $(if ($Datasource) { [ordered]@{ selected = $true; text = $Datasource; value = $Datasource } } else { [ordered]@{} }); hide = 0; refresh = 1; regex = ''; options = @() },
            [ordered]@{ name = 'host'; label = 'Host'; type = 'query'; datasource = $DSREF
                definition = 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"'; query = 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"'
                current = [ordered]@{}; hide = 0; includeAll = $false; multi = $false; refresh = 1; regex = ''; sort = 1; options = @() }) }
    time = [ordered]@{ from = 'now-3h'; to = 'now' }
    timepicker = [ordered]@{ refresh_intervals = @('5s', '10s', '30s', '1m', '5m', '15m', '30m', '1h') }
    timezone = 'browser'; title = $Title; uid = $Uid; version = 1
}
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $OutFile) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
$np = @($out | Where-Object type -ne 'row').Count
Write-Host "Dashboard written to $OutFile ($np panels)"
