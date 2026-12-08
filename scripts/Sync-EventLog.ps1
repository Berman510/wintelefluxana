<#
.SYNOPSIS
Sends the Windows events that were logged while Telegraf was not running: at boot before the
service started (Kernel-Power 41, EventLog 6008...), or while the service was stopped.

.DESCRIPTION
Telegraf's win_eventlog input subscribes to new events only, and remembers nothing across
restarts. The Telegraf service runs this script every few minutes (inputs.exec): it prints, as
line protocol, the collected events (same selection as the live input) that are newer than the
last record it handled and that were created before the current Telegraf process started. The
points have the same tags and timestamp as the live input's, so an event both saw is written once.

The state (last record id per log) is kept in -StatePath. The first run only records it.
If a log was cleared, everything still in it that predates the agent is a candidate.

.EXAMPLE
.\Sync-EventLog.ps1 -StatePath C:\ProgramData\wintelefluxana\telegraf\eventlog-state.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$StatePath,
    [datetime]$AgentStart,                    # default: start time of the parent (telegraf) process, else now
    [ValidateRange(1, 100000)][int]$MaxEvents = 2000   # per run and log; the rest follows on the next run
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'EventLog.psm1') -Force

if (-not $PSBoundParameters.ContainsKey('AgentStart')) {
    $AgentStart = Get-Date
    try {
        $parent = (Get-CimInstance Win32_Process -Filter "ProcessId = $PID" -ErrorAction Stop).ParentProcessId
        $pp = Get-Process -Id $parent -ErrorAction Stop
        if ($pp.ProcessName -eq 'telegraf') { $AgentStart = $pp.StartTime }
    } catch { Write-Verbose "Parent process not readable: $_" }
}
# The live subscription starts within moments of the agent; overlap is harmless (same point).
$until = $AgentStart.AddSeconds(30)

$state = @{}
if (Test-Path -LiteralPath $StatePath) {
    try { $j = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json; foreach ($p in $j.lastRecordId.PSObject.Properties) { $state[$p.Name] = [int64]$p.Value } }
    catch { Write-Verbose "State file unreadable, starting a new baseline: $_" }
}

$newState = @{}
foreach ($ch in (Get-EventLogChannel)) {
    $newest = try { [int64](Get-WinEvent -LogName $ch -MaxEvents 1 -ErrorAction Stop).RecordId } catch { $null }
    if ($null -eq $newest) { if ($state.ContainsKey($ch)) { $newState[$ch] = $state[$ch] }; continue }   # empty or unreadable log
    $range = Get-BackfillRange -Last $(if ($state.ContainsKey($ch)) { $state[$ch] } else { $null }) -Newest $newest
    $newState[$ch] = $newest
    if ($range.Mode -eq 'baseline') { continue }
    $xml = Get-EventLogQueryXml -AfterRecordId @{ $ch = $range.After } -Channel $ch
    $events = @(try { Get-WinEvent -FilterXml $xml -Oldest -MaxEvents $MaxEvents -ErrorAction Stop } catch [Exception] {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { Write-Verbose "Reading $ch failed: $_"; $newState[$ch] = $range.After }
        })
    if ($events.Count -ge $MaxEvents) { $newState[$ch] = [int64]$events[-1].RecordId }    # continue from here next run
    foreach ($e in $events) {
        if ($e.TimeCreated -gt $until) { continue }
        ConvertTo-EventLogLine -Source $e.ProviderName -EventId $e.Id -Level ([int]$e.Level) -Channel $ch -TimeCreated $e.TimeCreated -Message $e.Message
    }
}

# Saved after printing: a crash in between re-sends (harmless), it never skips.
$tmp = "$StatePath.tmp"
$body = [ordered]@{ lastRecordId = $newState; updated = (Get-Date).ToUniversalTime().ToString('o') } | ConvertTo-Json
[IO.File]::WriteAllText($tmp, $body, (New-Object Text.UTF8Encoding $false))
# (No backup file: [NullString]::Value, because $null would arrive as "" and be rejected.)
if (Test-Path -LiteralPath $StatePath) { [IO.File]::Replace($tmp, $StatePath, [NullString]::Value) } else { [IO.File]::Move($tmp, $StatePath) }
