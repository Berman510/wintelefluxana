<#
.SYNOPSIS
Generates telegraf.conf for this PC from a hardware profile (Get-HardwareProfile.ps1).

.DESCRIPTION
Offline: reads only the profile; nothing is contacted, installed or started.

The InfluxDB password (1.x) or API token (2.x/3.x) is NOT written to this file
(placeholder ${INFLUX_PASSWORD} / ${INFLUX_TOKEN}). install.ps1 writes the real
secret into the installed copy only, which is created readable only by SYSTEM and
Administrators. If you run Telegraf yourself, set that environment variable instead.

Buffering: the HWiNFO plugin sends every reading once per -HwinfoInterval (default 1 s),
independently of Telegraf's -Interval, so a PC with ~400 readings produces ~400 metrics a
second. -BufferLimit 0 (default) sizes Telegraf's in-memory buffer to ride out about
-OutageMinutes of InfluxDB/network outage; see docs/operations.md.

2.0 collector mode (-SensorSource lhm|hwinfo): the 1.x HWiNFO plugin is replaced by the
2.0 collector (Wtf.Collector, docs/data-model.md), run as a Telegraf execd input with
signal = "STDIN". It gathers once per -Interval (the [agent] interval, default 10 s), so
the sensor rate is the reading count per interval, and -HwinfoInterval does not apply.
It is always given -DataDir\sensor-choices.json (--choices): the sensors not to collect
(docs/sensor-choices.md); without that file all of them are collected.
A 2.0 hardware profile (SchemaVersion 2) always means this mode, with the profile's own source.
The collector is installed by install.ps1 -SensorSource <source> -CollectorDir <package>;
this script only writes the config that runs it.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProfilePath,
    [Parameter(Mandatory)][string]$OutFile,
    [Parameter(Mandatory)][string]$InfluxUrl,
    [ValidateSet(1, 2, 3)][int]$InfluxVersion = 1,     # 1 = outputs.influxdb (user/password); 2/3 = outputs.influxdb_v2 (token)
    [string]$Database = 'pcmetrics',                  # 1.x/3.x database, 2.x bucket
    [string]$Organization = '',                       # 2.x only
    [string]$Username = 'telegraf',
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'wintelefluxana\telegraf'),   # telegraf.exe + plugin
    [string]$DataDir = (Join-Path $env:ProgramData 'wintelefluxana\telegraf'),       # logs, disk buffer
    [ValidatePattern('^\d+(ms|s|m)$')][string]$Interval = '10s',
    [ValidatePattern('^\d+(ms|s|m)$')][string]$HwinfoInterval = '1s',
    [ValidateRange(0, 5000000)][int]$BufferLimit = 0,
    [ValidateRange(1, 1440)][int]$OutageMinutes = 5,
    [switch]$DiskBuffer,                              # Telegraf disk-backed buffer (survives restarts; more disk writes)
    [ValidateRange(1, 100)][double]$PcieLoadThreshold = 50,
    [string[]]$Services = @('WinDefend', 'Winmgmt', 'Audiosrv', 'Dnscache', 'LanmanServer', 'Spooler'),
    [string]$CaCertificate,                           # PEM file of a private CA for https:// InfluxDB (TLS validation stays on)
    [string]$HostName = '',                           # the name chosen for this PC's data, when it is not Windows' own
    [string]$PcRegistration,                          # the file with this PC's registration (docs/data-model.md): sent again every day
    [string]$StatusFile,                              # tray: also write Telegraf's own health counters (allow-listed) to this file
    [switch]$SkipEventLog,
    [switch]$NoConfigWatch,                           # do not run Watch-ConfigChanges.ps1 (driver/BIOS/Windows change markers)
    [ValidateSet('', 'lhm', 'hwinfo')][string]$SensorSource = '',   # '' = 1.x HWiNFO plugin; lhm/hwinfo = 2.0 collector (docs/data-model.md)
    [string]$CollectorExe,                            # 2.0 collector mode: default $InstallDir\collector\Wtf.Collector.exe
    [string]$CollectorProfileOut,                     # 2.0 collector mode: default $DataDir\collector-profile.json
    [string]$PresentMonExe                            # source lhm: the PresentMon.exe the collector runs for the games' readings (FPS, frame times); none: no such readings
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'EventLog.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SensorProfile.psm1') -Force
if ((Get-ProfileSchemaVersion -Path $ProfilePath) -ge 2) {
    # A 2.0 hardware profile (docs/data-model.md) is of one sensor source, so it is for collector mode with that source.
    $P = Read-SensorProfile -Path $ProfilePath
    if ($SensorSource -and $SensorSource -ne $P.Source) { throw "The hardware profile $ProfilePath lists the sensors of '$($P.Source)', not of '$SensorSource'. Use a profile made from that source, or leave -SensorSource out." }
    $SensorSource = $P.Source
} else {
    $P = Read-HardwareProfile -Path $ProfilePath
}
if ($PresentMonExe -and $SensorSource -ne 'lhm') { throw "-PresentMonExe is for the sensor source LibreHardwareMonitor (lhm): HWiNFO has the games' readings itself." }
function TomlStr([string]$s) { ConvertTo-TomlString $s }
function Seconds([string]$d) { if ($d -match '^(\d+)ms$') { [double]$Matches[1] / 1000 } elseif ($d -match '^(\d+)s$') { [double]$Matches[1] } else { [double]($d -replace 'm$', '') * 60 } }

$pluginExe = Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe'
$logFile   = Join-Path $DataDir 'logs\telegraf.log'
if ($SensorSource) {
    # 2.0 collector mode: the collector gathers once per [agent] interval (Telegraf signals it over
    # stdin, signal = "STDIN"), so -HwinfoInterval does not apply and sensor + system metrics share
    # the agent rate.
    if (-not $CollectorExe) { $CollectorExe = Join-Path $InstallDir 'collector\Wtf.Collector.exe' }
    if (-not $CollectorProfileOut) { $CollectorProfileOut = Join-Path $DataDir 'collector-profile.json' }
}
# Metrics per second: HWiNFO readings at the plugin rate + ~1 metric per CPU thread/disk/NIC/etc. per interval.
$hwReadings = [math]::Max(@($P.Readings).Count, 100)
$threads = if ($P.PSObject.Properties['LogicalProcessors']) { $P.LogicalProcessors } else { @($P.Readings | Where-Object { $_.Reading -match '^Core \d+ T\d+ Usage$|^P-core \d+ T\d Usage$|^E-core \d+ (T\d )?Usage$' }).Count }
$otherPerInterval = 120 + 2 * [math]::Max($threads, 16)
if ($SensorSource) {
    $rate = ($hwReadings + $otherPerInterval) / (Seconds $Interval)
} else {
    $rate = $hwReadings / (Seconds $HwinfoInterval) + $otherPerInterval / (Seconds $Interval)
}
$autoLimit = [int]([math]::Ceiling($rate * 60 * $OutageMinutes / 10000) * 10000)
$effLimit = if ($BufferLimit -gt 0) { $BufferLimit } else { [math]::Min([math]::Max($autoLimit, 20000), 1000000) }
$coverMin = [math]::Round($effLimit / $rate / 60, 1)
$sb = New-Object System.Text.StringBuilder
function W([string]$s = '') { [void]$sb.AppendLine($s) }

W "# telegraf.conf generated by wintelefluxana $(Get-WtfVersion) for $($P.ComputerName) on $([DateTime]::UtcNow.ToString('s'))Z"
W "# Managed file: re-run install.ps1 (or scripts\New-TelegrafConfig.ps1) after hardware changes instead of editing it."
W "# Reference for every plugin option: telegraf.exe config > telegraf.conf.sample"
W
W '[agent]'
W "  interval = $(TomlStr $Interval)"
W '  round_interval = true'
W '  metric_batch_size = 5000'
W "  # ~$([int]$rate) metrics/s expected on this PC: $effLimit buffered metrics cover ~$coverMin min of InfluxDB/network outage."
W "  metric_buffer_limit = $effLimit"
if ($DiskBuffer) {
    W '  # Disk-backed buffer: metrics waiting for InfluxDB survive a Telegraf restart or reboot (not a sudden power loss mid-write).'
    W '  buffer_strategy = "disk"'
    W "  buffer_directory = $(TomlStr (Join-Path $DataDir 'buffer'))"
}
W '  collection_jitter = "0s"'
W "  flush_interval = $(TomlStr $Interval)"
W '  flush_jitter = "0s"'
W '  precision = "0s"'
W "  logfile = $(TomlStr $logFile)"
W '  logfile_rotation_max_size = "10MB"'
W '  logfile_rotation_max_archives = 3'
if ($HostName) { W '  # The name chosen in setup for this PC''s data; Windows'' own name does not change.' }
W "  hostname = $(TomlStr $HostName)"
W '  omit_hostname = false'
W '  skip_processors_after_aggregators = true'
W
W '###############################################################################'
W '#                                  OUTPUT                                     #'
W '###############################################################################'
if ($InfluxVersion -eq 1) {
    W '# InfluxDB 1.x'
    W '[[outputs.influxdb]]'
    W "  urls = [$(TomlStr $InfluxUrl)]"
    W "  database = $(TomlStr $Database)"
    W '  skip_database_creation = true'
    W "  username = $(TomlStr $Username)"
    W '  password = "${INFLUX_PASSWORD}"   # install.ps1 puts the real password in the installed copy only'
    W '  timeout = "5s"'
} else {
    W "# InfluxDB $InfluxVersion.x$(if ($InfluxVersion -eq 3) { ': the bucket is the database name, organization is ignored' })"
    W '[[outputs.influxdb_v2]]'
    W "  urls = [$(TomlStr $InfluxUrl)]"
    W '  token = "${INFLUX_TOKEN}"   # install.ps1 puts the real token in the installed copy only'
    W "  organization = $(TomlStr $Organization)"
    W "  bucket = $(TomlStr $Database)"
    W '  timeout = "5s"'
}
if ($CaCertificate) { W "  tls_ca = $(TomlStr $CaCertificate)   # private CA; certificate validation stays on" }
W
if ($StatusFile) {
    W '# Collector health for the tray (docs/tray-design.md): Telegraf''s own counters only, in a file'
    W '# every user can read. Explicit allow-lists: no host name, versions, global tags or other fields.'
    if ($SensorSource) { W '# With the 2.0 collector also its health line (wtf_collector_health): counts, a duration and a state word, no reading.' }
    W '# Small and bounded: about 100 bytes/s, rotated at 256 KB with one older file kept.'
    W '[[outputs.file]]'
    W "  files = [$(TomlStr $StatusFile)]"
    $own = { param($names, $collector) '[' + ((@($names) + @(if ($SensorSource) { $collector }) | ForEach-Object { TomlStr $_ }) -join ', ') + ']' }
    W "  namepass = $(& $own @('internal_agent', 'internal_gather', 'internal_write') @('wtf_collector_health'))"
    W "  fieldinclude = $(& $own @('metrics_gathered', 'metrics_written', 'metrics_dropped', 'buffer_size', 'buffer_limit', 'errors', 'write_errors', 'gather_errors') @('readings', 'written', 'poll_ms', 'state'))"
    W "  taginclude = $(& $own @('output', 'input', 'alias', 'wtf_collector') @('source'))"
    W '  data_format = "json"'
    W '  rotation_max_size = "256KB"'
    W '  rotation_max_archives = 1'
    W
}

$gpuWithPcie = @($P.Readings | Where-Object { $_.Sensor -match '^d?GPU \[#\d+\]: ' -and $_.Reading -eq 'Recovery Count' })
if ($gpuWithPcie.Count -and $SensorSource) {
    # Not generated in 2.0 collector mode: the classifier reads the 1.x "hwinfo" measurement and its
    # readingName tags; collector data is wtf_sensor with the 2.0 tag set (docs/data-model.md). The
    # 2.0 dashboards phase re-implements it for wtf_sensor (docs/roadmap.md, phase 3).
    W '# GPU PCIe link-recovery classifier: skipped in 2.0 collector mode (the 1.x pcie_health.star reads'
    W '# the hwinfo measurement); returns with the 2.0 dashboards (docs/roadmap.md, phase 3).'
    W
} elseif ($gpuWithPcie.Count) {
    $star = Get-Content (Join-Path $PSScriptRoot 'pcie_health.star') -Raw
    if ($star.Contains("'''")) { throw "pcie_health.star must not contain ''' (it is embedded in a TOML literal string)." }
    W '###############################################################################'
    W '#                                PROCESSORS                                   #'
    W '###############################################################################'
    W '# GPU PCIe link-recovery classifier (scripts\pcie_health.star): emits a gpu_pcie_health'
    W '# point whenever a GPU''s HWiNFO "Recovery Count" increases. See that file for the categories.'
    W '[[processors.starlark]]'
    W '  namepass = ["hwinfo"]'
    W "  source = '''"
    W $star.TrimEnd()
    W "'''"
    W '  [processors.starlark.constants]'
    W "    LOAD_THRESHOLD = $([double]$PcieLoadThreshold)"
    W "    WINDOW_NS = $([int64]([math]::Max(3 * (Seconds $HwinfoInterval), 3) * 1e9))"
    W '    MAX_GAP_NS = 120000000000'
    W '    MIN_LINK_SAMPLES = 30'
    W '  [processors.starlark.tagpass]'
    W '    readingName = ["Recovery Count", "GPU Core Load", "PCIe Link Speed"]'
    W
}
W '###############################################################################'
W '#                          COLLECTOR HEALTH (Telegraf)                        #'
W '###############################################################################'
W '# Telegraf''s own counters: gathered/written/dropped metrics, buffer fill, write and'
W '# gather errors (per output / per input). Feeds the dashboard''s collector-health row.'
W '[[inputs.internal]]'
W '  collect_memstats = false'
W '  namepass = ["internal_agent", "internal_write", "internal_gather"]'
W '  # Marks this collector''s own statistics: install verification and the health alerts can tell'
W '  # them from another Telegraf on the same PC. Constant, so it adds no series over time.'
W '  [inputs.internal.tags]'
W '    wtf_collector = "wintelefluxana"'
W
W '###############################################################################'
W '#                            DEFAULT SYSTEM INPUTS                            #'
W '###############################################################################'
W '[[inputs.cpu]]'
W '  percpu = true'
W '  totalcpu = true'
W '  collect_cpu_time = false'
W '  report_active = false'
W
W '[[inputs.disk]]'
W '  ignore_fs = ["tmpfs", "devtmpfs", "devfs", "iso9660", "overlay", "aufs", "squashfs"]'
W
W '[[inputs.diskio]]'
W '[[inputs.mem]]'
W '[[inputs.swap]]'
W '[[inputs.system]]'
W '[[inputs.net]]'
W
W '###############################################################################'
W '#                       WINDOWS PERFORMANCE COUNTERS                          #'
W '###############################################################################'
W '# Counter names are English. Telegraf adds counters by their English names, which Windows'
W '# also accepts on localized installs; this has not been tested on a non-English Windows.'
W '[[inputs.win_perf_counters]]'
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_cpu"'
W '    ObjectName = "Processor"'
W '    Instances = ["*"]'
W '    Counters = ["% Idle Time", "% Interrupt Time", "% Privileged Time", "% User Time", "% Processor Time", "% DPC Time"]'
W '    IncludeTotal = true'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_disk"'
W '    ObjectName = "LogicalDisk"'
W '    Instances = ["*"]'
W '    Counters = ["% Idle Time", "% Disk Time", "% Disk Read Time", "% Disk Write Time", "% Free Space", "Current Disk Queue Length", "Free Megabytes"]'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_diskio"'
W '    ObjectName = "PhysicalDisk"'
W '    Instances = ["*"]'
W '    Counters = ["Disk Read Bytes/sec", "Disk Write Bytes/sec", "Current Disk Queue Length", "Disk Reads/sec", "Disk Writes/sec", "% Disk Time"]'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_net"'
W '    ObjectName = "Network Interface"'
W '    Instances = ["*"]'
W '    Counters = ["Bytes Received/sec", "Bytes Sent/sec", "Packets Received/sec", "Packets Sent/sec", "Packets Received Discarded", "Packets Outbound Discarded", "Packets Received Errors", "Packets Outbound Errors", "Current Bandwidth"]'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_system"'
W '    ObjectName = "System"'
W '    Instances = ["------"]'
W '    Counters = ["Context Switches/sec", "System Calls/sec", "Processor Queue Length", "System Up Time"]'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_mem"'
W '    ObjectName = "Memory"'
W '    Instances = ["------"]'
W '    Counters = ["Available Bytes", "Cache Faults/sec", "Page Faults/sec", "Pages/sec", "Pool Nonpaged Bytes", "Pool Paged Bytes", "Committed Bytes", "Commit Limit"]'
W
W '  [[inputs.win_perf_counters.object]]'
W '    Measurement = "win_swap"'
W '    ObjectName = "Paging File"'
W '    Instances = ["_Total"]'
W '    Counters = ["% Usage"]'
W
if ($Services -and $Services.Count) {
    W '###############################################################################'
    W '#                              WINDOWS SERVICES                               #'
    W '###############################################################################'
    W '[[inputs.win_services]]'
    W "  service_names = [$((($Services | ForEach-Object { TomlStr $_ }) -join ', '))]"
    W
}
if (-not $SkipEventLog) {
    W '###############################################################################'
    W '#                            WINDOWS EVENT LOG                                #'
    W '###############################################################################'
    W '# Event-driven subscription (no polling): System/Application errors and criticals,'
    W '# warnings from GPU drivers, Display (TDR), WHEA and Kernel-Power, and the boot /'
    W '# shutdown / restart-request events used to tell clean reboots from crashes.'
    W '# Typically a handful of events per day.'
    W '[[inputs.win_eventlog]]'
    W '  locale = 1033'
    W "  xpath_query = '''"
    foreach ($line in ((Get-EventLogQueryXml -Indent '  ') -split "`n")) { W $line }      # shared with Sync-EventLog.ps1
    W "  '''"
    W '  from_beginning = false'
    W '  only_first_line_of_message = true'
    W '  timestamp_from_event = true'
    W '  event_tags = ["Source", "EventID", "Level", "LevelText", "Channel"]'
    W '  event_fields = ["Message", "ProcessName", "Data_*"]'
    W
    # The live input only sees events while Telegraf runs. This sends the ones logged in between
    # (at boot before the service started, or while it was stopped), with the same tags and time.
    $sync = @('powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $InstallDir 'Sync-EventLog.ps1'),
        '-StatePath', (Join-Path $DataDir 'eventlog-state.json'))
    W '# Events logged while Telegraf was not running (boot, service stopped): sent once it runs.'
    W '[[inputs.exec]]'
    W '  alias = "eventlog-backfill"'
    W "  commands = [[$(($sync | ForEach-Object { TomlStr $_ }) -join ', ')]]"
    W '  interval = "2m"'
    W '  timeout = "1m"'
    W '  data_format = "influx"'
    W
}
if ($P.Gpu.NvidiaSmi) {
    W '###############################################################################'
    W '#                                  NVIDIA                                     #'
    W '###############################################################################'
    W '[[inputs.nvidia_smi]]'
    W "  bin_path = $(TomlStr (Join-Path $env:SystemRoot 'System32\nvidia-smi.exe'))"
    W '  # Without nvidia-smi (GPU swapped, driver removed, profile from another PC) this input would'
    W '  # stop the whole agent from starting; with "ignore" only this input is dropped (logged).'
    W '  startup_error_behavior = "ignore"'
    W '  timeout = "5s"'
    W
}
if (-not $SensorSource) {
    W '###############################################################################'
    W '#              HWiNFO64 (zachstence/hwinfo-telegraf-plugin v1.2.0)            #'
    W '###############################################################################'
    W '# Emits the "hwinfo" measurement from HWiNFO64 shared memory. HWiNFO must be'
    W '# running with Shared Memory Support enabled. Telegraf starts this once and'
    W '# restarts it if it exits. The plugin sends every reading each poll_interval,'
    W '# independently of [agent] interval; HWiNFO''s own polling period (Settings >'
    W '# Scan interval, default 2000 ms) limits how often the values actually change.'
}
if ($StatusFile) {
    $cmd = @('powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $InstallDir 'Get-CollectionEvent.ps1'),
        '-StatePath', (Join-Path (Split-Path -Parent $StatusFile) 'collection.json'))
    W ''
    W '# Tray: a dashboard marker for each pause (Set-Collection.ps1), once collection runs again.'
    W '[[inputs.exec]]'
    W '  alias = "pause-marker"'
    W "  commands = [[$(($cmd | ForEach-Object { TomlStr $_ }) -join ', ')]]"
    W '  interval = "1m"'
    W '  timeout = "30s"'
    W '  data_format = "influx"'
}
if ($PcRegistration) {
    W ''
    W '# Which PC this name belongs to (wtf_pc), so that setup finds it again after a reinstall. Read every 10 minutes, and sent'
    W '# when Telegraf starts, when it changed, and once a day, so that it does not expire with the data.'
    W '[[inputs.file]]'
    W '  alias = "pc-registration"'
    W "  files = [$(TomlStr $PcRegistration)]"
    W '  interval = "10m"'
    W '  data_format = "influx"'
    W '[[processors.dedup]]'
    W '  namepass = ["wtf_pc", "wtf_pc_key"]'
    W '  dedup_interval = "24h"'
}
if (-not $NoConfigWatch) {
    # Array form (Telegraf 1.39+): each argument passed as is, no shell-style splitting.
    $cmd = @('powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $InstallDir 'Watch-ConfigChanges.ps1'),
        '-LineProtocol', '-StatePath', (Join-Path $DataDir 'config-state.json'), '-TelegrafExe', (Join-Path $InstallDir 'telegraf.exe'))
    W ''
    W '# Configuration change markers: GPU driver, BIOS, Windows build, GPU power limit, memory, power plan, updates, programs...'
    W '# Prints a wtf_annotation point for every change since the previous run (first run = baseline only).'
    W '[[inputs.exec]]'
    W '  alias = "config-watch"'
    W "  commands = [[$(($cmd | ForEach-Object { TomlStr $_ }) -join ', ')]]"
    W '  interval = "10m"'
    W '  timeout = "2m"'
    W '  data_format = "influx"'
}
$cmd = @('powershell.exe', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $InstallDir 'Get-DowntimeEvent.ps1'),
    '-StatePath', (Join-Path $DataDir 'downtime-state.json'))
W ''
W '# Downtime spans: the time this PC was off or asleep, drawn as a region on the dashboards (wtf_downtime).'
W '[[inputs.exec]]'
W '  alias = "downtime"'
W "  commands = [[$(($cmd | ForEach-Object { TomlStr $_ }) -join ', ')]]"
W '  interval = "1m"'
W '  timeout = "30s"'
W '  data_format = "influx"'
W ''
if ($SensorSource) {
    W '###############################################################################'
    W "#            2.0 collector (Wtf.Collector, sensor source: $SensorSource)"
    W '###############################################################################'
    W '# Reads this PC''s sensors with the 2.0 collector (docs/data-model.md) instead of the 1.x'
    W '# HWiNFO plugin. Telegraf starts it once, signals one gather per [agent] interval by'
    W '# writing a newline to its standard input (signal = "STDIN"), and restarts it if it exits.'
    W '# Each gather writes wtf_sensor points (identity in the tags) and one wtf_collector_health'
    W '# point; --profile-out keeps the PC''s 2.0 hardware profile up to date automatically.'
    W '# --choices names the sensors not to collect (no file: all are collected); read when it starts.'
    W '[[inputs.execd]]'
    W '  alias = "wtf"             # names it in internal_gather; wtf_collector_health is the health signal'
    # Always, also with no file yet: choices made later need no new config, only a restart of the collector.
    $choices = Join-Path $DataDir 'sensor-choices.json'
    if ($PresentMonExe) { W '# --presentmon: it runs Intel PresentMon for the games'' readings (FPS, frame times), which LibreHardwareMonitor has not.' }
    $games = if ($PresentMonExe) { ", ""--presentmon"", $(TomlStr $PresentMonExe)" } else { '' }
    W "  command = [$(TomlStr $CollectorExe), ""run"", ""--source"", $(TomlStr $SensorSource), ""--profile-out"", $(TomlStr $CollectorProfileOut), ""--choices"", $(TomlStr $choices)$games]"
    W '  signal = "STDIN"'
    W '  restart_delay = "10s"'
    W '  data_format = "influx"'
} else {
    W '[[inputs.execd]]'
    W '  alias = "hwinfo"          # names it in internal_gather (the "HWiNFO data stopped" alert)'
    W "  command = [$(TomlStr $pluginExe), ""-poll_interval"", $(TomlStr $HwinfoInterval)]"
    W '  signal = "none"'
    W '  restart_delay = "10s"'
    W '  data_format = "influx"'
    W '  # Every HWiNFO sensor is sent, including add-on devices such as a Thermal Grizzly'
    W '  # WireView Pro II: nothing to configure here when you add one.'
}

Write-Utf8File -Path $OutFile -Content $sb.ToString()
Write-Host "Telegraf config written to $OutFile (buffer $effLimit metrics = ~$coverMin min of outage at ~$([int]$rate) metrics/s)"
