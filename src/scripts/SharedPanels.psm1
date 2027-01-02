# The panels of the main dashboard that do not depend on the sensor source: collector health, Windows events and
# annotations, the GPU's PCIe link as nvidia-smi sees it, disk, network, benchmark sessions, legend and help. None
# queries the hwinfo measurement. -TimeFilter is the WHERE clause of every query (time picker and host). -Kernel: for a Linux PC
# (source "kernel"), where Telegraf has the uptime in the measurement "system" and no installer script or tray icon is meant.
# Used by New-Dashboard.ps1 and New-SensorDashboard.ps1. The panel helpers come from DashboardKit.psm1, which the generator imports globally and
# initializes first (not imported here: a second import could reset the panels already added).

$script:NoteCoverage = ' Counts only cover time this PC was reporting: check "Telemetry coverage" and the Collector health row before reading 0 as "nothing happened".'

function Get-CoverageNote {
    <# The sentence that ends the description of a panel counting events (also for such panels outside this module). #>
    param()
    $script:NoteCoverage
}

function Add-CollectorPanel {
    <# Panels 1003-1007: telemetry coverage, dropped and failed writes, uptime, throughput, buffer fill. #>
    param([Parameter(Mandatory)][string]$TimeFilter, [Parameter(Mandatory)][double]$CollectionIntervalSeconds, [switch]$Kernel)
    $upTime = if ($Kernel) { @('"uptime"', '"system"') } else { @('"System_Up_Time"', '"win_system"') }
    StatP 1003 'Telemetry coverage' "Share of the selected time range with $(if (-not $Kernel) { 'Windows counter ' })data from this PC (expects one sample every $CollectionIntervalSeconds s). Below 100% = gaps (PC off or asleep, collector stopped, network/InfluxDB outage beyond the buffer)." @(
        # Samples x interval / length of the selected range (${__from}/${__to}: epoch ms, filled in by Grafana from the dashboard's
        # time range). Exact for any range: no partial first/last time buckets. Not $__range_s: Grafana 13 no longer fills that in for
        # these queries (InfluxDB: "missing parameter: __range_s"). One sample more than fits (a sample on each edge) is shown as 100.
        Q "SELECT count($($upTime[0])) * $CollectionIntervalSeconds * 100000 / (`${__to} - `${__from}) FROM $($upTime[1]) WHERE $TimeFilter" 'Coverage'
    ) 'percent' 'red:0,orange:50,green:95' 'lastNotNull' 'NO DATA' @() 'auto' @([ordered]@{ type = 'range'; options = [ordered]@{ from = 100; to = 1000000; result = [ordered]@{ text = '100%'; color = 'green' } } })
    StatP 1004 'Lost or failed writes' ('Metrics Telegraf discarded because its buffer overflowed during an outage, and failed write attempts to InfluxDB. "not collected" = this PC''s collector does not report its own health (' + $(if ($Kernel) { 'run setup again' } else { 're-run install.ps1' }) + ').') @(
        Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""metrics_dropped"")) AS ""d"" FROM ""internal_write"" WHERE $TimeFilter AND ""output"" =~ /^influxdb/ GROUP BY time(1m), ""output"")" 'Dropped metrics'
        Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""write_errors"")) AS ""d"" FROM ""internal_write"" WHERE $TimeFilter AND ""output"" =~ /^influxdb/ GROUP BY time(1m), ""output"")" 'Write errors'
        Q "SELECT sum(""d"") FROM (SELECT non_negative_difference(last(""gather_errors"")) AS ""d"" FROM ""internal_agent"" WHERE $TimeFilter GROUP BY time(1m))" 'Gather errors'
    ) 'none' 'green:0,orange:1,red:1000' 'lastNotNull' 'not collected' @() 'value_and_name'
    StatP 1005 'PC uptime' $(if ($Kernel) { 'Time since this PC last started (latest value). A reset you did not cause = an unexpected restart.' }
        else { 'Time since Windows last started (latest value). A reset you did not cause = an unexpected reboot; see Kernel-Power / EventLog 6008 in the event log.' }) @(
        Q "SELECT last($($upTime[0])) FROM $($upTime[1]) WHERE $TimeFilter" 'Uptime'
    ) 's' 'text:0' 'lastNotNull' 'NO DATA'
    TS 1006 'Collector throughput' 'Metrics per second gathered by Telegraf and written to InfluxDB. Written dropping to 0 while gathered continues = InfluxDB/network problem (data is buffered until the buffer is full). Dropped (red) = data lost. A Telegraf restart resets its counters; that is not drawn as a drop.' @(
        Q "SELECT non_negative_derivative(last(""metrics_gathered""), 1s) FROM ""internal_agent"" WHERE $TimeFilter GROUP BY time(`$__interval) fill(null)" 'Gathered /s'
        Q "SELECT non_negative_derivative(last(""metrics_written""), 1s) FROM ""internal_write"" WHERE $TimeFilter AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval) fill(null)" 'Written /s'
        Q "SELECT non_negative_derivative(last(""metrics_dropped""), 1s) FROM ""internal_write"" WHERE $TimeFilter AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval) fill(null)" 'Dropped /s'
    ) 'short' 0 $null 'green:0' @( (Ov 'byName' 'Dropped /s' @{ 'color' = [ordered]@{ mode = 'fixed'; fixedColor = 'red' } }) )
    TS 1007 'Output buffer fill' ('How full Telegraf''s output buffer is (peak per interval). It fills while InfluxDB is unreachable; at 100% the oldest metrics are dropped.' + $(if (-not $Kernel) { ' The installer sizes it for about 5 minutes of outage.' })) @(
        Q "SELECT max(""buffer_size"") * 100 / max(""buffer_limit"") FROM ""internal_write"" WHERE $TimeFilter AND ""output"" =~ /^influxdb/ GROUP BY time(`$__interval), ""output"" fill(null)" '$tag_output'
    ) 'percent' 0 100 'green:0,orange:50,red:90'
}

function Add-CrashStatPanel {
    <# Panels 103-105: GPU driver faults, WHEA errors, app crashes, hangs and power loss (Windows event log). #>
    param([Parameter(Mandatory)][string]$TimeFilter)
    StatP 103 'GPU driver faults' ('GPU driver errors (NVIDIA nvlddmkm / AMD amdkmdag) and display-driver timeouts (Display / TDR) in the range. Non-zero around a crash = the GPU faulted (overclock/undervolt, driver, power delivery, or a game bug that hangs the GPU); it does not by itself say which.' + $script:NoteCoverage) @(
        Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TimeFilter AND ""Source"" =~ /^(nvlddmkm|amdkmdag|Display)$/" 'GPU faults'
    ) 'none' 'green:0,red:1'
    StatP 104 'Hardware errors' ('WHEA-Logger events: errors reported by the hardware (CPU cache/fabric, memory controller, PCIe). Repeated ones while gaming suggest CPU/RAM/fabric overclock, PBO or undervolt instability; a single corrected error is not proof of a fault.' + $script:NoteCoverage) @(
        Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TimeFilter AND ""Source"" = 'Microsoft-Windows-WHEA-Logger'" 'WHEA'
    ) 'none' 'green:0,red:1'
    StatP 105 'Crashes, power loss' ('Application Error (crash), Application Hang, unexpected shutdown (EventLog 6008) and Kernel-Power 41 (Windows restarted without a clean shutdown: a hard crash, a forced power-off or a power loss - the event alone does not say which).' + $script:NoteCoverage) @(
        Q "SELECT count(""Message"") FROM ""win_eventlog"" WHERE $TimeFilter AND (""Source"" =~ /^(Application Error|Application Hang)$/ OR (""Source"" = 'EventLog' AND ""EventID"" = '6008') OR (""Source"" = 'Microsoft-Windows-Kernel-Power' AND ""EventID"" = '41'))" 'events'
    ) 'none' 'green:0,orange:1'
}

function Add-NvidiaLinkPanel {
    <# Panel 107: the best PCIe link each NVIDIA GPU reached (nvidia-smi). #>
    param([Parameter(Mandatory)][string]$TimeFilter, [Parameter(Mandatory)][bool]$HasNvidiaSmi)
    StatP 107 'Best PCIe link' 'Highest PCIe generation and lane width each NVIDIA GPU''s link reached (nvidia-smi, per GPU index). Should be your slot''s maximum (e.g. Gen 5 x16) whenever the GPU was busy; lower at idle is normal power saving.' @(
        Q "SELECT max(""pcie_link_gen_current"") FROM ""nvidia_smi"" WHERE $TimeFilter GROUP BY ""index""" 'GPU $tag_index Gen' $HasNvidiaSmi
        Q "SELECT max(""pcie_link_width_current"") FROM ""nvidia_smi"" WHERE $TimeFilter GROUP BY ""index""" 'GPU $tag_index Lanes' $HasNvidiaSmi
    ) 'none' 'text:0' 'lastNotNull' 'n/a' @(
        (Ov 'byRegexp' '/Lanes/' @{ 'unit' = 'prefix: x' })
        (Ov 'byRegexp' '/Gen/' @{ 'unit' = 'prefix: Gen ' })
    )
}

function Add-DiskIoPanel {
    <# Panel 702: throughput on the Windows system drive(s). -SystemDrive: each PC's (such as 'C:'); duplicates are fine. #>
    param([Parameter(Mandatory)][string]$TimeFilter, [Parameter(Mandatory)][string[]]$SystemDrive)
    $drives = '^(' + (($SystemDrive | Select-Object -Unique | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')$'
    TS 702 'Disk I/O (system drive)' 'Read/write throughput on the Windows system drive. Heavy streaming right before a hitch/crash can indicate asset streaming or page-file pressure.' @(
        Q "SELECT non_negative_derivative(mean(""read_bytes""), 1s) FROM ""diskio"" WHERE $TimeFilter AND ""name"" =~ /$drives/ GROUP BY time(`$__interval), ""name"" fill(null)" 'Read $tag_name'
        Q "SELECT non_negative_derivative(mean(""write_bytes""), 1s) FROM ""diskio"" WHERE $TimeFilter AND ""name"" =~ /$drives/ GROUP BY time(`$__interval), ""name"" fill(null)" 'Write $tag_name'
    ) 'Bps' 0 $null 'green:0'
}

function Add-NetworkPanel {
    <# Panels 1101-1104: throughput, errors, link speed and peak of the physical network adapters. #>
    param([Parameter(Mandatory)][string]$TimeFilter)
    # Physical adapters only: virtual, tunnel and capture adapters would double-count or add noise.
    $netFilter = '"instance" !~ /(?i)(isatap|teredo|6to4|ip-https|loopback|pseudo|virtual|hyper-v|vethernet|vpn|wan miniport|tap-|wireguard|tailscale|zerotier|npcap|bluetooth|kernel debug|vmware|virtualbox)/'
    TS 1101 'Network throughput per adapter' 'Bits per second per physical network adapter: received above the line, sent below it (negative). Virtual adapters (Hyper-V, VPN, loopback...) are hidden, and so are adapters without traffic. A game stuttering while the line spikes points at downloads or streaming competing with the game; lag with a quiet line points at the network or the server, not the PC.' @(
        Q "SELECT mean(""Bytes_Received_persec"") * 8 FROM ""win_net"" WHERE $TimeFilter AND $netFilter AND ""Bytes_Received_persec"" > 0 GROUP BY time(`$__interval), ""instance"" fill(null)" 'In $tag_instance'
        Q "SELECT mean(""Bytes_Sent_persec"") * 8 FROM ""win_net"" WHERE $TimeFilter AND $netFilter AND ""Bytes_Sent_persec"" > 0 GROUP BY time(`$__interval), ""instance"" fill(null)" 'Out $tag_instance'
    ) 'bps' $null $null 'green:0' @(
        (Ov 'byRegexp' '/^Out /' @{ 'custom.transform' = 'negative-Y' })
    )
    TS 1102 'Network errors & discards' 'Packets per interval that the adapter received or sent with errors, or discarded (for example for lack of buffers). Should stay at 0: errors point at a cable, port, driver or Wi-Fi signal problem; discards at an overloaded adapter or driver.' @(
        Q "SELECT non_negative_difference(max(""e"")) FROM (SELECT ""Packets_Received_Errors"" + ""Packets_Outbound_Errors"" AS ""e"" FROM ""win_net"" WHERE $TimeFilter AND $netFilter) WHERE `$timeFilter GROUP BY time(`$__interval), ""instance"" fill(null)" 'Errors $tag_instance'
        Q "SELECT non_negative_difference(max(""d"")) FROM (SELECT ""Packets_Received_Discarded"" + ""Packets_Outbound_Discarded"" AS ""d"" FROM ""win_net"" WHERE $TimeFilter AND $netFilter) WHERE `$timeFilter GROUP BY time(`$__interval), ""instance"" fill(null)" 'Discards $tag_instance'
    ) 'short' 0 $null 'green:0,red:1' @() (TSCustom 'bars' 60)
    StatP 1103 'Network link speed' 'Speed each adapter negotiated with the switch, router or Wi-Fi access point (Windows "Current Bandwidth", latest in range), for adapters that carried traffic. A wired port at 100 Mbit/s instead of 1 Gbit/s or more usually means a damaged cable or a port/driver problem; Wi-Fi rates change with signal. Shown after the collector is upgraded to 1.3.0.' @(
        Q "SELECT last(""Current_Bandwidth"") FROM ""win_net"" WHERE $TimeFilter AND $netFilter AND ""Current_Bandwidth"" > 0 AND ""Bytes_Received_persec"" > 0 GROUP BY ""instance""" '$tag_instance'
    ) 'bps' 'orange:0,green:1000000000' 'lastNotNull' 'n/a' @() 'value_and_name'
    StatP 1104 'Peak network throughput (range)' 'Highest received and sent rate of any physical adapter in the selected range.' @(
        Q "SELECT max(""Bytes_Received_persec"") * 8 FROM ""win_net"" WHERE $TimeFilter AND $netFilter" 'Received'
        Q "SELECT max(""Bytes_Sent_persec"") * 8 FROM ""win_net"" WHERE $TimeFilter AND $netFilter" 'Sent'
    ) 'bps' 'blue:0' 'max' '0' @() 'value_and_name'
}

function Add-EventLogPanel {
    <# Panels 801-802: the Windows event log, and configuration changes and notes. #>
    param([Parameter(Mandatory)][string]$TimeFilter)
    $tblMap = @([ordered]@{ type = 'value'; options = [ordered]@{
                Critical = [ordered]@{ color = 'dark-red'; index = 0 }; Error = [ordered]@{ color = 'red'; index = 1 }; Warning = [ordered]@{ color = 'orange'; index = 2 } } })
    Add-Panel 801 'Windows Event Log (errors, GPU/hardware/power warnings)' 'System and Application errors/criticals, warnings from the GPU driver, Display (TDR), WHEA and Kernel-Power, and boot/shutdown events, newest first. Data_1/Data_2 hold details some drivers do not put in the message. Crash-relevant events are also drawn as red markers on every graph.' @(
        Q "SELECT ""LevelText"" AS ""Level"", ""Channel"" AS ""Log"", ""Source"", ""EventID"", ""Message"", ""Data_1"", ""Data_2"" FROM ""win_eventlog"" WHERE $TimeFilter ORDER BY time DESC LIMIT 500" '' $true 'table'
    ) 'table' ([ordered]@{ showHeader = $true; cellHeight = 'sm'; sortBy = @([ordered]@{ displayName = 'Time'; desc = $true }) }) `
        ([ordered]@{ custom = [ordered]@{ align = 'auto'; cellOptions = [ordered]@{ type = 'auto' }; inspect = $true } }) @(
        (Ov 'byName' 'Level' @{ 'custom.cellOptions' = [ordered]@{ type = 'color-text' }; 'mappings' = $tblMap; 'custom.width' = 80 })
        (Ov 'byName' 'Time' @{ 'custom.width' = 170 })
        (Ov 'byName' 'EventID' @{ 'custom.width' = 80 })
        (Ov 'byName' 'Log' @{ 'custom.width' = 100 })
    )
    TableP 802 'Configuration changes & notes' 'Changes recorded by Add-Annotation.ps1 (manual notes) and Watch-ConfigChanges.ps1 (detected driver, BIOS, Windows, hardware and power-limit changes, Windows and Store updates, and programs installed, updated or removed), newest first. Also drawn as blue markers on every graph, except Microsoft Defender''s definitions, which arrive several times a day.' @(
        Q "SELECT ""title"" AS ""Change"", ""text"" AS ""Details"", ""kind"" AS ""Kind"", ""category"" AS ""Category"" FROM ""wtf_annotation"" WHERE $TimeFilter ORDER BY time DESC LIMIT 200" '' $true 'table'
    )
}

function Add-BenchmarkPanel {
    <#
    Panel 803: benchmark sessions; -FrameCapture adds the exact FPS and frame-time columns. -SampledSource: the
    sentence that says where the sampled values come from (the 2.0 dashboard gives its own).
    -Kernel: of a Linux PC, where every benchmark records every frame (linux/ltfa/benchmark.py).
    #>
    param([Parameter(Mandatory)][string]$TimeFilter, [switch]$FrameCapture,
        [string]$SampledSource = '"sampled" values come from HWiNFO, one per second.', [switch]$Kernel)
    if ($Kernel) { $FrameCapture = $true }
    # Benchmark sessions. Sampled FPS comes from the sensors in every run. The exact columns are filled only by a
    # PresentMon capture of every frame, so they are there only where benchmarks capture (-FrameCapture); a run
    # without a capture says "no capture" there. Every column has a width that fits its values (Grafana does not
    # size table columns to their content), and long headers wrap. Start and End in the same format.
    $bmCols = @(
        @('start_ms', 'Start', 155), @('', 'End', 155), @('session_duration_s', 'Duration', 80), @('benchmark', 'Benchmark', 190), @('session', 'Session', 235), @('app', 'Game', 150)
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
    $bmDesc = 'Completed runs from Start-/Stop-Benchmark.ps1 or the tray, newest first: compare before/after a change. ' + $SampledSource + ' ' +
        $(if ($FrameCapture) { '"exact" values and the frame-time columns come from a PresentMon capture of every frame; a run without one shows "no capture". Do not compare a sampled value with an exact one. ' }
          else { 'Exact FPS and frame-time columns appear when benchmarks capture every frame (install.ps1 -FrameCapture). ' }) +
        'Temperatures and power cover the time the game was drawing where every frame was captured, else the whole run. Differences of 1-3% are normal run-to-run noise. Start says "not recorded" for runs saved before 1.7.2 (End minus Duration is the start). Details and comparisons: Compare-Benchmark.ps1.'
    if ($Kernel) {
        $bmDesc = 'Completed benchmarks of this PC, newest first: compare before/after a change. ' + $SampledSource +
            ' "exact" values and the frame-time columns come from every frame of the game; a benchmark without them shows "no capture". Do not compare a sampled value with an exact one.' +
            ' Temperatures and power cover the time the game was drawing where every frame was recorded, else the whole benchmark. Differences of 1-3% are normal. Details and comparisons: ltfa benchmark compare, on that PC.'
    }
    TableP 803 'Benchmark sessions' $bmDesc @(
        Q "SELECT $bmSelect FROM ""wtf_benchmark"" WHERE $TimeFilter AND ""status"" = 'completed' ORDER BY time DESC LIMIT 100" '' $true 'table'
    ) $bmOv @([ordered]@{ id = 'organize'; options = [ordered]@{ renameByName = [ordered]@{ Time = 'End' }; indexByName = $bmIndex } })
}

function Add-HelpPanel {
    <#
    Panels 1201-1203: legend, how to use, links. -VersionFile picks the docs of that release. -SensorGap: why the
    sensors alone can go missing, as part of the sentence on gaps (the 2.0 dashboard gives its source's reason).
    -Kernel: of a Linux PC, whose only markers are its benchmarks.
    #>
    param([string]$VersionFile = (Join-Path (Split-Path -Parent $PSScriptRoot) 'VERSION'),
        [string]$SensorGap = 'HWiNFO was closed or its shared memory expired (HWiNFO Free: 12 hours)', [switch]$Kernel)
    # Docs of the version that generated this dashboard (its release tag), so an older install does not
    # point at instructions for features it lacks; a development checkout links to master.
    $docVer = if (Test-Path -LiteralPath $VersionFile) { "$(Get-Content -LiteralPath $VersionFile -TotalCount 1)".Trim() } else { '' }
    $docRef = if ($docVer -match '^\d+\.\d+\.\d+$') { "v$docVer" } else { 'master' }
    $docs = "https://github.com/Berman510/wintelefluxana/blob/$docRef/docs"
    if ($Kernel) {
        TextP 1201 'Gaps and markers in the graphs' @"
A gap means nothing was collected, or nothing reached InfluxDB:

- the PC was off or asleep, or collection was paused or stopped
- $SensorGap
- the network or InfluxDB was down for longer than the buffer lasts

The **Collector & pipeline health** row helps to tell these apart.

A purple region is a benchmark, from its start to its end (**Benchmark sessions** at the top of the dashboard; hover it for details). Events of the system log and notes are not recorded on Linux yet, so they have no markers.
"@
        TextP 1202 'How to use this dashboard' @"
- **Time range** (top right): every panel, peak and count covers it. Drag across a graph to zoom in.
- **GPU** (top left): which graphics card.
- **Investigating a crash or stutter:** set the range around it, check the **Overview** counts, then look down through the rows for what changed at that moment.
- A panel saying **No data** has no reading of that kind in the range; panels your hardware never reports are left out.
"@
        TextP 1203 'Links' @"
- [Dashboard guide]($docs/dashboard.md): every row explained. Some panels it describes are not on a Linux PC.
- [LTFA on Linux]($docs/linux.md): benchmarks, exports and everything else of this PC's collector
- [wintelefluxana on GitHub](https://github.com/Berman510/wintelefluxana): releases, issues
"@
        return
    }
    # Marker colours as symbols (this file stays ASCII): red, blue, purple circles, a grey square and a slate square.
    $red, $blue, $purple, $grey, $slate = 0x1F534, 0x1F535, 0x1F7E3, 0x2B1C, 0x2B1B | ForEach-Object { [char]::ConvertFromUtf32($_) }
    TextP 1201 'Markers on the graphs' @"
Markers and shaded regions come from the toggles at the top of the dashboard; hover one for details.

| Marker | Meaning |
|---|---|
| $red **Windows crash events** | GPU driver faults and timeouts, WHEA hardware errors, app crashes and hangs, unexpected shutdowns |
| $blue **Configuration changes** | Driver, BIOS, Windows and hardware changes, updates and installed programs found automatically, and notes you add with ``Add-Annotation.ps1`` |
| $purple **Benchmark sessions** | A purple region from the start to the end of each benchmark run (to a Windows restart, if one cut it short) |
| $purple **Benchmark start and stop** | Off by default: the older start and end lines of each run, with its results (runs before 1.7.0 have only these) |
| $slate **PC off or asleep** | A region from shutdown, crash or sleep to the next start; after a crash it starts when the collector last ran |
| $grey **Collection paused** | A grey region: collection was paused on purpose (tray icon), so the gap is not an outage |

Gaps with no marker mean nothing was collected or nothing reached InfluxDB: the PC was off or asleep, the collector was stopped, $SensorGap, the network or InfluxDB was down, or the outage outlasted the buffer. The **Collector & pipeline health** row helps distinguish these possibilities.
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
}

function Get-DashboardAnnotation {
    <#
    The markers and regions drawn on the graphs, for New-DashboardModel -Annotations. -Kernel: of a Linux PC, whose collector
    writes benchmarks, but no events, changes, downtime or pauses.
    #>
    param([Parameter(Mandatory)][string]$TimeFilter, [switch]$Kernel)
    $ds = Get-DsRef
    $crashSource = '/^(nvlddmkm|amdkmdag|Display|Microsoft-Windows-WHEA-Logger|Microsoft-Windows-Kernel-Power|EventLog|Application Error|Application Hang)$/'
    $annotations = @(
        [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'red'; name = 'Windows crash events'
            query = "SELECT ""Message"", ""Data_1"", ""Data_2"", ""Source"", ""EventID"" FROM ""win_eventlog"" WHERE $TimeFilter AND ""Source"" =~ $crashSource"
            textColumn = 'win_eventlog.Message'; tagsColumn = 'win_eventlog.Source,win_eventlog.EventID' }
        [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'blue'; name = 'Configuration changes'
            query = "SELECT ""title"", ""text"", ""category"" FROM ""wtf_annotation"" WHERE $TimeFilter AND ""category"" != 'defender'"      # several a day: in the table only
            titleColumn = 'wtf_annotation.title'; textColumn = 'wtf_annotation.text'; tagsColumn = 'wtf_annotation.category' }
        [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = 'purple'; name = 'Benchmark sessions'
            query = "SELECT ""title"", ""text"", ""time_end"", ""benchmark"", ""status"" FROM ""wtf_benchmark_span"" WHERE $TimeFilter"
            titleColumn = 'wtf_benchmark_span.title'; textColumn = 'wtf_benchmark_span.text'; tagsColumn = 'wtf_benchmark_span.benchmark,wtf_benchmark_span.status'; timeEndColumn = 'wtf_benchmark_span.time_end' }
        [ordered]@{ datasource = $ds; enable = $false; hide = $false; iconColor = 'purple'; name = 'Benchmark start and stop'
            query = "SELECT ""text"", ""benchmark"", ""status"" FROM ""wtf_benchmark"" WHERE $TimeFilter"
            textColumn = 'wtf_benchmark.text'; tagsColumn = 'wtf_benchmark.benchmark,wtf_benchmark.status' }
        [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = '#5c6b7a'; name = 'PC off or asleep'
            query = "SELECT ""title"", ""text"", ""time_end"", ""kind"" FROM ""wtf_downtime"" WHERE $TimeFilter"
            titleColumn = 'wtf_downtime.title'; textColumn = 'wtf_downtime.text'; tagsColumn = 'wtf_downtime.kind'; timeEndColumn = 'wtf_downtime.time_end' }
        [ordered]@{ datasource = $ds; enable = $true; hide = $false; iconColor = '#8e8e8e'; name = 'Collection paused'
            query = "SELECT ""title"", ""text"", ""time_end"" FROM ""wtf_collection_pause"" WHERE $TimeFilter"
            titleColumn = 'wtf_collection_pause.title'; textColumn = 'wtf_collection_pause.text'; timeEndColumn = 'wtf_collection_pause.time_end' }
    )
    if ($Kernel) { $annotations = @($annotations | Where-Object { $_.name -clike 'Benchmark *' }) }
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
    $annotations
}

Export-ModuleMember -Function Get-CoverageNote, Add-CollectorPanel, Add-CrashStatPanel, Add-NvidiaLinkPanel, Add-DiskIoPanel, Add-NetworkPanel,
    Add-EventLogPanel, Add-BenchmarkPanel, Add-HelpPanel, Get-DashboardAnnotation
