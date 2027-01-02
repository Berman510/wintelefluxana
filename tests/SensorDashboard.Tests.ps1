# The 2.0 dashboards (New-SensorDashboard.ps1 and New-CaseDisplayDashboard.ps1 with a 2.0 hardware profile): panels made
# from the readings a profile lists, and queries on wtf_sensor that cannot mix two quantities. Profiles are synthetic
# (tests/Fixtures.psm1) or examples/sensor-profile-lhm.json. ASCII on purpose (Windows PowerShell 5.1).

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $Repo 'src\scripts'
    $script:LhmProfile = Join-Path $Repo 'examples\sensor-profile-lhm.json'
    Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
    $script:Runs = 0
    # Making a dashboard is the slow part, and one profile and set of options always gives the same one ('writes the same
    # file every time'): it is made once and read again for each test that asks for it.
    $script:Made = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    $script:Pcs = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)

    function New-Profile([object[]]$Readings, [bool]$NvidiaSmi = $false) {
        $script:Runs++
        $path = Join-Path $TestDrive "profile$($script:Runs).json"
        New-SensorFixtureProfile -Path $path -Readings $Readings -NvidiaSmi $NvidiaSmi | Out-Null
        $path
    }
    function Get-Dashboard([string[]]$ProfilePath, [hashtable]$Options = @{}, [switch]$CaseDisplay, [switch]$Text, [switch]$Again) {
        <# A dashboard, as an object of the test's own. -Again: made again, also when there is one of these profiles and options. #>
        $key = (@("$CaseDisplay") + $ProfilePath + @(foreach ($k in $Options.Keys | Sort-Object) { "$k=$($Options[$k] -join ',')" })) -join "`n"
        if ($Again -or -not $script:Made.ContainsKey($key)) {
            $script:Runs++
            $out = Join-Path $TestDrive "dashboard$($script:Runs).json"
            & (Join-Path $script:Scripts $(if ($CaseDisplay) { 'New-CaseDisplayDashboard.ps1' } else { 'New-SensorDashboard.ps1' })) -ProfilePath $ProfilePath -OutFile $out @Options 6>$null | Out-Null
            $script:Made[$key] = [IO.File]::ReadAllText($out)
        }
        $json = $script:Made[$key]
        if ($Text) { $json } else { $json | ConvertFrom-Json }
    }
    function Get-Panel($Dashboard) {
        foreach ($p in $Dashboard.panels) { $p; if ($p.PSObject.Properties['panels']) { $p.panels } }
    }
    function Get-PanelId($Dashboard) { @(Get-Panel $Dashboard | Where-Object type -ne 'row' | ForEach-Object { $_.id }) }
    function Get-PanelQuery($Dashboard, [int[]]$Id) {
        @(Get-Panel $Dashboard | Where-Object { $_.PSObject.Properties['targets'] -and (-not $Id -or $Id -contains $_.id) } | ForEach-Object { $_.targets } | ForEach-Object { $_.query })
    }
    function Get-ProfileReading([string]$Path) {
        <# Every reading of a profile, the PresentMon kinds as the reading of a game unless they are turned off. #>
        $p = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        $p.Readings
        $tags = if ($p.Source -ceq 'kernel') { @{ process = 'synthetic-game'; source = 'kernel' } } else { @{ process = 'synthetic-game.exe' } }
        foreach ($k in Get-ProfileGameReading $p) {
            New-SensorReading $k.component 'other[presentmon_synthetic_game_exe]' $k.reading $k.unit $tags
        }
    }
    function Get-ProfilePc([string]$Path) {
        <# The readings of a profile with what the check asks of each: the tags the database has for it, its identity, and the GPUs. #>
        if (-not $script:Pcs.ContainsKey($Path)) {
            $readings = @(Get-ProfileReading $Path)
            $script:Pcs[$Path] = [pscustomobject]@{ Readings = $readings
                Tags = [Collections.Generic.Dictionary[string,string][]]@(foreach ($r in $readings) { Get-SensorTagTable $r })
                Identities = @(foreach ($r in $readings) { Get-Identity $r })
                Gpus = @(@(foreach ($r in $readings) { Get-SensorTag $r 'gpuIndex' }) | Where-Object { $_ }) + '0' | Select-Object -Unique }
        }
        $script:Pcs[$Path]
    }
    function Get-Identity($r) { (@($r.component, $r.sensor, $r.reading, $r.unit) + @($r.tags.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" })) -join '|' }

    function Get-DashboardProblem($Dashboard, [string[]]$ProfilePath, [switch]$CaseDisplay) {
        <# What is wrong with a 2.0 dashboard of these profiles; nothing when it is right. #>
        $panels = @(Get-Panel $Dashboard)
        # Panel ids and places.
        foreach ($g in ($panels | Group-Object id | Where-Object Count -gt 1)) { "panel id $($g.Name) is used $($g.Count) times" }
        # Grafana fills in $tag_x only from a tag the query groups by; for any other the legend shows "$tag_x" itself.
        foreach ($p in $panels | Where-Object { $_.PSObject.Properties['targets'] }) {
            foreach ($t in $p.targets) {
                foreach ($m in [regex]::Matches("$($t.alias)", '\$tag_(\w+)')) {
                    if ("$($t.query)" -cnotmatch "GROUP BY .*`"$($m.Groups[1].Value)`"") { "panel $($p.id) shows $($m.Value) as it is: $($t.query)" }
                }
            }
        }
        # What is on the page together: the dashboard's own panels, and those of each collapsed row (Grafana moves the rest down when it opens).
        $pages = @(, @($Dashboard.panels)) + @($Dashboard.panels | Where-Object { $_.type -eq 'row' -and @($_.panels).Count } | ForEach-Object { , @($_.panels) })
        foreach ($page in $pages) {
            $cells = @{}
            foreach ($p in $page) {
                $at = $p.gridPos
                if ($at.x -lt 0 -or $at.w -lt 1 -or $at.h -lt 1 -or $at.x + $at.w -gt 24) { "panel $($p.id) is outside the grid" }
                for ($x = $at.x; $x -lt $at.x + $at.w; $x++) {
                    for ($y = $at.y; $y -lt $at.y + $at.h; $y++) {
                        if ($cells["$x,$y"]) { "panels $($cells["$x,$y"]) and $($p.id) overlap"; $x = 99; break }
                        $cells["$x,$y"] = $p.id
                    }
                }
            }
        }
        foreach ($row in @($Dashboard.panels | Where-Object type -eq 'row')) {
            $i = [Array]::IndexOf([object[]]$Dashboard.panels, $row)
            if (-not @($row.panels).Count -and ($i + 1 -ge $Dashboard.panels.Count -or $Dashboard.panels[$i + 1].type -eq 'row')) { "row '$($row.title)' is empty" }
        }
        # Only wtf_sensor, one PC's, and nothing Grafana would fill in by mistake.
        $all = $Dashboard | ConvertTo-Json -Depth 100
        if ($all -match '\\"hwinfo\\"|FROM hwinfo\b|sensorName') { 'a query reads the 1.x measurement hwinfo' }
        if ($all -match '\$__range') { 'a query uses $__range' }
        $hostFilter = '"host" =~ /^$host$/'      # also with -HostName: there $host is a constant
        $gpu = if (@($Dashboard.templating.list | Where-Object name -eq 'gpu').Count) { '\$\{gpu\}|' } else { '' }
        $pcs = @(foreach ($p in $ProfilePath) { Get-ProfilePc $p })
        $covered = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
        foreach ($p in @($panels | Where-Object { $_.PSObject.Properties['targets'] })) {
            foreach ($t in $p.targets) {
                $q = $t.query
                if ($q.Replace($hostFilter, '') -match "(?!$gpu\`$timeFilter\b|\`$__interval\b|\`$\{__(from|to)\}|\`$/)(\`$[\w{]|\[\[\w)") { "panel $($p.id): Grafana would fill in part of: $q" }
                foreach ($m in [regex]::Matches($q, 'FROM "(\w+)"')) { if ($m.Groups[1].Value -ceq 'hwinfo') { "panel $($p.id) reads hwinfo" } }
                if ($q -notmatch 'time > now\(\) - ' -and $q -notmatch '\$timeFilter') { "panel $($p.id): no time filter: $q" }
                $parts = @(Read-SensorQuery $q)
                $n = [regex]::Matches($q, 'FROM "wtf_sensor"').Count
                if ($parts.Count -ne $n) { "panel $($p.id): $($parts.Count) of $n selections could be read: $q"; continue }
                foreach ($s in $parts) {
                    $where = "panel $($p.id) $($t.refId)"
                    if (-not $s.Where.Contains($hostFilter)) { "${where}: no host filter: $($s.Where)" }
                    foreach ($key in 'component', 'unit') { if (@($s.Filters | Where-Object { $_.Key -ceq $key -and $_.Op -ceq '=' }).Count -ne 1) { "${where}: not one ${key}: $($s.Where)" } }
                    if (@($s.Filters | Where-Object { $_.Key -ceq 'reading' -and $_.Op -cin '=', '=~' }).Count -ne 1) { "${where}: no reading filter: $($s.Where)" }
                    foreach ($f in $s.Filters) { if ($f.Key -ceq 'reading' -and $f.Op -ceq '=~' -and $f.Value -notmatch '^\^\(.*\)\$$') { "${where}: the reading filter is not anchored: $($f.Value)" } }
                    $games = @($s.Filters | Where-Object Key -ceq 'process').Count
                    if ($games -and @($s.Filters | Where-Object Key -ceq 'sensor').Count) { "${where}: games selected by their sensor" }
                    $any = $false; $value = $false
                    # The query is applied by compiled code (Read-SensorSelection): every query to every reading, for each GPU.
                    $selection = @(Read-SensorSelection "FROM ""wtf_sensor"" WHERE $($s.Where)")[0]
                    foreach ($pc in $pcs) {
                        foreach ($index in $pc.Gpus) {
                            $series = [ordered]@{}      # the tags the query groups by -> the places of the readings in that series
                            foreach ($n in $selection.Matching($pc.Tags, $index)) {
                                $null = $covered.Add($pc.Identities[$n]); $any = $true; if ($pc.Readings[$n].hasValue) { $value = $true }
                                $tags = $pc.Tags[$n]
                                $name = @(foreach ($k in $s.GroupBy) { if ($tags.ContainsKey($k)) { $tags[$k] } else { '' } }) -join "`n"
                                if ($series.Contains($name)) { $series[$name] += $n } else { $series[$name] = @($n) }
                            }
                            # One series, one quantity: a series over time is one reading; one value may be the highest or lowest of several.
                            foreach ($places in $series.Values) {
                                if ($places.Count -le 1) { continue }
                                $same = @(foreach ($n in $places) { $pc.Identities[$n] })
                                $extreme = $s.Select -cmatch '^(max|min)\("value"\)(?! -)' -and $q -notmatch 'GROUP BY time'
                                $spread = $s.Select -cmatch '^max\("value"\) - min\("value"\)'
                                # An alarm HWiNFO lists twice under one name: on when either is.
                                $alarm = $p.type -ceq 'state-timeline' -and $s.Select -cmatch '^max\("value"\)' -and @($same -replace '\|hwinfoReading=[^|]*', '' | Select-Object -Unique).Count -eq 1
                                if (-not $extreme -and -not $spread -and -not $alarm) { "${where}: one series mixes $(@($same | Select-Object -First 3) -join ' and '): $q" }
                            }
                        }
                    }
                    if (-not $any) { "${where} matches no reading of the profile: $($s.Where)" } elseif (-not $value) { "${where}: no reading of it had a value: $($s.Where)" }
                }
            }
        }
        # Names shown on screen: Grafana fills in $x and [[x]] there too.
        foreach ($p in $panels) {
            $shown = @("$($p.title)", "$($p.description)")
            if ($p.PSObject.Properties['options'] -and $p.options.PSObject.Properties['content']) { $shown += $p.options.content }
            if ($p.PSObject.Properties['targets']) { $shown += @($p.targets | ForEach-Object { "$($_.alias)" -replace '\$tag_\w+', '' }) }
            if ($p.PSObject.Properties['fieldConfig']) { $shown += @($p.fieldConfig.overrides | ForEach-Object { $_.properties } | Where-Object id -eq 'displayName' | ForEach-Object { "$($_.value)" }) }
            foreach ($text in $shown) { if ($text -match '\$[\w{]|\[\[\w') { "panel $($p.id): Grafana would fill in part of: $text" } }
        }
        if ($CaseDisplay) { return }
        # Every reading is reachable: in a query, or named in the list of sensors without a value.
        $list = @($panels | Where-Object id -eq 3900 | ForEach-Object { $_.options.content }) -join ''
        $silent = 0
        foreach ($pc in $pcs) {
            for ($n = 0; $n -lt $pc.Readings.Count; $n++) {
                if ($covered.Contains($pc.Identities[$n])) { continue }
                if ($pc.Readings[$n].hasValue) { "no panel shows $($pc.Identities[$n])" } else { $silent++ }
            }
        }
        if ($silent -and -not $list) { "$silent readings without a value are not listed" }
    }
    function Get-BasicReading {
        <# A PC with the parts nearly every PC has; tests add to it. #>
        New-SensorReading cpu cpu cpu_package_temperature celsius @{ cpuIndex = 0 } 'Test CPU' 'Package'
        New-SensorReading cpu cpu cpu_total_usage percent @{ cpuIndex = 0 } 'Test CPU' 'Total'
        New-SensorReading cpu cpu cpu_package_power watt @{ cpuIndex = 0 } 'Test CPU' 'Package'
        New-SensorReading drive 'drive[0]' drive_temperature celsius @{ driveId = '0' } 'Test SSD' 'Temperature'
        New-SensorReading system memory system_memory_usage percent @{} 'Memory' 'Load'
    }
    function Get-GpuReading([int]$Index, [string]$Kind, [string]$Name) {
        foreach ($r in @('gpu_temperature', 'celsius'), @('gpu_core_usage', 'percent'), @('gpu_power', 'watt'), @('gpu_core_clock', 'mhz')) {
            New-SensorReading gpu "gpu[$Index]" $r[0] $r[1] @{ gpuIndex = $Index; gpuKind = $Kind } $Name $r[0]
        }
    }
    $script:HwinfoProfile = New-Profile @(Get-HwinfoSensorReading) $true      # HWiNFO, a WireView, games and an NVIDIA card
}

Describe 'New-SensorDashboard: the example PC (LibreHardwareMonitor)' {
    BeforeAll { $script:Lhm = Get-Dashboard $LhmProfile }
    It 'has nothing wrong with its panels, layout and queries, and shows every reading' {
        @(Get-DashboardProblem $Lhm $LhmProfile) -join "`n" | Should -BeNullOrEmpty
    }
    It 'has nothing wrong for a Linux PC either (<Name>)' -ForEach @(@{ Name = 'all'; Without = '^$' }, @{ Name = 'no games'; Without = '^other$' }, @{ Name = 'no motherboard sensors'; Without = '^board$' }, @{ Name = 'no graphics card'; Without = '^gpu$' }) {
        $p = [IO.File]::ReadAllText((Join-Path $Repo 'examples\sensor-profile-kernel.json')) | ConvertFrom-Json
        $p.Readings = @($p.Readings | Where-Object { $_.component -notmatch $Without }); $p.ProcessReadings = @($p.ProcessReadings | Where-Object { $_.component -notmatch $Without })
        $path = Join-Path $TestDrive "kernel-$($Name -replace ' ', '-').json"; [IO.File]::WriteAllText($path, (ConvertTo-Json $p -Depth 20))
        @(Get-DashboardProblem (Get-Dashboard $path) $path) -join "`n" | Should -BeNullOrEmpty
        @(Get-DashboardProblem (Get-Dashboard $path -CaseDisplay) $path -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
    }
    It 'has the rows and panels of the 1.x dashboard this PC has readings for' {
        @($Lhm.panels | Where-Object type -eq 'row' | ForEach-Object { $_.title -replace ' - .*|: .*' }) | Should -Be @('Legend & help', 'Overview', 'Collector & pipeline health', 'Gaming', 'GPU',
            'GPU power connector (WireView)', 'CPU', 'System memory & DRAM', 'Power delivery, motherboard & cooling', 'Storage', 'Other devices', 'Network',
            'Windows Event Log & configuration changes', 'Benchmark sessions', 'All other sensors, by part and unit')
        $ids = Get-PanelId $Lhm
        foreach ($id in 101, 102, 201, 202, 203, 204, 108, 109, 111, 113, 301, 302, 303, 304, 305, 361, 401, 402, 404, 405, 501, 503, 602, 604, 605, 606, 701, 703, 2001, 3001) { $ids | Should -Contain $id }
        foreach ($id in 306, 403) { $ids | Should -Not -Contain $id }
    }
    It 'gives fan speeds the unit for revolutions: "rpm" is reads per minute in Grafana' {
        foreach ($d in (Get-Dashboard $LhmProfile), ([IO.File]::ReadAllText((Join-Path $Repo 'examples\dashboard.json')) | ConvertFrom-Json)) {
            $units = @(Get-Panel $d | Where-Object { $_.PSObject.Properties['fieldConfig'] } | ForEach-Object { $_.fieldConfig.defaults.unit })
            $units | Should -Contain 'rotrpm'; $units | Should -Not -Contain 'rpm'
        }
    }
    It 'never asks for HWiNFO' {
        # HWiNFO64 is one of the programs that are not games.
        ($Lhm | ConvertTo-Json -Depth 100) | Should -Not -Match 'hwinfo(?!64\|)'
    }
    It 'has no gaming panels when the games'' readings are turned off' {
        $path = Join-Path $TestDrive 'lhm-nogames.json'; Copy-Item -LiteralPath $LhmProfile -Destination $path
        Set-ProfileGameReading -Path $path -Enabled $false | Should -BeFalse
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @($d.panels | Where-Object type -eq 'row' | ForEach-Object title) | Should -Not -Contain 'Gaming'
        foreach ($id in 101, 102, 201, 202, 203, 204) { Get-PanelId $d | Should -Not -Contain $id }
        ($d | ConvertTo-Json -Depth 100) | Should -Not -Match 'hwinfo'
        $c = Get-Dashboard $path -CaseDisplay
        @(Get-DashboardProblem $c $path -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
        @(Get-Panel $c | ForEach-Object title) | Should -Not -Contain 'FPS'; @(Get-Panel $c).Count | Should -Be 6
    }
    It 'has no PCIe error panel, and says that the PCIe traffic panel shows no errors' {
        foreach ($p in Get-Panel $Lhm) { "$($p.title)" | Should -Not -Match 'recover|PCIe error|link health' }
        @(Get-PanelId $Lhm) | Should -Not -Contain 308
        @(Get-PanelId $Lhm) | Should -Not -Contain 106
        @(Get-Panel $Lhm | Where-Object id -eq 309)[0].description | Should -Match 'error'
    }
    It 'lists the probes that gave no value by name instead of drawing an empty graph' {
        $text = @(Get-Panel $Lhm | Where-Object id -eq 3900)[0].options.content
        ([regex]::Matches($text, '(?m)^- ')).Count | Should -Be 4
        $text | Should -Match 'scan the hardware again'
    }
    It 'collapses the row with all other sensors' {
        $row = @($Lhm.panels | Where-Object type -eq 'row')[-1]
        $row.title | Should -Be 'All other sensors, by part and unit'
        $row.collapsed | Should -BeTrue
        @($row.panels).Count | Should -BeGreaterThan 10
    }
    It 'writes the same file every time' {
        (Get-Dashboard $LhmProfile -Text) -ceq (Get-Dashboard $LhmProfile -Text -Again) | Should -BeTrue
    }
    It 'offers the datasource, the PC and the GPU, whose value is its index' {
        @($Lhm.templating.list | ForEach-Object name) | Should -Be @('ds', 'host', 'gpu')
        $Lhm.templating.list[1].query | Should -Be 'SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "host"'
        $Lhm.templating.list[2].query | Should -Match '^GPU 0 - [^:,]+ : 0(,|$)'
    }
    It 'says in Last seen which source each time is of' {
        $p = @($Repo | ForEach-Object { [IO.File]::ReadAllText((Join-Path $_ 'examples\sensor-dashboard-lhm.json')) | ConvertFrom-Json } | ForEach-Object { $_.panels; $_.panels.panels } | Where-Object { $_ -and $_.id -eq 1002 })[0]
        # Grafana shows the Time field here, which an alias does not name.
        foreach ($q in $p.targets) {
            $t = @($p.transformations | Where-Object { $_.filter.options -ceq $q.refId })
            $t.Count | Should -Be 1; $t[0].options.renameByName.Time | Should -Be $q.alias
            $q.alias -match $p.options.reduceOptions.fields.Trim('/') | Should -BeTrue -Because 'only the fields that match are shown'
        }
    }
    It 'is kept in step with examples/sensor-dashboard-lhm.json' {
        # Numbers are written as 1 or 1.0 depending on the PowerShell version, so the content is compared, not the bytes.
        $want = [IO.File]::ReadAllText((Join-Path $Repo 'examples\sensor-dashboard-lhm.json')) | ConvertFrom-Json | ConvertTo-Json -Depth 100 -Compress
        ($want -replace '(\d)\.0(?=[,}\]])', '$1') -ceq (($Lhm | ConvertTo-Json -Depth 100 -Compress) -replace '(\d)\.0(?=[,}\]])', '$1') |
            Should -BeTrue -Because 'the example is made by New-SensorDashboard.ps1 (docs/development.md, "After changing a generator")'
    }
}

Describe 'New-SensorDashboard: one PC''s own dashboard' {
    It 'fixes the PC, and has a uid of its own next to the 1.x dashboard' {
        $d = Get-Dashboard $LhmProfile @{ HostName = 'TEST-A-PC' }
        Import-Module (Join-Path $Scripts 'DashboardKit.psm1') -Force
        $d.uid | Should -Be 'wintelefluxana-pc2-test-a-pc'
        $d.uid | Should -Not -Be (Get-PcDashboardUid 'TEST-A-PC')
        $d.title | Should -BeLike '*: TEST-A-PC'
        @($d.templating.list | Where-Object name -eq 'host')[0].type | Should -Be 'constant'
        @(Get-DashboardProblem $d $LhmProfile) -join "`n" | Should -BeNullOrEmpty
        (Get-PcDashboardUid 'a-very-long-dns-host-name-for-this-pc' -Sensor).Length | Should -BeLessOrEqual 40
    }
    It 'uses the title, uid, datasource and interval it is given' {
        $d = Get-Dashboard $LhmProfile @{ Title = 'My PC'; Uid = 'my-uid'; Datasource = 'Other source'; CollectionIntervalSeconds = 5 }
        $d.title | Should -Be 'My PC'; $d.uid | Should -Be 'my-uid'
        $d.templating.list[0].current.text | Should -Be 'Other source'
        @(Get-PanelQuery $d 1003)[0] | Should -Match '\* 5 \*'
    }
    It 'refuses a 1.x hardware profile' {
        { Get-Dashboard (Join-Path $Repo 'examples\hardware-profile.json') } | Should -Throw
    }
}

Describe 'New-SensorDashboard: other hardware' {
    It 'is right for a PC without a GPU' {
        $path = New-Profile @(Get-BasicReading)
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @($d.templating.list | ForEach-Object name) | Should -Be @('ds', 'host')
        @(Get-PanelId $d | Where-Object { $_ -ge 300 -and $_ -lt 400 }).Count | Should -Be 0
        @($d.panels | Where-Object { $_.type -eq 'row' -and $_.title -match 'GPU' }).Count | Should -Be 0
        ($d | ConvertTo-Json -Depth 100) | Should -Not -Match '\$\{gpu\}'
    }
    It 'is right for a PC with only an integrated GPU' {
        $path = New-Profile (@(Get-BasicReading) + @(Get-GpuReading 0 integrated 'Test Graphics'))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        Get-PanelId $d | Should -Contain 301
        @($d.templating.list | Where-Object name -eq 'gpu')[0].query | Should -Be 'GPU 0 - Test Graphics : 0'
    }
    It 'offers every GPU, the primary one first, and never mixes them' {
        $path = New-Profile (@(Get-BasicReading) + @(Get-GpuReading 0 integrated 'Test Graphics') + @(Get-GpuReading 1 discrete 'Test: Card, big') + @(Get-GpuReading 2 discrete 'Test Card 2'))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        $primary = ([IO.File]::ReadAllText($path) | ConvertFrom-Json).Gpu.GpuIndex
        $query = @($d.templating.list | Where-Object name -eq 'gpu')[0].query
        $query | Should -Match "^GPU $primary - "
        @($query.Split(',')).Count | Should -Be 3
        foreach ($q in Get-PanelQuery $d 301, 302, 303, 304) { $q | Should -Match '"gpuIndex" = ''\$\{gpu\}''' }
    }
    It 'shows one power value per GPU when the GPUs report different power readings' {
        $path = New-Profile (@(Get-BasicReading) + @(Get-GpuReading 1 discrete 'Test Card') + @(
                (New-SensorReading gpu 'gpu[1]' gpu_core_power watt @{ gpuIndex = 1; gpuKind = 'discrete' } 'Test Card' 'Core')
                (New-SensorReading gpu 'gpu[0]' gpu_core_power watt @{ gpuIndex = 0; gpuKind = 'integrated' } 'Test Graphics' 'Core')))
        $readings = @(Get-ProfileReading $path)
        foreach ($case in $false, $true) {
            $d = Get-Dashboard $path -CaseDisplay:$case
            @(Get-DashboardProblem $d $path -CaseDisplay:$case) -join "`n" | Should -BeNullOrEmpty
            $queries = @(Get-PanelQuery $d $(if ($case) { 6 } else { 108 }) | Where-Object { $_ -match "'gpu'" })
            foreach ($gpu in '0', '1') {
                @($queries | Where-Object { $part = Read-SensorQuery $_; @($readings | Where-Object { Test-SensorQueryMatch $part $_ $gpu }).Count }).Count | Should -Be 1 -Because "GPU $gpu"
            }
        }
    }
    It 'draws each of several drives, and shows the hottest one in the overview' {
        $path = New-Profile (@(Get-BasicReading) + @(1..3 | ForEach-Object { New-SensorReading drive "drive[$_]" drive_temperature celsius @{ driveId = "$_" } "Test SSD $_" 'Temperature' }))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @(Get-PanelQuery $d 701)[0] | Should -Match 'GROUP BY time\(\$__interval\), "sensor", "driveId"'
        @(Get-PanelQuery $d 109 | Where-Object { $_ -match 'drive_temperature' }) | Should -Match '^SELECT max'
        @(@(Get-Panel $d | Where-Object id -eq 701)[0].fieldConfig.overrides | Where-Object { $_.matcher.options -eq '2' }).properties[0].value | Should -Be 'Test SSD 2'
    }
    It 'leaves the fan panels out for a PC without fans' {
        $path = New-Profile @(Get-BasicReading)
        $ids = Get-PanelId (Get-Dashboard $path)
        $ids | Should -Not -Contain 605
        $ids | Should -Not -Contain 606
    }
    It 'gives unknown devices, power supplies and batteries panels of their own' {
        $path = New-Profile (@(Get-BasicReading) + @(
                (New-SensorReading other 'other[thing]' thing_temperature celsius @{} 'Unknown thing' 'Thing')
                (New-SensorReading other 'other[thing]' thing_state none @{} 'Unknown thing' 'State')
                (New-SensorReading psu 'psu[0]' psu_output_power watt @{} 'Test PSU' 'Output')
                (New-SensorReading battery 'battery[0]' battery_level percent @{} 'Test battery' 'Level')))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        $titles = @(Get-Panel $d | ForEach-Object { $_.title })
        foreach ($t in 'Unknown thing: temperatures', 'Unknown thing: readings without a unit', 'Test PSU: power', 'Test battery: load and levels') { $titles | Should -Contain $t }
    }
    It 'stays valid with more devices than get panels of their own: the rest is in the last row' {
        $path = New-Profile (@(Get-BasicReading) + @(1..45 | ForEach-Object { New-SensorReading other "other[thing$_]" thing_temperature celsius @{} "Thing $_" 'Temperature' }))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @(Get-PanelId $d | Where-Object { $_ -ge 2001 -and $_ -lt 3000 }).Count | Should -Be 40
        @(@($d.panels)[-1].panels | ForEach-Object title) | Should -Contain 'Other device: temperatures'
    }
    It 'is right for a PC with HWiNFO as its source: games, WireView and limits' {
        $path = $HwinfoProfile
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        $ids = Get-PanelId $d
        foreach ($id in 101, 102, 110, 114, 201, 202, 203, 204, 306, 307, 361, 366, 403, 406, 504, 601, 603) { $ids | Should -Contain $id }
        # PresentMon values without a panel of their own are in the last row, per game.
        @(@($d.panels)[-1].panels | ForEach-Object title) | Should -Contain 'Games: other frame rates'
        # Its PCIe counters are drawn as plain readings only, without a verdict.
        foreach ($p in Get-Panel $d) { "$($p.title)" | Should -Not -Match 'recover|PCIe error' }
        foreach ($p in @(Get-Panel $d | Where-Object { $_.PSObject.Properties['targets'] -and @($_.targets | Where-Object { $_.query -match 'recover|crc_error|nak' }).Count })) { $p.id | Should -BeGreaterThan 3000 }
    }
    It 'shows each WireView alarm once, by its name, although HWiNFO lists every one twice' {
        $wv = 'other[thermal_grizzly_wireview_pro_ii]'; $name = 'Thermal Grizzly WireView Pro II'
        $flags = foreach ($f in @('over_current_limit_exceeded_wire', 'Over Current Limit Exceeded (Wire)', '08000009'), @('current_imbalance', 'Current Imbalance', '0800000b')) {
            New-SensorReading other $wv $f[0] count @{} $name $f[1]
            New-SensorReading other $wv $f[0] count @{ hwinfoReading = $f[2] } $name $f[1]
        }
        $path = New-Profile (@(Get-BasicReading) + @($flags) + @(New-SensorReading other $wv fan_duty_usage percent @{} $name 'Fan Duty'))
        $d = Get-Dashboard $path
        $p = @(Get-Panel $d | Where-Object id -eq 366)[0]
        @($p.targets).Count | Should -Be 1
        $p.targets[0].alias | Should -Be '$tag_reading'
        $p.targets[0].query | Should -Match '^SELECT max\("value"\)' -Because 'an alarm shows when either of the two reports it'
        $p.targets[0].query | Should -Not -Match 'hwinfoReading'
        @($p.fieldConfig.overrides | ForEach-Object { $_.properties[0].value }) | Should -Be @('Current Imbalance', 'Over Current Limit Exceeded (Wire)')
        $p.gridPos.h | Should -BeGreaterOrEqual 7 -Because 'six names have to fit above each other'
        $fan = @(Get-Panel $d | Where-Object id -eq 367)[0]
        $fan.targets[0].query | Should -Match 'GROUP BY [^)]*\([^)]*\)[^)]*"reading"'
    }
    It 'names the series of the last row as the source does, or in plain words, not by the internal reading name' {
        $path = New-Profile (@(Get-BasicReading) + @(
            New-SensorReading cpu cpu0 cpu_iod_average_temperature celsius @{} 'CPU [#0]: Test' 'CPU IOD (average)'
            New-SensorReading cpu cpu0 cpu_vdd_misc_vrm_temperature celsius @{} 'CPU [#0]: Test' 'CPU VDD_MISC VRM'
            0..1 | ForEach-Object { New-SensorReading cpu cpu0 cpu_core_vid volt @{ coreIndex = "$_" } 'CPU [#0]: Test' "Core $_ VID" }))
        $d = Get-Dashboard $path
        $names = { param($title) $p = @(Get-Panel $d | Where-Object title -eq $title)[0]; @($p.fieldConfig.overrides | ForEach-Object { $_.properties | Where-Object id -eq 'displayName' | ForEach-Object { $_.value } }) }
        & $names 'CPU: temperatures' | Should -Contain 'CPU IOD (average)'
        & $names 'CPU: temperatures' | Should -Contain 'CPU VDD_MISC VRM'
        & $names 'CPU: voltages' | Should -Be @('CPU core VID core 0', 'CPU core VID core 1') -Because 'every core has its own name for it at the source'
    }
    It 'draws a state until the next reading, not only at the moment of each, and leaves real gaps empty' {
        $d = Get-Dashboard $HwinfoProfile
        $states = @(Get-Panel $d | Where-Object type -eq 'state-timeline'); $states.Count | Should -BeGreaterThan 2
        $line = @(Get-Panel $d | Where-Object type -eq 'timeseries')[0].fieldConfig.defaults.custom.spanNulls
        foreach ($p in $states) { $p.fieldConfig.defaults.custom.spanNulls | Should -Be $line }
    }
    It 'shows games by the process tag, without background programs, never by the per-process sensor' {
        $queries = @(Get-PanelQuery (Get-Dashboard $HwinfoProfile) | Where-Object { $_ -match '"process"' })
        $queries.Count | Should -BeGreaterThan 8
        foreach ($q in $queries) {
            $q | Should -Not -Match 'presentmon'
            $q | Should -Match '"process" =~ /\\\.exe\$/ AND "process" !~ /\^\(dwm\|'
            if ($q -match 'GROUP BY') { $q | Should -Match 'GROUP BY [^)]*(\([^)]*\)[^)]*)?"process"' }
        }
    }
    It 'covers the readings of several PCs in one dashboard' {
        $second = New-Profile (@(Get-BasicReading) + @(Get-GpuReading 0 integrated 'Test Graphics'))
        $d = Get-Dashboard @($LhmProfile, $second)
        @(Get-DashboardProblem $d @($LhmProfile, $second)) -join "`n" | Should -BeNullOrEmpty
        @($d.templating.list | Where-Object name -eq 'gpu')[0].query | Should -Match '^SHOW TAG VALUES FROM "wtf_sensor" WITH KEY = "gpuIndex"'
    }
}

Describe 'New-SensorDashboard: readings without a value yet (hasValue)' {
    It 'makes no panel from them, and lists them by name' {
        $path = New-Profile (@(Get-BasicReading) + @(New-SensorReading board board chassis_fan_speed rpm @{ header = 'fan1' } 'Test board' 'Fan #1' lhm $false))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        Get-PanelId $d | Should -Not -Contain 605
        @(Get-Panel $d | Where-Object id -eq 3900)[0].options.content | Should -Match '(?m)^- Test board: Fan \\#1 \(rpm\)'
    }
    It 'keeps them in the panel of others like them that had a value, so they appear once they report' {
        $path = New-Profile (@(Get-BasicReading) + @(
                (New-SensorReading other 'other[thing]' probe_1_temperature celsius @{} 'Unknown thing' 'Probe 1')
                (New-SensorReading other 'other[thing]' probe_2_temperature celsius @{} 'Unknown thing' 'Probe 2' lhm $false)))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @(Get-PanelQuery $d 2001)[0] | Should -Match 'probe_1_temperature\|probe_2_temperature'
        Get-PanelId $d | Should -Not -Contain 3900
    }
    It 'gives a valid dashboard when no sensor had a value' {
        $path = New-Profile @(Get-BasicReading | ForEach-Object { $_.hasValue = $false; $_ })
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        @(Get-PanelQuery $d | Where-Object { $_ -match '"wtf_sensor"' }).Count | Should -Be 0
        foreach ($id in 1001, 801, 3900) { Get-PanelId $d | Should -Contain $id }
    }
}

Describe 'Queries on wtf_sensor' {
    It 'finds the same devices when names hold quotes, slashes, regex characters or Grafana variables' {
        $path = New-Profile (@(Get-BasicReading) + @(Get-HostileSensorReading))
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        # The names Grafana's legend uses: the tag's own value, matched as it is.
        $odd = @(Get-HostileSensorReading | Where-Object component -eq 'drive')[0].tags.driveId
        @(@(Get-Panel $d | Where-Object id -eq 701)[0].fieldConfig.overrides | ForEach-Object { $_.matcher.options }) | Should -Contain $odd
    }
    It 'keeps one name in two units, and two readings under one name, apart' {
        $twice = New-SensorReading other 'other[thing]' level percent @{} 'Unknown thing' 'Level' hwinfo
        $again = New-SensorReading other 'other[thing]' level percent @{ hwinfoReading = '0000beef' } 'Unknown thing' 'Level' hwinfo
        $volt = New-SensorReading other 'other[thing]' level volt @{} 'Unknown thing' 'Level' hwinfo
        $path = New-Profile @($twice, $again, $volt)
        $d = Get-Dashboard $path
        @(Get-DashboardProblem $d $path) -join "`n" | Should -BeNullOrEmpty
        $queries = @(Get-PanelQuery $d | Where-Object { $_ -match '"reading" = ''level''' })
        $queries.Count | Should -Be 2
        @($queries | Where-Object { $_ -match '"unit" = ''percent''' })[0] | Should -Match 'GROUP BY time\(\$__interval\), "sensor", "reading", "hwinfoReading"'
    }
    It 'is refused by the check these tests use when a filter is missing or a series is mixed' {
        # So the check itself is known to fail on each kind of mistake.
        $path = New-Profile (@(Get-BasicReading) + @(1..2 | ForEach-Object { New-SensorReading other 'other[thing]' "probe_${_}_temperature" celsius @{} 'Unknown thing' "Probe $_" }))
        $change = {
            param([string]$From, [string]$To)
            $json = Get-Dashboard $path -Text
            $q = @(Get-Panel ($json | ConvertFrom-Json) | Where-Object id -eq 2001)[0].targets[0].query
            $q.Contains($From) | Should -BeTrue -Because "'$From' is in $q"
            $d = $json | ConvertFrom-Json
            @(Get-Panel $d | Where-Object id -eq 2001)[0].targets[0].query = $q.Replace($From, $To)
            @(Get-DashboardProblem $d $path) -join "`n"
        }
        & $change ' AND "unit" = ''celsius''' '' | Should -Match 'not one unit'
        & $change '"component" = ''other'' AND ' '' | Should -Match 'not one component'
        & $change '"host" =~ /^$host$/ AND ' '' | Should -Match 'no host filter'
        & $change ', "reading"' '' | Should -Match 'one series mixes'
        & $change 'probe_1_temperature|' '' | Should -Match 'no panel shows other\|other\[thing\]\|probe_1_temperature'
        & $change '/^(probe_1' '/(probe_1' | Should -Match 'not anchored'
    }
}

Describe 'Case display from a 2.0 profile' {
    It 'has the tiles this PC has readings for, from wtf_sensor' {
        $d = Get-Dashboard $LhmProfile -CaseDisplay
        @(Get-DashboardProblem $d $LhmProfile -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
        @(Get-Panel $d | ForEach-Object title) | Should -Contain 'FPS'
        @(Get-Panel $d).Count | Should -Be 7
        $d.uid | Should -BeExactly 'wintelefluxana-case2' -Because 'the 1.x PCs on a shared Grafana use wintelefluxana-case'
        @($d.templating.list | Where-Object name -eq 'gpu')[0].query | Should -Match ' : 0'
        ($d | ConvertTo-Json -Depth 100) | Should -Not -Match 'hwinfo(?!64\|)'
    }
    It 'shows the frame rate when the PC''s source has it' {
        $path = New-Profile @(Get-HwinfoSensorReading)
        $d = Get-Dashboard $path -CaseDisplay
        @(Get-DashboardProblem $d $path -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
        @(Get-Panel $d).Count | Should -Be 7
        @(Get-PanelQuery $d | Where-Object { $_ -match '"process"' }).Count | Should -Be 1
    }
    It 'works in every shape, with chosen tiles, and without a GPU' {
        foreach ($shape in 'Wide', 'Tall', 'Small') {
            @(Get-DashboardProblem (Get-Dashboard $LhmProfile @{ Shape = $shape } -CaseDisplay) $LhmProfile -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
        }
        @(Get-Panel (Get-Dashboard $LhmProfile @{ Tiles = 'GpuTemp', 'CpuTemp' } -CaseDisplay)).Count | Should -Be 2
        $path = New-Profile @(Get-BasicReading)
        $d = Get-Dashboard $path -CaseDisplay
        @(Get-DashboardProblem $d $path -CaseDisplay) -join "`n" | Should -BeNullOrEmpty
        @(Get-Panel $d).Count | Should -Be 3
        @($d.templating.list | ForEach-Object name) | Should -Be @('ds', 'host')
    }
    It 'refuses a mix of 1.x and 2.0 profiles, and -NoPrune' {
        { Get-Dashboard @($LhmProfile, (Join-Path $Repo 'examples\hardware-profile.json')) -CaseDisplay } | Should -Throw '*mix of 1.x and 2.0*'
        { Get-Dashboard $LhmProfile @{ NoPrune = $true } -CaseDisplay } | Should -Throw '*NoPrune*'
    }
}
