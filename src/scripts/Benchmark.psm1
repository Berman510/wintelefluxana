# Benchmark sessions: a named, timed run (usually a game benchmark or a fixed route) whose results
# are stored locally and in InfluxDB, so runs before/after a change can be compared.
#
# Exact frame statistics need a PresentMon CSV capture of every frame (frame capture: FrameCapture.psm1).
# Without it, FPS values are the samples the PC's sensors give (HWiNFO's PresentMon sensor, or with LibreHardwareMonitor the
# PresentMon the collector runs) and are labelled "sampled".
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
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1')                 # Get-TrayUserStore, Initialize-TrayUserStore

function Get-BenchmarkDataRoot {
    <#
    The data folder of the install: the one in the installed tray.json (two folders above this script's), else
    <ProgramData>\wintelefluxana. ProgramData as Windows has it, not from the environment: an account can set that
    variable for itself, and what runs elevated gets it too.
    #>
    param([string]$TraySettings = (Join-Path $PSScriptRoot '..\..\tray\tray.json'))
    try {
        if ([IO.File]::Exists($TraySettings) -and (New-Object IO.FileInfo $TraySettings).Length -lt 64KB) {
            $sf = "$(([IO.File]::ReadAllText($TraySettings) | ConvertFrom-Json).statusFile)"
            if ($sf -and [IO.Path]::IsPathRooted($sf) -and $sf -notmatch '^\\\\') { return (Split-Path -Parent (Split-Path -Parent $sf)) }
        }
    } catch { Write-Verbose "tray.json: $_" }
    Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'wintelefluxana'
}

# Where this process keeps sessions. With administrator rights: the store of the account that runs it, or of the one
# Invoke-TrayBenchmark.ps1 names in WINTELEFLUXANA_BENCHMARK_ROOT (in its own process), which only administrators can change
# (Initialize-BenchmarkStore checks that, wherever the name came from). Without: the account's profile.
$script:ProfileRoot = Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks'
$script:SessionRoot = if ($env:WINTELEFLUXANA_BENCHMARK_ROOT) { $env:WINTELEFLUXANA_BENCHMARK_ROOT }
    elseif (-not (Test-WtfElevated)) { $script:ProfileRoot }
    else { try { Join-Path (Get-TrayUserStore -DataRoot (Get-BenchmarkDataRoot) -Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) 'benchmarks' } catch { Write-Verbose "No benchmark store for this account: $_" } }
$script:MaxSessionBytes = 2MB           # a session file larger than this is nobody's session (as the trays read them)

# A stretch without a frame that counts as a gap (loading, a pause): as long as a frame that is left out of the statistics.
$script:IdleSeconds = 10

function Get-Percentile([double[]]$Sorted, [double]$P) {
    # Linear interpolation between closest ranks; $Sorted ascending.
    if ($Sorted.Count -eq 0) { return [double]::NaN }
    if ($Sorted.Count -eq 1) { return $Sorted[0] }
    $rank = ($P / 100) * ($Sorted.Count - 1)
    $lo = [math]::Floor($rank); $hi = [math]::Ceiling($rank)
    $Sorted[$lo] + ($Sorted[$hi] - $Sorted[$lo]) * ($rank - $lo)
}

function Find-FirstAbove([double[]]$Sorted, [double]$Value) {
    # Index of the first element above $Value in an ascending array (its length when there is none). NaN sorts first and is above nothing.
    $lo = 0; $hi = $Sorted.Length
    while ($lo -lt $hi) { $mid = $lo + (($hi - $lo) -shr 1); if ($Sorted[$mid] -gt $Value) { $hi = $mid } else { $lo = $mid + 1 } }
    $lo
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
    # Sorted once, then cut by position: a long capture has millions of frames, and a loop over them in PowerShell takes seconds.
    $all = [double[]]$FrameTimesMs.Clone(); [Array]::Sort($all)
    $from = Find-FirstAbove $all 0
    $to = if ($MaxFrameTimeMs -gt 0) { Find-FirstAbove $all $MaxFrameTimeMs } else { $all.Length }
    $n = $to - $from; $nExcluded = $all.Length - $to
    if ($n -lt 2) { return $null }
    $sorted = New-Object double[] $n; [Array]::Copy($all, $from, $sorted, 0, $n)
    $total = [System.Linq.Enumerable]::Sum($sorted)
    $median = Get-Percentile $sorted 50
    $p99 = Get-Percentile $sorted 99
    $p999 = Get-Percentile $sorted 99.9
    $stutters = $n - (Find-FirstAbove $sorted ([math]::Max(25, 2.5 * $median)))
    $r = [ordered]@{
        frames              = $n
        capture_duration_s  = [math]::Round($total / 1000, 2)      # time covered by the frames used (not the session length)
        fps_avg             = [math]::Round($n / ($total / 1000), 2)
        fps_1pct_low        = [math]::Round(1000 / $p99, 2)
        fps_01pct_low       = [math]::Round(1000 / $p999, 2)
        frametime_avg_ms    = [math]::Round($total / $n, 3)
        frametime_p50_ms    = [math]::Round($median, 3)
        frametime_p99_ms    = [math]::Round($p99, 3)
        frametime_max_ms    = [math]::Round($sorted[-1], 3)
        stutters            = $stutters
        frames_invalid      = $from
        frames_excluded     = $nExcluded
    }
    if ($nExcluded) {
        $long = New-Object double[] $nExcluded; [Array]::Copy($all, $to, $long, 0, $nExcluded)
        $r['excluded_max_ms'] = [math]::Round($long[-1], 1)
        $r['excluded_total_ms'] = [math]::Round([System.Linq.Enumerable]::Sum($long), 1)   # time they covered, for capture coverage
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

function Complete-CaptureSecond([System.Collections.Generic.List[object]]$Stream, [int]$Second) {
    # Notes what each of Read-PresentMonCapture's streams drew in the second that is over.
    foreach ($x in $Stream) {
        $n = $x[0].Count; $drawn = $n - $x[3]
        if ($drawn -le 0) { continue }
        if ($drawn -ge 3) { $x[4].Add($Second) }        # 3 a second: not a blinking text cursor
        if ($null -ne $x[5] -and $Second - $x[5] -gt $script:IdleSeconds) { $x[6] += $Second - $x[5] - 1 }
        $x[5] = $Second; $x[3] = $n
    }
}

function Read-PresentMonCapture {
    <#
    The frame times in a PresentMon CSV, read once as a stream: a long capture of every process has millions of rows,
    and only frame times (8 bytes each) are kept, per stream (process id and swap chain), with what each stream did
    per second.
    The application: -ProcessName, exactly that one; or the one Select-CaptureApp finds, with -Preferred as the one the
    person named before the start. Names matching ^(-ExcludePattern)$ (desktop apps, browsers, launchers) are never
    found, only named. Within it, the stream with the most frames: frames of different windows or processes are
    never mixed.
    Supports PresentMon 2.x (MsBetweenPresents, or FrameTime) and 1.x (MsBetweenPresents). Times come from TimeInQPC
    or CPUStartQPC (--qpc_time: performance counter ticks, -QpcZero and -QpcFrequency from the capture's record), or
    TimeInMs / TimeInSeconds (since PresentMon began); without such a column there are none. A frame time cannot
    replace them: PresentMon forgets a swap chain that draws nothing for 4 seconds, and starts it at 0 again.
    Returns @{ App; Source ('named', 'capture'); Passed (the preferred one, when another is used); FrameTimesMs; AppFrames;
    Streams; StreamFrames; RunnerUp; RunnerUpFrames; Rows; RowsSkipped (incomplete lines: an interrupted capture's last
    line); Clock ('qpc', 'start' or $null); FirstSeconds and LastSeconds (the stream's first and last frame on that
    clock); IdleSeconds (in gaps over 10 s between them); Apps (Get-CaptureApp) }; App is $null when no application is left.
    #>
    param([Parameter(Mandatory)][string]$Path, [string]$ProcessName, [string]$Preferred, [string]$ExcludePattern,
        [double]$QpcFrequency = [Diagnostics.Stopwatch]::Frequency, [double]$QpcZero = 0)
    $out = [pscustomobject]@{ App = $null; Source = $null; Passed = $null; FrameTimesMs = [double[]]@(); AppFrames = 0L; Streams = 0; StreamFrames = 0L; RunnerUp = $null; RunnerUpFrames = 0L
        Rows = 0L; RowsSkipped = 0L; Clock = $null; FirstSeconds = $null; LastSeconds = $null; IdleSeconds = 0; Apps = @() }
    # Hashtables and -as: method calls with [ref] arguments (TryGetValue, TryParse) are many times slower in PowerShell 7.
    # A stream is an array, the fastest thing to change per row: 0 frame times, 1 first and 2 last time as in the file,
    # 3 frames at the last second's end, 4 seconds it was drawing in, 5 last second with a frame, 6 idle seconds, 7 application.
    $streams = @{}; $list = New-Object System.Collections.Generic.List[object]         # case-insensitive keys
    $r = New-Object IO.StreamReader -ArgumentList $Path, (New-Object Text.UTF8Encoding $false), $true, 1048576
    try {
        $header = $r.ReadLine()
        if (-not $header) { return $out }
        $cols = [string[]]@(Split-CsvLine $header)
        $find = { param([string[]]$names) foreach ($x in $names) { $i = [array]::IndexOf($cols, $x); if ($i -ge 0) { return $i } }; -1 }
        $ftCol = & $find @('MsBetweenPresents', 'FrameTime', 'msBetweenPresents')
        if ($ftCol -lt 0) { throw "$Path has no frame-time column (expected MsBetweenPresents or FrameTime)." }
        $appCol = & $find @('Application', 'ProcessName'); $pidCol = & $find @('ProcessID'); $scCol = & $find @('SwapChainAddress')
        $tCol = & $find @('TimeInQPC', 'CPUStartQPC', 'TimeInMs', 'TimeInSeconds')
        $unit = 1.0
        if ($tCol -ge 0) {
            $out.Clock = if ($cols[$tCol] -like '*QPC') { 'qpc' } else { 'start' }
            $unit = if ($out.Clock -eq 'qpc') { $QpcFrequency } elseif ($cols[$tCol] -eq 'TimeInMs') { 1000.0 } else { 1.0 }
        }
        # Split only as far as the last column that is used (plus the rest of the line): a row has about 30.
        $need = [math]::Min($cols.Count, 2 + ($ftCol, $appCol, $pidCol, $scCol, $tCol | Measure-Object -Maximum).Maximum)
        $comma = [char[]]','; $rows = 0L; $skipped = 0L
        # The rows are in time order (within a second or so). At each new second, what every stream drew in the last one is noted:
        # that costs nothing per row, and no time per frame is kept. (A function: dot-sourcing a script block here would make
        # the whole loop twice as slow.)
        $second = 0; $next = [double]::NegativeInfinity
        while ($null -ne ($line = $r.ReadLine())) {
            if ($line.Length -eq 0) { continue }
            $f = if ($line.IndexOf('"') -lt 0) { $line.Split($comma, $need) } else { Split-CsvLine $line }
            if ($f.Count -lt $need) { $skipped++; continue }
            $rows++
            $k = $(if ($appCol -ge 0) { $f[$appCol] }) + '|' + $(if ($pidCol -ge 0) { $f[$pidCol] }) + '|' + $(if ($scCol -ge 0) { $f[$scCol] })
            $x = $streams[$k]
            if ($null -eq $x) {
                $a = if ($appCol -ge 0) { $f[$appCol] } else { '' }
                if ($a.EndsWith('.exe', [StringComparison]::OrdinalIgnoreCase)) { $a = $a.Substring(0, $a.Length - 4) }
                $x = [object[]]@((New-Object System.Collections.Generic.List[double]), $null, $null, 0, (New-Object System.Collections.Generic.List[int]), $null, 0, $a)
                $streams[$k] = $x; $list.Add($x)
            }
            if ($tCol -ge 0) {
                $t = $f[$tCol] -as [double]          # culture-invariant, like PresentMon's CSV
                if ($null -ne $t) {
                    if ($t -ge $next) { Complete-CaptureSecond $list $second; $second = [int][math]::Floor($t / $unit); $next = ($second + 1) * $unit }
                    if ($null -eq $x[1]) { $x[1] = $t }
                    $x[2] = $t
                }
            }
            $v = $f[$ftCol] -as [double]
            if ($null -ne $v) { $x[0].Add($v) }
        }
        if ($tCol -ge 0) { Complete-CaptureSecond $list $second }
    } finally { $r.Dispose() }
    $out.Rows = $rows; $out.RowsSkipped = $skipped
    $rx = if ($ExcludePattern) { New-Object regex ("^($ExcludePattern)$", 'IgnoreCase') } else { $null }
    $zero = if ($out.Clock -eq 'qpc') { $QpcZero } else { 0.0 }
    $out.Apps = @(Get-CaptureApp -Stream $list.ToArray() -Exclude $rx -Zero $zero -Unit $unit)
    if ($ProcessName) {
        $want = $ProcessName -replace '\.exe$', ''
        $mine = @($out.Apps | Where-Object { $_.App -ieq $want })[0]; $out.Source = 'named'
    } else {
        $sel = Select-CaptureApp -Apps $out.Apps -Preferred $Preferred
        $mine = $sel.App; $out.Source = $sel.Source; $out.Passed = $sel.Passed
        if ($sel.RunnerUp) { $out.RunnerUp = $sel.RunnerUp.App; $out.RunnerUpFrames = $sel.RunnerUp.Frames }
    }
    if ($null -eq $mine) { return $out }
    $out.App = $mine.App; $out.AppFrames = $mine.Frames; $out.Streams = $mine.Streams; $out.StreamFrames = $mine.StreamFrames
    $out.FirstSeconds = $mine.FirstSeconds; $out.LastSeconds = $mine.LastSeconds; $out.IdleSeconds = $mine.IdleSeconds
    $out.FrameTimesMs = $mine.Times.ToArray()
    $out
}

function Get-CaptureApp {
    <#
    The applications of a capture, the one with the most frames first, from Read-PresentMonCapture's streams: App, Frames
    (of all its streams), Streams, Excluded, Began (its first frame, in seconds), Drawing (the seconds in which one of its
    streams drew at least 3 frames), and of its busiest stream StreamFrames, Times, FirstSeconds, LastSeconds and IdleSeconds.
    #>
    param([object[]]$Stream = @(), $Exclude, [double]$Zero, [double]$Unit = 1)
    $from = $Zero; $second = $Unit
    $apps = foreach ($g in ($Stream | Group-Object { $_[7] })) {
        $busy = $null; $frames = 0L; $began = $null; $drawing = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($x in $g.Group) {
            $frames += $x[0].Count
            if ($null -eq $busy -or $x[0].Count -gt $busy[0].Count) { $busy = $x }
            if ($null -ne $x[1] -and ($null -eq $began -or $x[1] -lt $began)) { $began = $x[1] }
            foreach ($sec in $x[4]) { [void]$drawing.Add($sec) }
        }
        $at = { param($t) if ($null -ne $t) { ($t - $from) / $second } }
        [pscustomobject]@{ App = "$($g.Name)"; Frames = $frames; Streams = $g.Count; Excluded = [bool]($Exclude -and $Exclude.IsMatch("$($g.Name)")); Began = (& $at $began); Drawing = $drawing
            StreamFrames = [long]$busy[0].Count; Times = $busy[0]; FirstSeconds = (& $at $busy[1]); LastSeconds = (& $at $busy[2]); IdleSeconds = $busy[6] }
    }
    @($apps | Sort-Object @{ Expression = 'Frames'; Descending = $true }, @{ Expression = 'App' })
}

function Test-CaptureTookOver {
    <#
    Whether $Other, not the program the person named ($Named), is what the benchmark was about: a launcher was named, and
    the test it started is another program. All of:
     - they hardly drew at the same time: less than a quarter of the seconds $Named was drawing in are seconds $Other was
       drawing in too. This is what tells a launcher from a slow game: the game keeps drawing next to a busy background
       program, and so is never passed over for it, however many frames that has;
     - $Other drew at least twice as many frames, and for at least half as long: a launcher's menu can draw for a while
       too, but what somebody opened for a moment after a slow game is not the game;
     - $Other began after $Named, or drew for at least four times as long: a launcher that was busy before a slow game is
       not what took over from it.
    Without times in the capture this cannot be told: $false.
    #>
    param([Parameter(Mandatory)]$Named, [Parameter(Mandatory)]$Other)
    if ($null -eq $Named.Began -or $null -eq $Other.Began -or $Other.Frames -lt 2 * $Named.Frames -or $Other.Drawing.Count -lt 0.5 * $Named.Drawing.Count) { return $false }
    $together = 0; foreach ($sec in $Named.Drawing) { if ($Other.Drawing.Contains($sec)) { $together++ } }
    if ($Named.Drawing.Count -and $together -ge 0.25 * $Named.Drawing.Count) { return $false }
    [bool]($Other.Began -gt $Named.Began -or $Other.Drawing.Count -ge 4 * $Named.Drawing.Count)
}

function Select-CaptureApp {
    <#
    The application a capture is about ($Apps: Get-CaptureApp). -Preferred, the one the person named, if it drew and no
    other took over from it (Test-CaptureTookOver); else the one with the most frames that is not excluded.
    Returns @{ App; Source = 'named' | 'capture'; Passed = the preferred one when it is not used; RunnerUp }.
    #>
    param([object[]]$Apps = @(), [string]$Preferred)
    $want = $Preferred -replace '\.exe$', ''
    $mine = if ($want) { @($Apps | Where-Object { $_.App -ieq $want })[0] } else { $null }
    $others = @($Apps | Where-Object { -not $_.Excluded -and $_.App -ine $want })
    $used = $null
    if ($mine -and $mine.Frames -ge 2) {
        $used = @($others | Where-Object { Test-CaptureTookOver -Named $mine -Other $_ })[0]
        if (-not $used) { return [pscustomobject]@{ App = $mine; Source = 'named'; Passed = $null; RunnerUp = $others[0] } }
    } elseif ($others.Count) { $used = $others[0] }
    if (-not $used) { return [pscustomobject]@{ App = $mine; Source = 'named'; Passed = $null; RunnerUp = $null } }
    $passed = if (-not $want) { $null } elseif ($mine) { $mine } else { [pscustomobject]@{ App = $want; Frames = 0L } }
    [pscustomobject]@{ App = $used; Source = 'capture'; Passed = $passed; RunnerUp = @($others | Where-Object { $_.App -ne $used.App })[0] }
}

function Get-CaptureCandidate {
    <#
    The programs a person can choose from after a benchmark, for session.json: app, frames, seconds and fps (of its
    busiest stream, as the results would have them), at most -Max. Those that drew for at least 5 seconds, or, without times in
    the capture, at least 100 frames; always the one that is measured (-Used) and the one that was named (-Named), if
    it has 2 frames. A desktop app, browser or launcher only when it was named.
    #>
    param([object[]]$Apps = @(), [string]$Used, [string]$Named, [double]$MaxFrameTimeMs = 10000, [int]$Max = 8)
    $n = 0
    foreach ($a in ($Apps | Sort-Object @{ Expression = { $_.App -ieq $Used -or $_.App -ieq $Named }; Descending = $true }, @{ Expression = 'Frames'; Descending = $true })) {
        if ($n -ge $Max) { break }
        $asked = $a.App -ieq $Used -or $a.App -ieq $Named
        $long = if ($null -ne $a.Began) { $a.Drawing.Count -ge 5 } else { $a.Frames -ge 100 }
        if (-not $asked -and ($a.Excluded -or -not $long)) { continue }
        # A name is shown by the tray, and comes back from it: only what a file can be called (as Test-TrayBenchmarkChoice).
        if ($a.App -notmatch '^[^\p{Cc}\p{Cf}"\\/:*?<>|]{1,128}\z') { continue }
        $s = Get-FrameTimeStats -FrameTimesMs $a.Times.ToArray() -MaxFrameTimeMs $MaxFrameTimeMs
        if (-not $s) { continue }
        $n++
        [ordered]@{ app = $a.App; frames = [long]$s['frames']; seconds = $s['capture_duration_s']; fps = $s['fps_avg'] }
    }
}

function Get-CaptureWindow {
    <#
    When the measured program was drawing, in UTC: from its first to its last frame ($Capture: Read-PresentMonCapture),
    within the session. The capture's record says what its clock means: with --qpc_time the performance counter and the
    time read together right before PresentMon started (clock), else the moment PresentMon started (startUtc; its own
    clock begins some tenths of a second later). $null when the capture has no times.
    #>
    param([Parameter(Mandatory)]$Capture, $Record, [Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End)
    if ($null -eq $Capture.FirstSeconds -or $null -eq $Record) { return }
    $clock = if ($Record.PSObject.Properties['clock']) { $Record.clock } else { $null }
    $zero = if ($Capture.Clock -eq 'qpc') { if ($clock) { $clock.utc } } elseif ($Record.PSObject.Properties['startUtc']) { $Record.startUtc }
    if (-not $zero) { return }
    $zero = (ConvertTo-LocalTime $zero).ToUniversalTime()
    $a = $zero.AddSeconds($Capture.FirstSeconds); $b = $zero.AddSeconds($Capture.LastSeconds)
    $s = $Start.ToUniversalTime(); $e = $End.ToUniversalTime()
    if ($a -lt $s) { $a = $s }; if ($b -gt $e) { $b = $e }
    if ($b -gt $a) { [pscustomobject]@{ Start = $a; End = $b } }
}

function Measure-BenchmarkCapture {
    <#
    What a session's capture says: the exact statistics of one application, which one and why, when it was drawing, and
    the other programs to choose from. The caller has checked that only administrators can change the file (-Path) and
    its record (-Record).
    -Game: the program named before the start, a preference (Select-CaptureApp). -App: the one the person chose
    afterwards; exactly that one, and an error when it has no frames.
    -StopReason: why the watcher ended the capture early. -EndedBy: why it ended before the session did otherwise.
    Returns @{ App; Source; Exact; Results; Notes; Window; Candidates }.
    #>
    param([Parameter(Mandatory)][string]$Path, $Record, [string]$Game, [string]$App, [string]$ExcludePattern, [double]$MaxFrameTimeMs = 10000,
        [Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End, [string]$StopReason, [string]$EndedBy)
    $read = @{ Path = $Path; ExcludePattern = $ExcludePattern }
    if ($Record -and $Record.PSObject.Properties['clock'] -and $Record.clock) { $read.QpcZero = [double]$Record.clock.qpc; $read.QpcFrequency = [double]$Record.clock.frequency }
    if ($App) { $read.ProcessName = $App } elseif ($Game) { $read.Preferred = $Game }
    $c = Read-PresentMonCapture @read
    $results = [ordered]@{}; $notes = New-Object System.Collections.Generic.List[string]
    $stats = if ($c.App) { Get-FrameTimeStats -FrameTimesMs $c.FrameTimesMs -MaxFrameTimeMs $MaxFrameTimeMs } else { $null }
    $candidates = @(Get-CaptureCandidate -Apps $c.Apps -Used $c.App -Named $Game -MaxFrameTimeMs $MaxFrameTimeMs)
    if ($App -and -not $stats) {
        $have = @($candidates | ForEach-Object { $_.app }) -join ', '
        throw "The capture has no frames of '$App'.$(if ($have) { " It has: $have." })"
    }
    $used = $c.App; $source = if ($App) { 'chosen' } else { $c.Source }
    if ($c.App -and $source -eq 'capture') {
        if ($c.Passed) {
            $drew = if ($c.Passed.Frames) { "only $($c.Passed.Frames) frames, and next to nothing while $($c.App).exe was drawing" } else { 'no frames' }
            $notes.Add("$($c.Passed.App).exe was named, but drew $drew`: measured $($c.App).exe instead ($($c.AppFrames) frames)")
        } else { $notes.Add("measured $($c.App).exe, the application with the most frames") }
        # Ambiguous: another application had at least a quarter as many frames.
        if ($c.RunnerUp -and $c.RunnerUpFrames -ge 0.25 * $c.AppFrames) {
            $results['app_ambiguous'] = $true
            $notes.Add("$($c.RunnerUp).exe also presented $($c.RunnerUpFrames) frames (vs $($c.AppFrames)): if that was the game, choose it")
        }
    } elseif ($source -eq 'named' -and $c.App -and $c.RunnerUp -and $c.RunnerUpFrames -gt $c.AppFrames) {
        $notes.Add("measured $($c.App).exe as named; $($c.RunnerUp).exe drew more frames ($($c.RunnerUpFrames) vs $($c.AppFrames))")
    }
    if ($c.Streams -gt 1) { $notes.Add("$($c.App).exe presented in $($c.Streams) windows or processes: the exact values are from the busiest ($($c.StreamFrames) of $($c.AppFrames) frames)") }
    if ($StopReason) { $results['capture_stopped'] = $StopReason; $notes.Add("frame capture ended early: $StopReason") }
    if ($c.RowsSkipped) { $notes.Add("$($c.RowsSkipped) incomplete line(s) in the capture skipped (capture cut short)") }
    $window = $null
    if ($stats) {
        foreach ($k in $stats.Keys) { $results[$k] = $stats[$k] }
        if ($stats['frames_excluded']) { $notes.Add("$($stats['frames_excluded']) frame(s) longer than $MaxFrameTimeMs ms excluded (longest $($stats['excluded_max_ms']) ms)") }
        $window = Get-CaptureWindow -Capture $c -Record $Record -Start $Start -End $End
        $seconds = ($End - $Start).TotalSeconds
        $covered = [double]$stats['capture_duration_s'] + $(if ($stats['frames_excluded']) { [double]$stats['excluded_total_ms'] / 1000 } else { 0 })   # every excluded frame's time too
        $max = if ($Record -and $Record.PSObject.Properties['maxSeconds']) { [double]$Record.maxSeconds } else { 0 }
        $limit = if ($max -and $seconds -gt $max) { " (capture limit $([math]::Round($max / 60)) min)" } else { '' }
        if ($window) {
            # Incomplete: the capture ended before the session did, and the program may have gone on drawing. Drawing for only a part
            # of the session is normal: menus, or a test that opened later.
            $cut = $max -and $seconds -gt $max + 10 -and ($window.End - $Start.ToUniversalTime()).TotalSeconds -ge $max - 10
            $results['capture_complete'] = -not ($StopReason -or $EndedBy -or $cut)
            if ($EndedBy) { $notes.Add("frame capture ended before the session: $EndedBy") }
        } else {
            # No times in the capture: complete unless its frames are clearly less than the session, however it ended.
            $results['capture_complete'] = -not ($StopReason -or ($seconds -gt 30 -and $covered -lt 0.9 * $seconds - 5))
        }
        if (-not $results['capture_complete']) { $notes.Add("frames cover $([math]::Round($covered)) s of the $([math]::Round($seconds)) s session$limit") }
    } else { $notes.Add('the capture has no frames of a game') }
    [pscustomobject]@{ App = $used; Source = $source; Exact = [bool]$stats; Results = $results; Notes = $notes; Window = $window; IdleSeconds = $c.IdleSeconds; Candidates = $candidates }
}

function Get-BenchmarkResult {
    <#
    A session's results: what its capture says (-Measured: Measure-BenchmarkCapture, or $null without one) and the summary
    of its telemetry (-Connection, or $null for none). The telemetry covers the time the measured program was drawing when
    the capture says when that was (telemetry_window 'drawing'), else the whole session ('session'): menus, loading and
    whatever else ran do not belong in the average temperature of a test. Gaps between its first and last frame (loading,
    a pause) are part of the window; window_idle_s has their length.
    -Game: the program named before the start, for a session without a capture. -Note: what the caller found.
    Returns @{ Results; Window = @{ kind; start; end } }, both for the session file.
    #>
    param([Parameter(Mandatory)]$Session, $Measured, $Connection, [string]$Game, [int]$Gpu = -2, [Parameter(Mandatory)][datetime]$Start, [Parameter(Mandatory)][datetime]$End,
        [string]$ExcludePattern, [string[]]$Note = @())
    $results = [ordered]@{}; $notes = New-Object System.Collections.Generic.List[string]
    foreach ($n in $Note) { $notes.Add($n) }
    $app = if ($Measured -and $Measured.App) { $Measured.App } elseif ($Game) { $Game } else { $null }
    $source = if ($Measured -and $Measured.App) { $Measured.Source } elseif ($Game) { 'named' } else { $null }
    if ($Measured) {
        foreach ($k in $Measured.Results.Keys) { $results[$k] = $Measured.Results[$k] }
        foreach ($n in $Measured.Notes) { $notes.Add($n) }
    }
    $sessionSeconds = ($End - $Start).TotalSeconds
    $from = $Start; $to = $End; $kind = 'session'
    if ($Measured -and $Measured.Window) { $from = $Measured.Window.Start; $to = $Measured.Window.End; $kind = 'drawing' }
    $windowSeconds = ($to - $from).TotalSeconds
    if ($Connection) {
        $prop = { param([string]$n) if ($Session.PSObject.Properties[$n]) { $Session.$n } }
        $gpuSel = if ($Gpu -ge -1) { $Gpu } elseif ($null -ne (& $prop 'gpu')) { [int](& $prop 'gpu') } else { -1 }
        $iv = if (& $prop 'hwinfoIntervalSec') { [double](& $prop 'hwinfoIntervalSec') } else { 1 }
        $sensorIv = if (& $prop 'sensorIntervalSec') { [double](& $prop 'sensorIntervalSec') } else { 10 }      # 2.0: Telegraf's interval
        # The same application as the exact values; with none, the one sampled most.
        $tel = Get-BenchmarkTelemetry -Connection $Connection -HostName $Session.host -Start $from -End $to -Game $app -Gpu $gpuSel -IntervalSec $iv -SensorIntervalSec $sensorIv -ExcludePattern $ExcludePattern
        foreach ($k in $tel.Keys) { $results[$k] = $tel[$k] }
        if (-not $app -and $tel.Contains('sampled_fps_app')) { $app = "$($tel['sampled_fps_app'])"; $source = 'sampled' }
        elseif ($app -and -not $tel.Contains('sampled_fps_app') -and -not $tel.Contains('sampled_fps_note')) { $notes.Add("the PC's sensors sampled no FPS for $app.exe") }
        if ($tel.Contains('sampled_fps_note')) { $notes.Add($tel['sampled_fps_note']) }
        if ($tel.Contains('gpu_note')) { $notes.Add($tel['gpu_note']) }
        if ($tel.Contains('telemetry_failed')) { $notes.Add("telemetry queries failed: $($tel['telemetry_failed']) (those values are unknown, not zero)") }
        if (-not $tel.Contains('coverage_pct')) { $notes.Add($(if ($kind -eq 'drawing') { "no telemetry found for the $([math]::Round($windowSeconds)) s $app.exe was drawing" } else { 'no telemetry found for the session window' })) }
        if ($kind -eq 'drawing' -and $windowSeconds -lt 0.9 * $sessionSeconds) {
            $notes.Add("temperatures, power, clocks and load cover the $([math]::Round($windowSeconds)) s $app.exe was drawing, not the whole $([math]::Round($sessionSeconds)) s session")
        }
        if ($kind -eq 'drawing' -and $Measured.IdleSeconds) { $notes.Add("$app.exe drew nothing for $($Measured.IdleSeconds) s of that (loading, or a pause); they are part of it") }
    }
    $results['telemetry_window'] = $kind
    $results['telemetry_window_s'] = [math]::Round($windowSeconds, 1)
    if ($kind -eq 'drawing') { $results['window_idle_s'] = [double]$Measured.IdleSeconds }
    $results['exact'] = [bool]($Measured -and $Measured.Exact)
    if ($app) { $results['app'] = $app; $results['app_source'] = $source }      # one application for every FPS value
    $results['session_duration_s'] = [math]::Round($sessionSeconds, 1)    # wall clock, start to stop
    if ($notes.Count) { $results['notes'] = ($notes -join '; ') }
    [pscustomobject]@{ Results = $results; Window = [ordered]@{ kind = $kind; start = $from.ToUniversalTime().ToString('o'); end = $to.ToUniversalTime().ToString('o') } }
}

function Get-BenchmarkSessionRoot { $script:SessionRoot }

function Get-BenchmarkStoreRoot {
    <#
    The sessions this account's benchmarks with administrator rights made: <data root>\users\<SID>\benchmarks
    (Get-BenchmarkDataRoot), read-only for the account. $null when there is none.
    #>
    param([string]$TraySettings = (Join-Path $PSScriptRoot '..\..\tray\tray.json'), [string]$Sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $root = try { Join-Path (Get-TrayUserStore -DataRoot (Get-BenchmarkDataRoot -TraySettings $TraySettings) -Sid $Sid) 'benchmarks' } catch { return $null }     # not a person's account
    if ([IO.Directory]::Exists($root)) { $root } else { $null }
}

function Get-BenchmarkReadRoot {
    <#
    Every place with sessions of this account, to list and compare them: the store first (what it says about a session
    counts), then the profile, which has those started without administrator rights or before 2.0.1.
    #>
    @(Get-BenchmarkStoreRoot; $script:SessionRoot; $script:ProfileRoot) | Where-Object { $_ } | Select-Object -Unique
}

function Get-BenchmarkStoreSid([string]$Root) {
    # The account whose store a sessions folder is in (<data root>\users\<SID>\benchmarks), or nothing: another folder.
    if ("$Root".TrimEnd('\') -match '^[A-Za-z]:\\.+\\users\\(S-1-(5-21|12-1)-\d+(-\d+)+)\\benchmarks\z') { $Matches[1] }
}

function Initialize-BenchmarkStore {
    <#
    Where this process may write sessions and which ones it may act on; returns the folder. With administrator rights only
    an account's store: made if it is missing, and checked every time, with every file in it and every folder above it
    (Initialize-TrayUserStore). Throws for any other place, and for a store somebody else could change.
    #>
    if (-not (Test-WtfElevated)) { return $script:SessionRoot }
    if (-not $script:SessionRoot) { throw 'Benchmarks keep their sessions per person: run this as a person''s account, not as a service account.' }
    $sid = Get-BenchmarkStoreSid $script:SessionRoot
    if (-not $sid) { throw "Not using $($script:SessionRoot) with administrator rights: it is not a benchmark store." }
    $data = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:SessionRoot.TrimEnd('\')))
    try { $null = Initialize-TrayUserStore -DataRoot $data -Sid $sid } catch { throw "The benchmark store cannot be used: $($_.Exception.Message)" }
    $script:SessionRoot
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

function ConvertTo-BenchmarkStartLine {
    <# The "started" marker of a session. Same tags and timestamp every time: sending it again overwrites it. #>
    param([Parameter(Mandatory)]$Session)
    ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $Session.host; benchmark = $Session.name; session = $Session.id; status = 'started' }) `
        -Fields ([ordered]@{ text = "Benchmark started: $($Session.name)$(if ($Session.notes) { " ($($Session.notes))" })" }) -Timestamp (ConvertTo-LocalTime $Session.start)
}

# Results that are whole numbers in InfluxDB; every other number is a float. A session read back from its file does not say
# (Windows PowerShell writes the float 60.0 as 60), and InfluxDB refuses a field that changes its type.
$script:WholeResults = 'frames', 'stutters', 'frames_invalid', 'frames_excluded', 'gpu_index', 'sampled_fps_apps', 'samples', 'intervals_expected', 'intervals_with_data'

function Get-BenchmarkField {
    <# A stopped session's wtf_benchmark fields: its results, a text and its start. Tags and time are Send-BenchmarkResult's. #>
    param([Parameter(Mandatory)]$Session)
    $fields = [ordered]@{ text = "Benchmark $($Session.status): $($Session.name)"
        start_ms = [long][DateTimeOffset]::new((ConvertTo-LocalTime $Session.start).ToUniversalTime()).ToUnixTimeMilliseconds() }   # the table's Start column
    # In-process results are a dictionary; a session read back from JSON has an object.
    $r = $Session.results
    $names = if ($r -is [System.Collections.IDictionary]) { @($r.Keys) } else { @($r.PSObject.Properties.Name) }
    foreach ($k in $names) {
        $v = if ($r -is [System.Collections.IDictionary]) { $r[$k] } else { $r.$k }
        $fields[$k] = if ($null -eq $v -or $v -is [bool] -or $v -isnot [ValueType] -or $v -is [datetime]) { $v } elseif ($script:WholeResults -contains $k) { [long]$v } else { [double]$v }
    }
    $fields
}

function Clear-BenchmarkPoint {
    <#
    Makes room for a new result of a session that InfluxDB has already. Writing the same point again replaces only the
    fields it has: one the new result lacks (the sampled FPS of another program, say) would stay and look like its own. So when
    there are such fields, the stored result is deleted (InfluxDB 1.x and 2.x). InfluxDB 3 cannot delete rows; there, and where
    deleting is refused, those fields are returned to be written empty: "", 0 or false.
    Only this session's result: never its "started" marker, and nothing of another PC.
    #>
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][System.Collections.IDictionary]$Fields)
    $new = $Fields
    $where = '"host" = {0} AND "session" = {1} AND "status" = {2}' -f (ConvertTo-InfluxQLString "$($Session.host)"), (ConvertTo-InfluxQLString "$($Session.id)"), (ConvertTo-InfluxQLString "$($Session.status)")
    $find = {
        $stale = [ordered]@{}
        foreach ($row in @(ConvertFrom-InfluxSeries (Invoke-WtfQuery -Connection $Connection -Query "SELECT * FROM ""wtf_benchmark"" WHERE $where"))) {
            foreach ($p in $row.PSObject.Properties) {
                if ($null -eq $p.Value -or $p.Name -in 'time', 'host', 'benchmark', 'session', 'status' -or ($new.Contains($p.Name) -and $null -ne $new[$p.Name])) { continue }
                $stale[$p.Name] = if ($p.Value -is [bool]) { $false } elseif ($p.Value -is [string]) { '' } elseif ($script:WholeResults -contains $p.Name) { 0L } else { 0.0 }
            }
        }
        $stale
    }
    $stale = & $find
    if ($stale.Count -and $Connection.Major -lt 3) {
        try { $null = Invoke-WtfQuery -Connection $Connection -Query "DELETE FROM ""wtf_benchmark"" WHERE $where" -Post; $stale = & $find }
        catch { Write-Verbose "InfluxDB did not delete the earlier result: $_" }
    }
    $stale
}

function Send-BenchmarkResult {
    <#
    Writes a stopped session's result and its span. Same tags and timestamp every time: sending it again overwrites the point
    instead of duplicating it. -Replace: InfluxDB may have an earlier result of this session, with fields this one lacks.
    The "started" marker goes with it when it could not be written at the start (startSent is false).
    #>
    param([Parameter(Mandatory)]$Session, [Parameter(Mandatory)]$Connection, [switch]$Replace)
    $fields = Get-BenchmarkField -Session $Session
    if ($Replace) { $stale = Clear-BenchmarkPoint -Session $Session -Connection $Connection -Fields $fields; foreach ($k in $stale.Keys) { $fields[$k] = $stale[$k] } }
    $line = ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $Session.host; benchmark = $Session.name; session = $Session.id; status = $Session.status }) `
        -Fields $fields -Timestamp (ConvertTo-LocalTime $Session.end)
    $started = if ($Session.PSObject.Properties['startSent'] -and $Session.startSent -eq $false) { ConvertTo-BenchmarkStartLine -Session $Session }
    Write-WtfPoint -Connection $Connection -Lines @(@($started; $line; ConvertTo-BenchmarkSpanLine -Session $Session) | Where-Object { $_ })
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

function Get-BenchmarkSessionProblem {
    <#
    Why a session read from a file must not be acted on (stopped, measured again, sent to InfluxDB, imported), or $null:
    its id, host, times, state and results must be what Start-Benchmark.ps1 and Stop-Benchmark.ps1 write. A running
    session has no end and no results; a finished one ends after it started. -HostName: this PC's names; its host must be
    one of them (case does not count).
    #>
    param([Parameter(Mandatory)]$Session, [string[]]$HostName)
    if ($Session -isnot [Management.Automation.PSCustomObject]) { return 'it is not a session' }
    $h = @{}; foreach ($x in $Session.PSObject.Properties) { $h[$x.Name] = $x.Value }
    $isTime = { param($v) $v -is [datetime] -or ($v -is [string] -and $v -match '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d{1,7})?(Z|[+-]\d\d:\d\d)\z' -and $null -ne ($v -as [DateTimeOffset])) }
    $isNumber = { param($v) $v -is [ValueType] -and $v -isnot [bool] -and $v -isnot [datetime] -and -not [double]::IsNaN([double]$v) -and -not [double]::IsInfinity([double]$v) }
    $isLine = { param($v, $max) ($v -is [string] -or $v -is [datetime]) -and "$v".Length -ge 1 -and "$v".Length -le $max -and "$v" -notmatch '\p{Cc}' }      # PowerShell 7 reads a text that is a time as one
    if ($h['id'] -isnot [string] -or -not (Test-BenchmarkSessionId $h['id'])) { return 'its id is not one' }
    if (-not (& $isNumber $h['schemaVersion']) -or $h['schemaVersion'] -notin 1, 2, 3) { return "its schema version '$($h['schemaVersion'])' is not supported" }
    if (-not (& $isLine $h['name'] 100)) { return 'its name is not one line of 1 to 100 characters' }
    if (-not (& $isLine $h['host'] 255)) { return 'its host is not a name' }
    if ($HostName -and $HostName -notcontains "$($h['host'])") { return "it is a session of another PC ($($h['host']))" }
    if ($null -ne $h['notes'] -and $h['notes'] -isnot [string] -and $h['notes'] -isnot [datetime]) { return 'its notes are not text' }
    if ($null -ne $h['game'] -and "$($h['game'])" -ne '' -and -not (& $isLine $h['game'] 260)) { return 'its game is not a name' }
    foreach ($k in 'influx', 'synced', 'startSent') { if ($null -ne $h[$k] -and $h[$k] -isnot [bool]) { return "its '$k' is not true or false" } }
    if ($null -ne $h['gpu'] -and (-not (& $isNumber $h['gpu']) -or [double]$h['gpu'] -lt -1 -or [double]$h['gpu'] -gt 15)) { return 'its GPU is not an index' }
    foreach ($k in 'hwinfoIntervalSec', 'sensorIntervalSec') { if ($null -ne $h[$k] -and (-not (& $isNumber $h[$k]) -or [double]$h[$k] -le 0 -or [double]$h[$k] -gt 3600)) { return "its '$k' is not a number of seconds" } }
    if (-not (& $isTime $h['start'])) { return 'its start is not a time' }
    foreach ($k in 'end', 'restartedAt', 'stopRequestedAt') { if ($null -ne $h[$k] -and -not (& $isTime $h[$k])) { return "its '$k' is not a time" } }
    # A day of tolerance: the clock may have been set meanwhile.
    $start = ConvertTo-LocalTime $h['start']; $latest = (Get-Date).AddDays(1)
    if ($start -gt $latest -or $start.Year -lt 2020) { return "its start ($start) cannot be" }
    if ($h['status'] -ceq 'running') {
        if ($null -ne $h['end'] -or $null -ne $h['results']) { return 'it is running, but has an end or results' }
        return $null
    }
    if ($h['status'] -cnotin 'completed', 'aborted', 'interrupted') { return "its state '$($h['status'])' is not one" }
    if ($null -eq $h['end']) { return "it is $($h['status']), but has no end" }
    $end = ConvertTo-LocalTime $h['end']
    if ($end -lt $start -or $end -gt $latest) { return "its end ($end) cannot be" }
    if ($null -ne $h['results']) {
        if ($h['results'] -isnot [Management.Automation.PSCustomObject]) { return 'its results are not a list of values' }
        $r = @($h['results'].PSObject.Properties)
        if ($r.Count -gt 100) { return 'it has more results than any benchmark' }
        foreach ($x in $r) {
            if ($x.Name -cnotmatch '^[a-z][a-z0-9_]{0,63}\z') { return 'the name of a result is not one' }
            $v = $x.Value
            if ($null -ne $v -and $v -isnot [bool] -and $v -isnot [datetime] -and -not ($v -is [string] -and $v.Length -le 10000) -and -not (& $isNumber $v)) { return "its result '$($x.Name)' is not a value" }
        }
    }
    $null
}

function Import-BenchmarkSession {
    <#
    Takes a session from this account's profile into the store, because the person asked for it (Stop-Benchmark.ps1
    -ImportFromProfile): never by itself, as any program of the account can write there. Only a session of this PC that
    passes Get-BenchmarkSessionProblem, only the fields a session has, and never over one the store has. The file in the
    profile stays as it is. Returns the id.
    #>
    param([string]$Id, [Parameter(Mandatory)][string]$Root)
    $found = @(if ($Id) { Get-BenchmarkSession -Id $Id -Root $script:ProfileRoot } else { Get-BenchmarkSession -Active -Root $script:ProfileRoot })
    if ($found.Count -ne 1) { throw "There $(if ($found.Count) { "are $($found.Count) sessions like that" } else { 'is no such session' }) in $($script:ProfileRoot)$(if ($found.Count) { '; give more of the id' })." }
    $why = Get-BenchmarkSessionProblem -Session $found[0] -HostName (Get-WtfHostName), ([Environment]::MachineName)
    if ($why) { throw "Not importing the session $($found[0].id): $why." }
    if (Test-Path -LiteralPath (Join-Path $Root $found[0].id)) { throw "The store already has the session $($found[0].id): leave out -ImportFromProfile." }
    $new = [ordered]@{}
    foreach ($k in 'schemaVersion', 'id', 'name', 'notes', 'host', 'game', 'status', 'start', 'end', 'restartedAt', 'stopRequestedAt', 'config', 'results', 'window', 'candidates', 'influx', 'synced', 'startSent',
        'gpu', 'hwinfoIntervalSec', 'hwinfoIntervalSource', 'sensorIntervalSec') { if ($found[0].PSObject.Properties[$k]) { $new[$k] = $found[0].$k } }
    $new['importedFrom'] = 'profile'; $new['importedAt'] = [DateTime]::UtcNow.ToString('o')
    $null = Save-BenchmarkSession -Session $new -Root $Root
    $found[0].id
}

function Save-BenchmarkSession {
    <# Writes a session's file. In an account's store it gets the store's own permissions: a new file otherwise belongs to whoever wrote it. #>
    param([Parameter(Mandatory)]$Session, [string]$Root = $script:SessionRoot)
    $why = Find-BenchmarkSessionPathProblem -Id "$($Session.id)" -Root $Root
    if ($why) { throw "Not saving the session: $why." }
    $dir = Join-Path $Root $Session.id
    $file = Join-Path $dir 'session.json'; $json = $Session | ConvertTo-Json -Depth 8        # written atomically: never a half-written session
    $sid = Get-BenchmarkStoreSid $Root
    if ($sid -and (Test-WtfElevated)) {
        if (-not [IO.Directory]::Exists($dir)) { New-DirectoryWithSecurity $dir (New-TrayStoreSecurity -Sid $sid -Directory) }
        Write-AtomicBytes -Path $file -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes($json)) -Security (New-TrayStoreSecurity -Sid $sid)
    } else {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        Write-Utf8File -Path $file -Content $json
    }
    $dir
}

function Get-BenchmarkSession {
    <#
    Sessions saved on this PC, newest first. -Id accepts an id, a unique id prefix, or 'latest'. -Root may name
    several folders (the listing scripts pass Get-BenchmarkReadRoot): a session that is in more than one counts as the
    first has it. The scripts that write use one, Initialize-BenchmarkStore's.
    #>
    param([string]$Id, [string]$Name, [string[]]$Root = $script:SessionRoot, [switch]$Active)
    # Only folders named by a valid id, reached through no link, whose session.json has that id.
    $n = 0
    $dirs = foreach ($r in @($Root | Where-Object { $_ -and (Test-Path -LiteralPath $_) })) {
        $n++; foreach ($d in Get-ChildItem -LiteralPath $r -Directory) { [pscustomobject]@{ Name = $d.Name; FullName = $d.FullName; Root = $r; Order = $n } }
    }
    $seen = @{}
    $all = @($dirs | Sort-Object @{ Expression = 'Name'; Descending = $true }, @{ Expression = 'Order' } | ForEach-Object {
        if ($seen[$_.Name]) { return }
        $why = Find-BenchmarkSessionPathProblem -Id $_.Name -Root $_.Root
        $f = Join-Path $_.FullName 'session.json'
        if (-not $why -and (Test-Path -LiteralPath $f) -and (New-Object IO.FileInfo $f).Length -gt $script:MaxSessionBytes) { $why = 'its file is larger than any session''s' }
        if ($why) { Write-Verbose "Skipping $($_.FullName): $why" }
        elseif (Test-Path -LiteralPath $f) {
            $s = try { Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json } catch { Write-Verbose "Skipping ${f}: $_"; $null }
            if ($s -and $s.PSObject.Properties['id'] -and "$($s.id)" -ceq $_.Name) { $seen[$_.Name] = $true; $s } elseif ($s) { Write-Verbose "Skipping ${f}: its id is not its folder's name" }
        }
    })
    if ($Active) { $all = @($all | Where-Object { $_.PSObject.Properties['status'] -and $_.status -eq 'running' }) }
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
    The applications with sampled FPS in a window ($Where), from both measurements: App (process name without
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
    With 2.0 data and no frame rate of any program in it, sampled_fps_note says so.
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
    if (-not $apps.Count -and -not $legacyData -and $sources.Count -and -not $failed.Contains('sampled_fps')) {
        $out['sampled_fps_note'] = 'No sampled FPS: the PC''s sensors gave no game readings in this time.'
    }
    if ($failed.Count) { $out['telemetry_failed'] = ($failed -join ',') }
    $out
}
function Get-BenchmarkComparisonWarning {
    <#
    Why two sessions may not be comparable, worst first: a different application measured, exact vs
    sampled FPS, an ambiguous application, an incomplete capture, telemetry of the time the program was drawing vs the whole
    session, a different benchmark, low telemetry coverage. Compare-Benchmark.ps1 shows them before the numbers.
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
    # Sessions from before telemetry_window cover the whole session.
    $kind = { param($s) if ("$(& $r $s 'telemetry_window')" -eq 'drawing') { 'drawing' } else { 'session' } }
    $hasTel = { param($s) $null -ne (& $r $s 'coverage_pct') }
    if ((& $hasTel $Baseline) -and (& $hasTel $Candidate) -and (& $kind $Baseline) -ne (& $kind $Candidate)) {
        $part, $whole = if ((& $kind $Baseline) -eq 'drawing') { $Baseline, $Candidate } else { $Candidate, $Baseline }
        "Different windows: temperatures, power, clocks and load cover only the time the program was drawing in $($part.id), and the whole session, menus and loading included, in $($whole.id)."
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

Export-ModuleMember -Function Get-BenchmarkDataRoot, Get-BenchmarkStoreRoot, Get-BenchmarkReadRoot, Initialize-BenchmarkStore, Get-BenchmarkSessionProblem, Import-BenchmarkSession, ConvertTo-BenchmarkStartLine, ConvertTo-LocalTime, ConvertTo-BenchmarkSpanLine, Get-FrameTimeStats, Get-BenchmarkSessionRoot, New-BenchmarkSessionId, Save-BenchmarkSession,
    Get-BenchmarkSession, Get-BenchmarkTelemetry, Get-WtfReadingFilter, Select-WtfFirstReading, Get-WtfMergedValue, Get-WtfSampledApp, Compare-BenchmarkResult, ConvertTo-IntervalSeconds, Get-TelemetryCoverage, Select-BenchmarkGpu, Read-PresentMonCapture, Find-BenchmarkSessionPathProblem, Get-BenchmarkComparisonWarning,
    Select-BenchmarkApp, Test-BenchmarkCaptureProcess, Select-CaptureApp, Measure-BenchmarkCapture, Get-BenchmarkResult, Get-BenchmarkField, Send-BenchmarkResult
