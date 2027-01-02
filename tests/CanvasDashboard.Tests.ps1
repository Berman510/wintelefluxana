# The canvas overview (New-CanvasDashboard.ps1): made for the PCs in tests/CanvasScenarios.psm1. That it looks right was
# checked by eye in Grafana (docs/canvas-dashboard.md); this keeps what makes it right. ASCII on purpose (5.1).

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot 'CanvasScenarios.psm1') -Force
    $script:Cases = @((Get-CanvasScenarioName).Keys | ForEach-Object { @{ Name = $_ } })
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $Repo 'src\scripts'
    Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'CanvasScenarios.psm1') -Force
    $script:Made = @{}; $script:Runs = 0
    function New-Canvas([string]$ProfilePath, [hashtable]$Options = @{}) {
        $script:Runs++
        $out = Join-Path $TestDrive "canvas$($script:Runs).json"
        & (Join-Path $Scripts 'New-CanvasDashboard.ps1') -ProfilePath $ProfilePath -OutFile $out -HostName 'EXAMPLE-PC' @Options 6>$null | Out-Null
        [IO.File]::ReadAllText($out)
    }
    function Get-Case([string]$Name, [switch]$Preview, [switch]$Text) {
        <# A scenario's dashboard, made once: with queries, or with -Preview as the scenario's example data. #>
        $key = "$Name|$Preview"
        if (-not $Made.ContainsKey($key)) {
            $s = New-CanvasScenario $Name $TestDrive
            $o = $s.Options; if ($Preview) { $o.Preview = $true } else { $o.Remove('PreviewState') }
            $Made[$key] = @{ Json = New-Canvas $s.ProfilePath $o; ProfilePath = $s.ProfilePath }
        }
        if ($Text) { $Made[$key].Json } else { $Made[$key].Json | ConvertFrom-Json }
    }
    function Get-Canvas($Dashboard) { @($Dashboard.panels | Where-Object type -eq 'canvas')[0] }
    function Get-Element($Dashboard, [string]$Name) { (Get-Canvas $Dashboard).options.root.elements | Where-Object { $_.name -like $Name } }
    function Get-Query($Dashboard, [string]$RefId) { @((Get-Canvas $Dashboard).targets | Where-Object { $_.refId -ceq $RefId })[0].query }
    function Get-ElementText($Dashboard) { @((Get-Canvas $Dashboard).options.root.elements | ForEach-Object { $_.config.text.fixed } | Where-Object { $_ }) }
    function Get-Sample($Dashboard, [string]$Field) {
        <# The value a preview shows for a field, $null when it shows the words for a missing one. #>
        $t = @((Get-Canvas $Dashboard).targets | Where-Object { $_.refId -eq 'EXAMPLE' })
        if ($t.Count) { $f = @($t[0].snapshot | Where-Object { $_.schema.name -ceq $Field }); if ($f.Count) { $f[0].data.values[1][0] } }
    }
}

Describe 'Canvas overview: <Name>' -ForEach $Cases {
    BeforeAll { $script:d = Get-Case $Name; $script:all = @((Get-Canvas $d).options.root.elements) }
    It 'places every element inside the canvas, under a name of its own' {
        $all.Count | Should -BeGreaterThan 20
        @($all.name | Group-Object -CaseSensitive | Where-Object Count -gt 1) | Should -HaveCount 0
        foreach ($e in $all) { foreach ($side in 'left', 'right', 'top', 'bottom') { $e.placement.$side | Should -BeGreaterOrEqual -0.01 -Because $e.name; $e.placement.$side | Should -BeLessThan 100 -Because $e.name } }
    }
    It 'draws no part over another' {
        # Cards that are nobody's background; one pixel of a 1500 wide canvas is 0.07 %.
        $names = 'cooling', 'vrm', 'cpu', 'memory', 'pcie', 'drive0', 'drive1', 'drive2', 'drives.more', 'gpu', 'gpu1', 'gpu2', 'unmeasured', 'boardInfo', 'cpuPower', 'wireview', 'fans', 'psu', 'rearFan0.art', 'status', 'game', 'health', 'range', 'activity'
        $cards = @($all | Where-Object { $names -ccontains $_.name })
        for ($i = 0; $i -lt $cards.Count; $i++) { for ($j = $i + 1; $j -lt $cards.Count; $j++) {
            $a = $cards[$i].placement; $b = $cards[$j].placement
            $w = [math]::Min(100 - $a.right, 100 - $b.right) - [math]::Max($a.left, $b.left); $h = [math]::Min(100 - $a.bottom, 100 - $b.bottom) - [math]::Max($a.top, $b.top)
            ($w -gt 0.01 -and $h -gt 0.01) | Should -BeFalse -Because "$($cards[$i].name) and $($cards[$j].name)"
        } }
    }
    It 'has words for every field without a value, and a format for each' {
        $c = Get-Canvas $d
        $fields = @($all | ForEach-Object { $_.config.text.field; $_.config.color.field; $_.background.color.field; $_.border.color.field } | Where-Object { $_ } | Select-Object -Unique)
        $missing = @($c.targets)[-1]
        $missing.refId | Should -Be 'MISSING'
        $formatted = @($c.fieldConfig.overrides.matcher.options.names)
        foreach ($f in $fields) { $missing.snapshot.schema.name | Should -Contain $f; $formatted | Should -Contain $f }
        foreach ($v in $missing.snapshot) { "$($v.data.values[1][0])" | Should -Not -Match '^(Healthy|Normal|Current|None.*|Inactive|Within limits|No game.*)$' -Because "$($v.schema.name): missing is not healthy" }
    }
    It 'draws readings this PC has' {
        $pc = [IO.File]::ReadAllText($Made["$Name|False"].ProfilePath) | ConvertFrom-Json
        $q = @(Read-SensorQuery (Get-Query $d 'READINGS'))
        $q.Count | Should -Be 1
        $shown = @($all | ForEach-Object { $_.config.text.field } | Where-Object { $_ -match '^[a-z]+.*\|.*\|' -and $_ -notmatch '^(peak|state|outline)\|' } | Select-Object -Unique)
        foreach ($f in $shown) { $x = $f -split '\|'; @($pc.Readings | Where-Object { $_.sensor -ceq $x[0] -and $_.reading -ceq $x[1] -and $_.unit -ceq $x[2] }).Count | Should -BeGreaterThan 0 -Because $f }
    }
    It 'links only to panels the full dashboard of this PC has' {
        $out = Join-Path $TestDrive "full-$Name.json"
        & (Join-Path $Scripts 'New-SensorDashboard.ps1') -ProfilePath $Made["$Name|False"].ProfilePath -OutFile $out -HostName 'EXAMPLE-PC' 6>$null | Out-Null
        $full = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        $ids = @($full.panels | ForEach-Object { $_.id; if ($_.PSObject.Properties['panels']) { $_.panels.id } })
        $links = @($all | ForEach-Object { $_.links } | Where-Object { $_ })
        $links.Count | Should -BeGreaterThan 2
        foreach ($l in $links) {
            $l.url | Should -Match ('^/d/' + [regex]::Escape($full.uid) + '\?viewPanel=\d+&\$\{__url_time_range\}&var-ds=\$\{ds\}')
            $ids | Should -Contain ([int][regex]::Match($l.url, 'viewPanel=(\d+)').Groups[1].Value) -Because $l.title
        }
    }
    It 'says in a preview that the data is an example, and asks nothing of the database' {
        $p = Get-Case $Name -Preview
        $banner = 'Preview only ' + [char]0x2014 + ' example data is shown. These readings are not live measurements from your PC.'
        $p.panels[0].options.content | Should -Be "**$banner**"
        @((Get-Canvas $p).targets | Where-Object { $_.PSObject.Properties['query'] }).Count | Should -Be 0
        @($p.panels).Count | Should -Be 2
        $p.tags | Should -Not -Contain 'wintelefluxana-pcs'
    }
}

Describe 'Canvas overview: what each PC gets' {
    It 'shows the WireView only where there is one, and the GPU power once' {
        @(Get-Element (Get-Case 'full') 'wireview.pin?').Count | Should -Be 6
        @(Get-Element (Get-Case 'no-wireview') 'wireview*').Count | Should -Be 0
        @(Get-Element (Get-Case 'no-wireview') 'gpu.power').Count | Should -Be 1
        (Get-ElementText (Get-Case 'no-wireview')) -join ' ' | Should -Not -Match 'connector|pin balance'
    }
    It 'names the cooler only by what is known' {
        Get-ElementText (Get-Case 'full') | Should -Contain 'CPU cooler'
        Get-ElementText (Get-Case 'air-cooled') | Should -Contain 'Air cooler'
        @(Get-Element (Get-Case 'air-cooled') 'cooling.pump').Count | Should -Be 0
        Get-ElementText (Get-Case 'placed-fans') | Should -Contain 'Liquid cooler'
        @(Get-Element (Get-Case 'lhm') 'cooling').Count | Should -Be 0 -Because 'its fans are numbered: which one cools the CPU is not known'
    }
    It 'puts fans where the owner says, and claims no place otherwise' {
        $d = Get-Case 'placed-fans'
        Get-ElementText $d | Should -Contain 'Rear exhaust'
        @(Get-Element $d 'rearFan0.airflow').Count | Should -Be 1
        Get-ElementText $d | Should -Not -Contain 'Spare'
        @(Get-Element (Get-Case 'full') '*.airflow').Count | Should -Be 0
    }
    It 'shows as many cores and memory chips as there are' {
        @(Get-Element (Get-Case 'high-core') 'cpu.core.*').Count | Should -Be 24
        Get-ElementText (Get-Case 'high-core') | Should -Contain '24 cores, 32 threads'
        Get-ElementText (Get-Case 'high-core') | Should -Contain "P-cores, $([char]0xB0)C"
        @(Get-Element (Get-Case 'server-cores') 'cpu.core.*').Count | Should -Be 64
        @(Get-Element (Get-Case 'lhm') 'cpu.core.*').Count | Should -Be 0 -Because 'one temperature is no heat map'
        @(Get-Element (Get-Case 'full') 'gpu.chip.*').Count | Should -Be 16
        @(Get-Element (Get-Case 'no-vram-sensors') 'gpu.chip*').Count | Should -Be 0
    }
    It 'gives the drives it has no room for a number, and each percentage its name' {
        Get-ElementText (Get-Case 'drives') | Should -Contain '+ 4 more drives'
        Get-ElementText (Get-Case 'full') | Should -Contain 'Life left'
        @(Get-Element (Get-Case 'full') 'drives.more').Count | Should -Be 0
    }
    It 'names other GPUs, and links each to its own values' {
        $d = Get-Case 'two-gpus'
        Get-ElementText $d | Should -Contain 'GeForce RTX 4070'
        (Get-Element $d 'gpu.title').config.text.fixed | Should -Be 'GeForce RTX 5090, 1 of 3 GPUs'
        (Get-Element $d 'gpu2.link').links[0].url | Should -Match '&var-gpu=2$'
        (Get-Element $d 'gpu.link').links[0].url | Should -Match '&var-gpu=\$\{gpu\}$'
    }
    It 'never adds the parts up to a power of the whole PC' {
        foreach ($n in 'full', 'lhm') { @(Get-Element (Get-Case $n) 'psu.total*').Count | Should -Be 0 }
        Get-ElementText (Get-Case 'full') | Should -Contain 'Board 12 V'
    }
    It 'explains when frame rates are not collected' { Get-ElementText (Get-Case 'minimal') | Should -Contain 'Frame rates are not collected on this PC.' }
}

Describe 'Canvas overview: what the values mean' {
    It 'asks for current values only from the end of the selected range' {
        $d = Get-Case 'full'
        foreach ($r in 'READINGS', 'STATE', 'ISSUE', 'KNOWN_COLLECTOR', 'PINS', 'FANS', 'GAME_FPS', 'MEMORY') { Get-Query $d $r | Should -Match 'time > \$\{__to\}ms - 45s AND time <= \$\{__to\}ms \+ 5s' -Because $r; Get-Query $d $r | Should -Not -Match '\$timeFilter' -Because $r }
        foreach ($r in 'PEAK_CELSIUS', 'RANGE_FPS', 'COVERAGE') { Get-Query $d $r | Should -Match '\$timeFilter' -Because $r }
    }
    It 'waits longer for a slow collector' {
        $s = New-CanvasScenario 'full' $TestDrive
        Get-Query (New-Canvas $s.ProfilePath @{ CollectionIntervalSeconds = 60 } | ConvertFrom-Json) 'READINGS' | Should -Match 'time > \$\{__to\}ms - 210s'
    }
    It 'asks for all readings in one query, and few others' { @((Get-Canvas (Get-Case 'full')).targets | Where-Object { $_.PSObject.Properties['query'] }).Count | Should -BeLessThan 43 }
    It 'calls the PC healthy only when every check has data and nothing essential is unmeasured' {
        $words = { param($Dashboard) $o = @((Get-Canvas $Dashboard).fieldConfig.overrides | Where-Object { $_.matcher.options.names -ccontains 'state|all' })[0]; @(($o.properties | Where-Object id -eq 'mappings').value | Where-Object type -eq 'range').options }
        $d = Get-Case 'full'
        $states = @((Get-Element $d 'health.*.link').name | Where-Object { $_ -notmatch 'gpuThermal|gpuPower|fans|known|othergpus' }).Count      # the integrated GPU is not needed
        Get-Query $d 'STATE' | Should -Match "sum\(""n""\) \+ \($states - sum\(""c""\)\) \* 0\.001 AS ""state\|all"""
        ([regex]::Matches((Get-Query $d 'STATE'), '\* 0 \+ 1 AS "c"')).Count | Should -Be $states
        $w = @(& $words $d)
        ($w | Where-Object { $_.result.text -eq 'Healthy' }).to | Should -BeLessThan 0.001
        ($w | Where-Object { $_.from -le 0.001 -and $_.to -ge 0.9 }).result.text | Should -Be 'Partly unknown'
        (& $words (Get-Case 'minimal')).result.text | Should -Contain 'Limited visibility'
        (& $words (Get-Case 'minimal')).result.text | Should -Not -Contain 'Healthy'
    }
    It 'never lets many warnings add up to a critical one' {
        Get-Query (Get-Case 'full') 'STATE' | Should -Match '\* 0 \+ 1000 AS "n"'
        Get-Query (Get-Case 'full') 'STATE' | Should -Not -Match '\* 0 \+ (?!1 |0 |1000 )\d+ AS "n"'
    }
    It 'asks only one measurement in each query: InfluxDB gives an answer for each' {
        foreach ($n in 'full', 'two-gpus') { foreach ($t in (Get-Canvas (Get-Case $n)).targets | Where-Object { $_.PSObject.Properties['query'] }) {
            @([regex]::Matches($t.query, 'FROM "([a-z_0-9]+)"') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique).Count | Should -BeLessOrEqual 1 -Because $t.refId
        } }
    }
    It 'shows that the database answers only after everything it could say' {
        # Grafana puts an answer that a transformation changed before all others: it hid every state once.
        $c = Get-Canvas (Get-Case 'full'); $refs = @($c.targets.refId)
        foreach ($a in @{ Ref = 'ANSWER_1'; Name = 'telemetry' }, @{ Ref = 'ANSWER_2'; Name = 'state|all' }, @{ Ref = 'ANSWER_3'; Name = 'issue' }) {
            foreach ($k in 'STATE', 'KNOWN_COLLECTOR', 'KNOWN_PAUSE', 'KNOWN_PC') { [Array]::IndexOf($refs, $a.Ref) | Should -BeGreaterThan ([Array]::IndexOf($refs, $k)) }
            @($c.transformations | Where-Object { $_.PSObject.Properties['filter'] -and $a.Ref -match $_.filter.options.Trim('/') }) | Should -HaveCount 0
            $o = @($c.fieldConfig.overrides | Where-Object { $_.matcher.id -eq 'byFrameRefID' -and $_.matcher.options -ceq $a.Ref }); $o | Should -HaveCount 1
            ($o[0].properties | Where-Object id -eq 'displayName').value | Should -Be $a.Name
        }
    }
    It 'has a state for the pin balance apart from the one for overload' {
        $d = Get-Case 'full'
        Get-Query $d 'STATE' | Should -Match '"h" - "l"'
        (Get-Element $d 'health.wireview').config.text.field | Should -Be 'state|wireview'
        (Get-Element $d 'health.balance').config.text.field | Should -Be 'state|balance'
        Get-Query $d 'PIN_DEVIATION' | Should -Match 'WHERE "a" >= 1'
    }
    It 'outlines what is over a limit, also a drive or a graphics card that is not shown in full' {
        (Get-Element (Get-Case 'drives') 'drives.more').border.color.field | Should -Be 'outline|drives.more'
        (Get-Element (Get-Case 'drives') 'drive0').border.color.field | Should -Be 'outline|drive0'
        (Get-Element (Get-Case 'two-gpus') 'gpu2').border.color.field | Should -Be 'outline|gpu2'
        $q = Get-Query (Get-Case 'drives') 'STATE'
        foreach ($l in 'E', 'F', 'G', 'H') { $q | Should -Match "drive\\?\[$($l):" }
    }
    It 'shows a power limit as information, not as a problem' {
        $d = Get-Case 'full'
        $o = @((Get-Canvas $d).fieldConfig.overrides | Where-Object { $_.matcher.options.names -ccontains 'gpu power limit' })[0]
        $on = @(($o.properties | Where-Object id -eq 'mappings').value | Where-Object { $_.type -eq 'range' -and $_.options.from -eq 1 })[0]
        $on.options.result.text | Should -Be 'Active (normal)'
        $warn = @((Get-Canvas $d).fieldConfig.overrides | Where-Object { $_.matcher.options.names -ccontains 'gpu thermal limit' })[0]
        $on.options.result.color | Should -Not -Be (@(($warn.properties | Where-Object id -eq 'mappings').value | Where-Object { $_.type -eq 'range' -and $_.options.from -eq 1 })[0].options.result.color)
        Get-Query $d 'STATE' | Should -Not -Match 'limit_power|reason_power'
    }
    It 'tells no events from events nobody looked for' {
        $d = Get-Case 'full'
        Get-Query $d 'EVENTS_READ' | Should -Match 'FROM "internal_gather" .*"input" = .win_eventlog.'
        $refs = @((Get-Canvas $d).targets.refId)
        [Array]::IndexOf($refs, 'EVENTS_READ') | Should -BeGreaterThan ([Array]::IndexOf($refs, 'EVENT_CRASHES')) -Because 'the first answer is the one shown'
    }
    It 'says "None" and "No game recorded" only for a range with records' {
        $d = Get-Case 'full'; $refs = @((Get-Canvas $d).targets.refId)
        Get-Query $d 'RECORDED' | Should -Match 'FROM "wtf_collector_health" WHERE \$timeFilter'
        foreach ($k in 'BENCHMARKS', 'BENCHMARK_NOW') { [Array]::IndexOf($refs, 'RECORDED') | Should -BeGreaterThan ([Array]::IndexOf($refs, $k)) }
    }
    It 'says "No game running" only while the collector writes' {
        Get-Query (Get-Case 'full') 'NO_GAME' | Should -Match 'FROM "wtf_collector_health".*WHERE "w" > 0'
    }
    It 'uses the limits of the full dashboard' {
        Import-Module (Join-Path $Scripts 'CanvasModel.psm1') -Force
        $path = (New-CanvasScenario 'full' $TestDrive).ProfilePath
        $out = Join-Path $TestDrive 'limits.json'
        & (Join-Path $Scripts 'New-SensorDashboard.ps1') -ProfilePath $path -OutFile $out -HostName 'EXAMPLE-PC' 6>$null | Out-Null
        $full = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        $panels = @($full.panels | ForEach-Object { $_; if ($_.PSObject.Properties['panels']) { $_.panels } })
        $limit = Get-CanvasLimit 'AMD'
        $above = @{ 401 = 'Cpu'; 306 = 'Vram'; 503 = 'Dimm'; 701 = 'Drive'; 604 = 'Board'; 364 = 'Connector'; 361 = 'Pin'; 362 = 'Spread'; 501 = 'Ram'; 109 = 'Gpu'; 112 = 'Commit' }
        foreach ($id in $above.Keys) {
            $steps = @(@($panels | Where-Object id -eq $id)[0].fieldConfig.defaults.thresholds.steps | ForEach-Object { $_.value } | Where-Object { $_ })
            foreach ($v in $limit[$above[$id]]) { $steps | Should -Contain $v -Because "panel $id, $($above[$id])" }
        }
        foreach ($p in @(601, 'Rail12'), @(365, 'PinVoltage'), @(703, 'Life')) {
            $steps = @(@($panels | Where-Object id -eq $p[0])[0].fieldConfig.defaults.thresholds.steps | ForEach-Object { $_.value })
            foreach ($v in $limit[$p[1]]) { $steps | Should -Contain $v -Because "panel $($p[0]), $($p[1])" }
        }
        (Get-CanvasLimit 'Intel').Cpu | Should -Be @(90, 100)
    }
}

# What an example shows has to be possible: the same readings give the same picture everywhere on it.
Describe 'Canvas overview: the example <Name>' -ForEach $Cases {
    BeforeAll {
        $script:p = Get-Case $Name -Preview
        $script:v = @{}; foreach ($x in @((Get-Canvas $p).targets | Where-Object refId -eq 'EXAMPLE').snapshot) { if ($x) { $v[$x.schema.name] = $x.data.values[1][0] } }
        $script:of = { param($Rx) @($v.Keys | Where-Object { $_ -cmatch $Rx -and $_ -notlike 'peak|*' } | ForEach-Object { $v[$_] }) }
    }
    It 'shows no current value without current telemetry' {
        if ($null -eq $v['telemetry'] -or $v['telemetry'] -is [string] -or -not ((- $v['telemetry']) -band 4)) {
            @($v.Keys | Where-Object { $_ -match '^(fps|frame time|game$|pin |outline|state\|(?!all)|checks|memory|uptime|net )' -or $_ -match '\|(celsius|watt|rpm|ampere|volt|percent|mhz)\|' }) | Should -HaveCount 0
        } else { $v['state|all'] | Should -BeGreaterOrEqual 0 }
    }
    It 'shows a frame rate only with a game, and a game only with its frame rate' {
        if ($v['game'] -is [string]) { $v['fps now'] | Should -BeGreaterThan 0; if ($null -ne $v['frame time now']) { 1000 / $v['fps now'] | Should -BeGreaterThan ($v['frame time now'] - 0.2); 1000 / $v['fps now'] | Should -BeLessThan ($v['frame time now'] + 0.2) } }
        else { $v['fps now'] | Should -BeNullOrEmpty; $v['frame time now'] | Should -BeNullOrEmpty }
    }
    It 'has values that belong together' {
        foreach ($i in 0, 1, 2) {
            $core = @(& $of "^gpu\[$i\]\|gpu_temperature\|"); $hot = @(& $of "^gpu\[$i\]\|gpu_hot_spot")
            if ($core.Count -and $hot.Count) { $hot[0] | Should -BeGreaterOrEqual $core[0] -Because 'the hot spot is the hottest place of the chip' }
        }
        $junction = @(& $of '^gpu\[0\]\|gpu_memory_junction'); $chips = @(& $of '^gpu\[0\]\|gpu_memory_chip')
        if ($junction.Count -and $chips.Count) { ($chips | Measure-Object -Maximum).Maximum | Should -BeLessOrEqual $junction[0] }
        foreach ($k in $v.Keys | Where-Object { $_ -like 'peak|*' }) { $x = $k -split '\|'; $now = @(& $of ('^' + [regex]::Escape("$($x[1])|$($x[2])|"))); if ($now.Count) { $v[$k] | Should -BeGreaterOrEqual $now[0] -Because "$k is the highest in the range" } }
        $pins = @(& $of '\|pin_\d_current\|')
        if ($pins.Count -eq 6) {
            $m = $pins | Measure-Object -Sum -Maximum -Minimum
            $total = @(& $of 'wireview.*\|total_current\|'); if ($total.Count) { [math]::Abs($total[0] - $m.Sum) | Should -BeLessThan 0.1 }
            $power = @(& $of 'wireview.*\|total_power\|'); $board = @(& $of '^gpu\[0\]\|gpu_power\|'); if ($power.Count -and $board.Count) { $board[0] | Should -BeGreaterThan $power[0] -Because 'the card takes a little through its slot as well' }
            $v['pin highest'] | Should -Be $m.Maximum; [math]::Abs($v['pin spread'] - ($m.Maximum - $m.Minimum)) | Should -BeLessThan 0.001
        }
    }
    It 'draws its conclusion from its parts' {
        if ($v['state|all'] -isnot [string] -and $null -ne $v['state|all'] -and $v['state|all'] -ge 0) {
            $parts = 0; foreach ($k in $v.Keys) { if ($k -cmatch '^state\|(?!all$)') { $parts += $v[$k] } }
            if ($parts % 1) { $v['state|all'] % 1 | Should -BeGreaterThan 0 -Because 'an incomplete part leaves the PC partly unknown' }
            $parts = [math]::Floor($parts); [math]::Floor($v['state|all'] + 0.0001) | Should -Be $parts
            if ($parts) { $v['issue'] | Should -BeGreaterThan 900000 } else { $v['issue'] | Should -BeLessOrEqual 1 }
            if ($parts -ge 1000) { $v['issue'] | Should -BeGreaterThan 1900000 -Because 'a critical condition comes first' }
        }
    }
}
Describe 'Canvas overview: what the examples are for' {
    It 'shows <Name> as such' -ForEach @(
        @{ Name = 'full'; Field = 'state|all'; Value = 0 }, @{ Name = 'warning'; Field = 'state|wireview'; Value = 1000 }, @{ Name = 'warning'; Field = 'state|balance'; Value = 1 }
        @{ Name = 'balanced-overload'; Field = 'state|balance'; Value = 0 }, @{ Name = 'balanced-overload'; Field = 'outline|wireview'; Value = 6000 }
        @{ Name = 'idle'; Field = 'pin deviation'; Value = -1 }, @{ Name = 'idle'; Field = 'state|all'; Value = 0 }
        @{ Name = 'second-gpu-critical'; Field = 'outline|gpu2'; Value = 1000 }, @{ Name = 'second-gpu-critical'; Field = 'state|gpu'; Value = 0 }
        @{ Name = 'hidden-drive-critical'; Field = 'outline|drives.more'; Value = 1000 }, @{ Name = 'hidden-drive-critical'; Field = 'issue sensor'; Value = 'drive[H:]' }
        @{ Name = 'benchmark'; Field = 'benchmark'; Value = -1 }, @{ Name = 'no-game'; Field = 'game'; Value = 0 }, @{ Name = 'no-game'; Field = 'range fps'; Value = 138 }
    ) { Get-Sample (Get-Case $Name -Preview) $Field | Should -Be $Value }
    It 'never calls a part known that lacks one of its sensors (<Name>)' -ForEach @(@{ Name = 'silent-drive'; Field = 'state|storage' }, @{ Name = 'silent-pin'; Field = 'state|balance' }) {
        $p = Get-Case $Name -Preview; $of = Get-Sample (Get-Case 'full' -Preview) 'checks known'
        Get-Sample $p $Field | Should -Be 0.0009765625 -Because 'the row then says Incomplete'; Get-Sample $p 'checks known' | Should -BeLessThan $of
        $all = Get-Sample $p 'state|all'; $all | Should -BeGreaterThan 0; $all | Should -BeLessThan 1
    }
    It 'counts every drive, whichever the owner wants to see' {
        $p = Get-Case 'chosen-drive' -Preview
        Get-ElementText $p | Should -Contain '+ 5 more drives'; (Get-Element $p 'drive0.title').config.text.fixed | Should -BeLike 'E:*'; @(Get-Element $p 'drive1').Count | Should -Be 0
        Get-Sample $p 'state|all' | Should -Be 1000; Get-Sample $p 'outline|drives.more' | Should -Be 1000
    }
    It 'asks for every reading that had a value, by number' {
        Get-Query (Get-Case 'full') 'STATE' | Should -Match 'count\("v"\) AS "k" FROM \(SELECT last\("value"\).+?\) WHERE "k" >= \d+'
        (Get-Query (Get-Case 'drives') 'STATE') | Should -Match '"state\|storage", "k" \* 0 \+ 1 AS "c".+?WHERE "k" >= 12\)' -Because 'six drives, each with a temperature and its life'
    }
    It 'takes the PCIe link of the card it draws: by name with several NVIDIA cards, not by the sensor source''s number' {
        Get-Query (Get-Case 'full') 'LINK' | Should -Not -Match '"index"|"name"'
        Get-Query (Get-Case 'two-gpus') 'LINK' | Should -Match '"name" =~ /\(\?i\)\(\^\| \)GeForce RTX 5090\$/'
    }
    It 'does not say that no game runs when the frames could not be captured' {
        Get-Sample (Get-Case 'capture-failed' -Preview) 'game' | Should -BeNullOrEmpty
        foreach ($q in 'NO_GAME', 'NO_GAMES') { Get-Query (Get-Case 'lhm') $q | Should -Match '"e" = 0$'; Get-Query (Get-Case 'full') $q | Should -Not -Match '"e" = 0' }
    }
    It 'says that a range ends in the future, not that the PC is off' {
        (Get-CanvasTelemetryWord (Get-Sample (Get-Case 'range-ahead' -Preview) 'telemetry'))[0] | Should -Be 'Range ahead'
    }
    It 'shows sensors that give nothing apart from telemetry that stopped' {
        Get-Sample (Get-Case 'missing' -Preview) 'telemetry' | Should -Be -6
        $all = Get-Sample (Get-Case 'missing' -Preview) 'state|all'; $all | Should -BeGreaterThan 0; $all | Should -BeLessThan 1
        Get-Sample (Get-Case 'stale' -Preview) 'telemetry' | Should -BeOfType [string]
        Get-Sample (Get-Case 'no-source' -Preview) 'telemetry' | Should -BeNullOrEmpty
    }
    It 'explains <Code> as <Word>' -ForEach @(@{ Code = -6; Word = 'Current' }, @{ Code = -14; Word = 'Historical' }, @{ Code = -2; Word = 'No readings' }, @{ Code = -1; Word = 'No collector' }, @{ Code = -17; Word = 'No collector' }, @{ Code = -16; Word = 'No data then' }, @{ Code = -32; Word = 'Paused' }) {
        Import-Module (Join-Path $Scripts 'CanvasPreview.psm1')
        (Get-CanvasTelemetryWord $Code)[0] | Should -Be $Word
    }
}

Describe 'Canvas overview: the file' {
    It 'is the same every time' {
        $s = New-CanvasScenario 'full' $TestDrive
        (New-Canvas $s.ProfilePath) | Should -BeExactly (Get-Case 'full' -Text)
    }
    It 'is a dashboard of its own, listed with the PC''s others' {
        $d = Get-Case 'full'
        $d.uid | Should -Be 'wtf-canvas-example-pc'
        $d.uid.Length | Should -BeLessOrEqual 40
        $d.tags | Should -Contain 'wintelefluxana-pcs'
        $d.links[0].keepTime | Should -BeTrue
    }
    It 'needs nothing but Grafana: no plugin, no address of another server, no script' {
        $text = Get-Case 'full' -Text
        ($text | ConvertFrom-Json).panels.type | Select-Object -Unique | ForEach-Object { @('canvas', 'timeseries') | Should -Contain $_ }
        ($text -replace 'http://www\.w3\.org/2000/svg', '') | Should -Not -Match 'https?://|localhost'
        $text | Should -Not -Match '(?i)<script|javascript:|%3Cscript|onload='
    }
    It 'has artwork that is only drawing' {
        $files = @(Get-ChildItem (Join-Path $Scripts 'canvas') -Filter *.svg)
        $files.Count | Should -BeGreaterThan 8
        foreach ($f in $files) { $x = [xml][IO.File]::ReadAllText($f.FullName); foreach ($n in $x.SelectNodes('//*')) { @('svg', 'g', 'path', 'rect', 'circle', 'line', 'polyline', 'polygon', 'ellipse') | Should -Contain $n.LocalName -Because $f.Name } }
    }
    It 'leaves out sensors that are hidden or not collected' {
        $s = New-CanvasScenario 'full' $TestDrive
        Import-Module (Join-Path $Scripts 'SensorChoices.psm1') -Force
        $pc = [IO.File]::ReadAllText($s.ProfilePath) | ConvertFrom-Json
        $id = @($pc.Readings | Where-Object { $_.reading -ceq 'gpu_hot_spot_temperature' })[0].metricKey
        $file = Join-Path $TestDrive 'choices.json'
        [IO.File]::WriteAllText($file, (ConvertTo-Json ([ordered]@{ schemaVersion = 1; notCollected = @(); hiddenPanels = @(); hiddenSensors = @($id) })))
        New-Canvas $s.ProfilePath @{ ChoicesPath = $file } | Should -Not -Match 'gpu\[0\]\|gpu_hot_spot_temperature'
        Get-Case 'full' -Text | Should -Match 'gpu\[0\]\|gpu_hot_spot_temperature'
    }
    It 'is made, with its phone overview, for a PC with <What>' -ForEach @(
        @{ What = 'one drive temperature'; Without = { $_.component -eq 'drive' -and $_.unit -eq 'celsius' -and $_.reading -ne 'drive_temperature' }; Shows = '^drive\[C:\]\|drive_temperature\|celsius\|' }
        @{ What = 'one drive reading, a temperature'; Without = { $_.component -eq 'drive' -and $_.reading -ne 'drive_temperature' }; Shows = '^drive\[C:\]\|drive_temperature\|celsius\|' }
        @{ What = 'a drive that only tells how fast it reads'; Without = { $_.reading -eq 'drive_rate' -and $_.tags.op -eq 'write' }; Shows = '^drive\[C:\]\|drive_rate\|bytes_per_second\|.*read' }
        @{ What = 'a drive that only tells how fast it writes'; Without = { $_.reading -eq 'drive_rate' -and $_.tags.op -eq 'read' }; Shows = '^drive\[C:\]\|drive_rate\|bytes_per_second\|.*write' }
        @{ What = 'a GPU that tells its power, and neither temperature nor load'; Without = { $_.reading -in 'gpu_temperature', 'gpu_vr_soc_temperature', 'gpu_core_usage' }; Shows = '^gpu\[0\]\|gpu_power\|watt\|' }
        @{ What = 'limit flags on the second GPU only'; Without = { $_.reading -match '^(performance_limit|throttle_reason)_' -and $_.tags.gpuIndex -eq '0' }; Shows = '^gpu\[0\]\|gpu_temperature\|celsius\|' }
    ) {
        $path = Join-Path $TestDrive 'few-readings.json'
        New-SensorFixtureProfile -Path $path -Readings @(Get-HwinfoSensorReading | Where-Object { -not (& $Without) }) | Out-Null
        foreach ($options in @{}, @{ Phone = $true }, @{ Preview = $true }, @{ Preview = $true; Phone = $true }) {
            $made = New-Canvas $path $options | ConvertFrom-Json
            $fields = @((Get-Canvas $made).options.root.elements | ForEach-Object { $_.config.text.field } | Where-Object { $_ })
            if ($options.Phone) { $fields.Count | Should -BeGreaterThan 5 } else { @($fields -cmatch $Shows).Count | Should -BeGreaterThan 0 -Because $Shows }
        }
    }
    It 'shows the drive''s activity when it tells only how fast it <Shown>s' -ForEach @(@{ Shown = 'read'; Gone = 'write' }, @{ Shown = 'write'; Gone = 'read' }) {
        $pc = [IO.File]::ReadAllText((New-CanvasScenario 'server-cores' $TestDrive).ProfilePath) | ConvertFrom-Json
        $pc.Readings = @($pc.Readings | Where-Object { $_.reading -ne 'drive_rate' -or $_.tags.op -ne $Gone })
        $path = Join-Path $TestDrive 'one-rate.json'; [IO.File]::WriteAllText($path, (ConvertTo-Json $pc -Depth 20))
        $f = Join-Path $TestDrive 'one-rate-settings.json'; [IO.File]::WriteAllText($f, '{"schemaVersion":1,"hidden":["network"]}')   # makes room for the card
        $d = New-Canvas $path @{ SettingsPath = $f } | ConvertFrom-Json
        @(Get-Element $d "activity.$Shown*").Count | Should -BeGreaterThan 0
        @(Get-Element $d "activity.$Gone*").Count | Should -Be 0
    }
    It 'keeps names with special characters in their place' {
        $path = Join-Path $TestDrive 'hostile.json'
        New-SensorFixtureProfile -Path $path -Readings (@(Get-HwinfoSensorReading) + @(Get-HostileSensorReading 'hwinfo' | Where-Object { $_.tags.PSObject.Properties['rail'] -eq $null -or $_.tags.rail -ne 'vcore' })) | Out-Null
        $d = New-Canvas $path | ConvertFrom-Json
        foreach ($t in (Get-Canvas $d).targets | Where-Object { $_.PSObject.Properties['query'] -and $_.query -match 'FROM "wtf_sensor"' }) { $q = $t.query -replace 'time > \$\{__to\}ms - \d+s AND time <= \$\{__to\}ms \+ 5s', '$timeFilter'; { Read-SensorSelection $q } | Should -Not -Throw -Because $t.refId }
        foreach ($t in Get-ElementText $d) { $t | Should -Not -Match '\$\{?\w|\[\[' }
    }
}

Describe 'Canvas settings' {
    BeforeAll {
        Import-Module (Join-Path $Scripts 'CanvasModel.psm1') -Force
        function Read-Text([string]$Json) { $f = Join-Path $TestDrive 'canvas-settings.json'; [IO.File]::WriteAllText($f, $Json); Read-CanvasSetting -Path $f }
    }
    It 'are the defaults without a file' { (Read-CanvasSetting -Path (Join-Path $TestDrive 'no-such.json')).Cooling | Should -Be 'auto' }
    It 'hide parts, whose place the rest uses' {
        $f = Join-Path $TestDrive 'hide.json'; [IO.File]::WriteAllText($f, '{"schemaVersion":1,"hidden":["wireview","game","storage","psu"]}')
        $d = New-Canvas (New-CanvasScenario 'full' $TestDrive).ProfilePath @{ SettingsPath = $f } | ConvertFrom-Json
        foreach ($n in 'wireview*', 'game*', 'drive*', 'psu*') { @(Get-Element $d $n).Count | Should -Be 0 -Because $n }
    }
    It 'choose the GPU shown in full' {
        $f = Join-Path $TestDrive 'gpu.json'; [IO.File]::WriteAllText($f, '{"schemaVersion":1,"gpu":2}')
        $d = New-Canvas (New-CanvasScenario 'two-gpus' $TestDrive).ProfilePath @{ SettingsPath = $f } | ConvertFrom-Json
        (Get-Element $d 'gpu.title').config.text.fixed | Should -BeLike 'GeForce RTX 4070*'
        @($d.templating.list | Where-Object name -eq 'gpu')[0].query | Should -Be '2'
    }
    It 'make the text larger, on a canvas that is higher for it' {
        $f = Join-Path $TestDrive 'text.json'; [IO.File]::WriteAllText($f, '{"schemaVersion":1,"textSize":"larger"}')
        $d = New-Canvas (New-CanvasScenario 'full' $TestDrive).ProfilePath @{ SettingsPath = $f } | ConvertFrom-Json; $normal = Get-Case 'full'
        (Get-Element $d 'cpu.power').config.size | Should -Be ([math]::Round(1.6 * (Get-Element $normal 'cpu.power').config.size))
        (Get-Canvas $d).gridPos.h | Should -BeGreaterThan (1.5 * (Get-Canvas $normal).gridPos.h)
    }
    It 'is named after the PC, also with several GPUs' {
        foreach ($n in 'full', 'two-gpus') { (Get-Case $n).title | Should -BeLike 'Canvas Overview: *' }
    }
    It 'opens another GPU''s history from the other GPUs'' row' {
        (Get-Element (Get-Case 'two-gpus') 'health.othergpus.link').links[0].url | Should -Match 'var-gpu=2$' -Because 'a real card comes before the integrated GPU'
    }
    It 'ignore what this PC no longer has' {
        $f = Join-Path $TestDrive 'gone.json'; [IO.File]::WriteAllText($f, '{"schemaVersion":1,"gpu":7,"fans":{"gone|x|y|rpm":{"name":"Old"}}}')
        @(Get-Element (New-Canvas (New-CanvasScenario 'full' $TestDrive).ProfilePath @{ SettingsPath = $f } | ConvertFrom-Json) 'gpu').Count | Should -Be 1
    }
    It 'refuse <Json>' -ForEach @(
        @{ Json = 'not json' }, @{ Json = '{"schemaVersion":2}' }, @{ Json = '{"schemaVersion":1,"hiden":[]}' }, @{ Json = '{"schemaVersion":1,"hidden":["everything"]}' }
        @{ Json = '{"schemaVersion":1,"cooling":"nitrogen"}' }, @{ Json = '{"schemaVersion":1,"textSize":"huge"}' }, @{ Json = '{"schemaVersion":1,"gpu":-1}' }, @{ Json = '{"schemaVersion":1,"fans":[]}' }
        @{ Json = '{"schemaVersion":1,"fans":{"a":{"position":"inside"}}}' }, @{ Json = '{"schemaVersion":1,"fans":{"a":{"hidden":"yes"}}}' }
    ) { { Read-Text $Json } | Should -Throw '*canvas-settings.json*' }
}
