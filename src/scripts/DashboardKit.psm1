# Building blocks for wintelefluxana's generated Grafana dashboards (classic JSON model, Grafana 10+):
# queries that are dropped when no profiled machine has the readings they need, panel helpers,
# the flow layout and the dashboard envelope. Used by New-Dashboard.ps1 and New-BenchmarkDashboard.ps1.

$script:Ctx = @{ Readings = @(); NoPrune = $false; DsRef = [ordered]@{ type = 'influxdb'; uid = '${ds}' }; TF = '$timeFilter'; GB = 'GROUP BY time($__interval), "readingName" fill(null)'
    GapMs = 120000 }
$script:Panels = [ordered]@{}

function Initialize-DashboardKit {
    <# -IntervalSeconds: the collection intervals of the data drawn (Telegraf's, HWiNFO's); they set where graph lines break. #>
    param([object[]]$Readings = @(), [switch]$NoPrune, [string]$TimeFilter = '$timeFilter AND "host" =~ /^$host$/', [double[]]$IntervalSeconds = @())
    $script:Ctx.Readings = @($Readings); $script:Ctx.NoPrune = [bool]$NoPrune; $script:Ctx.TF = $TimeFilter
    $script:Ctx.GapMs = Get-GraphGapMs -IntervalSeconds $IntervalSeconds
    $script:Panels = [ordered]@{}
}
function ConvertTo-IntervalSecond([string]$Interval) {
    <# A Telegraf-style interval ('500ms', '10s', '2m') in seconds. #>
    if ($Interval -match '^(\d+)ms$') { [double]$Matches[1] / 1000 } elseif ($Interval -match '^(\d+)s$') { [double]$Matches[1] }
    elseif ($Interval -match '^(\d+)m$') { 60 * [double]$Matches[1] } else { throw "Not an interval: '$Interval'" }
}
function Get-GraphGapMs {
    <#
    Where a graph line breaks: a stretch with no data longer than this (milliseconds) is drawn as a gap, a
    shorter one is bridged. Queries group by time with fill(null), so an interval without a sample is a null;
    Grafana bridges nulls only when the points on either side are closer than this (spanNulls as a number).
    Three collection intervals (a missed sample or two, or sampling slower than the zoom), and at least 2
    minutes. A PC off or asleep, paused collection, a stopped collector or an outage leaves a gap longer
    than that, so the line breaks there instead of implying values nobody measured. Zoomed out, where an
    interval is longer than this, adjacent points are still joined: only an interval with no sample breaks.
    #>
    param([double[]]$IntervalSeconds = @())
    $slowest = [double](@($IntervalSeconds) + @(0) | Measure-Object -Maximum).Maximum
    [long]([math]::Max(120, 3 * $slowest) * 1000)
}
function Get-DashboardPanels { $script:Panels }
function Get-DsRef { $script:Ctx.DsRef }

# ------------------------------------------------------------------ sensor selectors and pruning
function New-Selector {
    <# Rx: matched against profile sensor names (pruning). Influx: the InfluxQL filter used in queries. #>
    param([string]$Rx, [string]$Influx, [switch]$Force)
    if (-not $Influx) { $Influx = '"sensorName" =~ /' + $Rx + '/' }
    @{ Influx = $Influx; Rx = $Rx; Force = [bool]$Force }
}
function Test-HasReading($sel, [string]$readingRx, [string]$field) {
    if ($script:Ctx.NoPrune) { return $true }
    if (-not $sel) { return $false }
    if ($sel.Force) { return $true }
    [bool]($script:Ctx.Readings | Where-Object { $_.Sensor -match $sel.Rx -and $_.Reading -match $readingRx -and (-not $field -or $_.Field -eq $field) } | Select-Object -First 1)
}

# ------------------------------------------------------------------ queries
function Q([string]$query, [string]$alias = '', [bool]$need = $true, [string]$fmt = 'time_series') {
    <# A query object; .Need = $false drops it (and the panel when no query is left). #>
    $t = [ordered]@{ datasource = $script:Ctx.DsRef; refId = 'A' }
    if ($alias) { $t.alias = $alias }
    $t.query = $query; $t.rawQuery = $true; $t.resultFormat = $fmt
    [pscustomobject]@{ Target = $t; Need = $need }
}
function HQ([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias = '$tag_readingName') {
    <# Time series of agg(field) for a sensor selector + reading regex, one series per reading. #>
    if (-not $sel) { return Q '' '' $false }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $($script:Ctx.TF) AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/ $($script:Ctx.GB)") $alias (Test-HasReading $sel $rnRegex $field)
}
function HV([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias) {
    <# One aggregated value over the whole range (stat / gauge / bar gauge). #>
    if (-not $sel) { return Q '' '' $false }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $($script:Ctx.TF) AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/") $alias (Test-HasReading $sel $rnRegex $field)
}

# ------------------------------------------------------------------ field config pieces
function Th([string]$s) {
    $steps = @()
    foreach ($p in $s.Split(',')) { $c, $v = $p.Split(':'); $steps += [ordered]@{ color = $c; value = $(if ([double]$v -eq 0 -and $steps.Count -eq 0) { $null } else { [double]$v }) } }
    [ordered]@{ mode = 'absolute'; steps = $steps }
}
function Ov([string]$matcher, [string]$opt, [hashtable]$props) {
    $pl = @(); foreach ($k in $props.Keys) { $pl += [ordered]@{ id = $k; value = $props[$k] } }
    [ordered]@{ matcher = [ordered]@{ id = $matcher; options = $opt }; properties = $pl }
}
function TSCustom([string]$draw = 'line', [int]$fill = 10, [string]$stack = 'none', [object]$span = $script:Ctx.GapMs, [string]$points = 'never') {
    [ordered]@{ axisBorderShow = $false; axisCenteredZero = $false; axisColorMode = 'text'; axisLabel = ''; axisPlacement = 'auto'
        barAlignment = 0; drawStyle = $draw; fillOpacity = $fill; gradientMode = 'none'
        hideFrom = [ordered]@{ legend = $false; tooltip = $false; viz = $false }; insertNulls = $false; lineInterpolation = 'linear'
        lineWidth = 2; pointSize = 4; scaleDistribution = [ordered]@{ type = 'linear' }; showPoints = $points
        spanNulls = $span; stacking = [ordered]@{ group = 'A'; mode = $stack }; thresholdsStyle = [ordered]@{ mode = 'off' } }
}
function Reduce([string]$calc, [string]$fields = '') { [ordered]@{ values = $false; calcs = @($calc); fields = $fields } }
function ValueMap([hashtable]$values) {
    <# @{ '0' = @('OK','green') } -> a Grafana value mapping #>
    $o = [ordered]@{}; $i = 0
    foreach ($k in $values.Keys) { $o[$k] = [ordered]@{ text = $values[$k][0]; color = $values[$k][1]; index = $i++ } }
    [ordered]@{ type = 'value'; options = $o }
}
function RangeMap([double]$from, [double]$to, [string]$text, [string]$color, [int]$index = 0) {
    [ordered]@{ type = 'range'; options = [ordered]@{ from = $from; to = $to; result = [ordered]@{ text = $text; color = $color; index = $index } } }
}
function NullMap([string]$text, [string]$color, [int]$index = 0) {
    [ordered]@{ type = 'special'; options = [ordered]@{ match = 'null+nan'; result = [ordered]@{ text = $text; color = $color; index = $index } } }
}

# ------------------------------------------------------------------ panels
function Add-Panel([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$type, $options, $defaults, [object[]]$overrides = @()) {
    $kept = @($queries | Where-Object { $_.Need })
    if ($kept.Count -eq 0) { Write-Verbose "skip panel $id '$title' (no matching readings)"; return }
    if ($script:Panels.Contains("p$id")) { throw "Duplicate panel id $id" }
    $i = 0; $targets = @(); foreach ($q in $kept) { $q.Target.refId = [string][char](65 + $i); $i++; $targets += $q.Target }
    $script:Panels["p$id"] = [ordered]@{ id = $id; type = $type; title = $title; description = $desc; datasource = $script:Ctx.DsRef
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
function StatP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, [string]$th, [string]$calc = 'lastNotNull', [string]$noValue = '0', [object[]]$overrides = @(), [string]$textMode = 'auto', [object[]]$mappings = @(), [string]$fields = '') {
    $d = [ordered]@{ unit = $unit; noValue = $noValue; thresholds = Th $th; color = [ordered]@{ mode = 'thresholds' }; mappings = @($mappings) }
    $opt = [ordered]@{ reduceOptions = Reduce $calc $fields; orientation = 'auto'; textMode = $textMode; wideLayout = $true; colorMode = 'value'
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
function StateP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$onText = 'LIMIT', [switch]$AnyNonZeroBad) {
    <# State timeline: 0 = OK (green), 1 = active (red), 2 = "normal, always on" (blue). Gaps stay empty (no data is not OK). #>
    $map = @(
        [ordered]@{ type = 'value'; options = [ordered]@{ '0' = [ordered]@{ text = 'OK'; color = 'green'; index = 0 } } },
        (RangeMap 0.5 1.5 $onText 'red' 1),
        (RangeMap 1.5 1000000 'normal (always on)' 'blue' 2))
    if ($AnyNonZeroBad) { $map = @($map[0], (RangeMap 0.5 1000000000 $onText 'red' 1)) }
    $d = [ordered]@{ thresholds = Th 'green:0,red:0.5,blue:1.5'; color = [ordered]@{ mode = 'thresholds' }; mappings = $map
        custom = [ordered]@{ lineWidth = 0; fillOpacity = 80; hideFrom = [ordered]@{ legend = $false; tooltip = $false; viz = $false } } }
    $opt = [ordered]@{ mergeValues = $true; showValue = 'never'; alignValue = 'left'; rowHeight = 0.8
        legend = [ordered]@{ showLegend = $false; displayMode = 'list'; placement = 'bottom' }; tooltip = [ordered]@{ mode = 'single'; sort = 'none' } }
    Add-Panel $id $title $desc $queries 'state-timeline' $opt $d
}
function TableP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [object[]]$overrides = @(), [object[]]$transformations = @()) {
    Add-Panel $id $title $desc $queries 'table' ([ordered]@{ showHeader = $true; cellHeight = 'sm'; footer = [ordered]@{ show = $false } }) `
        ([ordered]@{ custom = [ordered]@{ align = 'auto'; cellOptions = [ordered]@{ type = 'auto' }; inspect = $true } }) $overrides
    if ($transformations.Count -and $script:Panels.Contains("p$id")) { $script:Panels["p$id"].transformations = $transformations }
}
function TextP([int]$id, [string]$title, [string]$markdown) {
    $script:Panels["p$id"] = [ordered]@{ id = $id; type = 'text'; title = $title; options = [ordered]@{ mode = 'markdown'; content = $markdown } }
}

# ------------------------------------------------------------------ layout + envelope
function New-DashboardLayout {
    <#
    Rows of lines of @(panelId, relativeWidth, height). Lines are stretched to 24 columns; panels that
    were dropped are skipped, and empty rows disappear. Returns the flat Grafana panel list.
    #>
    param([Parameter(Mandatory)][object[]]$Layout, [int]$RowIdStart = 900)
    $out = @(); $y = 0; $rowId = $RowIdStart
    foreach ($row in $Layout) {
        $lines = @()
        foreach ($line in $row.Lines) {
            $present = @($line | Where-Object { $script:Panels.Contains("p$($_[0])") })
            if ($present.Count) { $lines += , $present }
        }
        if (-not $lines.Count) { continue }
        $out += [ordered]@{ id = ++$rowId; type = 'row'; title = $row.Title; collapsed = [bool]$row.Collapsed; panels = @(); gridPos = [ordered]@{ h = 1; w = 24; x = 0; y = $y } }
        $y++; $rowEnd = $y
        $rowPanels = @()
        foreach ($line in $lines) {
            $total = ($line | ForEach-Object { $_[1] } | Measure-Object -Sum).Sum
            $x = 0; $h = 0; $i = 0
            foreach ($it in $line) {
                $i++
                $w = if ($i -eq $line.Count) { 24 - $x } else { [int][math]::Floor($it[1] * 24 / $total) }
                $p = $script:Panels["p$($it[0])"]
                $p.gridPos = [ordered]@{ h = $it[2]; w = $w; x = $x; y = $y }
                $rowPanels += $p; $x += $w; $h = [math]::Max($h, $it[2])
            }
            $y += $h
        }
        # A collapsed row takes one line; its panels keep the positions they open at.
        if ($row.Collapsed) { $out[-1].panels = $rowPanels; $y = $rowEnd } else { $out += $rowPanels }
    }
    $out
}

function New-DashboardModel {
    param([Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Uid, [string]$Description, [object[]]$Panels, [object[]]$Variables,
          [object[]]$Annotations = @(), [string[]]$Tags = @('wintelefluxana'), [string]$From = 'now-3h', [string]$Refresh = '10s', [object[]]$Links = @())
    [ordered]@{
        annotations = [ordered]@{ list = @(
                [ordered]@{ builtIn = 1; datasource = [ordered]@{ type = 'grafana'; uid = '-- Grafana --' }; enable = $true; hide = $true
                    iconColor = 'rgba(0, 211, 255, 1)'; name = 'Annotations & Alerts'; type = 'dashboard' }) + @($Annotations) }
        description = $Description
        editable = $true; fiscalYearStartMonth = 0; graphTooltip = 1; links = @($Links); liveNow = $false
        panels = @($Panels)
        refresh = $Refresh; schemaVersion = 39; tags = @($Tags)
        templating = [ordered]@{ list = @($Variables) }
        time = [ordered]@{ from = $From; to = 'now' }
        timepicker = [ordered]@{ refresh_intervals = @('5s', '10s', '30s', '1m', '5m', '15m', '30m', '1h') }
        timezone = 'browser'; title = $Title; uid = $Uid; version = 1
    }
}

function New-DatasourceVariable([string]$Default = 'PC Metrics') {
    [ordered]@{ name = 'ds'; label = 'InfluxDB'; type = 'datasource'; query = 'influxdb'
        current = $(if ($Default) { [ordered]@{ selected = $true; text = $Default; value = $Default } } else { [ordered]@{} }); hide = 0; refresh = 1; regex = ''; options = @() }
}
function New-QueryVariable([string]$Name, [string]$Label, [string]$Query, [string]$Regex = '', [switch]$Multi, [switch]$IncludeAll, [int]$Sort = 1, [int]$Refresh = 1) {
    [ordered]@{ name = $Name; label = $Label; type = 'query'; datasource = $script:Ctx.DsRef; definition = $Query; query = $Query
        current = [ordered]@{}; hide = 0; includeAll = [bool]$IncludeAll; multi = [bool]$Multi; refresh = $Refresh; regex = $Regex; sort = $Sort; options = @() }
}

function New-ConstantVariable([string]$Name, [string]$Value) {
    <# A hidden variable with one fixed value: the queries keep using $Name, nobody can pick another. #>
    [ordered]@{ name = $Name; type = 'constant'; query = $Value; hide = 2; skipUrlSync = $true
        current = [ordered]@{ selected = $true; text = $Value; value = $Value }; options = @([ordered]@{ selected = $true; text = $Value; value = $Value }) }
}

# Per-PC dashboards and the All PCs overview find each other by this tag (Grafana builds the links, so they work
# behind a proxy that serves Grafana under a path, such as the Home Assistant add-on).
$script:PcTag = 'wintelefluxana-pcs'
function Get-PcDashboardTag { $script:PcTag }
function Get-PcDashboardUid([Parameter(Mandatory)][string]$HostName) {
    # One dashboard per PC (several PCs share a Grafana); Grafana uids are at most 40 characters.
    $h = ($HostName.ToLowerInvariant() -replace '[^a-z0-9-]', '-')
    'wintelefluxana-pc-' + $h.Substring(0, [Math]::Min(22, $h.Length))
}
function New-PcDashboardLink {
    [ordered]@{ title = 'All PCs'; type = 'dashboards'; tags = @($script:PcTag); asDropdown = $true; includeVars = $false; keepTime = $true
        targetBlank = $false; icon = 'external link'; tooltip = 'The All PCs overview and the dashboard of every PC'; url = '' }
}

Export-ModuleMember -Function ConvertTo-IntervalSecond, Get-GraphGapMs, New-ConstantVariable, Get-PcDashboardTag, Get-PcDashboardUid, New-PcDashboardLink, Initialize-DashboardKit, Get-DashboardPanels, Get-DsRef, New-Selector, Test-HasReading, Q, HQ, HV, Th, Ov, TSCustom, Reduce,
    ValueMap, RangeMap, NullMap, Add-Panel, TS, StatP, GaugeP, BarP, StateP, TableP, TextP, New-DashboardLayout, New-DashboardModel, New-DatasourceVariable, New-QueryVariable
