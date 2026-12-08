# Benchmark sessions: a named, timed run (usually a game benchmark or a fixed route) whose results
# are stored locally and in InfluxDB, so runs before/after a change can be compared.
#
# Exact frame statistics need a PresentMon CSV capture of every frame (Start-Benchmark -PresentMonPath).
# Without it, FPS values come from HWiNFO's sampled PresentMon sensor and are labelled "sampled".
#
# Definitions (frame times in ms, one per presented frame):
#   fps_avg            = frames / total time
#   fps_1pct_low       = 1000 / 99th percentile frame time   ("1% low", percentile method)
#   fps_01pct_low      = 1000 / 99.9th percentile frame time
#   frametime_p99_ms   = 99th percentile frame time
#   stutters           = frames longer than 2.5 x the median frame time and longer than 25 ms
Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1')

$script:SessionRoot = Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks'

function Get-Percentile([double[]]$Sorted, [double]$P) {
    # Linear interpolation between closest ranks; $Sorted ascending.
    if ($Sorted.Count -eq 0) { return [double]::NaN }
    if ($Sorted.Count -eq 1) { return $Sorted[0] }
    $rank = ($P / 100) * ($Sorted.Count - 1)
    $lo = [math]::Floor($rank); $hi = [math]::Ceiling($rank)
    $Sorted[$lo] + ($Sorted[$hi] - $Sorted[$lo]) * ($rank - $lo)
}

function Get-FrameTimeStats {
    <# Exact statistics from per-frame times (ms). Pure function. #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][double[]]$FrameTimesMs)
    $ft = @($FrameTimesMs | Where-Object { $_ -gt 0 -and $_ -lt 10000 })
    if ($ft.Count -lt 2) { return $null }
    $sorted = [double[]]($ft | Sort-Object)
    $total = ($ft | Measure-Object -Sum).Sum
    $median = Get-Percentile $sorted 50
    $p99 = Get-Percentile $sorted 99
    $p999 = Get-Percentile $sorted 99.9
    $stutterLimit = [math]::Max(25, 2.5 * $median)
    [ordered]@{
        frames            = $ft.Count
        duration_s        = [math]::Round($total / 1000, 2)
        fps_avg           = [math]::Round($ft.Count / ($total / 1000), 2)
        fps_1pct_low      = [math]::Round(1000 / $p99, 2)
        fps_01pct_low     = [math]::Round(1000 / $p999, 2)
        frametime_avg_ms  = [math]::Round($total / $ft.Count, 3)
        frametime_p50_ms  = [math]::Round($median, 3)
        frametime_p99_ms  = [math]::Round($p99, 3)
        frametime_max_ms  = [math]::Round($sorted[-1], 3)
        stutters          = @($ft | Where-Object { $_ -gt $stutterLimit }).Count
    }
}

function Read-PresentMonCsv {
    <#
    Frame times (ms) from a PresentMon CSV. Supports PresentMon 1.x (MsBetweenPresents) and 2.x
    (FrameTime, or MsBetweenPresents with --v1_metrics). -ProcessName keeps one application
    (the CSV may contain several); default = the application with the most frames.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$ProcessName)
    $rows = @(Import-Csv -LiteralPath $Path)
    if (-not $rows.Count) { return @() }
    $cols = $rows[0].PSObject.Properties.Name
    $col = @('MsBetweenPresents', 'FrameTime', 'msBetweenPresents') | Where-Object { $_ -in $cols } | Select-Object -First 1
    if (-not $col) { throw "$Path has no frame-time column (expected MsBetweenPresents or FrameTime)." }
    $appCol = @('Application', 'ProcessName') | Where-Object { $_ -in $cols } | Select-Object -First 1
    if ($appCol) {
        $app = if ($ProcessName) { $ProcessName -replace '\.exe$', '' } else {
            ($rows | Group-Object $appCol | Sort-Object Count -Descending | Select-Object -First 1).Name -replace '\.exe$', '' }
        $rows = @($rows | Where-Object { ($_.$appCol -replace '\.exe$', '') -ieq $app })
    }
    $inv = [Globalization.CultureInfo]::InvariantCulture
    [double[]]@($rows | ForEach-Object { $v = 0.0; if ([double]::TryParse($_.$col, [Globalization.NumberStyles]::Float, $inv, [ref]$v)) { $v } })
}

function Get-BenchmarkSessionRoot { $script:SessionRoot }

function ConvertTo-LocalTime($Value) {
    # Session times are ISO 8601 strings; PowerShell 7's ConvertFrom-Json already turns them into DateTime.
    if ($Value -is [datetime]) { return $Value.ToLocalTime() }
    [datetime]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
}

function New-BenchmarkSessionId([string]$Name, [datetime]$Start) {
    $slug = ($Name -replace '[^A-Za-z0-9]+', '-').Trim('-').ToLower()
    if ($slug.Length -gt 40) { $slug = $slug.Substring(0, 40) }
    '{0:yyyyMMdd-HHmmss}-{1}' -f $Start, $(if ($slug) { $slug } else { 'run' })
}

function Save-BenchmarkSession {
    param([Parameter(Mandatory)]$Session, [string]$Root = $script:SessionRoot)
    $dir = Join-Path $Root $Session.id
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Utf8File -Path (Join-Path $dir 'session.json') -Content ($Session | ConvertTo-Json -Depth 8)   # atomic: never a half-written session
    $dir
}

function Get-BenchmarkSession {
    <# Sessions saved on this PC, newest first. -Id accepts an id, a unique id prefix, or 'latest'. #>
    param([string]$Id, [string]$Name, [string]$Root = $script:SessionRoot, [switch]$Active)
    if (-not (Test-Path -LiteralPath $Root)) { return @() }
    $all = @(Get-ChildItem -LiteralPath $Root -Directory | Sort-Object Name -Descending | ForEach-Object {
        $f = Join-Path $_.FullName 'session.json'
        if (Test-Path -LiteralPath $f) { Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json }
    })
    if ($Active) { $all = @($all | Where-Object { $_.status -eq 'running' }) }
    if ($Name) { $all = @($all | Where-Object { $_.name -like $Name }) }
    if ($Id -and $Id -ne 'latest') { $all = @($all | Where-Object { $_.id -eq $Id -or $_.id -like "$Id*" }) }
    if ($Id -eq 'latest') { $all = @($all | Select-Object -First 1) }
    $all
}

function Get-BenchmarkTelemetry {
    <#
    Summary of the HWiNFO data for a host and time window (averages and peaks). Each value is
    queried separately and left out when the PC has no such reading.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][datetime]$Start,
          [Parameter(Mandatory)][datetime]$End, [string]$Game)
    $h = ConvertTo-InfluxQLString $HostName
    $t0 = $Start.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); $t1 = $End.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $w = """host"" = $h AND time >= '$t0' AND time <= '$t1'"
    $gpu = '"sensorName" =~ /^d?GPU \[#0\]: /'; $cpu = '"sensorName" =~ /^CPU \[#0\]: /'
    $defs = [ordered]@{
        gpu_temp_avg_c      = "SELECT mean(""temp"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" = 'GPU Temperature'"
        gpu_temp_max_c      = "SELECT max(""temp"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" = 'GPU Temperature'"
        gpu_hotspot_max_c   = "SELECT max(""temp"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" =~ /^GPU Hot ?Spot Temperature$/"
        gpu_power_avg_w     = "SELECT mean(""power"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/"
        gpu_power_max_w     = "SELECT max(""power"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/"
        gpu_clock_avg_mhz   = "SELECT mean(""clock"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" = 'GPU Clock'"
        gpu_load_avg_pct    = "SELECT mean(""usage"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" =~ /^GPU Core Load$|^GPU Utilization$/"
        cpu_temp_avg_c      = "SELECT mean(""temp"") FROM ""hwinfo"" WHERE $w AND $cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/"
        cpu_temp_max_c      = "SELECT max(""temp"") FROM ""hwinfo"" WHERE $w AND $cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/"
        cpu_power_avg_w     = "SELECT mean(""power"") FROM ""hwinfo"" WHERE $w AND $cpu AND ""readingName"" =~ /^CPU PPT$|^CPU Package Power$/"
        ram_used_max_pct    = "SELECT max(""other"") FROM ""hwinfo"" WHERE $w AND ""sensorName"" =~ /^System: / AND ""readingName"" = 'Physical Memory Load'"
    }
    $pmSensor = if ($Game) { '"sensorName" = ' + (ConvertTo-InfluxQLString ("PresentMon [$($Game -replace '\.exe$', '').exe]")) } else { '"sensorName" =~ /^PresentMon \[/' }
    $defs['sampled_fps_avg'] = "SELECT mean(""other"") FROM ""hwinfo"" WHERE $w AND $pmSensor AND ""readingName"" = 'Framerate Presented (avg)'"
    $defs['sampled_fps_1pct_low'] = "SELECT mean(""other"") FROM ""hwinfo"" WHERE $w AND $pmSensor AND ""readingName"" = 'Framerate Presented (1% low)'"
    $defs['samples'] = "SELECT count(""temp"") FROM ""hwinfo"" WHERE $w AND $gpu AND ""readingName"" = 'GPU Temperature'"
    $out = [ordered]@{}
    foreach ($k in $defs.Keys) {
        try {
            $r = Invoke-WtfQuery -Connection $Connection -Query $defs[$k]
            if ($r.series) { $v = $r.series[0].values[0][1]; if ($null -ne $v) { $out[$k] = [math]::Round([double]$v, 2) } }
        } catch { Write-Verbose "Telemetry query $k failed: $_" }
    }
    $out
}

function Compare-BenchmarkResult {
    <#
    Metric-by-metric comparison of two sessions' results. Direction: +1 = higher is better,
    -1 = lower is better, 0 = neutral. Returns rows with Baseline, Candidate, Delta, DeltaPct, Verdict.
    #>
    param([Parameter(Mandatory)]$Baseline, [Parameter(Mandatory)]$Candidate, [double]$NoisePct = 2)
    $dir = @{ fps_avg = 1; fps_1pct_low = 1; fps_01pct_low = 1; sampled_fps_avg = 1; sampled_fps_1pct_low = 1
              frametime_avg_ms = -1; frametime_p99_ms = -1; frametime_max_ms = -1; stutters = -1
              gpu_temp_avg_c = -1; gpu_temp_max_c = -1; gpu_hotspot_max_c = -1; cpu_temp_avg_c = -1; cpu_temp_max_c = -1
              gpu_power_avg_w = -1; gpu_power_max_w = -1; cpu_power_avg_w = -1; ram_used_max_pct = -1 }
    $toMap = { param($o) $m = [ordered]@{}; if ($o -is [System.Collections.IDictionary]) { foreach ($k in $o.Keys) { $m[$k] = $o[$k] } } elseif ($o) { foreach ($p in $o.PSObject.Properties) { $m[$p.Name] = $p.Value } }; $m }
    $b = & $toMap $Baseline; $c = & $toMap $Candidate
    foreach ($k in $b.Keys) {
        if (-not $c.Contains($k)) { continue }
        $bv = $b[$k]; $cv = $c[$k]
        if (-not ($bv -is [ValueType]) -or -not ($cv -is [ValueType]) -or $bv -is [bool] -or $cv -is [bool]) { continue }
        $bv = [double]$bv; $cv = [double]$cv
        $delta = $cv - $bv
        $pct = if ($bv -ne 0) { [math]::Round(100 * $delta / [math]::Abs($bv), 1) } else { $null }
        $d = if ($dir.ContainsKey($k)) { $dir[$k] } else { 0 }
        $verdict = if ($d -eq 0 -or $null -eq $pct) { '' } elseif ([math]::Abs($pct) -lt $NoisePct) { 'same (within noise)' } elseif ($d * $delta -gt 0) { 'better' } else { 'worse' }
        [pscustomobject]@{ Metric = $k; Baseline = $bv; Candidate = $cv; Delta = [math]::Round($delta, 3); DeltaPct = $pct; Verdict = $verdict }
    }
}

Export-ModuleMember -Function ConvertTo-LocalTime, Get-FrameTimeStats, Read-PresentMonCsv, Get-BenchmarkSessionRoot, New-BenchmarkSessionId, Save-BenchmarkSession,
    Get-BenchmarkSession, Get-BenchmarkTelemetry, Compare-BenchmarkResult
