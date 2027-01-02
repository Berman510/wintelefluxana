# What a pull request may skip in CI (tools/CiGroups.psm1), and that ci.yml uses it as meant.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $Repo 'tools\CiGroups.psm1') -Force
    $script:Ci = [IO.File]::ReadAllText((Join-Path $Repo '.github\workflows\ci.yml')) -replace "`r`n", "`n"
    function New-Line([string]$Path, [string]$Id = 'a') { "100644 blob $($Id * 40)`t$Path" }
    $script:Tree = 'src/install.ps1', 'src/scripts/New-SensorDashboard.ps1', 'src/app/Wtf.App/Program.cs', 'src/dependencies.json', 'examples/x.json', 'msi/Open-Setup.ps1',
        'docs/tray.md', 'tests/Common.Tests.ps1', 'tests/Fixtures.psm1', 'linux/ltfa/cli.py' | ForEach-Object { New-Line $_ }
    function Get-CiJob([string]$Id) { [regex]::Match($script:Ci, "(?ms)^  ${Id}:\n.*?(?=^  \S|\z)").Value }
}

Describe 'Which test groups a change concerns' {
    It '<Path>: <Groups>' -TestCases @(
        @{ Path = 'tests/Common.Tests.ps1'; Groups = '' }
        @{ Path = 'website/content.json'; Groups = '' }
        @{ Path = 'docs/tray.md'; Groups = 'dotnet' }
        @{ Path = 'src/install.ps1'; Groups = 'dashboards dotnet lifecycle msi localstack' }
        @{ Path = 'src/scripts/New-SensorDashboard.ps1'; Groups = 'dashboards dotnet integration lifecycle msi localstack linux' }
        @{ Path = 'src/app/Wtf.App/Program.cs'; Groups = 'dotnet lifecycle msi' }
        @{ Path = 'tests/Invoke-Lifecycle.ps1'; Groups = 'lifecycle' }
        @{ Path = 'tests/Invoke-Integration.ps1'; Groups = 'integration' }
        @{ Path = 'msi/Open-Setup.ps1'; Groups = 'msi' }
        @{ Path = 'tools/Build-App.ps1'; Groups = 'lifecycle msi' }
        @{ Path = 'tests/Fixtures.psm1'; Groups = 'dashboards dotnet integration lifecycle msi localstack linux' }
        @{ Path = 'src/dependencies.json'; Groups = 'dashboards dotnet integration lifecycle msi localstack linux' }
        @{ Path = '.github/workflows/ci.yml'; Groups = 'dashboards dotnet integration lifecycle msi localstack linux' }
        @{ Path = 'src/scripts/Tray.psm1'; Groups = 'dashboards dotnet integration lifecycle msi localstack' }
        @{ Path = 'linux/ltfa/setup.py'; Groups = 'linux' }
        @{ Path = 'linux/root/install'; Groups = 'linux' }
        @{ Path = 'linux/tests/live_setup.py'; Groups = 'linux' }
        @{ Path = 'linux/DESIGN.md'; Groups = '' }
        @{ Path = 'tools/build_linux.py'; Groups = 'linux' }
        @{ Path = 'tests/Invoke-LinuxTests.ps1'; Groups = 'linux' }
        @{ Path = 'tests/KernelSource.Tests.ps1'; Groups = 'linux' }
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
        foreach ($j in @{ dotnet = 'app' }, @{ integration = 'integration-servers' }, @{ lifecycle = 'packages' }, @{ lifecycle = 'lifecycle-parts' }, @{ msi = 'msi-lifecycle' }, @{ localstack = 'localstack' }, @{ linux = 'linux-parts' }, @{ linux = 'linux-package' }, @{ linux = 'linux-installs' }) {
            foreach ($g in $j.Keys) { Get-CiJob $j[$g] | Should -Match "(?m)^    if: needs\.changes\.outputs\.$g == 'true'$" }
        }
    }
    It 'remembers a group only as the last step of a job in which everything passed' {
        foreach ($j in @{ dotnet = 'app' }, @{ integration = 'integration' }, @{ lifecycle = 'lifecycle' }, @{ msi = 'msi-lifecycle' }, @{ localstack = 'localstack' }, @{ dashboards = 'test-pwsh' }, @{ linux = 'linux' }) {
            foreach ($g in $j.Keys) {
                $job = Get-CiJob $j[$g]
                @([regex]::Matches($job, 'actions/cache/save@')).Count | Should -Be 1
                $job | Should -Match "(?ms)actions/cache/save@[0-9a-f]{40} # v\S+\n        if: [^\n]*needs\.changes\.outputs\.$g == 'true'[^\n]*\n        with: \{ path: \.ci-passed, key: 'passed-$g-\`$\{\{ needs\.changes\.outputs\.$g-key \}\}', enableCrossOsArchive: true \}\s*(#.*)?\s*\z"
                [regex]::Match($job, 'actions/cache/save@[^\n]*\n        if: ([^\n]*)').Groups[1].Value | Should -Match '^success\(\) && ' -Because 'a failed run must not count as passed'
            }
        }
    }
}

Describe 'The Linux edition check branch protection requires' {
    BeforeAll {
        function Get-RepoText([string]$Path) { [IO.File]::ReadAllText((Join-Path $script:Repo $Path)) -replace "`r`n", "`n" }
        $script:LinuxJobs = 'linux-parts', 'linux-package', 'linux-installs'
    }
    It 'passes only when every job of it did, or nothing was due and nothing ran' {
        $check = Get-CiJob 'linux'
        $check | Should -Match '(?m)^    name: Linux edition$'
        $check | Should -Match "needs: \[changes, $($script:LinuxJobs -join ', ')\]"
        $check | Should -Match 'if: \$\{\{ always\(\) && ' -Because 'a skipped required check counts as passed'
        $check | Should -Match "RESULT: $(($script:LinuxJobs | ForEach-Object { [regex]::Escape("`${{ needs.$_.result }}") }) -join ' ')\n"
        $check | Should -Match "(?m)^          \[ `"\`$RESULT`" = 'success success success' \]$"
        $check | Should -Match "if \[ `"\`$DUE`" = false \] && \[ `"\`$RESULT`" = 'skipped skipped skipped' \]; then"
        @([regex]::Matches($check, 'exit 0')).Count | Should -Be 1
    }
    It 'runs on ubuntu only, a few jobs at a time, and no Windows job waits for it' {
        foreach ($j in $script:LinuxJobs) {
            Get-CiJob $j | Should -Match '(?m)^    runs-on: ubuntu-latest$'
            Get-CiJob $j | Should -Not -Match 'continue-on-error|secrets\.'
        }
        foreach ($j in 'linux-parts', 'linux-installs') { Get-CiJob $j | Should -Match '(?m)^      max-parallel: 3$' }
        $needing = @([regex]::Matches($script:Ci, '(?m)^    needs: (.*)$') | ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -match 'linux' })
        $needing | Should -Be '[changes, linux-package]', "[changes, $($script:LinuxJobs -join ', ')]"
    }
    It 'runs every part of the live tests and of the generator''s tests' {
        $list = [regex]::Match((Get-RepoText 'linux/tests/live_setup.py'), '(?m)^PARTS = \{(.*)\}$').Groups[1].Value
        $parts = @([regex]::Matches($list, '"(\w+)":') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
        $parts.Count | Should -BeGreaterThan 3
        $jobs = Get-CiJob 'linux-installs'
        @([regex]::Matches($jobs, 'script: live_setup\.py, part: ([a-z ]+) \}') | ForEach-Object { $_.Groups[1].Value -split ' ' } | Sort-Object) | Should -Be $parts
        $jobs | Should -Match 'script: live_localstack\.py, part: --quick --upgrade \}'
        $of = [regex]::Match((Get-RepoText 'tests/Invoke-LinuxTests.ps1'), "ValidateSet\('all', ([^)]+)\)").Groups[1].Value -split ',\s*' | ForEach-Object { $_.Trim("'") }
        @([regex]::Matches((Get-CiJob 'linux-parts'), "generator: ([a-z]+) \}") | ForEach-Object { $_.Groups[1].Value }) | Should -Be $of
    }
    It 'runs again when a file of the package or of its tests changes' {
        $list = [regex]::Match((Get-RepoText 'tools/build_linux.py'), '(?ms)^GENERATOR = \(\n(.*?)^\)').Groups[1].Value
        $generator = @([regex]::Matches($list, '"([^"]+)"') | ForEach-Object { "src/scripts/$($_.Groups[1].Value)" })
        $generator.Count | Should -BeGreaterThan 10
        $tests = @([regex]::Matches([regex]::Match((Get-RepoText 'tests/Invoke-LinuxTests.ps1'), '(?ms)^\$parts = \[ordered\]@\{\n(.*?)^\}').Groups[1].Value, "'([^']+)'") | ForEach-Object { "tests/$($_.Groups[1].Value).Tests.ps1" })
        $tests.Count | Should -BeGreaterThan 5
        foreach ($f in $generator + $tests + 'LICENSE', 'src/VERSION', 'src/scripts/canvas/fan.svg', 'linux/dependencies.json', 'tests/Invoke-LinuxTests.ps1') {
            Join-Path $script:Repo $f | Should -Exist
            Test-CiGroupInput linux $f | Should -BeTrue -Because $f
        }
        # And the modules these tests load, with what those load themselves.
        $todo = [Collections.Generic.Queue[string]]::new([string[]]$tests); $seen = @{}
        while ($todo.Count) {
            $by = $todo.Dequeue()
            foreach ($line in (Get-RepoText $by) -split '\n' -match '^[^#]*Import-Module') {
                foreach ($m in [regex]::Matches($line, '[\w.-]+\.psm1')) {
                    foreach ($f in "src/scripts/$($m.Value)", "tests/$($m.Value)") {
                        if ($seen[$f] -or -not (Test-Path -LiteralPath (Join-Path $script:Repo $f))) { continue }
                        $seen[$f] = $true; $todo.Enqueue($f)
                        Test-CiGroupInput linux $f | Should -BeTrue -Because "$by loads $f"
                    }
                }
            }
        }
        $seen.Keys | Should -Contain 'src/scripts/Influx.psm1'
    }
}
