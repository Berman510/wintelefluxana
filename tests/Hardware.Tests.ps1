# What each kind of PC gets: the profile detection, Telegraf config, dashboard and case display
# generated from each hardware fixture, checked for meaning (not only for valid structure, which
# Repo.Tests checks for every fixture). The synthetic-* fixtures come from
# tests/fixtures/New-SyntheticProfiles.ps1; see there for what is real and what is assumed.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $Repo 'src\scripts\HardwareProfile.psm1') -Force
    function New-FixtureOutput([string]$Name) {
        $dir = Join-Path $TestDrive $Name; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $p = Join-Path $Repo "tests\fixtures\profiles\$Name.json"
        & (Join-Path $Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $p -OutFile (Join-Path $dir 'dash.json') 6>$null | Out-Null
        & (Join-Path $Repo 'src\scripts\New-CaseDisplayDashboard.ps1') -ProfilePath $p -OutFile (Join-Path $dir 'case.json') 6>$null | Out-Null
        & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath $p -OutFile (Join-Path $dir 'telegraf.conf') -InfluxUrl 'http://127.0.0.1:9' `
            -InstallDir $dir -DataDir $dir -SkipEventLog -NoConfigWatch 6>$null | Out-Null
        $dash = Get-Content (Join-Path $dir 'dash.json') -Raw | ConvertFrom-Json
        [pscustomobject]@{
            Profile = Read-HardwareProfile -Path $p
            Panels  = @($dash.panels | Where-Object type -ne 'row')
            Rows    = @($dash.panels | Where-Object type -eq 'row' | ForEach-Object title)
            Tiles   = @((Get-Content (Join-Path $dir 'case.json') -Raw | ConvertFrom-Json).panels)
            Conf    = [IO.File]::ReadAllText((Join-Path $dir 'telegraf.conf'))
        }
    }
    function Get-PanelQueries($b, [int]$Id) { @(($b.Panels | Where-Object id -eq $Id).targets | ForEach-Object query) -join "`n" }
}

Describe 'Real capture: AMD Ryzen + NVIDIA RTX 5090' {
    BeforeAll { $script:b = New-FixtureOutput 'v1-rtx5090-amd' }
    It 'uses nvidia-smi and shows the NVIDIA-only panels' {
        $b.Profile.Gpu.Vendor | Should -Be 'NVIDIA'
        $b.Conf | Should -Match '\[\[inputs\.nvidia_smi\]\]'
        $b.Panels.id | Should -Contain 107             # PCIe link from nvidia-smi
        $b.Panels.id | Should -Contain 106             # PCIe recovery classifier
        Get-PanelQueries $b 307 | Should -Match 'Performance Limit - '
    }
    It 'shows the AMD CPU limits (PPT / TDC / EDC)' { $b.Panels.id | Should -Contain 403 }
}

Describe 'Real capture: Intel Core i9-12900K + NVIDIA RTX 4080 (Z690)' {
    # Rebuilt from one hour of a real PC's InfluxDB history (2026-11-23, a game running), sanitized.
    BeforeAll { $script:b = New-FixtureOutput 'v1-rtx4080-intel' }
    It 'detects the Intel CPU, the NVIDIA GPU with its board partner suffix, DDR5 and the Nuvoton board chip' {
        $b.Profile.Cpu.Vendor | Should -Be 'Intel'
        $b.Profile.Cpu.ShortName | Should -Be 'Core i9-12900K'
        $b.Profile.Gpu.Sensor | Should -Be 'dGPU [#0]: NVIDIA GeForce RTX 4080: ASUS ROG STRIX RTX 4080 GAMING OC'
        $b.Profile.Gpu.NvidiaSmiIndex | Should -Be 0
        $b.Profile.Gpu.VramMB | Should -Be 16376
        $b.Profile.Memory.Type | Should -Be 'DDR5'
        @($b.Profile.Board.Names) | Should -Contain 'ASUS TUF GAMING Z690-PLUS WIFI (Nuvoton NCT6798D)'
        $b.Profile.PresentMon.State | Should -Be 'active'
    }
    It 'counts core throttling from the per-core flags HWiNFO reports on Intel (there is no all-core flag)' {
        @($b.Profile.Readings | Where-Object Reading -eq 'Core Thermal Throttling').Count | Should -Be 0
        @($b.Profile.Readings | Where-Object Reading -match '^[PE]-core \d+ Thermal Throttling$').Count | Should -Be 16
        Get-PanelQueries $b 110 | Should -Match 'CPU core thermal throttling|\[PE\]-core'
        @(($b.Panels | Where-Object id -eq 110).targets | ForEach-Object alias) | Should -Contain 'CPU core thermal throttling (any core)'
        @(($b.Panels | Where-Object id -eq 110).targets | ForEach-Object alias) | Should -Contain 'CPU package thermal throttling'
        @(($b.Panels | Where-Object id -eq 406).targets | ForEach-Object alias) | Should -Contain 'Any core thermal throttling'
    }
    It 'shows effective clocks for E-cores too, and CPU package power' {
        @($b.Profile.Readings | Where-Object Reading -match '^E-core \d+ T0 Effective Clock$').Count | Should -Be 8
        Get-PanelQueries $b 405 | Should -Match 'E-core \\d\+ \(T0 \)\?Effective Clock'
        Get-PanelQueries $b 402 | Should -Match 'CPU Package Power'
    }
    It 'sizes the outage buffer with every thread counted (24 threads: 16 P-core + 8 E-core)' {
        $P = Read-HardwareProfile -Path (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx4080-intel.json')
        @($P.Readings | Where-Object { $_.Reading -match '^Core \d+ T\d+ Usage$|^P-core \d+ T\d Usage$|^E-core \d+ (T\d )?Usage$' }).Count | Should -Be 24
    }
    It 'gets every case display tile' {
        @($b.Tiles | ForEach-Object title) | Should -Be @('CPU temp', 'GPU temp', 'FPS', 'CPU load', 'GPU load', 'GPU power', 'CPU power')
    }
}

Describe 'Synthetic: Intel Core + AMD Radeon desktop' {
    BeforeAll { $script:b = New-FixtureOutput 'synthetic-intel-radeon' }
    It 'detects an Intel CPU and the Radeon as the GPU (the UHD iGPU has no temperature, so it is not a GPU here)' {
        $b.Profile.Cpu.Vendor | Should -Be 'Intel'
        $b.Profile.Gpu.Vendor | Should -Be 'AMD'
        $b.Profile.Gpu.Sensor | Should -Be 'dGPU [#0]: AMD Radeon RX 7900 XTX'
        $b.Profile.Gpu.NvidiaSmi | Should -BeFalse
        $b.Profile.Gpu.HasPcieCounters | Should -BeFalse
        @($b.Profile.Gpus).Count | Should -Be 1
        $b.Profile.Memory.Type | Should -Be 'DDR5'
    }
    It 'collects no nvidia-smi and shows no NVIDIA-only panel' {
        $b.Conf | Should -Not -Match '\[\[inputs\.nvidia_smi\]\]'
        $b.Panels.id | Should -Not -Contain 107
        $b.Panels.id | Should -Not -Contain 106
    }
    It 'shows AMD GPU throttle reasons in the limit panels' {
        Get-PanelQueries $b 307 | Should -Match 'Throttle Reason - \(Power\|Thermal\|Current\)'
        Get-PanelQueries $b 307 | Should -Not -Match 'Performance Limit - '
        Get-PanelQueries $b 110 | Should -Match "'Throttle Reason - Power'"
    }
    It 'shows Intel CPU throttling (DTS flags) and power, and no AMD-only CPU limits' {
        Get-PanelQueries $b 406 | Should -Match '\[PE\]-core \\d\+ Thermal Throttling'
        Get-PanelQueries $b 402 | Should -Match 'CPU Package Power'
        $b.Panels.id | Should -Not -Contain 403
        $b.Panels.id | Should -Not -Contain 114
    }
    It 'gets every case display tile, each from the reading this hardware has' {
        @($b.Tiles | ForEach-Object title) | Should -Be @('CPU temp', 'GPU temp', 'FPS', 'CPU load', 'GPU load', 'GPU power', 'CPU power')
        $q = @{}; foreach ($t in $b.Tiles) { $q[$t.title] = @($t.targets | ForEach-Object query) -join "`n" }
        $q['CPU temp'] | Should -Match 'CPU Package'          # Intel: package temperature (AMD: Tctl/Tdie)
        $q['GPU power'] | Should -Match 'Total Board Power'
        $q['GPU load'] | Should -Match 'GPU Utilization'
    }
}

Describe 'Synthetic: Intel laptop with integrated graphics only' {
    BeforeAll { $script:b = New-FixtureOutput 'synthetic-laptop-intel-igpu' }
    It 'has no GPU, no Super I/O chip and no DIMM sensors, and still builds everything' {
        $b.Profile.Gpu.Sensor | Should -BeNullOrEmpty
        @($b.Profile.Gpus).Count | Should -Be 0
        $b.Profile.Board | Should -BeNullOrEmpty
        $b.Profile.Memory.Type | Should -Be 'Unknown'
        $b.Profile.PresentMon.State | Should -Be 'inactive'
        $b.Conf | Should -Match 'metric_buffer_limit = \d+'
        $b.Conf | Should -Not -Match '\[\[inputs\.nvidia_smi\]\]'
    }
    It 'drops the GPU row and every GPU panel, keeps CPU and the overview' {
        $b.Rows | Should -Not -Contain 'GPU'
        @($b.Panels | Where-Object { $_.id -ge 300 -and $_.id -lt 400 }).Count | Should -Be 0
        foreach ($id in 401, 402, 406, 110) { $b.Panels.id | Should -Contain $id }
        Get-PanelQueries $b 110 | Should -Not -Match 'Throttle Reason|Performance Limit'
    }
    It 'gets only the case display tiles it has readings for' {
        @($b.Tiles | ForEach-Object title) | Should -Be @('CPU temp', 'FPS', 'CPU load', 'CPU power')
    }
}

Describe 'Dashboard markers (annotations)' {
    It 'gives every InfluxDB annotation a raw-query target, which Grafana 13 runs (the top-level query alone draws nothing)' {
        $dir = Join-Path $TestDrive 'anno'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        & (Join-Path $Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx4080-intel.json') -OutFile (Join-Path $dir 'dash.json') 6>$null | Out-Null
        $list = @((Get-Content (Join-Path $dir 'dash.json') -Raw | ConvertFrom-Json).annotations.list | Where-Object { $_.datasource.type -eq 'influxdb' })
        @($list.name) | Should -Be @('Windows crash events', 'Configuration changes', 'Benchmark sessions', 'Benchmark start and stop', 'PC off or asleep', 'Collection paused')
        foreach ($a in $list) {
            $a.target.query | Should -Be $a.query -Because $a.name
            $a.target.rawQuery | Should -BeTrue -Because "$($a.name): without it the backend builds a query from empty builder fields"
            $a.target.textColumn | Should -Be "$($a.textColumn)"
            $a.target.tagsColumn | Should -Be "$($a.tagsColumn)"
            $a.query | Should -Match ([regex]::Escape('"host" =~ /^$host$/')) -Because "$($a.name): with several PCs on one server, a dashboard shows only the selected PC's markers"
        }
        # Spans are drawn as regions: Grafana needs the end column.
        # Grafana 13's InfluxDB plugin names each column "<measurement>.<field>" and matches the title and end columns
        # exactly: a bare "time_end" drew every region as a line.
        foreach ($n in 'Benchmark sessions', 'PC off or asleep', 'Collection paused') {
            $a = $list | Where-Object name -eq $n
            $m = [regex]::Match($a.query, 'FROM "([^"]+)"').Groups[1].Value
            $a.target.timeEndColumn | Should -BeExactly "$m.time_end" -Because $n
            $a.target.titleColumn | Should -BeExactly "$m.title" -Because $n
        }
        # Every mapping by its full name: "contains" on a bare name also matches the measurement's own name.
        foreach ($a in $list) {
            $m = [regex]::Match($a.query, 'FROM "([^"]+)"').Groups[1].Value
            foreach ($c in @($a.target.titleColumn, $a.target.textColumn, $a.target.timeEndColumn) + @("$($a.target.tagsColumn)".Split(','))) {
                if ($c) { $c | Should -BeLike "$m.*" -Because "$($a.name): '$c'" }
            }
        }
        foreach ($a in $list) {
            ([regex]::Matches($a.query, [regex]::Escape('"host" =~ /^$host$/'))).Count | Should -Be 1 -Because "$($a.name): one host filter"
        }
        ($list | Where-Object name -eq 'Benchmark start and stop').enable | Should -BeFalse -Because 'the span replaces the start and end lines; the old ones stay available'
    }
    It 'opens with a collapsed legend row that explains every marker and links the docs' {
        $dir = Join-Path $TestDrive 'legend'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        & (Join-Path $Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx4080-intel.json') -OutFile (Join-Path $dir 'dash.json') 6>$null | Out-Null
        $dash = Get-Content (Join-Path $dir 'dash.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $row = $dash.panels[0]
        $row.type | Should -Be 'row'; $row.title | Should -BeLike 'Legend*'; $row.collapsed | Should -BeTrue
        $row.gridPos.y | Should -Be 0
        @($row.panels.type | Select-Object -Unique) | Should -Be @('text')
        $text = ($row.panels | ForEach-Object { $_.options.content }) -join "`n"
        foreach ($a in @($dash.annotations.list | Where-Object { $_.datasource.type -eq 'influxdb' })) { $text | Should -Match ([regex]::Escape("**$($a.name)**")) -Because "the legend explains the '$($a.name)' marker" }
        # Rows named in the help exist; doc links point at files that exist.
        $text | Should -Match ([regex]::Escape('**Collector & pipeline health**'))
        @($dash.panels | Where-Object type -eq 'row' | ForEach-Object title) | Should -Contain "Collector & pipeline health - is this PC's telemetry complete?"
        $refs = [regex]::Matches($text, 'wintelefluxana/blob/([^/]+)/(docs/[a-z-]+\.md)')
        $refs.Count | Should -BeGreaterThan 5
        $ver = (Get-Content (Join-Path $Repo 'src\VERSION') -TotalCount 1).Trim()
        foreach ($m in $refs) {
            $m.Groups[1].Value | Should -Be "v$ver" -Because 'links point at the docs of the version that generated the dashboard'
            Join-Path $Repo $m.Groups[2].Value | Should -Exist
        }
        # Overview starts right below the one-line legend row.
        ($dash.panels | Where-Object { $_.type -eq 'row' -and $_.title -like 'Overview*' }).gridPos.y | Should -Be 1
    }
}
