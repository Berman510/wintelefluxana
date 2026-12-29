<#
.SYNOPSIS
Lists benchmark sessions saved on this PC, shows one in detail, or exports them.

.EXAMPLE
.\scripts\Get-Benchmark.ps1                          # all sessions, newest first
.\scripts\Get-Benchmark.ps1 -Name 'Cyberpunk*'
.\scripts\Get-Benchmark.ps1 -Id latest -Detail       # results and the configuration it ran with
.\scripts\Get-Benchmark.ps1 -OutFile .\benchmarks.csv   # .csv or .json
#>
[CmdletBinding()]
param([string]$Id, [string]$Name, [switch]$Detail, [string]$OutFile)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force
# Also the sessions the tray kept for this account when an administrator approved its prompt (read-only).
$roots = @((Get-BenchmarkSessionRoot); Get-BenchmarkStoreRoot)
$sessions = @(Get-BenchmarkSession -Id $Id -Name $Name -Root $roots)
if (-not $sessions.Count) { Write-Host "No benchmark sessions found in $(@($roots | Where-Object { $_ }) -join ' or ')."; return }

function Get-Result($s, [string]$k) { if ($s.results -and $s.results.PSObject.Properties[$k]) { $s.results.$k } }
$rows = foreach ($s in $sessions) {
    [pscustomobject]([ordered]@{
        Id = $s.id; Name = $s.name; Status = $s.status; Start = (ConvertTo-LocalTime $s.start).ToString('yyyy-MM-dd HH:mm')
        'FPS avg' = $(if (Get-Result $s 'fps_avg') { Get-Result $s 'fps_avg' } else { Get-Result $s 'sampled_fps_avg' })
        '1% low' = $(if (Get-Result $s 'fps_1pct_low') { Get-Result $s 'fps_1pct_low' } else { Get-Result $s 'sampled_fps_1pct_low' })
        Exact = [bool](Get-Result $s 'exact'); 'GPU max C' = Get-Result $s 'gpu_temp_max_c'; 'GPU W' = Get-Result $s 'gpu_power_avg_w'; Notes = $s.notes })
}
if ($OutFile) {
    $full = [IO.Path]::GetFullPath($OutFile)
    if ($full -match '\.json$') { [IO.File]::WriteAllText($full, (ConvertTo-Json -InputObject @($sessions) -Depth 8), (New-Object Text.UTF8Encoding $false)) }
    else { $rows | Export-Csv -LiteralPath $full -NoTypeInformation -Encoding UTF8 }
    Write-Host "Exported $($sessions.Count) sessions to $full"
    return
}
if ($Detail) {
    foreach ($s in $sessions) {
        Write-Host ''; Write-Host "$($s.id)  $($s.name)  [$($s.status)]" -ForegroundColor Cyan
        if ($s.notes) { Write-Host "  Notes: $($s.notes)" }
        Write-Host ("  {0} -> {1}{2}" -f (ConvertTo-LocalTime $s.start), $(if ($s.end) { ConvertTo-LocalTime $s.end } else { 'running' }), $(if ($s.game) { "  game: $($s.game)" }))
        if ($s.PSObject.Properties['window'] -and "$($s.window.kind)" -eq 'drawing') {
            Write-Host ("  measured while {0} was drawing: {1:T} -> {2:T}" -f (Get-Result $s 'app'), (ConvertTo-LocalTime $s.window.start), (ConvertTo-LocalTime $s.window.end))
        }
        if ($s.results) { $s.results.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Result = $_.Name; Value = $_.Value } } | Format-Table -AutoSize | Out-Host }
        if ($s.PSObject.Properties['candidates'] -and @($s.candidates).Count) {
            Write-Host "Recorded programs (to measure another one: Stop-Benchmark.ps1 -Id $($s.id) -App <program>):"
            $s.candidates | ForEach-Object { [pscustomobject]@{ Program = $_.app; Frames = $_.frames; 'Drew for (s)' = $_.seconds; 'FPS avg' = $_.fps; Measured = $_.app -eq (Get-Result $s 'app') } } | Format-Table -AutoSize | Out-Host
        }
        if ($s.config) { $s.config.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Configuration = $_.Value.Label; Value = $_.Value.Value } } | Format-Table -AutoSize | Out-Host }
    }
} else { $rows | Format-Table -AutoSize }
