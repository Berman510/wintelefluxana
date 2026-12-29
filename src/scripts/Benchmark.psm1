# Benchmark sessions: a named, timed run (usually a game benchmark or a fixed route) whose results
# are stored locally and in InfluxDB, so runs before/after a change can be compared.
#
# Exact frame statistics need a PresentMon CSV capture of every frame (frame capture: FrameCapture.psm1).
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
Import-Module (Join-Path $PSScriptRoot 'HardwareProfile.psm1')

# Invoke-TrayBenchmark.ps1 sets WINTELEFLUXANA_BENCHMARK_ROOT (in its own process only) when an administrator
# approved a standard account's tray: the sessions then go to that account's store (Get-TrayUserStore).
$script:SessionRoot = if ($env:WINTELEFLUXANA_BENCHMARK_ROOT) { $env:WINTELEFLUXANA_BENCHMARK_ROOT } else { Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks' }

function Get-Percentile([double[]]$Sorted, [double]$P) {
    # Linear interpolation between closest ranks; $Sorted ascending.
    if ($Sorted.Count -eq 0) { return [double]::NaN }
    if ($Sorted.Count -eq 1) { return $Sorted[0] }
    $rank = ($P / 100) * ($Sorted.Count - 1)
    $lo = [math]::Floor($rank); $hi = [math]::Ceiling($rank)
    $Sorted[$lo] + ($Sorted[$hi] - $Sorted[$lo]) * ($rank - $lo)
}

function Get-FrameTimeStats {
    <#
    Exact statistics from per-frame times (ms). Pure function.
    Policy (documented in docs/benchmarks.md): frame times <= 0 are invalid and dropped; frames
    longer than -MaxFrameTimeMs (default 10 s: loading screens, alt-tab, a paused game) are left out
    of the FPS statistics but counted in frames_excluded, their longest in excluded_max_ms and their
    total time in excluded_total_ms (for capture coverage), so a
    hang is visible instead of silently disappearing. Pass -MaxFrameTimeMs 0 to keep every frame.
    Percentiles: linear interpolation between closest ranks (Get-Percentile); "1% low" =
    1000 / 99th-percentile frame time. Other tools define 1% lows differently (e.g. the average of
    the slowest 1% of frames), so values are comparable between sessions of this tool, not across tools.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][double[]]$FrameTimesMs, [double]$MaxFrameTimeMs = 10000)
    # Loops over arrays, not the pipeline: a long capture has millions of frames.
    $keep = New-Object System.Collections.Generic.List[double]; $excluded = New-Object System.Collections.Generic.List[double]; $nValid = 0; $total = 0.0
    foreach ($x in $FrameTimesMs) {
        if (-not ($x -gt 0)) { continue }
        $nValid++
        if ($MaxFrameTimeMs -gt 0 -and $x -gt $MaxFrameTimeMs) { $excluded.Add($x) } else { $keep.Add($x); $total += $x }
    }
    if ($keep.Count -lt 2) { return $null }
    $ft = $keep.ToArray()
    $sorted = $keep.ToArray(); [Array]::Sort($sorted)
    $median = Get-Percentile $sorted 50
    $p99 = Get-Percentile $sorted 99
    $p999 = Get-Percentile $sorted 99.9
    $stutterLimit = [math]::Max(25, 2.5 * $median)
    $stutters = 0; foreach ($x in $ft) { if ($x -gt $stutterLimit) { $stutters++ } }
    $r = [ordered]@{
        frames              = $ft.Count
        capture_duration_s  = [math]::Round($total / 1000, 2)      # time covered by the frames used (not the session length)
        fps_avg             = [math]::Round($ft.Count / ($total / 1000), 2)
        fps_1pct_low        = [math]::Round(1000 / $p99, 2)
        fps_01pct_low       = [math]::Round(1000 / $p999, 2)
        frametime_avg_ms    = [math]::Round($total / $ft.Count, 3)
        frametime_p50_ms    = [math]::Round($median, 3)
        frametime_p99_ms    = [math]::Round($p99, 3)
        frametime_max_ms    = [math]::Round($sorted[-1], 3)
        stutters            = $stutters
        frames_invalid      = $FrameTimesMs.Count - $nValid
        frames_excluded     = $excluded.Count
    }
    if ($excluded.Count) {
        $r['excluded_max_ms'] = [math]::Round([System.Linq.Enumerable]::Max([double[]]$excluded.ToArray()), 1)
        $r['excluded_total_ms'] = [math]::Round([System.Linq.Enumerable]::Sum([double[]]$excluded.ToArray()), 1)   # time they covered, for capture coverage
    }
    $r
}

function Test-BenchmarkCaptureProcess {
    <#
    Is $Process (or $null) the PresentMon this session started? Windows reuses process ids, so the
    id alone is not proof: it must run the session's own copy (-ExpectedPath, from the session id:
    Get-BenchmarkCapture, never a path from the session file) and have started at -StartUtc.
    Returns @{ Ours; Reason }.
    #>
    param($Process, [Parameter(Mandatory)][string]$ExpectedPath, $StartUtc)
    if (-not $Process) { return @{ Ours = $false; Reason = 'not running' } }
    if (-not $StartUtc) { return @{ Ours = $false; Reason = 'no start time recorded: not touching it' } }
    $path = try { $Process.Path } catch { $null }
    if (-not $path -or [IO.Path]::GetFullPath($path) -ine [IO.Path]::GetFullPath($ExpectedPath)) { return @{ Ours = $false; Reason = "pid $($Process.Id) is '$path', not this session's PresentMon" } }
    $started = try { $Process.StartTime.ToUniversalTime() } catch { $null }
    $want = if ($StartUtc -is [datetime]) { $StartUtc.ToUniversalTime() } else { [DateTimeOffset]::Parse("$StartUtc", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime }
    if (-not $started -or [math]::Abs(($started - $want).TotalSeconds) -gt 2) { return @{ Ours = $false; Reason = "pid $($Process.Id) started at $started, not $want (id reused)" } }
    @{ Ours = $true; Reason = '' }
}

function Split-CsvLine([string]$Line) {
    # One CSV line into fields; quotes only where PresentMon needs them (a name with a comma).
    if ($Line.IndexOf('"') -lt 0) { return $Line.Split(',') }
    $f = New-Object System.Collections.Generic.List[string]; $sb = New-Object Text.StringBuilder; $q = $false
    for ($i = 0; $i -lt $Line.Length; $i++) {
        $c = $Line[$i]
        if ($q) {
            if ($c -eq '"') { if ($i + 1 -lt $Line.Length -and $Line[$i + 1] -eq '"') { [void]$sb.Append('"'); $i++ } else { $q = $false } }
            else { [void]$sb.Append($c) }
        } elseif ($c -eq '"') { $q = $true }
        elseif ($c -eq ',') { $f.Add($sb.ToString()); [void]$sb.Clear() }
        else { [void]$sb.Append($c) }
    }
    $f.Add($sb.ToString())
    $f.ToArray()
}

function Read-PresentMonCapture {
    <#
    One application's frame times from a PresentMon CSV, read once as a stream: a long capture of every
    process has millions of rows, and only frame times (8 bytes each) are kept, per stream.
    The application: -ProcessName, or else the one with the most frames, leaving out names matching
    ^(-ExcludePattern)$ (desktop apps, browsers, launchers). Within it, the stream (process id and
    swap chain) with the most frames: frames of different windows or processes are never mixed.
    Supports PresentMon 2.x (MsBetweenPresents, or FrameTime) and 1.x (MsBetweenPresents).
    Returns @{ App; FrameTimesMs; AppFrames; Streams; StreamFrames; RunnerUp; RunnerUpFrames; Rows;
    RowsSkipped (incomplete lines: an interrupted capture's last line) }; App is $null when no
    application is left.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$ProcessName, [string]$ExcludePattern)
    $out = [pscustomobject]@{ App = $null; FrameTimesMs = [double[]]@(); AppFrames = 0L; Streams = 0; StreamFrames = 0L; RunnerUp = $null; RunnerUpFrames = 0L; Rows = 0L; RowsSkipped = 0L }
    # Hashtables and -as: method calls with [ref] arguments (TryGetValue, TryParse) are many times slower in PowerShell 7.
    $streams = @{}; $appOf = @{}         # case-insensitive keys
    $r = New-Object IO.StreamReader -ArgumentList $Path, (New-Object Text.UTF8Encoding $false), $true, 1048576
    try {
        $header = $r.ReadLine()
        if (-not $header) { return $out }
        $cols = [string[]]@(Split-CsvLine $header)
        $find = { param([string[]]$names) foreach ($x in $names) { $i = [array]::IndexOf($cols, $x); if ($i -ge 0) { return $i } }; -1 }
        $ftCol = & $find @('MsBetweenPresents', 'FrameTime', 'msBetweenPresents')
        if ($ftCol -lt 0) { throw "$Path has no frame-time column (expected MsBetweenPresents or FrameTime)." }
        $appCol = & $find @('Application', 'ProcessName'); $pidCol = & $find @('ProcessID'); $scCol = & $find @('SwapChainAddress')
        $n = $cols.Count; $rows = 0L; $skipped = 0L
        while ($null -ne ($line = $r.ReadLine())) {
            if ($line.Length -eq 0) { continue }
            $f = if ($line.IndexOf('"') -lt 0) { $line.Split(',') } else { Split-CsvLine $line }
            if ($f.Count -lt $n) { $skipped++; continue }
            $rows++
            $k = $(if ($appCol -ge 0) { $f[$appCol] }) + '|' + $(if ($pidCol -ge 0) { $f[$pidCol] }) + '|' + $(if ($scCol -ge 0) { $f[$scCol] })
            $list = $streams[$k]
            if ($null -eq $list) {
                $list = New-Object System.Collections.Generic.List[double]; $streams[$k] = $list
                $a = if ($appCol -ge 0) { $f[$appCol] } else { '' }
                if ($a.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $a = $a.Substring(0, $a.Length - 4) }
                $appOf[$k] = $a
            }
            $v = $f[$ftCol] -as [double]          # culture-invariant, like PresentMon's CSV
            if ($null -ne $v) { $list.Add($v) }
        }
    } finally { $r.Dispose() }
    $out.Rows = $rows; $out.RowsSkipped = $skipped
    $apps = @{}
    foreach ($k in $streams.Keys) { $a = $appOf[$k]; $apps[$a] = $streams[$k].Count + $(if ($apps.ContainsKey($a)) { $apps[$a] } else { 0 }) }
    $rx = if ($ExcludePattern) { New-Object regex ("^($ExcludePattern)$", 'IgnoreCase') } else { $null }
    if ($ProcessName) {
        $want = $ProcessName -replace '\.exe$', ''
        $out.App = @($apps.Keys | Where-Object { $_ -ieq $want })[0]
    } else {
        $ranked = @($apps.GetEnumerator() | Where-Object { -not $rx -or -not $rx.IsMatch($_.Key) } | Sort-Object { $_.Value } -Descending)
        if ($ranked.Count) { $out.App = $ranked[0].Key }
        if ($ranked.Count -gt 1) { $out.RunnerUp = $ranked[1].Key; $out.RunnerUpFrames = [long]$ranked[1].Value }
    }
    if ($null -eq $out.App) { return $out }
    $mine = @($streams.Keys | Where-Object { $appOf[$_] -ieq $out.App } | Sort-Object { $streams[$_].Count } -Descending)
    $out.AppFrames = [long]$apps[$out.App]; $out.Streams = $mine.Count; $out.StreamFrames = [long]$streams[$mine[0]].Count
    $out.FrameTimesMs = $streams[$mine[0]].ToArray()
    $out
}
function Read-PresentMonCsv {
    <#
    Frame times (ms) from a PresentMon CSV: -ProcessName's, or the application with the most frames
    (one stream of it: see Read-PresentMonCapture).
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$ProcessName)
    (Read-PresentMonCapture -Path $Path -ProcessName $ProcessName).FrameTimesMs
}

function Get-BenchmarkSessionRoot { $script:SessionRoot }

function Get-BenchmarkStoreRoot {
    <#
    The sessions the tray kept for this account when another administrator approved its prompt (a standard
    account): <data root>\users\<SID>\benchmarks, read-only for it. The data root is the one in the installed
    tray.json (two folders above this script's), else %ProgramData%\wintelefluxana. $null when there is none.
    #>
    param([string]$TraySettings = (Join-Path $PSScriptRoot '..\..\tray\tray.json'), [string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    if ($Sid -notmatch '^S-1-5-21-\d+(-\d+)+$') { return $null }
    $dataRoot = Join-Path $env:ProgramData 'wintelefluxana'
    try {
        if ([IO.File]::Exists($TraySettings) -and (New-Object IO.FileInfo $TraySettings).Length -lt 64KB) {
            $sf = "$(([IO.File]::ReadAllText($TraySettings) | ConvertFrom-Json).statusFile)"
            if ($sf -and [IO.Path]::IsPathRooted($sf) -and $sf -notmatch '^\\\\') { $dataRoot = Split-Path -Parent (Split-Path -Parent $sf) }
        }
    } catch { Write-Verbose "tray.json: $_" }
    $root = Join-Path $dataRoot "users\$Sid\benchmarks"
    if ([IO.Directory]::Exists($root)) { $root } else { $null }
}

function ConvertTo-LocalTime($Value) {
    # Session times are ISO 8601 strings; PowerShell 7's ConvertFrom-Json already turns them into DateTime.
    if ($Value -is [datetime]) { return $Value.ToLocalTime() }
    [datetime]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
}

function ConvertTo-BenchmarkSpanLine {
    <#
    The session as one span for the dashboards: a wtf_benchmark_span point at the session start with
    its end in time_end (Unix milliseconds), which Grafana draws as a shaded region. A session cut
    short by a Windows restart ends at the restart (restartedAt); the downtime span covers the rest.
    Same tags and timestamp every time, so sending it again overwrites it.
    #>
    param([Parameter(Mandatory)]$Session)
    $s = $Session      # read through the helper below
    $prop = { param($n) $p = $s.PSObject.Properties[$n]; if ($p) { $p.Value } elseif ($s -is [System.Collections.IDictionary] -and $s.Contains($n)) { $s[$n] } }
    $start = ConvertTo-LocalTime (& $prop 'start')
    $endValue = & $prop 'restartedAt'; if (-not $endValue) { $endValue = & $prop 'end' }
    $end = ConvertTo-LocalTime $endValue
    if ($end -lt $start) { $end = $start }
    $minutes = ($end - $start).TotalMinutes
    $length = if ($minutes -ge 120) { '{0:0.#} h' -f ($minutes / 60) } elseif ($minutes -ge 10) { '{0:0} min' -f $minutes } elseif ($minutes -ge 1) { '{0:0.#} min' -f $minutes } else { '{0:0} s' -f ($end - $start).TotalSeconds }
    $status = "$(& $prop 'status')"; $name = "$(& $prop 'name')"
    ConvertTo-LineProtocol -Measurement 'wtf_benchmark_span' `
        -Tags ([ordered]@{ host = "$(& $prop 'host')"; benchmark = $name; session = "$(& $prop 'id')"; status = $status }) `
        -Fields ([ordered]@{ title = "Benchmark: $name"; text = "$name ($status, $length)"; time_end = [long][DateTimeOffset]::new($end.ToUniversalTime()).ToUnixTimeMilliseconds() }) `
        -Timestamp $start
}

function New-BenchmarkSessionId([string]$Name, [datetime]$Start) {
    $slug = ($Name -replace '[^A-Za-z0-9]+', '-').Trim('-').ToLower()
    if ($slug.Length -gt 40) { $slug = $slug.Substring(0, 40).TrimEnd('-') }
    '{0:yyyyMMdd-HHmmss}-{1}' -f $Start, $(if ($slug) { $slug } else { 'run' })
}

function Find-BenchmarkSessionPathProblem {
    <#
    Why the session folder of $Id must not be used, or $null: the benchmark scripts run elevated and
    read and write it, so a junction or link anywhere from the wintelefluxana folder in the profile
    down to session.json (which could send an elevated write anywhere) is refused.
    #>
    param([Parameter(Mandatory)][string]$Id, [string]$Root = $script:SessionRoot)
    if (-not (Test-BenchmarkSessionId $Id)) { return "'$Id' is not a benchmark session id" }
    $dir = Join-Path $Root $Id
    foreach ($p in @((Split-Path -Parent $Root), $Root, $dir, (Join-Path $dir 'session.json'))) {
        if (([IO.File]::Exists($p) -or [IO.Directory]::Exists($p)) -and ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint)) { return "$p is a link or junction" }
    }
    $null
}

function Save-BenchmarkSession {
    param([Parameter(Mandatory)]$Session, [string]$Root = $script:SessionRoot)
    $why = Find-BenchmarkSessionPathProblem -Id "$($Session.id)" -Root $Root
    if ($why) { throw "Not saving the session: $why." }
    $dir = Join-Path $Root $Session.id
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-Utf8File -Path (Join-Path $dir 'session.json') -Content ($Session | ConvertTo-Json -Depth 8)   # atomic: never a half-written session
    $dir
}

function Get-BenchmarkSession {
    <#
    Sessions saved on this PC, newest first. -Id accepts an id, a unique id prefix, or 'latest'. -Root may name
    several folders (the listing scripts add Get-BenchmarkStoreRoot); the scripts that write use one.
    #>
    param([string]$Id, [string]$Name, [string[]]$Root = $script:SessionRoot, [switch]$Active)
    # Only folders named by a valid id, reached through no link, whose session.json has that id.
    $dirs = foreach ($r in @($Root | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
        foreach ($d in Get-ChildItem -LiteralPath $r -Directory) { [pscustomobject]@{ Name = $d.Name; FullName = $d.FullName; Root = $r } }
    }
    $all = @($dirs | Sort-Object Name -Descending | ForEach-Object {
        $why = Find-BenchmarkSessionPathProblem -Id $_.Name -Root $_.Root
        $f = Join-Path $_.FullName 'session.json'
        if ($why) { Write-Verbose "Skipping $($_.FullName): $why" }
        elseif (Test-Path -LiteralPath $f) {
            $s = try { Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Write-Verbose "Skipping ${f}: $_"; $null }
            if ($s -and $s.PSObject.Properties['id'] -and "$($s.id)" -ceq $_.Name) { $s } elseif ($s) { Write-Verbose "Skipping ${f}: its id is not its folder's name" }
        }
    })
    if ($Active) { $all = @($all | Where-Object { $_.status -eq 'running' }) }
    if ($Name) { $all = @($all | Where-Object { $_.name -like $Name }) }
    if ($Id -and $Id -ne 'latest') { $all = @($all | Where-Object { $_.id -eq $Id -or $_.id -like "$Id*" }) }
    if ($Id -eq 'latest') { $all = @($all | Select-Object -First 1) }
    $all
}

function ConvertTo-IntervalSeconds {
    # '1s' / '500ms' / '2m' (the installer's -HwinfoInterval format) -> seconds.
    param([string]$Interval)
    if ($Interval -match '^(\d+)ms$') { return [double]$Matches[1] / 1000 }
    if ($Interval -match '^(\d+)s$') { return [double]$Matches[1] }
    if ($Interval -match '^(\d+)m$') { return 60 * [double]$Matches[1] }
    1.0
}

function Get-TelemetryCoverage {
    <#
    How much of a window has data, from the times of one reading that is polled every
    $IntervalSec: the window is cut into whole intervals from $Start, and coverage is the share of
    intervals holding at least one sample. Duplicates and bursts cannot hide a gap (unlike counting
    samples), and a 2 s or 10 s polling interval is accounted for. Also returns the largest gap.
    #>
    param([AllowEmptyCollection()][datetime[]]$SampleTimes = @(), [Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End,
        [Parameter(Mandatory)][double]$IntervalSec)
    $s = $Start.ToUniversalTime(); $e = $End.ToUniversalTime()
    $n = [int][math]::Floor(($e - $s).TotalSeconds / $IntervalSec)
    if ($n -lt 1) { return $null }
    $seen = New-Object 'System.Collections.Generic.HashSet[int]'
    $times = @($SampleTimes | ForEach-Object { $_.ToUniversalTime() } | Where-Object { $_ -ge $s -and $_ -le $e } | Sort-Object)
    foreach ($t in $times) { $i = [int][math]::Floor(($t - $s).TotalSeconds / $IntervalSec); if ($i -lt $n) { [void]$seen.Add($i) } }
    $edges = @($s) + $times + @($e)
    $gap = 0.0; for ($k = 1; $k -lt $edges.Count; $k++) { $gap = [math]::Max($gap, ($edges[$k] - $edges[$k - 1]).TotalSeconds) }
    [ordered]@{ coverage_pct = [math]::Round(100 * $seen.Count / $n, 1); intervals_expected = $n; intervals_with_data = $seen.Count; largest_gap_s = [math]::Round($gap, 1) }
}

function Select-BenchmarkGpu {
    <#
    Which GPU a benchmark is about. $Loads: GPU index -> average load (%) during the session.
    An explicit -Requested index wins; one GPU is "only"; otherwise the busiest, flagged "ambiguous"
    when a second GPU was nearly as busy (within 15 points and above 20%) or none was busy (<5%).
    #>
    param([hashtable]$Loads = @{}, [int]$Requested = -1)
    if ($Requested -ge 0) { return [ordered]@{ Index = $Requested; Selection = 'explicit'; Note = '' } }
    $ranked = @($Loads.GetEnumerator() | Sort-Object { [double]$_.Value } -Descending)
    if (-not $ranked.Count) { return [ordered]@{ Index = 0; Selection = 'unknown'; Note = 'no GPU load readings in the window; assumed GPU 0' } }
    if ($ranked.Count -eq 1) { return [ordered]@{ Index = [int]$ranked[0].Key; Selection = 'only'; Note = '' } }
    $top = [double]$ranked[0].Value; $second = [double]$ranked[1].Value
    if ($top -lt 5) { return [ordered]@{ Index = [int]$ranked[0].Key; Selection = 'ambiguous'; Note = "no GPU was busy (max $([math]::Round($top)) %); pass -Gpu" } }
    if ($second -gt 20 -and $top - $second -lt 15) {
        return [ordered]@{ Index = [int]$ranked[0].Key; Selection = 'ambiguous'; Note = "GPU $($ranked[0].Key) ($([math]::Round($top)) %) and GPU $($ranked[1].Key) ($([math]::Round($second)) %) were both busy; pass -Gpu" }
    }
    [ordered]@{ Index = [int]$ranked[0].Key; Selection = 'busiest'; Note = '' }
}

function Select-BenchmarkApp {
    <#
    Which PresentMon application the sampled FPS belongs to. $Apps: rows with App (process name
    without .exe) and Samples. -Game wins; otherwise the app with the most samples after removing
    desktop/launcher apps ($ExcludePattern, the dashboard's list). Never averages several apps.
    #>
    param([object[]]$Apps = @(), [string]$Game, [string]$ExcludePattern)
    if ($Game) { return @($Apps | Where-Object { $_.App -ieq ($Game -replace '\.exe$', '') })[0] }
    $c = @($Apps | Where-Object { -not $ExcludePattern -or $_.App -notmatch "^($ExcludePattern)$" } | Sort-Object { [double]$_.Samples } -Descending)
    if ($c.Count) { $c[0] }
}

function Get-FirstQueryValue($Result) {
    # The first value of a one-row InfluxQL result, or $null. A query that matches nothing returns a
    # result without "series", which strict mode would refuse to read: a PC without a reading.
    if ($null -eq $Result -or -not $Result.PSObject.Properties['series'] -or -not $Result.series) { return $null }
    $s = @($Result.series)[0]
    if (-not $s -or -not $s.PSObject.Properties['values'] -or -not $s.values) { return $null }
    $row = @($s.values)[0]
    if (@($row).Count -lt 2) { return $null }
    $row[1]
}

# ------------------------------------------------------------------ 1.x data (hwinfo) and 2.0 data (wtf_sensor)
function Get-WtfReadingFilter {
    <#
    The WHERE clause of one 2.0 quantity (wtf_sensor, docs/data-model.md): the window and PC ($Where), one component,
    the reading names (a regex, matched whole), the one unit they are in, and any more conditions. A second reading
    HWiNFO lists under the same name is a series of its own (tag hwinfoReading): group by that tag as well and drop
    those series with Select-WtfFirstReading. A condition on the tag would not do: in InfluxDB 3 a table has a column
    per tag it ever held, and a condition on one it lacks (LibreHardwareMonitor never writes this tag) matches nothing.
    #>
    param([Parameter(Mandatory)][string]$Where, [Parameter(Mandatory)][string]$Component, [Parameter(Mandatory)][string]$Reading,
          [Parameter(Mandatory)][string]$Unit, [string]$More)
    "$Where AND ""component"" = '$Component' AND ""reading"" =~ /^($Reading)$/ AND ""unit"" = '$Unit'$(if ($More) { " AND $More" })"
}

function Select-WtfFirstReading($Result) {
    <# A 2.0 query result grouped by "hwinfoReading" without the second readings of a name (Get-WtfReadingFilter), so each reading counts once. #>
    if ($null -eq $Result -or -not $Result.PSObject.Properties['series']) { return $Result }
    [pscustomobject]@{ series = @($Result.series | Where-Object {
                $_ -and -not ($_.PSObject.Properties['tags'] -and $_.tags -and $_.tags.PSObject.Properties['hwinfoReading'] -and $_.tags.hwinfoReading) }) }
}

function Get-WtfMergedValue {
    <#
    One value from 1.x data (measurement hwinfo, field -LegacyField) and 2.0 data (wtf_sensor), or $null. -Run runs
    one InfluxQL query and returns its result. A PC writes one of the two at a time, so a window that spans the upgrade
    has both, each reading once: the max is the higher one, the min the lower one, the mean weighted by sample count.
    #>
    param([Parameter(Mandatory)][ValidateSet('max', 'min', 'mean')][string]$Aggregate, [Parameter(Mandatory)][string]$LegacyField,
          [Parameter(Mandatory)][string]$LegacyWhere, [Parameter(Mandatory)][string]$SensorWhere, [Parameter(Mandatory)][scriptblock]$Run)
    $a = Get-FirstQueryValue (& $Run "SELECT $Aggregate(""$LegacyField"") FROM ""hwinfo"" WHERE $LegacyWhere")
    $b = Get-FirstQueryValue (Select-WtfFirstReading (& $Run "SELECT $Aggregate(""value"") FROM ""wtf_sensor"" WHERE $SensorWhere GROUP BY ""hwinfoReading"""))
    if ($null -eq $a) { return $b }
    if ($null -eq $b) { return $a }
    if ($Aggregate -eq 'max') { return [math]::Max([double]$a, [double]$b) }
    if ($Aggregate -eq 'min') { return [math]::Min([double]$a, [double]$b) }
    $na = Get-FirstQueryValue (& $Run "SELECT count(""$LegacyField"") FROM ""hwinfo"" WHERE $LegacyWhere")
    $nb = Get-FirstQueryValue (Select-WtfFirstReading (& $Run "SELECT count(""value"") FROM ""wtf_sensor"" WHERE $SensorWhere GROUP BY ""hwinfoReading"""))
    if (-not $na -or -not $nb) { return $null }      # counting failed: no mean rather than a wrong one
    ([double]$a * [double]$na + [double]$b * [double]$nb) / ([double]$na + [double]$nb)
}

function Get-WtfSampledApp {
    <#
    The applications HWiNFO's PresentMon sampled in a window ($Where), from both measurements: App (process name without
    .exe), Samples, Fps (mean) and Process (the 2.0 tag, or $null). -Run runs one InfluxQL query.
    #>
    param([Parameter(Mandatory)][string]$Where, [Parameter(Mandatory)][scriptblock]$Run)
    $apps = [ordered]@{}
    $add = { param([string]$app, $samples, $fps, $process)
        if ($null -eq $fps -or -not $samples) { return }
        $k = $app.ToLowerInvariant()
        if (-not $apps.Contains($k)) { $apps[$k] = [pscustomobject]@{ App = $app; Samples = [double]$samples; Fps = [double]$fps; Process = $process }; return }
        $x = $apps[$k]; $total = $x.Samples + [double]$samples
        $x.Fps = ($x.Fps * $x.Samples + [double]$fps * [double]$samples) / $total; $x.Samples = $total
        if ($process) { $x.Process = $process }
    }
    $r = & $Run "SELECT mean(""other""), count(""other"") FROM ""hwinfo"" WHERE $Where AND ""sensorName"" =~ /^PresentMon \[.+\.exe\]$/ AND ""readingName"" = 'Framerate Presented (avg)' GROUP BY ""sensorName"""
    foreach ($row in @(ConvertFrom-InfluxSeries $r)) { if ("$($row.sensorName)" -match '^PresentMon \[(.+)\.exe\]$') { & $add $Matches[1] $row.count $row.mean $null } }
    $f = Get-WtfReadingFilter -Where $Where -Component other -Reading 'framerate_presented_avg' -Unit fps -More '"process" =~ /\.exe$/'
    $r = Select-WtfFirstReading (& $Run "SELECT mean(""value""), count(""value"") FROM ""wtf_sensor"" WHERE $f GROUP BY ""process"", ""hwinfoReading""")
    foreach ($row in @(ConvertFrom-InfluxSeries $r)) { if ("$($row.process)" -match '^(.+)\.exe$') { & $add $Matches[1] $row.count $row.mean "$($row.process)" } }
    @($apps.Values)
}

function ConvertTo-SampleTime($Result) {
    @(ConvertFrom-InfluxSeries $Result | ForEach-Object { if ($_.time -is [datetime]) { $_.time.ToUniversalTime() } else { [DateTimeOffset]::Parse("$($_.time)", [Globalization.CultureInfo]::InvariantCulture).UtcDateTime } })
}

function Get-BenchmarkTelemetry {
    <#
    Summary of the sensor data for a host and time window, for one GPU (-Gpu, or the busiest; see
    Select-BenchmarkGpu) and one game (-Game, or the busiest non-desktop PresentMon app). Every
    value is queried separately and left out when the PC has no such reading; a query that FAILS is
    listed in telemetry_failed instead of looking like a missing reading. 1.x data (hwinfo) and 2.0 data
    (wtf_sensor) are both read. Coverage uses the polling interval: -IntervalSec for 1.x data (HWiNFO's),
    -SensorIntervalSec for 2.0 data (the collector's, which is Telegraf's).
    A 2.0 PC on LibreHardwareMonitor has no game FPS: sampled_fps_note says so.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][datetime]$Start,
          [Parameter(Mandatory)][datetime]$End, [string]$Game, [int]$Gpu = -1, [double]$IntervalSec = 1, [double]$SensorIntervalSec = 10, [string]$ExcludePattern)
    $h = ConvertTo-InfluxQLString $HostName
    $t0 = $Start.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ'); $t1 = $End.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
    $w = """host"" = $h AND time >= '$t0' AND time <= '$t1'"
    $out = [ordered]@{}; $failed = New-Object System.Collections.Generic.List[string]
    $db = $Connection
    $query = { param($name, $q) try { Invoke-WtfQuery -Connection $db -Query $q } catch { if (-not $failed.Contains($name)) { $failed.Add($name) }; Write-Verbose "Telemetry query $name failed: $_"; $null } }

    # ---- which GPU
    $loads = @{}
    $r = & $query 'gpu_selection' "SELECT mean(""usage"") FROM ""hwinfo"" WHERE $w AND ""sensorName"" =~ /^d?GPU \[#\d+\]: / AND ""readingName"" =~ /^GPU Core Load$|^GPU Utilization$|^GPU D3D Usage$/ GROUP BY ""sensorName"""
    foreach ($row in @(ConvertFrom-InfluxSeries $r)) {
        if ("$($row.sensorName)" -match '\[#(\d+)\]' -and $null -ne $row.mean) { $i = [int]$Matches[1]; if (-not $loads.ContainsKey($i) -or [double]$row.mean -gt $loads[$i]) { $loads[$i] = [double]$row.mean } }
    }
    $f = Get-WtfReadingFilter -Where $w -Component gpu -Reading 'gpu_core_usage|gpu_d3d_usage' -Unit percent
    $r = Select-WtfFirstReading (& $query 'gpu_selection' "SELECT mean(""value"") FROM ""wtf_sensor"" WHERE $f GROUP BY ""gpuIndex"", ""hwinfoReading""")
    foreach ($row in @(ConvertFrom-InfluxSeries $r)) {
        if ("$($row.gpuIndex)" -match '^\d+$' -and $null -ne $row.mean) { $i = [int]$row.gpuIndex; if (-not $loads.ContainsKey($i) -or [double]$row.mean -gt $loads[$i]) { $loads[$i] = [double]$row.mean } }
    }
    $sel = Select-BenchmarkGpu -Loads $loads -Requested $Gpu
    $out['gpu_index'] = $sel.Index; $out['gpu_selection'] = $sel.Selection
    if ($sel.Note) { $out['gpu_note'] = $sel.Note }
    $gpuWhere = '"sensorName" =~ /^d?GPU \[#' + $sel.Index + '\]: /'; $cpu = '"sensorName" =~ /^CPU \[#0\]: /'
    $gpu2 = '"gpuIndex" = ''' + $sel.Index + ''''
    $cpu2 = '"cpuIndex" = ''0'''
    $sf = { param($c, $rd, $u, $more) Get-WtfReadingFilter -Where $w -Component $c -Reading $rd -Unit $u -More $more }
    # Metric: aggregate, the 1.x field, the 1.x condition and the 2.0 filter.
    $gpuPower = 'gpu_power|total_board_power_tbp_power|gpu_asic_power'
    $defs = [ordered]@{
        gpu_temp_avg_c      = @('mean', 'temp', "$gpuWhere AND ""readingName"" = 'GPU Temperature'", (& $sf gpu gpu_temperature celsius $gpu2))
        gpu_temp_max_c      = @('max', 'temp', "$gpuWhere AND ""readingName"" = 'GPU Temperature'", (& $sf gpu gpu_temperature celsius $gpu2))
        gpu_hotspot_max_c   = @('max', 'temp', "$gpuWhere AND ""readingName"" =~ /^GPU Hot ?Spot Temperature$/", (& $sf gpu gpu_hot_spot_temperature celsius $gpu2))
        gpu_power_avg_w     = @('mean', 'power', "$gpuWhere AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/", (& $sf gpu $gpuPower watt $gpu2))
        gpu_power_max_w     = @('max', 'power', "$gpuWhere AND ""readingName"" =~ /^GPU Power$|^Total Board Power \(TBP\)$|^GPU ASIC Power$/", (& $sf gpu $gpuPower watt $gpu2))
        gpu_clock_avg_mhz   = @('mean', 'clock', "$gpuWhere AND ""readingName"" = 'GPU Clock'", (& $sf gpu gpu_core_clock mhz $gpu2))
        gpu_load_avg_pct    = @('mean', 'usage', "$gpuWhere AND ""readingName"" =~ /^GPU Core Load$|^GPU Utilization$/", (& $sf gpu gpu_core_usage percent $gpu2))
        cpu_temp_avg_c      = @('mean', 'temp', "$cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/", (& $sf cpu cpu_package_temperature celsius $cpu2))
        cpu_temp_max_c      = @('max', 'temp', "$cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/", (& $sf cpu cpu_package_temperature celsius $cpu2))
        cpu_power_avg_w     = @('mean', 'power', "$cpu AND ""readingName"" =~ /^CPU PPT$|^CPU Package Power$/", (& $sf cpu 'cpu_ppt_power|cpu_package_power' watt $cpu2))
        ram_used_max_pct    = @('max', 'other', """sensorName"" =~ /^System: / AND ""readingName"" = 'Physical Memory Load'", (& $sf system system_memory_load percent ''))
    }
    foreach ($k in $defs.Keys) {
        $d = $defs[$k]
        $v = Get-WtfMergedValue -Aggregate $d[0] -LegacyField $d[1] -LegacyWhere "$w AND $($d[2])" -SensorWhere $d[3] -Run { param($q) & $query $k $q }
        if ($null -ne $v) { $out[$k] = [math]::Round([double]$v, 2) }
    }

    # ---- sampled FPS: one application, never an average across apps
    $apps = @(Get-WtfSampledApp -Where $w -Run { param($q) & $query 'sampled_fps' $q })
    $app = Select-BenchmarkApp -Apps $apps -Game $Game -ExcludePattern $ExcludePattern
    if ($app) {
        $out['sampled_fps_app'] = $app.App
        $out['sampled_fps_avg'] = [math]::Round([double]$app.Fps, 2)
        $pm = '"sensorName" = ' + (ConvertTo-InfluxQLString "PresentMon [$($app.App).exe]")
        $process = if ($app.Process) { $app.Process } else { "$($app.App).exe" }
        $low = Get-WtfReadingFilter -Where $w -Component other -Reading 'framerate_presented_1_low' -Unit fps -More ('"process" = ' + (ConvertTo-InfluxQLString $process))
        $v = Get-WtfMergedValue -Aggregate mean -LegacyField other -LegacyWhere "$w AND $pm AND ""readingName"" = 'Framerate Presented (1% low)'" -SensorWhere $low -Run { param($q) & $query 'sampled_fps_1pct_low' $q }
        if ($null -ne $v) { $out['sampled_fps_1pct_low'] = [math]::Round([double]$v, 2) }
    }
    if ($apps.Count -gt 1) { $out['sampled_fps_apps'] = $apps.Count }

    # ---- coverage: a reading every system has (CPU temperature, else memory load), by interval
    $sources = @(); $legacyData = $false
    foreach ($ref in @(
            @{ Name = 'cpu_temp'; Q = "SELECT ""temp"" FROM ""hwinfo"" WHERE $w AND $cpu AND ""readingName"" =~ /^CPU \(Tctl\/Tdie\)$|^CPU Package$/"
               S = (& $sf cpu cpu_package_temperature celsius $cpu2) }
            @{ Name = 'memory_load'; Q = "SELECT ""other"" FROM ""hwinfo"" WHERE $w AND ""sensorName"" =~ /^System: / AND ""readingName"" = 'Physical Memory Load'"
               S = (& $sf system system_memory_load percent '') })) {
        $old = @(ConvertTo-SampleTime (& $query "coverage_$($ref.Name)" $ref.Q))
        $r = Select-WtfFirstReading (& $query "coverage_$($ref.Name)" "SELECT ""value"" FROM ""wtf_sensor"" WHERE $($ref.S) GROUP BY ""source"", ""hwinfoReading""")
        $new = @(ConvertTo-SampleTime $r)
        $times = @($old) + @($new)
        if ($times.Count) {
            # Telegraf can ask more often than HWiNFO polls: a gather that finds the table it already wrote writes no
            # sample (state "repeated"), and is no gap.
            $same = @(if ($new.Count) { ConvertTo-SampleTime (& $query "coverage_$($ref.Name)" "SELECT ""readings"" FROM ""wtf_collector_health"" WHERE $w AND ""state"" = 'repeated'") })
            # Both: the window spans the upgrade. The longer interval then, so neither half counts as missing.
            $iv = [double](@(@(if ($old.Count) { $IntervalSec }) + @(if ($new.Count) { $SensorIntervalSec })) | Measure-Object -Maximum).Maximum
            $cov = Get-TelemetryCoverage -SampleTimes (@($times) + @($same)) -Start $Start -End $End -IntervalSec $iv
            if ($cov) { foreach ($k in $cov.Keys) { $out[$k] = $cov[$k] }; $out['samples'] = $times.Count; $out['coverage_source'] = $ref.Name; $out['interval_s'] = $iv }
            $legacyData = [bool]$old.Count
            $sources = @(ConvertFrom-InfluxSeries $r | ForEach-Object { "$($_.source)" } | Select-Object -Unique)
            break
        }
    }
    if (-not $apps.Count -and -not $legacyData -and $sources.Count -eq 1 -and $sources[0] -eq 'lhm') {
        $out['sampled_fps_note'] = 'No sampled FPS: LibreHardwareMonitor reports no game FPS.'
    }
    if ($failed.Count) { $out['telemetry_failed'] = ($failed -join ',') }
    $out
}
function Get-BenchmarkComparisonWarning {
    <#
    Why two sessions may not be comparable, worst first: a different application measured, exact vs
    sampled FPS, an ambiguous application, an incomplete capture, a different benchmark, low telemetry
    coverage. Compare-Benchmark.ps1 shows them before the numbers.
    #>
    param([Parameter(Mandatory)]$Baseline, [Parameter(Mandatory)]$Candidate)
    $r = { param($s, [string]$k) if ($s.results -is [System.Collections.IDictionary]) { if ($s.results.Contains($k)) { $s.results[$k] } } elseif ($s.results -and $s.results.PSObject.Properties[$k]) { $s.results.$k } }
    $ba = "$(& $r $Baseline 'app')"; $ca = "$(& $r $Candidate 'app')"
    if ($ba -and $ca -and $ba -ne $ca) { "DIFFERENT APPLICATIONS: $($Baseline.id) measured $ba.exe, $($Candidate.id) measured $ca.exe. The FPS values are not comparable." }
    elseif (-not $ba -or -not $ca) { if ($ba -or $ca) { 'Only one session records which application it measured: check both were the same game.' } }
    $hasFps = { param($s) $null -ne (& $r $s 'fps_avg') -or $null -ne (& $r $s 'sampled_fps_avg') }
    $noFps = @(@($Baseline, $Candidate) | Where-Object { -not (& $hasFps $_) })
    if ($noFps.Count -eq 1) {
        $why = "$(& $r $noFps[0] 'sampled_fps_note')"
        "Session $($noFps[0].id) has no FPS values$(if ($why) { " ($why)" }): FPS cannot be compared."
    } elseif ([bool](& $r $Baseline 'exact') -ne [bool](& $r $Candidate 'exact')) { 'One session has exact (PresentMon) FPS and the other only sampled (HWiNFO) FPS: compare like with like.' }
    foreach ($s in $Baseline, $Candidate) {
        if (& $r $s 'app_ambiguous') { "Session $($s.id): the application was ambiguous (another one had nearly as many frames): $(& $r $s 'notes')" }
        $cc = & $r $s 'capture_complete'
        if ($null -ne $cc -and -not $cc) { "Session $($s.id): the frame capture is incomplete (frames cover less of the session than it lasted)." }
    }
    if ($Baseline.name -ne $Candidate.name) { "Different benchmarks: '$($Baseline.name)' vs '$($Candidate.name)'." }
    foreach ($s in $Baseline, $Candidate) { $cov = & $r $s 'coverage_pct'; if ($null -ne $cov -and $cov -lt 90) { "Session $($s.id) has only $cov% telemetry coverage." } }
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

Export-ModuleMember -Function Get-BenchmarkStoreRoot, ConvertTo-LocalTime, ConvertTo-BenchmarkSpanLine, Get-FrameTimeStats, Read-PresentMonCsv, Get-BenchmarkSessionRoot, New-BenchmarkSessionId, Save-BenchmarkSession,
    Get-BenchmarkSession, Get-BenchmarkTelemetry, Get-WtfReadingFilter, Select-WtfFirstReading, Get-WtfMergedValue, Get-WtfSampledApp, Compare-BenchmarkResult, ConvertTo-IntervalSeconds, Get-TelemetryCoverage, Select-BenchmarkGpu, Read-PresentMonCapture, Find-BenchmarkSessionPathProblem, Get-BenchmarkComparisonWarning,
    Select-BenchmarkApp, Test-BenchmarkCaptureProcess
