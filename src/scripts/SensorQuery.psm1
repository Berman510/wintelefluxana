# Queries on wtf_sensor, the 2.0 measurement (docs/data-model.md), built from a PC's 2.0 hardware profile. Used by
# New-SensorDashboard.ps1 and, for a 2.0 profile, New-CaseDisplayDashboard.ps1. DashboardKit.psm1's query objects come
# from the generator, which imports that module globally first (not imported here: a second import could reset the
# panels already added).
#
# One set of rules, so two different quantities can never end up in one series or one average:
# - A query is for one component and one unit, and names the readings it wants, exactly as the profile lists them.
# - A graph has a series per reading and per instance (every instance tag the profile knows is in GROUP BY).
# - One value for several instances or readings is only ever their highest or lowest (the hottest DIMM), never a mean.
# - A query is kept when at least one of its readings had a value in the scan (hasValue). Its other readings are in the
#   query too, so they appear once they report. What no query covers is left for Get-UnplacedSensor.
# - Hiding a sensor (docs/sensor-choices.md) only takes it out: which queries and panels there are, what is in them and
#   how a series is named is decided from every reading of the profile, hidden or not. A query then selects what it
#   selected before, less the hidden ones (Get-HiddenFilter), so no other series moves, gets lost or changes its name.
#   The one exception is Get-FirstSensorSet, which takes the next best reading for a hidden one.
. (Join-Path $PSScriptRoot 'ReadingSchema.ps1')      # $ReadingComponents, $ReadingUnits

$script:Items = @()
$script:Index = @{}
$script:Placed = $null
$script:HasHidden = $null      # component|unit of the hidden readings
$script:TF = ''
$script:SystemName = 'Windows memory'      # the group of the component "system"
# The words around an instance tag in a series name, in the order they are used; other tags follow by their value.
$script:TagText = [ordered]@{ op = '$tag_op'; cpuIndex = 'CPU $tag_cpuIndex'; coreIndex = 'core $tag_coreIndex'; thread = 'T$tag_thread'; logicalIndex = 'thread $tag_logicalIndex'
    ccd = 'CCD $tag_ccd'; cstate = 'C$tag_cstate'; fan = 'fan $tag_fan'; chip = '$tag_chip'; lane = 'lane $tag_lane'; engine = '$tag_engine'; instance = '$tag_instance'
    rail = '$tag_rail'; probe = '$tag_probe'; header = '$tag_header'; dimmSlot = 'DIMM $tag_dimmSlot'; driveId = '$tag_driveId'; nicName = '$tag_nicName'; gpuIndex = 'GPU $tag_gpuIndex' }
$script:UnitText = @{ celsius = "$([char]0xB0)C"; volt = 'V'; ampere = 'A'; watt = 'W'; rpm = 'RPM'; mhz = 'MHz'; percent = '%'; bytes = 'bytes'; bytes_per_second = 'B/s'; ms = 'ms'; s = 's'; fps = 'FPS'; count = ''; none = '' }
$script:NotGrouped = @('gpuKind', 'addonVendor')      # they describe the device, they do not tell instances apart

# ------------------------------------------------------------------ names in queries and on screen
function Get-OrdinalUnique([string[]]$Values) {
    $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    if ($Values) { $set.UnionWith($Values) }
    $set
}
function ConvertTo-SensorRegexText([string]$s) {
    # A literal inside an InfluxQL /regex/. "$" as \x24: a name with "$host" or "$timeFilter" in it would otherwise be
    # filled in by Grafana.
    [regex]::Replace($s, '[\\.+*?()|\[\]{}^/]', '\$&').Replace('$', '\x24')
}
function Get-SensorMatch([string]$Key, [string[]]$Values) {
    <# "key" is one of the values: a quoted string for one, else (or when Grafana would fill part of it in) an anchored regex. #>
    if ($Values.Count -eq 1 -and $Values[0] -notmatch '\$|\[\[') { return '"' + $Key + '" = ' + (ConvertTo-InfluxText $Values[0]) }
    '"' + $Key + '" =~ /^(' + (@($Values | ForEach-Object { ConvertTo-SensorRegexText $_ }) -join '|') + ')$/'
}
function Get-SensorMismatch([string]$Key, [string[]]$Values) {
    <# "key" is none of the values. A series without the tag has the value '' in InfluxDB, so it passes unless '' is one of them. #>
    if ($Values.Count -eq 1 -and $Values[0] -notmatch '\$|\[\[') { return '"' + $Key + '" != ' + (ConvertTo-InfluxText $Values[0]) }
    '"' + $Key + '" !~ /^(' + (@($Values | ForEach-Object { ConvertTo-SensorRegexText $_ }) -join '|') + ')$/'
}
function ConvertTo-PanelText([string]$s) {
    <# A device's own name for a title or legend. Grafana fills in $x, ${x} and [[x]] there, so those lose their meaning ($ becomes a full-width $). #>
    $s.Replace('$', [string][char]0xFF04).Replace('[[', '[ [')
}
function ConvertTo-ReadingText([string]$Reading) {
    <# A 2.0 reading's name in plain words, where the source has no single name for it: cpu_core_power is "CPU core power". #>
    $words = @($Reading -split '_' | Where-Object { $_ } | ForEach-Object { if ($_ -cin 'cpu', 'gpu', 'vid', 'soc', 'vrm', 'iod', 'ccd', 'pcie', 'fps', 'vram', 'dram', 'dimm', 'd3d', 'io', 'tdc', 'edc', 'ppt', 'nic') { $_.ToUpperInvariant() } else { $_ } })
    $text = $words -join ' '
    if ($text) { $text.Substring(0, 1).ToUpperInvariant() + $text.Substring(1) }
}
function Get-SensorDisplayName([string]$Name, [switch]$Plain) {
    <# A source's name of a device as people know it: without HWiNFO's prefix and a drive's serial number. -Plain: not for Grafana. #>
    $text = $Name -creplace '^(S\.M\.A\.R\.T\.|Drive|Network): ', ''
    if ($text -cne $Name) { $text = $text -replace '\s*\([^()]*\)(?=( \[[^\]]*\])?$)', '' }
    if ($Plain) { $text } else { ConvertTo-PanelText $text }
}

# ------------------------------------------------------------------ the profile's readings
function Initialize-SensorQuery {
    <#
    -SensorProfile: the 2.0 profiles (Read-SensorProfile) the dashboard is for. -TimeFilter: the WHERE clause of every
    query (time picker and host). -Hide: ids (Get-SensorChoiceId) of sensors no query may select. A game's readings are
    not among a profile's Readings, so here a reading's id is its metricKey; queries by process are the caller's.
    #>
    param([Parameter(Mandatory)][object[]]$SensorProfile, [Parameter(Mandatory)][string]$TimeFilter, [string[]]$Hide = @())
    $script:TF = $TimeFilter; $script:Index = @{}
    $hidden = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal); foreach ($id in $Hide) { $null = $hidden.Add($id) }
    $script:HasHidden = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $script:Placed = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $script:SystemName = if (@($SensorProfile | Where-Object { $_.Source -ceq 'kernel' }).Count) { 'System memory' } else { 'Windows memory' }
    $pc = 0
    $script:Items = @(foreach ($p in $SensorProfile) {
        foreach ($r in $p.Readings) {
            $tags = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::Ordinal)
            if ($r.tags) { foreach ($t in $r.tags.PSObject.Properties) { $tags[$t.Name] = $t.Value } }
            [pscustomobject]@{ Pc = $pc; Id = $r.metricKey; Hidden = $hidden.Contains("$($r.metricKey)"); Component = $r.component; Sensor = $r.sensor; Reading = $r.reading; Unit = $r.unit; Tags = $tags; HasValue = [bool]$r.hasValue
                SensorName = "$($r.sourceSensorName)"; ReadingName = "$($r.sourceReadingName)"
                Key = (@($r.component, $r.sensor, $r.reading, $r.unit) + @($tags.Keys | ForEach-Object { "$_=$($tags[$_])" })) -join "`n" }
        }
        $pc++
    })
    foreach ($i in $script:Items) {
        $k = "$($i.Component)|$($i.Unit)"
        if (-not $script:Index.ContainsKey($k)) { $script:Index[$k] = New-Object 'Collections.Generic.List[object]' }
        $script:Index[$k].Add($i)
        if ($i.Hidden) { $null = $script:HasHidden.Add($k) }
    }
}
function Get-HiddenFilter([object[]]$Hide, [object[]]$Keep, [string[]]$Keys, [string[]]$Unless = @()) {
    <#
    Conditions that together leave out the readings -Hide and keep the readings -Keep, as short as the tags allow: one
    tag whose values tell the two apart, else one condition per value of a tag ("not core 3, or not C6").
    #>
    $values = {
        param([object[]]$Of, [string]$Key)
        $set = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
        if ($Key -ceq 'sensor') { foreach ($i in $Of) { $null = $set.Add($i.Sensor) } }
        elseif ($Key -ceq 'reading') { foreach ($i in $Of) { $null = $set.Add($i.Reading) } }
        else { foreach ($i in $Of) { $null = $set.Add($(if ($i.Tags.ContainsKey($Key)) { $i.Tags[$Key] } else { '' })) } }
        , $set
    }
    $wrap = { param($Last) $all = @($Unless) + $Last; if ($all.Count -gt 1) { '(' + ($all -join ' OR ') + ')' } else { $all[0] } }
    $split = $null
    foreach ($key in $Keys) {
        $off = & $values $Hide $key; $on = & $values $Keep $key
        if (-not $off.Overlaps($on)) { return & $wrap (Get-SensorMismatch $key @($off)) }
        if (-not $split -and ($off.Count -gt 1 -or $on.Count -gt 1)) { $split = $key }
    }
    if (-not $split) { throw 'A hidden sensor cannot be told apart from another one.' }      # two readings with every tag equal: a profile has none
    $alone = @()
    foreach ($value in (& $values $Hide $split)) {
        $k = @($Keep | Where-Object { (Get-TagValue $_ $split) -ceq $value })
        if (-not $k.Count) { $alone += $value; continue }
        Get-HiddenFilter @($Hide | Where-Object { (Get-TagValue $_ $split) -ceq $value }) $k @($Keys | Where-Object { $_ -cne $split }) (@($Unless) + (Get-SensorMismatch $split $value))
    }
    if ($alone.Count) { & $wrap (Get-SensorMismatch $split $alone) }
}
function Get-SetFilter([object[]]$Items, [string]$Component, [string]$Unit, [string[]]$Restrict, [string]$Tail) {
    <# The WHERE clause that selects the readings of these names, with the -Restrict tags' values these have. #>
    $names = @(Get-OrdinalUnique $Items.Reading)
    $where = @($script:TF, ('"component" = ' + (ConvertTo-InfluxText $Component)), (Get-SensorMatch 'reading' $names), ('"unit" = ' + (ConvertTo-InfluxText $Unit)))
    $values = [ordered]@{}
    foreach ($key in $Restrict) { $values[$key] = @(Get-OrdinalUnique @($Items | ForEach-Object { Get-TagValue $_ $key })); $where += Get-SensorMatch $key $values[$key] }
    if ($Tail) { $where += $Tail }
    if (-not $script:HasHidden.Contains("$Component|$Unit")) { return $where -join ' AND ' }
    # What this selects, by the same rules as the database, may hold hidden readings: other instances of these names.
    $hit = @(foreach ($i in $script:Index["$Component|$Unit"]) { if ($names -ccontains $i.Reading) { $i } })
    foreach ($key in $values.Keys) { $hit = @($hit | Where-Object { $values[$key] -ccontains (Get-TagValue $_ $key) }) }
    $hide = @($hit | Where-Object Hidden); $keep = @($hit | Where-Object { -not $_.Hidden })
    if ($hide.Count) {
        # Tags every one of them has come first: in InfluxDB 3 a condition on a tag the table never held matches nothing,
        # and a tag only hidden sensors have may never have been stored.
        $has = @{}; foreach ($i in $hit) { foreach ($t in $i.Tags.Keys) { $has[$t] = 1 + $has[$t] } }
        $tags = @(@($script:TagText.Keys) + @(Get-OrdinalUnique $has.Keys) | Where-Object { $has[$_] -and $script:NotGrouped -cnotcontains $_ } | Select-Object -Unique)
        $keys = @($tags | Where-Object { $has[$_] -eq $hit.Count }) + 'sensor' + 'reading' + @($tags | Where-Object { $has[$_] -ne $hit.Count }) + @($script:NotGrouped | Where-Object { $has[$_] })
        $where += @(Get-HiddenFilter $hide $keep $keys)
    }
    $where -join ' AND '
}
function New-SensorSet([object[]]$Items, [string[]]$Restrict = @(), [switch]$AllGpus) {
    <# Readings of one component and unit for one query, and the filter that selects them. -Restrict: tags whose values are part of the filter. #>
    # Items: every reading of the set, hidden ones too, so that names and groups do not depend on what is hidden. Shown:
    # the ones the filter selects. Listed: the ones it is about, for the list of panels (Get-FirstSensorSet).
    if (-not $Items.Count) { return @{ Items = @(); Shown = @(); Listed = @(); Names = @(); HasValue = $false; Where = ''; Keys = @(); ShowTags = @() } }
    $component = $Items[0].Component; $unit = $Items[0].Unit
    $names = @(Get-OrdinalUnique $Items.Reading)
    $shown = @(if ($script:HasHidden.Contains("$component|$unit")) { $Items | Where-Object { -not $_.Hidden } } else { $Items })
    # The GPU picked in the dropdown, unless the query is for all of them.
    $where = if ($shown.Count) { Get-SetFilter $shown $component $unit $Restrict $(if ($component -ceq 'gpu' -and -not $AllGpus) { '"gpuIndex" = ''${gpu}''' }) }
    # Every tag any reading of these names has, so also one that a filter left out stays a series of its own.
    $keys = @(foreach ($i in $script:Index["$component|$unit"]) { if ($names -ccontains $i.Reading) { $i.Tags.Keys } })
    @{ Items = $Items; Shown = $shown; Listed = $Items; Names = $names; HasValue = $Items.HasValue -contains $true; Where = $where
        Keys = @(Get-OrdinalUnique $keys | Where-Object { $script:NotGrouped -cnotcontains $_ }); PerGpu = ($component -ceq 'gpu' -and -not $AllGpus); ShowTags = @() }
}
function SR([string]$Component, [string]$Unit, [string]$Reading, [Collections.IDictionary]$Tag = @{}, [string]$Sensor, [switch]$AllGpus) {
    <#
    The profile's readings of a component and unit whose whole name matches the regex -Reading, for SQ and SVal. -Tag:
    a tag's name and the regex its whole value matches. -Sensor: a regex for the source's sensor names and the 2.0 one.
    #>
    $whole = "^(?:$Reading)\z"
    $found = @(foreach ($i in $script:Index["$Component|$Unit"]) { if ($i.Reading -cmatch $whole -and (-not $Sensor -or $i.Sensor -cmatch $Sensor)) { $i } })
    foreach ($key in $Tag.Keys) { $found = @($found | Where-Object { $_.Tags.ContainsKey($key) -and $_.Tags[$key] -cmatch "^(?:$($Tag[$key]))\z" }) }
    New-SensorSet $found -Restrict (@($Tag.Keys | Sort-Object) + @(if ($Sensor) { 'sensor' })) -AllGpus:$AllGpus
}
function Get-FirstSensorSet([string]$Component, [string]$Unit, [string[]]$Reading) {
    <#
    For a value several readings can give (CPU power): the set of the first one each PC (and each of its GPUs) has a value
    for. A hidden one is passed over for the next; the set's Listed stays the one that would be used without choices.
    #>
    $all = @($script:Index["$Component|$Unit"] | Where-Object { $_ -and $_.HasValue -and $Reading -ccontains $_.Reading })
    $choose = {
        param($From)
        $wanted = @{}      # reading -> the GPUs it is for
        foreach ($device in ($From | Group-Object { "$($_.Pc)|" + $(if ($Component -ceq 'gpu') { $_.Tags['gpuIndex'] }) })) {
            $name = @($Reading | Where-Object { $device.Group.Reading -ccontains $_ })[0]
            $wanted[$name] = @($wanted[$name]) + @($device.Group[0].Tags['gpuIndex']) | Where-Object { $_ }
        }
        $sets = @{}
        foreach ($name in $wanted.Keys) {
            # GPUs with different readings: each query only for its own GPUs, or one that has both would show two values.
            $tag = if ($Component -ceq 'gpu' -and $wanted.Count -gt 1) { @{ gpuIndex = (@($wanted[$name] | Sort-Object -Unique | ForEach-Object { [regex]::Escape($_) }) -join '|') } } else { @{} }
            $sets[$name] = SR $Component $Unit ([regex]::Escape($name)) -Tag $tag
        }
        $sets
    }
    $first = & $choose $all
    $visible = @($all | Where-Object { -not $_.Hidden })
    $next = if ($visible.Count -lt $all.Count) { & $choose $visible } else { $first }
    foreach ($name in $Reading) {
        $set = $next[$name]
        if ($set) { $set.Listed = @(if ($first[$name]) { $first[$name].Items }) }
        elseif ($first[$name]) { $set = $first[$name]; $set.Shown = @() } else { continue }
        $set
    }
}

# ------------------------------------------------------------------ queries
function Join-SameName($Set) {
    <# The set with readings of one name on one device as one series, where a source lists the same thing more than once. #>
    if ($Set.HasValue) { $Set.Keys = @($Set.Keys | Where-Object { $_ -cne 'hwinfoReading' }) }
    $Set
}
function SetQ($Set, [string]$Query, [string]$Alias) {
    <#
    A query on a set, with {where} where its filter goes: for one SQ and SVal do not cover, which use it too. The set's
    readings count as placed. Dropped when none of them had a value, or all are hidden.
    #>
    if (-not $Set.HasValue) { return Q '' '' $false }
    foreach ($i in $Set.Listed) { $null = $script:Placed.Add($i.Key) }
    $q = Q $Query.Replace('{where}', $Set.Where) $Alias ([bool]$Set.Shown.Count)
    $q.Sensors = @($Set.Listed | ForEach-Object { $_.Id })
    $q.Cut = $Set.Shown.Count -lt $Set.Items.Count
    $q.Weak = $Set.Shown.HasValue -notcontains $true
    $q
}
function Get-TagValue($Item, [string]$Key) { if ($Key -ceq 'sensor') { $Item.Sensor } elseif ($Key -ceq 'reading') { $Item.Reading } elseif ($Item.Tags.ContainsKey($Key)) { $Item.Tags[$Key] } else { '' } }
function Expand-SeriesAlias([string]$Alias, [object[]]$Items) {
    <# The series name of each item: the alias with its tags filled in. Loops only: this runs for every item and every alias tried. #>
    $parts = [regex]::Split($Alias, '\$tag_(\w+)')      # text, tag, text, tag, ... text
    foreach ($i in $Items) {
        $text = $parts[0]
        for ($n = 1; $n -lt $parts.Count; $n += 2) {
            $key = $parts[$n]
            if ($key -ceq 'sensor') { $text += $i.Sensor } elseif ($key -ceq 'reading') { $text += $i.Reading } elseif ($i.Tags.ContainsKey($key)) { $text += $i.Tags[$key] }
            $text += $parts[$n + 1]
        }
        $text
    }
}
function Get-SeriesAlias($Set, $Label) {
    <# The series' name: the label (or the reading's name) and as many instance tags as it takes to tell the series apart. #>
    $alias = if ($null -eq $Label) { '$tag_reading' } else { "$Label" }
    if ($null -ne $Label -and "$Label" -notmatch '\$tag_reading' -and $Set.Names.Count -gt 1) { $alias = "$alias `$tag_reading".Trim() }
    # One PC at a time is shown, and one GPU unless the query is for all.
    $scope = @(foreach ($i in $Set.Items) { "$($i.Pc)|" + $(if ($Set.PerGpu) { $i.Tags['gpuIndex'] }) + '|' })
    $distinct = { param($a) $n = 0; @(Get-OrdinalUnique @(foreach ($name in Expand-SeriesAlias $a $Set.Items) { $scope[$n++] + $name })).Count }
    $all = @(Get-OrdinalUnique $Set.Items.Key).Count
    $order = @(@($script:TagText.Keys) | Where-Object { $Set.Keys -ccontains $_ }) + @($Set.Keys | Where-Object { -not $script:TagText.Contains($_) -and $_ -cne 'hwinfoReading' }) +
        @('sensor') + @($Set.Keys | Where-Object { $_ -ceq 'hwinfoReading' })
    $n = if ($alias) { & $distinct $alias } else { 0 }
    foreach ($key in $order) {
        $always = $Set.ShowTags -ccontains $key
        if ($n -ge $all -and -not $always) { continue }
        $part = if ($script:TagText.Contains($key)) { $script:TagText[$key] } else { "`$tag_$key" }
        $more = & $distinct "$alias $part"
        if ($more -gt $n -or $always) { $alias = "$alias $part".Trim(); $n = $more }
    }
    $alias
}
function Get-SeriesName($Set, [string]$Alias) {
    <# Pairs of series name and friendlier name: the names the source gives its rails, fans and drives instead of the tags' spelling. #>
    $friendly = New-Object 'Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::Ordinal)
    $spoiled = @{}
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $raws = @(Expand-SeriesAlias $Alias $Set.Items); $n = 0
    $parts = [regex]::Split((ConvertTo-PanelText $Alias.Replace('$tag_', "`0")), "`0(\w+)")      # text, tag, text, tag, ... text
    $readingText = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    if ($parts -ccontains 'reading') {
        # A reading's name: the source's, unless it has several for it (one per core).
        $sourceNames = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        foreach ($i in $Set.Items) {
            if (-not $sourceNames.ContainsKey($i.Reading)) { $sourceNames[$i.Reading] = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
            $null = $sourceNames[$i.Reading].Add($i.ReadingName)
        }
        foreach ($reading in $sourceNames.Keys) {
            $names = @($sourceNames[$reading])
            $readingText[$reading] = if ($names.Count -eq 1 -and $names[0]) { ConvertTo-PanelText $names[0] } else { ConvertTo-ReadingText $reading }
        }
    }
    foreach ($i in $Set.Items) {
        $raw = $raws[$n++]
        if (-not $i.Hidden) { $null = $seen.Add($raw) }
        $name = $parts[0]
        for ($p = 1; $p -lt $parts.Count; $p += 2) {
            $key = $parts[$p]
            $name += if ($key -ceq 'reading') { $readingText[$i.Reading] }
                elseif ($key -cin 'rail', 'probe', 'header') { ConvertTo-PanelText $i.ReadingName }
                elseif ($key -cin 'driveId', 'sensor') { Get-SensorDisplayName $i.SensorName }
                else { ConvertTo-PanelText (Get-TagValue $i $key) }
            $name += $parts[$p + 1]
        }
        if ($friendly.ContainsKey($raw) -and $friendly[$raw] -cne $name) { $spoiled[$raw] = $true }      # two PCs name it differently
        $friendly[$raw] = $name
    }
    $taken = @($friendly.Values | Group-Object -CaseSensitive | Where-Object Count -GT 1 | ForEach-Object Name)
    foreach ($raw in $friendly.Keys) {
        if ($seen.Contains($raw) -and $raw -cne $friendly[$raw] -and $friendly[$raw].Trim() -and -not $spoiled.ContainsKey($raw) -and $taken -cnotcontains $friendly[$raw]) { , @($raw, $friendly[$raw]) }
    }
}
function New-SensorQuery([string]$Agg, $Set, $Label, [string]$Scale, [string]$Group) {
    if (-not $Set.HasValue) { return Q '' '' $false }
    $alias = if ($Group -ceq 'one') { "$Label" } else { Get-SeriesAlias $Set $Label }
    # Grafana fills in a tag in a name only when the query groups by it.
    $keys = @('sensor') + $(if ($Set.Names.Count -gt 1 -or $alias -cmatch '\$tag_reading\b') { 'reading' }) + $Set.Keys | Where-Object { $_ }
    $tags = @($keys | ForEach-Object { '"' + $_ + '"' }) -join ', '
    $by = switch ($Group) { 'series' { " GROUP BY time(`$__interval), $tags fill(null)" } 'instance' { " GROUP BY $tags" } default { '' } }
    $q = SetQ $Set "SELECT $Agg(""value"")$Scale FROM ""wtf_sensor"" WHERE {where}$by" $alias
    if ($Group -cne 'one') { $q | Add-Member -NotePropertyName SeriesNames -NotePropertyValue @(Get-SeriesName $Set $alias) }
    $q
}
function SQ([string]$Agg, $Set, $Label = $null, [string]$Scale = '') {
    <# Time series of a set: one series per reading and instance. -Scale: an InfluxQL factor such as '*100'. #>
    New-SensorQuery $Agg $Set $Label $Scale 'series'
}
function SVal([string]$Agg, $Set, [string]$Label, [string]$Scale = '', [switch]$PerInstance) {
    <#
    One value over the whole range (stat, gauge, bar). The highest or lowest of a set can cover several instances and
    readings; any other aggregate of more than one gives one value each, as does -PerInstance.
    #>
    $one = @($Set.Items | Group-Object { "$($_.Pc)|" + $(if ($Set.PerGpu) { $_.Tags['gpuIndex'] }) } | Where-Object { @(Get-OrdinalUnique $_.Group.Key).Count -gt 1 }).Count -eq 0
    # hwinfoReading tells two different readings with one name apart.
    $each = $PerInstance -or (-not $one -and ($Agg -cnotin 'max', 'min' -or $Set.Keys -ccontains 'hwinfoReading'))
    New-SensorQuery $Agg $Set $Label $Scale $(if ($each) { 'instance' } else { 'one' })
}
function Get-NameOverride([object[]]$Queries) {
    <# Field overrides that show the friendlier series names of a panel's queries. #>
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($q in $Queries) {
        if (-not $q.PSObject.Properties['SeriesNames']) { continue }
        foreach ($pair in $q.SeriesNames) { if ($seen.Add($pair[0])) { Ov 'byName' $pair[0] ([ordered]@{ displayName = $pair[1] }) } }
    }
}

function Get-GameFilter([object[]]$SensorProfile) {
    <#
    The filter for the games among the PresentMon readings, by the process tag: a stored series' sensor
    carries the process name, so no query selects by it. -SensorProfile: each one's PresentMon.Exclude is left out.
    From Linux PCs (source "kernel") everything counts: their collector reports games only, and a native one has no .exe.
    #>
    if (@($SensorProfile).Count -and -not @($SensorProfile | Where-Object { $_.Source -cne 'kernel' }).Count) { return '"source" = ''kernel''' }
    $exclude = @(@($SensorProfile | ForEach-Object { $_.PresentMon.Exclude }) + @(Get-DefaultPresentMonExclude) | Where-Object { $_ } | Select-Object -Unique |
            ForEach-Object { if ($_.Contains('/')) { [regex]::Replace($_, '\\.|/', { param($m) if ($m.Value -eq '/') { '\/' } else { $m.Value } }) } else { $_ } }) -join '|'
    '"process" =~ /\.exe$/ AND "process" !~ /^(' + $exclude + ')\.exe$/'
}

function Get-LinkErrorQuery([string]$Alias, [switch]$PerGpu) {
    <#
    How many PCIe errors (AER) the Linux kernel counted on the graphics cards' links in the range; dropped for a PC
    without these counters. Counted as their rises: they begin at 0 again with every start of the PC.
    #>
    $set = SR 'gpu' 'count' 'pcie_aer_(correctable|nonfatal|fatal)_errors' -AllGpus
    SetQ $set ('SELECT sum("d") FROM (SELECT non_negative_difference(max("value")) AS "d" FROM "wtf_sensor" WHERE {where} GROUP BY time(1m), "gpuIndex", "reading")' + $(if ($PerGpu) { ' GROUP BY "gpuIndex"' })) $Alias
}

# ------------------------------------------------------------------ what is left
function Get-UnplacedSensor {
    <# The profile's readings no query covers so far, hidden ones too: all, or those of a component and unit. #>
    param([string]$Component, [string]$Unit)
    foreach ($i in $(if ($Component) { $script:Index["$Component|$Unit"] } else { $script:Items })) { if (-not $script:Placed.Contains($i.Key)) { $i } }
}
function Get-SilentSensor {
    <#
    The readings to list by name because no panel shows them: the ones no panel is about, and those whose panels all went
    with the hidden sensors. Not the ones of a panel hidden itself. -Record: Get-PanelRecord, after the last panel.
    #>
    param([Parameter(Mandatory)][Collections.IDictionary]$Record)
    $has = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($panel in $Record.Values) { if ($panel.State -cne 'gone') { foreach ($id in $panel.Sensors) { $null = $has.Add($id) } } }
    $script:Items | Where-Object { -not $_.Hidden -and -not $has.Contains($_.Id) }
}
function Get-SensorDevice {
    <# The devices (component and sensor) of these components that have readings no query covers, in the profile's order. #>
    param([Parameter(Mandatory)][string[]]$Component)
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($c in $Component) {
        foreach ($i in Get-UnplacedSensor) {
            if ($i.Component -ceq $c -and $seen.Add("$c`n$($i.Sensor)")) {
                $name = Get-SensorDisplayName $i.SensorName
                [pscustomobject]@{ Component = $c; Sensor = $i.Sensor; Name = $(if ($name.Trim()) { $name } else { ConvertTo-PanelText $i.Sensor }) }
            }
        }
    }
}
function Get-DeviceSensorSet([Parameter(Mandatory)]$Device, [Parameter(Mandatory)][string]$Unit) {
    <# The readings of a device in one unit that no query covers. #>
    New-SensorSet @(Get-UnplacedSensor $Device.Component $Unit | Where-Object { $_.Sensor -ceq $Device.Sensor }) -Restrict 'sensor'
}
function Get-RemainingSensorSet([Parameter(Mandatory)][string]$Component, [Parameter(Mandatory)][string]$Unit) {
    <# Everything of a component and unit no query covers, one set per combination of tags; nothing when none of it had a value. #>
    $left = @(Get-UnplacedSensor $Component $Unit)
    if ($left.HasValue -notcontains $true) { return }
    $all = $script:Index["$Component|$Unit"]
    $groups = New-Object 'Collections.Generic.SortedDictionary[string,Collections.Generic.List[object]]' ([StringComparer]::Ordinal)
    foreach ($name in Get-OrdinalUnique $left.Reading) {
        $same = @($all | Where-Object { $_.Reading -ceq $name }); $mine = @($left | Where-Object { $_.Reading -ceq $name })
        $keys = @(Get-OrdinalUnique @($same | ForEach-Object { $_.Tags.Keys }))
        # Part of a reading's instances are in a panel already: only the others here.
        $restrict = @(if (@(Get-OrdinalUnique $same.Key).Count -gt @(Get-OrdinalUnique $mine.Key).Count) {
            @($keys | Where-Object { $k = $_; $script:NotGrouped -cnotcontains $k -and $k -cne 'gpuIndex' -and -not @($mine | Where-Object { -not $_.Tags.ContainsKey($k) }).Count }) + 'sensor' })
        $id = ($keys -join ',') + '|' + $(if ($restrict.Count) { $name })
        if (-not $groups.ContainsKey($id)) { $groups[$id] = New-Object 'Collections.Generic.List[object]' }
        $groups[$id].Add([pscustomobject]@{ Items = $mine; Restrict = $restrict })
    }
    foreach ($g in $groups.Values) {
        $set = New-SensorSet @($g | ForEach-Object { $_.Items }) -Restrict @($g[0].Restrict)
        $set.ShowTags = @($g[0].Restrict | Where-Object { $_ -cne 'sensor' })      # the instances another panel does not show: say which
        $set.HasValue = $true      # the panel has values; a reading still without one joins it when it reports
        $set
    }
}

# ------------------------------------------------------------------ the list of sensors to choose from
function Get-GroupName([string]$Component, [string]$Sensor, [string[]]$SensorNames) {
    <# A device as a person would look for it: what it is, and its name. One device can have several names at the source ("CPU [#0]: X", "CPU [#0]: X: Enhanced"): the shortest, less what is in front. #>
    $name = ''
    foreach ($n in $SensorNames) {
        $text = (Get-SensorDisplayName $n -Plain) -creplace '^((CPU|GPU|dGPU|iGPU|DDR\d* DIMM) \[#\d+\]|System): ', ''
        if ($Component -ceq 'board') { $text = $text -replace '\s*\([^()]*\)$', '' }      # the chip that measures
        if ($text.Trim() -and (-not $name -or $text.Length -lt $name.Length)) { $name = $text.Trim() }
    }
    $index = if ($Sensor -match '\[(\d+)\]$') { " $($Matches[1])" }
    $kind = switch -CaseSensitive ($Component) {
        'cpu' { "CPU$index"; break } 'gpu' { "GPU$index"; break } 'dimm' { "DIMM$index"; break } 'board' { 'Motherboard'; break } 'drive' { 'Drive'; break }
        'network' { 'Network'; break } 'psu' { 'Power supply'; break } 'battery' { 'Battery'; break }
        # The memory as a whole, and what the system says about it: there is one of each, and its name says no more.
        'memory' { return 'Memory' } 'system' { return $script:SystemName }
    }
    (@($kind, $name) | Where-Object { $_ }) -join ' - '
}
function Set-DistinctName([object[]]$Entries) {
    <#
    Gives the sensors of one device that share a name and a unit names that tell them apart: with the instance tags
    that differ, else the reading in plain words or the source's name for the device, and last a number.
    #>
    foreach ($same in $Entries | Group-Object -CaseSensitive { "$($_.name)`n$($_.unit)" } | Where-Object Count -GT 1) {
        $items = @($same.Group | ForEach-Object { $_.Item })
        $keys = @(@($script:TagText.Keys) + @(Get-OrdinalUnique @($items | ForEach-Object { $_.Tags.Keys })) | Select-Object -Unique |
                Where-Object { $_ -cne 'hwinfoReading' -and $script:NotGrouped -cnotcontains $_ })
        $extra = @($items | ForEach-Object { , (New-Object 'Collections.Generic.List[string]') })
        $n = 1
        foreach ($key in $keys + '(reading)' + '(device)') {
            if ($n -eq $items.Count) { break }
            $text = @(foreach ($i in $items) {
                if ($key -ceq '(reading)') { "$(ConvertTo-ReadingText $i.Reading)" }
                elseif ($key -ceq '(device)') { Get-SensorDisplayName $i.SensorName -Plain }
                elseif (-not $i.Tags.ContainsKey($key)) { '' }
                else { Expand-SeriesAlias $(if ($script:TagText.Contains($key)) { $script:TagText[$key] } else { "$key `$tag_$key" }) $i }
            })
            $more = @(for ($i = 0; $i -lt $items.Count; $i++) { ($extra[$i] -join ', ') + "`n" + $text[$i] })
            $more = @(Get-OrdinalUnique $more).Count
            if ($more -le $n) { continue }
            $n = $more
            for ($i = 0; $i -lt $items.Count; $i++) { if ($text[$i]) { $extra[$i].Add($text[$i]) } }
        }
        $used = @{}
        for ($i = 0; $i -lt $items.Count; $i++) {
            $text = $extra[$i] -join ', '
            $used[$text] = 1 + $used[$text]
            if ($used[$text] -gt 1) { $text = (@($text, "#$($used[$text])") | Where-Object { $_ }) -join ' ' }      # HWiNFO lists some readings twice
            if ($text) { $same.Group[$i].name = "$($same.Group[$i].name) ($text)" }
        }
    }
}
function Get-SensorCatalog {
    <#
    Every sensor of the profiles once, hidden or not: id, group (the device), name (the source's own, longer where a device
    has it more than once), unit, hasValue. By device, then in the order of the readings and their numbers. -GameKind: ids
    of the games' readings and their ProcessReadings entry; they were seen, so they have a value.
    #>
    param([Collections.IDictionary]$GameKind = @{})
    $seen = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $devices = New-Object 'Collections.Specialized.OrderedDictionary' ([StringComparer]::Ordinal)
    foreach ($i in $script:Items) {
        if ($seen.ContainsKey($i.Id)) { if ($i.HasValue) { $seen[$i.Id].hasValue = $true }; continue }      # the same sensor of another PC
        $name = ($i.ReadingName -replace '\s+', ' ').Trim()
        $entry = [pscustomobject]@{ id = $i.Id; group = ''; name = $(if ($name) { $name } else { ConvertTo-ReadingText $i.Reading }); unit = $script:UnitText[$i.Unit]; hasValue = $i.HasValue; Item = $i }
        $seen[$i.Id] = $entry
        $d = "$('{0:d2}' -f [Array]::IndexOf($ReadingComponents, $i.Component))|$($i.Sensor)"
        if (-not $devices.Contains($d)) { $devices[$d] = New-Object 'Collections.Generic.List[object]' }
        $devices[$d].Add($entry)
    }
    $sort = {
        param([object[]]$Of, [string[]]$By)
        # 2 before 10: every number with at least 8 digits (seven zeros in front, less the ones it does not need).
        $keys = [string[]]@(foreach ($text in $By) { [regex]::Replace([regex]::Replace($text, '(\d+)', '0000000$1'), '(?<!\d)0{1,7}(?=\d{8})', '') })
        [Array]::Sort([Array]$keys, [Array]$Of, [Collections.IComparer][StringComparer]::Ordinal)
        , $Of
    }
    $groups = @{}
    foreach ($d in (& $sort @($devices.Keys) @($devices.Keys))) {
        $entries = & $sort $devices[$d].ToArray() $devices[$d].id
        $first = $entries[0].Item
        $group = Get-GroupName $first.Component $first.Sensor @(Get-OrdinalUnique @($entries | ForEach-Object { $_.Item.SensorName }))
        if (-not $group -or $groups.ContainsKey($group)) { $group = "$group ($($first.Sensor))".Trim() }      # two devices with one name
        $groups[$group] = $true
        Set-DistinctName $entries
        foreach ($e in $entries) { [ordered]@{ id = $e.id; group = $group; name = $e.name; unit = $e.unit; hasValue = $e.hasValue } }
    }
    foreach ($id in Get-OrdinalUnique @($GameKind.Keys)) {
        [ordered]@{ id = $id; group = 'Games'; name = (ConvertTo-ReadingText $GameKind[$id].reading); unit = $script:UnitText[$GameKind[$id].unit]; hasValue = $true }
    }
}

# ------------------------------------------------------------------ parts of the dashboard
function Get-GpuVariable([object[]]$SensorProfile) {
    <# The $gpu dropdown: a GPU's index. One PC: its GPUs by name, the primary one first. Several: the indexes of the PC picked. None without GPU readings. #>
    $shown = @($script:Items | Where-Object { $_.Component -ceq 'gpu' -and -not $_.Hidden })
    if (-not $shown.Count) { return }
    if ($SensorProfile.Count -gt 1) {
        return New-QueryVariable 'gpu' 'GPU' 'SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "gpuIndex" WHERE "host" =~ /^$host$/ AND "component" = ''gpu''' -Refresh 2
    }
    $p = $SensorProfile[0]
    $index = @($shown | ForEach-Object { $_.Tags['gpuIndex'] } | Select-Object -Unique)      # not a GPU whose sensors are all hidden
    $gpus = @(@($p.Gpus | Where-Object { $_.GpuIndex -eq $p.Gpu.GpuIndex }) + @($p.Gpus | Where-Object { $_.GpuIndex -ne $p.Gpu.GpuIndex }) | Where-Object { $index -ccontains "$($_.GpuIndex)" } | ForEach-Object {
            # Grafana reads "text : value, text : value", and fills in $x: none of those characters in a name.
            [pscustomobject]@{ Text = "GPU $($_.GpuIndex) - $("$($_.Name)" -replace '[,:\\$\[\]{}]', ' ' -replace '\s+', ' ')".Trim(' ', '-'); Value = "$($_.GpuIndex)" } })
    New-CustomVariable 'gpu' 'GPU' $gpus
}
function Set-StableOrder($Dashboard) {
    <# Sorts the properties of every field override by id: the shared panels write some from plain hashtables, whose order can differ from run to run. #>
    foreach ($panel in $Dashboard.panels | ForEach-Object { $_; $_.panels } | Where-Object { $_ -and $_.fieldConfig }) {
        foreach ($o in $panel.fieldConfig.overrides) {
            $keys = [string[]]@($o.properties | ForEach-Object { $_.id }); $props = [object[]]@($o.properties)
            [Array]::Sort([Array]$keys, [Array]$props, [Collections.IComparer][StringComparer]::Ordinal)
            $o.properties = $props
        }
    }
}

Export-ModuleMember -Function Get-GpuVariable, Set-StableOrder, Initialize-SensorQuery, SR, SQ, SVal, Get-FirstSensorSet, Join-SameName, SetQ, Get-GameFilter, Get-LinkErrorQuery, Get-NameOverride, Get-UnplacedSensor, Get-SilentSensor, Get-SensorDevice,
    Get-DeviceSensorSet, Get-RemainingSensorSet, Get-SensorCatalog, Get-SensorMatch, ConvertTo-SensorRegexText, ConvertTo-PanelText, Get-SensorDisplayName
