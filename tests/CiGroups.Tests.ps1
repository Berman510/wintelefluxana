# What a pull request may skip in CI (tools/CiGroups.psm1), and that ci.yml uses it as meant.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $Repo 'tools\CiGroups.psm1') -Force
    $script:Ci = [IO.File]::ReadAllText((Join-Path $Repo '.github\workflows\ci.yml')) -replace "`r`n", "`n"
    function New-Line([string]$Path, [string]$Id = 'a') { "100644 blob $($Id * 40)`t$Path" }
    $script:Tree = 'src/install.ps1', 'src/scripts/New-SensorDashboard.ps1', 'src/app/Wtf.App/Program.cs', 'src/dependencies.json', 'examples/x.json', 'msi/Open-Setup.ps1',
        'docs/tray.md', 'tests/Common.Tests.ps1', 'tests/Fixtures.psm1' | ForEach-Object { New-Line $_ }
    function Get-CiJob([string]$Id) { [regex]::Match($script:Ci, "(?ms)^  ${Id}:\n.*?(?=^  \S|\z)").Value }
}

Describe 'Which test groups a change concerns' {
    It '<Path>: <Groups>' -TestCases @(
        @{ Path = 'tests/Common.Tests.ps1'; Groups = '' }
        @{ Path = 'website/content.json'; Groups = '' }
        @{ Path = 'docs/tray.md'; Groups = 'dotnet' }
        @{ Path = 'src/install.ps1'; Groups = 'dashboards dotnet lifecycle msi localstack' }
        @{ Path = 'src/scripts/New-SensorDashboard.ps1'; Groups = 'dashboards dotnet integration lifecycle msi localstack' }
        @{ Path = 'src/app/Wtf.App/Program.cs'; Groups = 'dotnet lifecycle msi' }
        @{ Path = 'tests/Invoke-Lifecycle.ps1'; Groups = 'lifecycle' }
        @{ Path = 'tests/Invoke-Integration.ps1'; Groups = 'integration' }
        @{ Path = 'msi/Open-Setup.ps1'; Groups = 'msi' }
        @{ Path = 'tools/Build-App.ps1'; Groups = 'lifecycle msi' }
        @{ Path = 'tests/Fixtures.psm1'; Groups = 'dashboards dotnet integration lifecycle msi localstack' }
        @{ Path = 'src/dependencies.json'; Groups = 'dashboards dotnet integration lifecycle msi localstack' }
        @{ Path = '.github/workflows/ci.yml'; Groups = 'dashboards dotnet integration lifecycle msi localstack' }
    ) {
        $changed = @($script:Tree | Where-Object { -not $_.EndsWith("`t$Path") })
        @(Get-CiGroup | Where-Object { (Get-CiGroupKey $_ ($changed + (New-Line $Path 'b'))) -cne (Get-CiGroupKey $_ ($changed + (New-Line $Path 'c'))) }) -join ' ' | Should -BeExactly $Groups
    }
    It 'notices a file that is added, removed or renamed, and does not depend on the order' {
        $key = Get-CiGroupKey integration $script:Tree
        Get-CiGroupKey integration ($script:Tree + (New-Line 'src/scripts/New.ps1')) | Should -Not -Be $key
        Get-CiGroupKey integration @($script:Tree | Where-Object { $_ -notlike '*x.json' }) | Should -Not -Be $key
        Get-CiGroupKey integration @($script:Tree | ForEach-Object { $_.Replace('x.json', 'y.json') }) | Should -Not -Be $key
        $back = [string[]]$script:Tree; [Array]::Reverse($back); Get-CiGroupKey integration $back | Should -Be $key
    }
    It 'knows every file of the repository that <Script> names' -TestCases @(
        @{ Script = 'tests/Invoke-Integration.ps1'; Group = 'integration' }, @{ Script = 'tests/Invoke-Lifecycle.ps1'; Group = 'lifecycle' }
        @{ Script = 'tests/Invoke-MsiLifecycle.ps1'; Group = 'msi' }, @{ Script = 'tests/Invoke-LocalStackTest.ps1'; Group = 'localstack' }
        @{ Script = 'tests/SensorDashboard.Tests.ps1'; Group = 'dashboards' }, @{ Script = 'tests/SensorDashboardChoices.Tests.ps1'; Group = 'dashboards' }, @{ Script = 'tests/InstallChoices.Tests.ps1'; Group = 'dashboards' }
    ) {
        Test-CiGroupInput $Group $Script | Should -BeTrue
        # Comments may name other scripts, and messages documents; the code is what counts.
        $tokens = $null; [void][Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo $Script), [ref]$tokens, [ref]$null)
        $text = @($tokens | Where-Object { $_ -is [Management.Automation.Language.StringToken] } | ForEach-Object { $_.Value }) -join "`n"
        $named = @([regex]::Matches($text, '(?<![\w\\/-])(src|tests|tools|examples|msi)[\\/][\w.\\/-]+') | ForEach-Object { $_.Value.Replace('\', '/') } | Sort-Object -Unique |
                Where-Object { Test-Path -LiteralPath (Join-Path $script:Repo $_) -PathType Leaf })
        $named.Count | Should -BeGreaterOrEqual $(if ($Script -like '*.Tests.ps1') { 0 } else { 1 })
        @($named | Where-Object { -not (Test-CiGroupInput $Group $_) }) | Should -BeNullOrEmpty
    }
}

Describe 'When everything runs' {
    It 'after a merge, by hand, and for a pull request that changes VERSION, comes from a fork, or whose base is unknown' {
        Test-CiFullRun -EventName push -Version 2.0.0 -BaseVersion 2.0.0 -OwnBranch | Should -BeTrue
        Test-CiFullRun -EventName workflow_dispatch | Should -BeTrue
        Test-CiFullRun -EventName pull_request -Version 2.0.1 -BaseVersion 2.0.0 -OwnBranch | Should -BeTrue
        Test-CiFullRun -EventName pull_request -Version 2.0.0 -OwnBranch | Should -BeTrue
        Test-CiFullRun -EventName pull_request | Should -BeTrue
        Test-CiFullRun -EventName pull_request -Version 2.0.0 -BaseVersion 2.0.0 | Should -BeTrue -Because 'it comes from a fork'
        Test-CiFullRun -EventName pull_request -Version 2.0.0 -BaseVersion 2.0.0 -OwnBranch | Should -BeFalse
    }
}

Describe 'ci.yml and the groups' {
    It 'uses no cached modules or packages in a full run: that one can be what a release rests on' {
        foreach ($j in 'test-parts', 'test-pwsh-parts') { Get-CiJob $j | Should -Match "(?m)- id: modules\n        if: needs\.changes\.outputs\.full == 'false' && " }
        foreach ($j in 'app', 'packages') { Get-CiJob $j | Should -Match "(?m)^          cache: \`$\{\{ needs\.changes\.outputs\.full == 'false' \}\}$" }
        Get-CiJob 'changes' | Should -Match 'HEAD_REPO: \$\{\{ github\.event\.pull_request\.head\.repo\.full_name \}\}'
        Get-CiJob 'changes' | Should -Match '-OwnBranch:\(\$env:HEAD_REPO -ceq \$env:GITHUB_REPOSITORY\)'
    }
    It 'looks up every group, and each job runs when its group is due' {
        $changes = Get-CiJob 'changes'
        foreach ($g in Get-CiGroup) {
            $changes | Should -Match "(?m)^      ${g}: \`$\{\{ steps\.diff\.outputs\.code == 'true' && \(steps\.plan\.outputs\.full == 'true' \|\| steps\.$g\.outputs\.cache-hit != 'true'\) \}\}$"
            $changes | Should -Match "(?ms)- id: $g\n        uses: actions/cache/restore@[0-9a-f]{40} # v\S+\n        with: \{ path: \.ci-passed, key: 'passed-$g-\`$\{\{ steps\.plan\.outputs\.$g \}\}', lookup-only: true, enableCrossOsArchive: true \}"
        }
        foreach ($j in @{ dotnet = 'app' }, @{ integration = 'integration-servers' }, @{ lifecycle = 'packages' }, @{ lifecycle = 'lifecycle-parts' }, @{ msi = 'msi-lifecycle' }, @{ localstack = 'localstack' }) {
            foreach ($g in $j.Keys) { Get-CiJob $j[$g] | Should -Match "(?m)^    if: needs\.changes\.outputs\.$g == 'true'$" }
        }
    }
    It 'remembers a group only as the last step of a job in which everything passed' {
        foreach ($j in @{ dotnet = 'app' }, @{ integration = 'integration' }, @{ lifecycle = 'lifecycle' }, @{ msi = 'msi-lifecycle' }, @{ localstack = 'localstack' }, @{ dashboards = 'test-pwsh' }) {
            foreach ($g in $j.Keys) {
                $job = Get-CiJob $j[$g]
                @([regex]::Matches($job, 'actions/cache/save@')).Count | Should -Be 1
                $job | Should -Match "(?ms)actions/cache/save@[0-9a-f]{40} # v\S+\n        if: [^\n]*needs\.changes\.outputs\.$g == 'true'[^\n]*\n        with: \{ path: \.ci-passed, key: 'passed-$g-\`$\{\{ needs\.changes\.outputs\.$g-key \}\}', enableCrossOsArchive: true \}\s*(#.*)?\s*\z"
                [regex]::Match($job, 'actions/cache/save@[^\n]*\n        if: ([^\n]*)').Groups[1].Value | Should -Match '^success\(\) && ' -Because 'a failed run must not count as passed'
            }
        }
    }
}
