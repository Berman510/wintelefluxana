<#
.SYNOPSIS
Ends the running benchmark session, computes its results and stores them locally and in InfluxDB.

.DESCRIPTION
Results:
- exact frame statistics from the PresentMon capture, if one was made (fps_avg, fps_1pct_low,
  fps_01pct_low, frame-time percentiles, stutters);
- a telemetry summary of the session window from InfluxDB: sampled FPS from HWiNFO, GPU/CPU
  temperatures, power, clocks, load and memory use;
- whether the data covered the whole session (samples vs expected).

.EXAMPLE
.\scripts\Stop-Benchmark.ps1
.\scripts\Stop-Benchmark.ps1 -Id 20261208-2114 -Status aborted
#>
[CmdletBinding()]
param(
    [string]$Id,                         # default: the running session
    [ValidateSet('completed', 'aborted')][string]$Status = 'completed',
    [switch]$NoInflux,
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force

$s = @(if ($Id) { Get-BenchmarkSession -Id $Id } else { Get-BenchmarkSession -Active })
if ($s.Count -ne 1) { throw $(if ($s.Count) { "'$Id' matches $($s.Count) sessions; give more of the id." } elseif ($Id) { "No session '$Id'." } else { 'No benchmark session is running.' }) }
$s = $s[0]
if ($s.status -ne 'running') { throw "Session $($s.id) is already $($s.status)." }
$end = Get-Date
$start = ConvertTo-LocalTime $s.start

# ---- stop the PresentMon capture
$results = [ordered]@{}
$exact = $false
if ($s.presentMon) {
    $pm = Get-Process -Id $s.presentMon.pid -ErrorAction SilentlyContinue
    if ($pm -and -not $pm.HasExited) {
        try { & $s.presentMon.path --terminate_existing_session --session_name $s.presentMon.sessionName 2>$null | Out-Null } catch { Write-Verbose "PresentMon stop request failed: $_" }
        if (-not $pm.WaitForExit(10000)) { Stop-Process -Id $pm.Id -Force -ErrorAction SilentlyContinue }
    }
    if (Test-Path -LiteralPath $s.presentMon.csv) {
        $stats = Get-FrameTimeStats -FrameTimesMs (Read-PresentMonCsv -Path $s.presentMon.csv -ProcessName $s.game)
        if ($stats) { foreach ($k in $stats.Keys) { $results[$k] = $stats[$k] }; $exact = $true }
        else { Write-Warning 'The PresentMon capture has fewer than 2 frames: was the game running and in focus?' }
    } else { Write-Warning "No PresentMon capture found at $($s.presentMon.csv)." }
}

# ---- telemetry summary for the window
$conn = $null
if (-not $NoInflux -and $s.influx) {
    $conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token
    $tel = Get-BenchmarkTelemetry -Connection $conn -HostName $s.host -Start $start -End $end -Game $s.game
    foreach ($k in $tel.Keys) { $results[$k] = $tel[$k] }
    $expected = [math]::Floor(($end - $start).TotalSeconds)     # HWiNFO values arrive every second by default
    if ($tel.Contains('samples') -and $expected -gt 0) { $results['coverage_pct'] = [math]::Min(100, [math]::Round(100 * $tel['samples'] / $expected, 1)) }
}
$results['exact'] = $exact
$results['duration_s'] = if ($results.Contains('duration_s')) { $results['duration_s'] } else { [math]::Round(($end - $start).TotalSeconds, 1) }

$s.status = $Status
$s.end = $end.ToUniversalTime().ToString('o')
$s.results = $results
$null = Save-BenchmarkSession -Session $s

if ($conn) {
    $fields = [ordered]@{ text = "Benchmark $($Status): $($s.name)" }
    foreach ($k in $results.Keys) { $fields[$k] = $results[$k] }
    $line = ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $s.host; benchmark = $s.name; session = $s.id; status = $Status }) -Fields $fields -Timestamp $end
    Write-WtfPoint -Connection $conn -Lines $line
}

Write-Host ''
Write-Host "Benchmark $($s.id): $Status" -ForegroundColor Cyan
$label = @{ fps_avg = 'Average FPS (exact)'; fps_1pct_low = '1% low FPS (exact)'; fps_01pct_low = '0.1% low FPS (exact)'; frametime_p99_ms = '99th pct frame time (ms)'
            stutters = 'Stutters'; sampled_fps_avg = 'Average FPS (sampled by HWiNFO)'; sampled_fps_1pct_low = '1% low FPS (sampled)'; gpu_temp_max_c = 'GPU temp max (C)'
            gpu_hotspot_max_c = 'GPU hot spot max (C)'; gpu_power_avg_w = 'GPU power avg (W)'; gpu_clock_avg_mhz = 'GPU clock avg (MHz)'; cpu_temp_max_c = 'CPU temp max (C)'
            cpu_power_avg_w = 'CPU power avg (W)'; coverage_pct = 'Telemetry coverage (%)'; duration_s = 'Duration (s)' }
$results.Keys | Where-Object { $label.ContainsKey($_) } | ForEach-Object { [pscustomobject]@{ Metric = $label[$_]; Value = $results[$_] } } | Format-Table -AutoSize | Out-Host
if (-not $exact) { Write-Host 'FPS values are sampled by HWiNFO (approximate). For exact values, use -PresentMonPath with Start-Benchmark.ps1.' -ForegroundColor DarkGray }
if ($results.Contains('coverage_pct') -and $results['coverage_pct'] -lt 90) { Write-Warning "Telemetry covered only $($results['coverage_pct'])% of the session: results may be incomplete." }
