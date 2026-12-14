<#
.SYNOPSIS
Compares an LHM sensor dump (from Wtf.Collector --out) with the readings HWiNFO64 currently
publishes to shared memory, reading by reading: coverage per component, matched values and
their differences, and the readings only one source has.

.DESCRIPTION
Phase 1 evidence for the 2.0 sensor-source decision (docs/roadmap.md, "Prototype and decision").
The two sources name the same quantities differently and cover different hardware, so the
comparison works in three passes per component (CPU, GPUs, board, memory, SSD, add-on devices,
network adapters):

1. Side-by-side counts by reading family (temperature, voltage, fan, clock, power, load,
   current, data-like, timing) - where coverage differs, the gap is visible at a glance.
2. A conservative automatic match inside each family: readings whose normalized names share
   enough words are paired, and their values compared with a per-family tolerance (the two
   sources poll at different instants, so small differences are expected, especially under
   load). Pairs are reported with their difference; a pair outside tolerance is flagged.
3. The readings no match was found for, on either side - the gaps a 2.0 install would notice,
   and (for LHM) the virtual network adapters the 2.0 data model will filter out.

HWiNFO must be running with shared memory enabled (Settings > "Shared Memory Support"); the
snapshot is read once through src/scripts/HWiNFO.psm1, the same reader the 1.x collector uses.
The LHM dump is a point-in-time snapshot, so values drift a little against the live HWiNFO
readings; the report header records both capture times for that reason.

LHM carries no unit per sensor (units follow its sensor type: Temperature C, Voltage V,
Fan RPM, Clock MHz, Power W, Load %, Current A); the report says so rather than guessing.

.EXAMPLE
.\tools\Compare-SensorSources.ps1 -LhmDump $env:TEMP\wtfa-lhm-dump-elevated.json
Writes the report next to the dump (sensor-comparison.md) and prints the summary.

.EXAMPLE
.\tools\Compare-SensorSources.ps1 -LhmDump dump.json -HwinfoOut hwinfo.json -ReportOut report.md
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$LhmDump,      # Wtf.Collector JSON dump (elevated run recommended)
    [string]$HwinfoOut,                          # optional: save the HWiNFO snapshot as JSON too
    [string]$ReportOut                           # default: sensor-comparison.md next to the dump
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath $LhmDump)) { throw "LHM dump not found: $LhmDump" }
if (-not $ReportOut) { $ReportOut = Join-Path (Split-Path -Parent $LhmDump) 'sensor-comparison.md' }

Import-Module (Join-Path $repo 'src\scripts\HWiNFO.psm1') -Force
$lhm = Get-Content -LiteralPath $LhmDump -Raw | ConvertFrom-Json
$hwSnap = Get-HwinfoSnapshot
$hwReadings = $hwSnap.Readings

if ($HwinfoOut) {
    $hwSnap.Readings | Select-Object SensorName, SensorNameOrig, ReadingName, ReadingNameOrig, Type, Unit, Value |
        ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $HwinfoOut -Encoding utf8
}

# ---------------------------------------------------------------- families
# HWiNFO reading type -> family; LHM sensor type -> family. Families are the equivalence
# classes the automatic match works inside (docs/roadmap.md phase 2 lists the same split).
$hwFamily = @{ temp = 'Temperature'; volt = 'Voltage'; fan = 'Fan'; clock = 'Clock'; power = 'Power';
               usage = 'Load'; current = 'Current'; other = 'Data-like' }
$lhmFamily = @{ Temperature = 'Temperature'; Voltage = 'Voltage'; Fan = 'Fan'; Clock = 'Clock'; Power = 'Power';
                 Load = 'Load'; Current = 'Current'; Control = 'Control'; Data = 'Data-like'; Throughput = 'Data-like';
                 Level = 'Data-like'; SmallData = 'Data-like'; Factor = 'Data-like'; Timing = 'Timing' }
# Per-family tolerance for a "close" pair: the two sources poll at different instants.
$tolerance = @{ Temperature = 2.0; Voltage = 0.02; Fan = 5.0; Clock = 2.0; Power = 0.05;
                Load = 5.0; Current = 0.05; 'Data-like' = 0.10; Control = 0.10; Timing = 0.10 }

# ---------------------------------------------------------------- components
# Canonical components, matched by name pattern on each side. Order matters: first match wins.
$components = @(
    [pscustomobject]@{ Name = 'CPU';             Hwinfo = '^CPU \[#\d+\]';                 Lhm = '^(AMD Ryzen|Intel|12th Gen|13th Gen|AMD .*Processor)' },
    [pscustomobject]@{ Name = 'GPU (discrete)';  Hwinfo = '^dGPU';                         Lhm = '^NVIDIA GeForce|^AMD Radeon RX' },
    [pscustomobject]@{ Name = 'GPU (integrated)'; Hwinfo = '^iGPU';                        Lhm = '^AMD Radeon\(TM\) Graphics|^Intel.*Arc' },
    [pscustomobject]@{ Name = 'System Memory';   Hwinfo = '^System: ASUS';                 Lhm = '^(Total Memory|Virtual Memory)$' },
    [pscustomobject]@{ Name = 'Board';           Hwinfo = '^ASUS ROG STRIX';               Lhm = '^Nuvoton|^NCT\d|^ITE|^Astek|^Winbond' },
    [pscustomobject]@{ Name = 'Memory';          Hwinfo = '^DDR\d DIMM';                   Lhm = '^(G Skill Intl|Kingston|Corsair|Crucial|Samsung|TeamGroup|Patriot) .*\(#\d+\)' },
    [pscustomobject]@{ Name = 'SSD';             Hwinfo = '^(Drive|S\.M\.A\.R\.T\.)';      Lhm = '^(Samsung SSD|NVMe|WD |Crucial|Kingston|Micron|SK hynix)' },
    [pscustomobject]@{ Name = 'OCTO';            Hwinfo = '^Aqua Computer Octo';           Lhm = '^OCTO' },
    [pscustomobject]@{ Name = 'WireView Pro';    Hwinfo = '^Thermal Grizzly WireView';     Lhm = '^WireView' },
    [pscustomobject]@{ Name = 'Network';         Hwinfo = '^Network:';                     Lhm = '(Wi-Fi|Ethernet|Local Area Connection|Bluetooth|Wireless|802\.11)' }
)
# LHM network adapters that are Windows filter/virtual bindings, not hardware: the 2.0 data
# model filters these (phase 2); they are listed but never counted as a coverage gap.
$virtualAdapter = 'QoS Packet Scheduler|WFP |Native WiFi Filter|Kernel Debugger|Miniport|Loopback|Pseudo|WAN Miniport|Radio Network Driver|Microsoft Wi-Fi Direct'

# The two sources split names differently ("Fan1" vs "Fan 1", "Core 0" vs "Core #1",
# "Bus Clock" vs "Bus Speed"); tokens are split at letter/digit boundaries and a few
# synonyms are mapped to one word before comparing.
$nameAliases = @{ speed = 'clock'; temperature = 'core'; ratio = 'factor' }

function Get-Tokens {
    param([string]$Text)
    $t = $Text.ToLower() -replace '([^a-z0-9])(\d)', '$1 $2' -replace '([a-z])(\d)', '$1 $2' -replace '(\d)([^a-z0-9])', '$1 $2'
    $t = $t -replace '[^a-z0-9.]+', ' '
    @($t -split '\s+' | Where-Object { $_ -match '[a-z0-9]' -and $_ -notin 'the', 'of', 'and', 'for' } |
        ForEach-Object { if ($nameAliases.ContainsKey($_)) { $nameAliases[$_] } else { $_ } } |
        Sort-Object -Unique)
}

function Get-Jaccard {
    param([string[]]$A, [string[]]$B)
    $setA = [System.Collections.Generic.HashSet[string]]::new([string[]]$A)
    $setB = [System.Collections.Generic.HashSet[string]]::new([string[]]$B)
    if ($setA.Count -eq 0 -or $setB.Count -eq 0) { return 0.0 }
    $inter = 0
    foreach ($t in $setA) { if ($setB.Contains($t)) { $inter++ } }
    $inter / ($setA.Count + $setB.Count - $inter)
}

# Reading-level name of each side (HWiNFO: reading label, sensor label only when the reading
# name is generic; LHM: sensor name). Used for the automatic match.
function Get-HwMatchName {
    param($Reading)
    if ($Reading.ReadingName -match '^(Temperature|Voltage|Clock|Fan|Usage|Load|Power|Current)$') {
        return "$($Reading.SensorName) $($Reading.ReadingName)"
    }
    return $Reading.ReadingName
}

$hwByComponent = @{}
foreach ($r in $hwReadings) {
    $c = $components | Where-Object { $r.SensorName -match $_.Hwinfo } | Select-Object -First 1
    $key = if ($c) { $c.Name } else { 'Other' }
    if (-not $hwByComponent.ContainsKey($key)) { $hwByComponent[$key] = [System.Collections.Generic.List[object]]::new() }
    $hwByComponent[$key].Add($r)
}
$lhmByComponent = @{}
foreach ($r in $lhm.readings) {
    $c = $components | Where-Object { $r.Hardware -match $_.Lhm } | Select-Object -First 1
    $key = if ($c) { $c.Name } else { 'Other' }
    if (-not $lhmByComponent.ContainsKey($key)) { $lhmByComponent[$key] = [System.Collections.Generic.List[object]]::new() }
    $lhmByComponent[$key].Add($r)
}
$allComponents = [System.Collections.Generic.List[string]]::new()
foreach ($c in $components) {
    if (($hwByComponent.ContainsKey($c.Name) -and $hwByComponent[$c.Name].Count -gt 0) -or
        ($lhmByComponent.ContainsKey($c.Name) -and $lhmByComponent[$c.Name].Count -gt 0)) { $allComponents.Add($c.Name) }
}
foreach ($key in (@($hwByComponent.Keys) + @($lhmByComponent.Keys) | Sort-Object -Unique)) {
    if ($key -eq 'Other' -and (($hwByComponent.ContainsKey('Other') -and $hwByComponent['Other'].Count -gt 0) -or
                               ($lhmByComponent.ContainsKey('Other') -and $lhmByComponent['Other'].Count -gt 0))) {
        $allComponents.Add('Other')
    }
}

$report = [System.Collections.Generic.List[string]]::new()
$report.Add('# Sensor source comparison: LHM vs HWiNFO')
$report.Add('')
$report.Add("Generated $((Get-Date).ToString('u')) by tools/Compare-SensorSources.ps1 (phase 1 evidence, docs/roadmap.md).")
$report.Add('')
$report.Add('## Sources')
$report.Add('')
$report.Add('| | LHM (Wtf.Collector dump) | HWiNFO64 shared memory |')
$report.Add('|---|---|---|')
$report.Add("| Capture | $($lhm.generatedUtc) | $([DateTimeOffset]::FromUnixTimeSeconds($hwSnap.PollTime).ToString('u')) |")
$report.Add("| Version | LHM $($lhm.lhmVersion) | $($hwSnap.Version).$($hwSnap.Revision) |")
$report.Add("| Elevated | $($lhm.elevated) | n/a (reads what HWiNFO publishes) |")
$report.Add("| Items | $($lhm.hardwareCount) hardware, $($lhm.sensorCount) sensors | $(@($hwReadings | Select-Object -Property SensorName -Unique).Count) sensors, $($hwReadings.Count) readings |")
$report.Add("| Collector cost | $($lhm.elapsedMs) ms wall, $($lhm.processCpuMs) ms CPU, $($lhm.workingSetMb) MB working set | (docs/performance.md has the 1.x baselines) |")
$report.Add('')
$report.Add('Values are a point-in-time snapshot on each side; the two poll at different instants,')
$report.Add('so small differences are expected (tolerances per family are listed in the script).')
$report.Add('LHM carries no unit per sensor: units follow its sensor type (Temperature C, Voltage V,')
$report.Add('Fan RPM, Clock MHz, Power W, Load %, Current A).')
$report.Add('')

$summary = [System.Collections.Generic.List[string]]::new()
$sections = [System.Collections.Generic.List[string]]::new()
$totalMatched = 0; $totalClose = 0; $totalDiff = 0; $totalHwOnly = 0; $totalLhmOnly = 0; $totalVirtual = 0
$families = @('Temperature', 'Voltage', 'Fan', 'Clock', 'Power', 'Load', 'Current', 'Data-like', 'Control', 'Timing')

foreach ($comp in $allComponents) {
    $title = if ($comp -eq 'Other') { 'Other (unclassified)' } else { $comp }
    $hwList = @($hwByComponent[$comp]); $lhmList = @($lhmByComponent[$comp])
    $sec = [System.Collections.Generic.List[string]]::new()
    $sec.Add("## $title")
    $sec.Add('')
    # Pass 1: family counts side by side.
    $rows = [System.Collections.Generic.List[string]]::new()
    foreach ($f in $families) {
        $h = @($hwList | Where-Object { $hwFamily[$_.Type] -eq $f }).Count
        $l = @($lhmList | Where-Object { $lhmFamily[[string]$_.SensorType] -eq $f }).Count
        if ($h -gt 0 -or $l -gt 0) { $rows.Add("| $f | $h | $l |") }
    }
    if ($rows.Count -gt 0) {
        $sec.Add('| Family | HWiNFO | LHM |')
        $sec.Add('|---|---|---|')
        $sec.AddRange($rows)
        $sec.Add('')
    }
    # Pass 2: conservative automatic match inside each family.
    $matched = [System.Collections.Generic.List[string]]::new()
    $hwUnmatched = [System.Collections.Generic.List[object]]::new()
    $lhmUsed = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($h in $hwList) {
        $hFam = $hwFamily[$h.Type]
        $best = $null; $bestScore = 0.0; $bestIdx = -1
        for ($i = 0; $i -lt $lhmList.Count; $i++) {
            if ($lhmUsed.Contains($i)) { continue }
            $l = $lhmList[$i]
            if ($lhmFamily[[string]$l.SensorType] -ne $hFam) { continue }
            $score = Get-Jaccard -A (Get-Tokens (Get-HwMatchName $h)) -B (Get-Tokens "$($l.Hardware) $($l.Name)")
            if ($score -gt $bestScore) { $bestScore = $score; $best = $l; $bestIdx = $i }
        }
        if ($best -and $bestScore -ge 0.34) {
            [void]$lhmUsed.Add($bestIdx)
            $delta = if ($null -ne $h.Value -and $null -ne $best.Value) { [math]::Abs($h.Value - $best.Value) } else { $null }
            $tol = $tolerance[$hFam]
            $verdict = if ($null -eq $delta) { 'no value' }
                       elseif ($delta -le [math]::Max($tol, [math]::Abs($h.Value) * 0.02)) { 'close' }
                       else { 'DIFFERS' }
            $val = "{0:G6}" -f $h.Value; $lval = if ($null -eq $best.Value) { 'null' } else { "{0:G6}" -f $best.Value }
            $matched.Add("| $(Get-HwMatchName $h) ($($h.Type), $($h.Unit)) | $($best.Hardware) / $($best.Name) ($($best.SensorType)) | $val | $lval | $verdict |")
        } else {
            $hwUnmatched.Add($h)
        }
    }
    $lhmUnmatched = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $lhmList.Count; $i++) {
        if (-not $lhmUsed.Contains($i)) { $lhmUnmatched.Add($lhmList[$i]) }
    }
    if ($matched.Count -gt 0) {
        $sec.Add('| HWiNFO reading | LHM sensor | HWiNFO value | LHM value | Verdict |')
        $sec.Add('|---|---|---|---|---|')
        $sec.AddRange($matched)
        $sec.Add('')
    }
    # Pass 3: the gaps, per side.
    $hwOnlyLines = [System.Collections.Generic.List[string]]::new()
    foreach ($h in $hwUnmatched) {
        $hwOnlyLines.Add("- $($h.SensorName) / $($h.ReadingName) ($($h.Type), $($h.Unit)): $($h.Value)")
    }
    $lhmOnlyLines = [System.Collections.Generic.List[string]]::new()
    $virtualCount = 0
    foreach ($l in $lhmUnmatched) {
        if ($comp -eq 'Network' -and $l.Hardware -match $virtualAdapter) { $virtualCount++; continue }
        $lval = if ($null -eq $l.Value) { 'null' } else { "{0:G6}" -f $l.Value }
        $lhmOnlyLines.Add("- $($l.Hardware) / $($l.Name) ($($l.SensorType)): $lval")
    }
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
    $close = @($matched | Where-Object { $_ -match '\| close \|$' }).Count
    $diff = @($matched | Where-Object { $_ -match '\| DIFFERS \|$' }).Count
    $totalMatched += $matched.Count; $totalClose += $close; $totalDiff += $diff
    $totalHwOnly += $hwOnlyLines.Count; $totalLhmOnly += $lhmOnlyLines.Count; $totalVirtual += $virtualCount
    $summary.Add("| $title | $($hwList.Count) | $($lhmList.Count) | $($matched.Count) | $close | $diff | $($hwOnlyLines.Count) | $($lhmOnlyLines.Count + $virtualCount) |")
    $sections.AddRange($sec)
}

$report.Add('## Summary')
$report.Add('')
$report.Add('| Component | HWiNFO readings | LHM sensors | Matched | Close | Differ | HWiNFO-only | LHM-only |')
$report.Add('|---|---|---|---|---|---|---|---|')
$report.AddRange($summary)
$report.Add('')
$report.Add("**Totals:** $($totalMatched) matched pairs ($totalClose close, $totalDiff differ beyond tolerance), " +
            "$totalHwOnly readings only HWiNFO has, $totalLhmOnly sensors only LHM has (+ $totalVirtual virtual adapters).")
$report.Add('')
$report.AddRange($sections)

$report | Set-Content -LiteralPath $ReportOut -Encoding utf8
Write-Host "Report written to $ReportOut"
Write-Host "Matched: $totalMatched (close $totalClose, differ $totalDiff) | HWiNFO-only: $totalHwOnly | LHM-only: $totalLhmOnly (+ $totalVirtual virtual adapters)"
foreach ($line in $summary) { Write-Host $line }