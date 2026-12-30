<#
.SYNOPSIS
Starts a named benchmark session: marks the start on the dashboards, records the PC's
configuration, and optionally captures every frame with PresentMon for exact FPS statistics.

.DESCRIPTION
Run the same benchmark (a game's built-in benchmark, or a fixed route) before and after a change,
then compare the sessions with Compare-Benchmark.ps1.

- Without frame capture, FPS comes from the PC's sensors (sampled, approximate): HWiNFO's PresentMon sensor, or with
  LibreHardwareMonitor the PresentMon the collector runs.
- Exact values: with frame capture installed (install.ps1 -FrameCapture), every frame is captured by the
  installed Intel PresentMon console app; -PresentMonPath names another copy (Intel's signed PresentMon
  2.x console app, https://github.com/GameTechDev/PresentMon/releases); -NoCapture skips it. Every process is
  captured, except desktop apps, browsers and launchers (unless -Game names one). The game is the one -Game names, or
  the application with the most frames: without -Game, a test that opens its own program later, as 3DMark's do, is
  found by itself. When the named program is only what started the test, the test is measured, and the results
  say so. After the run, Stop-Benchmark.ps1 -App <name> measures another recorded program. Capturing needs administrator rights (the tray
  runs benchmarks elevated).
- The program runs from, and the capture is written to, an admin-only folder of this session:
  %ProgramData%\wintelefluxana\captures\<session id> (the newest 10 are kept). Capture stops after
  -DurationSeconds, or after -MaxCaptureMinutes (default 120); it needs 1 GB plus 25 MB a minute free, and
  ends early when its CSV passes -MaxCaptureMB (default 4096) or free space drops below 1 GB. A watcher next to it
  enforces that, and Windows ends the capture if the watcher ends. When the capture or its watcher cannot start,
  the session goes on without exact FPS and says why.
- With -DurationSeconds the session stops by itself; otherwise run Stop-Benchmark.ps1.

Sessions are stored in %LOCALAPPDATA%\wintelefluxana\benchmarks, or, with administrator rights, in
%ProgramData%\wintelefluxana\users\<SID of the account>\benchmarks, which only administrators can change and the
account can read, as the tray's are. They are written to InfluxDB too (measurement wtf_benchmark:
purple markers on the dashboards, and the Benchmark comparison dashboard).

.EXAMPLE
.\scripts\Start-Benchmark.ps1 -Name 'Cyberpunk built-in, RT Overdrive' -Game Cyberpunk2077 -DurationSeconds 70
.\scripts\Start-Benchmark.ps1 -Name 'Starfield New Atlantis walk' -Notes 'after driver 621.47'
.\scripts\Start-Benchmark.ps1 -Name 'CP2077' -Game Cyberpunk2077 -PresentMonPath C:\Tools\PresentMon.exe -DurationSeconds 70
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateLength(1, 100)][string]$Name,
    [string]$Notes = '',
    [string]$Game,                          # process name (with or without .exe), or its window's title; leave it out to detect the game
    [string]$PresentMonPath,                # default: the copy installed with -FrameCapture, if any
    [switch]$NoCapture,                     # no frame capture even if one is installed
    [ValidateRange(1, 720)][int]$MaxCaptureMinutes = 120,   # frame capture of a session without -DurationSeconds stops after this
    [ValidateRange(10, 102400)][int]$MaxCaptureMB = 4096,   # ... or when its CSV passes this size, or free space drops below 1 GB
    [ValidateRange(5, 7200)][int]$DurationSeconds,
    [ValidateRange(0, 600)][int]$DelaySeconds = 0,   # time to switch to the game before the session starts
    [ValidateRange(-1, 15)][int]$Gpu = -1,             # GPU index for the telemetry summary (default: the busiest, flagged if ambiguous)
    [ValidateRange(0.1, 600)][double]$HwinfoIntervalSec, # 1.x: HWiNFO polling interval (default: from the install, else 1 s)
    [ValidateRange(0.1, 3600)][double]$SensorIntervalSec, # 2.0: how often the PC's sensors are collected (default: -Interval of the install, else 10 s)
    [switch]$NoInflux,                      # local session only
    [string]$InfluxUrl, [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto', [string]$Database, [string]$Organization,
    [string]$Username, [securestring]$Password, [securestring]$Token
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Benchmark.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'ConfigSnapshot.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FrameCapture.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force              # Resolve-TrayBenchmarkGame

# Said now, not after the run: InfluxDB cannot store such a name (its tag).
$why = Get-LineProtocolNameProblem $Name
if ($why) { throw "The benchmark's name cannot be used: $why. Choose another one." }
$dataRoot = Get-BenchmarkDataRoot; $manifestPath = Get-WtfManifestPath -DataRoot $dataRoot
$elevated = Test-WtfElevated
$root = Initialize-BenchmarkStore          # with administrator rights: checked, or nothing starts
$running = @(Get-BenchmarkSession -Active -Root $root)
if ($running.Count) { throw "Session '$($running[0].id)' is still running. Stop it first: .\scripts\Stop-Benchmark.ps1" }
$other = @(Get-BenchmarkSession -Active -Root @(Get-BenchmarkReadRoot))[0]
if ($other -and -not $elevated) { throw "Session '$($other.id)', started with administrator rights, is still running. Stop it first, from the tray or an elevated PowerShell: .\scripts\Stop-Benchmark.ps1" }
# Any program of the account can write that file: said, but it does not decide whether this one may start.
elseif ($other) { Write-Warning "Another session, '$($other.id)', is still marked as running. If it was started without administrator rights, stop it from a PowerShell without them: .\scripts\Stop-Benchmark.ps1" }
# ---- frame capture: which program (each check here is repeated on the session's own copy before it runs)
$captureProblem = $null                     # why this session has no exact FPS although it was to have them
if ($NoCapture) { $PresentMonPath = $null }
elseif ($PresentMonPath) {
    if (-not (Test-Path -LiteralPath $PresentMonPath -PathType Leaf)) { throw "PresentMon not found: $PresentMonPath" }
    if (-not (Test-PresentMonConsole -Path $PresentMonPath)) { throw "$PresentMonPath is not Intel's signed PresentMon console app (PresentMon-<version>-x64.exe or PresentMon.exe, with Intel's valid signature)." }
} elseif ($elevated) {
    # The copy installed with -FrameCapture, from the manifest (admin-only, like the folder it names).
    try {
        $mf = Read-WtfManifest -Path $manifestPath
        $rec = if ($mf -and $mf.settings.PSObject.Properties['frameCapture']) { $mf.settings.frameCapture } else { $null }
        if ($rec) {
            $want = Join-Path (Get-FrameCaptureDirectory -InstallRoot $mf.paths.installRoot) 'PresentMon.exe'
            $why = Get-TrustedPresentMonProblem -Path $want
            if (-not $why) { $PresentMonPath = $want }
            else { $captureProblem = "frame capture is set up, but not usable ($why); repair: .\install.ps1 -Repair" }
        }
    } catch { $captureProblem = "the install manifest could not be read ($($_.Exception.Message))" }
}
if ($PresentMonPath -and -not $elevated) {
    $captureProblem = 'frame capture needs administrator rights: run from an elevated PowerShell (the tray does)'
    $PresentMonPath = $null
}
$captureSeconds = if ($DurationSeconds) { $DurationSeconds } else { $MaxCaptureMinutes * 60 }
if ($PresentMonPath) {
    $why = Get-CaptureFreeSpaceProblem -Path ([Environment]::GetFolderPath('CommonApplicationData')) -Seconds $captureSeconds
    if ($why) { $captureProblem = $why; $PresentMonPath = $null }
}
if ($captureProblem) { Write-Warning "No frame capture: $captureProblem. This session has no exact FPS." }
$conn = $null
if (-not $NoInflux) {
    $conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token -DataRoot $dataRoot
}
if ($DelaySeconds) { Write-Host "Starting in $DelaySeconds s: switch to the game now."; Start-Sleep -Seconds $DelaySeconds }
if ($Game) {
    $found = Resolve-TrayBenchmarkGame -Game $Game
    if ($found) { if ($found -ne ($Game -replace '\.exe$', '')) { Write-Host "'$Game' is running as $found." }; $Game = $found }
    elseif ($PresentMonPath) { Write-Host "No program named '$Game' is running yet: if it does not draw, the program that draws the most frames is measured." }
    else { Write-Warning "No program named '$Game' is running: this session has FPS only if it starts now. -Game is the program's name (Task Manager > Details), often not the game's title." }
}

# The polling interval decides how many samples a fully covered session has.
$intervalSource = 'parameter'
if (-not $HwinfoIntervalSec) {
    $HwinfoIntervalSec = 1; $intervalSource = 'assumed (pass -HwinfoIntervalSec if HWiNFO does not poll every second)'
    try { $mf = Read-WtfManifest -Path $manifestPath; if ($mf -and $mf.settings.hwinfoInterval) { $HwinfoIntervalSec = ConvertTo-IntervalSeconds $mf.settings.hwinfoInterval; $intervalSource = 'install manifest' } }
    catch { Write-Verbose "Install manifest not readable (run elevated to use it): $_" }
}

# 2.0: the collector writes one sample per Telegraf interval, so that is the interval of its data.
if (-not $SensorIntervalSec) {
    $SensorIntervalSec = 10
    try { $mf = Read-WtfManifest -Path $manifestPath; if ($mf -and $mf.settings.PSObject.Properties['sensorSource'] -and $mf.settings.sensorSource -and $mf.settings.interval) { $SensorIntervalSec = ConvertTo-IntervalSeconds $mf.settings.interval } }
    catch { Write-Verbose "Install manifest not readable (run elevated to use it): $_" }
}

$start = Get-Date
$id = New-BenchmarkSessionId -Name $Name -Start $start
$session = [ordered]@{
    schemaVersion = 3; id = $id; name = $Name; notes = $Notes; host = $env:COMPUTERNAME
    game = $(if ($Game) { $Game -replace '\.exe$', '' } else { $null }); status = 'running'
    start = $start.ToUniversalTime().ToString('o'); end = $null
    capture = $null; captureProblem = $captureProblem; config = (Get-ConfigSnapshot); results = $null; influx = [bool]$conn; synced = $false; startSent = $false
    gpu = $Gpu; hwinfoIntervalSec = $HwinfoIntervalSec; hwinfoIntervalSource = $intervalSource; sensorIntervalSec = $SensorIntervalSec
}
# The session first: whatever happens after this, Stop-Benchmark.ps1 finds it, and its capture by its id.
$null = Save-BenchmarkSession -Session $session -Root $root
$from = Get-Date                            # the length counts from here: from the start of the capture, if there is one
if ($PresentMonPath) {
    $rec = $null
    try {
        $rec = Start-BenchmarkCapture -Id $id -SourcePath $PresentMonPath -Game $session.game -Exclude @(Get-DefaultPresentMonExclude) -Seconds $captureSeconds -MaxMB $MaxCaptureMB
        $session.capture = $rec                                         # a copy for reading only: the record in the capture's folder counts
        $null = Save-BenchmarkSession -Session $session -Root $root
        $from = ConvertTo-LocalTime $rec.startUtc
    } catch {
        $captureProblem = "frame capture did not start: $($_.Exception.Message)"
        # Started, but the session could not say so: ended again, so that nothing runs that no session knows of.
        if ($rec) { $null = Stop-BenchmarkCaptureProcess -Capture (Get-BenchmarkCapture -Id $id) -Record ([pscustomobject]$rec) }
        Write-Warning "$captureProblem. The session goes on without exact FPS."
        $session.capture = $null; $session.captureProblem = $captureProblem
        $null = Save-BenchmarkSession -Session $session -Root $root
    }
}
if ($conn) {
    # A marker only: without it the session goes on, and Stop-Benchmark.ps1 sends it with the result.
    try {
        Write-WtfPoint -Connection $conn -Lines (ConvertTo-BenchmarkStartLine -Session ([pscustomobject]$session))
        $session.startSent = $true
        $null = Save-BenchmarkSession -Session $session -Root $root
    } catch { Write-Warning "InfluxDB did not take the start of the session ($($_.Exception.Message)). The session goes on; its start is sent with the result." }
}
Write-Host "Benchmark session $id started$(if ($session.capture) { ', capturing frames with PresentMon' })."
if ($DurationSeconds) {
    while (($left = $DurationSeconds - ((Get-Date) - $from).TotalSeconds) -gt 0) {
        Write-Progress -Activity "Benchmark: $Name" -Status "$([math]::Ceiling($left)) s left" -PercentComplete ([math]::Max(0, [math]::Min(100, 100 * (1 - $left / $DurationSeconds))))
        Start-Sleep -Milliseconds ([int][math]::Max(1, [math]::Min(1000, 1000 * $left)))
    }
    Write-Progress -Activity "Benchmark: $Name" -Completed
    & (Join-Path $PSScriptRoot 'Stop-Benchmark.ps1') -Id $id -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token -NoInflux:$NoInflux
} else {
    Write-Host 'Run .\scripts\Stop-Benchmark.ps1 when the run is over.'
}
