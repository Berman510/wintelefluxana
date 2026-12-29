# What is not collected and what the dashboard hides (docs/sensor-choices.md): <DataDir>\sensor-choices.json, read, checked
# and written here for PowerShell. The collector reads it by the same rules (Wtf.Core.CollectorChoices): both are tested
# against tests/fixtures/sensor-choices.json. The lists name what is off, so empty lists mean that everything is on.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')      # Write-Utf8File

$script:SchemaVersion = 1
$script:MaxEntries = 5000
$script:MaxLength = 512
# More than a file within those limits can be: a larger one was not written here and is not read (nor by the collector).
$script:MaxBytes = 32MB
# PowerShell 7 reads a string that looks like a time as a date; from 7.5 it can be told not to.
$script:JsonArgs = @{}
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:JsonArgs.DateKind = 'String' }

function ConvertTo-ChoiceList([object[]]$Items, [string]$Name) {
    <# A list as it is kept: checked, without duplicates, sorted. Ordinal, as the collector and InfluxDB compare names. #>
    $seen = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($item in $Items) {
        if ($item -isnot [string]) { throw "$Name has an entry that is not a text." }
        if (-not $item.Length) { throw "$Name has an empty entry." }
        if ($item.Length -gt $script:MaxLength) { throw "$Name has an entry longer than $($script:MaxLength) characters." }
        if ($item -match '\p{Cc}') { throw "$Name has an entry with a control character." }
        [void]$seen.Add($item)
    }
    if ($seen.Count -gt $script:MaxEntries) { throw "$Name has more than $($script:MaxEntries) entries." }
    $list = New-Object string[] $seen.Count
    $seen.CopyTo($list)
    [Array]::Sort($list, [StringComparer]::Ordinal)
    , $list      # the comma keeps none or one an array
}

function New-SensorChoice {
    <#
    .SYNOPSIS
    The choices from the three lists of what is off: sensor ids not collected, sensor ids and panel keys hidden from the
    dashboard. Checked, sorted, without duplicates; each is a string array, also with none or one. A list left out is empty.
    #>
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$NotCollected,
        [AllowNull()][AllowEmptyCollection()][string[]]$HiddenSensors,
        [AllowNull()][AllowEmptyCollection()][string[]]$HiddenPanels
    )
    [pscustomobject][ordered]@{
        NotCollected  = ConvertTo-ChoiceList $NotCollected 'notCollected'
        HiddenSensors = ConvertTo-ChoiceList $HiddenSensors 'hiddenSensors'
        HiddenPanels  = ConvertTo-ChoiceList $HiddenPanels 'hiddenPanels'
    }
}

function Get-JsonMember($Object, [string]$Name) {
    <# A member by its exact name, as the collector looks for it (PowerShell's own lookup ignores case). #>
    foreach ($p in $Object.PSObject.Properties) { if ($p.Name -ceq $Name) { return $p } }
}

function Read-SensorChoice {
    <#
    .SYNOPSIS
    The choices in a sensor-choices.json. No file: nothing is off (empty lists). A file that cannot be read or is not
    valid throws: taking it for "nothing is off" would turn on what someone turned off.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    try {
        # Opened rather than tested for: Test-Path also says "not there" of a file that may not be read.
        try { $stream = [IO.File]::Open($full, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]'ReadWrite, Delete') }
        catch [IO.FileNotFoundException], [IO.DirectoryNotFoundException] { return New-SensorChoice }
        try {
            if ($stream.Length -gt $script:MaxBytes) { throw "it is larger than $($script:MaxBytes / 1MB) MiB." }
            $text = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd()
        } finally { $stream.Dispose() }
        # A top-level array would be enumerated into its items, hiding that it was one.
        $read = $script:JsonArgs
        # Only what the collector reads as well: PowerShell 7 also takes comments and a comma too many, both shells take 'single' quotes.
        $bare = [regex]::Replace($text, '"(?:[^"\\]|\\.)*"', '""')
        if ($bare -match "[/']" -or $bare -match ',\s*[\]}]') { throw 'it is not strict JSON (a comment, a comma too many or single quotes).' }
        $doc = if ($text.TrimStart().StartsWith('{', [StringComparison]::Ordinal)) { ConvertFrom-Json -InputObject $text @read }
        if ($doc -isnot [Management.Automation.PSCustomObject]) { throw 'it is not a JSON object.' }
        $version = (Get-JsonMember $doc 'schemaVersion').Value
        if (-not (($version -is [int] -or $version -is [long]) -and $version -eq $script:SchemaVersion)) { throw "its schemaVersion is not $($script:SchemaVersion)." }
        $lists = @{}
        foreach ($name in 'notCollected', 'hiddenSensors', 'hiddenPanels') {
            # All three: a misspelled or lost list is not an empty one.
            $member = Get-JsonMember $doc $name
            if (-not $member -or $member.Value -isnot [array]) { throw "$name is missing or not a list." }
            if ($member.Value.Count -gt $script:MaxEntries) { throw "$name has more than $($script:MaxEntries) entries." }
            $lists[$name] = ConvertTo-ChoiceList $member.Value $name     # before [string[]] would turn a number into text
        }
        New-SensorChoice @lists
    } catch { throw "The sensor choices in $full cannot be used: $($_.Exception.Message)" }
}

function Write-SensorChoice {
    <#
    .SYNOPSIS
    Writes choices (New-SensorChoice, Read-SensorChoice) as UTF-8 without a BOM, lists sorted, replacing the file in one
    step. The file gets its folder's permissions: putting it where only administrators can change it is the caller's job.
    Invalid choices are refused and nothing is written.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)]$Choice)
    # Something else in place of choices must not be written as "nothing is off".
    foreach ($name in 'NotCollected', 'HiddenSensors', 'HiddenPanels') {
        if (-not $Choice.PSObject.Properties[$name]) { throw "Not written to $Path`: the choices have no $name (make them with New-SensorChoice)." }
    }
    $checked = New-SensorChoice -NotCollected $Choice.NotCollected -HiddenSensors $Choice.HiddenSensors -HiddenPanels $Choice.HiddenPanels
    # Written by hand: ConvertTo-Json differs between Windows PowerShell and PowerShell 7 and writes some characters as six
    # (\u0027). Checked entries have no control characters, so only the backslash and the quote need one.
    $lists = foreach ($name in 'notCollected', 'hiddenSensors', 'hiddenPanels') {
        $items = @($checked.$name | ForEach-Object { '    "' + $_.Replace('\', '\\').Replace('"', '\"') + '"' })
        if ($items.Count) { "  `"$name`": [`n$($items -join ",`n")`n  ]" } else { "  `"$name`": []" }
    }
    $json = "{`n  `"schemaVersion`": $($script:SchemaVersion),`n$($lists -join ",`n")`n}`n"
    Write-Utf8File -Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path) -Content $json
}

function Get-SensorChoiceId {
    <#
    .SYNOPSIS
    The id a choice names a sensor by, from its profile reading: the metricKey. A game's reading (tag process) is kept
    per process in InfluxDB, so its id is presentmon|<reading>|<unit>, one for every game; so is that of an entry of a
    profile's ProcessReadings, which lists those kinds without a key.
    #>
    param([Parameter(Mandatory)]$Reading)
    $process = if ($Reading.tags -is [Management.Automation.PSCustomObject]) { (Get-JsonMember $Reading.tags 'process').Value }
    if ("$process" -or (-not "$($Reading.metricKey)" -and "$($Reading.sensor)" -ceq 'other[presentmon]')) {
        return "presentmon|$("$($Reading.reading)".ToLowerInvariant())|$("$($Reading.unit)".ToLowerInvariant())"
    }
    if (-not ($Reading.metricKey -is [string] -and $Reading.metricKey)) { throw 'This is not a profile reading: it has no metricKey.' }
    $Reading.metricKey
}

Export-ModuleMember -Function Read-SensorChoice, Write-SensorChoice, Get-SensorChoiceId, New-SensorChoice
