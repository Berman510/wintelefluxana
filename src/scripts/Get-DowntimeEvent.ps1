<#
.SYNOPSIS
Run by Telegraf (inputs.exec, as the service account): turns the time this PC was off or asleep into
dashboard spans. Prints one wtf_downtime point per span, as line protocol, once.

.DESCRIPTION
Each run records when it last ran ("last seen") and the Windows boot time in a small state file.
- Asleep or hibernated (including a Fast Startup shutdown, which hibernates the kernel): Windows logs
  the sleep and wake times (Power-Troubleshooter event 1); each one becomes a span, once.
- Off: when the boot time has changed since the last run, the span runs from the shutdown to the
  boot. A clean shutdown is logged (Kernel-General 13, EventLog 6006), so the span starts there. After
  a crash or power loss (Kernel-Power 41 or EventLog 6008 at the next boot) nothing was logged at the
  end, so the span starts when this script last ran: up to its interval (1 minute) early.
The point carries the start as its time and the end in time_end (milliseconds), which Grafana draws
as a region. The first run only records a baseline.

Self-contained (no module), because it runs from the Telegraf folder. Writes only its state file.

.EXAMPLE
Get-DowntimeEvent.ps1 -StatePath C:\ProgramData\wintelefluxana\telegraf\downtime-state.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StatePath,
    [Nullable[DateTime]]$BootTime,      # tests: instead of the real boot time
    [Nullable[DateTime]]$Now,           # tests: instead of the clock
    [object[]]$Events                   # tests: instead of the System log (TimeCreated, Id, ProviderName, Properties[].Value)
)
$ErrorActionPreference = 'Stop'
$inv = [Globalization.CultureInfo]::InvariantCulture
function ConvertTo-Utc([datetime]$t) { if ($t.Kind -eq [DateTimeKind]::Utc) { $t } else { $t.ToUniversalTime() } }
function Read-Utc($v) {
    if (-not "$v") { return $null }
    if ($v -is [datetime]) { return (ConvertTo-Utc $v) }
    [datetime]::Parse("$v", $inv, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
}
function Format-Span([timespan]$d) {
    if ($d.TotalHours -ge 2) { '{0:0.#} h' -f $d.TotalHours } elseif ($d.TotalMinutes -ge 1) { '{0:0} min' -f $d.TotalMinutes } else { '{0:0} s' -f $d.TotalSeconds }
}
$q = { param($v) '"' + ("$v".Replace('\', '\\').Replace('"', '\"')) + '"' }
function New-SpanLine([string]$Kind, [datetime]$Start, [datetime]$End, [string]$Title, [string]$Text) {
    $s = [DateTimeOffset]::new($Start, [TimeSpan]::Zero); $e = [DateTimeOffset]::new($End, [TimeSpan]::Zero)
    "wtf_downtime,kind=$Kind title=$(& $q $Title),text=$(& $q $Text),time_end=$($e.ToUnixTimeMilliseconds())i $($s.ToUnixTimeMilliseconds() * 1000000)"
}

$nowUtc = ConvertTo-Utc $(if ($Now) { [datetime]$Now } else { Get-Date })
$boot = ConvertTo-Utc $(if ($BootTime) { [datetime]$BootTime } else { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime })
$boot = $boot.AddTicks(-($boot.Ticks % [TimeSpan]::TicksPerSecond))     # whole seconds, so it compares between runs
$state = if ([IO.File]::Exists($StatePath)) { try { [IO.File]::ReadAllText($StatePath) | ConvertFrom-Json } catch { $null } }
$lines = New-Object System.Collections.Generic.List[string]
$lastWake = $null

if ($state -and $state.lastSeen) {
    $lastSeen = Read-Utc $state.lastSeen
    $lastWake = Read-Utc $state.lastWake
    $prevBoot = Read-Utc $state.boot
    if ($null -eq $Events) {
        $filter = @{ LogName = 'System'; Id = 1, 13, 41, 6006, 6008; StartTime = $lastSeen.AddMinutes(-5).ToLocalTime() }
        $Events = @(try { Get-WinEvent -FilterHashtable $filter -ErrorAction Stop } catch { if ($_.FullyQualifiedErrorId -notmatch 'NoMatchingEventsFound') { throw } })
    }
    $evTime = { param($e) ConvertTo-Utc ([datetime]$e.TimeCreated) }

    # Asleep or hibernated: one span per wake, newer than the last one sent.
    $wakes = foreach ($e in $Events) {
        if ($e.Id -ne 1 -or "$($e.ProviderName)" -ne 'Microsoft-Windows-Power-Troubleshooter') { continue }
        $sleep = try { ConvertTo-Utc ([datetime]$e.Properties[0].Value) } catch { continue }
        $wake = try { ConvertTo-Utc ([datetime]$e.Properties[1].Value) } catch { continue }
        if ($wake -le $sleep -or ($lastWake -and $wake -le $lastWake)) { continue }
        [pscustomobject]@{ Sleep = $sleep; Wake = $wake }
    }
    foreach ($w in @($wakes | Sort-Object Wake)) {
        $len = Format-Span ($w.Wake - $w.Sleep)
        $lines.Add((New-SpanLine 'sleep' $w.Sleep $w.Wake 'Asleep' "Asleep or hibernated for $len (no data is collected meanwhile)."))
        $lastWake = $w.Wake
    }

    # Off: Windows started again since the last run.
    if (-not $prevBoot -or [math]::Abs(($boot - $prevBoot).TotalSeconds) -gt 2) {
        $shutdown = @($Events | Where-Object {
                (($_.Id -eq 13 -and "$($_.ProviderName)" -eq 'Microsoft-Windows-Kernel-General') -or ($_.Id -eq 6006 -and "$($_.ProviderName)" -eq 'EventLog')) -and
                (& $evTime $_) -lt $boot } | Sort-Object { & $evTime $_ } | Select-Object -Last 1)
        $crash = @($Events | Where-Object {
                (($_.Id -eq 41 -and "$($_.ProviderName)" -eq 'Microsoft-Windows-Kernel-Power') -or ($_.Id -eq 6008 -and "$($_.ProviderName)" -eq 'EventLog')) -and
                (& $evTime $_) -ge $boot.AddSeconds(-5) }).Count -gt 0
        $start = $lastSeen
        if ($shutdown -and -not $crash) { $t = & $evTime $shutdown[0]; if ($t -gt $start) { $start = $t } }
        if ($start -lt $boot) {
            $len = Format-Span ($boot - $start)
            if ($crash) {
                $lines.Add((New-SpanLine 'crash' $start $boot 'Off (unexpected shutdown)' "Shut down unexpectedly (crash, power loss or forced off); off for about $len until Windows started again. Starts when the collector last ran."))
            } elseif ($shutdown) {
                $lines.Add((New-SpanLine 'shutdown' $start $boot 'Off' "Shut down for $len until Windows started again."))
            } else {
                $lines.Add((New-SpanLine 'off' $start $boot 'Off' "Off for about $len until Windows started again (no shutdown was logged). Starts when the collector last ran."))
            }
        }
    }
}

# Record before printing: each span is sent at most once, even if this run is cut short.
# Re-sending the same point would only overwrite it (same time and tags).
$new = [ordered]@{ boot = $boot.ToString('o'); lastSeen = $nowUtc.ToString('o'); lastWake = $(if ($lastWake) { $lastWake.ToString('o') } else { $null }) }
[IO.File]::WriteAllText($StatePath, ($new | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
foreach ($l in $lines) { [Console]::Out.WriteLine($l) }
