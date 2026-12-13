<#
.SYNOPSIS
Generates the "All PCs" overview dashboard: every PC that reports to the database side by side, with
links to each PC's own dashboard (classic JSON model, Grafana 10+).

.DESCRIPTION
With a shared Grafana, install.ps1 sends each PC its own dashboard (New-Dashboard.ps1 -HostName),
built from that PC's hardware. This overview is shared by all of them: it shows only what every PC
has (when each last sent data, CPU and GPU temperature, load and power, game FPS, crash and fault
events), one line per PC, so it needs no hardware profile and never loses a panel when another PC
installs. Its menu and the list at the top open each PC's dashboard (Grafana finds them by the tag
the per-PC dashboards carry, so the links work behind a proxy too).

.EXAMPLE
.\New-OverviewDashboard.ps1 -OutFile ..\output\overview.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutFile,
    [string]$Title = 'wintelefluxana: All PCs',
    [string]$Uid = 'wintelefluxana-overview',
    [string]$Datasource = 'PC Metrics',
    [double[]]$IntervalSeconds = @(10, 1)   # this install's Telegraf and HWiNFO intervals: where graph lines break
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
function PerPc([string]$agg, [string]$field, [string]$sensor, [string]$readings) {
    Q "SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $TF AND $sensor AND ""readingName"" =~ /$readings/ $BYHOST" '$tag_host'
}

$tag = Get-PcDashboardTag
$script:list = [ordered]@{ id = 1; type = 'dashlist'; title = 'Dashboard of each PC'
    description = 'Each PC''s own dashboard, made by its install from its hardware. A PC that is not listed has not sent its dashboard to this Grafana (install.ps1 -Upgrade -GrafanaUrl ..., or import its output\dashboard.json).'
    options = [ordered]@{ showStarred = $false; showRecentlyViewed = $false; showSearch = $true; showHeadings = $false; maxItems = 50; query = ''; tags = @($tag); keepTime = $true; includeVars = $false } }
TableP 2 'Last data from each PC (30 days)' 'When each PC last sent sensor data. A PC missing here sent nothing in 30 days.' @(
    Q "SELECT last(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 30d GROUP BY ""host""" '' $true 'table'
) @() @([ordered]@{ id = 'organize'; options = [ordered]@{ excludeByName = [ordered]@{ last = $true }; indexByName = [ordered]@{ host = 0; Time = 1 }; renameByName = [ordered]@{ host = 'PC'; Time = 'Last data' } } })
StatP 3 'Collecting now (last 3 min)' 'OK = sensor data from that PC arrived in the last 3 minutes. Only PCs that sent something recently are shown; the table beside it lists the others.' @(
    Q "SELECT count(""temp"") FROM ""hwinfo"" WHERE $HOSTF AND time > now() - 3m GROUP BY ""host""" '$tag_host'
) 'none' 'red:0,green:1' 'lastNotNull' 'NO DATA' @() 'value_and_name' $FRESH_MAP
TS 10 'CPU temperature' 'Per PC: Tctl/Tdie on AMD, Package on Intel (peak per interval).' @(PerPc 'max' 'temp' $CPU0 '^CPU \(Tctl\/Tdie\)$|^CPU Package$') 'celsius'
TS 11 'GPU temperature' 'Per PC, its first GPU: core temperature (peak per interval).' @(PerPc 'max' 'temp' $GPU0 '^GPU Temperature$') 'celsius'
TS 12 'CPU load' 'Per PC: total CPU usage (Windows).' @(
    Q "SELECT mean(""Percent_Processor_Time"") FROM ""win_cpu"" WHERE $TF AND ""instance"" = '_Total' $BYHOST" '$tag_host'
) 'percent' 0 100
TS 13 'GPU load' 'Per PC, its first GPU: core load.' @(PerPc 'max' 'usage' $GPU0 '^GPU Core Load$|^GPU Utilization$') 'percent' 0 100
TS 14 'GPU power' 'Per PC, its first GPU: board power (peak per interval).' @(PerPc 'max' 'power' $GPU0 '^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$') 'watt' 0
TS 15 'CPU power' 'Per PC: package power (PPT on AMD; peak per interval).' @(PerPc 'max' 'power' $CPU0 '^CPU PPT$|^CPU Package Power$') 'watt' 0
TS 16 'Game FPS (sampled)' 'Per PC: the frame rate HWiNFO''s PresentMon reports for games (desktop apps excluded). Gaps = no game running.' @(
    Q "SELECT mean(""other"") FROM ""hwinfo"" WHERE $TF AND $GAME AND ""readingName"" = 'Framerate Presented (avg)' $BYHOST" '$tag_host'
) 'none' 0
TableP 17 'Crash and fault events (range)' 'Per PC: GPU driver faults, hardware errors (WHEA), app crashes and hangs, unexpected restarts in the selected range. Open the PC''s dashboard for which ones and when.' @(
    Q "SELECT count(""Message"") AS ""events"" FROM ""win_eventlog"" WHERE $TF AND ""Source"" =~ $CRASHSRC GROUP BY ""host""" '' $true 'table'
) @() @([ordered]@{ id = 'organize'; options = [ordered]@{ excludeByName = [ordered]@{ Time = $true }; renameByName = [ordered]@{ host = 'PC' } } })

$p = Get-DashboardPanels
$p['p1'] = $script:list
$panels = New-DashboardLayout @(
    @{ Title = 'PCs'; Lines = @(, @(@(1, 6, 8), @(2, 9, 8), @(3, 9, 8))) }
    @{ Title = 'Side by side (one line per PC)'; Lines = @(@(@(10, 1, 8), @(11, 1, 8)), @(@(12, 1, 8), @(13, 1, 8)), @(@(14, 1, 8), @(15, 1, 8)), @(@(16, 1, 8), @(17, 1, 8))) }
)
$hostVar = New-QueryVariable 'host' 'PCs' 'SHOW TAG VALUES FROM "hwinfo" WITH KEY = "host"' -Multi -IncludeAll
$hostVar.current = [ordered]@{ selected = $true; text = @('All'); value = @('$__all') }
$dash = New-DashboardModel -Title $Title -Uid $Uid -Panels $panels -Variables @((New-DatasourceVariable $Datasource), $hostVar) `
    -Tags @('wintelefluxana', $tag) -Links @(New-PcDashboardLink) -From 'now-24h' -Refresh '1m' `
    -Description 'Every PC that reports to this database, side by side (wintelefluxana). Each PC has its own dashboard for the details.'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent ([IO.Path]::GetFullPath($OutFile))) | Out-Null
[IO.File]::WriteAllText($OutFile, ($dash | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
Write-Host "Overview dashboard written to $OutFile ($(@($panels | Where-Object type -ne 'row').Count) panels)"
