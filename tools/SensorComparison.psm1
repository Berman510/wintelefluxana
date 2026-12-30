<#
Comparison logic behind tools/Compare-SensorSources.ps1, kept in a module so tests can call it
without HWiNFO or a collector dump on the machine. Nothing here reads HWiNFO shared memory or
writes files; the inputs are an LHM dump object (Wtf.Collector JSON) and a snapshot object with
the fields of Get-HwinfoSnapshot (Readings, PollTime, Version, Revision).

Windows PowerShell 5.1 compatible (no ??, ?., ternary, && or ||).
#>

# ---------------------------------------------------------------- families
# HWiNFO reading type -> family; LHM sensor type -> family. Families are the equivalence
# classes the automatic match works inside (docs/roadmap.md phase 2 lists the same split).
$script:HwFamily = @{ temp = 'Temperature'; volt = 'Voltage'; fan = 'Fan'; clock = 'Clock'; power = 'Power';
                      usage = 'Load'; current = 'Current'; other = 'Data-like' }
$script:LhmFamily = @{ Temperature = 'Temperature'; Voltage = 'Voltage'; Fan = 'Fan'; Clock = 'Clock'; Power = 'Power';
                       Load = 'Load'; Current = 'Current'; Control = 'Control'; Data = 'Data-like'; Throughput = 'Data-like';
                       Level = 'Data-like'; SmallData = 'Data-like'; Factor = 'Data-like'; Timing = 'Timing' }
$script:Families = @('Temperature', 'Voltage', 'Fan', 'Clock', 'Power', 'Load', 'Current', 'Data-like', 'Control', 'Timing')

# Per-family tolerance for a "close" pair, in the canonical unit of the family: the two sources
# poll at different instants. A pair is close when |a - b| <= max(absolute, relative * max(|a|, |b|)).
$script:Tolerance = @{ Temperature = 2.0; Voltage = 0.02; Fan = 5.0; Clock = 2.0; Power = 0.5;
                       Load = 5.0; Current = 0.05; 'Data-like' = 0.10; Control = 0.10; Timing = 0.10 }
$script:RelativeTolerance = 0.02

# The minimum name similarity (Jaccard over name tokens) for two readings to be a candidate pair.
$script:MatchThreshold = 0.34

# ---------------------------------------------------------------- units
# Unit text (HWiNFO) -> dimension and the factor to the canonical unit of that dimension.
# Canonical: Celsius, V, RPM, MHz, W, A, %, bytes, bytes/s, seconds. Binary prefixes for data
# (HWiNFO and LHM both count 1 MB as 1024 * 1024 bytes), decimal for the SI prefixes.
$script:HwUnits = @{
    'c'     = @('Temperature', 1.0);       'degc' = @('Temperature', 1.0)
    'v'     = @('Voltage', 1.0);           'mv'   = @('Voltage', 0.001)
    'rpm'   = @('Rotation', 1.0)
    'hz'    = @('Frequency', 0.000001);    'khz'  = @('Frequency', 0.001)
    'mhz'   = @('Frequency', 1.0);         'ghz'  = @('Frequency', 1000.0)
    'w'     = @('Power', 1.0);             'mw'   = @('Power', 0.001);   'kw' = @('Power', 1000.0)
    'a'     = @('Current', 1.0);           'ma'   = @('Current', 0.001)
    '%'     = @('Percent', 1.0)
    'b'     = @('Bytes', 1.0);             'kb'   = @('Bytes', 1024.0)
    'mb'    = @('Bytes', 1048576.0);       'gb'   = @('Bytes', 1073741824.0); 'tb' = @('Bytes', 1099511627776.0)
    'b/s'   = @('Bytes/s', 1.0);           'kb/s' = @('Bytes/s', 1024.0)
    'mb/s'  = @('Bytes/s', 1048576.0);     'gb/s' = @('Bytes/s', 1073741824.0)
    'ns'    = @('Time', 0.000000001);      'ms'   = @('Time', 0.001);    's' = @('Time', 1.0)
    'x'     = @('Ratio', 1.0)
}
# LHM has no unit per sensor: the sensor type decides it. Data is GB, SmallData is MB, Throughput
# is bytes/s (src/app/Wtf.Core/LhmMapper.cs converts the same way).
$script:LhmUnits = @{
    Temperature = @('Temperature', 1.0, 'C');   Voltage = @('Voltage', 1.0, 'V');       Fan = @('Rotation', 1.0, 'RPM')
    Clock       = @('Frequency', 1.0, 'MHz');   Power = @('Power', 1.0, 'W');           Load = @('Percent', 1.0, '%')
    Current     = @('Current', 1.0, 'A');       Control = @('Percent', 1.0, '%');       Level = @('Percent', 1.0, '%')
    Data        = @('Bytes', 1073741824.0, 'GB'); SmallData = @('Bytes', 1048576.0, 'MB')
    Throughput  = @('Bytes/s', 1.0, 'B/s');     Factor = @('Ratio', 1.0, '');           Timing = @('Time', 0.000000001, 'ns')
}
# Dimension an empty HWiNFO unit means, per family (HWiNFO leaves the unit blank on some readings).
$script:FamilyDefaultDimension = @{ Temperature = 'Temperature'; Voltage = 'Voltage'; Fan = 'Rotation'; Clock = 'Frequency';
                                    Power = 'Power'; Load = 'Percent'; Current = 'Current'; 'Data-like' = 'Ratio' }

function Resolve-HwinfoUnit {
    <# Returns Dimension, Factor, Offset (value in the canonical unit = value * Factor + Offset) and Label for one HWiNFO reading. #>
    [CmdletBinding()]
    param([string]$Family, [string]$Unit)
    $u = ([regex]::Replace([string]$Unit, '[^\x20-\x7E]', '')).Trim().ToLowerInvariant()
    if ($u -eq 'f') { return [pscustomobject]@{ Dimension = 'Temperature'; Factor = 5.0 / 9.0; Offset = -32.0 * 5.0 / 9.0; Label = 'F' } }
    if ($u -eq '' -and $script:FamilyDefaultDimension.ContainsKey($Family)) {
        return [pscustomobject]@{ Dimension = $script:FamilyDefaultDimension[$Family]; Factor = 1.0; Offset = 0.0; Label = '' }
    }
    if ($script:HwUnits.ContainsKey($u)) {
        $e = $script:HwUnits[$u]
        return [pscustomobject]@{ Dimension = $e[0]; Factor = [double]$e[1]; Offset = 0.0; Label = ([string]$Unit).Trim() }
    }
    # A unit this tool has no conversion for never equals a known dimension, so a pair with it reads 'units differ'.
    [pscustomobject]@{ Dimension = "unit:$u"; Factor = 1.0; Offset = 0.0; Label = ([string]$Unit).Trim() }
}

function Resolve-LhmUnit {
    <# Same shape as Resolve-HwinfoUnit, decided by the LHM sensor type. #>
    [CmdletBinding()]
    param([string]$SensorType)
    if ($script:LhmUnits.ContainsKey($SensorType)) {
        $e = $script:LhmUnits[$SensorType]
        return [pscustomobject]@{ Dimension = $e[0]; Factor = [double]$e[1]; Offset = 0.0; Label = $e[2] }
    }
    [pscustomobject]@{ Dimension = "type:$SensorType"; Factor = 1.0; Offset = 0.0; Label = '' }
}

# ---------------------------------------------------------------- components
$script:IntegratedAmd = 'Radeon\(TM\) Graphics$|^AMD Radeon\(TM\)(?: \d+M)? Graphics$'
# Intel's discrete cards: Arc A- and B-series (A310 to A770, B570, B580) and Arc Pro; the integrated
# Arc GPUs carry no such model ("Intel(R) Arc(TM) Graphics", "Arc(TM) 140V GPU"). Same rule as
# LhmMapper.IsIntegratedGpu.
$script:DiscreteIntel = '\bArc\(TM\)\s+(?:Pro\s+)?[AB]\d{2,3}\b'

function Test-IntegratedGpu {
    <# True when a GPU is integrated. Vendor is the LHM hardware type (GpuNvidia, GpuAmd, GpuIntel) or '' to infer it from the name. #>
    [CmdletBinding()]
    param([string]$Vendor, [string]$Name)
    $n = ([string]$Name).Trim()
    $v = ([string]$Vendor).Trim().ToLowerInvariant()
    if ($v -eq '') {
        if ($n -match 'Intel') { $v = 'gpuintel' } elseif ($n -match 'AMD|Radeon') { $v = 'gpuamd' }
    }
    switch ($v) {
        'gpuintel' { return -not ($n -match $script:DiscreteIntel) }
        'gpuamd'   { return [bool]($n -match $script:IntegratedAmd) }
        default    { return $false }
    }
}

# Super I/O and embedded controller chips, by the name HWiNFO gives the board's sensor.
$script:HwBoardChip = '(Nuvoton|\bNCT\d{3,}|\bITE\b|\bIT8\d{3}|Winbond|Fintek|\bF718\d+|\bAsus EC\b|Embedded Controller|Super ?I/?O)'
$script:LhmBoardNameFallback = '^(Nuvoton|NCT\d|ITE|IT8\d|Winbond|Fintek|Asus EC|Astek)'
$script:VirtualAdapter = 'QoS Packet Scheduler|WFP |Native WiFi Filter|Kernel Debugger|Miniport|Loopback|Pseudo|WAN Miniport|Radio Network Driver|Microsoft Wi-Fi Direct'

# The report's component order; anything else is 'Other'.
$script:ComponentOrder = @('CPU', 'GPU (discrete)', 'GPU (integrated)', 'System Memory', 'Board', 'Memory', 'Storage',
                           'Cooler', 'Power Supply', 'Battery', 'Network')

function Get-LhmComponent {
    <# Canonical component of one LHM reading: by HardwareType first, by name only when the dump has none. #>
    [CmdletBinding()]
    param($Reading)
    $type = ([string]$Reading.HardwareType).Trim().ToLowerInvariant()
    $id = [string]$Reading.SensorId
    $hardware = ([string]$Reading.Hardware).Trim()
    switch ($type) {
        { $_ -in 'cpu', 'mobilecpu' } { return 'CPU' }
        { $_ -in 'gpunvidia', 'gpuamd', 'gpuintel', 'gpu' } {
            if (Test-IntegratedGpu -Vendor $type -Name $hardware) { return 'GPU (integrated)' }
            return 'GPU (discrete)'
        }
        { $_ -in 'motherboard', 'superio', 'embeddedcontroller' } { return 'Board' }
        { $_ -in 'memory', 'ram' } {
            if ($id -match '^/v?ram(/|$)') { return 'System Memory' }
            return 'Memory'
        }
        { $_ -in 'storage', 'hdd', 'ssd', 'hybrid' } { return 'Storage' }
        'network' { return 'Network' }
        'cooler' { return 'Cooler' }
        'psu' { return 'Power Supply' }
        'battery' { return 'Battery' }
    }
    if ($type -ne '') { return 'Other' }
    # A dump without hardware types (an older prototype): the little the names allow.
    if ($hardware -match '^(AMD Ryzen|Intel\(R\) (Core|Xeon)|Intel Core|AMD .*Processor)') { return 'CPU' }
    if ($hardware -match $script:LhmBoardNameFallback) { return 'Board' }
    'Other'
}

function Get-HwinfoComponent {
    <# Canonical component of one HWiNFO reading, from its sensor name (HWiNFO has no hardware type). #>
    [CmdletBinding()]
    param($Reading)
    $s = ([string]$Reading.SensorName).Trim()
    if ($s -match '^CPU \[#\d+\]') { return 'CPU' }
    if ($s -match '^iGPU') { return 'GPU (integrated)' }
    if ($s -match '^dGPU') { return 'GPU (discrete)' }
    if ($s -match '^GPU \[#\d+\]') {
        $name = ($s -replace '^GPU \[#\d+\]:?\s*', '')
        if (Test-IntegratedGpu -Vendor '' -Name $name) { return 'GPU (integrated)' }
        return 'GPU (discrete)'
    }
    if ($s -match '^System:') { return 'System Memory' }
    if ($s -match '^(DDR\d|LPDDR\d)\b.*DIMM|^DIMM\b') { return 'Memory' }
    if ($s -match '^(Drive|S\.M\.A\.R\.T\.)') { return 'Storage' }
    if ($s -match '^Network:') { return 'Network' }
    if ($s -match '^Battery') { return 'Battery' }
    if ($s -match '^(Aqua Computer|Corsair Commander|NZXT)') { return 'Cooler' }
    if ($s -match '^(Thermal Grizzly WireView|PSU\b|Power Supply)') { return 'Power Supply' }
    if ($s -match $script:HwBoardChip -or $s -match '^Motherboard\b') { return 'Board' }
    'Other'
}

# ---------------------------------------------------------------- name matching
# The two sources split names differently ("Fan1" vs "Fan 1", "Core 0" vs "Core #1",
# "Bus Clock" vs "Bus Speed"); tokens are split at letter/digit boundaries and a few
# synonyms are mapped to one word before comparing.
$script:NameAliases = @{ speed = 'clock'; temperature = 'core'; ratio = 'factor' }

function Get-Tokens {
    [CmdletBinding()]
    param([string]$Text)
    $t = $Text.ToLower() -replace '([^a-z0-9])(\d)', '$1 $2' -replace '([a-z])(\d)', '$1 $2' -replace '(\d)([^a-z0-9])', '$1 $2'
    $t = $t -replace '[^a-z0-9.]+', ' '
    @($t -split '\s+' | Where-Object { $_ -match '[a-z0-9]' -and $_ -notin 'the', 'of', 'and', 'for' } |
        ForEach-Object { if ($script:NameAliases.ContainsKey($_)) { $script:NameAliases[$_] } else { $_ } } |
        Sort-Object -Unique)
}

function Get-Jaccard {
    [CmdletBinding()]
    param([string[]]$A, [string[]]$B)
    $setA = [System.Collections.Generic.HashSet[string]]::new([string[]]$A)
    $setB = [System.Collections.Generic.HashSet[string]]::new([string[]]$B)
    if ($setA.Count -eq 0 -or $setB.Count -eq 0) { return 0.0 }
    $inter = 0
    foreach ($t in $setA) { if ($setB.Contains($t)) { $inter++ } }
    $inter / ($setA.Count + $setB.Count - $inter)
}

# Reading-level name of the HWiNFO side: the reading label, with the sensor label only when the
# reading name is generic.
function Get-HwMatchName {
    [CmdletBinding()]
    param($Reading)
    if ($Reading.ReadingName -match '^(Temperature|Voltage|Clock|Fan|Usage|Load|Power|Current)$') {
        return "$($Reading.SensorName) $($Reading.ReadingName)"
    }
    [string]$Reading.ReadingName
}

function Format-SensorValue {
    param($Value, [string]$Unit)
    if ($null -eq $Value) { return 'null' }
    $text = '{0:G6}' -f [double]$Value
    if ($Unit) { return "$text $Unit" }
    $text
}

function Get-SortKey {
    # An invariant text for a value, so equal readings in a different input order still sort alike.
    param($Value)
    if ($null -eq $Value) { return '' }
    ([double]$Value).ToString('R', [System.Globalization.CultureInfo]::InvariantCulture)
}

# ---------------------------------------------------------------- comparison
function Compare-SensorValues {
    <# Verdict for one matched pair: 'close', 'DIFFERS', 'no value' or 'units differ'. Both values are converted to the canonical unit first. #>
    [CmdletBinding()]
    param($HwValue, $HwUnit, $LhmValue, $LhmUnit, [string]$Family)
    if ($HwUnit.Dimension -ne $LhmUnit.Dimension) { return 'units differ' }
    if ($null -eq $HwValue -or $null -eq $LhmValue) { return 'no value' }
    $a = [double]$HwValue * $HwUnit.Factor + $HwUnit.Offset
    $b = [double]$LhmValue * $LhmUnit.Factor + $LhmUnit.Offset
    # The absolute tolerance is in the canonical unit of the family.
    $allowed = [math]::Max($script:Tolerance[$Family], $script:RelativeTolerance * [math]::Max([math]::Abs($a), [math]::Abs($b)))
    if ([math]::Abs($a - $b) -le $allowed) { return 'close' }
    'DIFFERS'
}

function Get-OrdinalComparison {
    # Builds the Comparison[object] that orders candidate pairs: score descending, then ordinal names.
    [System.Comparison[object]] {
        param($x, $y)
        $c = $y.Score.CompareTo($x.Score)
        if ($c -ne 0) { return $c }
        foreach ($k in 'HwName', 'HwSensor', 'HwKey', 'LhmName', 'LhmKey') {
            $c = [string]::CompareOrdinal([string]$x.$k, [string]$y.$k)
            if ($c -ne 0) { return $c }
        }
        0
    }
}

function Select-SensorPairs {
    <#
    Deterministic global assignment inside one component: every candidate pair of one family above
    the threshold is scored, the pairs are sorted by score (descending, ties by ordinal names and
    values) and taken from the top while both readings are still free. The result does not depend
    on the order of the inputs. Returns the chosen pairs.
    #>
    [CmdletBinding()]
    param([object[]]$Hw, [object[]]$Lhm)
    $hwItems = for ($i = 0; $i -lt $Hw.Count; $i++) {
        $r = $Hw[$i]
        [pscustomobject]@{ Index = $i; Reading = $r; Family = $script:HwFamily[[string]$r.Type]; Name = (Get-HwMatchName $r) }
    }
    $lhmItems = for ($j = 0; $j -lt $Lhm.Count; $j++) {
        $r = $Lhm[$j]
        [pscustomobject]@{ Index = $j; Reading = $r; Family = $script:LhmFamily[[string]$r.SensorType]; Name = "$($r.Hardware) $($r.Name)" }
    }
    $hwTokens = @{}; foreach ($h in $hwItems) { $hwTokens[$h.Index] = Get-Tokens $h.Name }
    $lhmTokens = @{}; foreach ($l in $lhmItems) { $lhmTokens[$l.Index] = Get-Tokens $l.Name }
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($h in $hwItems) {
        if (-not $h.Family) { continue }
        foreach ($l in $lhmItems) {
            if ($l.Family -ne $h.Family) { continue }
            $score = Get-Jaccard -A $hwTokens[$h.Index] -B $lhmTokens[$l.Index]
            if ($score -lt $script:MatchThreshold) { continue }
            $candidates.Add([pscustomobject]@{
                Score = $score; Hw = $h; Lhm = $l
                HwName = $h.Name; HwSensor = [string]$h.Reading.SensorName
                HwKey = "$($h.Reading.ReadingName)|$($h.Reading.Type)|$($h.Reading.Unit)|$(Get-SortKey $h.Reading.Value)"
                LhmName = $l.Name
                LhmKey = "$($l.Reading.SensorId)|$($l.Reading.SensorType)|$(Get-SortKey $l.Reading.Value)"
            })
        }
    }
    $candidates.Sort((Get-OrdinalComparison))
    $hwUsed = [System.Collections.Generic.HashSet[int]]::new()
    $lhmUsed = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($c in $candidates) {
        if ($hwUsed.Contains($c.Hw.Index) -or $lhmUsed.Contains($c.Lhm.Index)) { continue }
        [void]$hwUsed.Add($c.Hw.Index); [void]$lhmUsed.Add($c.Lhm.Index)
        $c
    }
}

function Get-OrdinalSorted {
    # Ordinal (culture-independent) sort of strings, so the report is the same on every machine.
    param([string[]]$Text)
    $a = [string[]]@($Text)
    [array]::Sort($a, [System.StringComparer]::Ordinal)
    $a
}

function Add-ToGroup {
    param([hashtable]$Table, [string]$Key, $Item)
    if (-not $Table.ContainsKey($Key)) { $Table[$Key] = [System.Collections.Generic.List[object]]::new() }
    $Table[$Key].Add($Item)
}

function Get-SensorComparison {
    <#
    Compares an LHM dump with a HWiNFO snapshot. Returns an object with the report lines (Lines,
    without a generation timestamp, so the same inputs give the same lines) and the totals.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Lhm, [Parameter(Mandatory)]$Hwinfo)

    $hwReadings = @($Hwinfo.Readings)
    $lhmReadings = @($Lhm.readings)
    $hwByComponent = @{}
    foreach ($r in $hwReadings) { Add-ToGroup $hwByComponent (Get-HwinfoComponent $r) $r }
    $lhmByComponent = @{}
    foreach ($r in $lhmReadings) { Add-ToGroup $lhmByComponent (Get-LhmComponent $r) $r }
    $allComponents = [System.Collections.Generic.List[string]]::new()
    foreach ($c in ($script:ComponentOrder + 'Other')) {
        if ($hwByComponent.ContainsKey($c) -or $lhmByComponent.ContainsKey($c)) { $allComponents.Add($c) }
    }

    $pollTime = 'n/a'
    if ($null -ne $Hwinfo.PollTime -and [double]$Hwinfo.PollTime -gt 0) {
        $pollTime = [DateTimeOffset]::FromUnixTimeSeconds([int64]$Hwinfo.PollTime).ToString('u')
    }
    $hwVersion = 'n/a'
    if ($null -ne $Hwinfo.Version) { $hwVersion = "$($Hwinfo.Version).$($Hwinfo.Revision)" }
    # ConvertFrom-Json turns an ISO timestamp into a DateTime on PowerShell 7 and keeps the text on 5.1.
    $captured = $Lhm.generatedUtc
    if ($captured -is [datetime]) { $captured = $captured.ToUniversalTime().ToString('O') }
    $hwSensors = @($hwReadings | ForEach-Object { [string]$_.SensorName } | Sort-Object -Unique).Count

    $report = [System.Collections.Generic.List[string]]::new()
    $report.Add('## Sources')
    $report.Add('')
    $report.Add('| | LHM (Wtf.Collector dump) | HWiNFO64 shared memory |')
    $report.Add('|---|---|---|')
    $report.Add("| Capture | $captured | $pollTime |")
    $report.Add("| Version | LHM $($Lhm.lhmVersion) | $hwVersion |")
    $report.Add("| Elevated | $($Lhm.elevated) | n/a (reads what HWiNFO publishes) |")
    $report.Add("| Items | $($Lhm.hardwareCount) hardware, $($Lhm.sensorCount) sensors | $hwSensors sensors, $($hwReadings.Count) readings |")
    $report.Add("| Collector cost | $($Lhm.elapsedMs) ms wall, $($Lhm.processCpuMs) ms CPU, $($Lhm.workingSetMb) MB working set | (docs/performance.md has the 1.x baselines) |")
    $report.Add('')
    $report.Add('Values are a point-in-time snapshot on each side; the two poll at different instants,')
    $report.Add('so small differences are expected. A pair is close when the values, converted to one')
    $report.Add('unit, differ by at most max(absolute tolerance of the family, 2% of the larger value).')
    $report.Add('LHM carries no unit per sensor: units follow its sensor type (Temperature C, Voltage V,')
    $report.Add('Fan RPM, Clock MHz, Power W, Load %, Current A, Data GB, SmallData MB, Throughput bytes/s).')
    $report.Add('A pair whose units cannot be reconciled is reported as "units differ", not as a difference.')
    $report.Add('')

    $summary = [System.Collections.Generic.List[string]]::new()
    $sections = [System.Collections.Generic.List[string]]::new()
    $totals = [ordered]@{ Matched = 0; Close = 0; Differ = 0; UnitsDiffer = 0; NoValue = 0; HwOnly = 0; LhmOnly = 0; Virtual = 0 }

    foreach ($comp in $allComponents) {
        $title = if ($comp -eq 'Other') { 'Other (unclassified)' } else { $comp }
        $hwList = @($hwByComponent[$comp]); $lhmList = @($lhmByComponent[$comp])
        $sec = [System.Collections.Generic.List[string]]::new()
        $sec.Add("## $title")
        $sec.Add('')
        # Pass 1: family counts side by side.
        $rows = [System.Collections.Generic.List[string]]::new()
        foreach ($f in $script:Families) {
            $h = @($hwList | Where-Object { $script:HwFamily[[string]$_.Type] -eq $f }).Count
            $l = @($lhmList | Where-Object { $script:LhmFamily[[string]$_.SensorType] -eq $f }).Count
            if ($h -gt 0 -or $l -gt 0) { $rows.Add("| $f | $h | $l |") }
        }
        if ($rows.Count -gt 0) {
            $sec.Add('| Family | HWiNFO | LHM |')
            $sec.Add('|---|---|---|')
            $sec.AddRange($rows)
            $sec.Add('')
        }
        # Pass 2: deterministic global assignment inside each family.
        $pairs = @(Select-SensorPairs -Hw $hwList -Lhm $lhmList)
        $pairList = [System.Collections.Generic.List[object]]::new()
        foreach ($p in $pairs) { $pairList.Add($p) }
        $pairList.Sort([System.Comparison[object]] {
            param($x, $y)
            $c = [array]::IndexOf($script:Families, $x.Hw.Family).CompareTo([array]::IndexOf($script:Families, $y.Hw.Family))
            if ($c -ne 0) { return $c }
            foreach ($k in 'HwName', 'HwSensor', 'HwKey', 'LhmName', 'LhmKey') {
                $c = [string]::CompareOrdinal([string]$x.$k, [string]$y.$k)
                if ($c -ne 0) { return $c }
            }
            0
        })
        $matched = [System.Collections.Generic.List[string]]::new()
        $hwUsed = [System.Collections.Generic.HashSet[int]]::new()
        $lhmUsed = [System.Collections.Generic.HashSet[int]]::new()
        $close = 0; $diff = 0; $unitsDiffer = 0; $noValue = 0
        foreach ($p in $pairList) {
            [void]$hwUsed.Add($p.Hw.Index); [void]$lhmUsed.Add($p.Lhm.Index)
            $hr = $p.Hw.Reading; $lr = $p.Lhm.Reading
            $hu = Resolve-HwinfoUnit -Family $p.Hw.Family -Unit ([string]$hr.Unit)
            $lu = Resolve-LhmUnit -SensorType ([string]$lr.SensorType)
            $verdict = Compare-SensorValues -HwValue $hr.Value -HwUnit $hu -LhmValue $lr.Value -LhmUnit $lu -Family $p.Hw.Family
            switch ($verdict) { 'close' { $close++ } 'DIFFERS' { $diff++ } 'units differ' { $unitsDiffer++ } 'no value' { $noValue++ } }
            $matched.Add("| $($p.HwName) ($($hr.Type), $($hr.Unit)) | $($lr.Hardware) / $($lr.Name) ($($lr.SensorType)) | $(Format-SensorValue $hr.Value $hu.Label) | $(Format-SensorValue $lr.Value $lu.Label) | $verdict |")
        }
        if ($matched.Count -gt 0) {
            $sec.Add('| HWiNFO reading | LHM sensor | HWiNFO value | LHM value | Verdict |')
            $sec.Add('|---|---|---|---|---|')
            $sec.AddRange($matched)
            $sec.Add('')
        }
        # Pass 3: the gaps, per side, in a fixed order.
        $hwOnly = [System.Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $hwList.Count; $i++) {
            if ($hwUsed.Contains($i)) { continue }
            $h = $hwList[$i]
            $hwOnly.Add("- $($h.SensorName) / $($h.ReadingName) ($($h.Type), $($h.Unit)): $($h.Value)")
        }
        $hwOnlyLines = [System.Collections.Generic.List[string]]::new()
        foreach ($x in (Get-OrdinalSorted $hwOnly)) { $hwOnlyLines.Add($x) }
        $lhmOnlyLines = [System.Collections.Generic.List[string]]::new()
        $virtualCount = 0
        $lhmOnly = [System.Collections.Generic.List[string]]::new()
        for ($i = 0; $i -lt $lhmList.Count; $i++) {
            if ($lhmUsed.Contains($i)) { continue }
            $l = $lhmList[$i]
            if ($comp -eq 'Network' -and $l.Hardware -match $script:VirtualAdapter) { $virtualCount++; continue }
            $lhmOnly.Add("- $($l.Hardware) / $($l.Name) ($($l.SensorType)): $(Format-SensorValue $l.Value '')")
        }
        foreach ($x in (Get-OrdinalSorted $lhmOnly)) { $lhmOnlyLines.Add($x) }
        if ($hwOnlyLines.Count -gt 0) {
            $sec.Add("### Only in HWiNFO ($($hwOnlyLines.Count))")
            $sec.Add('')
            $sec.AddRange($hwOnlyLines)
            $sec.Add('')
        }
        if ($lhmOnlyLines.Count -gt 0 -or $virtualCount -gt 0) {
            $sec.Add("### Only in LHM ($($lhmOnlyLines.Count))")
            $sec.Add('')
            $sec.AddRange($lhmOnlyLines)
            if ($virtualCount -gt 0) {
                $sec.Add("- (+ $virtualCount virtual network adapters, filtered by the 2.0 data model)")
            }
            $sec.Add('')
        }
        $totals.Matched += $matched.Count; $totals.Close += $close; $totals.Differ += $diff
        $totals.UnitsDiffer += $unitsDiffer; $totals.NoValue += $noValue
        $totals.HwOnly += $hwOnlyLines.Count; $totals.LhmOnly += $lhmOnlyLines.Count; $totals.Virtual += $virtualCount
        $summary.Add("| $title | $($hwList.Count) | $($lhmList.Count) | $($matched.Count) | $close | $diff | $unitsDiffer | $($hwOnlyLines.Count) | $($lhmOnlyLines.Count + $virtualCount) |")
        $sections.AddRange($sec)
    }

    $report.Add('## Summary')
    $report.Add('')
    $report.Add('| Component | HWiNFO readings | LHM sensors | Matched | Close | Differ | Units differ | HWiNFO-only | LHM-only |')
    $report.Add('|---|---|---|---|---|---|---|---|---|')
    $report.AddRange($summary)
    $report.Add('')
    $report.Add("**Totals:** $($totals.Matched) matched pairs ($($totals.Close) close, $($totals.Differ) differ beyond tolerance, " +
                "$($totals.UnitsDiffer) with units that differ, $($totals.NoValue) without a value), " +
                "$($totals.HwOnly) readings only HWiNFO has, $($totals.LhmOnly) sensors only LHM has (+ $($totals.Virtual) virtual adapters).")
    $report.Add('')
    $report.AddRange($sections)

    [pscustomobject]@{ Lines = $report.ToArray(); Summary = $summary.ToArray(); Totals = [pscustomobject]$totals }
}

Export-ModuleMember -Function Get-SensorComparison, Get-LhmComponent, Get-HwinfoComponent, Test-IntegratedGpu, Resolve-HwinfoUnit, Resolve-LhmUnit, Compare-SensorValues
