# Windows event log selection, shared by the Telegraf win_eventlog input (New-TelegrafConfig.ps1)
# and the backfill of events logged while Telegraf was not running (Sync-EventLog.ps1), plus the
# line protocol for backfilled events. Self-contained: installed next to telegraf.exe and run by
# the service, so it imports nothing.
Set-StrictMode -Version 2

# What is collected. One definition, so the live input and the backfill can never disagree.
$script:Rules = @(
    @{ Channel = 'System'; Kind = 'Select'; Predicate = '(Level=1 or Level=2)' }
    @{ Channel = 'System'; Kind = 'Select'; Predicate = "Provider[@Name='nvlddmkm' or @Name='amdkmdag' or @Name='igfx' or @Name='igfxn' or @Name='Display' or @Name='Microsoft-Windows-WHEA-Logger' or @Name='Microsoft-Windows-Kernel-Power'] and (Level=1 or Level=2 or Level=3)" }
    @{ Channel = 'System'; Kind = 'Select'; Predicate = "Provider[@Name='Microsoft-Windows-Kernel-General'] and (EventID=12 or EventID=13)" }
    @{ Channel = 'System'; Kind = 'Select'; Predicate = "Provider[@Name='User32'] and EventID=1074" }
    @{ Channel = 'System'; Kind = 'Select'; Predicate = "Provider[@Name='EventLog'] and (EventID=6005 or EventID=6006 or EventID=6008)" }
    @{ Channel = 'System'; Kind = 'Suppress'; Predicate = "Provider[@Name='Microsoft-Windows-DistributedCOM']" }
    @{ Channel = 'Application'; Kind = 'Select'; Predicate = '(Level=1 or Level=2)' }
)

function Get-EventLogChannel { @($script:Rules | ForEach-Object { $_.Channel } | Select-Object -Unique) }

function Get-EventLogQueryXml {
    <#
    The QueryList for the collected events. -AfterRecordId @{ System = 123 } restricts each Select
    of that channel to newer records (EventRecordID is per log and only grows until the log is
    cleared); channels missing from the table are left out. -Channel limits the channels.
    #>
    param([hashtable]$AfterRecordId, [string[]]$Channel = (Get-EventLogChannel), [string]$Indent = '')
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("$Indent<QueryList>")
    $id = 0
    foreach ($ch in (Get-EventLogChannel)) {
        if ($ch -notin $Channel -or ($AfterRecordId -and -not $AfterRecordId.ContainsKey($ch))) { $id++; continue }
        $lines.Add("$Indent  <Query Id=""$id"" Path=""$ch"">")
        foreach ($r in @($script:Rules | Where-Object { $_.Channel -eq $ch })) {
            $p = $r.Predicate
            if ($AfterRecordId -and $r.Kind -eq 'Select') { $p = "($p) and (EventRecordID > $([int64]$AfterRecordId[$ch]))" }
            $lines.Add("$Indent    <$($r.Kind) Path=""$ch"">*[System[$p]]</$($r.Kind)>")
        }
        $lines.Add("$Indent  </Query>")
        $id++
    }
    $lines.Add("$Indent</QueryList>")
    $lines -join "`n"
}

function Get-BackfillRange {
    <#
    Where the backfill of one channel starts. $Last: the newest record id handled before (state
    file; $null = never). $Newest: the newest record id in the log now.
    - never ran: "baseline", nothing is sent (the live input covers everything from now on);
    - the log is now behind $Last (it was cleared): "cleared", everything still in it is a candidate;
    - otherwise "normal": records after $Last.
    #>
    param($Last, [Parameter(Mandatory)][int64]$Newest)
    if ($null -eq $Last) { return @{ Mode = 'baseline'; After = $Newest } }
    if ($Newest -lt [int64]$Last) { return @{ Mode = 'cleared'; After = 0 } }
    @{ Mode = 'normal'; After = [int64]$Last }
}

function ConvertTo-EventLogLine {
    <#
    One win_eventlog point for an event, with the same measurement, tags and nanosecond timestamp
    as Telegraf's win_eventlog input (only_first_line_of_message, timestamp_from_event, event_tags
    Source/EventID/Level/LevelText/Channel; the host tag is added by Telegraf). A point the live
    input already wrote is therefore overwritten, not duplicated. LevelText uses the English names
    (Telegraf renders with locale 1033), whatever the Windows display language.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][int]$EventId, [int]$Level, [Parameter(Mandatory)][string]$Channel,
          [Parameter(Mandatory)][datetime]$TimeCreated, [AllowEmptyString()][AllowNull()][string]$Message)
    $levelText = switch ($Level) { 1 { 'Critical' } 2 { 'Error' } 3 { 'Warning' } 5 { 'Verbose' } default { 'Information' } }
    $tag = { param($s) ($s -replace '[\r\n]+', ' ') -replace '([,= ])', '\$1' }
    $first = if ($Message) { ($Message -split "`r?`n", 2)[0] } else { '' }
    $str = { param($s) '"' + $s.Replace('\', '\\').Replace('"', '\"') + '"' }
    $tags = [ordered]@{ Channel = $Channel; EventID = "$EventId"; Level = "$Level"; LevelText = $levelText; Source = $Source }
    $t = ($tags.Keys | ForEach-Object { ',' + $_ + '=' + (& $tag $tags[$_]) }) -join ''
    $ns = ($TimeCreated.ToUniversalTime().Ticks - 621355968000000000) * 100
    "win_eventlog$t Message=$(& $str $first),backfill=true $ns"
}

Export-ModuleMember -Function Get-EventLogChannel, Get-EventLogQueryXml, Get-BackfillRange, ConvertTo-EventLogLine
