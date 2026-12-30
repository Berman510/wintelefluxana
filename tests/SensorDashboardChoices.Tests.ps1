# New-SensorDashboard.ps1 -ChoicesPath and -CatalogPath (docs/sensor-choices.md). The queries of a dashboard are applied to
# the profile's readings the way InfluxDB applies them (Read-SensorSelection, tests/Fixtures.psm1), so the tests say which sensors each one
# selects: never a hidden one, and every other one it selected without choices. ASCII on purpose (Windows PowerShell 5.1).

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $Repo 'src\scripts'
    $script:LhmProfile = Join-Path $Repo 'examples\sensor-profile-lhm.json'
    Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
    Import-Module (Join-Path $Scripts 'SensorChoices.psm1') -Force
    $script:Runs = 0
    # Making a dashboard is the slow part. The same readings, options and choices always give the same one (SensorDashboard.Tests.ps1,
    # 'writes the same file every time'), so each profile and dashboard is made once, whichever test asks for it first.
    $script:ProfileMade = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $script:BoardMade = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $script:SelectedOf = $null; $script:Selected = $null      # Get-Selected: the list of sensors it was asked about last, and what each query selects

    function New-Profile([object[]]$Readings, [bool]$NvidiaSmi = $false) {
        $key = "$NvidiaSmi " + (ConvertTo-Json -InputObject $Readings -Depth 5 -Compress)
        if (-not $script:ProfileMade.ContainsKey($key)) {
            $script:Runs++
            $path = Join-Path $TestDrive "profile$($script:Runs).json"
            New-SensorFixtureProfile -Path $path -Readings $Readings -NvidiaSmi $NvidiaSmi | Out-Null
            $script:ProfileMade[$key] = @{ Path = $path; Text = [IO.File]::ReadAllText($path) }
        }
        # Pester empties TestDrive after each Describe.
        $made = $script:ProfileMade[$key]
        if (-not [IO.File]::Exists($made.Path)) { [IO.File]::WriteAllText($made.Path, $made.Text) }
        $made.Path
    }
    function New-ChoiceFile([hashtable]$Choice) {
        $script:Runs++
        $path = Join-Path $TestDrive "choices$($script:Runs).json"
        Write-SensorChoice -Path $path -Choice (New-SensorChoice @Choice)
        $path
    }
    function New-Board([string[]]$ProfilePath, [hashtable]$Choice, [hashtable]$Options = @{}, [switch]$CaseDisplay) {
        <# The dashboard with these choices (none: made without -ChoicesPath), and its catalog. Shared between tests: not to be changed. #>
        $key = "$CaseDisplay", ($ProfilePath -join "`n"), "$($null -ne $Choice)"
        foreach ($table in $Choice, $Options) { $key += '--'; if ($table) { foreach ($k in $table.Keys | Sort-Object) { $key += "$k="; $key += $table[$k] } } }
        $key = $key -join "`n"
        if ($script:BoardMade.ContainsKey($key)) { return $script:BoardMade[$key] }
        $script:Runs++
        $out = Join-Path $TestDrive "dashboard$($script:Runs).json"; $cat = Join-Path $TestDrive "catalog$($script:Runs).json"
        $more = $Options.Clone()
        if ($Choice) { $more.ChoicesPath = New-ChoiceFile $Choice }
        if (-not $CaseDisplay) { $more.CatalogPath = $cat }
        & (Join-Path $script:Scripts $(if ($CaseDisplay) { 'New-CaseDisplayDashboard.ps1' } else { 'New-SensorDashboard.ps1' })) -ProfilePath $ProfilePath -OutFile $out @more 6>$null | Out-Null
        $text = [IO.File]::ReadAllText($out)
        $board = [pscustomobject]@{ Text = $text; Model = ($text | ConvertFrom-Json); CatalogText = $null; Catalog = $null; Panels = [ordered]@{} }
        if (-not $CaseDisplay) { $board.CatalogText = [IO.File]::ReadAllText($cat); $board.Catalog = $board.CatalogText | ConvertFrom-Json }
        foreach ($p in $board.Model.panels) { foreach ($q in @($p) + @($p.panels)) { if ($q -and $q.type -ne 'row') { $board.Panels["p$($q.id)"] = $q } } }
        $script:BoardMade[$key] = $board
        $board
    }
    function Get-SensorList([string[]]$ProfilePath) {
        <# Every sensor of the profiles with its id and the tags InfluxDB has for it; a game's as one of a game that ran. #>
        foreach ($path in $ProfilePath) {
            $p = [IO.File]::ReadAllText($path) | ConvertFrom-Json
            $all = @($p.Readings) + @(foreach ($k in $p.ProcessReadings) { New-SensorReading $k.component 'other[presentmon_synthetic_game_exe]' $k.reading $k.unit @{ process = 'synthetic-game.exe' } })
            foreach ($r in $all) {
                $tags = Get-SensorTagTable $r
                $tags['$gpu'] = "$($tags['gpuIndex'])"      # the dropdown at this sensor's own GPU: what can be selected at all
                [pscustomobject]@{ Id = (Get-SensorChoiceId -Reading $r); Tags = $tags; HasValue = $r.hasValue; Reading = $r }
            }
        }
    }
    function Get-Selected([string]$Query, [object[]]$Sensors) {
        <# The ids a query selects, sorted, each once. A dashboard with choices has most queries of the one without: each is applied once. #>
        if (-not [object]::ReferenceEquals($script:SelectedOf, $Sensors)) {
            $script:SelectedOf = $Sensors; $script:Selected = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
            $script:SelectedTags = [Collections.Generic.Dictionary[string,string][]]@(foreach ($r in $Sensors) { $r.Tags })
        }
        if (-not $script:Selected.ContainsKey($Query)) {
            $ids = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
            foreach ($s in Read-SensorSelection $Query) { foreach ($n in $s.Matching($script:SelectedTags)) { $null = $ids.Add($Sensors[$n].Id) } }
            $script:Selected[$Query] = $ids
        }
        $script:Selected[$Query]
    }
    function Get-Series($Panel, [object[]]$Sensors) {
        <# What a panel draws: per query its text without the filter and its name, and the sensors it selects (also as one text). #>
        foreach ($t in $Panel.targets) {
            $parts = @(Read-SensorSelection $t.query)
            if (-not $parts.Count) { continue }
            $ids = @(Get-Selected $t.query $Sensors)
            [pscustomobject]@{ Text = "$($parts[0].Rest) | $($t.alias)"; Ids = $ids; IdText = $ids -join "`n" }
        }
    }
    function Get-ChoiceProblem($Full, $Board, [object[]]$Sensors, [hashtable]$Choice) {
        <# What is wrong with a dashboard made with these choices, compared with the one without; nothing when it is right. #>
        $off = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        foreach ($id in @($Choice.NotCollected) + @($Choice.HiddenSensors)) { if ($id) { $null = $off.Add($id) } }
        $value = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        foreach ($s in $Sensors) { if ($s.HasValue) { $null = $value.Add($s.Id) } }
        if ($Board.CatalogText -cne $Full.CatalogText) { 'the catalog depends on the choices' }
        $listed = @{}; foreach ($p in $Full.Catalog.sections | ForEach-Object { $_.panels }) { $listed[$p.key] = $p }
        $keyOf = @{}      # by title: the ones with a key made of what they show
        foreach ($p in $listed.Values) { $keyOf[$p.title] = $p.key }
        $shown = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        $silent = "$($Board.Panels['p3900'].options.content)"
        $silentLines = $silent.Replace("`r`n", "`n") + "`n"
        $hidden = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal); foreach ($k in $Choice.HiddenPanels) { $null = $hidden.Add($k) }

        foreach ($id in $Board.Panels.Keys) {
            $p = $Board.Panels[$id]
            $now = @(Get-Series $p $Sensors)
            foreach ($s in $now) {
                foreach ($x in $s.Ids) { if ($off.Contains($x)) { "$id selects the hidden $x" }; $null = $shown.Add($x) }
                if (-not $s.Ids.Count) { "$id has a query that selects nothing: $($s.Text)" }
            }
            if (-not $Full.Panels.Contains($id)) { if ($id -ne 'p3900') { "$id is new" }; continue }
            if ($p.title -cne $Full.Panels[$id].title) { "$id has another title" }
            $key = $keyOf[$p.title]
            if ($key -and $hidden.Contains($key)) { "the hidden panel $key is there" }
            # Every query without choices is still there with the same text and name and its other sensors. In 102 and 204 how
            # long a game ran can be counted from another reading; 108 can take the next reading for a hidden one.
            $before = @(Get-Series $Full.Panels[$id] $Sensors)
            foreach ($s in $before) {
                $rest = @(foreach ($x in $s.Ids) { if (-not $off.Contains($x)) { $x } }) -join "`n"
                if (-not $rest) { continue }
                $there = $false
                foreach ($n in $now) { if ($n.IdText -ceq $rest -and ($n.Text -ceq $s.Text -or $id -ceq 'p204')) { $there = $true; break } }
                if (-not $there) { "$id lost sensors of: $($s.Text): $($rest -replace "`n", ', ')" }
            }
            if ($id -cnotin 'p102', 'p108' -and $now.Count -gt $before.Count) { "$id has more queries than before" }
        }
        foreach ($id in $Full.Panels.Keys) {
            if ($Board.Panels.Contains($id) -or $id -ceq 'p3900') { continue }
            $p = $listed[$keyOf[$Full.Panels[$id].title]]
            if ($hidden.Contains($p.key)) { continue }
            $left = @($p.sensors | Where-Object { $_ -and -not $off.Contains($_) -and $value.Contains($_) })
            # The 1% low needs itself, and the difference between pins two of them.
            if ($id -ceq 'p102') { $left = @($left | Where-Object { $_ -clike '*1_low*' }) }
            if ($left.Count -gt $(if ($id -ceq 'p362') { 1 } else { 0 })) { "$id is gone although it has $($left -join ', ')" }
        }
        # Every other sensor is somewhere: in a query, in the list of silent ones, or in a panel that is hidden.
        $hiddenPanel = @{}; foreach ($k in $Choice.HiddenPanels) { foreach ($x in $listed[$k].sensors) { $hiddenPanel[$x] = $k } }
        foreach ($s in $Sensors) {
            if ($off.Contains($s.Id)) { continue }
            # Named at the end of a line of that list.
            $inList = $silent -and $silentLines.Contains(': ' + [regex]::Replace("$($s.Reading.sourceReadingName) ($($s.Reading.unit))", '[\\`*_\[\]<>|#~&]', '\$&').Replace('$', [string][char]0xFF04) + "`n")
            if (-not $shown.Contains($s.Id) -and -not $inList -and -not $hiddenPanel[$s.Id] -and -not $hidden.Contains('p3900')) { "$($s.Id) is nowhere" }
            if ($s.HasValue -and $silent -and $shown.Contains($s.Id) -and $inList -and -not @($Sensors | Where-Object { $_.Id -cne $s.Id -and $_.Reading.sourceReadingName -ceq $s.Reading.sourceReadingName }).Count) { "$($s.Id) has a value and is listed as silent" }
        }
        # A sensor whose every panel is hidden does not turn up anywhere else.
        $other = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)      # the sensors of the panels that are not hidden
        foreach ($p in $listed.Values) { if (-not $hidden.Contains($p.key)) { foreach ($x in $p.sensors) { if ($x) { $null = $other.Add($x) } } } }
        foreach ($x in $hiddenPanel.Keys) {
            if (-not $other.Contains($x) -and $shown.Contains($x) -and $x -notmatch '(ppt|package|core)_power') { "$x is shown although its panel $($hiddenPanel[$x]) is hidden" }
        }
        # The layout: no gaps or overlaps, and no row without panels.
        $rows = @($Board.Model.panels | Where-Object type -eq 'row')
        foreach ($row in $rows) {
            $i = [Array]::IndexOf([object[]]$Board.Model.panels, $row)
            if (-not @($row.panels).Count -and ($i + 1 -ge $Board.Model.panels.Count -or $Board.Model.panels[$i + 1].type -eq 'row')) { "row '$($row.title)' is empty" }
        }
        foreach ($page in @(, @($Board.Model.panels)) + @($rows | Where-Object { @($_.panels).Count } | ForEach-Object { , @($_.panels) })) {
            $width = [ordered]@{}; foreach ($p in $page) { $width["$($p.gridPos.y)"] += $p.gridPos.w }
            foreach ($y in $width.Keys) { if ($width[$y] -ne 24) { "the line at $y is not 24 wide" } }
        }
    }
    function Get-UniqueText([string[]]$Text) {
        <# Each text once, in the order they come. Not Select-Object -Unique, which compares each one with all before it. #>
        $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        foreach ($t in $Text) { if ($seen.Add($t)) { $t } }
    }
    function New-RandomChoice([Random]$Random, [object[]]$Sensors, $Catalog) {
        <# Some sensors not collected, some hidden (single ones and whole devices), some panels hidden: from a few to nearly all. #>
        $ids = @(Get-UniqueText @(foreach ($s in $Sensors) { $s.Id }))
        $keys = @($Catalog.sections | ForEach-Object { $_.panels } | ForEach-Object { $_.key })
        $share = @(0.02, 0.1, 0.3, 0.6, 0.9)[$Random.Next(5)]
        $panels = @(0, 0.05, 0.3)[$Random.Next(3)]
        $devices = @(Get-UniqueText @(foreach ($s in $Sensors) { $s.Reading.sensor }) | Where-Object { $Random.NextDouble() -lt 0.1 })
        @{  NotCollected  = [string[]]@($ids | Where-Object { $Random.NextDouble() -lt $share / 2 })
            HiddenSensors = [string[]](@($ids | Where-Object { $Random.NextDouble() -lt $share / 2 }) + @($Sensors | Where-Object { $devices -ccontains $_.Reading.sensor } | ForEach-Object { $_.Id }))
            HiddenPanels  = [string[]]@($keys | Where-Object { $Random.NextDouble() -lt $panels }) }
    }
    function Test-RandomChoice([string[]]$ProfilePath, [int]$Seed, [int]$Count, [hashtable]$Options = @{}) {
        <# The problems of -Count dashboards with random choices, with what was chosen to repeat it. #>
        $random = New-Object Random $Seed
        $full = New-Board $ProfilePath -Options $Options
        $sensors = @(Get-SensorList $ProfilePath)
        for ($i = 0; $i -lt $Count; $i++) {
            $choice = New-RandomChoice $random $sensors $full.Catalog
            foreach ($problem in @(Get-ChoiceProblem $full (New-Board $ProfilePath $choice $Options) $sensors $choice)) { "seed $Seed, choice ${i}: $problem" }
        }
    }
    function Get-MixedReading {
        <# Small, with every way readings of one name differ: one tag, two tags, a tag only some have, the sensor; two GPUs, silent ones. #>
        foreach ($c in 0..3) { foreach ($s in '0', '1', '6') { New-SensorReading cpu cpu cpu_core_cstate_residency percent @{ cpuIndex = 0; coreIndex = $c; cstate = $s } 'CPU [#0]: Test' "Core $c C$s Residency" } }
        foreach ($c in 0..3) { New-SensorReading cpu cpu cpu_core_temperature celsius @{ cpuIndex = 0; coreIndex = $c } 'CPU [#0]: Test' "Core $c" 'lhm' ($c -ne 2) }
        New-SensorReading cpu cpu cpu_package_temperature celsius @{ cpuIndex = 0 } 'CPU [#0]: Test' 'Package'
        New-SensorReading cpu cpu cpu_ppt_power watt @{ cpuIndex = 0 } 'CPU [#0]: Test' 'PPT'
        New-SensorReading cpu cpu cpu_package_power watt @{ cpuIndex = 0 } 'CPU [#0]: Test' 'Package Power'
        foreach ($g in 0, 1) {
            foreach ($r in @('gpu_temperature', 'celsius'), @('gpu_power', 'watt'), @('gpu_core_power', 'watt'), @('gpu_odd', 'volt')) { New-SensorReading gpu "gpu[$g]" $r[0] $r[1] @{ gpuIndex = $g; gpuKind = 'discrete' } "NVIDIA Card $g" $r[0] }
            foreach ($f in 1, 2) { New-SensorReading gpu "gpu[$g]" gpu_fan_speed rpm @{ gpuIndex = $g; gpuKind = 'discrete'; fan = $f } "NVIDIA Card $g" "Fan $f" }
        }
        foreach ($d in 'C:', 'D:') { foreach ($op in 'read', 'write') { New-SensorReading drive "drive[$d]" drive_rate bytes_per_second @{ driveId = $d; op = $op } "Drive: SSD $d (S3R1AL) [$d]" "$op rate" } }
        foreach ($d in 1, 2) {
            New-SensorReading other "other[thing$d]" level percent @{} "Thing $d" 'Level'
            New-SensorReading other "other[thing$d]" level percent @{ hwinfoReading = '0000beef' } "Thing $d" 'Level'
            New-SensorReading other "other[thing$d]" level percent @{ probe = 'a' } "Thing $d" 'Level'
            New-SensorReading other "other[thing$d]" other_level percent @{} "Thing $d" 'Other level' 'lhm' $false
        }
        New-SensorReading psu 'psu[0]' psu_power watt @{} 'Supply' 'Output' 'lhm' $false
        Get-HostileSensorReading
    }
}

Describe 'New-SensorDashboard -ChoicesPath: hidden sensors' {
    It 'makes exactly the dashboard it makes without choices when nothing is off' {
        foreach ($path in $LhmProfile, (New-Profile @(Get-HwinfoSensorReading) $true)) {
            $plain = New-Board $path
            (New-Board $path @{}).Text -ceq $plain.Text | Should -BeTrue
            (New-Board $path @{ HiddenSensors = 'Cpu|cpu|not_there|Watt'; NotCollected = 'presentmon|nothing|fps'; HiddenPanels = 'p1201', 'p99', 'rest|cpu|nothing' }).Text -ceq $plain.Text |
                Should -BeTrue -Because 'what this PC does not have, and the legend, are no choice'
        }
        (New-Board $LhmProfile -Options @{ ChoicesPath = (Join-Path $TestDrive 'none.json') }).Text -ceq (New-Board $LhmProfile).Text | Should -BeTrue
    }
    It 'stops at choices that cannot be used, and writes nothing' {
        $bad = Join-Path $TestDrive 'bad.json'; [IO.File]::WriteAllText($bad, '{ "schemaVersion": 1 }')
        $out = Join-Path $TestDrive 'not-written.json'
        { & (Join-Path $Scripts 'New-SensorDashboard.ps1') -ProfilePath $LhmProfile -OutFile $out -ChoicesPath $bad 6>$null } | Should -Throw '*cannot be used*'
        $out | Should -Not -Exist
    }
    It 'never selects a hidden sensor and never loses another one (random choices): small PC with all kinds of tags' {
        @(Test-RandomChoice (New-Profile @(Get-MixedReading) $true) 1 40) -join "`n" | Should -BeNullOrEmpty
    }
    It 'never selects a hidden sensor and never loses another one (random choices): <Name>' -ForEach @(
        @{ Name = 'the example PC (LibreHardwareMonitor)'; Seed = 2 }, @{ Name = 'a PC with HWiNFO, a WireView and games'; Seed = 3 }) {
        $path = if ($Seed -eq 2) { $LhmProfile } else { New-Profile @(Get-HwinfoSensorReading) $true }
        @(Test-RandomChoice $path $Seed 6) -join "`n" | Should -BeNullOrEmpty
    }
    It 'never selects a hidden sensor and never loses another one (random choices): two PCs in one dashboard' {
        $second = New-Profile @(Get-MixedReading | Where-Object { $_.reading -ne 'cpu_ppt_power' })
        @(Test-RandomChoice @((New-Profile @(Get-MixedReading) $true), $second) 4 6) -join "`n" | Should -BeNullOrEmpty
    }
    It 'takes out one core, one drive or one limit without touching the others' {
        $path = New-Profile @(Get-MixedReading)
        $where = { param($Board, $Id) @(Read-SensorSelection $Board.Panels[$Id].targets[-1].query)[0].Where -replace '^.* AND "unit" = ''\w+''( AND )?', '' }
        $d = New-Board $path @{ HiddenSensors = 'cpu|cpu|cpu_core_temperature|celsius|coreIndex=3|cpuIndex=0' }
        & $where $d 'p401' | Should -BeExactly '"coreIndex" != ''3'''
        @($d.Panels['p401'].targets).Count | Should -Be 2
        # Two tags together, with the values of one that go as a whole in one condition.
        $ids = @(foreach ($c in 0..3) { "cpu|cpu|cpu_core_cstate_residency|percent|coreIndex=$c|cpuIndex=0|cstate=6" }) + 'cpu|cpu|cpu_core_cstate_residency|percent|coreIndex=1|cpuIndex=0|cstate=0'
        $q = @((New-Board $path @{ NotCollected = $ids }).Panels.Values | Where-Object title -eq 'CPU: load and levels')[0].targets[0].query
        $q | Should -BeLike '* AND ("coreIndex" != ''0'' OR "cstate" != ''6'') AND ("coreIndex" != ''1'' OR "cstate" !~ /^(0|6)$/) AND *'
        # The first of a kind: a tag every reading has before one only the hidden reading has (InfluxDB 3 may never have stored it).
        $both = @((New-SensorReading other 'other[a]' level percent @{ slot = '1' }), (New-SensorReading other 'other[a]' level percent @{ slot = '2'; hwinfoReading = '0000beef' }))
        $q = (New-Board (New-Profile $both) @{ HiddenSensors = $both[1].metricKey }).Panels['p2001'].targets[0].query
        $q | Should -BeLike '* AND "slot" != ''2'' GROUP BY *'
    }
    It 'names no hidden sensor: not in a legend, the GPU list or the list of silent sensors' {
        $path = New-Profile @(Get-MixedReading)
        $off = @('board|board|board_voltage|volt|rail=vcore', 'other|other[thing1]|other_level|percent', 'psu|psu[0]|psu_power|watt') +
            @(Get-SensorList $path | Where-Object { $_.Tags['gpuIndex'] -eq '1' -or $_.Reading.sensor -eq 'drive[D:]' } | ForEach-Object { $_.Id })
        $full = New-Board $path; $d = New-Board $path @{ HiddenSensors = $off }
        foreach ($text in 'Card 1', 'SSD D:', 'Vcore') { $full.Text | Should -BeLike "*$text*"; $d.Text | Should -Not -BeLike "*$text*" }
        @($d.Model.templating.list | Where-Object name -eq 'gpu')[0].query | Should -Be 'GPU 0 - NVIDIA Card 0 : 0'
        $full.Panels['p3900'].options.content | Should -BeLike '*Supply: Output (watt)*'
        $d.Panels.Contains('p3900') | Should -BeFalse
        $none = New-Board $path @{ NotCollected = @(Get-SensorList $path | Where-Object { $_.Reading.component -eq 'gpu' } | ForEach-Object { $_.Id }) }
        @($none.Model.templating.list | ForEach-Object name) | Should -Be @('ds', 'host')
        $none.Text | Should -Not -BeLike '*gpuIndex*'
    }
    It 'takes the next best reading for a hidden one: CPU power' {
        $path = New-Profile @(Get-MixedReading)
        $cpu = { param($Board) @($Board.Panels['p108'].targets | Where-Object { $_.alias -eq 'CPU' } | ForEach-Object { $_.query }) }
        & $cpu (New-Board $path) | Should -BeLike '*"reading" = ''cpu_ppt_power''*'
        $d = New-Board $path @{ HiddenSensors = 'cpu|cpu|cpu_ppt_power|watt|cpuIndex=0' }
        & $cpu $d | Should -BeLike '*"reading" = ''cpu_package_power''*'
        @($d.Panels['p402'].targets).Count | Should -Be 1
    }
    It 'leaves out a panel with nothing but a limit to compare with' {
        $path = New-Profile @(Get-MixedReading) $true
        $temps = 'gpu|gpu[0]|gpu_temperature|celsius|gpuIndex=0|gpuKind=discrete', 'gpu|gpu[1]|gpu_temperature|celsius|gpuIndex=1|gpuKind=discrete'
        @((New-Board $path @{ HiddenSensors = $temps[0] }).Panels['p301'].targets | ForEach-Object { $_.alias }) | Should -Be @('GPU core', 'Slowdown threshold (GPU $tag_index)')
        (New-Board $path @{ HiddenSensors = $temps }).Panels.Contains('p301') | Should -BeFalse
    }
    It 'lists a sensor without a value when the ones it shared a panel with are hidden' {
        $path = New-Profile @(Get-MixedReading)
        $level = @(Get-SensorList $path | Where-Object { $_.Reading.sensor -eq 'other[thing1]' -and $_.HasValue } | ForEach-Object { $_.Id })
        $d = New-Board $path @{ HiddenSensors = $level }
        $d.Panels['p3900'].options.content | Should -BeLike '*Thing 1: Other level (percent)*'
        $d = New-Board $path @{ HiddenSensors = $level; HiddenPanels = 'device|other|other[thing1]|percent' }
        $d.Panels['p3900'].options.content | Should -Not -BeLike '*Thing 1*' -Because 'its panel is hidden'
    }
    It 'shows the games'' readings that are not hidden, for every game' {
        $path = New-Profile @(Get-HwinfoSensorReading) $true
        $d = New-Board $path @{ HiddenSensors = 'presentmon|framerate_presented_avg|fps' }
        $d.Text | Should -Not -BeLike '*framerate_presented_avg*'
        $d.Panels.Contains('p101') | Should -BeFalse
        @($d.Panels['p102'].targets).Count | Should -Be 2 -Because 'the game played longest is found by the samples of the 1% low'
        $d.Panels['p204'].targets[0].query | Should -BeLike 'SELECT count("value") * 10 / 60 AS "Played (est. min)", mean("value") AS "1`% low FPS" *'
        $d = New-Board $path @{ NotCollected = 'presentmon|framerate_presented_1_low|fps' }
        $d.Panels.Contains('p101') | Should -BeTrue
        $d.Panels.Contains('p102') | Should -BeFalse
        $d.Text | Should -Not -BeLike '*framerate_presented_1_low*'
    }
}

Describe 'New-SensorDashboard -ChoicesPath: hidden panels' {
    BeforeAll { $script:Mixed = New-Profile @(Get-MixedReading) }
    It 'leaves a panel out, and its sensors do not turn up in another one' {
        $d = New-Board $Mixed @{ HiddenPanels = 'p401', 'rest|cpu|percent', 'device|other|other[thing2]|percent' }
        $d.Panels.Contains('p401') | Should -BeFalse
        foreach ($text in 'cpu_core_temperature', 'cstate', 'Thing 2: load') { $d.Text | Should -Not -BeLike "*$text*" }
        $d.Panels['p109'].targets.alias | Should -Contain 'CPU' -Because 'a sensor stays in the other panels it is in'
        $d.Panels.Values.title | Should -Contain 'Thing 1: load and levels'
    }
    It 'hides the list of sensors without a value also when it is there only because of other choices' {
        $path = New-Profile @(Get-MixedReading | Where-Object { $_.hasValue -or $_.sensor -eq 'other[thing1]' })
        $level = @(Get-SensorList $path | Where-Object { $_.Reading.sensor -eq 'other[thing1]' -and $_.HasValue } | ForEach-Object { $_.Id })
        (New-Board $path).Panels.Contains('p3900') | Should -BeFalse -Because 'test setup: only the choices bring the list'
        (New-Board $path @{ HiddenSensors = $level }).Panels.Contains('p3900') | Should -BeTrue
        (New-Board $path @{ HiddenSensors = $level; HiddenPanels = 'p3900' }).Panels.Contains('p3900') | Should -BeFalse
    }
    It 'keeps a hidden device hidden on a PC with more devices than have panels of their own' {
        $path = New-Profile @(1..45 | ForEach-Object { New-SensorReading 'other' "other[box$_]" "level_$_" 'percent' -SensorName "Box $_" })
        $all = New-Board $path
        @($all.Panels.Keys | Where-Object { $_ -match '^p20\d\d$' }).Count | Should -Be 40
        $id = @(Get-SensorList $path | Where-Object { "p$($_.Reading.sensor)" -notin @($all.Catalog.sections.panels | Where-Object { $_.key -like 'device|*' } | ForEach-Object { "p$($_.key.Split('|')[2])" }) })[0]
        $id | Should -Not -BeNullOrEmpty -Because 'test setup: a device without a panel of its own'
        $d = New-Board $path @{ HiddenPanels = "device|other|$($id.Reading.sensor)|percent" }
        foreach ($p in $d.Panels.Values) { foreach ($q in @($p.targets | Where-Object query)) { @(Get-Selected $q.query @($id)).Count | Should -Be 0 -Because "'$($p.title)' must not show it" } }
        @($d.Panels.Keys | Where-Object { $_ -match '^p20\d\d$' }).Count | Should -Be 40
    }
    It 'leaves out a row without panels, and stretches the rest of a line' {
        $all = New-Board $Mixed
        $row = @($all.Catalog.sections | Where-Object title -eq 'CPU')[0]
        $d = New-Board $Mixed @{ HiddenPanels = $row.panels.key }
        @($d.Model.panels | Where-Object type -eq 'row' | ForEach-Object title) | Should -Not -Contain 'CPU'
        $all.Panels['p401'].gridPos.w | Should -Be 12
        (New-Board $Mixed @{ HiddenPanels = 'p402' }).Panels['p401'].gridPos.w | Should -Be 24
    }
    It 'can hide every panel but the legend' {
        $d = New-Board $Mixed @{ HiddenPanels = @((New-Board $Mixed).Catalog.sections | ForEach-Object { $_.panels.key }) }
        @($d.Panels.Keys) | Should -Be @('p1201', 'p1202', 'p1203')
    }
}

Describe 'New-SensorDashboard -CatalogPath' {
    BeforeAll {
        $script:Hw = New-Profile @(Get-HwinfoSensorReading) $true
        $script:Cases = @{ mixed = New-Profile @(Get-MixedReading); hwinfo = $Hw; lhm = $LhmProfile }
        $script:Boards = @{}; foreach ($k in $Cases.Keys) { $Boards[$k] = New-Board $Cases[$k] }
    }
    It 'lists every sensor once, a game''s reading once for all games, with a name of its own (<_>)' -ForEach 'mixed', 'hwinfo', 'lhm' {
        $c = $Boards[$_].Catalog
        $c.schemaVersion | Should -Be 1
        $sensors = @(Get-SensorList $Cases[$_])
        @($c.sensors.id | Sort-Object) | Should -Be @($sensors.Id | Select-Object -Unique | Sort-Object)
        @($c.sensors | Group-Object -CaseSensitive { "$($_.group)|$($_.name)|$($_.unit)" } | Where-Object Count -gt 1 | ForEach-Object Name) | Should -BeNullOrEmpty
        foreach ($s in $c.sensors) { "$($s.group)" | Should -Not -BeNullOrEmpty; "$($s.name)" | Should -Not -BeNullOrEmpty; $s.hasValue | Should -BeOfType [bool]; $s.unit | Should -BeOfType [string] }
        $value = @{}; foreach ($s in $sensors) { $value[$s.Id] = $s.HasValue }
        @($c.sensors | Where-Object { $_.hasValue -ne $value[$_.id] }).Count | Should -Be 0
        # One group is one device, and its sensors are together.
        $last = $null; $seen = @{}
        foreach ($s in $c.sensors) { if ($s.group -cne $last) { $seen.ContainsKey($s.group) | Should -BeFalse; $seen[$s.group] = $true; $last = $s.group } }
    }
    It 'lists every panel of the dashboard but the legend, in its order, with the sensors each one shows (<_>)' -ForEach 'mixed', 'hwinfo', 'lhm' {
        $b = $Boards[$_]; $sensors = @(Get-SensorList $Cases[$_])
        $panels = @($b.Catalog.sections | ForEach-Object { $_.panels })
        @($panels.key | Select-Object -Unique).Count | Should -Be $panels.Count
        $shown = @($b.Panels.Values | Where-Object { $_.id -notin 1201, 1202, 1203 })
        @($panels.title) | Should -Be @($shown.title)
        $rows = @($b.Model.panels | Where-Object type -eq 'row' | ForEach-Object title)
        @($b.Catalog.sections.title) | Should -Be @($rows | Select-Object -Skip 1)
        for ($i = 0; $i -lt $panels.Count; $i++) {
            $ids = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
            foreach ($t in $shown[$i].targets) { foreach ($id in Get-Selected $t.query $sensors) { $null = $ids.Add($id) } }
            if ($shown[$i].id -lt 2000) { $panels[$i].key | Should -BeExactly "p$($shown[$i].id)" } elseif ($shown[$i].id -ne 3900) { $panels[$i].key | Should -Match '^(rest|games|device)\|' }
            if ($shown[$i].id -eq 3900) { @($panels[$i].sensors).Count | Should -BeGreaterThan 0 }
            elseif (-not $ids.Count) { $panels[$i].PSObject.Properties['sensors'] | Should -BeNullOrEmpty -Because "$($panels[$i].key) is a panel of the Telegraf inputs" }
            else { $have = [string[]]@($panels[$i].sensors); [Array]::Sort($have, [StringComparer]::Ordinal); ($have -join "`n") -ceq (@($ids) -join "`n") | Should -BeTrue -Because "of the sensors of $($panels[$i].key)" }
        }
    }
    It 'gives a device the name a person looks for, and says what tells two sensors with one name apart' {
        $group = { param($Case, $Id) @($Boards[$Case].Catalog.sensors | Where-Object id -ceq $Id)[0].group }
        & $group 'mixed' 'cpu|cpu|cpu_ppt_power|watt|cpuIndex=0' | Should -BeExactly 'CPU - Test'
        & $group 'mixed' 'gpu|gpu[1]|gpu_odd|volt|gpuIndex=1|gpuKind=discrete' | Should -BeExactly 'GPU 1 - NVIDIA Card 1'
        & $group 'mixed' 'drive|drive[C:]|drive_rate|bytes_per_second|driveId=C:|op=read' | Should -BeExactly 'Drive - SSD C: [C:]' -Because 'a serial number is nobody''s business'
        $names = @($Boards['mixed'].Catalog.sensors | Where-Object { $_.group -ceq 'Thing 1' -and $_.name -like 'Level*' } | ForEach-Object name)
        $names | Should -Be @('Level', 'Level (#2)', 'Level (a)')
        $two = New-Profile @(foreach ($d in 1, 2) { New-SensorReading other "other[twin$d]" level percent @{} 'Twin' 'Level' })
        @((New-Board $two).Catalog.sensors.group) | Should -Be @('Twin', 'Twin (other[twin2])')
        # Numbers in their order.
        $cores = New-Profile @(foreach ($c in 0..11) { New-SensorReading cpu cpu cpu_core_clock mhz @{ coreIndex = $c } 'CPU' "Core $c" })
        @((New-Board $cores).Catalog.sensors.name) | Should -Be @(0..11 | ForEach-Object { "Core $_" })
    }
}

Describe 'The dashboards of an install with choices' {
    BeforeAll {
        Import-Module (Join-Path $Scripts 'Dashboards.psm1') -Force
        $script:Path = New-Profile @(Get-MixedReading)
    }
    It 'gives the case display what is collected, also when the main dashboard hides it' {
        $ppt = 'cpu|cpu|cpu_ppt_power|watt|cpuIndex=0'; $package = 'cpu|cpu|cpu_package_power|watt|cpuIndex=0'
        $plain = (New-Board $Path -CaseDisplay).Text
        (New-Board $Path @{ HiddenSensors = $ppt; HiddenPanels = 'p1', 'p108' } -CaseDisplay).Text -ceq $plain | Should -BeTrue
        (New-Board $Path @{ NotCollected = $ppt } -CaseDisplay).Panels['p7'].targets[0].query | Should -BeLike '*"reading" = ''cpu_package_power''*'
        (New-Board $Path @{ NotCollected = $ppt, $package } -CaseDisplay).Panels.Contains('p7') | Should -BeFalse
        $hw = New-Profile @(Get-HwinfoSensorReading) $true
        (New-Board $hw -CaseDisplay).Panels.Contains('p3') | Should -BeTrue
        (New-Board $hw @{ NotCollected = 'presentmon|framerate_presented_avg|fps' } @{ PresentMon = $true } -CaseDisplay).Panels.Contains('p3') | Should -BeFalse
    }
    It 'passes the choices to both dashboards and writes the catalog' {
        $out = Join-Path $TestDrive 'set'; $cat = Join-Path $out 'dashboard-catalog.json'
        $choices = New-ChoiceFile @{ NotCollected = 'cpu|cpu|cpu_ppt_power|watt|cpuIndex=0'; HiddenPanels = 'p401' }
        $f = New-WtfDashboardSet -ProfilePath $Path -OutputDir $out -ChoicesPath $choices -CatalogPath $cat 6>$null
        $f.Catalog | Should -Be $cat
        @(([IO.File]::ReadAllText($cat) | ConvertFrom-Json).sections | ForEach-Object { $_.panels.key }) | Should -Contain 'p401'
        foreach ($file in $f.Dashboard, $f.Case) { [IO.File]::ReadAllText($file) | Should -Not -BeLike '*cpu_ppt_power*' }
        [IO.File]::ReadAllText($f.Dashboard) | Should -Not -BeLike '*"title":*"CPU temperatures"*'
        (New-WtfDashboardSet -ProfilePath $Path -OutputDir (Join-Path $TestDrive 'set2') 6>$null).Catalog | Should -BeNullOrEmpty
    }
    It 'has no catalog for the 1.x plugin, and removes an old one' {
        $out = Join-Path $TestDrive 'set3'; New-Item -ItemType Directory -Path $out | Out-Null
        $cat = Join-Path $out 'dashboard-catalog.json'; [IO.File]::WriteAllText($cat, '{}')
        $f = New-WtfDashboardSet -ProfilePath (Join-Path $Repo 'examples\hardware-profile.json') -OutputDir $out -ChoicesPath (Join-Path $out 'none.json') -CatalogPath $cat 6>$null
        $f.Catalog | Should -BeNullOrEmpty
        $cat | Should -Not -Exist
        $f.Dashboard | Should -Exist
    }
}
