<#
.SYNOPSIS
Starts a named benchmark session: marks the start on the dashboards, records the PC's
configuration, and optionally captures every frame with PresentMon for exact FPS statistics.

.DESCRIPTION
Run the same benchmark (a game's built-in benchmark, or a fixed route) before and after a change,
then compare the sessions with Compare-Benchmark.ps1.

- FPS values always come from HWiNFO's PresentMon sensor (sampled, approximate).
- Exact values: with frame capture installed (install.ps1 -FrameCapture), every frame is captured by the
  installed Intel PresentMon console app; -PresentMonPath names another copy (PresentMon 2.x console app,
  https://github.com/GameTechDev/PresentMon/releases); -NoCapture skips it. With -Game only that game is
  captured; without it, every process, and the game is the application with the most frames. Capturing
  needs administrator rights (the tray runs benchmarks elevated).
- With -DurationSeconds the session stops by itself; otherwise run Stop-Benchmark.ps1.

Sessions are stored in %LOCALAPPDATA%\wintelefluxana\benchmarks and written to InfluxDB
(measurement wtf_benchmark: purple markers on the dashboards, and the Benchmark comparison dashboard).

.EXAMPLE
.\scripts\Start-Benchmark.ps1 -Name 'Cyberpunk built-in, RT Overdrive' -Game Cyberpunk2077 -DurationSeconds 70
.\scripts\Start-Benchmark.ps1 -Name 'Starfield New Atlantis walk' -Notes 'after driver 621.47'
.\scripts\Start-Benchmark.ps1 -Name 'CP2077' -Game Cyberpunk2077 -PresentMonPath C:\Tools\PresentMon.exe -DurationSeconds 70
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateLength(1, 100)][string]$Name,
    [string]$Notes = '',
    [string]$Game,                          # process name (with or without .exe)
    [string]$PresentMonPath,                # default: the copy installed with -FrameCapture, if any
    [switch]$NoCapture,                     # no frame capture even if one is installed
    [ValidateRange(5, 7200)][int]$DurationSeconds,
    [ValidateRange(0, 600)][int]$DelaySeconds = 0,   # time to switch to the game before the session starts
    [ValidateRange(-1, 15)][int]$Gpu = -1,             # GPU index for the telemetry summary (default: the busiest, flagged if ambiguous)
    [ValidateRange(0.1, 600)][double]$HwinfoIntervalSec, # HWiNFO polling interval (default: from the install, else 1 s)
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

$running = @(Get-BenchmarkSession -Active)
if ($running.Count) { throw "Session '$($running[0].id)' is still running. Stop it first: .\scripts\Stop-Benchmark.ps1" }
if ($NoCapture) { $PresentMonPath = $null }
elseif (-not $PresentMonPath) {
    # The copy installed with -FrameCapture (admin-only folder; the manifest is readable only elevated, as capturing needs).
    try {
        $mf = Read-WtfManifest
        if ($mf -and $mf.settings.PSObject.Properties['frameCapture'] -and $mf.settings.frameCapture) {
            if (Test-PresentMonConsole -Path $mf.settings.frameCapture) { $PresentMonPath = $mf.settings.frameCapture }
            else { Write-Warning "Frame capture is set up, but $($mf.settings.frameCapture) is missing or not Intel's signed PresentMon: FPS will be sampled only. Repair: .\install.ps1 -Repair" }
        }
    } catch { Write-Verbose "Install manifest not readable (run elevated for frame capture): $_" }
}
if ($PresentMonPath) {
    if (-not (Test-Path -LiteralPath $PresentMonPath)) { throw "PresentMon not found: $PresentMonPath" }
    if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Warning 'PresentMon needs administrator rights (or membership of Performance Log Users) to capture: run from an elevated PowerShell, or the exact values will be missing.'
    }
    $sig = Get-AuthenticodeSignature -LiteralPath $PresentMonPath
    if ($sig.Status -ne 'Valid') { Write-Warning "PresentMon at $PresentMonPath has no valid signature ($($sig.Status)). Official builds are signed by Intel." }
}
$conn = $null
if (-not $NoInflux) {
    $conn = Connect-WtfInflux -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token
}
if ($DelaySeconds) { Write-Host "Starting in $DelaySeconds s: switch to the game now."; Start-Sleep -Seconds $DelaySeconds }

# The polling interval decides how many samples a fully covered session has.
$intervalSource = 'parameter'
if (-not $HwinfoIntervalSec) {
    $HwinfoIntervalSec = 1; $intervalSource = 'assumed (pass -HwinfoIntervalSec if HWiNFO does not poll every second)'
    try { $mf = Read-WtfManifest; if ($mf -and $mf.settings.hwinfoInterval) { $HwinfoIntervalSec = ConvertTo-IntervalSeconds $mf.settings.hwinfoInterval; $intervalSource = 'install manifest' } }
    catch { Write-Verbose "Install manifest not readable (run elevated to use it): $_" }
}

$start = Get-Date
$id = New-BenchmarkSessionId -Name $Name -Start $start
$session = [ordered]@{
    schemaVersion = 2; id = $id; name = $Name; notes = $Notes; host = $env:COMPUTERNAME
    game = $(if ($Game) { $Game -replace '\.exe$', '' } else { $null }); status = 'running'
    start = $start.ToUniversalTime().ToString('o'); end = $null
    presentMon = $null; config = (Get-ConfigSnapshot); results = $null; influx = [bool]$conn; synced = $false
    gpu = $Gpu; hwinfoIntervalSec = $HwinfoIntervalSec; hwinfoIntervalSource = $intervalSource
}
$dir = Save-BenchmarkSession -Session $session
if ($PresentMonPath) {
    $csv = Join-Path $dir 'presentmon.csv'
    $pmArgs = @(if ($session.game) { '--process_name', "$($session.game).exe" }) + @('--output_file', $csv, '--session_name', "wtf_$($id -replace '-', '_')", '--stop_existing_session', '--no_console_stats')
    if ($DurationSeconds) { $pmArgs += @('--timed', "$DurationSeconds", '--terminate_after_timed') }
    $p = Start-Process -FilePath $PresentMonPath -ArgumentList $pmArgs -PassThru -WindowStyle Hidden
    # Path and start time identify this process later: Stop-Benchmark never kills a reused process id.
    $session.presentMon = [ordered]@{ path = [IO.Path]::GetFullPath($PresentMonPath); pid = $p.Id; startUtc = $p.StartTime.ToUniversalTime().ToString('o'); csv = $csv; sessionName = "wtf_$($id -replace '-', '_')" }
    $dir = Save-BenchmarkSession -Session $session
}
if ($conn) {
    $line = ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $env:COMPUTERNAME; benchmark = $Name; session = $id; status = 'started' }) `
        -Fields ([ordered]@{ text = "Benchmark started: $Name$(if ($Notes) { " ($Notes)" })" }) -Timestamp $start
    Write-WtfPoint -Connection $conn -Lines $line
}
Write-Host "Benchmark session $id started$(if ($PresentMonPath) { ', capturing frames with PresentMon' })."
if ($DurationSeconds) {
    for ($i = $DurationSeconds; $i -gt 0; $i--) { Write-Progress -Activity "Benchmark: $Name" -Status "$i s left" -PercentComplete (100 * ($DurationSeconds - $i) / $DurationSeconds); Start-Sleep -Seconds 1 }
    Write-Progress -Activity "Benchmark: $Name" -Completed
    & (Join-Path $PSScriptRoot 'Stop-Benchmark.ps1') -Id $id -InfluxUrl $InfluxUrl -InfluxVersion $InfluxVersion -Database $Database -Organization $Organization -Username $Username -Password $Password -Token $Token -NoInflux:$NoInflux
} else {
    Write-Host 'Run .\scripts\Stop-Benchmark.ps1 when the run is over.'
}
