# The 2.0 hardware profile of a PC (docs/data-model.md, "The 2.0 hardware profile"): built from a one-shot sensor
# scan (Wtf.Collector profile) and a few facts about the host, then validated, written and read. It is
# hardware-profile.json with SchemaVersion 2; the 1.x profile (SchemaVersion 0 and 1) is HardwareProfile.psm1's.

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')         # Write-Utf8File, Invoke-Native
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1')    # GPU vendor and PresentMon rules, the same as 1.x
. (Join-Path $PSScriptRoot 'ReadingSchema.ps1')                   # $ReadingComponents, $ReadingUnits, Get-ReadingTagProblem

$script:SchemaVersion = 2
$script:ScanSchemaVersion = 1
$script:Sources = @('lhm', 'hwinfo', 'kernel')
$script:GpuVendors = @('NVIDIA', 'AMD', 'Intel', 'Unknown')
$script:CpuVendors = @('AMD', 'Intel', 'Unknown')
$script:ReservedTags = @('component', 'sensor', 'reading', 'unit', 'source', 'host', 'time')
$script:Control = '\p{Cc}'      # what line protocol cannot carry either (Wtf.Core.LineProtocol)
# PowerShell 7 reads a string that looks like a time as a date; from 7.5 it can be told not to.
$script:JsonArgs = @{}
if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $script:JsonArgs.DateKind = 'String' }

# ------------------------------------------------------------------ helpers
function Read-ProfileDocument([string]$Path, [string]$What) {
    <# The JSON object in a file, read as UTF-8 (Get-Content -Raw misreads UTF-8 without a BOM on Windows PowerShell 5.1). #>
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw "$What not found: $Path" }
    $read = $script:JsonArgs
    try {
        $text = [IO.File]::ReadAllText($full)
        # A top-level array would be enumerated into its items, hiding that it was one.
        if (-not $text.TrimStart().StartsWith('{')) { $doc = $null; $null = ConvertFrom-Json -InputObject $text } else { $doc = ConvertFrom-Json -InputObject $text @read }
    } catch { throw "$What $Path is not valid JSON: $($_.Exception.Message)" }
    if ($doc -isnot [Management.Automation.PSCustomObject]) { throw "$What $Path is not a JSON object." }
    $doc
}
function Join-ProblemList([string[]]$Problems) {
    $text = "`n  - " + (@($Problems | Select-Object -First 20) -join "`n  - ")
    if ($Problems.Count -gt 20) { $text += "`n  - and $($Problems.Count - 20) more" }
    $text
}
function Get-OrdinalOrder([object[]]$Items, [scriptblock]$Key) {
    <# The items sorted by key, ordinally (Sort-Object ignores case and follows the culture). #>
    $sorted = [object[]]@($Items)
    $keys = [string[]]@(foreach ($item in $sorted) { "$(& $Key $item)" })
    # The casts choose the overload that sorts these two arrays: the generic one would sort a copy of the items.
    [Array]::Sort([Array]$keys, [Array]$sorted, [Collections.IComparer][StringComparer]::Ordinal)
    , $sorted
}
function Get-ReadingOrder([object[]]$Readings) { , (Get-OrdinalOrder $Readings { param($r) $r.metricKey }) }
function Get-KindKey($k) { "$($k.component)`n$($k.sensor)`n$($k.reading)`n$($k.unit)" }
function Get-TagValue($Reading, [string]$Name) {
    <# A tag's value by its exact name: InfluxDB's tag keys are case-sensitive, PowerShell's property names are not. #>
    if ($Reading.tags -is [Management.Automation.PSCustomObject]) {
        foreach ($p in $Reading.tags.PSObject.Properties) { if ($p.Name -ceq $Name) { return $p.Value } }
    }
}
function Test-Text($Value) { $Value -is [string] -and $Value.Trim() -ne '' -and $Value -notmatch $script:Control }
function ConvertTo-DisplayName($Value, [string]$Default = '') {
    <# A source's own name without control characters: it is shown to people and is no part of a reading's identity. #>
    if ($Value -isnot [string]) { return $Value }      # Test-SensorProfile reports it
    $text = ($Value -replace "$($script:Control)+", ' ').Trim()
    if ($text) { $text } else { $Default }
}
function Test-Whole($Value) { $Value -is [int] -or $Value -is [long] }
function Select-BaseName([string[]]$Names) {
    <# A device's name among the names its sensors carry: the shortest (the others add a suffix), then the first ordinally. #>
    $best = $null
    foreach ($n in $Names) {
        if (-not $n) { continue }
        if ($null -eq $best -or $n.Length -lt $best.Length -or ($n.Length -eq $best.Length -and [string]::CompareOrdinal($n, $best) -lt 0)) { $best = $n }
    }
    $best
}
function ConvertTo-UtcText($Value) {
    <# A time as the profile writes it ('2026-12-27T12:00:00Z'), or $null when it is not a time. #>
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $at = [DateTimeOffset]::MinValue
    if ($Value -is [datetime] -or $Value -is [DateTimeOffset]) { $at = [DateTimeOffset]$Value }
    elseif (-not ($Value -is [string] -and [DateTimeOffset]::TryParse($Value, $culture, [Globalization.DateTimeStyles]::RoundtripKind, [ref]$at))) { return $null }
    $at.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $culture)
}

# ------------------------------------------------------------------ host facts
function Get-SensorProfileHostFact {
    <#
    .SYNOPSIS
    The facts about this PC that its sensor scan does not give. Every value can be given instead (tests, or a
    profile for another PC).
    On Linux, where the profile's source is "kernel", the name is the system's host name and the system drive is /.
    .PARAMETER NvidiaSmiAvailable
    When not given: $true when nvidia-smi (NvidiaSmiPath) is there and lists a GPU.
    #>
    param(
        [string]$ComputerName = $(if ($env:COMPUTERNAME) { $env:COMPUTERNAME } else { Get-WtfHostName }),
        [string]$SystemDrive = $(if ($env:SystemDrive) { $env:SystemDrive } else { '/' }),
        [int]$LogicalProcessors,
        [bool]$NvidiaSmiAvailable,
        [string]$NvidiaSmiPath = $(if ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\nvidia-smi.exe' } else { '/usr/bin/nvidia-smi' })
    )
    if (-not $PSBoundParameters.ContainsKey('LogicalProcessors')) {
        # Environment.ProcessorCount counts one processor group only (at most 64) on Windows PowerShell.
        $system = if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) { Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue }
        $LogicalProcessors = if ($system.NumberOfLogicalProcessors) { [int]$system.NumberOfLogicalProcessors } else { [Environment]::ProcessorCount }
    }
    if (-not $PSBoundParameters.ContainsKey('NvidiaSmiAvailable')) {
        $NvidiaSmiAvailable = $false
        if (Test-Path -LiteralPath $NvidiaSmiPath) {
            try {
                $lines = Invoke-Native -Exe $NvidiaSmiPath -Arguments @('--query-gpu=index,name', '--format=csv,noheader') -What 'nvidia-smi' -Quiet
                $NvidiaSmiAvailable = [bool]@($lines | Where-Object { $_ -match ',' }).Count
            } catch { Write-Warning "nvidia-smi query failed: $_" }
        }
    }
    [pscustomobject][ordered]@{ ComputerName = $ComputerName; SystemDrive = $SystemDrive; LogicalProcessors = $LogicalProcessors; NvidiaSmiAvailable = $NvidiaSmiAvailable }
}

# ------------------------------------------------------------------ schema version
function Get-ProfileSchemaVersion {
    <#
    .SYNOPSIS
    A hardware-profile.json's SchemaVersion (0 when it has none), to choose its reader: 0 and 1 are
    Read-HardwareProfile's, 2 is Read-SensorProfile's. The profile is not validated.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $doc = Read-ProfileDocument $Path 'Hardware profile'
    if ($null -ne $doc.kind) { throw "$Path is a sensor scan, not a hardware profile." }
    $v = $doc.SchemaVersion
    if ($null -eq $v) { return 0 }
    if ("$v" -notmatch '^\d{1,9}\z') { throw "Hardware profile $Path has a SchemaVersion that is not a whole number ('$v')." }
    [int]"$v"
}

# ------------------------------------------------------------------ building
function Get-ProfileCpu([object[]]$Readings) {
    $cpu = @($Readings | Where-Object { $_.component -ceq 'cpu' })
    $first = @($cpu | Where-Object { (Get-TagValue $_ 'cpuIndex') -eq '0' })
    if (-not $first.Count) { $first = $cpu }
    # HWiNFO splits one CPU over several sensors ("CPU [#0]: <name>: Enhanced"); LHM's name is the CPU's.
    $name = Select-BaseName @($first | ForEach-Object { "$($_.sourceSensorName)" -replace '^CPU \[#\d+\]:\s*', '' -replace ':\s*(Enhanced|C-State Residency|DTS|Performance Limit Reasons)$', '' })
    $vendor = if ($name -match 'AMD|Ryzen|EPYC|Threadripper') { 'AMD' } elseif ($name -match 'Intel|Core|Xeon') { 'Intel' } else { 'Unknown' }
    # A plain $null for "no value": Windows PowerShell 5.1 writes the empty result of an if in $( ) as {} in JSON.
    $short = $null
    if ($name) { $short = $name -replace '^(AMD|Intel)\s+', '' }
    [pscustomobject][ordered]@{ Name = $name; ShortName = $short; Vendor = $vendor }
}
function Get-ProfileGpuList([object[]]$Readings) {
    $byIndex = New-Object 'Collections.Generic.SortedDictionary[int,Collections.Generic.List[object]]'
    foreach ($r in $Readings) {
        if ($r.component -cne 'gpu') { continue }
        $index = "$(Get-TagValue $r 'gpuIndex')"
        if ($index -notmatch '^\d{1,4}\z') { continue }      # Test-SensorProfile reports it
        $i = [int]$index
        if (-not $byIndex.ContainsKey($i)) { $byIndex[$i] = New-Object 'Collections.Generic.List[object]' }
        $byIndex[$i].Add($r)
    }
    foreach ($i in $byIndex.Keys) {
        $rows = $byIndex[$i]
        $name = Select-BaseName @($rows | ForEach-Object { "$($_.sourceSensorName)" -replace '^(dGPU|iGPU|GPU) \[#\d+\]:\s*', '' })
        [pscustomobject][ordered]@{
            Sensor          = "gpu[$i]"
            GpuIndex        = $i
            Name            = $name
            Vendor          = Get-GpuVendor $name
            Integrated      = [bool]@($rows | Where-Object { (Get-TagValue $_ 'gpuKind') -ceq 'integrated' }).Count
            Readings        = $rows.Count
            HasPcieCounters = [bool]@($rows | Where-Object { $_.reading -ceq 'recovery_count' }).Count
        }
    }
}
function Get-ProfilePrimaryGpu([object[]]$Gpus, [bool]$NvidiaSmiAvailable) {
    # As in 1.x: the discrete GPU with the most readings, else any.
    $pool = @($Gpus | Where-Object { -not $_.Integrated })
    if (-not $pool.Count) { $pool = @($Gpus) }
    $g = $null
    foreach ($candidate in $pool) { if ($null -eq $g -or $candidate.Readings -gt $g.Readings) { $g = $candidate } }
    $primary = [ordered]@{ Sensor = $null; GpuIndex = $null; Name = $null; ShortName = $null; Vendor = 'Unknown'; Integrated = $false; NvidiaSmi = $false; HasPcieCounters = $false }
    if ($g) {
        foreach ($k in 'Sensor', 'GpuIndex', 'Name', 'Vendor', 'Integrated', 'HasPcieCounters') { $primary[$k] = $g.$k }
        if ($g.Name) { $primary.ShortName = $g.Name -replace '^(NVIDIA|AMD|Intel)\s+', '' -replace '^GeForce\s+', '' }
        $primary.NvidiaSmi = [bool]($NvidiaSmiAvailable -and $g.Vendor -eq 'NVIDIA')
    }
    [pscustomobject]$primary
}

function New-SensorProfile {
    <#
    .SYNOPSIS
    The 2.0 hardware profile of a PC from its sensor scan (Wtf.Collector profile) and Get-SensorProfileHostFact.
    Throws when the file is not a scan or the result would not be a valid profile (Test-SensorProfile).
    Readings of a single process (PresentMon, tag "process") come and go with the running app, so only their
    kinds are kept (ProcessReadings), without the process names.
    #>
    param(
        [Parameter(Mandatory)][string]$ScanPath,
        [Parameter(Mandatory)]$HostFacts,
        [string]$GeneratorVersion = 'dev',
        [string[]]$PresentMonExclude = (Get-DefaultPresentMonExclude)
    )
    $scan = Read-ProfileDocument $ScanPath 'Sensor scan'
    if ("$($scan.kind)" -cne 'scan') { throw "$ScanPath is not a sensor scan: its kind must be 'scan' (written by Wtf.Collector profile)." }
    if ("$($scan.schemaVersion)" -cne "$script:ScanSchemaVersion") { throw "Sensor scan $ScanPath has schemaVersion '$($scan.schemaVersion)'; this wintelefluxana reads schemaVersion $script:ScanSchemaVersion." }
    $generated = ConvertTo-UtcText $scan.generatedUtc
    if (-not $generated) { throw "Sensor scan $ScanPath has no readable generatedUtc time." }
    $all = @(if ($null -ne $scan.readings) { $scan.readings })
    if (-not $all.Count) { throw "Sensor scan $ScanPath has no readings." }

    $sources = New-Object 'Collections.Generic.SortedSet[string]' ([StringComparer]::Ordinal)
    foreach ($r in $all) { [void]$sources.Add("$($r.source)") }
    if ($sources.Count -gt 1) { throw "Sensor scan $ScanPath mixes sources ($(@($sources) -join ', ')): a PC has one source, lhm, hwinfo or kernel." }

    $fixed = New-Object 'Collections.Generic.List[object]'
    $kinds = New-Object 'Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $processSensors = New-Object 'Collections.Generic.List[string]'
    # What LibreHardwareMonitor's collector reports for every game (it runs PresentMon itself), known without one running.
    foreach ($r in @(if ($null -ne $scan.processReadings) { $scan.processReadings })) {
        $kind = [pscustomobject][ordered]@{ component = $r.component; sensor = $r.sensor; reading = $r.reading; unit = $r.unit }
        $kinds[(Get-KindKey $kind)] = $kind
    }
    foreach ($r in $all) {
        if ($null -ne $r.tags.process) {
            $processSensors.Add("$($r.sourceSensorName)")
            # The 2.0 sensor carries the process name (other[presentmon_<process>]); the kind does not.
            $sensor = $r.sensor -creplace '^other\[presentmon_.*\]\z', 'other[presentmon]'
            $kind = [pscustomobject][ordered]@{ component = $r.component; sensor = $sensor; reading = $r.reading; unit = $r.unit }
            $kinds[(Get-KindKey $kind)] = $kind
            continue
        }
        $tags = if ($null -eq $r.tags) { New-Object psobject } else { $r.tags }
        # One odd character in a device's display name must not cost the PC its profile.
        $sensorName = ConvertTo-DisplayName $r.sourceSensorName "$($r.sensor)"
        $readingName = ConvertTo-DisplayName $r.sourceReadingName
        $fixed.Add([pscustomobject][ordered]@{
                metricKey = $r.metricKey; component = $r.component; sensor = $r.sensor; reading = $r.reading; unit = $r.unit; source = $r.source
                tags = $tags; sourceSensorName = $sensorName; sourceReadingName = $readingName; hasValue = $r.hasValue
            })
    }

    $source = @($sources)[0]
    $linux = $source -ceq 'kernel'      # no drive letters, and nvidia-smi is not collected there
    $readings = Get-ReadingOrder $fixed.ToArray()
    $gpus = [object[]]@(Get-ProfileGpuList $readings)
    $pm = $kinds.Count -gt 0
    $state = 'unavailable'
    if ($pm) {
        if ($processSensors.Count) { $state = Get-PresentMonState -SensorNames $processSensors.ToArray() -Exclude $PresentMonExclude }
        if ($state -eq 'unavailable') { $state = 'inactive' }
    }
    $result = [pscustomobject][ordered]@{
        SchemaVersion     = $script:SchemaVersion
        GeneratedBy       = 'wintelefluxana/scripts/SensorProfile.psm1'
        GeneratorVersion  = $GeneratorVersion
        GeneratedAt       = $generated
        ComputerName      = $HostFacts.ComputerName
        SystemDrive       = $(if ($linux) { '/' } else { $HostFacts.SystemDrive })
        LogicalProcessors = $HostFacts.LogicalProcessors
        Source            = $source
        Gpu               = Get-ProfilePrimaryGpu $gpus ([bool]$HostFacts.NvidiaSmiAvailable -and -not $linux)
        Gpus              = $gpus
        Cpu               = Get-ProfileCpu $readings
        PresentMon        = [pscustomobject][ordered]@{ Enabled = $pm; State = $state; Exclude = [string[]]@($PresentMonExclude) }
        Readings          = $readings
        ProcessReadings   = Get-OrdinalOrder ([object[]]@($kinds.Values)) { param($k) Get-KindKey $k }
    }
    $problems = @(Test-SensorProfile -Profile $result)
    if ($problems.Count) { throw "Sensor scan $ScanPath does not give a usable profile:$(Join-ProblemList $problems)" }
    $result
}

function Test-KernelProfile {
    <#
    Whether these 2.0 profiles are of Linux PCs: their source is "kernel" (linux/ltfa/collect.py). It is the source that decides what
    a dashboard asks for and says, never the system the generator runs on. Linux and Windows PCs in one dashboard are refused:
    their data has different names.
    #>
    param([Parameter(Mandatory)][AllowNull()][Alias('Profile')][object[]]$SensorProfile)
    $of = @($SensorProfile | Where-Object { $_ })
    $kernel = @($of | Where-Object { $_.Source -ceq 'kernel' }).Count
    if ($kernel -and $kernel -lt $of.Count) { throw 'The profiles are a mix of Linux and Windows PCs: their data has different names, so make one dashboard for each.' }
    $kernel -gt 0
}

function Get-ProfileGameReading {
    <# The readings the dashboards can show of a game: a profile's ProcessReadings, unless they are turned off (PresentMon.Enabled). #>
    param([Parameter(Mandatory)][AllowNull()][Alias('Profile')]$SensorProfile)
    foreach ($p in $SensorProfile) { if ($p.PresentMon.Enabled) { $p.ProcessReadings } }
}

function Set-ProfileGameReading {
    <#
    Turns the games' readings of a 2.0 profile file on or off (PresentMon.Enabled), for a PC whose collector runs PresentMon
    itself (source lhm). Their kinds stay listed, so they can be turned on again without a scan. Returns whether they are on
    now: not when the profile lists none (a collector, or a profile, from before they existed). HWiNFO's are what its scan found.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][bool]$Enabled)
    $p = Read-SensorProfile -Path $Path
    $on = $Enabled -and @($p.ProcessReadings).Count -gt 0
    if ($p.Source -cne 'lhm') { return [bool]$p.PresentMon.Enabled }
    if ([bool]$p.PresentMon.Enabled -ne $on) {
        $p.PresentMon.Enabled = $on; $p.PresentMon.State = $(if ($on) { 'inactive' } else { 'unavailable' })
        Write-SensorProfile -Profile $p -Path $Path
    }
    $on
}

# ------------------------------------------------------------------ validation
function Get-HeaderProblem($p) {
    if (-not (Test-Text $p.ComputerName)) { 'ComputerName is missing or has control characters' }
    if (-not ($p.SystemDrive -is [string] -and ($p.SystemDrive -match '^[A-Za-z]:\z' -or ($p.Source -ceq 'kernel' -and $p.SystemDrive -ceq '/')))) { "SystemDrive must be a drive such as C: (got '$($p.SystemDrive)')" }
    if (-not (Test-Whole $p.LogicalProcessors) -or $p.LogicalProcessors -lt 1) { "LogicalProcessors must be a number above 0 (got '$($p.LogicalProcessors)')" }
    if (-not ($p.Source -is [string] -and $script:Sources -ccontains $p.Source)) { "Source must be $($script:Sources -join ' or ') (got '$($p.Source)')" }
}
function Get-DeviceProblem($p) {
    $sensors = New-Object 'Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    if ($null -eq $p.PSObject.Properties['Gpus']) { 'Gpus is missing' }
    else {
        $i = 0
        foreach ($g in @($p.Gpus)) {
            $at = "Gpus[$i]"; $i++
            if (-not (Test-Whole $g.GpuIndex) -or $g.GpuIndex -lt 0 -or $g.Sensor -cne "gpu[$($g.GpuIndex)]") { "$at`: GpuIndex and Sensor (gpu[<GpuIndex>]) do not agree"; continue }
            if (-not $sensors.Add($g.Sensor)) { "$at`: $($g.Sensor) is listed twice" }
            if (-not (Test-Text $g.Name)) { "$at`: Name is missing or has control characters" }
            if ($script:GpuVendors -cnotcontains $g.Vendor) { "$at`: Vendor '$($g.Vendor)' is unknown" }
            if ($g.Integrated -isnot [bool] -or $g.HasPcieCounters -isnot [bool]) { "$at`: Integrated and HasPcieCounters must be true or false" }
        }
    }
    if ($p.Gpu -isnot [Management.Automation.PSCustomObject]) { 'Gpu is missing' }
    else {
        if ($null -ne $p.Gpu.Sensor -and -not ($p.Gpu.Sensor -is [string] -and $sensors.Contains($p.Gpu.Sensor))) { "Gpu.Sensor '$($p.Gpu.Sensor)' is not one of Gpus" }
        if ($script:GpuVendors -cnotcontains $p.Gpu.Vendor) { "Gpu.Vendor '$($p.Gpu.Vendor)' is unknown" }
        if ($p.Gpu.NvidiaSmi -isnot [bool] -or $p.Gpu.HasPcieCounters -isnot [bool]) { 'Gpu.NvidiaSmi and Gpu.HasPcieCounters must be true or false' }
    }
    if ($p.Cpu -isnot [Management.Automation.PSCustomObject]) { 'Cpu is missing' }
    else {
        if ($script:CpuVendors -cnotcontains $p.Cpu.Vendor) { "Cpu.Vendor '$($p.Cpu.Vendor)' is unknown" }
        if ($null -ne $p.Cpu.Name -and -not (Test-Text $p.Cpu.Name)) { 'Cpu.Name is empty or has control characters' }
    }
    if ($p.PresentMon -isnot [Management.Automation.PSCustomObject]) { 'PresentMon is missing' }
    else {
        if ($p.PresentMon.Enabled -isnot [bool]) { 'PresentMon.Enabled must be true or false' }
        # Each is part of a regex between slashes in InfluxQL: a slash not escaped would end it.
        $exclude = @($p.PresentMon.Exclude | Where-Object { $null -ne $_ })
        foreach ($x in $exclude) {
            $ok = (Test-Text $x) -and $x -notmatch '(?<!\\)(\\\\)*/'
            if ($ok) { try { [void][regex]::new($x) } catch { $ok = $false } }
            if (-not $ok) { "PresentMon.Exclude: '$x' is not a usable regular expression" }
        }
    }
}
function Get-ReadingProblem($p) {
    $readings = @(if ($null -ne $p.Readings) { $p.Readings })
    if (-not $readings.Count) { return 'Readings is missing or empty' }
    # Ordinal: names that differ only by case are different series in InfluxDB.
    $keys = New-Object 'Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
    $series = New-Object 'Collections.Generic.Dictionary[string,int]' ([StringComparer]::Ordinal)
    for ($i = 0; $i -lt $readings.Count; $i++) {
        $r = $readings[$i]
        $at = "readings[$i]"
        if ($r -isnot [Management.Automation.PSCustomObject]) { "$at is not a reading"; continue }
        $named = Test-Text $r.metricKey
        if ($named) { $at += " ($($r.metricKey))" } else { "$at`: metricKey is missing, empty or has control characters" }
        foreach ($k in 'sensor', 'reading', 'sourceSensorName') {
            if (-not (Test-Text $r.$k)) { "$at`: $k is missing, empty or has control characters" }
        }
        # HWiNFO can list a reading with an empty name.
        if (-not ($r.sourceReadingName -is [string]) -or $r.sourceReadingName -match $script:Control) { "$at`: sourceReadingName is missing or has control characters" }
        if ($ReadingComponents -cnotcontains $r.component) { "$at`: component '$($r.component)' is unknown" }
        if ($ReadingUnits -cnotcontains $r.unit) { "$at`: unit '$($r.unit)' is unknown" }
        if ($r.source -cne $p.Source) { "$at`: source '$($r.source)' is not the profile's '$($p.Source)' (a PC has one source)" }
        if ($r.hasValue -isnot [bool]) { "$at`: hasValue must be true or false" }
        if ($r.tags -isnot [Management.Automation.PSCustomObject]) { "$at`: tags is missing or not an object"; continue }
        foreach ($problem in Get-ReadingTagProblem -Tags $r.tags -Reserved $script:ReservedTags -Control $script:Control) { "$at`: $problem" }
        if ($null -ne $r.tags.PSObject.Properties['process']) { "$at`: a reading of one process (tag process) belongs in ProcessReadings" }
        if ($r.component -ceq 'gpu') {
            if ("$(Get-TagValue $r 'gpuIndex')" -notmatch '^\d{1,4}\z') { "$at`: a GPU reading needs a numeric tag gpuIndex" }
            if (@('discrete', 'integrated') -cnotcontains (Get-TagValue $r 'gpuKind')) { "$at`: a GPU reading needs a tag gpuKind, discrete or integrated" }
        }
        if ($named) {
            if ($keys.ContainsKey($r.metricKey)) { "$at`: metricKey is listed twice (also readings[$($keys[$r.metricKey])])"; continue }
            $keys[$r.metricKey] = $i
        }
        $names = [string[]]@(foreach ($t in $r.tags.PSObject.Properties) { $t.Name })
        [Array]::Sort($names, [StringComparer]::Ordinal)
        $id = (@((Get-KindKey $r)) + @(foreach ($t in $names) { "$t=$($r.tags.$t)" })) -join "`n"
        if ($series.ContainsKey($id)) { "$at`: the same series as readings[$($series[$id])] under another metricKey" } else { $series[$id] = $i }
    }
}
function Get-ProcessReadingProblem($p) {
    if ($null -eq $p.PSObject.Properties['ProcessReadings']) { return 'ProcessReadings is missing' }
    $i = 0
    foreach ($k in @(if ($null -ne $p.ProcessReadings) { $p.ProcessReadings })) {
        $at = "ProcessReadings[$i]"; $i++
        foreach ($n in 'sensor', 'reading') { if (-not (Test-Text $k.$n)) { "$at`: $n is missing, empty or has control characters" } }
        if ($ReadingComponents -cnotcontains $k.component) { "$at`: component '$($k.component)' is unknown" }
        if ($ReadingUnits -cnotcontains $k.unit) { "$at`: unit '$($k.unit)' is unknown" }
    }
}

function Test-SensorProfile {
    <#
    .SYNOPSIS
    Why a 2.0 sensor profile cannot be used, one message per problem; none means usable. Its values end up in
    InfluxQL: components and units are known ones, tag keys plain names, names free of control characters, one
    source, no reading twice. Quotes and slashes in names are allowed: query builders must escape the values.
    #>
    param([Parameter(Mandatory)][AllowNull()][Alias('Profile')]$SensorProfile)
    $p = $SensorProfile
    $problems = @(
        if ($p -isnot [Management.Automation.PSCustomObject]) { 'it is not a profile object' }
        elseif ($null -ne $p.PSObject.Properties['kind']) { 'it is a sensor scan, not a 2.0 sensor profile: build one with New-SensorProfile' }
        elseif ($null -eq $p.SchemaVersion) { 'SchemaVersion is missing: not a 2.0 sensor profile (a 1.x hardware profile is read with Read-HardwareProfile)' }
        elseif (-not (Test-Whole $p.SchemaVersion)) { "SchemaVersion must be the number $script:SchemaVersion (got '$($p.SchemaVersion)')" }
        elseif ($p.SchemaVersion -lt $script:SchemaVersion) { "SchemaVersion $($p.SchemaVersion) is not a 2.0 sensor profile: a 1.x hardware profile (Read-HardwareProfile), or the collector's own list of readings" }
        elseif ($p.SchemaVersion -gt $script:SchemaVersion) { "SchemaVersion $($p.SchemaVersion) is newer than this wintelefluxana supports ($script:SchemaVersion); update wintelefluxana." }
        else { Get-HeaderProblem $p; Get-DeviceProblem $p; Get-ReadingProblem $p; Get-ProcessReadingProblem $p }
    )
    # The values named in a message may be the very ones refused.
    $problems | ForEach-Object { $_ -replace $script:Control, '?' }
}

# ------------------------------------------------------------------ reading and writing
function Read-SensorProfile {
    <#
    .SYNOPSIS
    Loads and validates a 2.0 hardware-profile.json; throws a readable error when invalid. Readings are in
    ordinal order of metricKey.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $p = Read-ProfileDocument $Path 'Sensor profile'
    $problems = @(Test-SensorProfile -Profile $p)
    if ($problems.Count) { throw "Sensor profile $Path is invalid:$(Join-ProblemList $problems)" }
    $p.Readings = Get-ReadingOrder @($p.Readings)
    $p.ProcessReadings = Get-OrdinalOrder ([object[]]@(if ($null -ne $p.ProcessReadings) { $p.ProcessReadings })) { param($k) Get-KindKey $k }
    $p.Gpus = [object[]]@(if ($null -ne $p.Gpus) { $p.Gpus })
    $p.PresentMon.Exclude = [string[]]@(if ($null -ne $p.PresentMon.Exclude) { $p.PresentMon.Exclude })
    if ($p.GeneratedAt -is [datetime]) { $p.GeneratedAt = ConvertTo-UtcText $p.GeneratedAt }
    $p
}

function Write-SensorProfile {
    <#
    .SYNOPSIS
    Writes a 2.0 profile (UTF-8 without a BOM, replaced in one step), readings in ordinal order of metricKey.
    An invalid profile is refused and nothing is written.
    #>
    param([Parameter(Mandatory)][Alias('Profile')]$SensorProfile, [Parameter(Mandatory)][string]$Path)
    $problems = @(Test-SensorProfile -Profile $SensorProfile)
    if ($problems.Count) { throw "Not written to $Path, the profile is invalid:$(Join-ProblemList $problems)" }
    $doc = [ordered]@{}
    foreach ($property in $SensorProfile.PSObject.Properties) { $doc[$property.Name] = $property.Value }
    $doc['Readings'] = Get-ReadingOrder @($SensorProfile.Readings)
    $json = ConvertTo-Json -InputObject ([pscustomobject]$doc) -Depth 10
    $full = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    Write-Utf8File -Path $full -Content ($json.Replace("`r`n", "`n") + "`n")
}

Export-ModuleMember -Function New-SensorProfile, Test-KernelProfile, Get-ProfileGameReading, Set-ProfileGameReading, Test-SensorProfile, Read-SensorProfile, Write-SensorProfile, Get-ProfileSchemaVersion, Get-SensorProfileHostFact
