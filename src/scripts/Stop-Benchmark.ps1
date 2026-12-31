<#
.SYNOPSIS
Ends the running benchmark session, computes its results and stores them locally and in InfluxDB; or measures another
program a finished session recorded (-App).

.DESCRIPTION
Results:
- exact frame statistics from the PresentMon capture, if one was made (fps_avg, fps_1pct_low,
  fps_01pct_low, frame-time percentiles, stutters);
- a telemetry summary from InfluxDB, of the time the measured program was drawing when there is a capture (from its first
  to its last frame), else of the whole session, from 1.x and 2.0 data: sampled FPS (from the
  PC's sensors; the notes say when they gave none), GPU/CPU temperatures, power, clocks,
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
this script never runs a program or reads a file named in the session file. A session file whose folder
or file is a link, or that does not say what a session does (id, times, state, results), is refused.

With administrator rights it works on the sessions started with them (the tray's too), which only
administrators can change; without them, on those in your profile. A session from your profile that needs administrator
rights (one of version 2.0.0 or earlier: still running, with captured frames, or not in InfluxDB yet) is
taken over with -ImportFromProfile, once: check that it is yours, because any program of your account could have
written it. The file in the profile stays as it is.

.EXAMPLE
.\scripts\Stop-Benchmark.ps1
.\scripts\Stop-Benchmark.ps1 -Id 20261208-2114 -Status aborted
.\scripts\Stop-Benchmark.ps1 -Id latest -App 3DMarkTimeSpy     # the wrong program was measured
.\scripts\Stop-Benchmark.ps1 -Id 20261208-2114 -ImportFromProfile -Resync   # a result of version 2.0.0
#>
[CmdletBinding()]
param(
    [string]$Id,                         # default: the running session
    [ValidateSet('completed', 'aborted', 'interrupted')][string]$Status,   # default: completed, or interrupted if Windows restarted meanwhile
    [ValidateLength(0, 128)][string]$App,    # measure this recorded program (with or without .exe)
    [int]$Gpu = -2,                      # override the GPU chosen at start (-1 = busiest)
    [double]$MaxFrameTimeMs = 10000,     # frames longer than this are excluded from FPS statistics (and counted); 0 = keep all
    [switch]$Resync,                     # re-send the stored result of a stopped session to InfluxDB (after a failed write)
    [switch]$ImportFromProfile,          # elevated: first take the session over from this account's profile (see above)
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
$elevated = Test-WtfElevated
$root = Initialize-BenchmarkStore          # with administrator rights: checked, or nothing is read or written
if ($ImportFromProfile) {
    if (-not $elevated) { throw '-ImportFromProfile is for an elevated PowerShell; without administrator rights the sessions in your profile are used anyway.' }
    $Id = Import-BenchmarkSession -Id $Id -Root $root
    Write-Host "Took the session $Id over from the profile."
}
$s = @(if ($Id) { Get-BenchmarkSession -Id $Id -Root $root } else { Get-BenchmarkSession -Active -Root $root })
if (-not $s.Count -and $App -and -not $Id) { $s = @(Get-BenchmarkSession -Id latest -Root $root) }
if ($s.Count -ne 1) {
    if ($s.Count) { throw "'$Id' matches $($s.Count) sessions; give more of the id." }
    # Not here, but where this process does not write: say how to reach it.
    $there = @(if ($Id) { Get-BenchmarkSession -Id $Id -Root @(Get-BenchmarkReadRoot) } else { Get-BenchmarkSession -Active -Root @(Get-BenchmarkReadRoot) })[0]
    $hint = if (-not $there) { '' } elseif ($elevated) { " $($there.id) is in your profile: use a PowerShell without administrator rights, or take it over with -ImportFromProfile (see the help)." }
        else { " $($there.id) was started with administrator rights: use the tray or an elevated PowerShell." }
    throw "$(if ($Id) { "No session '$Id'$(if ($hint) { ' that can be changed here' })." } else { "No benchmark session is running$(if ($hint) { ' that can be stopped here' })." })$hint"
}
$s = $s[0]
$why = Get-BenchmarkSessionProblem -Session $s
if ($why) { throw "The session file of $($s.id) cannot be used: $why." }
$set = { param($k, $v) $s | Add-Member -NotePropertyName $k -NotePropertyValue $v -Force }
$influxArgs = @{ DataRoot = (Get-BenchmarkDataRoot); InfluxUrl = $InfluxUrl; InfluxVersion = $InfluxVersion; Database = $Database; Organization = $Organization; Username = $Username; Password = $Password; Token = $Token }
$connect = { Connect-WtfInflux @influxArgs }
$excludePattern = @(Get-DefaultPresentMonExclude) -join '|'

if ($Resync) {
    if ($s.status -eq 'running') { throw "Session $($s.id) is still running; stop it first." }
    if (-not $s.results) { throw "Session $($s.id) has no stored result to send." }
    & $set 'host' (Resolve-WtfHostName $s.host)          # the dashboards filter by Telegraf's spelling of this PC's name
    Send-BenchmarkResult -Session $s -Connection (& $connect) -Replace      # it may have a result from before -App
    & $set 'synced' $true; & $set 'startSent' $true
    $null = Save-BenchmarkSession -Session $s -Root $root
    Write-Host "Sent the stored result of $($s.id) to InfluxDB."; return
}
$again = $s.status -ne 'running'        # -App: another program of a finished session
if ($again -and -not $App) { throw "Session $($s.id) is already $($s.status)$(if ($s.PSObject.Properties['synced'] -and -not $s.synced) { ' (not in InfluxDB yet: use -Resync)' }). To measure another recorded program: -App <name>." }
if ($again -and $Status) { throw 'The status of a finished session does not change.' }
$start = ConvertTo-LocalTime $s.start
$notes = New-Object System.Collections.Generic.List[string]
$cap = Get-BenchmarkCapture -Id $s.id
$saysCapture = $s.PSObject.Properties['capture'] -and $s.capture
if (($saysCapture -or (Test-Path -LiteralPath $cap.Directory)) -and -not $elevated) {
    throw "Session $($s.id) captured frames: stop it from an elevated PowerShell (the tray does), or its capture cannot be read."
}
# The session ends now, or when a stop that did not get to the end was asked for. Saved before anything is stopped, so
# that trying again does not make it longer.
$retry = $false
if ($again) { $end = ConvertTo-LocalTime $s.end }
else {
    $end = Get-Date
    if ($s.PSObject.Properties['stopRequestedAt'] -and $s.stopRequestedAt) {
        $asked = ConvertTo-LocalTime $s.stopRequestedAt
        if ($asked -ge $start -and $asked -le $end) { $end = $asked; $retry = $true }
    }
    if (-not $retry) { & $set 'stopRequestedAt' $end.ToUniversalTime().ToString('o'); $null = Save-BenchmarkSession -Session $s -Root $root }
}

# ---- interrupted? (Windows restarted between the start and the end of the session: the window has a hole)
$boot = if ($again) { $null } else { try { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime } catch { $null } }
if ($boot -and ($boot -le $start -or $boot -ge $end)) { $boot = $null }
if ($again) { $Status = $s.status }
if (-not $Status) { $Status = if ($boot) { 'interrupted' } else { 'completed' } }
if ($Status -eq 'interrupted' -and $boot) { $notes.Add("Windows restarted at $boot during the session") }

# ---- stop the PresentMon capture (only the process this session started) and read it
$measured = $null
$game = if ($s.PSObject.Properties['game'] -and $s.game) { "$($s.game)" } else { '' }
# Whether there is a capture, and its process, game and clock, come from the record in the admin-only capture folder,
# never from the session file (it only says one was made, to explain a missing one).
$capRec = $null; $capWhy = $null
if (Test-Path -LiteralPath $cap.Directory) {
    $capRec = Read-BenchmarkCaptureRecord -Capture $cap -Problem ([ref]$capWhy)
    if ($capRec -and "$($capRec.id)" -cne $s.id) { $capWhy = 'the capture record is for another session'; $capRec = $null }
}
if ($capRec) {
    $game = "$($capRec.game)"
    $max = [double]$capRec.maxSeconds
    if (-not $again) {
        # Only its own PresentMon, started when recorded. Throws when that goes on: the session then stays open, to try again.
        $wasRunning = Stop-BenchmarkCaptureProcess -Capture $cap -Record $capRec
        if (-not $wasRunning -and -not $boot) { $null = Stop-CaptureTrace -Capture $cap }      # it may have been ended without closing its trace session
        $before = if ($retry) { Read-BenchmarkCaptureEnd -Capture $cap }
        $endedBy = if ($before) { "$($before.endedBy)" } elseif ($boot) { 'Windows restarted' }
            elseif (-not $wasRunning -and -not $retry -and ($end - $start).TotalSeconds -lt $max - 10) { 'PresentMon stopped by itself' } else { '' }
        if ($saysCapture -and $s.capture -is [Management.Automation.PSCustomObject]) { $s.capture | Add-Member -NotePropertyName state -NotePropertyValue 'ended' -Force }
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
            $restarted = if ($Status -eq 'interrupted' -and $boot) { $boot }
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
        if (-not $measured) {
            # A capture that cannot be read (empty, cut off) costs the exact values, not the session.
            try { $measured = Measure-BenchmarkCapture @m } catch { if ($again) { throw }; $capWhy = "the capture could not be read ($($_.Exception.Message.TrimEnd('.')))$(if ($early) { ", and ended early: $($early.reason)" })" }
        }
        if ($measured -and -not $measured.Exact) { Write-Warning 'The capture has fewer than 2 frames of a game: was the game running and in focus?' }
    }
}
if (-not $measured) {
    $problem = if ($s.PSObject.Properties['captureProblem'] -and $s.captureProblem) { "$($s.captureProblem)" }
    if ($problem -and -not $again) { Write-Warning "Exact values unavailable: $problem."; $notes.Add("no exact FPS: $problem") }      # said at the start too
    elseif ($capRec -or $capWhy -or $saysCapture) {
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
# A session of this PC stored under the Windows machine name (up to 2.1.1) is queried, and sent, under the host tag.
& $set 'host' (Resolve-WtfHostName $s.host)

# ---- telemetry summary, and everything together
$conn = $null
if (-not $NoInflux -and $s.influx) {
    try { $conn = & $connect } catch {
        if ($again) { throw }
        # A cancelled session needs no telemetry. Any other one waits for it: its end is saved, so nothing is lost.
        if ($Status -ne 'aborted') { throw "InfluxDB cannot be reached for the telemetry of the session: $($_.Exception.Message) The session stays open, and its end is kept: stop it again later, or now with -NoInflux (without telemetry)." }
        Write-Warning "InfluxDB cannot be reached ($($_.Exception.Message)): the cancelled session has no telemetry. Send it later: .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -Resync"
    }
}
$out = Get-BenchmarkResult -Session $s -Measured $measured -Connection $conn -Game $game -Gpu $Gpu -Start $start -End $end -ExcludePattern $excludePattern -Note $notes
$results = $out.Results
if ($again) {
    # The stored result has its telemetry: it is not given up for one without.
    if ($results.Contains('telemetry_failed')) { throw "InfluxDB did not answer every query ($($results['telemetry_failed'])): the result was not changed. Try again." }
    if (-not $conn -and $s.influx) { throw 'This session''s result has telemetry from InfluxDB: measure another program without -NoInflux.' }
}

& $set 'status' $Status                  # set even if the session file left them out
& $set 'end' $end.ToUniversalTime().ToString('o')
if ($Status -eq 'interrupted' -and $boot) { & $set 'restartedAt' $boot.ToUniversalTime().ToString('o') }     # the span ends here
& $set 'results' $results
& $set 'window' $out.Window                                           # what the telemetry covers; start and end stay the session's
& $set 'candidates' @(if ($measured) { $measured.Candidates })        # for the tray to show, never an authority
& $set 'synced' $false
$null = Save-BenchmarkSession -Session $s -Root $root                 # the local record is authoritative: saved before InfluxDB

if ($conn) {
    try {
        Send-BenchmarkResult -Session $s -Connection $conn -Replace:$again
        & $set 'synced' $true; & $set 'startSent' $true; $null = Save-BenchmarkSession -Session $s -Root $root
    } catch {
        Write-Warning "The result is saved locally but could not be written to InfluxDB ($($_.Exception.Message)). Send it later: .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -Resync"
    }
}
Write-Host ''
Write-Host "Benchmark $($s.id): $Status$(if ($results.Contains('app')) { ", measured $($results['app']).exe" })" -ForegroundColor Cyan
$label = @{ fps_avg = 'Average FPS (exact)'; fps_1pct_low = '1% low FPS (exact)'; fps_01pct_low = '0.1% low FPS (exact)'; frametime_p99_ms = '99th pct frame time (ms)'
            stutters = 'Stutters'; sampled_fps_avg = 'Average FPS (sampled)'; sampled_fps_1pct_low = '1% low FPS (sampled)'; gpu_temp_max_c = 'GPU temp max (C)'
            gpu_hotspot_max_c = 'GPU hot spot max (C)'; gpu_power_avg_w = 'GPU power avg (W)'; gpu_clock_avg_mhz = 'GPU clock avg (MHz)'; cpu_temp_max_c = 'CPU temp max (C)'
            cpu_power_avg_w = 'CPU power avg (W)'; coverage_pct = 'Telemetry coverage (%)'; largest_gap_s = 'Largest telemetry gap (s)'
            session_duration_s = 'Session (s)'; telemetry_window_s = 'Telemetry covers (s)'; capture_duration_s = 'Frames captured (s)'; gpu_index = 'GPU'; sampled_fps_app = 'Sampled FPS from' }
$results.Keys | Where-Object { $label.ContainsKey($_) } | ForEach-Object { [pscustomobject]@{ Metric = $label[$_]; Value = $results[$_] } } | Format-Table -AutoSize | Out-Host
if (-not $results['exact']) {
    $about = if ($results.Contains('sampled_fps_note')) { $results['sampled_fps_note'] } else { 'FPS values are sampled (approximate).' }
    Write-Host "$about For exact values, set up frame capture: .\install.ps1 -Upgrade -FrameCapture" -ForegroundColor DarkGray
}
if ($results.Contains('coverage_pct') -and $results['coverage_pct'] -lt 90) { Write-Warning "Telemetry covered only $($results['coverage_pct'])% of the $(if ($results['telemetry_window'] -eq 'drawing') { 'time it was drawing' } else { 'session' }) (largest gap $($results['largest_gap_s']) s): results may be incomplete." }
if ($results.Contains('notes')) { $results['notes'] -split '; ' | ForEach-Object { Write-Host "Note: $_" -ForegroundColor Yellow } }
$other = @($s.candidates | Where-Object { $_.app -ne $results['app'] })
if ($other.Count) {
    Write-Host "Also recorded: $(($other | ForEach-Object { "$($_.app) ($($_.frames) frames, $($_.fps) FPS)" }) -join ', '). To measure one of them instead:"
    Write-Host "  .\scripts\Stop-Benchmark.ps1 -Id $($s.id) -App '$("$($other[0].app)" -replace "'", "''")'"
}
