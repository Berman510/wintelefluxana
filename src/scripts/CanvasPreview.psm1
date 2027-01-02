# Example values for the canvas overview's preview: a made-up PC state, never a measurement. Readings get their values here, and
# everything that follows from readings (states, pin averages, totals, peaks) is worked out from those with the same checks the
# real queries use (CanvasModel.psm1), so an example cannot contradict itself. tests/Invoke-CanvasCheck.ps1 also writes these
# values to a test database, where the real queries have to give the same picture.

# What an example can show: Set holds [regex on a reading's key, value or $null for none]; the first match counts.
$script:Scenes = @{
    Normal = @{}
    Warning = @{ Set = @(@('^gpu\|gpu\[0\]\|gpu_temperature\|', 82), @('^gpu\|gpu\[0\]\|gpu_hot_spot', 94), @('^gpu\|gpu\[0\]\|gpu_memory_junction', 92), @('^gpu\|gpu\[0\]\|gpu_memory_chip.*channel=a0', 92), @('^gpu\|gpu\[0\]\|(performance_limit|throttle_reason)_thermal', 1), @('wireview.*\|pin_3_current', 9.6)); Events = @(1, 1, 1) }
    NoGame = @{ Game = $false }
    Missing = @{ MissingEvery = 3 }
    Stale = @{ Telemetry = 'stale' }
    Paused = @{ Telemetry = 'paused' }
    Historical = @{ Telemetry = 'past' }
    NoDataThen = @{ Telemetry = 'off' }
    Idle = @{ Game = $false; Set = @(@('^gpu\|.*\|gpu_fan_(speed|duty)', 0), @('^gpu\|gpu\[0\]\|gpu_temperature\|', 41), @('^gpu\|gpu\[0\]\|gpu_hot_spot', 47), @('^gpu\|gpu\[0\]\|gpu_memory_(junction|chip)', 46), @('^gpu\|gpu\[0\]\|gpu_core_usage', 3), @('^gpu\|.*\|gpu_core_clock', 210), @('^cpu\|.*\|cpu_total_usage', 4), @('^cpu\|.*celsius', 42), @('^cpu\|.*(package|ppt).*watt', 24), @('^cpu\|.*mhz', 1950), @('^gpu\|gpu\[0\]\|gpu_memory_usage', 5), @('^gpu\|gpu\[0\]\|gpu_memory_used', 1717986918), @('limit_power|reason_power', 0), @('wireview.*\|pin_1_current', 0.9), @('wireview.*\|pin_\d+_current', 0.3)) }
    Balanced = @{ Set = @(@('wireview.*\|pin_1_current', 9.5), @('wireview.*\|pin_\d+_current', 9.4)) }
    SecondGpu = @{ Set = @(@('^gpu\|gpu\[2\]\|gpu_memory_junction', 104), @('^gpu\|gpu\[2\]\|gpu_temperature\|', 78), @('^gpu\|gpu\[2\]\|gpu_hot_spot', 88)) }
    HiddenDrive = @{ Set = @(, @('^drive\|drive\[H:\]\|drive_temperature', 74)) }
    Many = @{ Set = @(@('^cpu\|.*(package|core_max).*celsius', 88), @('^gpu\|gpu\[0\]\|gpu_memory_junction', 93), @('^gpu\|gpu\[0\]\|gpu_memory_chip', 91), @('^dimm\|.*celsius', 63), @('^drive\|drive\[C:\]\|drive_temperature', 64), @('^system\|.*system_memory_load', 88)); Events = @(0, 2, 1) }
    Benchmark = @{ Benchmark = 'Running' }
    LongNames = @{ GameName = 'the-very-long-title-of-an-example-game-definitive-edition-win64-shipping.exe' }
    Part = @{ Missing = '^(gpu|dimm)\|' }
    NoSource = @{ Telemetry = 'none' }
    SilentDrive = @{ Missing = '^drive\|drive\[D:\]\|' }
    SilentPin = @{ Missing = 'wireview.*\|pin_3_current' }
    Ahead = @{ Telemetry = 'ahead' }
    CaptureFailed = @{ Game = $false; Errors = $true }
}
function Get-CanvasSceneName { @($script:Scenes.Keys | Sort-Object) }
function Get-CanvasScene([Parameter(Mandatory)][string]$Name) { $s = $script:Scenes[$Name]; if ($null -eq $s) { throw "There is no example '$Name'." }; $s }

# Bits of the telemetry queries' answers, as negative numbers: what is known about the moment shown (New-CanvasDashboard.ps1).
$script:TelemetryBit = @{ Agent = 1; Collector = 2; Values = 4; Past = 8; Later = 16; Paused = 32; Ahead = 64 }
function Get-TelemetryBit { $script:TelemetryBit }
function Get-CanvasTelemetryCode([string]$Kind) {
    $b = $script:TelemetryBit
    switch ($Kind) { '' { - ($b.Collector + $b.Values) } 'past' { - ($b.Collector + $b.Values + $b.Past) } 'off' { - $b.Later } 'paused' { - $b.Paused } 'silent' { - $b.Collector } 'agent' { - $b.Agent } 'ahead' { - $b.Ahead } }
}
function Get-CanvasTelemetryWord([int]$Code) {
    <# What a code means: the short word, its colour, the PC's state in its place when there are no values, and one sentence. #>
    $b = $script:TelemetryBit; $n = - $Code; $has = { param($Bit) ($n -band $b[$Bit]) -ne 0 }
    if (& $has 'Ahead') { return @('Range ahead', 'stale', 'Range ends later', 'The time range ends in the future. Choose one that ends now, such as "Last 1 hour".') }
    if (& $has 'Paused') { return @('Paused', 'stale', 'Collection paused', 'Collection was paused at this time.') }
    if ((& $has 'Values') -and (& $has 'Past')) { return @('Historical', 'text', 'Historical view', 'These are the values of the time selected, not of now.') }
    if (& $has 'Values') { return @('Current', 'healthy', 'No sensor values', 'The collector runs, but the sensors shown here give no values.') }
    if (& $has 'Collector') { return @('No readings', 'stale', 'No current data', 'The collector runs, but its sensor source gives no readings.') }
    if (& $has 'Agent') { return @('No collector', 'stale', 'No current data', 'Telegraf runs, but the sensor collector reports nothing.') }
    @('No data then', 'stale', 'No data at this time', 'Nothing was recorded at this time: PC off, asleep or not collecting.')
}

function Get-ReadingKey($Item) { (@($Item.Component, $Item.Sensor, $Item.Reading, $Item.Unit) + @($Item.Tags.Keys | ForEach-Object { "$_=$($Item.Tags[$_])" }) -join '|').ToLowerInvariant() }
function Get-KeyNumber([string]$Key) { $n = 0; foreach ($c in $Key.ToCharArray()) { $n = ($n * 31 + [int]$c) % 100003 }; $n }      # the same in every run, whatever else the PC has
function Get-Wobble([string]$Key) { ((Get-KeyNumber $Key) % 11 - 5) / 5 }      # -1 to 1

function Get-CanvasSampleValue {
    <# The value of one reading in a scene, $null for none. #>
    param([Parameter(Mandatory)]$Item, [Parameter(Mandatory)]$Scene, [int]$PrimaryGpu = 0)
    $key = Get-ReadingKey $Item
    foreach ($v in $Scene.Set) { if ($key -match $v[0]) { return $v[1] } }
    $w = Get-Wobble $key
    $r = $Item.Reading; $busy = $Item.Tags['gpuIndex'] -eq "$PrimaryGpu" -and $Item.Tags['gpuKind'] -ne 'integrated'
    switch ("$($Item.Component)|$($Item.Unit)") {
        'cpu|celsius' { if ($r -match 'package|core_max|tdie|tctl') { return 64 }; if ($r -match 'ccd') { return 61 }; return [math]::Round(54 + 5 * $w) }
        'cpu|watt' { if ($r -match 'package|ppt') { return 118 }; return 9.5 }
        'cpu|percent' { if ($r -match 'total') { return 38 }; if ($r -match 'max_thread') { return 71 }; if ($r -match 'limit') { return 52 }; return [math]::Round(38 + 20 * $w) }
        'cpu|mhz' { return [math]::Round(4850 + 90 * $w) }
        'gpu|celsius' {
            if (-not $busy) { if ($r -match 'hot_spot') { return 45 }; return 38 }
            if ($r -match 'hot_spot') { return 72 }; if ($r -match 'junction') { return 70 }; if ($r -match 'chip') { return [math]::Round(66 + 4 * $w) }; return 61
        }
        'gpu|watt' { if (-not $busy) { return 14 }; return 455 }
        'gpu|percent' { if (-not $busy) { return 0 }; if ($r -match 'core_usage|d3d') { return 96 }; if ($r -match 'fan') { return 48 }; return 62 }
        'gpu|mhz' { if (-not $busy) { return 210 }; return 2610 }
        'gpu|rpm' { if (-not $busy) { return 0 }; return [math]::Round(1480 + 30 * $w) }
        'gpu|bytes' { if (-not $busy) { return 536870912 }; return 21260088115 }
        'dimm|celsius' { return [math]::Round(42 + 2 * $w) }
        'dimm|watt' { return 1.2 }
        'dimm|bytes' { return 17179869184 }
        'drive|celsius' { return [math]::Round(44 + 4 * $w) }
        'drive|percent' { if ($r -match 'life') { return 96 }; if ($r -match 'used') { return 48 }; return 12 }
        'drive|bytes_per_second' { if ($Item.Tags['op'] -eq 'write') { return 1200000 }; return 4200000 }
        'board|celsius' { if ("$($Item.Tags['probe'])" -match 'vrm|mos') { return 48 }; if ("$($Item.Tags['probe'])" -match 'chipset|pch') { return 52 }; return 37 }
        'board|volt' { switch -Regex ("$($Item.Tags['rail'])") { '^12v' { return 12.08 } '^5v' { return 5.04 } '^3' { return 3.32 } }; return 1.05 }
        'network|bytes_per_second' { if ($Item.Tags['op'] -eq 'upload') { return 42000 }; return 310000 }
        'system|percent' { if ($r -match 'virtual') { return 44 }; return 52 }
        'psu|volt' { if ($r -match '12') { return 12.04 }; if ($r -match '5v') { return 5.01 }; return 3.31 }
        'psu|watt' { return 640 }
    }
    switch ($Item.Unit) {
        'rpm' { if ("$($Item.Tags['header'])|$r" -match 'pump|aio') { return 2400 }; return [math]::Round(980 + 80 * $w) }
        'ampere' { if ($r -match '^pin_(\d+)_current') { return @(6.0, 6.2, 6.1, 5.9, 6.3, 6.1)[([int]$Matches[1] - 1) % 6] } }
        'volt' { if ($r -match '^pin_(\d+)_voltage') { return @(12.06, 12.05, 12.05, 12.07, 12.04, 12.05)[([int]$Matches[1] - 1) % 6] }; return 1.05 }
        'celsius' { if ($r -match 'limit|threshold') { return 90 }; if ($r -match 'out') { return 36 }; return 38 }
    }
    if ($r -match 'limit_power|reason_power') { return $(if ($busy) { 1 } else { 0 }) }
    if ($r -match 'link_speed') { return 32 }
    if ($Item.Unit -eq 'percent') { return 40 }
    0
}
function Get-CanvasSample {
    <# Every reading's value in a scene: key -> value. Totals follow from the parts they are measured over. #>
    param([Parameter(Mandatory)][object[]]$Item, [Parameter(Mandatory)]$Scene, [int]$PrimaryGpu = 0)
    $out = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    foreach ($i in $Item) {
        $v = Get-CanvasSampleValue -Item $i -Scene $Scene -PrimaryGpu $PrimaryGpu
        if ($Scene.MissingEvery -and (Get-KeyNumber "$(Get-ReadingKey $i)?") % $Scene.MissingEvery -eq 0 -or $Scene.Missing -and (Get-ReadingKey $i) -match $Scene.Missing) { $v = $null }
        $out[$i.Id] = $v
    }
    $wire = @($Item | Where-Object { $_.Sensor -match 'wireview' })
    $of = { param($Rx) @($wire | Where-Object { $_.Reading -cmatch $Rx }) }
    $amps = @(& $of '^pin_\d+_current$' | ForEach-Object { Get-CanvasSampleValue $_ $Scene $PrimaryGpu } | Where-Object { $null -ne $_ })
    if ($amps.Count) {
        $total = ($amps | Measure-Object -Sum).Sum
        foreach ($i in & $of '^total_current$') { if ($null -ne $out[$i.Id]) { $out[$i.Id] = [math]::Round($total, 1) } }
        foreach ($i in & $of '^total_power$') { if ($null -ne $out[$i.Id]) { $out[$i.Id] = [math]::Round($total * 12.05) } }
        # The card also takes a little through its slot: its own figure is a different measurement and never less.
        foreach ($i in $Item | Where-Object { $_.Component -eq 'gpu' -and $_.Unit -eq 'watt' -and $_.Reading -cmatch '^gpu_power$' -and $_.Tags['gpuIndex'] -eq "$PrimaryGpu" }) { if ($null -ne $out[$i.Id]) { $out[$i.Id] = [math]::Round($total * 12.05 + 14) } }
    }
    , $out
}

function Test-CanvasCondition($Condition, $Value) { $null -ne $Value -and ($null -eq $Condition.From -or $Value -ge $Condition.From) -and ($null -eq $Condition.To -or $Value -lt $Condition.To) }
function Get-CanvasStateSample {
    <# The answers of the state and problem queries for these values: @{ Fields; Overall; Active } with Active the number of conditions that hold. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check, [Parameter(Mandatory)]$Sample, [Parameter(Mandatory)]$View)
    $fields = [ordered]@{}; $sum = 0; $known = 0; $of = 0; $active = @()
    $gpu = if ($View.Gpu) { "$($View.Gpu.Index)" } else { '' }
    $shown = { param($Set) @($Set.Shown | Where-Object { -not $Set.PerGpu -or $_.Tags['gpuIndex'] -eq $gpu }) }
    foreach ($c in $Check | Where-Object Measured) {
        $base = if ($c.Base) { $c.Base } else { $c.Conditions[0].Set }
        $has = @(& $shown $base | Where-Object { $null -ne $Sample[$_.Id] }).Count -gt 0
        $whole = $has -and -not @($c.Need | ForEach-Object { $_.Items } | Where-Object { $null -eq $Sample[$_.Id] }).Count
        if ($c.Base) { $of++; if ($whole) { $known++ } }
        $add = { param($Name, $Value) if ($fields.Contains($Name)) { $fields[$Name] += $Value } else { $fields[$Name] = $Value } }
        if ($has) { & $add "state|$($c.Part)" $(if ($whole -or -not $c.Base) { 0 } else { 0.0009765625 }) }
        if ($has) { foreach ($o in $c.Conditions | ForEach-Object { $_.Outline } | Where-Object { $_ } | Select-Object -Unique) { & $add "outline|$o" 0 } }
        foreach ($x in $c.Conditions) {
            $items = @(& $shown $x.Set)
            $values = @(if ($x.Moment) {
                $pins = @($items | ForEach-Object { $Sample[$_.Id] })
                if ($pins -notcontains $null) { $m = $pins | Measure-Object -Maximum -Minimum; , @($null, ($m.Maximum - $m.Minimum)) }
            } else { foreach ($i in $items) { , @($i, $Sample[$i.Id]) } })
            foreach ($v in $values) {
                if (-not (Test-CanvasCondition $x $v[1])) { continue }
                $sum += $x.Severity; & $add "state|$($c.Part)" $x.Severity; if ($x.Outline) { & $add "outline|$($x.Outline)" $x.Severity }
                $active += [pscustomobject]@{ Condition = $x; Item = $v[0]; Value = $v[1]; Order = (Get-CanvasIssueCode $x) + $v[1] * $(if ($x.Below) { -0.001 } else { 0.001 }) }
            }
        }
    }
    @{ Fields = $fields; Sum = $sum; Known = $known; Of = $of; Active = @($active | Sort-Object Order -Descending) }
}
function Get-CanvasPreviewValue {
    <#
    What every field of the canvas shows in a scene: field -> value, without the ones that show the words for a missing value.
    -Used, -Peaks: the readings behind fields (New-CanvasDashboard.ps1). -Field: the fields there are.
    #>
    param([Parameter(Mandatory)]$Scene, [Parameter(Mandatory)]$View, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check, [Parameter(Mandatory)]$Used, [Parameter(Mandatory)]$Peaks,
        [AllowEmptyCollection()][object[]]$Turning = @(), [Parameter(Mandatory)][string[]]$Field)
    $all = [ordered]@{}
    $set = { param($Name, $Value) if ($null -ne $Value) { $all[$Name] = $Value } }
    $events = if ($Scene.Events) { $Scene.Events } else { 0, 0, 0 }
    & $set 'gpu faults' $events[0]; & $set 'whea' $events[1]; & $set 'crashes' $events[2]
    & $set 'range game' $(if ($Scene.GameName) { $Scene.GameName } else { 'example-game.exe' }); & $set 'range fps' 138; & $set 'range low' 97; & $set 'range games' 2
    & $set 'coverage' $(if ($Scene.Telemetry -and $Scene.Telemetry -ne 'past') { 62 } else { 100 })
    & $set 'benchmark' 2; & $set 'link gen best' 5; & $set 'link width best' 16
    # Readings of the parts, and of what only a check needs.
    $items = [ordered]@{}
    foreach ($i in @($Used.Values) + @($Peaks.Values) + @($Turning) + @($Check | ForEach-Object { if ($_.Base) { $_.Base.Shown }; $_.Conditions | ForEach-Object { $_.Set.Shown } }) + @($View.Drives | ForEach-Object { $_.Temperature }) + @($View.Down) + @($View.Up)) { if ($i) { $items[$i.Id] = $i } }
    $primary = if ($View.Gpu) { $View.Gpu.Index } else { 0 }
    $sample = if ($items.Count) { Get-CanvasSample -Item @($items.Values) -Scene $Scene -PrimaryGpu $primary } else { @{} }
    foreach ($k in $Peaks.Keys) { $v = $sample[$Peaks[$k].Id]; if ($null -ne $v) { & $set $k ([math]::Round($v * 1.04 + 1)) } }
    $code = switch ($Scene.Telemetry) { 'stale' { $null } 'none' { $null } default { Get-CanvasTelemetryCode "$_" } }
    if ($Scene.Telemetry -eq 'none') { $all.Clear() }
    if ($Scene.Telemetry -eq 'stale') { foreach ($k in 'telemetry', 'state|all', 'issue') { $all[$k] = 'wtf_sensor' } }      # what the database answers with
    elseif ($null -ne $code) { & $set 'telemetry' $code }
    if ($Scene.Telemetry -and $Scene.Telemetry -ne 'past') {
        if ($null -ne $code) { & $set 'state|all' $code; & $set 'issue' $code }
        $out = [ordered]@{}; foreach ($k in $all.Keys) { if ($Field -ccontains $k) { $out[$k] = $all[$k] } }; return $out
    }

    foreach ($k in $Used.Keys) { & $set $k $sample[$Used[$k].Id] }
    & $set 'uptime' 273600; & $set 'link gen' 5; & $set 'link width' 16
    $total = 33285996544; $load = if ($View.Memory -and $View.Memory.Load) { $sample[$View.Memory.Load.Id] } else { 52 }
    & $set 'memory total' $total; if ($null -ne $load) { & $set 'memory used' ([math]::Round($total * $load / 100)) }
    foreach ($f in $Field | Where-Object { $_ -like 'drive full *' }) { & $set $f 48 }
    $max = { param($Of) $v = @($Of | Where-Object { $_ } | ForEach-Object { $sample[$_.Id] } | Where-Object { $null -ne $_ }); if ($v.Count) { ($v | Measure-Object -Maximum).Maximum } }
    & $set 'drives hottest' (& $max @($View.Drives | Select-Object -Skip $View.DrivesDrawn | ForEach-Object { $_.Temperature }))
    & $set 'net down' (& $max $View.Down); & $set 'net up' (& $max $View.Up)
    $known = @($Turning | Where-Object { $null -ne $sample[$_.Id] }); if ($known.Count) { & $set 'fans turning' @($known | Where-Object { $sample[$_.Id] -gt 0 }).Count }
    if ($View.WireView) {
        $pins = @($View.WireView.Pins | ForEach-Object { $sample[$_.Id] })
        if ($pins -notcontains $null) {
            $m = $pins | Measure-Object -Average -Maximum -Minimum
            & $set 'pin average' $m.Average; & $set 'pin highest' $m.Maximum; & $set 'pin lowest' $m.Minimum; & $set 'pin spread' ($m.Maximum - $m.Minimum)
            & $set 'pin deviation' $(if ($m.Average -ge 1) { 100 * [math]::Max($m.Maximum - $m.Average, $m.Average - $m.Minimum) / $m.Average } else { -1 })
        }
        $v = @($View.WireView.Voltages | ForEach-Object { $sample[$_.Id] } | Where-Object { $null -ne $_ }); if ($v.Count) { & $set 'pin volt low' ($v | Measure-Object -Minimum).Minimum }
    }
    foreach ($x in @('gpu thermal limit', '^(performance_limit|throttle_reason)_thermal$'), @('gpu power limit', '^(performance_limit|throttle_reason)_power$')) {
        if ($Field -cnotcontains $x[0]) { continue }
        # The power limit is in no check, and no reading on the canvas: asked for by its name.
        $flags = @(foreach ($u in 'count', 'none') { (SR gpu $u ($x[1].Trim('^$'))).Shown | Where-Object { $_ -and $_.Tags['gpuIndex'] -eq "$primary" } })
        if (-not $flags.Count) { continue }
        $s = Get-CanvasSample -Item $flags -Scene $Scene -PrimaryGpu $primary; $v = @($flags | ForEach-Object { $s[$_.Id] } | Where-Object { $null -ne $_ })
        if ($v.Count) { & $set $x[0] ($v | Measure-Object -Maximum).Maximum }
    }
    if ($Scene.Game -ne $false) { & $set 'game' $all['range game']; & $set 'fps now' 144; & $set 'fps low now' 101; & $set 'frame time now' 6.9 } elseif (-not $Scene.Errors) { & $set 'game' 0 }
    if ($Scene.Benchmark) { & $set 'benchmark' -1 }

    if (@($Check | Where-Object Measured).Count) {
        $s = Get-CanvasStateSample -Check $Check -Sample $sample -View $View
        foreach ($k in $s.Fields.Keys) { & $set $k $s.Fields[$k] }
        if ($s.Fields.Count) {
            & $set 'state|all' ($s.Sum + ($s.Of - $s.Known) * 0.001); & $set 'checks known' $s.Known
            & $set 'issue' ([math]::Ceiling(($s.Of - $s.Known) / 1000)); if ($s.Active.Count) { & $set 'issues more' ($s.Active.Count - 1) }
        } else { & $set 'state|all' $code; & $set 'issue' $code }
        if ($s.Active.Count) {
            $top = $s.Active[0]; & $set 'issue' $top.Order
            if ($top.Condition.Kind -ne 'flag') { & $set "issue $($top.Condition.Kind)" $top.Value }
            if ($top.Item) { & $set 'issue sensor' $top.Item.Sensor; & $set 'issue reading' $top.Item.Reading }
        }
    }
    $out = [ordered]@{}; foreach ($k in $all.Keys) { if ($Field -ccontains $k) { $out[$k] = $all[$k] } }
    $out
}
Export-ModuleMember -Function Get-CanvasSceneName, Get-CanvasScene, Get-TelemetryBit, Get-CanvasTelemetryCode, Get-CanvasTelemetryWord, Get-CanvasSample, Get-CanvasStateSample, Get-CanvasPreviewValue
