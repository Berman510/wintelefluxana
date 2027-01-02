# Building blocks for wintelefluxana's generated Grafana dashboards (classic JSON model, Grafana 10+):
# queries that are dropped when no profiled machine has the readings they need, panel helpers,
# the flow layout and the dashboard envelope. Used by New-Dashboard.ps1 and New-BenchmarkDashboard.ps1.

$script:Ctx = @{ Readings = @(); NoPrune = $false; DsRef = [ordered]@{ type = 'influxdb'; uid = '${ds}' }; TF = '$timeFilter'; GB = 'GROUP BY time($__interval), "readingName" fill(null)'
    GapMs = 120000; Transition = $null }
$script:Panels = [ordered]@{}
$script:Records = [ordered]@{}
$script:HiddenPanels = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
. (Join-Path $PSScriptRoot 'ReadingSchema.ps1')      # $ReadingComponents, $ReadingUnits, Get-ReadingTagProblem

function Initialize-DashboardKit {
    <# -IntervalSeconds: the collection intervals of the data drawn (Telegraf's, HWiNFO's); they set where graph lines break. #>
    <# -Transition: the entries of a PC's transition map (docs/data-model.md): HQ and HV then read 1.x history and 2.0 data together. #>
    <# -HiddenPanel: keys (Get-PanelRecord) of panels to leave out, although there are readings for them. #>
    param([object[]]$Readings = @(), [switch]$NoPrune, [string]$TimeFilter = '$timeFilter AND "host" =~ /^$host$/', [double[]]$IntervalSeconds = @(),
          [object[]]$Transition, [string[]]$HiddenPanel = @())
    $script:Ctx.Readings = @($Readings); $script:Ctx.NoPrune = [bool]$NoPrune; $script:Ctx.TF = $TimeFilter
    $script:Ctx.Transition = if ($PSBoundParameters.ContainsKey('Transition')) { @($Transition) } else { $null }
    $script:Ctx.GapMs = Get-GraphGapMs -IntervalSeconds $IntervalSeconds
    $script:Panels = [ordered]@{}; $script:Records = [ordered]@{}
    $script:HiddenPanels.Clear(); foreach ($key in $HiddenPanel) { $null = $script:HiddenPanels.Add($key) }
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
function Get-PanelRecord {
    <#
    Every panel these PCs have readings for, by its place in the layout ("p<id>"), also the ones left out: Key (what a
    choice names it by, docs/sensor-choices.md), Title, Sensors (ids, empty for a panel of the Telegraf inputs) and
    State: 'shown', 'hidden' (by -HiddenPanel) or 'gone' (every sensor it is about is hidden).
    #>
    param()
    $script:Records
}
function Add-PanelRecord([int]$id, [string]$key, [string]$title, [string[]]$sensors, [bool]$any) {
    <# Notes the panel; its state. #>
    if (-not $key) { $key = "p$id" }
    $state = if ($script:HiddenPanels.Contains($key)) { 'hidden' } elseif ($any) { 'shown' } else { 'gone' }
    $script:Records["p$id"] = [pscustomobject]@{ Key = $key; Title = $title; Sensors = $sensors; State = $state }
    $state
}
function Test-PanelHidden([string]$Key) { $script:HiddenPanels.Contains($Key) }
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
    <#
    A query object; .Need = $false drops it (and the panel when no query is left). The rest is for choices
    (SensorQuery.psm1 sets it): .Sensors = the ids of the readings it is about, also hidden ones; .Cut = some of those
    are hidden; .Weak = not a reason to keep a panel that lost others: no value yet, or only a limit to compare with.
    #>
    $t = [ordered]@{ datasource = $script:Ctx.DsRef; refId = 'A' }
    if ($alias) { $t.alias = $alias }
    $t.query = $query; $t.rawQuery = $true; $t.resultFormat = $fmt
    [pscustomobject]@{ Target = $t; Need = $need; Sensors = @(); Cut = $false; Weak = $false }
}
function HQ([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias = '$tag_readingName') {
    <# Time series of agg(field) for a sensor selector + reading regex, one series per reading. #>
    if (-not $sel) { return Q '' '' $false }
    if ($null -ne $script:Ctx.Transition) {
        # One line per 1.x reading of the PC, named as in 1.x: its history and its 2.0 data in one query.
        $rows = @(Get-TransitionRow $sel $rnRegex $field)
        if (-not $rows.Count) { return Q '' '' $false }
        foreach ($r in $rows) {
            $name = $alias.Replace('$tag_readingName', $r.readingName).Replace('$tag_sensorName', $r.sensorName)
            New-TransitionQuery $agg $field $sel @($r) $name -Series
        }
        return
    }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $($script:Ctx.TF) AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/ $($script:Ctx.GB)") $alias (Test-HasReading $sel $rnRegex $field)
}
function HV([string]$agg, [string]$field, $sel, [string]$rnRegex, [string]$alias) {
    <# One aggregated value over the whole range (stat / gauge / bar gauge). #>
    if (-not $sel) { return Q '' '' $false }
    if ($null -ne $script:Ctx.Transition) {
        $rows = @(Get-TransitionRow $sel $rnRegex $field)
        if (-not $rows.Count) { return Q '' '' $false }
        if ($agg -notin 'max', 'last') { throw "A transition query reduces only max or last, not '$agg'" }
        return New-TransitionQuery $agg $field $sel $rows $alias
    }
    Q ("SELECT $agg(""$field"") FROM ""hwinfo"" WHERE $($script:Ctx.TF) AND $($sel.Influx) AND ""readingName"" =~ /$rnRegex/") $alias (Test-HasReading $sel $rnRegex $field)
}

# ------------------------------------------------------------------ transition: 1.x history and 2.0 data together
# A query reads both measurements, as subqueries: wtf_sensor by the reading's 2.0 identity, converted back into the
# 1.x unit, and hwinfo by its 1.x names. InfluxDB returns one series per measurement, so the panel joins each
# query's two series on time and keeps the first value of each row (docs/data-model.md, "Transition").
function ConvertTo-InfluxText([string]$s) { "'" + $s.Replace('\', '\\').Replace("'", "\'") + "'" }
# G17, not R: R's digits differ by runtime (PowerShell 5.1 writes 17 significant digits, PowerShell 7 the shortest
# round-trip), so one map would generate different query text per shell. G17 is identical in both.
function ConvertTo-InfluxNumber([double]$n) { $n.ToString('G17', [Globalization.CultureInfo]::InvariantCulture) }
function Test-TransitionMap($Map) {
    <#
    Why a transition map (Wtf.Collector map-profile, or a hand-edited copy) cannot be used, one message per
    problem; none means usable. Every value ends up in a query: names and tag values as quoted InfluxQL strings,
    tag keys as identifiers (so only letters, digits and _), numbers as numbers. A 1.x reading listed twice would
    be counted twice in one panel.
    #>
    $fields = @('none', 'temp', 'volt', 'fan', 'current', 'power', 'clock', 'usage', 'other')
    $reserved = @('component', 'sensor', 'reading', 'unit', 'source', 'host', 'hwinfoReading', 'time')
    if ($null -eq $Map -or -not $Map.PSObject.Properties['entries']) { return 'it has no entries list' }
    $seen = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal); $i = 0   # tags are case-sensitive in InfluxDB
    foreach ($e in @($Map.entries)) {
        $at = "entry $i"; $i++
        foreach ($k in 'sensorName', 'readingName', 'sensor', 'reading') {
            if (-not ($e.$k -is [string]) -or $e.$k.Trim() -eq '' -or $e.$k -match '[\x00-\x1f]') { "$at`: $k is missing, empty or has control characters" }
        }
        if ($fields -notcontains $e.field) { "$at`: field '$($e.field)' is not a 1.x field ($($fields -join ', '))" }
        if ($ReadingComponents -notcontains $e.component) { "$at`: component '$($e.component)' is unknown" }
        if ($ReadingUnits -notcontains $e.unit) { "$at`: unit '$($e.unit)' is unknown" }
        foreach ($k in 'factor', 'offset') {
            $n = $e.$k
            if (-not ($n -is [double] -or $n -is [int] -or $n -is [long] -or $n -is [decimal]) -or [double]::IsNaN([double]$n) -or [double]::IsInfinity([double]$n)) { "$at`: $k is not a finite number" }
        }
        if ($null -ne $e.tags) { foreach ($problem in Get-ReadingTagProblem -Tags $e.tags -Reserved $reserved) { "$at`: $problem" } }
        $key = "$($e.sensorName)`n$($e.readingName)`n$($e.field)"
        if ($seen.ContainsKey($key)) { "$at`: the 1.x reading '$($e.sensorName)' / '$($e.readingName)' ($($e.field)) is listed twice (also $($seen[$key]))" } else { $seen[$key] = $at }
    }
}
function Get-TransitionIdentity($row) {
    <# The 2.0 series a map row reads (component, sensor, reading, unit, tags): two rows with one identity read the same series. #>
    $keys = @(if ($row.tags) { $row.tags.PSObject.Properties.Name | Sort-Object })
    (@($row.component, $row.sensor, $row.reading, $row.unit) + @($keys | ForEach-Object { "$_=$($row.tags.$_)" })) -join "`n"
}
function Get-TransitionRow($sel, [string]$rnRegex, [string]$field) {
    <# The PC's 1.x readings a selector and reading regex match, with their 2.0 identity (rows with no unit conversion left out). #>
    @($script:Ctx.Transition | Where-Object { $_.sensorName -match $sel.Rx -and $_.readingName -match $rnRegex -and $_.field -eq $field -and [double]$_.factor -ne 0 })
}
# A second reading HWiNFO lists under the same name has its own series (tag hwinfoReading) and is left out. "source" is
# asked too: in InfluxDB 3 a condition on a tag the table never held matches nothing, and LibreHardwareMonitor never
# writes this one.
$script:FirstReading = '("hwinfoReading" = '''' OR "source" = ''lhm'')'
function Get-FirstReadingFilter { $script:FirstReading }
function Get-TransitionSubquery($row, [string]$field, $sel) {
    $tf = $script:Ctx.TF
    # Back into the 1.x unit: 2.0 = 1.x * factor + offset.
    $v = '"value"'
    if ([double]$row.offset -ne 0) { $v = '("value" - ' + (ConvertTo-InfluxNumber $row.offset) + ')' }
    if ([double]$row.factor -ne 1) { $v += ' / ' + (ConvertTo-InfluxNumber $row.factor) }
    # Every identity tag is constrained (docs/data-model.md): another series that shares sensor and reading
    # (another component or unit) cannot be blended in.
    $w = @(('"component" = ' + (ConvertTo-InfluxText $row.component)), ('"sensor" = ' + (ConvertTo-InfluxText $row.sensor)),
        ('"reading" = ' + (ConvertTo-InfluxText $row.reading)), ('"unit" = ' + (ConvertTo-InfluxText $row.unit)))
    $keys = @(if ($row.tags) { $row.tags.PSObject.Properties.Name | Sort-Object })
    foreach ($k in $keys) { $w += ('"' + $k + '" = ' + (ConvertTo-InfluxText $row.tags.$k)) }
    # The GPU picked in the dropdown (in transition mode its value is the GPU's index, the n of 1.x "GPU [#n]"), for
    # a selector that follows the dropdown: a panel of every GPU's readings (fans) keeps them all, as in 1.x.
    if ($keys -contains 'gpuIndex' -and $sel.Influx.Contains('${gpu')) { $w += '"gpuIndex" = ''${gpu}''' }
    $w += $script:FirstReading
    '(SELECT ' + $v + ' AS "v" FROM "wtf_sensor" WHERE ' + $tf + ' AND ' + ($w -join ' AND ') + ')'
    '(SELECT "' + $field + '" AS "v" FROM "hwinfo" WHERE ' + $tf + ' AND ' + $sel.Influx + ' AND "sensorName" = ' + (ConvertTo-InfluxText $row.sensorName) +
        ' AND "readingName" = ' + (ConvertTo-InfluxText $row.readingName) + ')'
}
function New-TransitionQuery([string]$agg, [string]$field, $sel, [object[]]$rows, [string]$alias, [switch]$Series) {
    # Two 1.x names for one 2.0 series (a reading HWiNFO renamed between versions): its subquery is read once,
    # or a sum or mean would count it twice.
    $read = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)   # case-sensitive, as InfluxDB tags are
    $from = @($rows | ForEach-Object {
            $two, $one = Get-TransitionSubquery $_ $field $sel
            $id = Get-TransitionIdentity $_
            if ($read.Add($id)) { $two }
            $one
        }) -join ', '
    $query = "SELECT $agg(""v"") FROM $from WHERE `$timeFilter"
    if ($Series) { $query += ' GROUP BY time($__interval) fill(null)' }
    $q = Q $query $alias
    $q | Add-Member -NotePropertyName Transition -NotePropertyValue $(if ($Series) { 'series' } else { $agg })
    $q
}
function Get-RefId([int]$i) {
    <# A, B, ... Z, AA, AB, ... (a transition panel can have a query per core). #>
    $s = ''; $n = $i + 1
    while ($n -gt 0) { $n--; $s = [string][char][int](65 + $n % 26) + $s; $n = [int][math]::Floor($n / 26) }
    $s
}
function Get-TransitionTransformation([string]$refId, [string]$alias) {
    <# Joins a transition query's two series (1.x, 2.0) on time and keeps each row's first value: one line, named as the query. #>
    [ordered]@{ id = 'joinByField'; options = [ordered]@{ byField = 'Time'; mode = 'outer' }; filter = [ordered]@{ id = 'byRefId'; options = $refId } }
    [ordered]@{ id = 'calculateField'; options = [ordered]@{ mode = 'reduceRow'; reduce = [ordered]@{ reducer = 'firstNotNull' }; replaceFields = $true; alias = $alias }
        filter = [ordered]@{ id = 'byRefId'; options = "/^joinByField-$refId-/" } }
}

# ------------------------------------------------------------------ field config pieces
function Th([string]$s) {
    $steps = @()
    foreach ($p in $s.Split(',')) { $c, $v = $p.Split(':'); $steps += [ordered]@{ color = $c; value = $(if ([double]$v -eq 0 -and $steps.Count -eq 0) { $null } else { [double]$v }) } }
    [ordered]@{ mode = 'absolute'; steps = $steps }
}
function Ov([string]$matcher, [string]$opt, [Collections.IDictionary]$props) {
    # An [ordered] table keeps its order; a plain one with several keys is written in an order that can differ per run.
    $pl = @(); foreach ($k in $props.Keys) { $pl += [ordered]@{ id = $k; value = $props[$k] } }
    [ordered]@{ matcher = [ordered]@{ id = $matcher; options = $opt }; properties = $pl }
}
function Set-TimeFieldName([int]$id, [string[]]$Name) {
    <# For a stat that shows when each query's newest point was: names the Time field of each result, by position. Grafana gives an alias only to the values. #>
    $p = $script:Panels["p$id"]; if (-not $p) { return }
    $p.transformations = @(for ($i = 0; $i -lt $Name.Count; $i++) {
            [ordered]@{ id = 'organize'; filter = [ordered]@{ id = 'byRefId'; options = "$([char](65 + $i))" }; options = [ordered]@{ renameByName = [ordered]@{ Time = $Name[$i] } } }
        })
    $p.options.reduceOptions.fields = '/^(' + (@($Name | ForEach-Object { [regex]::Escape($_) -replace '\\ ', ' ' }) -join '|') + ')$/'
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

# ------------------------------------------------------------------ panels
function Add-Panel([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$type, $options, $defaults, [object[]]$overrides = @(), [string]$key) {
    <# -key: what a choice names the panel by, for one whose number depends on the hardware (default "p<id>"). #>
    $kept = @($queries | Where-Object { $_.Need })
    $cut = @($queries | Where-Object { $_.Cut })
    if ($kept.Count + $cut.Count -eq 0) { Write-Verbose "skip panel $id '$title' (no matching readings)"; return }
    if ($script:Records.Contains("p$id")) { throw "Duplicate panel id $id" }
    $any = -not $cut.Count -or @($kept | Where-Object { -not $_.Weak }).Count
    if ((Add-PanelRecord $id $key $title @($queries | ForEach-Object { $_.Sensors } | Where-Object { $_ }) $any) -ne 'shown') { Write-Verbose "skip panel $id '$title' (hidden)"; return }
    $i = 0; $targets = @(); $transformations = @()
    foreach ($q in $kept) {
        $q.Target.refId = Get-RefId $i; $i++; $targets += $q.Target
        if ($q.PSObject.Properties['Transition']) { $transformations += @(Get-TransitionTransformation $q.Target.refId $q.Target.alias) }
    }
    # A peak over the range read from two series is the higher of their two peaks (each series' value at its own time).
    if (@($kept | Where-Object { $_.PSObject.Properties['Transition'] -and $_.Transition -eq 'max' }).Count -and $options.Contains('reduceOptions')) {
        $options.reduceOptions.calcs = @('max')
    }
    $script:Panels["p$id"] = [ordered]@{ id = $id; type = $type; title = $title; description = $desc; datasource = $script:Ctx.DsRef
        targets = $targets; fieldConfig = [ordered]@{ defaults = $defaults; overrides = $overrides }; options = $options }
    if ($transformations.Count) { $script:Panels["p$id"].transformations = $transformations }
}
function TS([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$unit, $min = $null, $max = $null, [string]$th = 'green:0', [object[]]$overrides = @(), $custom = $null, [string]$key) {
    if (-not $custom) { $custom = TSCustom }
    $d = [ordered]@{ unit = $unit }
    if ($null -ne $min) { $d.min = $min }; if ($null -ne $max) { $d.max = $max }
    $d.thresholds = Th $th; $d.color = [ordered]@{ mode = 'palette-classic' }; $d.custom = $custom
    $opt = [ordered]@{ legend = [ordered]@{ calcs = @('lastNotNull', 'min', 'mean', 'max'); displayMode = 'table'; placement = 'bottom'; showLegend = $true }
        tooltip = [ordered]@{ mode = 'multi'; sort = 'desc' } }
    Add-Panel $id $title $desc $queries 'timeseries' $opt $d $overrides $key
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
function StateP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [string]$onText = 'LIMIT', [switch]$AnyNonZeroBad, [object[]]$overrides = @()) {
    <# State timeline: 0 = OK (green), 1 = active (red), 2 = "normal, always on" (blue). A state lasts until the next reading; gaps where
    a graph line breaks (Get-GraphGapMs) stay empty (no data is not OK). #>
    $map = @(
        [ordered]@{ type = 'value'; options = [ordered]@{ '0' = [ordered]@{ text = 'OK'; color = 'green'; index = 0 } } },
        (RangeMap 0.5 1.5 $onText 'red' 1),
        (RangeMap 1.5 1000000 'normal (always on)' 'blue' 2))
    if ($AnyNonZeroBad) { $map = @($map[0], (RangeMap 0.5 1000000000 $onText 'red' 1)) }
    $d = [ordered]@{ thresholds = Th 'green:0,red:0.5,blue:1.5'; color = [ordered]@{ mode = 'thresholds' }; mappings = $map
        custom = [ordered]@{ lineWidth = 0; fillOpacity = 80; spanNulls = $script:Ctx.GapMs; hideFrom = [ordered]@{ legend = $false; tooltip = $false; viz = $false } } }
    $opt = [ordered]@{ mergeValues = $true; showValue = 'never'; alignValue = 'left'; rowHeight = 0.8
        legend = [ordered]@{ showLegend = $false; displayMode = 'list'; placement = 'bottom' }; tooltip = [ordered]@{ mode = 'single'; sort = 'none' } }
    Add-Panel $id $title $desc $queries 'state-timeline' $opt $d $overrides
}
function TableP([int]$id, [string]$title, [string]$desc, [object[]]$queries, [object[]]$overrides = @(), [object[]]$transformations = @()) {
    Add-Panel $id $title $desc $queries 'table' ([ordered]@{ showHeader = $true; cellHeight = 'sm'; footer = [ordered]@{ show = $false } }) `
        ([ordered]@{ custom = [ordered]@{ align = 'auto'; cellOptions = [ordered]@{ type = 'auto' }; inspect = $true } }) $overrides
    if ($transformations.Count -and $script:Panels.Contains("p$id")) { $script:Panels["p$id"].transformations = @(@($script:Panels["p$id"].transformations) + $transformations | Where-Object { $_ }) }
}
function TextP([int]$id, [string]$title, [string]$markdown, [string[]]$sensors = @()) {
    <# -sensors: the ids of the readings the text is about; it is then a panel to choose, and without a text there is none. #>
    if ($sensors.Count -and (Add-PanelRecord $id '' $title $sensors ([bool]$markdown)) -ne 'shown') { return }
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

function Get-PanelSection {
    <#
    What there is to choose from on a dashboard with this layout: its rows, also the ones that vanished, and their panels
    (Get-PanelRecord). A row with Fixed is not a choice. A panel of the Telegraf inputs has no list of sensors.
    #>
    param([Parameter(Mandatory)][object[]]$Layout)
    foreach ($row in $Layout | Where-Object { -not $_.Fixed }) {
        $panels = @(foreach ($line in $row.Lines) {
            foreach ($cell in $line) {
                $r = $script:Records["p$($cell[0])"]
                if (-not $r) { continue }
                $p = [ordered]@{ key = $r.Key; title = $r.Title }
                if ($r.Sensors.Count) { $p.sensors = [string[]]@($r.Sensors | Select-Object -Unique) }
                $p
            }
        })
        if ($panels.Count) { [ordered]@{ title = $row.Title; panels = $panels } }
    }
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

function New-CustomVariable([string]$Name, [string]$Label, [object[]]$Options) {
    <# A dropdown with a fixed list (@{ Text; Value }, the first selected): it lists the same choices whatever data the database still holds. #>
    $opts = @(for ($i = 0; $i -lt $Options.Count; $i++) { [ordered]@{ selected = ($i -eq 0); text = $Options[$i].Text; value = $Options[$i].Value } })
    $cur = if ($opts.Count) { [ordered]@{ selected = $true; text = $opts[0].text; value = $opts[0].value } } else { [ordered]@{} }
    [ordered]@{ name = $Name; label = $Label; type = 'custom'; query = (@($Options | ForEach-Object { "$($_.Text) : $($_.Value)" }) -join ',')
        current = $cur; hide = 0; includeAll = $false; multi = $false; options = $opts; skipUrlSync = $false }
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
function Get-PcDashboardUid([Parameter(Mandatory)][string]$HostName, [switch]$Sensor) {
    # One dashboard per PC (several PCs share a Grafana); Grafana uids are at most 40 characters. -Sensor: the PC's 2.0
    # dashboard (New-SensorDashboard.ps1), with a uid of its own so it never replaces the PC's 1.x dashboard.
    $h = ($HostName.ToLowerInvariant() -replace '[^a-z0-9-]', '-')
    $prefix = if ($Sensor) { 'wintelefluxana-pc2-' } else { 'wintelefluxana-pc-' }
    $prefix + $h.Substring(0, [Math]::Min(40 - $prefix.Length, $h.Length))
}
function Get-PcCaseDisplayUid([Parameter(Mandatory)][string]$HostName) {
    # A 2.0 PC's own case display on a shared Grafana. All 1.x PCs share one (wintelefluxana-case, which reads the
    # measurement hwinfo): a 2.0 PC sending its own under that uid would empty the other PCs' screens.
    $h = ($HostName.ToLowerInvariant() -replace '[^a-z0-9-]', '-'); $prefix = 'wintelefluxana-case2-'
    $prefix + $h.Substring(0, [Math]::Min(40 - $prefix.Length, $h.Length))
}
function Get-PcCanvasUid([Parameter(Mandatory)][string]$HostName) {
    # A 2.0 PC's canvas overview, the same as New-CanvasDashboard.ps1 gave it when it was made by hand (2.1.0): that one is updated.
    $h = $HostName.ToLowerInvariant() -replace '[^a-z0-9-]', '-'; 'wtf-canvas-' + $h.Substring(0, [Math]::Min(29, $h.Length))
}
function Get-PcPhoneUid([Parameter(Mandatory)][string]$HostName) {
    # A 2.0 PC's phone overview. A name that was cut or changed could be another PC's too: part of its hash tells them apart.
    $name = $HostName.ToLowerInvariant(); $h = $name -replace '[^a-z0-9-]', '-'
    if ($h -cne $name -or $h.Length -gt 30) {
        $sha = [Security.Cryptography.SHA256]::Create()
        try { $hash = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($name))[0..2] | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
        $h = $h.Substring(0, [Math]::Min(23, $h.Length)) + '-' + $hash
    }
    'wtf-phone-' + $h
}
function New-PcDashboardLink {
    [ordered]@{ title = 'All PCs'; type = 'dashboards'; tags = @($script:PcTag); asDropdown = $true; includeVars = $false; keepTime = $true
        targetBlank = $false; icon = 'external link'; tooltip = 'The All PCs overview and the dashboard of every PC'; url = '' }
}
function New-HistoryDashboardLink {
    # The 1.x dashboards, from a 2.0 one: found by the tag 'hwinfo', which only they carry (Grafana builds the links).
    [ordered]@{ title = '1.x history'; type = 'dashboards'; tags = @('wintelefluxana', 'hwinfo'); asDropdown = $true; includeVars = $false; keepTime = $true
        targetBlank = $false; icon = 'external link'; tooltip = 'The dashboard from before the upgrade to 2.0: it shows what was collected until then'; url = '' }
}

Export-ModuleMember -Function ConvertTo-IntervalSecond, Get-GraphGapMs, New-ConstantVariable, New-CustomVariable, Get-PcDashboardTag, Get-PcDashboardUid, Get-PcCaseDisplayUid, Get-PcCanvasUid, Get-PcPhoneUid, New-PcDashboardLink, New-HistoryDashboardLink, Initialize-DashboardKit, Get-DashboardPanels, Get-PanelRecord, Test-PanelHidden, Set-TimeFieldName, Get-DsRef, New-Selector, Test-HasReading, Test-TransitionMap, Get-TransitionRow, Get-FirstReadingFilter, New-TransitionQuery, ConvertTo-InfluxText, Q, HQ, HV, Get-RefId, Th, Ov, TSCustom, Reduce,
    ValueMap, RangeMap, Add-Panel, TS, StatP, GaugeP, BarP, StateP, TableP, TextP, New-DashboardLayout, Get-PanelSection, New-DashboardModel, New-DatasourceVariable, New-QueryVariable
