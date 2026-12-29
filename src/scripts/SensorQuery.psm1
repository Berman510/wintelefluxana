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
. (Join-Path $PSScriptRoot 'ReadingSchema.ps1')      # $ReadingComponents, $ReadingUnits

$script:Items = @()
$script:Index = @{}
$script:Placed = $null
$script:TF = ''
# The words around an instance tag in a series name, in the order they are used; other tags follow by their value.
$script:TagText = [ordered]@{ op = '$tag_op'; cpuIndex = 'CPU $tag_cpuIndex'; coreIndex = 'core $tag_coreIndex'; thread = 'T$tag_thread'; logicalIndex = 'thread $tag_logicalIndex'
    ccd = 'CCD $tag_ccd'; cstate = 'C$tag_cstate'; fan = 'fan $tag_fan'; chip = '$tag_chip'; lane = 'lane $tag_lane'; engine = '$tag_engine'; instance = '$tag_instance'
    rail = '$tag_rail'; probe = '$tag_probe'; header = '$tag_header'; dimmSlot = 'DIMM $tag_dimmSlot'; driveId = '$tag_driveId'; nicName = '$tag_nicName'; gpuIndex = 'GPU $tag_gpuIndex' }
$script:NotGrouped = @('gpuKind', 'addonVendor')      # they describe the device, they do not tell instances apart

# ------------------------------------------------------------------ names in queries and on screen
function Get-OrdinalUnique([string[]]$Values) {
    $set = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($v in $Values) { $null = $set.Add($v) }
    $set
}
function ConvertTo-SensorRegexText([string]$s) {
    # A literal inside an InfluxQL /regex/. "$" as \x24: a name with "$host" or "$timeFilter" in it would otherwise be
    # filled in by Grafana.
    [regex]::Replace($s, '[\\.+*?()|\[\]{}^/]', { param($m) '\' + $m.Value }).Replace('$', '\x24')
}
function Get-SensorMatch([string]$Key, [string[]]$Values) {
    <# "key" is one of the values: a quoted string for one, else (or when Grafana would fill part of it in) an anchored regex. #>
    if ($Values.Count -eq 1 -and $Values[0] -notmatch '\$|\[\[') { return '"' + $Key + '" = ' + (ConvertTo-InfluxText $Values[0]) }
    '"' + $Key + '" =~ /^(' + (@($Values | ForEach-Object { ConvertTo-SensorRegexText $_ }) -join '|') + ')$/'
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
function Get-SensorDisplayName([string]$Name) {
    <# A source's name of a device as people know it: without HWiNFO's prefix and a drive's serial number. #>
    $text = $Name -creplace '^(S\.M\.A\.R\.T\.|Drive|Network): ', ''
    if ($text -cne $Name) { $text = $text -replace '\s*\([^()]*\)(?=( \[[^\]]*\])?$)', '' }
    ConvertTo-PanelText $text
}

# ------------------------------------------------------------------ the profile's readings
function Initialize-SensorQuery {
    <# -SensorProfile: the 2.0 profiles (Read-SensorProfile) the dashboard is for. -TimeFilter: the WHERE clause of every query (time picker and host). #>
    param([Parameter(Mandatory)][object[]]$SensorProfile, [Parameter(Mandatory)][string]$TimeFilter)
    $script:TF = $TimeFilter; $script:Index = @{}
    $script:Placed = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    $pc = 0
    $script:Items = @(foreach ($p in $SensorProfile) {
        foreach ($r in $p.Readings) {
            $tags = New-Object 'Collections.Generic.SortedDictionary[string,string]' ([StringComparer]::Ordinal)
            if ($r.tags) { foreach ($t in $r.tags.PSObject.Properties) { $tags[$t.Name] = $t.Value } }
            [pscustomobject]@{ Pc = $pc; Component = $r.component; Sensor = $r.sensor; Reading = $r.reading; Unit = $r.unit; Tags = $tags; HasValue = [bool]$r.hasValue
                SensorName = "$($r.sourceSensorName)"; ReadingName = "$($r.sourceReadingName)"
                Key = (@($r.component, $r.sensor, $r.reading, $r.unit) + @($tags.Keys | ForEach-Object { "$_=$($tags[$_])" })) -join "`n" }
        }
        $pc++
    })
    foreach ($i in $script:Items) {
        $k = "$($i.Component)|$($i.Unit)"
        if (-not $script:Index.ContainsKey($k)) { $script:Index[$k] = New-Object 'Collections.Generic.List[object]' }
        $script:Index[$k].Add($i)
    }
}
function New-SensorSet([object[]]$Items, [string[]]$Restrict = @(), [switch]$AllGpus) {
    <# Readings of one component and unit for one query, and the filter that selects them. -Restrict: tags whose values are part of the filter. #>
    if (-not $Items.Count) { return @{ Items = @(); Names = @(); HasValue = $false; Where = ''; Keys = @(); ShowTags = @() } }
    $component = $Items[0].Component; $unit = $Items[0].Unit
    $names = @(Get-OrdinalUnique $Items.Reading)
    $where = @($script:TF, ('"component" = ' + (ConvertTo-InfluxText $component)), (Get-SensorMatch 'reading' $names), ('"unit" = ' + (ConvertTo-InfluxText $unit)))
    foreach ($key in $Restrict) {
        $values = if ($key -ceq 'sensor') { $Items.Sensor } else { $Items | ForEach-Object { $_.Tags[$key] } }
        $where += Get-SensorMatch $key @(Get-OrdinalUnique $values)
    }
    # The GPU picked in the dropdown, unless the query is for all of them.
    if ($component -ceq 'gpu' -and -not $AllGpus) { $where += '"gpuIndex" = ''${gpu}''' }
    # Every tag any reading of these names has, so also one that a filter left out stays a series of its own.
    $keys = @($script:Index["$component|$unit"] | Where-Object { $names -ccontains $_.Reading } | ForEach-Object { $_.Tags.Keys } | Where-Object { $script:NotGrouped -cnotcontains $_ })
    @{ Items = $Items; Names = $names; HasValue = [bool]@($Items | Where-Object HasValue).Count; Where = ($where -join ' AND ')
        Keys = @(Get-OrdinalUnique $keys); PerGpu = ($component -ceq 'gpu' -and -not $AllGpus); ShowTags = @() }
}
function SR([string]$Component, [string]$Unit, [string]$Reading, [Collections.IDictionary]$Tag = @{}, [string]$Sensor, [switch]$AllGpus) {
    <#
    The profile's readings of a component and unit whose whole name matches the regex -Reading, for SQ and SVal. -Tag:
    a tag's name and the regex its whole value matches. -Sensor: a regex for the source's sensor names and the 2.0 one.
    #>
    $found = @($script:Index["$Component|$Unit"] | Where-Object { $_ -and $_.Reading -cmatch "^(?:$Reading)\z" -and (-not $Sensor -or $_.Sensor -cmatch $Sensor) })
    foreach ($key in $Tag.Keys) { $found = @($found | Where-Object { $_.Tags.ContainsKey($key) -and $_.Tags[$key] -cmatch "^(?:$($Tag[$key]))\z" }) }
    New-SensorSet $found -Restrict (@($Tag.Keys | Sort-Object) + @(if ($Sensor) { 'sensor' })) -AllGpus:$AllGpus
}
function Get-FirstSensorSet([string]$Component, [string]$Unit, [string[]]$Reading) {
    <# For a value several readings can give (CPU power): the set of the first one each PC (and each of its GPUs) has a value for. #>
    $wanted = @{}      # reading -> the GPUs it is for
    $all = @($script:Index["$Component|$Unit"] | Where-Object { $_ -and $_.HasValue -and $Reading -ccontains $_.Reading })
    foreach ($device in ($all | Group-Object { "$($_.Pc)|" + $(if ($Component -ceq 'gpu') { $_.Tags['gpuIndex'] }) })) {
        $name = @($Reading | Where-Object { $device.Group.Reading -ccontains $_ })[0]
        $wanted[$name] = @($wanted[$name]) + @($device.Group[0].Tags['gpuIndex']) | Where-Object { $_ }
    }
    foreach ($name in $Reading) {
        if (-not $wanted.ContainsKey($name)) { continue }
        # GPUs with different readings: each query only for its own GPUs, or one that has both would show two values.
        $tag = if ($Component -ceq 'gpu' -and $wanted.Count -gt 1) { @{ gpuIndex = (@($wanted[$name] | Sort-Object -Unique | ForEach-Object { [regex]::Escape($_) }) -join '|') } } else { @{} }
        SR $Component $Unit ([regex]::Escape($name)) -Tag $tag
    }
}

# ------------------------------------------------------------------ queries
function Join-SameName($Set) {
    <# The set with readings of one name on one device as one series, where a source lists the same thing more than once. #>
    if ($Set.HasValue) { $Set.Keys = @($Set.Keys | Where-Object { $_ -cne 'hwinfoReading' }) }
    $Set
}
function Get-SensorWhere($Set) {
    <# The filter of a set, for a query SQ and SVal do not cover. Its readings count as placed. #>
    foreach ($i in $Set.Items) { $null = $script:Placed.Add($i.Key) }
    $Set.Where
}
function Get-TagValue($Item, [string]$Key) { if ($Key -ceq 'sensor') { $Item.Sensor } elseif ($Key -ceq 'reading') { $Item.Reading } elseif ($Item.Tags.ContainsKey($Key)) { $Item.Tags[$Key] } else { '' } }
function Expand-SeriesAlias([string]$Alias, $Item) { [regex]::Replace($Alias, '\$tag_(\w+)', { param($m) Get-TagValue $Item $m.Groups[1].Value }) }
function Get-SeriesAlias($Set, $Label) {
    <# The series' name: the label (or the reading's name) and as many instance tags as it takes to tell the series apart. #>
    $alias = if ($null -eq $Label) { '$tag_reading' } else { "$Label" }
    if ($null -ne $Label -and "$Label" -notmatch '\$tag_reading' -and $Set.Names.Count -gt 1) { $alias = "$alias `$tag_reading".Trim() }
    # One PC at a time is shown, and one GPU unless the query is for all.
    $scope = { param($i) "$($i.Pc)|" + $(if ($Set.PerGpu) { $i.Tags['gpuIndex'] }) }
    $distinct = { param($a) @(Get-OrdinalUnique @($Set.Items | ForEach-Object { (& $scope $_) + '|' + (Expand-SeriesAlias $a $_) })).Count }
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
    foreach ($i in $Set.Items) {
        $raw = Expand-SeriesAlias $Alias $i
        $name = [regex]::Replace((ConvertTo-PanelText $Alias.Replace('$tag_', "`0")), "`0(\w+)", {
            param($m)
            switch -CaseSensitive ($m.Groups[1].Value) {
                { $_ -cin 'rail', 'probe', 'header' } { ConvertTo-PanelText $i.ReadingName; break }
                'reading' {
                    $names = @(Get-OrdinalUnique @($Set.Items | Where-Object { $_.Reading -ceq $i.Reading } | ForEach-Object { $_.ReadingName }))
                    if ($names.Count -eq 1 -and $names[0]) { ConvertTo-PanelText $names[0] } else { ConvertTo-ReadingText $i.Reading }
                    break
                }
                { $_ -cin 'driveId', 'sensor' } { Get-SensorDisplayName $i.SensorName; break }
                default { ConvertTo-PanelText (Get-TagValue $i $_) }
            }
        })
        if ($friendly.ContainsKey($raw) -and $friendly[$raw] -cne $name) { $spoiled[$raw] = $true }      # two PCs name it differently
        $friendly[$raw] = $name
    }
    $taken = @($friendly.Values | Group-Object -CaseSensitive | Where-Object Count -GT 1 | ForEach-Object Name)
    foreach ($raw in $friendly.Keys) {
        if ($raw -cne $friendly[$raw] -and $friendly[$raw].Trim() -and -not $spoiled.ContainsKey($raw) -and $taken -cnotcontains $friendly[$raw]) { , @($raw, $friendly[$raw]) }
    }
}
function New-SensorQuery([string]$Agg, $Set, $Label, [string]$Scale, [string]$Group) {
    if (-not $Set.HasValue) { return Q '' '' $false }
    $alias = if ($Group -ceq 'one') { "$Label" } else { Get-SeriesAlias $Set $Label }
    # Grafana fills in a tag in a name only when the query groups by it.
    $keys = @('sensor') + $(if ($Set.Names.Count -gt 1 -or $alias -cmatch '\$tag_reading\b') { 'reading' }) + $Set.Keys | Where-Object { $_ }
    $tags = @($keys | ForEach-Object { '"' + $_ + '"' }) -join ', '
    $by = switch ($Group) { 'series' { " GROUP BY time(`$__interval), $tags fill(null)" } 'instance' { " GROUP BY $tags" } default { '' } }
    $q = Q ("SELECT $Agg(""value"")$Scale FROM ""wtf_sensor"" WHERE $(Get-SensorWhere $Set)$by") $alias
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
    The filter for the games among the PresentMon readings (HWiNFO only), by the process tag: a stored series' sensor
    carries the process name, so no query selects by it. -SensorProfile: each one's PresentMon.Exclude is left out.
    #>
    $exclude = @(@($SensorProfile | ForEach-Object { $_.PresentMon.Exclude }) + @(Get-DefaultPresentMonExclude) | Where-Object { $_ } | Select-Object -Unique |
            ForEach-Object { [regex]::Replace($_, '\\.|/', { param($m) if ($m.Value -eq '/') { '\/' } else { $m.Value } }) }) -join '|'
    '"process" =~ /\.exe$/ AND "process" !~ /^(' + $exclude + ')\.exe$/'
}

# ------------------------------------------------------------------ what is left
function Get-UnplacedSensor { <# The profile's readings no query covers so far. #> param() $script:Items | Where-Object { -not $script:Placed.Contains($_.Key) } }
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
    New-SensorSet @(Get-UnplacedSensor | Where-Object { $_.Component -ceq $Device.Component -and $_.Sensor -ceq $Device.Sensor -and $_.Unit -ceq $Unit }) -Restrict 'sensor'
}
function Get-RemainingSensorSet([Parameter(Mandatory)][string]$Component, [Parameter(Mandatory)][string]$Unit) {
    <# Everything of a component and unit no query covers, one set per combination of tags; nothing when none of it had a value. #>
    $left = @(Get-UnplacedSensor | Where-Object { $_.Component -ceq $Component -and $_.Unit -ceq $Unit })
    if (-not @($left | Where-Object HasValue).Count) { return }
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

# ------------------------------------------------------------------ parts of the dashboard
function Get-GpuVariable([object[]]$SensorProfile) {
    <# The $gpu dropdown: a GPU's index. One PC: its GPUs by name, the primary one first. Several: the indexes of the PC picked. None without GPU readings. #>
    if (-not @($script:Items | Where-Object { $_.Component -ceq 'gpu' }).Count) { return }
    if ($SensorProfile.Count -gt 1) {
        return New-QueryVariable 'gpu' 'GPU' 'SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "gpuIndex" WHERE "host" =~ /^$host$/ AND "component" = ''gpu''' -Refresh 2
    }
    $p = $SensorProfile[0]
    $gpus = @(@($p.Gpus | Where-Object { $_.GpuIndex -eq $p.Gpu.GpuIndex }) + @($p.Gpus | Where-Object { $_.GpuIndex -ne $p.Gpu.GpuIndex }) | ForEach-Object {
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

Export-ModuleMember -Function Get-GpuVariable, Set-StableOrder, Initialize-SensorQuery, SR, SQ, SVal, Get-FirstSensorSet, Join-SameName, Get-SensorWhere, Get-GameFilter, Get-NameOverride, Get-UnplacedSensor, Get-SensorDevice,
    Get-DeviceSensorSet, Get-RemainingSensorSet, Get-SensorMatch, ConvertTo-SensorRegexText, ConvertTo-PanelText, Get-SensorDisplayName
