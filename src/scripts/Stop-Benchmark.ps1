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

One application is measured, for the exact and the sampled values alike: the session's -Game, or else
the one with the most captured frames (desktop apps, browsers and launchers left out), or else, with no
capture, the one HWiNFO sampled most. Notes say when another application had nearly as many frames.

The capture is found from the session id alone (%ProgramData%\wintelefluxana\captures\<id>, admin-only):
this script runs elevated, and never runs a program or reads a file named in the session file, which
the user's account can change. A session file whose folder or file is a link is refused.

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
Import-Module (Join-Path $PSScriptRoot 'FrameCapture.psm1') -Force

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

# ---- stop the PresentMon capture (only the process this session started) and read it
$results = [ordered]@{}
$exact = $false
$app = if ($s.PSObject.Properties['game'] -and $s.game) { "$($s.game)" } else { $null }
$appSource = if ($app) { 'named' } else { $null }
$sessionSeconds = ($end - $start).TotalSeconds
# Whether there is a capture, and its process and game, come from the record in the admin-only capture folder,
# never from the session file (it only says one was made, to explain a missing one).
$cap = Get-BenchmarkCapture -Id $s.id
$capRec = $null; $capWhy = $null
$saysCapture = $s.PSObject.Properties['capture'] -and $s.capture
if (($saysCapture -or (Test-Path -LiteralPath $cap.Directory)) -and -not (Test-WtfElevated)) {
    throw "Session $($s.id) captured frames: stop it from an elevated PowerShell (the tray does), or its capture cannot be read."
}
if (Test-Path -LiteralPath $cap.Directory) {
    $capRec = Read-BenchmarkCaptureRecord -Capture $cap -Problem ([ref]$capWhy)
    if ($capRec -and "$($capRec.id)" -cne $s.id) { $capWhy = 'the capture record is for another session'; $capRec = $null }
}
if ($capRec) {
    if ($capRec.game) { $app = "$($capRec.game)"; $appSource = 'named' }
    $pm = Get-Process -Id ([int]$capRec.pid) -ErrorAction SilentlyContinue
    $check = Test-BenchmarkCaptureProcess -Process $pm -ExpectedPath $cap.Exe -StartUtc $capRec.startUtc
    $stillRunning = $check.Ours -and -not $pm.HasExited
    if ($stillRunning) {
        $why = Get-TrustedPresentMonProblem -Path $cap.Exe
        if (-not $why) {
            try { $null = Invoke-Native $cap.Exe @('--terminate_existing_session', '--session_name', $cap.SessionName) 'PresentMon stop request' -Quiet } catch { Write-Verbose "PresentMon stop request failed: $_" }
        } else { Write-Warning "Not running the stop request ($why): stopping the process instead." }
        if (-not $pm.WaitForExit(10000)) { Stop-Process -Id $pm.Id -Force -ErrorAction SilentlyContinue }
    } elseif ($pm) { Write-Verbose "Not stopping process $($capRec.pid): $($check.Reason)." }
    $why = if (-not (Test-Path -LiteralPath $cap.Csv -PathType Leaf)) { "no capture at $($cap.Csv)" }
        else { Get-ProtectedFolderProblem -Path $cap.Directory }          # checked again after PresentMon stopped: the CSV is read elevated
    if ($why) { Write-Warning "Exact values unavailable: $why."; $notes.Add("no frame capture: $why") }
    else {
        $c = Read-PresentMonCapture -Path $cap.Csv -ProcessName $app -ExcludePattern (@(Get-DefaultPresentMonExclude) -join '|')
        if ($c.App -and -not $app) {
            $app = $c.App; $appSource = 'capture'
            $notes.Add("measured $app.exe, the application with the most frames (name the game to choose)")
            # Ambiguous: another application had at least a quarter as many frames.
            if ($c.RunnerUp -and $c.RunnerUpFrames -ge 0.25 * $c.AppFrames) {
                $results['app_ambiguous'] = $true
                $notes.Add("$($c.RunnerUp).exe also presented $($c.RunnerUpFrames) frames (vs $($c.AppFrames)): if that was the game, run it again with its name")
            }
        }
        if ($c.Streams -gt 1) { $notes.Add("$($c.App).exe presented in $($c.Streams) windows or processes: the exact values are from the busiest ($($c.StreamFrames) of $($c.AppFrames) frames)") }
        if ($c.RowsSkipped) { $notes.Add("$($c.RowsSkipped) incomplete line(s) in the capture skipped (capture cut short)") }
        $stats = if ($c.App) { Get-FrameTimeStats -FrameTimesMs $c.FrameTimesMs -MaxFrameTimeMs $MaxFrameTimeMs } else { $null }
        if ($stats) {
            foreach ($k in $stats.Keys) { $results[$k] = $stats[$k] }; $exact = $true
            if ($stats['frames_excluded']) { $notes.Add("$($stats['frames_excluded']) frame(s) longer than $MaxFrameTimeMs ms excluded (longest $($stats['excluded_max_ms']) ms)") }
            # Incomplete: frames for clearly less of the session than it lasted (the game started late, the capture limit, or PresentMon stopped).
            $covered = [double]$stats['capture_duration_s'] + $(if ($stats['frames_excluded']) { [double]$stats['excluded_total_ms'] / 1000 } else { 0 })   # every excluded frame's time too
            $results['capture_complete'] = -not ($sessionSeconds -gt 30 -and $covered -lt 0.9 * $sessionSeconds - 5)
            if (-not $results['capture_complete']) {
                $limit = if ($capRec.PSObject.Properties['maxSeconds'] -and $sessionSeconds -gt [double]$capRec.maxSeconds) { " (capture limit $([math]::Round([double]$capRec.maxSeconds / 60)) min)" } else { '' }
                $notes.Add("frames cover $([math]::Round($covered)) s of the $([math]::Round($sessionSeconds)) s session$limit")
            }
        } else { Write-Warning 'The capture has fewer than 2 frames of a game: was the game running and in focus?'; $notes.Add('the capture has no frames of a game') }
    }
} elseif ($capWhy -or $saysCapture) {
    $why = if ($capWhy) { $capWhy } else { 'no capture folder' }
    Write-Warning "Exact values unavailable: $why."; $notes.Add("no frame capture: $why")
} elseif ($s.PSObject.Properties['presentMon'] -and $s.presentMon) {
    # Made by an earlier version, which recorded a program path in the session file: never run or read from there.
    Write-Warning 'This session''s frame capture was started by an earlier version and is not used (exact values unavailable). If PresentMon is still running, end it in Task Manager.'
    $notes.Add('frame capture from an earlier version not used')
}
# ---- telemetry summary for the window
$conn = $null
if (-not $NoInflux -and $s.influx) {
    $conn = & $connect
    $gpuSel = if ($Gpu -ge -1) { $Gpu } elseif ($s.PSObject.Properties['gpu']) { [int]$s.gpu } else { -1 }
    $iv = if ($s.PSObject.Properties['hwinfoIntervalSec'] -and $s.hwinfoIntervalSec) { [double]$s.hwinfoIntervalSec } else { 1 }
    $exclude = @(Get-DefaultPresentMonExclude) -join '|'
    # The same application as the exact values; with none, the one HWiNFO sampled most.
    $tel = Get-BenchmarkTelemetry -Connection $conn -HostName $s.host -Start $start -End $end -Game $app -Gpu $gpuSel -IntervalSec $iv -ExcludePattern $exclude
    foreach ($k in $tel.Keys) { $results[$k] = $tel[$k] }
    if (-not $app -and $tel.Contains('sampled_fps_app')) { $app = "$($tel['sampled_fps_app'])"; $appSource = 'sampled' }
    elseif ($app -and -not $tel.Contains('sampled_fps_app')) { $notes.Add("HWiNFO sampled no FPS for $app.exe") }
    if ($tel.Contains('gpu_note')) { $notes.Add($tel['gpu_note']) }
    if ($tel.Contains('telemetry_failed')) { $notes.Add("telemetry queries failed: $($tel['telemetry_failed']) (those values are unknown, not zero)") }
    if (-not $tel.Contains('coverage_pct')) { $notes.Add('no telemetry found for the session window') }
}
$results['exact'] = $exact
if ($app) { $results['app'] = $app; $results['app_source'] = $appSource }      # one application for every FPS value
$results['session_duration_s'] = [math]::Round(($end - $start).TotalSeconds, 1)    # wall clock, start to stop
if ($notes.Count) { $results['notes'] = ($notes -join '; ') }

$s | Add-Member -NotePropertyName status -NotePropertyValue $Status -Force       # set even if the session file left them out
$s | Add-Member -NotePropertyName end -NotePropertyValue $end.ToUniversalTime().ToString('o') -Force
if ($Status -eq 'interrupted' -and $boot -and $boot -gt $start -and $boot -lt $end) {
    $s | Add-Member -NotePropertyName restartedAt -NotePropertyValue $boot.ToUniversalTime().ToString('o') -Force     # the span ends here
}
$s | Add-Member -NotePropertyName results -NotePropertyValue $results -Force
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
if (-not $exact) { Write-Host 'FPS values are sampled by HWiNFO (approximate). For exact values, set up frame capture: .\install.ps1 -Upgrade -FrameCapture' -ForegroundColor DarkGray }
if ($results.Contains('coverage_pct') -and $results['coverage_pct'] -lt 90) { Write-Warning "Telemetry covered only $($results['coverage_pct'])% of the session (largest gap $($results['largest_gap_s']) s): results may be incomplete." }
if ($notes.Count) { $notes | ForEach-Object { Write-Host "Note: $_" -ForegroundColor Yellow } }
