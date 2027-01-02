# The All PCs overview (New-OverviewDashboard.ps1) and the alert rules (New-GrafanaAlerts.ps1) for 1.x PCs (measurement
# hwinfo) and 2.0 PCs (wtf_sensor, wtf_collector_health) on one server. That they answer as they should with real servers
# and Grafana is checked by Invoke-Integration.ps1. ASCII on purpose (Windows PowerShell 5.1).

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force

    $script:OverviewPath = Join-Path $TestDrive 'overview.json'
    & (Join-Path $script:Repo 'src\scripts\New-OverviewDashboard.ps1') -OutFile $script:OverviewPath 6>$null | Out-Null
    $script:Overview = [IO.File]::ReadAllText($script:OverviewPath) | ConvertFrom-Json
    function Get-OverviewPanel([int]$Id) { @($script:Overview.panels | Where-Object id -eq $Id)[0] }

    $script:Runs = 0
    function Get-Rule([hashtable]$Options = @{}) {
        $script:Runs++
        $out = Join-Path $TestDrive "alerts$($script:Runs).yaml"
        & (Join-Path $script:Repo 'src\scripts\New-GrafanaAlerts.ps1') -DatasourceUid 'ds' -OutFile $out @Options 6>$null | Out-Null
        $doc = ((Get-Content -LiteralPath $out | Where-Object { $_ -notmatch '^#' }) -join "`n") | ConvertFrom-Json
        $doc.groups[0].rules | ForEach-Object { $_ }
    }
    $script:Rules = @(Get-Rule @{ WireView = $true; ExpectOnline = $true })
    function Get-RuleByUid([string]$Uid) { @($script:Rules | Where-Object uid -ceq $Uid)[0] }

    # Readings under both names: the reference PC's (examples/transition-map.json), a WireView, a game, and the 12 V and
    # AMD graphics card names the reference PC has none of. Old: the 1.x point. New: the 2.0 reading.
    function New-Pair([string]$SensorName, [string]$ReadingName, [string]$Field, $New) { [pscustomobject]@{ Sensor = $SensorName; Reading = $ReadingName; Field = $Field; New = $New } }
    $map = [IO.File]::ReadAllText((Join-Path $script:Repo 'examples\transition-map.json')) | ConvertFrom-Json
    $script:Pairs = @(foreach ($e in $map.entries) {
            $tags = @{}; foreach ($p in $e.tags.PSObject.Properties) { $tags[$p.Name] = $p.Value }
            New-Pair $e.sensorName $e.readingName $e.field (New-SensorReading $e.component $e.sensor $e.reading $e.unit $tags $e.sensorName $e.readingName 'hwinfo')
            if ($tags.ContainsKey('process')) {
                $tags.process = 'synthetic-game.exe'
                New-Pair 'PresentMon [synthetic-game.exe]' $e.readingName $e.field (New-SensorReading $e.component 'other[presentmon_synthetic_game_exe]' $e.reading $e.unit $tags 'x' $e.readingName 'hwinfo')
            }
        })
    foreach ($w in ([IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\wireview-pro-ii-readings.json')) | ConvertFrom-Json)) {
        if ($w.Field -ne 'current') { continue }
        $name = ($w.Reading.ToLowerInvariant() -replace '[^a-z0-9]+', '_').Trim('_')
        if (-not $name.EndsWith('current')) { $name += '_current' }
        $script:Pairs += New-Pair $w.Sensor $w.Reading 'current' (New-SensorReading 'other' 'other[thermal_grizzly_wireview_pro_ii]' $name 'ampere' @{} $w.Sensor $w.Reading 'hwinfo')
    }
    $gpu = @{ gpuIndex = '0'; gpuKind = 'discrete' }
    $script:Pairs += New-Pair 'Test PSU' '+12V' 'volt' (New-SensorReading 'psu' 'psu[test]' '12v_voltage' 'volt' @{} 'Test PSU' '+12V' 'hwinfo')
    $script:Pairs += New-Pair 'dGPU [#0]: Test' 'GPU 16-pin HVPWR Voltage' 'volt' (New-SensorReading 'gpu' 'gpu[0]' 'gpu_16_pin_hvpwr_voltage' 'volt' $gpu 'x' 'x' 'hwinfo')
    $script:Pairs += New-Pair 'dGPU [#0]: Test' 'GPU ASIC Power' 'power' (New-SensorReading 'gpu' 'gpu[0]' 'gpu_asic_power' 'watt' $gpu 'x' 'x' 'hwinfo')
    $script:Pairs += New-Pair 'dGPU [#0]: Test' 'Total Board Power (TBP)' 'power' (New-SensorReading 'gpu' 'gpu[0]' 'total_board_power_tbp_power' 'watt' $gpu 'x' 'x' 'hwinfo')

    function Test-OneXMatch([string]$Query, $Pair) {
        # What a query on hwinfo reads: its field, its sensorName filters (all) and its readingName filters (any).
        if ($Pair.Field -cne [regex]::Match($Query, '^SELECT \w+\("(\w+)"\) FROM "hwinfo"').Groups[1].Value) { return $false }
        foreach ($m in [regex]::Matches($Query, '"sensorName" (=~|!~) /((?:[^/\\]|\\.)*)/')) {
            if ([regex]::IsMatch($Pair.Sensor, $m.Groups[2].Value) -ne ($m.Groups[1].Value -eq '=~')) { return $false }
        }
        $names = @([regex]::Matches($Query, '"readingName" =~ /((?:[^/\\]|\\.)*)/') | Where-Object { [regex]::IsMatch($Pair.Reading, $_.Groups[1].Value) }).Count -gt 0
        $exact = [regex]::Match($Query, '"readingName" = ''([^'']*)''')
        if ($exact.Success) { $exact.Groups[1].Value -ceq $Pair.Reading } else { $names }
    }
    function Test-TwoMatch([string]$Query, $Pair) {
        # Read-SensorQuery reads filters joined by AND: an (a OR b) group is taken one branch at a time.
        # So is ("source" = 'kernel' OR (a AND b)), the games of a Linux PC and those of a Windows PC.
        $or = [regex]::Match($Query, '\(("(?:rail|source)" = ''[^'']*'') OR (?:("reading" =~ /[^/]*/)|\(("process" =~ /[^/]*/ AND "process" !~ /[^/]*/)\))\)')
        $branches = if ($or.Success) { @($Query.Replace($or.Value, $or.Groups[1].Value), $Query.Replace($or.Value, $or.Groups[2].Value + $or.Groups[3].Value)) } else { @($Query) }
        foreach ($b in $branches) {
            $part = @(Read-SensorQuery $b)
            if ($part.Count -ne 1) { throw "not a query on wtf_sensor: $b" }
            if (Test-SensorQueryMatch $part[0] $Pair.New) { return $true }
        }
        $false
    }
    function Compare-Selection([string]$OneX, [string]$Two) {
        <# The pairs one query reads and the other does not; 'nothing' when the 1.x query reads none of them. #>
        $any = $false
        foreach ($p in $script:Pairs) {
            $a = Test-OneXMatch $OneX $p; $b = Test-TwoMatch $Two $p; $any = $any -or $a
            if ($a -ne $b) { "$($p.Sensor) / $($p.Reading) -> $($p.New.metricKey): 1.x $a, 2.0 $b" }
        }
        if (-not $any) { 'nothing' }
    }
}

Describe 'The All PCs overview for 1.x and 2.0 PCs' {
    It 'lists every PC that has 1.x readings, 2.0 readings or only the 2.0 collector''s health line' {
        $q = @($script:Overview.templating.list | Where-Object name -eq 'host')[0].query
        foreach ($m in 'hwinfo', 'wtf_sensor', 'wtf_collector_health') { $q | Should -Match """$m""" }
        $q | Should -Match '^SHOW TAG VALUES FROM .* WITH KEY = "host"$'
    }
    It 'asks both generations for panel <Id> (<Second>)' -TestCases @(
        @{ Id = 2; Second = 'wtf_collector_health' }, @{ Id = 3; Second = 'wtf_collector_health' }
        @{ Id = 10; Second = 'wtf_sensor' }, @{ Id = 11; Second = 'wtf_sensor' }, @{ Id = 13; Second = 'wtf_sensor' }
        @{ Id = 14; Second = 'wtf_sensor' }, @{ Id = 15; Second = 'wtf_sensor' }, @{ Id = 16; Second = 'wtf_sensor' }
    ) {
        $t = @((Get-OverviewPanel $Id).targets)
        ($t.refId -join ',') | Should -Be 'A,B'
        $t[0].query | Should -Match 'FROM "hwinfo"'
        $t[1].query | Should -Match "FROM ""$Second"""
        foreach ($x in $t) {
            $x.alias | Should -Be '$tag_host' -Because 'the transformations know a PC by the name of its series'
            $x.resultFormat | Should -Be 'time_series'
            $x.query | Should -Match '"host" =~ /\^\$host\$/'
            $x.query | Should -Match 'GROUP BY (time\(\$__interval\), )?"host"( fill\(null\))?$'
        }
    }
    It 'takes the CPU load from Windows, and from the collector on a Linux PC only' {
        $t = @((Get-OverviewPanel 12).targets)
        ($t.refId -join ',') | Should -Be 'A,B'
        $t[0].query | Should -Match 'FROM "win_cpu" WHERE .*"instance" = ''_Total'''
        # A Windows PC's collector has that reading too: without the source it would have a second value here.
        $t[1].query | Should -Match 'FROM "wtf_sensor" WHERE .*"reading" = ''cpu_total_usage'' AND "source" = ''kernel'''
        foreach ($x in $t) { $x.alias | Should -Be '$tag_host'; $x.query | Should -Match 'GROUP BY time\(\$__interval\), "host" fill\(null\)$' }
        $now = @((Get-OverviewPanel 4).targets | Where-Object { $_.query -clike '*AS "CPU load" *' } | ForEach-Object query)
        $now.Count | Should -Be 2
        $now[0] | Should -Match 'FROM "win_cpu"'; $now[1] | Should -Match '"source" = ''kernel'''
    }
    It 'takes a game without .exe from a Linux PC only, and the desktop apps of no Windows PC' {
        foreach ($id in 4, 16) {
            $q = @((Get-OverviewPanel $id).targets | Where-Object { $_.query -match 'framerate_presented_avg' } | ForEach-Object query)
            $q.Count | Should -Be 1
            $q[0] | Should -Match '\("source" = ''kernel'' OR \("process" =~ /\\\.exe\$/ AND "process" !~ /\^\(.+\)\\\.exe\$/\)\)'
        }
    }
    It 'has one row per PC with its newest values, from both generations' {
        $p = Get-OverviewPanel 4; $t = @($p.targets); $script:Overview.title | Should -Be 'All PCs'
        foreach ($x in $t) { $x.resultFormat | Should -Be 'table'; $x.query | Should -Match '"host" =~ /\^\$host\$/'; $x.query | Should -Match 'GROUP BY "host"$'; $x.query | Should -Match '^SELECT \w+\("\w+"\) AS "' }
        foreach ($c in 'Collecting', 'CPU', 'GPU', 'GPU load', 'Game FPS') { @($t | Where-Object { $_.query -clike "*AS ""$c"" *" }).Count | Should -Be 2 -Because "$c has a 1.x and a 2.0 query" }
        (@($p.transformations).id -join ',') | Should -Be 'organize,merge,organize,sortBy' -Because 'without the time only the PC is common to all answers'
    }
    It 'makes one of the two queries'' answers for panel <Id>' -TestCases @(
        @{ Id = 2; Steps = 'seriesToRows,groupBy,organize,sortBy' }, @{ Id = 3; Steps = 'seriesToRows,sortBy,groupingToMatrix' }
        @{ Id = 10; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }, @{ Id = 11; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }, @{ Id = 12; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }
        @{ Id = 13; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }, @{ Id = 14; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }
        @{ Id = 15; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }, @{ Id = 16; Steps = 'seriesToRows,groupBy,sortBy,groupingToMatrix' }
    ) {
        # seriesToRows first: Merge leaves a single series as it is, under its own name.
        (@((Get-OverviewPanel $Id).transformations).id -join ',') | Should -Be $Steps
    }
    It 'shows the newer time, and a collecting PC when either query says so' {
        $last = @((Get-OverviewPanel 2).transformations)[1].options.fields
        $last.Metric.operation | Should -Be 'groupby'
        $last.Time.aggregations | Should -Be @('max')
        $now = Get-OverviewPanel 3
        $now.options.reduceOptions.calcs | Should -Be @('max')
        $now.targets[1].query | Should -Match '^SELECT sum\("written"\)'
        (Get-OverviewPanel 2).targets[1].query | Should -Match '"written" > 0' -Because 'a health line without readings is not data'
    }
    It 'reads in 2.0 data what panel <Id> reads in 1.x data' -TestCases @(
        @{ Id = 10 }, @{ Id = 11 }, @{ Id = 13 }, @{ Id = 14 }, @{ Id = 15 }, @{ Id = 16 }
    ) {
        $t = @((Get-OverviewPanel $Id).targets)
        @(Compare-Selection $t[0].query $t[1].query) | Should -BeNullOrEmpty
    }
}

Describe 'Alert rules for 1.x and 2.0 PCs' {
    It 'has the 2.0 rule <Two> beside <One>, with the same threshold and timing' -TestCases @(
        @{ One = 'wtf-gpu-hot'; Two = 'wtf-gpu-hot-v2' }, @{ One = 'wtf-cpu-hot'; Two = 'wtf-cpu-hot-v2' }
        @{ One = 'wtf-rail-12v'; Two = 'wtf-rail-12v-v2' }, @{ One = 'wtf-wireview-pin'; Two = 'wtf-wireview-pin-v2' }
    ) {
        $a = Get-RuleByUid $One; $b = Get-RuleByUid $Two
        $b | Should -Not -BeNullOrEmpty
        $b.title | Should -Be "$($a.title) (2.0)"
        $b.labels.rule | Should -Be $a.labels.rule
        foreach ($part in 'for', 'noDataState', 'execErrState') { $b.$part | Should -Be $a.$part }
        $b.labels.severity | Should -Be $a.labels.severity
        $b.data[0].relativeTimeRange.from | Should -Be $a.data[0].relativeTimeRange.from
        foreach ($i in 1, 2) { ($b.data[$i].model | ConvertTo-Json -Depth 8) | Should -Be ($a.data[$i].model | ConvertTo-Json -Depth 8) }
        $one = $a.data[0].model.query; $two = $b.data[0].model.query
        [regex]::Match($two, '^SELECT \w+').Value | Should -Be ([regex]::Match($one, '^SELECT \w+').Value)
        [regex]::Match($two, 'GROUP BY .*').Value | Should -Be ([regex]::Match($one, 'GROUP BY .*').Value)
        @(Compare-Selection $one $two) | Should -BeNullOrEmpty -Because 'the same readings, under their 2.0 names'
    }
    It 'watches a 2.0 collector that writes nothing, and one that sends nothing' {
        $writes = Get-RuleByUid 'wtf-hwinfo-stopped-v2'; $silent = Get-RuleByUid 'wtf-hwinfo-stopped-v2-silent'
        $writes.data[0].model.query | Should -Match '^SELECT sum\("written"\) FROM "wtf_collector_health" .* GROUP BY time\(1m\), "host" fill\(none\)$'
        # The collector's Telegraf input, by the alias the generated configuration gives it.
        $silent.data[0].model.query | Should -Match 'FROM "internal_gather" .*"alias" = ''wtf'''
        [IO.File]::ReadAllText((Join-Path $script:Repo 'src\scripts\New-TelegrafConfig.ps1')) | Should -Match 'wtf'
        foreach ($r in $writes, $silent) {
            "$($r.data[0].relativeTimeRange.from) $($r.data[1].model.reducer) $($r.data[2].model.conditions[0].evaluator.type) $($r.data[2].model.conditions[0].evaluator.params[0]) $($r.for) $($r.noDataState)" |
                Should -Be '600 sum lt 1 5m OK'
            $r.labels.rule | Should -Be 'hwinfo-stopped'
        }
    }
    It 'gives every rule that reads only 1.x sensor data a 2.0 rule, except the PCIe one' {
        $oneX = @($script:Rules | Where-Object { $_.data[0].model.query -match 'FROM "(hwinfo|gpu_pcie_health)"|"alias" = ''hwinfo''' })
        $without = @($oneX | Where-Object { $rule = $_.labels.rule; -not @($script:Rules | Where-Object { $_.labels.rule -eq $rule -and $_.data[0].model.query -match 'FROM "wtf_|"alias" = ''wtf''' }).Count })
        ($without.labels.rule -join ',') | Should -Be 'pcie-under-load'
        @($script:Rules.uid | Select-Object -Unique).Count | Should -Be $script:Rules.Count
        @($script:Rules.title | Select-Object -Unique).Count | Should -Be $script:Rules.Count -Because 'Grafana refuses two rules of one name in a folder'
        @($script:Rules.uid | Where-Object { $_.Length -gt 40 }) | Should -BeNullOrEmpty
    }
    It 'takes both generations'' rules out with -Exclude <Name>' -TestCases @(
        @{ Name = 'gpu-hot'; Removed = 2 }, @{ Name = 'cpu-hot'; Removed = 2 }, @{ Name = 'rail-12v'; Removed = 2 }
        @{ Name = 'wireview-pin'; Removed = 2 }, @{ Name = 'hwinfo-stopped'; Removed = 3 }
    ) {
        $left = @(Get-Rule @{ WireView = $true; ExpectOnline = $true; Exclude = $Name })
        $left.Count | Should -Be ($script:Rules.Count - $Removed)
        @($left | Where-Object { $_.labels.rule -eq $Name }) | Should -BeNullOrEmpty
    }
    It 'applies the thresholds and -HostRegex to the 2.0 rules too' {
        $r = @(Get-Rule @{ WireView = $true; GpuHotC = 90; CpuHotC = 85; Rail12vMinV = 11.0; WireViewPinA = 8; HostRegex = '^ONE-PC$' })
        $value = { param($uid) @($r | Where-Object uid -ceq $uid)[0].data[2].model.conditions[0].evaluator.params[0] }
        & $value 'wtf-gpu-hot-v2' | Should -Be 89.99
        & $value 'wtf-cpu-hot-v2' | Should -Be 84.99
        & $value 'wtf-rail-12v-v2' | Should -Be 11.0
        & $value 'wtf-wireview-pin-v2' | Should -Be 8
        foreach ($q in @($r | ForEach-Object { $_.data[0].model.query })) { $q | Should -Match '"host" =~ /\^ONE-PC\$/' }
    }
}

Describe 'The alert rules and a Grafana password' {
    It 'does not send it over plain http to another machine' {
        Mock Invoke-RestMethod { }
        $c = New-Object pscredential 'admin', (New-Object securestring)
        { & (Join-Path $PSScriptRoot '..\src\scripts\New-GrafanaAlerts.ps1') -GrafanaUrl 'http://192.0.2.10:3000' -GrafanaCredential $c } | Should -Throw '*only over https*'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly
    }
}
