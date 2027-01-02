# Which test groups of ci.yml a pull request has to run again. A group is skipped only when it passed before with exactly
# the files it depends on (docs/development.md, "What CI runs"). Merges to master always run every group.
# ASCII on purpose (PowerShell 7 on Linux in CI, Windows PowerShell 5.1 in the tests).

$script:Always = '^\.github/workflows/ci\.yml$', '^tools/CiGroups\.psm1$', '^src/dependencies\.json$'
$script:TestKit = '^tests/[^/]+\.(psm1|cs)$', '^tests/fixtures/', '^examples/'
# Regular expressions on repository paths. Rather too many than too few: a file that is missing here goes untested until the merge.
$script:Groups = [ordered]@{
    dashboards  = @{ Uses = $TestKit + '^src/(?!app/)' + '^tests/(SensorDashboard|SensorDashboardChoices|InstallChoices|CanvasDashboard|PhoneDashboard|DashboardChoice)\.Tests\.ps1$' + '^tests/Invoke-Tests\.ps1$' }
    dotnet      = @{ Uses = $TestKit + '^src/' + '^docs/' + '^tests/SensorProfile\.Tests\.ps1$' }
    integration = @{ Uses = $TestKit + '^src/(?!app/|(install|uninstall|get)\.ps1$)' + '^tests/Invoke-Integration\.ps1$' + '^tests/grafana-data/' }
    lifecycle   = @{ Uses = $TestKit + '^src/' + '^tools/(?!build_linux\.py$)' + '^LICENSE$' + '^tests/Invoke-(Lifecycle|FrameCaptureAcceptance)\.ps1$' }
    msi         = @{ Uses = $TestKit + '^src/' + '^tools/(?!build_linux\.py$)' + '^msi/' + '^LICENSE$' + '^README\.md$' + '^tests/Invoke-MsiLifecycle\.ps1$' }
    localstack  = @{ Uses = $TestKit + '^src/(?!app/)' + '^tests/Invoke-LocalStackTest\.ps1$' }
    # Of src/ what is in the Linux package (tools/build_linux.py), the generator for 1.x profiles, and the scripts the tests load.
    linux       = @{ Uses = $TestKit + '^linux/(?!.*\.md$)' + '^tools/build_linux\.py$' + '^LICENSE$' + '^src/VERSION$' + '^src/scripts/canvas/' +
        '^src/scripts/(Dashboards|DashboardKit|SharedPanels|HardwareProfile|Sensor(Profile|Choices|Query)|Canvas(Kit|Model|Phone|Preview)|Wtf\.(Common|Tui)|Influx|Grafana|CollectorInstall|EventLog|HWiNFO)\.psm1$' +
        '^src/scripts/(ReadingSchema|Get-(HardwareProfile|ProfileFromInflux)|New-((Sensor|Canvas|CaseDisplay|Overview)?Dashboard|GrafanaAlerts|TelegrafConfig))\.ps1$' + '^tests/Invoke-LinuxTests\.ps1$' +
        '^tests/(KernelSource|SensorProfile|SensorChoices|SharedPanels|Overview|DashboardChoice|SensorDashboard|SensorDashboardChoices|CanvasDashboard|PhoneDashboard)\.Tests\.ps1$' }
}

function Get-CiGroup { <# The names of the groups. #> @($script:Groups.Keys) }

function Test-CiGroupInput {
    <# Whether a group depends on a file (its path in the repository, with forward slashes). #>
    param([Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string]$Path)
    if (-not $script:Groups.Contains($Group)) { throw "There is no CI group '$Group'." }
    foreach ($p in $script:Always + $script:Groups[$Group].Uses) { if ($Path -cmatch $p) { return $true } }
    $false
}

function Get-CiGroupKey {
    <# The SHA-256 over the group's files. -Tree: lines of "git ls-tree -r" (mode, type, object id, tab, path). #>
    param([Parameter(Mandatory)][string]$Group, [Parameter(Mandatory)][string[]]$Tree)
    $used = @(foreach ($line in $Tree) {
            $meta, $path = $line -split "`t", 2
            if (-not $path) { throw "Not a line of git ls-tree: '$line'" }
            if (Test-CiGroupInput -Group $Group -Path $path) { $line }
        })
    if (-not $used.Count) { throw "The CI group '$Group' has no files." }
    $list = [string[]]$used; [Array]::Sort($list, [StringComparer]::Ordinal)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($list -join "`n")) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
}

function Test-CiFullRun {
    <#
    Whether every group runs whatever passed before: always, except for a pull request that leaves VERSION alone. One that
    changes it can become a release from its own run, which needs every job to have run (Test-PullRequestRunTrust).
    One from a fork (not -OwnBranch) runs everything too: its code could have written what an earlier run left in the cache.
    #>
    param([Parameter(Mandatory)][string]$EventName, [string]$Version, [string]$BaseVersion, [switch]$OwnBranch)
    -not ($OwnBranch -and $EventName -ceq 'pull_request' -and $Version -and $Version -ceq $BaseVersion)
}

Export-ModuleMember -Function Get-CiGroup, Test-CiGroupInput, Get-CiGroupKey, Test-CiFullRun
