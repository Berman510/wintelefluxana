# Runs the real scripts/pcie_health.star inside the real Telegraf binary against synthetic
# line-protocol scenarios (tests/fixtures/pcie/*.lp, expectations in expected.json).
BeforeDiscovery {
    $fixtures = Join-Path $PSScriptRoot 'fixtures\pcie'
    $expected = Get-Content (Join-Path $fixtures 'expected.json') -Raw | ConvertFrom-Json
    $cases = foreach ($p in $expected.PSObject.Properties) { @{ Name = $p.Name; Expect = @($p.Value) } }
}
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Telegraf = Get-TestTelegraf
    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures\pcie'
}

Describe 'pcie_health.star (through Telegraf)' {
    It 'classifies scenario <Name>' -TestCases $cases {
        param($Name, $Expect)
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        $got = @(Invoke-PcieScenario -Telegraf $script:Telegraf -LineProtocolFile (Join-Path $script:Fixtures "$Name.lp"))
        $got.Count | Should -Be $Expect.Count
        for ($i = 0; $i -lt $Expect.Count; $i++) {
            $e = $Expect[$i]; $g = $got[$i]
            $g.tags.gpu | Should -Be $e.gpu
            foreach ($f in $e.PSObject.Properties | Where-Object Name -ne 'gpu') {
                $g.fields.($f.Name) | Should -Be $f.Value -Because "field $($f.Name) in scenario $Name"
            }
            if ($g.fields.PSObject.Properties['recoveries_under_load']) {
                ($g.fields.recoveries_under_load + $g.fields.recoveries_link_transition + $g.fields.recoveries_low_load + $g.fields.recoveries_unclassified) |
                    Should -Be $g.fields.recoveries -Because 'the categories partition the total'
            }
        }
    }

    It 'never classifies under load with a load threshold above 100' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe'; return }
        $got = @(Invoke-PcieScenario -Telegraf $script:Telegraf -LineProtocolFile (Join-Path $script:Fixtures 'under_load.lp') -LoadThreshold 101)
        $got[0].fields.classification | Should -Be 'low_load'
    }
}

