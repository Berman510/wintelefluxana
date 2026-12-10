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
    [ValidateSet('completed', 'aborted', 'interrupted')][string]$Status,   # default: completed, or interrupted if Windows restarted meanwhile
    [int]$Gpu = -2,                      # override the GPU chosen at start (-1 = busiest)
    [double]$MaxFrameTimeMs = 10000,     # frames longer than this are excluded from FPS statistics (and counted); 0 = keep all
    [switch]$Resync,                     # re-send the stored result of a stopped session to InfluxDB (after a failed write)
    [switch]$NoInflux,
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force

$s = @(if ($Id) { Get-BenchmarkSession -Id $Id } else { Get-BenchmarkSession -Active })
if ($s.Count -ne 1) { throw $(if ($s.Count) { "'$Id' matches $($s.Count) sessions; give more of the id." } elseif ($Id) { "No session '$Id'." } else { 'No benchmark session is running.' }) }
$s = $s[0]
$influxArgs = @{ InfluxUrl = $InfluxUrl; InfluxVersion = $InfluxVersion; Database = $Database; Organization = $Organization; Username = $Username; Password = $Password; Token = $Token }
$connect = { Connect-WtfInflux @influxArgs }
function Send-Result($Session, $Conn) {
    # Same tags and timestamp every time: re-sending overwrites the point instead of duplicating it.
    $fields = [ordered]@{ text = "Benchmark $($Session.status): $($Session.name)"
        start_ms = [long][DateTimeOffset]::new((ConvertTo-LocalTime $Session.start).ToUniversalTime()).ToUnixTimeMilliseconds() }   # the table's Start column
    # In-process results are a dictionary; a session read back from JSON (-Resync) has an object.
    if ($Session.results -is [System.Collections.IDictionary]) { foreach ($k in $Session.results.Keys) { $fields[$k] = $Session.results[$k] } }
    else { foreach ($p in $Session.results.PSObject.Properties) { $fields[$p.Name] = $p.Value } }
    $line = ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $Session.host; benchmark = $Session.name; session = $Session.id; status = $Session.status }) `
        -Fields $fields -Timestamp (ConvertTo-LocalTime $Session.end)
    Write-WtfPoint -Connection $Conn -Lines @($line, (ConvertTo-BenchmarkSpanLine -Session $Session))
}

if ($Resync) {
    if ($s.status -eq 'running') { throw "Session $($s.id) is still running; stop it first." }
    if (-not $s.results) { throw "Session $($s.id) has no stored result to send." }
    Send-Result $s (& $connect)
    $s | Add-Member -NotePropertyName synced -NotePropertyValue $true -Force
    $null = Save-BenchmarkSession -Session $s
    Write-Host "Sent the stored result of $($s.id) to InfluxDB."; return
}
if ($s.status -ne 'running') { throw "Session $($s.id) is already $($s.status)$(if ($s.PSObject.Properties['synced'] -and -not $s.synced) { ' (not in InfluxDB yet: use -Resync)' })." }
$end = Get-Date
$start = ConvertTo-LocalTime $s.start
$notes = New-Object System.Collections.Generic.List[string]

# ---- interrupted? (Windows restarted after the session started: the window has a hole)
$boot = try { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime } catch { $null }
if (-not $Status) { $Status = if ($boot -and $boot -gt $start) { 'interrupted' } else { 'completed' } }
if ($Status -eq 'interrupted' -and $boot -gt $start) { $notes.Add("Windows restarted at $boot during the session") }

# ---- stop the PresentMon capture (only the process this session started)
$results = [ordered]@{}
$exact = $false
if ($s.presentMon) {
    $pm = Get-Process -Id $s.presentMon.pid -ErrorAction SilentlyContinue
    $check = Test-BenchmarkCaptureProcess -Process $pm -Recorded $s.presentMon
    if ($check.Ours -and -not $pm.HasExited) {
        try { $null = Invoke-Native $s.presentMon.path @('--terminate_existing_session', '--session_name', $s.presentMon.sessionName) 'PresentMon stop request' -Quiet } catch { Write-Verbose "PresentMon stop request failed: $_" }
        if (-not $pm.WaitForExit(10000)) { Stop-Process -Id $pm.Id -Force -ErrorAction SilentlyContinue }
    } elseif ($pm) { Write-Warning "Not stopping process $($s.presentMon.pid): $($check.Reason)." }
    if (Test-Path -LiteralPath $s.presentMon.csv) {
        # Without a game name every process was captured: the game is the application with the most frames,
        # leaving out desktop apps, browsers and launchers.
        $app = $s.game
        if (-not $app) {
            $app = Get-PresentMonCsvApp -Path $s.presentMon.csv -ExcludePattern (@(Get-DefaultPresentMonExclude) -join '|')
            if ($app) { $results['capture_app'] = $app; $notes.Add("exact values are for $app.exe, the application with the most frames (name the game to choose)") }
        }
        $stats = if ($app) { Get-FrameTimeStats -FrameTimesMs (Read-PresentMonCsv -Path $s.presentMon.csv -ProcessName $app) -MaxFrameTimeMs $MaxFrameTimeMs } else { $null }
        if ($stats) { foreach ($k in $stats.Keys) { $results[$k] = $stats[$k] }; $exact = $true }
        else { Write-Warning 'The PresentMon capture has fewer than 2 frames of a game: was the game running and in focus?' }
        if ($stats -and $stats['frames_excluded']) { $notes.Add("$($stats['frames_excluded']) frame(s) longer than $MaxFrameTimeMs ms excluded (longest $($stats['excluded_max_ms']) ms)") }
    } else { Write-Warning "No PresentMon capture found at $($s.presentMon.csv)." }
}

# ---- telemetry summary for the window
$conn = $null
if (-not $NoInflux -and $s.influx) {
    $conn = & $connect
    $gpuSel = if ($Gpu -ge -1) { $Gpu } elseif ($s.PSObject.Properties['gpu']) { [int]$s.gpu } else { -1 }
    $iv = if ($s.PSObject.Properties['hwinfoIntervalSec'] -and $s.hwinfoIntervalSec) { [double]$s.hwinfoIntervalSec } else { 1 }
    $exclude = @(Get-DefaultPresentMonExclude) -join '|'
    $tel = Get-BenchmarkTelemetry -Connection $conn -HostName $s.host -Start $start -End $end -Game $s.game -Gpu $gpuSel -IntervalSec $iv -ExcludePattern $exclude
    foreach ($k in $tel.Keys) { $results[$k] = $tel[$k] }
    if ($tel.Contains('gpu_note')) { $notes.Add($tel['gpu_note']) }
    if ($tel.Contains('telemetry_failed')) { $notes.Add("telemetry queries failed: $($tel['telemetry_failed']) (those values are unknown, not zero)") }
    if (-not $tel.Contains('coverage_pct')) { $notes.Add('no telemetry found for the session window') }
}
$results['exact'] = $exact
$results['session_duration_s'] = [math]::Round(($end - $start).TotalSeconds, 1)    # wall clock, start to stop
if ($notes.Count) { $results['notes'] = ($notes -join '; ') }

$s.status = $Status
$s.end = $end.ToUniversalTime().ToString('o')
if ($Status -eq 'interrupted' -and $boot -and $boot -gt $start -and $boot -lt $end) {
    $s | Add-Member -NotePropertyName restartedAt -NotePropertyValue $boot.ToUniversalTime().ToString('o') -Force     # the span ends here
}
$s.results = $results
$s | Add-Member -NotePropertyName synced -NotePropertyValue $false -Force
$null = Save-BenchmarkSession -Session $s          # the local record is authoritative: saved before InfluxDB

if ($conn) {
    try {
        Send-Result $s $conn
        $s.synced = $true; $null = Save-BenchmarkSession -Session $s
    } catch {
        Write-Warning "The result is saved locally but could not be written to InfluxDB ($($_.Exception.Message)). Send it later: .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -Resync"
    }
}
Write-Host ''
Write-Host "Benchmark $($s.id): $Status" -ForegroundColor Cyan
$label = @{ fps_avg = 'Average FPS (exact)'; fps_1pct_low = '1% low FPS (exact)'; fps_01pct_low = '0.1% low FPS (exact)'; frametime_p99_ms = '99th pct frame time (ms)'
            stutters = 'Stutters'; sampled_fps_avg = 'Average FPS (sampled by HWiNFO)'; sampled_fps_1pct_low = '1% low FPS (sampled)'; gpu_temp_max_c = 'GPU temp max (C)'
            gpu_hotspot_max_c = 'GPU hot spot max (C)'; gpu_power_avg_w = 'GPU power avg (W)'; gpu_clock_avg_mhz = 'GPU clock avg (MHz)'; cpu_temp_max_c = 'CPU temp max (C)'
            cpu_power_avg_w = 'CPU power avg (W)'; coverage_pct = 'Telemetry coverage (%)'; largest_gap_s = 'Largest telemetry gap (s)'
            session_duration_s = 'Session (s)'; capture_duration_s = 'Frames captured (s)'; gpu_index = 'GPU'; sampled_fps_app = 'Sampled FPS from' }
$results.Keys | Where-Object { $label.ContainsKey($_) } | ForEach-Object { [pscustomobject]@{ Metric = $label[$_]; Value = $results[$_] } } | Format-Table -AutoSize | Out-Host
if (-not $exact) { Write-Host 'FPS values are sampled by HWiNFO (approximate). For exact values, use -PresentMonPath with Start-Benchmark.ps1.' -ForegroundColor DarkGray }
if ($results.Contains('coverage_pct') -and $results['coverage_pct'] -lt 90) { Write-Warning "Telemetry covered only $($results['coverage_pct'])% of the session (largest gap $($results['largest_gap_s']) s): results may be incomplete." }
if ($notes.Count) { $notes | ForEach-Object { Write-Host "Note: $_" -ForegroundColor Yellow } }
