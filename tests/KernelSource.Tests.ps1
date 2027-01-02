# The dashboards of a Linux PC: a 2.0 profile whose source is "kernel" (linux/ltfa/collect.py). What decides is that source, never
# the system these tests run on: they run under Windows PowerShell 5.1, PowerShell 7 and PowerShell on Linux. The PC is made up
# (examples/sensor-scan-kernel.json). ASCII on purpose (Windows PowerShell 5.1).

BeforeDiscovery {
    $script:Pcs = 'the example', 'no games', 'no motherboard sensors', 'one graphics card', 'integrated graphics only', 'two discrete cards', 'without the root part'
    $script:Kinds = 'Full', 'Canvas', 'Phone', 'Case', 'Preview'
    $script:Each = @(foreach ($pc in $script:Pcs) { foreach ($kind in $script:Kinds) { @{ Pc = $pc; Kind = $kind } } })
}

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path (Join-Path $Repo 'src') 'scripts'
    $script:ScanPath = Join-Path (Join-Path $Repo 'examples') 'sensor-scan-kernel.json'
    $script:Example = Join-Path (Join-Path $Repo 'examples') 'sensor-profile-kernel.json'
    $script:Lhm = Join-Path (Join-Path $Repo 'examples') 'sensor-profile-lhm.json'
    foreach ($m in 'Wtf.Common', 'HardwareProfile', 'SensorProfile', 'DashboardKit', 'SensorQuery', 'Dashboards') { Import-Module (Join-Path $Scripts "$m.psm1") -Force }
    $script:HostName = 'EXAMPLE-PC'
    $script:Facts = Get-SensorProfileHostFact -ComputerName $HostName -SystemDrive '/' -LogicalProcessors 16 -NvidiaSmiAvailable $false

    function New-KernelFixture([string]$Path, [scriptblock]$Change = {}) {
        <# The profile of the made-up PC after a change of its scan ($args[0]). #>
        $scan = [IO.File]::ReadAllText($script:ScanPath) | ConvertFrom-Json
        # PowerShell 7 reads the time as a date.
        $scan.generatedUtc = '2027-01-01T12:00:00+00:00'
        & $Change $scan
        $file = "$Path.scan"
        [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $scan -Depth 8))
        try { Write-SensorProfile -Profile (New-SensorProfile -ScanPath $file -HostFacts $script:Facts) -Path $Path } finally { Remove-Item -LiteralPath $file }
    }
    $script:Changes = @{
        'the example'              = { }
        'no games'                 = { $args[0].processReadings = @() }
        'no motherboard sensors'   = { $args[0].readings = @($args[0].readings | Where-Object { $_.component -notin 'board', 'dimm' }) }
        'one graphics card'        = { $args[0].readings = @($args[0].readings | Where-Object { $_.sensor -cne 'gpu[1]' }) }
        'integrated graphics only' = { $args[0].readings = @($args[0].readings | Where-Object { $_.sensor -cne 'gpu[0]' }) }
        'two discrete cards'       = {
            $args[0].readings = @($args[0].readings | Where-Object { $_.sensor -cne 'gpu[1]' }) + @($args[0].readings | Where-Object { $_.sensor -ceq 'gpu[0]' } | ForEach-Object {
                    $r = $_ | ConvertTo-Json -Depth 5 | ConvertFrom-Json
                    $r.metricKey = $r.metricKey.Replace('gpu[0]', 'gpu[1]').Replace('gpuIndex=0', 'gpuIndex=1'); $r.sensor = 'gpu[1]'; $r.tags.gpuIndex = '1'; $r })
        }
        # What only root can read: frame rates, CPU power, the board's chip and the drives' health.
        'without the root part'    = {
            $args[0].processReadings = @()
            $args[0].readings = @($args[0].readings | Where-Object { $_.component -cne 'board' -and $_.reading -cne 'cpu_package_power' -and
                    -not ($_.component -ceq 'drive' -and $_.reading -cnotmatch '^(drive_temperature|temperature_\d_temperature|drive_rate|drive_used_space)$') })
        }
    }
    $script:Made = @{}
    function Get-ProfileFile([string]$Pc) {
        $path = Join-Path $TestDrive "$($Pc -replace ' ', '-').json"
        if (-not (Test-Path -LiteralPath $path)) { New-KernelFixture $path $script:Changes[$Pc] }
        $path
    }
    function Get-Text([string]$Pc, [string]$Kind) {
        $key = "$Pc|$Kind"
        if (-not $script:Made.ContainsKey($key)) {
            $out = Join-Path $TestDrive "$($key -replace '[ |]', '-').out.json"
            $options = switch ($Kind) { 'Phone' { @{ Phone = $true } } 'Preview' { @{ Preview = $true; PreviewState = 'Warning' } } default { @{} } }
            $script = switch ($Kind) { 'Full' { 'New-SensorDashboard.ps1' } 'Case' { 'New-CaseDisplayDashboard.ps1' } default { 'New-CanvasDashboard.ps1' } }
            & (Join-Path $script:Scripts $script) -ProfilePath (Get-ProfileFile $Pc) -OutFile $out -HostName $script:HostName @options 6>$null | Out-Null
            $script:Made[$key] = [IO.File]::ReadAllText($out)
        }
        $script:Made[$key]
    }
    function Get-Made([string]$Pc, [string]$Kind) { Get-Text $Pc $Kind | ConvertFrom-Json }
    function Get-Panel($Dashboard) { foreach ($p in $Dashboard.panels) { $p; if ($p.PSObject.Properties['panels']) { $p.panels } } }
    function Get-OnePanel($Dashboard, [int]$Id) { @(Get-Panel $Dashboard | Where-Object id -eq $Id)[0] }
    function Get-QueryText($Node) {
        <# Every query in a dashboard: panels, variables and annotations. #>
        if ($Node -is [Management.Automation.PSCustomObject]) { foreach ($p in $Node.PSObject.Properties) { if ($p.Name -ceq 'query' -and $p.Value -is [string]) { $p.Value } else { Get-QueryText $p.Value } } }
        elseif ($Node -is [object[]]) { foreach ($x in $Node) { Get-QueryText $x } }
    }
    function Get-VisibleText($Node) {
        <# Every text of a dashboard but its queries, addresses and pictures: more than what people see, never less. #>
        if ($Node -is [string]) { $Node }
        elseif ($Node -is [Management.Automation.PSCustomObject]) { foreach ($p in $Node.PSObject.Properties) { if ($p.Name -cnotin 'query', 'url', 'uid', 'refId', 'backgroundImage', 'image') { Get-VisibleText $p.Value } } }
        elseif ($Node -is [object[]]) { foreach ($x in $Node) { Get-VisibleText $x } }
    }
    $script:NotOnLinux = '(?i)hwinfo|LibreHardwareMonitor|PresentMon|WHEA|Windows|\bWTFA\b|install\.ps1|\.ps1\b|nvidia-smi|hardware-profile\.json|event log|Kernel-Power|page file|pagefile|commit charge|tray icon|\bTDR\b'
    # Lines and parts a text may name on Windows only: nvidia-smi's, and those linux/ltfa/collect.py never writes.
    $script:NotOnLinux += '|slowdown (line|temperature|threshold)|PCIe bus load|its rails|CPU telemetry|at the GPU'
    # What collect.py and Telegraf on Linux write, and a pause.
    $script:Measurements = 'wtf_sensor', 'wtf_collector_health', 'wtf_collection_pause', 'wtf_benchmark', 'wtf_benchmark_span', 'system', 'mem', 'internal_agent', 'internal_write'
}

Describe 'The made-up Linux PC in examples/' {
    It 'is what the module makes from the made-up scan' {
        # A change here is a change of the profile: set WTF_UPDATE_SENSOR_PROFILE=1, run this test and review the diff.
        $made = New-SensorProfile -ScanPath $script:ScanPath -HostFacts $script:Facts
        if ($env:WTF_UPDATE_SENSOR_PROFILE -eq '1') { Write-SensorProfile -Profile $made -Path $script:Example }
        $path = Join-Path $TestDrive 'again.json'
        Write-SensorProfile -Profile $made -Path $path
        $canonical = { param($File) [IO.File]::ReadAllText($File) | ConvertFrom-Json | ConvertTo-Json -Depth 10 -Compress }
        (& $canonical $script:Example) | Should -BeExactly (& $canonical $path)
    }
    It 'has what the dashboards have to handle' {
        $p = Read-SensorProfile -Path $script:Example
        $p.Source | Should -BeExactly 'kernel'
        $p.SystemDrive | Should -BeExactly '/'
        @($p.Gpus | ForEach-Object Integrated) | Should -Be @($false, $true)
        $p.Gpu.NvidiaSmi | Should -BeFalse
        $p.PresentMon.Enabled | Should -BeTrue
        @($p.ProcessReadings).Count | Should -Be 17
    }
}

Describe 'A profile of the source kernel' {
    It 'needs nothing from the host that only Windows has' {
        $name = Get-WtfHostName      # asked before: on Windows the first time needs the compiler, and that SystemRoot
        $saved = @{}; foreach ($n in 'SystemRoot', 'SystemDrive', 'COMPUTERNAME') { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
        try {
            foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $null) }
            Mock -ModuleName SensorProfile Get-Command { } -ParameterFilter { $Name -contains 'Get-CimInstance' }
            $h = Get-SensorProfileHostFact
        } finally { foreach ($n in $saved.Keys) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) } }
        $h.ComputerName | Should -BeExactly $name
        $h.SystemDrive | Should -BeExactly '/'
        $h.LogicalProcessors | Should -Be ([Environment]::ProcessorCount)
        $h.NvidiaSmiAvailable | Should -BeFalse
    }
    It 'has no drive letter and no nvidia-smi, whatever PC makes it' {
        $facts = Get-SensorProfileHostFact -ComputerName 'TEST-A-PC' -SystemDrive 'C:' -LogicalProcessors 16 -NvidiaSmiAvailable $true
        $scan = Join-Path $TestDrive 'nvidia.scan'
        [IO.File]::WriteAllText($scan, [IO.File]::ReadAllText($script:ScanPath).Replace('AMD Radeon RX Example', 'NVIDIA GeForce RTX Example'))
        $p = New-SensorProfile -ScanPath $scan -HostFacts $facts
        $p.SystemDrive | Should -BeExactly '/'
        $p.Gpu.Vendor | Should -Be 'NVIDIA'
        $p.Gpu.NvidiaSmi | Should -BeFalse
    }
    It 'may have / as its system drive; another source may not' {
        $p = [IO.File]::ReadAllText($script:Lhm) | ConvertFrom-Json
        $p.SystemDrive = '/'
        @(Test-SensorProfile -Profile $p) -join ' ' | Should -Match 'SystemDrive must be a drive'
        @(Test-SensorProfile -Profile (Read-SensorProfile -Path $script:Example)) | Should -BeNullOrEmpty
    }
    It 'is told apart by its source, and not mixed with a Windows PC' {
        $linux = Read-SensorProfile -Path $script:Example; $windows = Read-SensorProfile -Path $script:Lhm
        Test-KernelProfile $linux | Should -BeTrue
        Test-KernelProfile $windows | Should -BeFalse
        Test-KernelProfile @($linux, $linux) | Should -BeTrue
        { Test-KernelProfile @($windows, $linux) } | Should -Throw '*mix of Linux and Windows PCs*'
        foreach ($s in 'New-SensorDashboard.ps1', 'New-CaseDisplayDashboard.ps1') {
            { & (Join-Path $script:Scripts $s) -ProfilePath $script:Lhm, $script:Example -OutFile (Join-Path $TestDrive 'mix.json') 6>$null } | Should -Throw '*mix of Linux and Windows PCs*'
        }
    }
}

Describe 'Writing a file in one step' {
    It 'replaces what was there and leaves no temporary file' {
        $dir = Join-Path $TestDrive 'atomic'; $null = New-Item -ItemType Directory -Path $dir
        $path = Join-Path $dir 'a.json'
        Write-Utf8File -Path $path -Content 'first'
        Write-Utf8File -Path $path -Content 'second'
        [IO.File]::ReadAllText($path) | Should -BeExactly 'second'
        @(Get-ChildItem -LiteralPath $dir -Force | ForEach-Object Name) | Should -Be @('a.json')
    }
}

Describe 'The game filter' {
    It 'takes every game of a Linux PC: a native one has no .exe' {
        Get-GameFilter (Read-SensorProfile -Path $script:Example) | Should -BeExactly '"source" = ''kernel'''
    }
    It 'stays what it was for a Windows PC' {
        Get-GameFilter (Read-SensorProfile -Path $script:Lhm) | Should -Match '^"process" =~ /\\\.exe\$/ AND "process" !~ /\^\(.+\)\\\.exe\$/$'
    }
    It 'is in every query for a game' {
        foreach ($kind in 'Full', 'Canvas', 'Phone', 'Case') {
            $games = @(Get-QueryText (Get-Made 'the example' $kind) | Where-Object { $_ -match 'framerate|frame_time|gpu_busy' })
            $games.Count | Should -BeGreaterThan 0
            @($games | Where-Object { $_ -match '\.exe' -or -not $_.Contains('"source" = ''kernel''') }) | Should -BeNullOrEmpty
        }
    }
    It 'the Canvas and phone overview show a <What> as <Shown>' -TestCases @(
        @{ What = 'native game'; Process = 'example-game'; Shown = 'example-game' }
        @{ What = 'Windows game'; Process = 'example-game.exe'; Shown = 'example-game' }
        @{ What = 'long name'; Process = 'the-very-long-title-of-an-example-game'; Shown = 'the-very-long-title-of-an-ex' }
        @{ What = 'long name of a Windows game'; Process = 'the-very-long-title-of-an-example-game.exe'; Shown = 'the-very-long-title-of-an-ex' }
    ) {
        foreach ($kind in 'Canvas', 'Phone') {
            $map = @(foreach ($o in (Get-OnePanel (Get-Made 'the example' $kind) 1).fieldConfig.overrides) { foreach ($p in $o.properties) { if ($p.id -eq 'mappings') { $p.value } } }) |
                Where-Object { $_.type -eq 'regex' -and $_.options.pattern -match '28' } | Select-Object -First 1
            [regex]::Replace($Process, $map.options.pattern, $map.options.result.text) | Should -BeExactly $Shown
        }
    }
}

Describe 'The dashboards of a Linux PC' {
    It '<Kind>, <Pc>: asks only for what Linux writes' -TestCases $script:Each {
        $d = Get-Made $Pc $Kind
        $queries = @(Get-QueryText $d)
        $read = @(foreach ($q in $queries) { foreach ($m in [regex]::Matches($q, 'FROM "([^"]+)"')) { $m.Groups[1].Value } }) | Select-Object -Unique
        if ($Kind -ne 'Preview') { $read | Should -Contain 'wtf_sensor' }
        @($read | Where-Object { $script:Measurements -cnotcontains $_ }) | Should -BeNullOrEmpty
        $queries -join "`n" | Should -Not -Match 'win_|hwinfo|nvidia_smi|System_Up_Time|sensorName'
        # Grafana's own, no empty entry, and the benchmarks: of all markers only these are written on Linux.
        $marks = @(if ($Kind -in 'Full', 'Canvas', 'Phone') { 'Benchmark sessions', 'Benchmark start and stop' })
        @($d.annotations.list).Count | Should -Be (1 + $marks.Count)
        $d.annotations.list[0].builtIn | Should -Be 1
        @($d.annotations.list | Select-Object -Skip 1 | ForEach-Object name) | Should -Be $marks
    }
    It '<Kind>, <Pc>: says nothing that is only true on Windows' -TestCases $script:Each {
        @(Get-VisibleText (Get-Made $Pc $Kind) | Where-Object { $_ -match $script:NotOnLinux } | Select-Object -Unique) | Should -BeNullOrEmpty
    }
    It '<_>: every panel has something to show, and no row is empty' -ForEach @('the example', 'no games', 'no motherboard sensors', 'one graphics card', 'integrated graphics only', 'two discrete cards', 'without the root part') {
        $d = Get-Made $_ 'Full'
        $panels = @(Get-Panel $d)
        @($panels | Where-Object { $_.type -notin 'row', 'text' -and -not @($_.targets).Count } | ForEach-Object title) | Should -BeNullOrEmpty
        # GPU faults, crashes, NVIDIA's link, link speed, event log, changes: nothing on Linux writes these.
        @($panels | Where-Object { $_.id -in 103, 105, 107, 1103, 801, 802 } | ForEach-Object id) | Should -BeNullOrEmpty
        for ($i = 0; $i -lt $d.panels.Count; $i++) {
            if ($d.panels[$i].type -ne 'row' -or @($d.panels[$i].panels).Count) { continue }
            $i + 1 | Should -BeLessThan $d.panels.Count -Because "row '$($d.panels[$i].title)' needs a panel"
            $d.panels[$i + 1].type | Should -Not -Be 'row' -Because "row '$($d.panels[$i].title)' needs a panel"
        }
    }
    It '<_>: every link of the Canvas and phone overview opens a panel that is there' -ForEach @('the example', 'no games', 'no motherboard sensors', 'one graphics card', 'integrated graphics only', 'two discrete cards', 'without the root part') {
        $ids = @(Get-Panel (Get-Made $_ 'Full') | ForEach-Object id)
        foreach ($kind in 'Canvas', 'Phone') {
            $links = @([regex]::Matches((Get-Text $_ $kind), 'viewPanel=(\d+)') | ForEach-Object { [int]$_.Groups[1].Value } | Select-Object -Unique)
            $links.Count | Should -BeGreaterThan 2
            @($links | Where-Object { $ids -notcontains $_ }) | Should -BeNullOrEmpty -Because "$kind links there"
        }
    }
    It 'a board that names its 12 V rail: the panel does not speak of the GPU''s' {
        # The made-up board names no 12 V rail, so its dashboards have no such panel.
        $path = Join-Path $TestDrive '12v.json'
        New-KernelFixture $path {
            $r = @($args[0].readings | Where-Object reading -ceq 'board_voltage')[0] | ConvertTo-Json -Depth 5 | ConvertFrom-Json
            $r.metricKey = 'Board|board|board_voltage|Volt|rail=12v'; $r.tags.rail = '12v'; $r.sourceReadingName = '+12V'
            $args[0].readings = @($args[0].readings) + $r
        }
        $out = Join-Path $TestDrive '12v.out.json'
        & (Join-Path $script:Scripts 'New-SensorDashboard.ps1') -ProfilePath $path -OutFile $out -HostName $script:HostName 6>$null | Out-Null
        $d = [IO.File]::ReadAllText($out) | ConvertFrom-Json
        @((Get-OnePanel $d 601).targets).Count | Should -Be 1
        (Get-OnePanel $d 601).description | Should -BeLike 'Lowest 12 V reading per interval at the motherboard. *'
        @(Get-VisibleText $d | Where-Object { $_ -match $script:NotOnLinux }) | Should -BeNullOrEmpty
    }
    It 'follows the rules of Windows PCs for uids and titles' {
        $scripts = $script:Scripts; $name = $script:HostName; $drive = "$TestDrive"
        foreach ($k in @('Full', 'New-SensorDashboard.ps1', @{}), @('Canvas', 'New-CanvasDashboard.ps1', @{}), @('Phone', 'New-CanvasDashboard.ps1', @{ Phone = $true }), @('Case', 'New-CaseDisplayDashboard.ps1', @{})) {
            $out = Join-Path $drive 'windows.json'; $options = $k[2]
            & (Join-Path $scripts $k[1]) -ProfilePath $script:Lhm -OutFile $out -HostName $name @options 6>$null | Out-Null
            $windows = [IO.File]::ReadAllText($out) | ConvertFrom-Json; $linux = Get-Made 'the example' $k[0]
            $linux.uid | Should -BeExactly $windows.uid
            $linux.title | Should -BeExactly $windows.title
            @($linux.tags) | Should -Be @($windows.tags)
            ($linux.templating.list | Where-Object name -eq 'ds' | ConvertTo-Json -Depth 9) | Should -BeExactly ($windows.templating.list | Where-Object name -eq 'ds' | ConvertTo-Json -Depth 9)
        }
    }
}

Describe 'Panels with another source on Linux' {
    BeforeAll {
        $script:Full = Get-Made 'the example' 'Full'
        function Get-Target([int]$Id) { @((Get-OnePanel $script:Full $Id).targets) }
    }
    It 'uptime and telemetry coverage come from Telegraf''s system input' {
        (Get-Target 1005)[0].query | Should -BeLike 'SELECT last("uptime") FROM "system" WHERE *'
        (Get-Target 1003)[0].query | Should -BeLike 'SELECT count("uptime") `* 10 `* 100000 / * FROM "system" WHERE *'
    }
    It 'counts PCIe errors as rises of the kernel''s counters, so a restart is no error' {
        $t = @(Get-Target 104)
        $t.Count | Should -Be 1
        $t[0].query | Should -BeLike 'SELECT sum("d") FROM (SELECT non_negative_difference(max("value")) AS "d" FROM "wtf_sensor" WHERE *pcie_aer_*GROUP BY time(1m), "gpuIndex", "reading") GROUP BY "gpuIndex"'
        $t[0].query | Should -Not -Match 'spread\('
        (Get-OnePanel $script:Full 104).title | Should -Match 'PCIe'
    }
    It 'the Canvas overview shows the same count, for the range and not for its end' {
        $canvas = Get-OnePanel (Get-Made 'the example' 'Canvas') 1
        $q = @($canvas.targets | Where-Object refId -like 'EVENT_*')
        $q.Count | Should -Be 1
        $q[0].query | Should -BeExactly (Get-Target 104)[0].query.Replace(' GROUP BY "gpuIndex"', '')
        # "None recorded" needs an answer: without one it is "Not known".
        @($canvas.targets | Where-Object refId -eq 'EVENTS_READ') | Should -BeNullOrEmpty
    }
    It 'shows benchmarks as on Windows, always with the values of every frame: ltfa-frames records them' {
        $windows = Join-Path $TestDrive 'benchmarks.json'
        & (Join-Path $script:Scripts 'New-SensorDashboard.ps1') -ProfilePath $script:Lhm -OutFile $windows -HostName $script:HostName -FrameCapture 6>$null | Out-Null
        $windows = [IO.File]::ReadAllText($windows) | ConvertFrom-Json
        $there = Get-OnePanel $windows 803; $here = Get-OnePanel $script:Full 803
        foreach ($k in 'title', 'targets', 'fieldConfig', 'transformations') { ($here.$k | ConvertTo-Json -Depth 20) | Should -BeExactly ($there.$k | ConvertTo-Json -Depth 20) -Because $k }
        $here.targets[0].query | Should -Match '"fps_avg" AS .* FROM "wtf_benchmark" WHERE '
        $marks = { param($d) $d.annotations.list | Where-Object name -like 'Benchmark*' | ConvertTo-Json -Depth 20 }
        (& $marks $script:Full) | Should -BeExactly (& $marks $windows)
        $here.description | Should -Match 'ltfa benchmark compare'
        (Get-OnePanel $script:Full 1201).options.content | Should -Match '\*\*Benchmark sessions\*\*'
    }
    It 'the Canvas overview says whether a benchmark runs, with the queries of a Windows PC' {
        foreach ($kind in @('Canvas', @{}), @('Phone', @{ Phone = $true })) {
            $file = Join-Path $TestDrive 'benchmarks.json'; $options = $kind[1]
            & (Join-Path $script:Scripts 'New-CanvasDashboard.ps1') -ProfilePath $script:Lhm -OutFile $file -HostName $script:HostName @options 6>$null | Out-Null
            $asked = { param($d) @((Get-OnePanel $d 1).targets | Where-Object refId -in 'BENCHMARK_NOW', 'BENCHMARKS', 'RECORDED' | ForEach-Object { "$($_.refId) $($_.query)" }) }
            $here = @(& $asked (Get-Made 'the example' $kind[0]))
            $here.Count | Should -Be $(if ($kind[0] -eq 'Canvas') { 3 } else { 0 }) -Because 'the phone overview has no such line'
            $here | Should -Be @(& $asked ([IO.File]::ReadAllText($file) | ConvertFrom-Json))
        }
        Get-Text 'the example' 'Canvas' | Should -Match 'viewPanel=803\b'
    }
    It 'leaves the count out where the kernel has no such counter' {
        Get-OnePanel (Get-Made 'integrated graphics only' 'Full') 104 | Should -BeNullOrEmpty
        @((Get-OnePanel (Get-Made 'integrated graphics only' 'Canvas') 1).targets | Where-Object refId -like 'EVENT_*') | Should -BeNullOrEmpty
    }
    It 'network and drives come from the collector, in bits and bytes per second' {
        $net = Get-Target 1101
        @($net | ForEach-Object alias) | Should -Be @('In $tag_nicName', 'Out $tag_nicName')
        $net[0].query | Should -BeLike 'SELECT mean("value")`*8 FROM "wtf_sensor" WHERE *"op" = ''download''*'
        @(Get-Target 1102).Count | Should -Be 2
        (Get-Target 1102)[0].query | Should -BeLike 'SELECT non_negative_difference(max("value")) FROM "wtf_sensor" WHERE *nic_errors_total*'
        @(Get-Target 1104 | ForEach-Object alias) | Should -Be @('Received', 'Sent')
        @(Get-Target 702).Count | Should -Be 2
        (Get-Target 702)[0].query | Should -BeLike '*drive_rate*"op" = ''read''*'
    }
    It 'CPU load is the collector''s own total, on the full dashboard and the case display' {
        (Get-Target 404)[0].query | Should -Match 'cpu_total_usage'
        $case = Get-Made 'the example' 'Case'
        @($case.panels).Count | Should -Be 7
        (Get-OnePanel $case 4).targets[0].query | Should -Match 'cpu_total_usage'
    }
}

Describe 'All dashboards of a Linux PC at once (New-WtfDashboardSet)' {
    BeforeAll {
        $script:Out = Join-Path $TestDrive 'set'; $null = New-Item -ItemType Directory -Path $script:Out
        $script:Choices = Join-Path $script:Out 'choices.json'
        [IO.File]::WriteAllText($script:Choices, '{"schemaVersion":1,"notCollected":[],"hiddenSensors":[],"hiddenPanels":["p104"]}')
        $n = $script:HostName
        $script:Set = New-WtfDashboardSet -ProfilePath $script:Example -OutputDir $script:Out -Uid (Get-PcDashboardUid $n -Sensor) -HostName $n -CaseHostName $n -CanvasHostName $n -PhoneHostName $n `
            -ChoicesPath $script:Choices -CatalogPath (Join-Path $script:Out 'catalog.json') 6>$null
        function Read-Made([string]$Name) { [IO.File]::ReadAllText($script:Set.$Name) | ConvertFrom-Json }
    }
    It 'writes them all' {
        foreach ($k in 'Dashboard', 'Overview', 'Case', 'Canvas', 'Phone', 'Catalog') { Test-Path -LiteralPath $script:Set.$k -PathType Leaf | Should -BeTrue -Because $k }
        @(Get-ChildItem -LiteralPath $script:Out -Force | Where-Object Name -like '*.tmp') | Should -BeNullOrEmpty
    }
    It 'follows the choices of sensors and panels' { Get-OnePanel (Read-Made 'Dashboard') 104 | Should -BeNullOrEmpty }
    It 'lists the sensors to choose from in words that fit Linux' {
        $c = Read-Made 'Catalog'
        @($c.sensors | ForEach-Object group | Select-Object -Unique) | Should -Contain 'System memory'
        @(Get-VisibleText $c | Where-Object { $_ -cnotmatch '\|' -and $_ -match $script:NotOnLinux }) | Should -BeNullOrEmpty
    }
    It 'the All PCs overview then shows a Linux PC beside the Windows PCs' {
        $o = Read-Made 'Overview'
        $o.uid | Should -BeExactly 'wintelefluxana-overview2'
        $load = @((Get-OnePanel $o 12).targets | ForEach-Object query)
        $load.Count | Should -Be 2
        $load[1] | Should -Match '"reading" = ''cpu_total_usage'' AND "source" = ''kernel'''
        (Get-OnePanel $o 12).transformations.Count | Should -Be (Get-OnePanel $o 13).transformations.Count
        @((Get-OnePanel $o 4).targets | Where-Object { $_.query -match 'cpu_total_usage' }).Count | Should -Be 1
        foreach ($id in 4, 16) { @((Get-OnePanel $o $id).targets | Where-Object { $_.query -match 'framerate_presented_avg' -and $_.query.Contains('("source" = ''kernel'' OR (') }).Count | Should -Be 1 }
    }
    It 'a Windows PC sends the same overview, so it shows Linux PCs whoever sent it last' {
        $dir = Join-Path $TestDrive 'windows-set'; $null = New-Item -ItemType Directory -Path $dir
        $w = New-WtfDashboardSet -ProfilePath $script:Lhm -OutputDir $dir -HostName $script:HostName -CaseDisplay None 6>$null
        [IO.File]::ReadAllText($w.Overview) | Should -BeExactly ([IO.File]::ReadAllText($script:Set.Overview))
    }
}
