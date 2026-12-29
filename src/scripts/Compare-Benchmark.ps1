<#
.SYNOPSIS
Compares two benchmark sessions (before/after a change): every result side by side, whether it
got better or worse, and what was different in the PC's configuration.

.DESCRIPTION
Differences smaller than -NoisePct (default 2%) are reported as "same (within noise)": run-to-run
variation of a game benchmark is usually a few percent, so repeat each run 2-3 times before
concluding anything. Comparing exact (PresentMon) with sampled (HWiNFO) FPS is flagged, and so is a session with no
FPS at all (a PC on LibreHardwareMonitor without frame capture). Sessions recorded with 1.x data and with 2.0 data
compare like any two.

.EXAMPLE
.\scripts\Compare-Benchmark.ps1 -Baseline 20261201-2030 -Candidate latest
.\scripts\Compare-Benchmark.ps1 -Baseline 20261201-2030 -Candidate 20261208-2114 -OutFile .\compare.md   # .md, .csv or .json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Baseline,
    [Parameter(Mandatory)][string]$Candidate,
    [ValidateRange(0, 50)][double]$NoisePct = 2,
    [string]$OutFile
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ConfigSnapshot.psm1') -Force
$roots = @((Get-BenchmarkSessionRoot); Get-BenchmarkStoreRoot)     # with the tray's store for this account, if any
function Get-One([string]$id) {
    $s = @(Get-BenchmarkSession -Id $id -Root $roots)
    if ($s.Count -ne 1) { throw $(if ($s.Count) { "'$id' matches $($s.Count) sessions; give more of the id." } else { "No session '$id' (see Get-Benchmark.ps1)." }) }
    if (-not $s[0].results) { throw "Session $($s[0].id) has no results (status: $($s[0].status))." }
    $s[0]
}
$b = Get-One $Baseline; $c = Get-One $Candidate
$rows = @(Compare-BenchmarkResult -Baseline $b.results -Candidate $c.results -NoisePct $NoisePct)
$cfg = @(Compare-ConfigSnapshot -Old $b.config -New $c.config)
$warnings = @(Get-BenchmarkComparisonWarning -Baseline $b -Candidate $c)

if ($OutFile) {
    $full = [IO.Path]::GetFullPath($OutFile)
    if ($full -match '\.json$') {
        $o = [ordered]@{ baseline = $b.id; candidate = $c.id; noisePct = $NoisePct; results = $rows; configChanges = $cfg; warnings = $warnings }
        [IO.File]::WriteAllText($full, ($o | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $false))
    } elseif ($full -match '\.csv$') { $rows | Export-Csv -LiteralPath $full -NoTypeInformation -Encoding UTF8 }
    else {
        $md = New-Object Collections.Generic.List[string]
        $md.Add("# Benchmark comparison"); $md.Add('')
        $md.Add("- Baseline: ``$($b.id)`` $($b.name)$(if ($b.notes) { " ($($b.notes))" })"); $md.Add("- Candidate: ``$($c.id)`` $($c.name)$(if ($c.notes) { " ($($c.notes))" })"); $md.Add("- Noise threshold: $NoisePct%"); $md.Add('')
        foreach ($w in $warnings) { $md.Add("> **Note:** $w"); $md.Add('') }
        $md.Add('| Metric | Baseline | Candidate | Delta | Delta % | Verdict |'); $md.Add('|---|---:|---:|---:|---:|---|')
        foreach ($r in $rows) { $md.Add("| $($r.Metric) | $($r.Baseline) | $($r.Candidate) | $($r.Delta) | $($r.DeltaPct) | $($r.Verdict) |") }
        $md.Add(''); $md.Add('## Configuration differences'); $md.Add('')
        if ($cfg.Count) { foreach ($x in $cfg) { $md.Add("- $($x.Label): $($x.Old) -> $($x.New)") } } else { $md.Add('None recorded.') }
        [IO.File]::WriteAllText($full, ($md -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))
    }
    Write-Host "Comparison written to $full"
    return
}
$appOf = { param($s) $a = if ($s.results.PSObject.Properties['app']) { "$($s.results.app).exe" } else { 'application not recorded' }; "$a, $(if ($s.results.exact) { 'exact' } elseif ($s.results.PSObject.Properties['sampled_fps_avg']) { 'sampled' } else { 'no FPS' })" }
Write-Host ''; Write-Host "Baseline : $($b.id)  $($b.name)$(if ($b.notes) { "  ($($b.notes))" })  [$(& $appOf $b)]" -ForegroundColor Cyan
Write-Host "Candidate: $($c.id)  $($c.name)$(if ($c.notes) { "  ($($c.notes))" })  [$(& $appOf $c)]" -ForegroundColor Cyan
foreach ($w in $warnings) { Write-Warning $w }
$rows | Format-Table -AutoSize | Out-Host
if ($cfg.Count) { Write-Host 'Configuration differences:' -ForegroundColor Cyan; $cfg | Format-Table Label, Old, New -AutoSize | Out-Host }
else { Write-Host 'No configuration differences recorded between the two sessions.' }
