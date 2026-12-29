<#
.SYNOPSIS
Ends the running benchmark session, computes its results and stores them locally and in InfluxDB; or measures another
program a finished session recorded (-App).

.DESCRIPTION
Results:
- exact frame statistics from the PresentMon capture, if one was made (fps_avg, fps_1pct_low,
  fps_01pct_low, frame-time percentiles, stutters);
- a telemetry summary from InfluxDB, of the time the measured program was drawing when there is a capture (from its first
  to its last frame), else of the whole session, from 1.x and 2.0 data: sampled FPS (HWiNFO's
  PresentMon; a PC on LibreHardwareMonitor has none, and the notes say so), GPU/CPU temperatures, power, clocks,
  load and memory use;
- whether the data covered the whole session (samples vs expected).

One application is measured, for the exact and the sampled values alike: the session's -Game, unless it only started
the program that did the drawing (a launcher, as with 3DMark); or else the one with the most captured frames (desktop apps,
browsers and launchers left out), or else, with no capture, the one HWiNFO sampled most. Notes say when another
application had nearly as many frames.

-App <name> measures that program instead. With a finished session (-Id, or else the newest) its result is worked out again
from the capture, while that is kept, and replaces the stored one here and in InfluxDB. The programs to choose from are
listed after a session, and by Get-Benchmark.ps1 -Detail.

The capture is found from the session id alone (%ProgramData%\wintelefluxana\captures\<id>, admin-only):
this script runs elevated, and never runs a program or reads a file named in the session file, which
the user's account can change. A session file whose folder or file is a link is refused.

.EXAMPLE
.\scripts\Stop-Benchmark.ps1
.\scripts\Stop-Benchmark.ps1 -Id 20261208-2114 -Status aborted
.\scripts\Stop-Benchmark.ps1 -Id latest -App 3DMarkTimeSpy     # the wrong program was measured
#>
[CmdletBinding()]
param(
    [string]$Id,                         # default: the running session
    [ValidateSet('completed', 'aborted', 'interrupted')][string]$Status,   # default: completed, or interrupted if Windows restarted meanwhile
    [ValidateLength(0, 128)][string]$App,    # measure this recorded program (with or without .exe)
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

$App = $App.Trim() -replace '\.exe$', ''
$s = @(if ($Id) { Get-BenchmarkSession -Id $Id } else { Get-BenchmarkSession -Active })
if (-not $s.Count -and $App -and -not $Id) { $s = @(Get-BenchmarkSession -Id latest) }
if ($s.Count -ne 1) { throw $(if ($s.Count) { "'$Id' matches $($s.Count) sessions; give more of the id." } elseif ($Id) { "No session '$Id'." } else { 'No benchmark session is running.' }) }
$s = $s[0]
$influxArgs = @{ InfluxUrl = $InfluxUrl; InfluxVersion = $InfluxVersion; Database = $Database; Organization = $Organization; Username = $Username; Password = $Password; Token = $Token }
$connect = { Connect-WtfInflux @influxArgs }
$excludePattern = @(Get-DefaultPresentMonExclude) -join '|'

if ($Resync) {
    if ($s.status -eq 'running') { throw "Session $($s.id) is still running; stop it first." }
    if (-not $s.results) { throw "Session $($s.id) has no stored result to send." }
    Send-BenchmarkResult -Session $s -Connection (& $connect) -Replace      # it may have a result from before -App
    $s | Add-Member -NotePropertyName synced -NotePropertyValue $true -Force
    $null = Save-BenchmarkSession -Session $s
    Write-Host "Sent the stored result of $($s.id) to InfluxDB."; return
}
$again = $s.status -ne 'running'        # -App: another program of a finished session
if ($again -and -not $App) { throw "Session $($s.id) is already $($s.status)$(if ($s.PSObject.Properties['synced'] -and -not $s.synced) { ' (not in InfluxDB yet: use -Resync)' }). To measure another recorded program: -App <name>." }
if ($again -and $Status) { throw 'The status of a finished session does not change.' }
$end = if ($again) { ConvertTo-LocalTime $s.end } else { Get-Date }
$start = ConvertTo-LocalTime $s.start
$notes = New-Object System.Collections.Generic.List[string]

# ---- interrupted? (Windows restarted after the session started: the window has a hole)
$boot = if ($again) { $null } else { try { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime } catch { $null } }
if ($again) { $Status = $s.status }
if (-not $Status) { $Status = if ($boot -and $boot -gt $start) { 'interrupted' } else { 'completed' } }
if ($Status -eq 'interrupted' -and $boot -gt $start) { $notes.Add("Windows restarted at $boot during the session") }

# ---- stop the PresentMon capture (only the process this session started) and read it
$measured = $null
$game = if ($s.PSObject.Properties['game'] -and $s.game) { "$($s.game)" } else { '' }
# Whether there is a capture, and its process, game and clock, come from the record in the admin-only capture folder,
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
    $game = "$($capRec.game)"
    $max = if ($capRec.PSObject.Properties['maxSeconds']) { [double]$capRec.maxSeconds } else { 0 }
    if (-not $again) {
        $wasRunning = Stop-BenchmarkCaptureProcess -Capture $cap -Record $capRec      # only its own PresentMon, started when recorded
        $endedBy = if ($boot -and $boot -gt $start) { 'Windows restarted' } elseif (-not $wasRunning -and ($end - $start).TotalSeconds -lt $max - 10) { 'PresentMon stopped by itself' } else { '' }
    }
    $why = if (-not (Test-Path -LiteralPath $cap.Csv -PathType Leaf)) { "no capture at $($cap.Csv)" }
        else { Get-ProtectedFolderProblem -Path $cap.Directory }          # checked again after PresentMon stopped: the CSV is read elevated
    if ($why) { $capWhy = $why }
    else {
        if ($again) {
            # The result to replace is the one that was stored: its tags and times come from the capture's folder too.
            $endedBy = ''; $was = Read-BenchmarkCaptureEnd -Capture $cap
            if ($was) {
                foreach ($k in 'name', 'host', 'status', 'start', 'end') { $s | Add-Member -NotePropertyName $k -NotePropertyValue $was.$k -Force }
                if ($was.restartedAt) { $s | Add-Member -NotePropertyName restartedAt -NotePropertyValue $was.restartedAt -Force } else { $s.PSObject.Properties.Remove('restartedAt') }
                $Status = $s.status; $endedBy = "$($was.endedBy)"; $start = ConvertTo-LocalTime $s.start; $end = ConvertTo-LocalTime $s.end
            }
            if ($s.PSObject.Properties['restartedAt'] -and $s.restartedAt) { $notes.Add("Windows restarted at $(ConvertTo-LocalTime $s.restartedAt) during the session") }
        } else {
            $restarted = if ($Status -eq 'interrupted' -and $boot -and $boot -gt $start -and $boot -lt $end) { $boot }
            try { Save-BenchmarkCaptureEnd -Capture $cap -Session $s -Status $Status -Start $start -End $end -EndedBy $endedBy -RestartedAt $restarted }
            catch { Write-Warning "How this session ended was not noted next to its capture: $_" }       # the result matters more
        }
        $early = Read-BenchmarkCaptureStop -Capture $cap
        $m = @{ Path = $cap.Csv; Record = $capRec; Game = $game; ExcludePattern = $excludePattern; MaxFrameTimeMs = $MaxFrameTimeMs; Start = $start; End = $end
            StopReason = $(if ($early) { "$($early.reason)" } else { '' }); EndedBy = $(if ($early) { '' } else { $endedBy }) }
        if ($App) {
            # Of a session that ends now, a name that is not in the capture must not cost the result.
            try { $measured = Measure-BenchmarkCapture @m -App $App } catch { if ($again) { throw }; Write-Warning "$($_.Exception.Message) Measuring the likely one instead." }
        }
        if (-not $measured) { $measured = Measure-BenchmarkCapture @m }
        if (-not $measured.Exact) { Write-Warning 'The capture has fewer than 2 frames of a game: was the game running and in focus?' }
    }
}
if (-not $measured) {
    if ($capRec -or $capWhy -or $saysCapture) {
        $why = if ($capWhy) { $capWhy } else { 'no capture folder' }
        if ($again) { throw "Another program cannot be measured: $why. (The newest 10 captures are kept.)" }
        Write-Warning "Exact values unavailable: $why."; $notes.Add("no frame capture: $why")
    } elseif ($again) { throw "Session $($s.id) has no frame capture, so no other program to measure." }
    elseif ($s.PSObject.Properties['presentMon'] -and $s.presentMon) {
        # Made by an earlier version, which recorded a program path in the session file: never run or read from there.
        Write-Warning 'This session''s frame capture was started by an earlier version and is not used (exact values unavailable). If PresentMon is still running, end it in Task Manager.'
        $notes.Add('frame capture from an earlier version not used')
    }
    if ($App) { $game = $App }          # with no capture, whose samples count
}
# ---- telemetry summary, and everything together
$conn = if (-not $NoInflux -and $s.influx) { & $connect } else { $null }
$out = Get-BenchmarkResult -Session $s -Measured $measured -Connection $conn -Game $game -Gpu $Gpu -Start $start -End $end -ExcludePattern $excludePattern -Note $notes
$results = $out.Results
if ($again) {
    # The stored result has its telemetry: it is not given up for one without.
    if ($results.Contains('telemetry_failed')) { throw "InfluxDB did not answer every query ($($results['telemetry_failed'])): the result was not changed. Try again." }
    if (-not $conn -and $s.influx) { throw 'This session''s result has telemetry from InfluxDB: measure another program without -NoInflux.' }
}

$s | Add-Member -NotePropertyName status -NotePropertyValue $Status -Force       # set even if the session file left them out
$s | Add-Member -NotePropertyName end -NotePropertyValue $end.ToUniversalTime().ToString('o') -Force
if ($Status -eq 'interrupted' -and $boot -and $boot -gt $start -and $boot -lt $end) {
    $s | Add-Member -NotePropertyName restartedAt -NotePropertyValue $boot.ToUniversalTime().ToString('o') -Force     # the span ends here
}
$s | Add-Member -NotePropertyName results -NotePropertyValue $results -Force
$s | Add-Member -NotePropertyName window -NotePropertyValue $out.Window -Force          # what the telemetry covers; start and end stay the session's
$s | Add-Member -NotePropertyName candidates -NotePropertyValue @(if ($measured) { $measured.Candidates }) -Force      # for the tray to show, never an authority
$s | Add-Member -NotePropertyName synced -NotePropertyValue $false -Force
$null = Save-BenchmarkSession -Session $s          # the local record is authoritative: saved before InfluxDB

if ($conn) {
    try {
        Send-BenchmarkResult -Session $s -Connection $conn -Replace:$again
        $s.synced = $true; $null = Save-BenchmarkSession -Session $s
    } catch {
        Write-Warning "The result is saved locally but could not be written to InfluxDB ($($_.Exception.Message)). Send it later: .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -Resync"
    }
}
Write-Host ''
Write-Host "Benchmark $($s.id): $Status$(if ($results.Contains('app')) { ", measured $($results['app']).exe" })" -ForegroundColor Cyan
$label = @{ fps_avg = 'Average FPS (exact)'; fps_1pct_low = '1% low FPS (exact)'; fps_01pct_low = '0.1% low FPS (exact)'; frametime_p99_ms = '99th pct frame time (ms)'
            stutters = 'Stutters'; sampled_fps_avg = 'Average FPS (sampled by HWiNFO)'; sampled_fps_1pct_low = '1% low FPS (sampled)'; gpu_temp_max_c = 'GPU temp max (C)'
            gpu_hotspot_max_c = 'GPU hot spot max (C)'; gpu_power_avg_w = 'GPU power avg (W)'; gpu_clock_avg_mhz = 'GPU clock avg (MHz)'; cpu_temp_max_c = 'CPU temp max (C)'
            cpu_power_avg_w = 'CPU power avg (W)'; coverage_pct = 'Telemetry coverage (%)'; largest_gap_s = 'Largest telemetry gap (s)'
            session_duration_s = 'Session (s)'; telemetry_window_s = 'Telemetry covers (s)'; capture_duration_s = 'Frames captured (s)'; gpu_index = 'GPU'; sampled_fps_app = 'Sampled FPS from' }
$results.Keys | Where-Object { $label.ContainsKey($_) } | ForEach-Object { [pscustomobject]@{ Metric = $label[$_]; Value = $results[$_] } } | Format-Table -AutoSize | Out-Host
if (-not $results['exact']) {
    $about = if ($results.Contains('sampled_fps_note')) { $results['sampled_fps_note'] } else { 'FPS values are sampled by HWiNFO (approximate).' }
    Write-Host "$about For exact values, set up frame capture: .\install.ps1 -Upgrade -FrameCapture" -ForegroundColor DarkGray
}
if ($results.Contains('coverage_pct') -and $results['coverage_pct'] -lt 90) { Write-Warning "Telemetry covered only $($results['coverage_pct'])% of the $(if ($results['telemetry_window'] -eq 'drawing') { 'time it was drawing' } else { 'session' }) (largest gap $($results['largest_gap_s']) s): results may be incomplete." }
if ($results.Contains('notes')) { $results['notes'] -split '; ' | ForEach-Object { Write-Host "Note: $_" -ForegroundColor Yellow } }
$other = @($s.candidates | Where-Object { $_.app -ne $results['app'] })
if ($other.Count) {
    Write-Host "Also recorded: $(($other | ForEach-Object { "$($_.app) ($($_.frames) frames, $($_.fps) FPS)" }) -join ', '). To measure one of them instead:"
    Write-Host "  .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -App '$("$($other[0].app)" -replace "'", "''")'"
}
