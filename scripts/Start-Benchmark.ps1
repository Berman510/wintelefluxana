<#
.SYNOPSIS
Starts a named benchmark session: marks the start on the dashboards, records the PC's
configuration, and optionally captures every frame with PresentMon for exact FPS statistics.

.DESCRIPTION
Run the same benchmark (a game's built-in benchmark, or a fixed route) before and after a change,
then compare the sessions with Compare-Benchmark.ps1.

- Without -PresentMonPath, FPS values come from HWiNFO's PresentMon sensor (sampled, approximate).
- With -PresentMonPath (Intel PresentMon 2.x console app, https://github.com/GameTechDev/PresentMon/releases)
  and -Game, every frame of that game is captured to a CSV and exact percentiles are computed.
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
    [string]$PresentMonPath,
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

$running = @(Get-BenchmarkSession -Active)
if ($running.Count) { throw "Session '$($running[0].id)' is still running. Stop it first: .\scripts\Stop-Benchmark.ps1" }
if ($PresentMonPath) {
    if (-not $Game) { throw '-PresentMonPath needs -Game (the process to capture).' }
    if (-not (Test-Path -LiteralPath $PresentMonPath)) { throw "PresentMon not found: $PresentMonPath" }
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
    $pmArgs = @('--process_name', "$($session.game).exe", '--output_file', $csv, '--session_name', "wtf_$($id -replace '-', '_')", '--stop_existing_session', '--no_console_stats')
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
