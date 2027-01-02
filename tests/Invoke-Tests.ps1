<#
.SYNOPSIS
Runs the Pester 5 test suite (and optionally PSScriptAnalyzer). Used by CI and locally.

.EXAMPLE
.\tests\Invoke-Tests.ps1
.\tests\Invoke-Tests.ps1 -Analyze -CI       # also lint; exit non-zero on any failure
$env:WTF_TELEGRAF = 'C:\path\telegraf.exe'; .\tests\Invoke-Tests.ps1   # Telegraf-backed tests

Tests that need telegraf.exe are skipped when none is found (WTF_TELEGRAF, the wintelefluxana
install, or C:\Program Files\Telegraf).
#>
[CmdletBinding()]
param(
    [string]$PesterPath,                 # Pester.psd1 to load (default: Pester 5+ from PSModulePath)
    [string]$AnalyzerPath,               # PSScriptAnalyzer.psd1 to load
    [ValidateSet('all', 'dashboards', 'setup', 'rest', 'lint')][string]$Part = 'all',      # CI runs each part on a machine of its own; rest: every file no other part names
    [switch]$Analyze,
    [switch]$CI,
    [string]$ResultPath                  # NUnit XML output (CI artifact)
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if ($PesterPath) { Import-Module $PesterPath -Force } else { Import-Module Pester -MinimumVersion 5.5 -Force }

$c = New-PesterConfiguration
$parts = @{
    dashboards = 'SensorDashboard', 'SensorDashboardChoices', 'InstallChoices', 'CanvasDashboard', 'PhoneDashboard', 'DashboardChoice'
    setup      = 'Setup', 'Uninstall', 'CollectorInstall', 'Common', 'Features', 'Tray', 'Diagnostics', 'Benchmark'
}
$c.Run.Path = @(foreach ($f in Get-ChildItem -LiteralPath $PSScriptRoot -Filter '*.Tests.ps1' -File) {
        $name = $f.Name -replace '\.Tests\.ps1$'
        $of = @($parts.Keys | Where-Object { $parts[$_] -contains $name }) + 'rest' | Select-Object -First 1
        if ($Part -in 'all', $of) { $f.FullName }
    })
$c.Run.PassThru = $true
$c.Output.Verbosity = 'Detailed'
if ($ResultPath) { $c.TestResult.Enabled = $true; $c.TestResult.OutputPath = $ResultPath; $c.TestResult.OutputFormat = 'NUnitXml' }
$r = if ($Part -eq 'lint') { [pscustomobject]@{ PassedCount = 0; FailedCount = 0; FailedBlocksCount = 0; FailedContainersCount = 0; SkippedCount = 0; Failed = @(); Skipped = @() } } else { Invoke-Pester -Configuration $c }
$failed = $r.FailedCount + $r.FailedBlocksCount + $r.FailedContainersCount

if ($Part -eq 'lint') { $Analyze = $true }
if ($Analyze) {
    if ($AnalyzerPath) { Import-Module $AnalyzerPath -Force } else { Import-Module PSScriptAnalyzer -Force }
    $settings = Join-Path $repo 'tests\PSScriptAnalyzerSettings.psd1'
    $issues = @(Get-ChildItem $repo -Recurse -Include *.ps1, *.psm1 | Where-Object FullName -notmatch '\\(output|\.git)\\' |
        # PSScriptAnalyzer under Windows PowerShell sometimes fails inside a rule (a NullReferenceException on a
        # different, unchanged file each time): such a file is analysed once more before it counts.
        ForEach-Object { $f = $_.FullName
            try { Invoke-ScriptAnalyzer -Path $f -Settings $settings -ErrorAction Stop }
            catch { Write-Host "PSScriptAnalyzer failed on $f ($($_.Exception.Message)); once more"; Invoke-ScriptAnalyzer -Path $f -Settings $settings -ErrorAction Stop } } |
        # Pester: variables set in BeforeDiscovery are used by -TestCases; test data uses fixed computer names
        # and known throw-away passwords; -TestCases parameters are often only used in test names; a test
        # runs get.ps1 the way its documentation does (irm | iex).
        Where-Object { -not ($_.ScriptPath -match '\\tests\\' -and $_.RuleName -in 'PSUseDeclaredVarsMoreThanAssignments', 'PSAvoidUsingComputerNameHardcoded', 'PSAvoidUsingConvertToSecureStringWithPlainText', 'PSReviewUnusedParameter', 'PSAvoidUsingInvokeExpression') })
    $issues | Sort-Object ScriptName, Line | Format-Table -AutoSize Severity, RuleName, ScriptName, Line, Message | Out-String -Width 220 | Write-Host
    # Every finding fails the run, warnings included: a passing run has none, so its log needs no reading.
    # A false positive is suppressed where it occurs, with the reason ([Diagnostics.CodeAnalysis.SuppressMessageAttribute]).
    Write-Host "PSScriptAnalyzer: $($issues.Count) findings (each one fails the run)"
    $failed += $issues.Count
}
Write-Host "Passed $($r.PassedCount), failed $($r.FailedCount), skipped $($r.SkippedCount)"
if ($env:GITHUB_STEP_SUMMARY) {
    # The run's summary page: counts, then every failed or skipped test with its first error line.
    $md = New-Object System.Collections.Generic.List[string]
    $md.Add("### Unit tests (PowerShell $($PSVersionTable.PSVersion))"); $md.Add('')
    $md.Add("| Passed | Failed | Skipped | Lint errors |"); $md.Add('|---|---|---|---|')
    $md.Add("| $($r.PassedCount) | $($r.FailedCount + $r.FailedBlocksCount + $r.FailedContainersCount) | $($r.SkippedCount) | $(if ($Analyze) { $issues.Count } else { 'not run' }) |")
    foreach ($t in @($r.Failed)) { $md.Add("- FAILED **$($t.ExpandedPath -replace '\|', '/')**: $((("$($t.ErrorRecord[0])" -split "`n")[0]) -replace '\|', '/')") }
    foreach ($t in @($r.Skipped)) { $md.Add("- skipped $($t.ExpandedPath -replace '\|', '/')") }
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value ($md -join "`n") -Encoding UTF8
}
if ($CI -and $failed) { exit 1 }
