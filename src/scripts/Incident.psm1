# Incident analysis for Get-IncidentReport.ps1: event categories, rule-based findings and
# redaction. Pure functions (no I/O) so the rules are unit-tested.
#
# Wording rule: evidence states what was measured; inference says what it is "consistent with",
# never what "caused" it. Several findings can be true at once.
Set-StrictMode -Version 2

function Get-IncidentEventCategory {
    <# Category of a Windows event (Source + EventID) for crash investigation. #>
    param([string]$Source, [string]$EventId)
    switch -Regex ($Source) {
        '^(nvlddmkm|amdkmdag|amdwddmg|igfx|igfxn)$' { return 'gpu-driver' }
        '^Display$' { return 'gpu-timeout' }
        '^Microsoft-Windows-WHEA-Logger$' { return 'hardware-error' }
        '^Microsoft-Windows-Kernel-Power$' { if ($EventId -eq '41') { return 'unexpected-restart' } else { return 'power' } }
        '^EventLog$' { if ($EventId -eq '6008') { return 'unexpected-restart' } elseif ($EventId -in '6005', '6006') { return 'boot-shutdown' } else { return 'other' } }
        '^Microsoft-Windows-Kernel-General$' { if ($EventId -in '12', '13') { return 'boot-shutdown' } else { return 'other' } }
        '^User32$' { if ($EventId -eq '1074') { return 'planned-shutdown' } else { return 'other' } }
        '^Application Error$' { return 'app-crash' }
        '^Application Hang$' { return 'app-hang' }
        '^(Microsoft-Windows-WER-SystemErrorReporting|BugCheck)$' { return 'bugcheck' }
        default { return 'other' }
    }
}

function New-Finding([string]$Severity, [string]$Title, [string[]]$Evidence, [string]$Inference, [string[]]$NextSteps) {
    [pscustomobject]([ordered]@{ Severity = $Severity; Title = $Title; Evidence = @($Evidence); Inference = $Inference; NextSteps = @($NextSteps) })
}

function Get-IncidentFindings {
    <#
    .SYNOPSIS
    Rule-based findings from collected incident data. Input (all optional):
      Events      : objects with Time, Source, EventID, Category, Message
      Metrics     : hashtable of measured values (gpu_temp_max_c, gpu_hotspot_max_c, gpu_memjunction_max_c,
                    cpu_temp_max_c, board_12v_min_v, gpu_12v_min_v, commit_max_pct, vram_max_pct,
                    pcie_under_load, pcie_other, wireview_pin_max_a, gpu_power_max_w, gpu_power_limit_w,
                    gpu_slowdown_c, cpu_throttle_pct, gpu_thermal_limit_pct)
      CoveragePct : share of the window with telemetry (the lowest of the sources)
      Coverage    : per-source detail lines for the evidence, e.g. "HWiNFO: 62% (largest gap 300 s)"
      Restarted   : $true when Windows uptime reset in or right after the window
      Changes     : objects with Time, Title, Text (configuration changes before the incident)
      QueryFailed : names of queries that FAILED: their values are unknown, not absent
      Truncated   : what hit a row limit, e.g. @{ events = 500 }: more existed than were read
      Attribution : metric key -> which sensor/GPU it came from (shown with the evidence)
    Returns findings (Severity: high / medium / info) most important first.
    #>
    param([object[]]$Events = @(), [hashtable]$Metrics = @{}, $CoveragePct, [string[]]$Coverage = @(), [bool]$Restarted = $false, [object[]]$Changes = @(),
          [string[]]$QueryFailed = @(), [hashtable]$Truncated = @{}, [hashtable]$Attribution = @{})
    $f = New-Object Collections.Generic.List[object]
    $m = $Metrics
    function Has([string]$k) { $m.ContainsKey($k) -and $null -ne $m[$k] }
    $byCat = @{}; foreach ($e in $Events) { $c = $e.Category; if (-not $byCat.ContainsKey($c)) { $byCat[$c] = @() }; $byCat[$c] += $e }
    function Ev([string]$c) { if ($byCat.ContainsKey($c)) { @($byCat[$c]) } else { @() } }
    $attr = $Attribution
    function Src([string]$k) { if ($attr.ContainsKey($k) -and $attr[$k]) { " ($($attr[$k]))" } else { '' } }
    function Fmt($e) { '{0:HH:mm:ss} {1} {2}: {3}' -f $e.Time, $e.Source, $e.EventID, ("$($e.Message)" -replace '\s+', ' ').Substring(0, [math]::Min(140, ("$($e.Message)" -replace '\s+', ' ').Length)) }

    if ($QueryFailed.Count) {
        $f.Add((New-Finding 'medium' 'Some data could not be read' @("Queries that failed: $($QueryFailed -join ', ').") `
            'Those values are UNKNOWN, not normal: a finding that depends on them cannot be ruled out. This is a problem reading InfluxDB, not evidence about the PC.' `
            @('Check that InfluxDB is reachable and run the report again.')))
    }
    foreach ($k in @($Truncated.Keys | Sort-Object)) {
        $f.Add((New-Finding 'medium' "Not all $k were read" @("More than $($Truncated[$k]) $k in the window; only the first $($Truncated[$k]) are included.") `
            'Conclusions about these are based on part of the data.' @('Narrow the window (-Before/-After or -Start/-End) and run the report again.')))
    }
    if ($null -ne $CoveragePct -and $CoveragePct -lt 90) {
        $f.Add((New-Finding 'medium' 'Telemetry is incomplete for this window' @(@("Telemetry covered $CoveragePct% of the window (lowest source).") + $Coverage) `
            'Missing data limits every conclusion below: a problem may have happened while nothing was recorded.' `
            @('Check the Collector health row for that time (PC asleep, HWiNFO closed, InfluxDB outage).')))
    }
    $gpuEv = @(Ev 'gpu-driver') + @(Ev 'gpu-timeout')
    if ($gpuEv.Count) {
        $f.Add((New-Finding 'high' 'GPU driver fault or timeout' @($gpuEv | Select-Object -First 5 | ForEach-Object { Fmt $_ }) `
            'Consistent with the GPU hanging or the driver resetting it (TDR). Common causes: an unstable GPU overclock/undervolt, a driver bug, a game bug that hangs the GPU, or power delivery problems. The event alone does not say which.' `
            @('With a GPU overclock or undervolt: return to stock and retest.', 'At stock, if it happens at the same spot in a game: suspect the game/driver (try another driver, delete the shader cache, switch DX12/Vulkan).', 'Look at GPU clocks, power and 12 V just before the event.')))
    }
    $whea = @(Ev 'hardware-error')
    if ($whea.Count) {
        $f.Add((New-Finding 'high' 'Hardware errors reported (WHEA)' @($whea | Select-Object -First 5 | ForEach-Object { Fmt $_ }) `
            'Consistent with CPU, memory controller, fabric or PCIe instability; often seen with memory overclocks (EXPO/XMP), PBO/Curve Optimizer or FCLK settings. A single corrected error is not proof of a fault.' `
            @('Note which component the message names (Processor Core, Cache Hierarchy, PCI Express...).', 'Test at stock memory/CPU settings; run a memory stress test.')))
    }
    $restart = @(Ev 'unexpected-restart')
    if ($restart.Count -or $Restarted) {
        $other = @($Events | Where-Object { $_.Category -notin 'unexpected-restart', 'boot-shutdown', 'other', 'planned-shutdown' })
        $ev = @($restart | Select-Object -First 3 | ForEach-Object { Fmt $_ }); if ($Restarted) { $ev += 'Windows uptime reset (the PC restarted).' }
        $planned = @(Ev 'planned-shutdown')
        if ($planned.Count) {
            $f.Add((New-Finding 'info' 'Planned restart or shutdown' (@($planned | Select-Object -First 2 | ForEach-Object { Fmt $_ }) + $ev) 'A program or user requested the restart (User32 1074).' @()))
        } else {
            $inf = if ($other.Count) { 'An unexpected restart, together with the other events listed here.' } else { 'Consistent with a sudden power loss, a hard hang or a forced power-off: Windows logged nothing before restarting. The events alone do not say which.' }
            $f.Add((New-Finding 'high' 'Unexpected restart' $ev $inf @('Check the 12 V rails and GPU power in the last minute before the restart.', 'Check whether a crash dump exists in C:\Windows\Minidump.')))
        }
    }
    foreach ($k in 'board_12v_min_v', 'gpu_12v_min_v') {
        if ((Has $k) -and $m[$k] -gt 1 -and $m[$k] -lt 11.4) {
            $f.Add((New-Finding 'high' '12 V rail below the ATX limit' @("Lowest $(if ($k -like 'board*') { 'motherboard' } else { 'GPU' }) 12 V reading: $($m[$k]) V$(Src $k) (ATX minimum 11.4 V).") `
                'Consistent with a PSU, cable or connector struggling under load; this can cause black screens and restarts. Sensor accuracy varies by board.' `
                @('Check the PSU rating against peak GPU+CPU power; reseat or replace the GPU power cable.')))
        }
    }
    $hotRules = @(
        @{ K = 'gpu_hotspot_max_c'; L = 'GPU hot spot'; T = 100 }, @{ K = 'gpu_memjunction_max_c'; L = 'GPU memory junction'; T = 100 },
        @{ K = 'gpu_temp_max_c'; L = 'GPU core'; T = $(if (Has 'gpu_slowdown_c') { $m['gpu_slowdown_c'] } else { 88 }) }, @{ K = 'cpu_temp_max_c'; L = 'CPU'; T = 95 })
    foreach ($r in $hotRules) {
        if ((Has $r.K) -and $m[$r.K] -ge $r.T) {
            $f.Add((New-Finding 'medium' "$($r.L) temperature at its limit" @("Peak $($r.L) temperature: $($m[$r.K]) C$(Src $r.K) (limit used: $($r.T) C$(if ($r.K -eq 'gpu_temp_max_c' -and (Has 'gpu_slowdown_c')) { ', the GPU''s reported slowdown temperature' } else { ', a typical value: limits vary by model' })).") `
                'Running at the thermal limit throttles performance; it rarely crashes a PC by itself, but combined with an overclock it can make instability more likely.' `
                @('Check cooling (fans, paste/pads, airflow) and the throttling panels for that time.')))
        }
    }
    if ((Has 'commit_max_pct') -and $m['commit_max_pct'] -ge 95) {
        $f.Add((New-Finding 'high' 'Memory (commit charge) nearly exhausted' @("Peak commit charge: $($m['commit_max_pct'])% of the commit limit.") `
            'Consistent with an out-of-memory crash: Windows refuses allocations when the commit limit is reached, even if RAM looks free.' @('Enlarge the page file or close background apps.')))
    }
    if ((Has 'vram_max_pct') -and $m['vram_max_pct'] -ge 97) {
        $f.Add((New-Finding 'medium' 'VRAM nearly full' @("Peak VRAM use: $($m['vram_max_pct'])%$(Src 'vram_max_pct').") 'Consistent with VRAM exhaustion, which causes stutter and can crash some games.' @('Lower texture quality or resolution.')))
    }
    if ((Has 'pcie_under_load') -and $m['pcie_under_load'] -gt 0) {
        $f.Add((New-Finding 'medium' 'Suspected PCIe link recoveries under load' @("$($m['pcie_under_load']) recoveries while the GPU was busy at full link speed.") `
            'A lead, not proof: consistent with a marginal PCIe link (seating, riser, slot, PCIe generation).' @('Reseat the GPU; with a riser, try without it or force a lower PCIe generation in the BIOS.')))
    }
    if ((Has 'wireview_pin_max_a') -and $m['wireview_pin_max_a'] -ge 9.2) {
        $f.Add((New-Finding 'high' 'GPU power connector pin above its rating' @("Peak single-pin current: $($m['wireview_pin_max_a']) A (rating about 9.2 A).") `
            'Consistent with uneven current across the 12V-2x6 pins (worn or badly seated cable). Informational: software monitoring does not replace the device''s own protection.' @('Power down, inspect and reseat the cable and connector.')))
    }
    if ((Has 'gpu_power_max_w') -and (Has 'gpu_power_limit_w') -and $m['gpu_power_limit_w'] -gt 0 -and $m['gpu_power_max_w'] -gt 1.1 * $m['gpu_power_limit_w']) {
        $f.Add((New-Finding 'info' 'GPU power above its limit' @("Peak GPU power $($m['gpu_power_max_w']) W vs limit $($m['gpu_power_limit_w']) W$(Src 'gpu_power_max_w').") 'Short transients above the limit are normal; sustained excess points at a raised limit or a measurement difference.' @()))
    }
    $crashes = @(Ev 'app-crash') + @(Ev 'app-hang')
    if ($crashes.Count) {
        $f.Add((New-Finding 'medium' 'Application crash or hang' @($crashes | Select-Object -First 5 | ForEach-Object { Fmt $_ }) `
            'The application stopped; with no hardware or driver events around it, a software cause (game bug, mod, overlay, anti-cheat) is more likely than hardware.' @('Check the faulting module named in the message.')))
    }
    if ($Changes.Count) {
        $f.Add((New-Finding 'info' 'Configuration changed before the incident' @($Changes | Select-Object -First 8 | ForEach-Object { '{0:yyyy-MM-dd HH:mm} {1}{2}' -f $_.Time, $_.Title, $(if ($_.Text) { " ($($_.Text))" }) }) `
            'Changes shortly before a new problem are worth ruling out first; they may also be unrelated.' @('If the problem is new, try undoing the most recent relevant change.')))
    }
    if (-not @($f | Where-Object { $_.Severity -in 'high', 'medium' }).Count) {
        # (Failed queries, truncation and low coverage are medium: a clean result is never claimed on incomplete data.)
        $f.Add((New-Finding 'info' 'No anomaly found in the collected data' @('No crash-related events, limits or rail dips in the window.') `
            'The cause may be outside what is monitored (game or software issue, network), or between samples.' @('Widen the time window; check the game''s own logs.')))
    }
    $order = @{ high = 0; medium = 1; info = 2 }
    @($f | Sort-Object { $order[$_.Severity] })
}

function New-IncidentRedactor {
    <#
    The redaction rules as precompiled regexes, for redacting many lines fast (Export-Diagnostics redacts
    every line of a CSV): Replace = what to substitute, in order; Leaks = what must not be left after it.
    Words (host names, serials) shorter than 3 characters are ignored.
    #>
    param([string[]]$Words = @())
    $opt = [Text.RegularExpressions.RegexOptions]::Compiled
    $ic = $opt -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase
    $w = @($Words | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique | Sort-Object Length -Descending | ForEach-Object { [regex]::Escape($_) })
    $replace = New-Object System.Collections.Generic.List[object]
    if ($w.Count) { $replace.Add(@{ R = New-Object regex ('(?:' + ($w -join '|') + ')'), $ic; With = '<redacted>' }) }
    $replace.Add(@{ R = New-Object regex '(?i)([A-Z]:\\Users\\)[^\\\s"'']+', $opt; With = '$1<user>' })
    $replace.Add(@{ R = New-Object regex '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', $opt; With = '<email>' })
    $replace.Add(@{ R = New-Object regex '\b(?:\d{1,3}\.){3}\d{1,3}\b', $opt; With = '<ip>' })
    $replace.Add(@{ R = New-Object regex '(?i)\bGPU-[0-9a-f]{8}-[0-9a-f-]{27}\b', $opt; With = 'GPU-<uuid>' })
    $leaks = New-Object System.Collections.Generic.List[object]
    foreach ($x in @($Words | Where-Object { $_ -and $_.Length -ge 3 } | Select-Object -Unique)) { $leaks.Add(@{ N = "word '$x'"; R = New-Object regex ([regex]::Escape($x)), $ic }) }
    $leaks.Add(@{ N = 'user path'; R = New-Object regex '(?i)[A-Z]:\\{1,2}Users\\{1,2}(?!<user>)[^\\\s"'']+', $opt })
    $leaks.Add(@{ N = 'e-mail address'; R = New-Object regex '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', $opt })
    $leaks.Add(@{ N = 'IP address'; R = New-Object regex '\b(?:\d{1,3}\.){3}\d{1,3}\b', $opt })
    $leaks.Add(@{ N = 'GPU UUID'; R = New-Object regex '(?i)\bGPU-[0-9a-f]{8}-[0-9a-f-]{27}\b', $opt })
    [pscustomobject]@{ Replace = $replace.ToArray(); Leaks = $leaks.ToArray() }
}
function Protect-IncidentText {
    <# Redacts personal data from free text: user names in paths, e-mail and IP addresses, GPU UUIDs, given words (host names, serials). #>
    param([AllowEmptyString()][string]$Text, [string[]]$Words = @(), $Redactor)
    if (-not $Text) { return $Text }
    if (-not $Redactor) { $Redactor = New-IncidentRedactor -Words $Words }
    $t = $Text
    foreach ($r in $Redactor.Replace) { $t = $r.R.Replace($t, $r.With) }
    $t
}
function Find-UnredactedText {
    <#
    Leak check for a redacted report: returns what Protect-IncidentText should have removed but is
    still in $Text (given words, user-profile paths, e-mail and IPv4 addresses, GPU UUIDs).
    Get-IncidentReport runs it over every file it writes and refuses to keep a leaking one.
    #>
    param([AllowEmptyString()][string]$Text, [string[]]$Words = @(), $Redactor)
    if (-not $Text) { return @() }
    if (-not $Redactor) { $Redactor = New-IncidentRedactor -Words $Words }
    @($Redactor.Leaks | Where-Object { $_.R.IsMatch($Text) } | ForEach-Object { $_.N })
}
function Get-BucketCoverage {
    <#
    Coverage from InfluxDB "GROUP BY time(<interval>) fill(none)" results: $BucketTimes are the
    starts of the buckets that held data. InfluxDB aligns buckets to the Unix epoch, so the window
    spans the epoch-aligned buckets from the one containing $Start to the one containing $End.
    Returns coverage_pct, the bucket counts, and largest_gap_s (longest run of empty buckets).
    #>
    param([AllowEmptyCollection()][datetime[]]$BucketTimes = @(), [Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End,
        [Parameter(Mandatory)][double]$IntervalSec)
    $epoch = [datetime]::new(1970, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
    $idx = { param([datetime]$d) [int64][math]::Floor(($d.ToUniversalTime() - $epoch).TotalSeconds / $IntervalSec + 1e-9) }
    $first = & $idx $Start; $last = & $idx $End
    if ($End.ToUniversalTime() -gt $Start.ToUniversalTime() -and (($End.ToUniversalTime() - $epoch).TotalSeconds / $IntervalSec) -eq [math]::Floor(($End.ToUniversalTime() - $epoch).TotalSeconds / $IntervalSec)) { $last-- }   # End exactly on a boundary
    $n = $last - $first + 1
    if ($n -lt 1) { return $null }
    $seen = New-Object 'System.Collections.Generic.HashSet[int64]'
    foreach ($t in $BucketTimes) { $i = & $idx $t; if ($i -ge $first -and $i -le $last) { [void]$seen.Add($i) } }
    $run = 0; $maxRun = 0
    for ($i = $first; $i -le $last; $i++) { if ($seen.Contains($i)) { $run = 0 } else { $run++; if ($run -gt $maxRun) { $maxRun = $run } } }
    [ordered]@{ coverage_pct = [math]::Round(100 * $seen.Count / $n, 1); intervals_expected = $n; intervals_with_data = $seen.Count; largest_gap_s = [math]::Round($maxRun * $IntervalSec, 1) }
}

function Find-UnredactedText {
    <#
    Leak check for a redacted report: returns what Protect-IncidentText should have removed but is
    still in $Text (given words, user-profile paths, e-mail and IPv4 addresses, GPU UUIDs).
    Get-IncidentReport runs it over every file it writes and refuses to keep a leaking one.
    #>
    param([AllowEmptyString()][string]$Text, [string[]]$Words = @())
    if (-not $Text) { return @() }
    $hits = New-Object System.Collections.Generic.List[string]
    foreach ($w in ($Words | Where-Object { $_ -and $_.Length -ge 3 })) { if ($Text.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $hits.Add("word '$w'") } }
    foreach ($p in @(
            @{ N = 'user path'; R = '(?i)[A-Z]:\\{1,2}Users\\{1,2}(?!<user>)[^\\\s"'']+' }
            @{ N = 'e-mail address'; R = '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' }
            @{ N = 'IP address'; R = '\b(?:\d{1,3}\.){3}\d{1,3}\b' }
            @{ N = 'GPU UUID'; R = '(?i)\bGPU-[0-9a-f]{8}-[0-9a-f-]{27}\b' })) {
        if ([regex]::IsMatch($Text, $p.R)) { $hits.Add($p.N) }
    }
    @($hits)
}

Export-ModuleMember -Function Get-IncidentEventCategory, Get-IncidentFindings, New-IncidentRedactor, Protect-IncidentText, Find-UnredactedText, Get-BucketCoverage
