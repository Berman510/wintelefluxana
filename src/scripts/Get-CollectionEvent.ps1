<#
.SYNOPSIS
Run by Telegraf (inputs.exec, as the service account): turns a finished pause into a dashboard
marker. Prints a wtf_collection_pause point spanning the pause, once, as line protocol.

.DESCRIPTION
Set-Collection.ps1 records a pause in collection.json. While collection is paused this script does
not run (Telegraf is stopped); the first time it runs afterwards, Telegraf has been started again,
by Resume, a restart or an upgrade, so the pause ended when Telegraf started. The point carries the
pause start as its time and the end in time_end (milliseconds), which Grafana draws as a region.

Self-contained (no module), because it runs from the Telegraf folder. Writes only collection.json.

.EXAMPLE
Get-CollectionEvent.ps1 -StatePath C:\ProgramData\wintelefluxana\status\collection.json
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$StatePath, [Nullable[DateTime]]$CollectorStartedAt)
$ErrorActionPreference = 'Stop'
if (-not [IO.File]::Exists($StatePath)) { return }
$s = [IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
if ("$($s.state)" -ne 'paused') { return }
$since = [DateTimeOffset]::MinValue
if (-not [DateTimeOffset]::TryParse("$($s.pausedAt)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$since)) { return }

# When the collector started: Telegraf is this script's parent process.
if (-not $CollectorStartedAt) {
    $me = Get-CimInstance Win32_Process -Filter "ProcessId = $PID"
    $parent = Get-Process -Id $me.ParentProcessId -ErrorAction SilentlyContinue
    if (-not $parent) { return }
    $CollectorStartedAt = $parent.StartTime
}
$end = [DateTimeOffset]::new(([DateTime]$CollectorStartedAt).ToUniversalTime(), [TimeSpan]::Zero)
if ($end -le $since) { return }      # started before the pause: the pause has not ended (cannot happen while stopped)

$minutes = [math]::Round(($end - $since).TotalMinutes)
$span = if ($minutes -ge 120) { '{0:0.#} h' -f ($minutes / 60) } else { "$minutes min" }
$scope = if ("$($s.scope)" -eq 'local') { 'local' } else { 'remote' }
$what = if ($scope -eq 'local') { 'Telegraf, InfluxDB and Grafana' } else { 'Telegraf' }
$text = "Paused from the tray for $span ($what stopped$(if ($s.keepAfterRestart) { ', kept after a restart' }))."
$q = { param($v) '"' + ("$v".Replace('\', '\\').Replace('"', '\"')) + '"' }
$line = "wtf_collection_pause,scope=$scope title=$(& $q 'Collection paused'),text=$(& $q $text),time_end=$($end.ToUnixTimeMilliseconds())i $($since.ToUnixTimeMilliseconds() * 1000000)"

# Mark it ended before printing: at most one marker per pause, even if this run is cut short.
# Re-sending the same point would only overwrite it (same time and tags).
$s.state = 'running'
$s | Add-Member -NotePropertyName resumedAt -NotePropertyValue $end.UtcDateTime.ToString('o') -Force
[IO.File]::WriteAllText($StatePath, ($s | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
[Console]::Out.WriteLine($line)
