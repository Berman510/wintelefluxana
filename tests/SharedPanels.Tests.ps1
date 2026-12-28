# SharedPanels.psm1: the panels the generators share. They must not depend on the sensor source (no hwinfo query)
# or on any variable of the script that calls them.

Describe 'Shared dashboard panels' {
    BeforeAll {
        $scripts = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts'
        Import-Module (Join-Path $scripts 'DashboardKit.psm1') -Force -Global
        Import-Module (Join-Path $scripts 'SharedPanels.psm1') -Force
        # In the module's scope, a variable it does not define itself is an error rather than silently empty.
        & (Get-Module SharedPanels) { Set-StrictMode -Version Latest }
        $script:Filter = '$timeFilter AND "host" = ''FILTER-UNDER-TEST'''

        Initialize-DashboardKit -NoPrune
        Add-CollectorPanel -TimeFilter $script:Filter -CollectionIntervalSeconds 5
        Add-CrashStatPanel -TimeFilter $script:Filter
        Add-NvidiaLinkPanel -TimeFilter $script:Filter -HasNvidiaSmi $true
        Add-DiskIoPanel -TimeFilter $script:Filter -SystemDrive 'C:', 'D:', 'C:'
        Add-NetworkPanel -TimeFilter $script:Filter
        Add-EventLogPanel -TimeFilter $script:Filter
        Add-BenchmarkPanel -TimeFilter $script:Filter -FrameCapture
        Add-HelpPanel
        $script:Panels = Get-DashboardPanels
        $script:Annotations = @(Get-DashboardAnnotation -TimeFilter $script:Filter)
        $script:Queries = @($script:Panels.Values | Where-Object { $_.Contains('targets') } | ForEach-Object { $_.targets } | ForEach-Object { $_.query }) +
            @($script:Annotations | ForEach-Object { $_.query; $_.target.query })
    }
    It 'adds its panels from parameters alone' {
        @($script:Panels.Values | ForEach-Object { $_.id } | Sort-Object) | Should -Be @(103, 104, 105, 107, 702, 801, 802, 803, 1003, 1004, 1005, 1006, 1007, 1101, 1102, 1103, 1104, 1201, 1202, 1203)
        $script:Annotations.Count | Should -Be 6
        Get-CoverageNote | Should -Match 'Telemetry coverage'
    }
    It 'never queries hwinfo, and filters every query by -TimeFilter' {
        $script:Queries.Count | Should -BeGreaterThan 30
        foreach ($q in $script:Queries) {
            $q | Should -Not -Match '"hwinfo"|FROM\s+hwinfo\b'
            $q | Should -BeLike "*$([Management.Automation.WildcardPattern]::Escape($script:Filter))*"
        }
    }
    It 'uses each parameter' {
        $script:Panels['p1003'].targets[0].query | Should -Match 'count\("System_Up_Time"\) \* 5 \* 100000'
        $script:Panels['p702'].targets[0].query | Should -Match ([regex]::Escape('"name" =~ /^(C:|D:)$/'))
        $script:Panels['p803'].targets[0].query | Should -Match '"fps_avg"'
        Initialize-DashboardKit -NoPrune
        Add-NvidiaLinkPanel -TimeFilter $script:Filter -HasNvidiaSmi $false
        Add-BenchmarkPanel -TimeFilter $script:Filter
        (Get-DashboardPanels).Contains('p107') | Should -BeFalse
        (Get-DashboardPanels)['p803'].targets[0].query | Should -Not -Match '"fps_avg"'
    }
    It 'names HWiNFO only for the generators that read it: a 2.0 dashboard says what its source is' {
        # The defaults are the 1.x dashboards' text, which must not change.
        $script:Panels['p803'].description | Should -Match '"sampled" values come from HWiNFO, one per second\.'
        $script:Panels['p1201'].options.content | Should -Match 'HWiNFO was closed or its shared memory expired \(HWiNFO Free: 12 hours\)'
        Initialize-DashboardKit -NoPrune
        Add-BenchmarkPanel -TimeFilter $script:Filter -SampledSource 'SAMPLED TEXT'
        Add-HelpPanel -SensorGap 'GAP TEXT'
        foreach ($id in 'p803', 'p1201') { (Get-DashboardPanels)[$id] | ConvertTo-Json -Depth 20 | Should -Not -Match 'HWiNFO' }
        (Get-DashboardPanels)['p803'].description | Should -Match 'SAMPLED TEXT'
        (Get-DashboardPanels)['p1201'].options.content | Should -Match 'GAP TEXT'
    }
    It 'links the docs of the release named in -VersionFile' {
        $file = Join-Path $TestDrive 'VERSION'
        Set-Content -LiteralPath $file -Value '9.8.7'
        Initialize-DashboardKit -NoPrune
        Add-HelpPanel -VersionFile $file
        (Get-DashboardPanels)['p1203'].options.content | Should -Match '/blob/v9\.8\.7/docs/dashboard\.md'
    }
}
