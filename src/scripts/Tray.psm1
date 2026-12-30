# Logic of the optional tray app (Start-Tray.ps1), without any user interface so it can be tested.
# The tray runs as the signed-in user, never elevated, and never reads a credential: its inputs are
# the collector status file Telegraf writes (allow-listed counters only, see New-TelegrafConfig.ps1
# -StatusFile), the public tray.json the installer writes, and the Telegraf service's state.
# Design and security decisions: docs/tray-design.md.

$script:AdminSids = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
# Rights that change something (Modify and FullControl also contain the read bits). 0x50000000: generic all/write.
$script:WriteMask = [int][Security.AccessControl.FileSystemRights]'CreateFiles, AppendData, WriteExtendedAttributes, WriteAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x50000000
$script:PawnIOKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO'
$script:StateRank = @{ Healthy = 0; Paused = 0; Unsupported = 1; Unknown = 2; Degraded = 3; Stale = 4; Unavailable = 5 }

function Read-TrayStatusFile {
    <#
    The newest records of Telegraf's JSON status stream: at most -MaxBytes from the end of the file, and
    what is left of that from the newest rotated file while the current one is shorter, opened read-only
    without blocking Telegraf's writes or rotation. A partial first or last line is skipped, not an error; records with
    a timestamp in the future are dropped. Returns @{ Records; Skipped; Exists }.
    #>
    param([Parameter(Mandatory)][string]$Path, [int]$MaxBytes = 65536, [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow)
    $readLimit = [math]::Max(1024, $MaxBytes)
    $out = New-Object System.Collections.Generic.List[object]; $skipped = 0
    $files = @()
    if ([IO.File]::Exists($Path)) { $files += $Path }
    $dir = [IO.Path]::GetDirectoryName($Path); $stem = [IO.Path]::GetFileNameWithoutExtension($Path); $ext = [IO.Path]::GetExtension($Path)
    $rotated = @(if ([IO.Directory]::Exists($dir)) { Get-ChildItem -LiteralPath $dir -Filter "$stem.*$ext" -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc -Descending | Select-Object -First 1 })
    if (-not $files.Count -and -not $rotated.Count) { return @{ Records = @(); Skipped = 0; Exists = $false } }
    $read = {
        param([string]$f, [long]$most)
        $fs = [IO.File]::Open($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $start = [math]::Max(0, $fs.Length - $most)
            $fs.Position = $start
            $buf = New-Object byte[] ([int]($fs.Length - $start))
            $n = 0; while ($n -lt $buf.Length) { $r = $fs.Read($buf, $n, $buf.Length - $n); if ($r -le 0) { break }; $n += $r }
            $text = (New-Object Text.UTF8Encoding($false, $false)).GetString($buf, 0, $n)
            $lines = $text -split "`n"
            if ($start -gt 0 -and $lines.Count) { $lines = @($lines | Select-Object -Skip 1) }      # cut mid-line
            $lines
        } finally { $fs.Dispose() }
    }
    $lines = @()
    $cur = @(if ($files.Count) { try { & $read $Path $readLimit } catch { $skipped++ } })
    # A short current file (just rotated) does not go back far enough for the health rules: the newest older file first.
    $rest = $readLimit - $(if ($files.Count) { try { (New-Object IO.FileInfo $Path).Length } catch { 0 } } else { 0 })
    if ($rotated.Count -and $rest -gt 0) { try { $lines += & $read $rotated[0].FullName $rest } catch { $skipped++ } }
    $lines += $cur
    $limit = $Now.ToUnixTimeSeconds() + 60
    foreach ($l in $lines) {
        $t = $l.Trim(); if (-not $t) { continue }
        try { $o = $t | ConvertFrom-Json } catch { $skipped++; continue }
        if (-not $o.name -or -not $o.fields -or $null -eq $o.timestamp) { $skipped++; continue }
        $ts = 0L; if (-not [long]::TryParse("$($o.timestamp)", [ref]$ts) -or $ts -gt $limit -or $ts -le 0) { $skipped++; continue }
        $out.Add($o)
    }
    @{ Records = $out.ToArray(); Skipped = $skipped; Exists = $true }
}

function Get-TraySeries {
    # Samples (oldest first, one per timestamp) of one measurement whose tags match $Tag (name -> regex).
    param([object[]]$Records, [string]$Name, [hashtable]$Tag = @{})
    $sel = @($Records | Where-Object {
        $r = $_; if ($r.name -ne $Name) { return $false }
        foreach ($k in $Tag.Keys) { if ("$($r.tags.$k)" -notmatch $Tag[$k]) { return $false } }
        $true })
    @($sel | Group-Object { [long]$_.timestamp } | Sort-Object { [long]$_.Name } | ForEach-Object { $_.Group[-1] })
}

function Get-TrayDelta([object]$Prev, [object]$Last, [string]$Field) {
    $a = $Prev.fields.$Field; $b = $Last.fields.$Field
    if ($null -eq $a -or $null -eq $b) { return $null }
    [double]$b - [double]$a
}

function New-TrayState([string]$State, [string]$Detail) { [pscustomobject]@{ State = $State; Detail = $Detail } }

function Get-TrayCollectorHealth {
    <#
    What the 2.0 collector says about its own reading (wtf_collector_health, one line per gather and source), as a state.
    One gather without readings is not a failure (HWiNFO holds its table for a moment), two in a row are, so a first one waits
    for the second. A collector that stopped reporting while Telegraf goes on is said after a while, not at once: LibreHardwareMonitor takes seconds to open.
    #>
    param([object[]]$Records = @(), [ValidateSet('lhm', 'hwinfo')][string]$Source, [string]$FrameProblem = '')
    $name = if ($Source -eq 'lhm') { 'LibreHardwareMonitor' } else { 'HWiNFO' }
    $h = @(Get-TraySeries $Records 'wtf_collector_health' @{ source = "^$Source$" })
    $last = if ($h.Count) { [long]$h[-1].timestamp } else { 0L }
    # Telegraf's own reports since the collector's last one.
    $since = @($Records | Where-Object { $_.name -eq 'internal_gather' -and [long]$_.timestamp -gt $last } | ForEach-Object { [long]$_.timestamp } | Sort-Object -Unique)
    if ($since.Count -ge 10 -or ($since.Count -ge 3 -and $since[-1] - $since[0] -ge 45)) { return New-TrayState Degraded "the collector stopped reporting: no $name readings (Telegraf's log says why)" }
    if (-not $h.Count) { return New-TrayState Unknown "waiting for the collector's first report" }
    $two = @($h | Select-Object -Last 2)
    $ok = @($two | Where-Object { "$($_.fields.state)" -in 'ok', 'repeated' })
    if (-not $ok.Count) {
        if ($two.Count -lt 2) { return New-TrayState Unknown "waiting for the collector's second report" }
        $why = switch ("$($two[-1].fields.state)") {
            'failed' { if ($Source -eq 'lhm') { "no readings: LibreHardwareMonitor could not read this PC's sensors (Telegraf's log says why)" } else { 'no new readings: HWiNFO closed, or its shared memory stopped (HWiNFO Free: after 12 h)' } }
            'empty' { "no readings: $name found no sensors" }
            { $_ -in 'future', 'out_of_order' } { "readings are not stored: $name's time and Windows' clock do not agree" }
            default { 'the collector reports a state this tray does not know: update wintelefluxana' }
        }
        return New-TrayState Degraded $why
    }
    $r = @($ok | Where-Object { $_.fields.state -eq 'ok' } | Select-Object -Last 1)
    $errors = [long]$ok[-1].fields.errors
    if ($r.Count -and [long]$r[0].fields.written -le 0) { return New-TrayState Degraded "no readings stored: $([long]$r[0].fields.readings) were read, none could be written (Telegraf's log says why)" }
    if ($errors -gt 0) { return New-TrayState Degraded "readings arriving, with $errors error$(if ($errors -ne 1) { 's' }) (Telegraf's log says which)" }
    if ($FrameProblem) { return New-TrayState Degraded $FrameProblem }
    if ($r.Count) { New-TrayState Healthy "$([long]$r[0].fields.written) readings in the last interval" }
    else { New-TrayState Healthy "$([long]$ok[-1].fields.readings) readings, not updated by $name since the last interval" }
}

function Get-TrayHealth {
    <#
    Collector, HWiNFO and InfluxDB health from the status records, the service state and the
    collection interval. Never just "connected": healthy, degraded, stale, unavailable, unsupported
    or unknown, each with a short reason. Counters are compared only between two samples of the same
    output or input; a counter that went down (Telegraf restarted) gives "unknown", not "healthy".
    -SensorSource (tray.json): lhm or hwinfo with the 2.0 collector, whose own health line then says how the sensors are
    read (Get-TrayCollectorHealth); empty for the 1.x HWiNFO plugin. SensorName in the result: what to call that line.
    #>
    param([object[]]$Records = @(), [Parameter(Mandatory)][string]$ServiceState, [int]$IntervalSeconds = 10,
          [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [bool]$StatusFileExists = $true, $Pause, [string]$FrameProblem = '', [ValidateSet('', 'lhm', 'hwinfo')][string]$SensorSource = '')
    $sensorName = if ($SensorSource -eq 'lhm') { 'Sensors' } else { 'HWiNFO' }
    # Paused on purpose (Set-Collection.ps1) and still stopped: not a failure. Once the collector runs
    # again the pause is over, whatever the record says (a restart ends a pause unless it was kept).
    if ($Pause -and $Pause.Paused -and $ServiceState -ne 'Running') {
        $d = "paused since $($Pause.Since.ToLocalTime().ToString('ddd HH:mm'))$(if ($Pause.KeepAfterRestart) { ', also after a restart' })"
        $p = New-TrayState Paused $d
        return [pscustomobject]@{ Collector = $p; HWiNFO = (New-TrayState Paused 'not read while paused'); InfluxDB = (New-TrayState Paused $(if ($Pause.Scope -eq 'local') { 'stopped with the collector' } else { 'not written while paused' })); Overall = 'Paused'; SensorName = $sensorName }
    }
    $res = [ordered]@{}
    $staleAfter = [math]::Max(3 * $IntervalSeconds, 45)
    $latest = if ($Records.Count) { ($Records | ForEach-Object { [long]$_.timestamp } | Measure-Object -Maximum).Maximum } else { 0 }
    $age = if ($latest) { $Now.ToUnixTimeSeconds() - $latest } else { $null }
    $fresh = $false
    # ---- collector
    if ($ServiceState -eq 'Missing') { $res.Collector = New-TrayState Unavailable 'service not installed' }
    elseif ($ServiceState -ne 'Running') { $res.Collector = New-TrayState Unavailable "service $($ServiceState.ToLower())" }
    elseif (-not $StatusFileExists) { $res.Collector = New-TrayState Unknown 'running; no status file yet' }
    elseif ($null -eq $age) { $res.Collector = New-TrayState Unknown 'running; no status yet' }
    elseif ($age -gt $staleAfter) { $res.Collector = New-TrayState Stale "running, but its last status is $([int]$age) s old" }
    else { $res.Collector = New-TrayState Healthy 'running'; $fresh = $true }

    # ---- HWiNFO: readings must keep arriving (a cumulative count above zero proves nothing)
    $hw = @(Get-TraySeries $Records 'internal_gather' @{ alias = '^hwinfo$' })
    if (-not $fresh) { $res.HWiNFO = New-TrayState Unknown 'no current collector status' }
    elseif ($SensorSource) { $res.HWiNFO = Get-TrayCollectorHealth -Records $Records -Source $SensorSource -FrameProblem $FrameProblem }
    elseif (-not $hw.Count) { $res.HWiNFO = New-TrayState Unsupported 'not collected by this configuration' }
    elseif ($hw.Count -lt 2) { $res.HWiNFO = New-TrayState Unknown 'waiting for a second sample' }
    else {
        $d = Get-TrayDelta $hw[-2] $hw[-1] 'metrics_gathered'; $e = Get-TrayDelta $hw[-2] $hw[-1] 'errors'
        if ($null -eq $d -or $d -lt 0) { $res.HWiNFO = New-TrayState Unknown 'collector restarted; waiting for new samples' }
        elseif ($d -eq 0) { $res.HWiNFO = New-TrayState Degraded 'no new readings: HWiNFO closed, or its shared memory stopped (HWiNFO Free: after 12 h)' }
        elseif ($e -gt 0) { $res.HWiNFO = New-TrayState Degraded "readings arriving, with plugin errors" }
        elseif ($FrameProblem) { $res.HWiNFO = New-TrayState Degraded $FrameProblem }
        else { $res.HWiNFO = New-TrayState Healthy "$([int]$d) readings in the last interval" }
    }

    # ---- InfluxDB: only the InfluxDB output's own counters (the status file output must not count)
    $db = @(Get-TraySeries $Records 'internal_write' @{ output = '^influxdb' })
    if (-not $fresh) { $res.InfluxDB = New-TrayState Unknown 'no current collector status' }
    elseif (-not $db.Count) { $res.InfluxDB = New-TrayState Unsupported 'no InfluxDB output in the status' }
    elseif ($db.Count -lt 2) { $res.InfluxDB = New-TrayState Unknown 'waiting for a second sample' }
    else {
        $p = $db[-2]; $l = $db[-1]
        $w = Get-TrayDelta $p $l 'metrics_written'; $dr = Get-TrayDelta $p $l 'metrics_dropped'
        $er = @((Get-TrayDelta $p $l 'errors'), (Get-TrayDelta $p $l 'write_errors') | Where-Object { $null -ne $_ } | Measure-Object -Maximum).Maximum
        $fill = if ($l.fields.buffer_limit -gt 0) { [math]::Round(100 * [double]$l.fields.buffer_size / [double]$l.fields.buffer_limit) } else { $null }
        $fillText = if ($null -ne $fill) { "; buffer $fill% full" } else { '' }
        if ($null -eq $w -or $w -lt 0 -or $dr -lt 0 -or $er -lt 0) { $res.InfluxDB = New-TrayState Unknown 'collector restarted; waiting for new samples' }
        elseif ($dr -gt 0) { $res.InfluxDB = New-TrayState Degraded "data is being dropped (buffer full)$fillText" }
        elseif ($er -gt 0) { $res.InfluxDB = New-TrayState Degraded "cannot write; data is kept in the buffer$fillText" }
        elseif ($w -gt 0) { $res.InfluxDB = New-TrayState Healthy "writing$fillText" }
        else { $res.InfluxDB = New-TrayState Unknown "no writes in the last interval$fillText" }
    }
    $worst = @($res.Values | Sort-Object { $script:StateRank[$_.State] } -Descending)[0].State
    [pscustomobject]@{ Collector = $res.Collector; HWiNFO = $res.HWiNFO; InfluxDB = $res.InfluxDB; Overall = $worst; SensorName = $sensorName }
}

function Get-TraySensorGap {
    <#
    The kinds of readings this PC's last hardware scan found no value for (missingReadings in tray.json, 2.0 collector) and
    why: Text for the menu, Detail for the message behind it. Nothing when none is missing. -PawnIO: whether the driver
    LibreHardwareMonitor reads the CPU and the motherboard through is installed now (as Test-PawnIOInstalled in
    CollectorInstall.psm1, which the tray does not load).
    #>
    param([AllowNull()]$Settings, [bool]$PawnIO = (@($script:PawnIOKeys | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0))
    if (-not $Settings -or -not $Settings.SensorSource) { return }
    $gap = @($Settings.MissingReadings | Where-Object { $_ })
    if (-not $gap.Count) { return }
    $driver = @($gap | Where-Object { $_ -match '^(CPU|motherboard|fan|memory)' })
    $again = "If that changed since, choose 'Rescan hardware...' in this menu."
    if ($Settings.SensorSource -eq 'hwinfo') { $why = 'HWiNFO did not list them'; $detail = "HWiNFO did not list them at the last hardware scan, or they are turned off in its sensors window. $again" }
    elseif ($PawnIO -or -not $driver.Count) { $why = 'the last hardware scan found none'; $detail = "LibreHardwareMonitor gave no value for them at the last hardware scan: it may not support them on this hardware. $again" }
    else {
        $why = 'the PawnIO driver is not installed'
        $detail = "LibreHardwareMonitor reads the CPU, the motherboard and the memory modules through the PawnIO driver (https://pawnio.eu), which is not installed on this PC. " +
            "To add it, run .\install.ps1 -Upgrade -InstallPawnIO as administrator in the setup folder, or install it yourself and choose 'Rescan hardware...' in this menu."
    }
    $more = if ($gap.Count -gt 2) { "$($gap[0]), $($gap[1]) and $($gap.Count - 2) more" } else { $gap -join ' and ' }
    [pscustomobject]@{ Text = "Not measured: $more - $why"; Detail = "This PC's sensors give no values for: $($gap -join ', ').`n`n$detail" }
}

# Programs whose frames the dashboards leave out: they draw, but are not games. The same list as Get-DefaultPresentMonExclude
# (HardwareProfile.psm1), which the tray does not load; tests/Tray.Tests.ps1 compares them. Regular expressions, without ".exe".
$script:NotGames = @('dwm', 'explorer', 'ApplicationFrameHost', 'ShellHost', 'SearchHost', 'StartMenuExperienceHost', 'LockApp', 'SystemSettings',
    'TextInputHost', 'smartscreen', 'backgroundTaskHost', 'StoreDesktopExtension', 'csrss', 'audiodg', 'WindowsTerminal', 'powershell', 'pwsh',
    'firefox', 'chrome', 'msedge', 'msedgewebview2', 'opera', 'brave', 'vivaldi', 'Discord', 'Slack', 'Teams', 'ms-teams', 'Spotify', 'Code', 'claude',
    '1Password', 'steamwebhelper', 'Steam', 'EpicWebHelper', 'EpicGamesLauncher', 'Battle\.net', 'EADesktop', 'EACefSubProcess', 'Link2EA',
    'Launcher', 'REDlauncher', 'SocialClubHelper', 'RockstarService', 'GalaxyClient', 'UbisoftConnect', 'upc', 'Overwolf', 'obs64',
    'lghub', 'lghub_software_manager', 'iCUE', 'SignalRgb', 'FanControl', 'HWiNFO64', 'MSIAfterburner', 'RTSS', 'RadeonSoftware',
    'NVIDIA App', 'NVIDIA Overlay', 'aquasuite', 'vlc', 'mpc-hc64', 'CrashReportClient', 'Vortex')
function Test-TrayGameName([string]$Name) { [bool]$Name -and $Name -notmatch ('^(' + ($script:NotGames -join '|') + ')$') }

function Get-TrayGpuShare {
    <# Share of the GPU's 3D and compute engines (percent) per process id, from Windows' own counters between two reads. #>
    param([int]$Milliseconds = 1000)
    $cat = New-Object Diagnostics.PerformanceCounterCategory 'GPU Engine'
    $a = $cat.ReadCategory()['Utilization Percentage']; [Threading.Thread]::Sleep($Milliseconds); $b = $cat.ReadCategory()['Utilization Percentage']
    $sum = @{}
    foreach ($k in $b.Keys) {
        if ("$k" -notmatch '^pid_(\d+)_.*engtype_(3D|Compute|Graphics)' -or -not $a.Contains($k)) { continue }
        $id = [int]$Matches[1]; $sum[$id] = [double]$sum[$id] + [Diagnostics.CounterSample]::Calculate($a[$k].Sample, $b[$k].Sample)
    }
    $sum
}

function Get-TrayFrameFact {
    <#
    What says whether HWiNFO records the game's frames under the game's name: Label (the program its PresentMon sensor
    names, without .exe), the program in front (Pid, Name) and the GPU share of both. Nothing without that sensor. The
    GPU is only measured when the names differ and the one in front may be a game. Slow (seconds): run in the background.
    #>
    param([Parameter(Mandatory)][int]$ForegroundPid)
    $label = $null
    foreach ($r in (Get-HwinfoSnapshot).Readings) { if ("$($r.SensorName)" -match '^PresentMon \[(.+?)(\.exe)?\]$') { $label = $Matches[1]; break } }
    if (-not $label) { return }
    $p = Get-Process -Id $ForegroundPid -ErrorAction SilentlyContinue
    $f = [pscustomobject]@{ Label = $label; Pid = $ForegroundPid; Name = $(if ($p) { $p.ProcessName } else { '' }); Gpu = $null; LabelGpu = $null }
    if ($f.Name -and $f.Name -ne $label -and (Test-TrayGameName $f.Name)) {
        $gpu = Get-TrayGpuShare
        $f.Gpu = [double]$gpu[$ForegroundPid]; $f.LabelGpu = 0.0
        foreach ($q in @(Get-Process -Name ([Management.Automation.WildcardPattern]::Escape($label)) -ErrorAction SilentlyContinue)) { $f.LabelGpu += [double]$gpu[$q.Id] }
    }
    $f
}

function Update-TrayFrameState {
    <#
    Whether a game's frames are recorded under another program's name (seen with HWiNFO 8.70: a game's frames stayed
    under "powershell.exe" for hours, and the Gaming panels leave that out). $State is the previous result, $Fact a new
    Get-TrayFrameFact, or nothing when it could not be read. Suspicious: the program in front is no desktop app and keeps the
    GPU busy, while the program HWiNFO names does not use it, so it cannot be the one drawing. Said after -Checks checks in
    a row. It then holds, also with another window in front, until HWiNFO names the game or the game (-Running) has ended.
    Never for dwm: Windows' own compositor is named whenever nothing else is.
    #>
    param($State, $Fact, [bool]$Running = $true, [int]$Checks = 3)
    $none = [pscustomobject]@{ Count = 0; Pid = 0; Game = $null; Label = $null; Problem = '' }
    if ($State -and $State.Problem) {
        if (-not $Running -or ($Fact -and $Fact.Label -eq $State.Game)) { return $none }
        return $State
    }
    if (-not $Fact -or -not $Fact.Name -or $Fact.Label -eq $Fact.Name -or $Fact.Label -eq 'dwm' -or $null -eq $Fact.Gpu -or $Fact.Gpu -lt 30 -or $Fact.LabelGpu -ge 5) { return $none }
    $n = if ($State -and $State.Pid -eq $Fact.Pid -and $State.Label -eq $Fact.Label) { $State.Count + 1 } else { 1 }
    [pscustomobject]@{ Count = $n; Pid = $Fact.Pid; Game = $Fact.Name; Label = $Fact.Label
        Problem = $(if ($n -ge $Checks) { "restart HWiNFO: it records $($Fact.Name)'s frames as $($Fact.Label)" } else { '' }) }
}

function Resolve-TrayBenchmarkGame {
    <#
    The running program a benchmark's game means: its program name, or the title of its window ("Star Wars - Zero
    Company" is SWZeroCompany's; only letters and digits count, and only one program may match). Nothing when none is running.
    #>
    param([Parameter(Mandatory)][string]$Game, [object[]]$Process = @(Get-Process -ErrorAction SilentlyContinue | Select-Object ProcessName, MainWindowTitle))
    $n = $Game.Trim() -replace '\.exe$', ''
    $hit = @($Process | Where-Object { $_.ProcessName -eq $n })
    if ($hit.Count) { return "$($hit[0].ProcessName)" }
    $plain = { param($t) ("$t" -replace '[^\p{L}\p{Nd}]', '').ToLowerInvariant() }
    $want = & $plain $n
    if ($want.Length -lt 3) { return }
    $names = @($Process | Where-Object { $_.MainWindowTitle -and (& $plain $_.MainWindowTitle) -eq $want } | ForEach-Object { "$($_.ProcessName)" } | Sort-Object -Unique)
    if ($names.Count -eq 1) { $names[0] }
}

function Read-TrayCollectionState {
    <#
    The pause record Set-Collection.ps1 keeps next to the status file (collection.json): whether
    collection is paused, since when, and whether the pause is kept after a restart. Missing or
    unreadable: not paused.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $none = [pscustomobject]@{ Paused = $false; Since = $null; KeepAfterRestart = $false; Scope = $null }
    try {
        if (-not [IO.File]::Exists($Path)) { return $none }
        $j = [IO.File]::ReadAllText($Path) | ConvertFrom-Json
        $since = [DateTimeOffset]::MinValue
        if ("$($j.state)" -ne 'paused' -or -not [DateTimeOffset]::TryParse("$($j.pausedAt)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$since)) { return $none }
        [pscustomobject]@{ Paused = $true; Since = $since; KeepAfterRestart = [bool]$j.keepAfterRestart; Scope = $(if ("$($j.scope)" -eq 'local') { 'local' } else { 'remote' }) }
    } catch { $none }
}

function Test-TrayUrl {
    # An absolute http(s) URL without user information: the only kind the tray opens.
    param([string]$Url)
    $u = $null
    if (-not $Url -or -not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$u)) { return $false }
    ($u.Scheme -in 'http', 'https') -and -not $u.UserInfo -and $u.Host
}

function Read-TraySettings {
    <#
    The public tray.json (admin-written, readable by users; never credentials). Only known keys are
    used; URLs must pass Test-TrayUrl, versions must be MAJOR.MINOR.PATCH, paths must be absolute.
    #>
    param([Parameter(Mandatory)][string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $s = [ordered]@{ Version = $null; DashboardUrl = $null; CaseDisplayUrl = $null; Remote = $false; StatusFile = $null; SetupDir = $null; ServiceName = 'wintelefluxana-telegraf'; IntervalSeconds = 10; SensorSource = ''; MissingReadings = @() }
    if ("$($j.version)" -match '^\d+\.\d+\.\d+$') { $s.Version = "$($j.version)" }
    foreach ($k in 'dashboardUrl', 'caseDisplayUrl') { if (Test-TrayUrl "$($j.$k)") { $s[$k.Substring(0, 1).ToUpper() + $k.Substring(1)] = "$($j.$k)" } }
    if ($j.PSObject.Properties['remote'] -and $j.remote -eq $true) { $s.Remote = $true }
    foreach ($k in 'statusFile', 'setupDir') { $v = "$($j.$k)"; if ($v -and [IO.Path]::IsPathRooted($v) -and $v -notmatch '^\\\\') { $s[$k.Substring(0, 1).ToUpper() + $k.Substring(1)] = $v } }
    if ("$($j.serviceName)" -match '^[A-Za-z0-9_.-]{1,80}$') { $s.ServiceName = "$($j.serviceName)" }
    $iv = 0; if ([int]::TryParse("$($j.intervalSeconds)", [ref]$iv) -and $iv -ge 1 -and $iv -le 3600) { $s.IntervalSeconds = $iv }
    if ("$($j.sensorSource)" -cin 'lhm', 'hwinfo') { $s.SensorSource = "$($j.sensorSource)" }      # the 2.0 collector
    # Whether benchmarks capture frames. Without the field (an install from before it): when PresentMon is there, which then had no other use.
    $s.FrameCapture = $null; if ($j.PSObject.Properties['frameCapture']) { $s.FrameCapture = $j.frameCapture -eq $true }
    $s.MissingReadings = @(@($j.missingReadings) | Where-Object { "$_" -match '^[A-Za-z ]{1,40}\z' } | Select-Object -First 12 | ForEach-Object { "$_" })
    [pscustomobject]$s
}

function Compare-TrayVersion {
    # 1 when $Latest is newer than $Current, 0 when equal, -1 when older; $null if either is not MAJOR.MINOR.PATCH.
    param([string]$Current, [string]$Latest)
    $c = "$Current".TrimStart('v'); $l = "$Latest".TrimStart('v')
    if ($c -notmatch '^\d+\.\d+\.\d+$' -or $l -notmatch '^\d+\.\d+\.\d+$') { return $null }
    ([version]$l).CompareTo([version]$c)
}

function Get-TrayReleaseUrl {
    # The release page of a version, built from the validated version (never a URL from the API response).
    param([Parameter(Mandatory)][string]$Version)
    $v = $Version.TrimStart('v'); if ($v -notmatch '^\d+\.\d+\.\d+$') { throw "Not a version: $Version" }
    "https://github.com/Berman510/wintelefluxana/releases/tag/v$v"
}

function Get-TrayPackageRecord {
    # What the Windows Installer package recorded about itself (HKLM, 64-bit view: only administrators write it), or
    # nothing. The key is the one Get-WtfPackageRegistration (Wtf.Common.psm1) reads; the tray does not load that module.
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
    try {
        $key = $base.OpenSubKey('SOFTWARE\wintelefluxana\Package')
        if (-not $key) { return }
        try { [pscustomobject]@{ InstallFolder = "$($key.GetValue('InstallFolder'))"; Version = "$($key.GetValue('Version'))" } } finally { $key.Dispose() }
    } finally { $base.Dispose() }
}

function Get-TrayPendingSetup {
    <#
    The installed Windows Installer package when it is newer than the collector: the package only brings the setup
    files, so the old collector keeps running until setup is run too. Returns Version, Folder and OpenSetup (the
    script that opens the package's setup and asks for administrator rights), or nothing.
    #>
    param([AllowNull()][AllowEmptyString()][string]$InstalledVersion, $Package = (Get-TrayPackageRecord))
    if (-not $Package -or (Compare-TrayVersion -Current $InstalledVersion -Latest "$($Package.Version)") -ne 1) { return }
    $folder = "$($Package.InstallFolder)".TrimEnd('\')
    if ($folder -notmatch '^[A-Za-z]:\\[^\\]' -or $folder.Substring(2) -match '[:*?"<>|%]') { return }
    $open = [IO.Path]::Combine($folder, 'msi\Open-Setup.ps1')
    if (-not [IO.File]::Exists($open)) { return }
    [pscustomobject]@{ Version = "$($Package.Version)"; Folder = $folder; OpenSetup = $open }
}

function Get-TrayUpdateState {
    <#
    What the newest release means for this PC: 'Release' (newer than everything here: its page), 'Setup' (its package,
    or a newer one, is already here and waits for setup: no download), 'Current', or 'Unknown' (not comparable).
    #>
    param([AllowNull()][AllowEmptyString()][string]$InstalledVersion, [string]$Latest, $Pending)
    $cmp = Compare-TrayVersion -Current $InstalledVersion -Latest $Latest
    if ($null -eq $cmp) { return 'Unknown' }
    if ($Pending) { if ((Compare-TrayVersion -Current $Pending.Version -Latest $Latest) -eq 1) { return 'Release' } else { return 'Setup' } }
    if ($cmp -eq 1) { 'Release' } else { 'Current' }
}

function Find-TrayPathProblem {
    <#
    Why a folder tree (the setup folder Settings starts install.ps1 from, elevated) could be changed
    by someone other than an administrator, or nothing: a link or junction anywhere in it or on the
    way to it, an owner that is not SYSTEM/Administrators/TrustedInstaller, or a write-type entry for
    anyone else. The signed-in user does not count as an administrator: their own processes run
    without elevation. Folders above it must not let others replace it (delete/permission rights).
    #>
    param([Parameter(Mandatory)][string]$Path)
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if (-not [IO.Directory]::Exists($full)) { return "$full does not exist" }
    if ([IO.File]::GetAttributes($full) -band [IO.FileAttributes]::ReparsePoint) { return "$full is a link or junction" }
    $check = {
        param([string]$p, [int]$mask, [bool]$above)
        if ($above -and [IO.Path]::GetPathRoot($p) -ieq $p) { $mask = $mask -band -bnot 0x10000 }      # a drive's root cannot be deleted or renamed
        $acl = Get-Acl -LiteralPath $p
        $o = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($o -notin $script:AdminSids) { return "$p is owned by $($acl.Owner)" }
        foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($r.AccessControlType -ne 'Allow' -or ($above -and ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly))) { continue }
            $sid = $r.IdentityReference.Value
            if ($sid -in $script:AdminSids -or $sid -eq 'S-1-3-0') { continue }
            if (([int]$r.FileSystemRights -band $mask) -ne 0) { return "$p can be changed by $(try { $r.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { $sid })" }
        }
    }
    $replace = [int][Security.AccessControl.FileSystemRights]'Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x10000000
    $a = Split-Path -Parent $full
    while ($a) {
        if ([IO.Directory]::Exists($a)) {
            if ($a.Length -gt 3 -and ([IO.File]::GetAttributes($a) -band [IO.FileAttributes]::ReparsePoint)) { return "$a is a link or junction" }
            $why = & $check $a $replace $true; if ($why) { return $why }
        }
        $next = Split-Path -Parent $a; if ($next -eq $a) { break }; $a = $next
    }
    $todo = New-Object System.Collections.Generic.Stack[string]; $todo.Push($full)
    while ($todo.Count) {
        $p = $todo.Pop()
        if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) { return "$p is a link or junction" }
        $why = & $check $p $script:WriteMask $false; if ($why) { return $why }
        if ([IO.Directory]::Exists($p)) { foreach ($c in [IO.Directory]::GetFileSystemEntries($p)) { $todo.Push($c) } }
    }
}

# ---------------------------------------------------------------- benchmarks from the tray
# The tray asks for a session through UAC; everything it passes is one base64 JSON request that the
# elevated Invoke-TrayBenchmark.ps1 decodes and validates again with the same function.
function Test-TrayBenchmarkRequest {
    <# The validated request (ordered: name, notes, game, durationSeconds, delaySeconds), or throws. #>
    param([Parameter(Mandatory)]$Request)
    $h = @{}
    if ($Request -is [Collections.IDictionary]) { foreach ($k in $Request.Keys) { $h["$k"] = $Request[$k] } } else { foreach ($p in $Request.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    $get = { param($k) $h[$k] }
    $name = "$(& $get 'name')".Trim(); $notes = "$(& $get 'notes')".Trim(); $game = ("$(& $get 'game')".Trim() -replace '\.exe$', '')
    if (-not $name) { throw 'Give the benchmark a name.' }
    if ($name.Length -gt 100) { throw 'The name is longer than 100 characters.' }
    if ($notes.Length -gt 500) { throw 'The notes are longer than 500 characters.' }
    if ($name -match '\p{Cc}' -or $notes -match '\p{Cc}') { throw 'The name and notes must be one line of text.' }
    if ($game -and $game -notmatch '^[A-Za-z0-9 _.()+\-]{1,64}$') { throw "'$game' is not a process name (the game's .exe name, without a path)." }
    $num = { param($k, $min, $max, $what)
        $v = & $get $k; if ($null -eq $v -or "$v" -eq '') { return 0 }
        $i = 0; if (-not [int]::TryParse("$v", [ref]$i)) { throw "$what must be a whole number of seconds." }
        if ($i -ne 0 -and ($i -lt $min -or $i -gt $max)) { throw "$what must be 0 or $min to $max seconds." }
        $i }
    $duration = & $num 'durationSeconds' 5 7200 'The length'
    $delay = & $num 'delaySeconds' 1 600 'The delay'
    [ordered]@{ name = $name; notes = $notes; game = $game; durationSeconds = $duration; delaySeconds = $delay }
}
function ConvertTo-TrayBenchmarkRequest {
    param([Parameter(Mandatory)]$Request)
    $v = Test-TrayBenchmarkRequest -Request $Request
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($v | ConvertTo-Json -Compress)))
}
function ConvertFrom-TrayBenchmarkRequest {
    param([Parameter(Mandatory)][string]$Encoded)
    if ($Encoded.Length -gt 4096 -or $Encoded -notmatch '^[A-Za-z0-9+/]+={0,2}$') { throw 'Malformed benchmark request.' }
    try { $j = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded)) | ConvertFrom-Json } catch { throw 'Malformed benchmark request.' }
    if ($null -eq $j -or $j -is [array] -or $j.GetType().Name -ne 'PSCustomObject') { throw 'Malformed benchmark request.' }   # one JSON object (5.1 calls almost anything a pscustomobject)
    Test-TrayBenchmarkRequest -Request $j
}

# After a benchmark the person can have another recorded program measured (Stop-Benchmark.ps1 -App): a session and a program's
# name, passed and checked the same way. The name only selects one the capture has.
function Test-TrayBenchmarkChoice {
    <# The validated choice (ordered: session, app), or throws. The session's rule is Test-BenchmarkSessionId's (Wtf.Common.psm1). #>
    param([Parameter(Mandatory)]$Request)
    $from = $Request
    $get = { param($k) if ($from -is [Collections.IDictionary]) { $from[$k] } elseif ($from.PSObject.Properties[$k]) { $from.$k } }
    $id = & $get 'session'; $app = & $get 'app'
    if ($id -isnot [string] -or $id.Length -gt 56 -or $id -cnotmatch '^\d{8}-\d{6}-[a-z0-9]+(-[a-z0-9]+)*\z') { throw 'Not a benchmark session.' }
    if ($app -isnot [string] -or $app -notmatch '^[^\p{Cc}\p{Cf}"\\/:*?<>|]{1,128}\z' -or -not $app.Trim()) { throw 'Not a program name.' }
    [ordered]@{ session = $id; app = $app }
}
function ConvertFrom-TrayBenchmarkChoice {
    param([Parameter(Mandatory)][string]$Encoded)
    if ($Encoded.Length -gt 4096 -or $Encoded -notmatch '^[A-Za-z0-9+/]+={0,2}\z') { throw 'Malformed benchmark request.' }
    try { $j = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded)) | ConvertFrom-Json } catch { throw 'Malformed benchmark request.' }
    if ($null -eq $j -or $j -is [array] -or $j.GetType().Name -ne 'PSCustomObject') { throw 'Malformed benchmark request.' }
    Test-TrayBenchmarkChoice -Request $j
}

function Get-TrayBenchmarkSummary {
    <# One line for a finished session: "completed: Name - 142 fps average (exact, SomeGame), GPU 68 C max". #>
    param([Parameter(Mandatory)]$Session)
    $r = $Session.results
    $val = { param($k) if ($r -and $r.PSObject.Properties[$k] -and $null -ne $r.$k) { [double]$r.$k } else { $null } }
    $parts = @()
    $avg = & $val 'fps_avg'; $low = & $val 'fps_1pct_low'; $kind = 'exact'
    if ($null -eq $avg) { $avg = & $val 'sampled_fps_avg'; $low = & $val 'sampled_fps_1pct_low'; $kind = 'sampled' }
    $app = if ($r -and $r.PSObject.Properties['app'] -and $r.app) { ", $($r.app)" } else { '' }
    if ($null -ne $avg) { $parts += "$([math]::Round($avg)) fps average$(if ($null -ne $low) { ", 1% low $([math]::Round($low))" }) ($kind$app)" }
    $gt = & $val 'gpu_temp_max_c'; if ($null -ne $gt) { $parts += "GPU $([math]::Round($gt)) C max" }
    $len = & $val 'session_duration_s'; if ($null -ne $len) { $parts += $(if ($len -ge 90) { "$([math]::Round($len / 60)) min" } else { "$([math]::Round($len)) s" }) }
    "$($Session.status): $($Session.name)$(if ($parts) { ' - ' + ($parts -join ', ') })"
}

function Get-TrayBenchmarkState {
    <#
    The benchmark sessions saved for this user (the CLI and the tray share them; -Root names the store of
    Get-TrayUserStore and the profile, in that order: a session that is in both counts as the first one has it): the
    running one, if any, whether Windows restarted since it started (it was cut short: Stop-Benchmark.ps1 records it
    as interrupted), and the newest finished one. Reads at most the newest -MaxSessions records,
    each at most 2 MB; unreadable records are skipped.
    #>
    param([string[]]$Root = (Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks'), $BootTime, [int]$MaxSessions = 20)
    $out = [pscustomobject]@{ Running = $null; Interrupted = $false; Last = $null }
    $n = 0
    $dirs = @(foreach ($r in $Root) {
            $n++; if (-not $r -or -not [IO.Directory]::Exists($r)) { continue }
            foreach ($d in [IO.Directory]::GetDirectories($r)) { [pscustomobject]@{ Name = [IO.Path]::GetFileName($d); Path = $d; Order = $n } }
        })
    $dirs = @($dirs | Sort-Object @{ Expression = 'Name'; Descending = $true }, @{ Expression = 'Order' } | Select-Object -First $MaxSessions)
    $seen = @{}
    foreach ($d in $dirs) {
        if ($seen[$d.Name]) { continue }
        $f = Join-Path $d.Path 'session.json'
        try {
            $fi = New-Object IO.FileInfo $f
            if (-not $fi.Exists -or $fi.Length -gt 2MB -or ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $s = [IO.File]::ReadAllText($f) | ConvertFrom-Json
            if (-not $s.id -or -not $s.status) { continue }
            $start = if ($s.start -is [datetime]) { $s.start.ToUniversalTime() } else { [DateTime]::Parse("$($s.start)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
        } catch { continue }
        $seen[$d.Name] = $true
        if ($s.status -eq 'running') {
            if (-not $out.Running) { $out.Running = [pscustomobject]@{ Id = "$($s.id)"; Name = "$($s.name)"; Game = "$($s.game)"; Start = $start } }
        } elseif (-not $out.Last) {
            $out.Last = [pscustomobject]@{ Id = "$($s.id)"; Name = "$($s.name)"; Status = "$($s.status)"; Summary = (Get-TrayBenchmarkSummary -Session $s) }
        }
        if ($out.Running -and $out.Last) { break }
    }
    if ($out.Running -and $null -ne $BootTime) { $out.Interrupted = ([datetime]$BootTime).ToUniversalTime() -gt $out.Running.Start }
    $out
}

# ---------------------------------------------------------------- export diagnostics
function ConvertFrom-TrayTime {
    <#
    A time typed in the export dialog, as a local [datetime], or throws. Understands:
      now; 30 minutes ago, 2 hours ago, an hour ago, half an hour ago, 3 days ago (s/sec, m/min, h/hr, d, w);
      today, yesterday, monday ... sunday (the most recent one, today included), last monday (before today);
      a time of day alone or with any of those: 10pm, 10:30 pm, 22:30, noon, midnight, "yesterday at 10pm",
      "10pm yesterday" (a time of day alone is the most recent one: 10pm at 9am is last night's);
      a date as Windows writes it in your format, or 2026-12-08 21:14.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [datetime]$Now = (Get-Date))
    $t = ($Text.Trim().ToLowerInvariant() -replace '\s+', ' ')
    if (-not $t) { throw 'Type a time, for example "30 minutes ago" or "yesterday at 10pm".' }
    if ($t.Length -gt 60) { throw 'That is longer than any time.' }
    if ($t -eq 'now') { return $Now }
    # relative: "<n> <unit> ago"
    $units = @{ s = 1; sec = 1; secs = 1; second = 1; seconds = 1; m = 60; min = 60; mins = 60; minute = 60; minutes = 60
        h = 3600; hr = 3600; hrs = 3600; hour = 3600; hours = 3600; d = 86400; day = 86400; days = 86400; w = 604800; week = 604800; weeks = 604800 }
    if ($t -eq 'half an hour ago') { return $Now.AddMinutes(-30) }
    if ($t -match '^(\d{1,5}|an?|one)\s?([a-z]+) ago$' -and $units.ContainsKey($Matches[2])) {
        $count = $Matches[1]; $unit = $Matches[2]
        $n = if ($count -match '^\d+$') { [int]$count } else { 1 }
        return $Now.AddSeconds(-$n * $units[$unit])
    }
    # a day, a time of day, or both (either order, "at" optional)
    $days = 'sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday'
    $dayRx = '(today|yesterday|(?:last )?(?:' + ($days -join '|') + '))'
    $timeRx = '(noon|midnight|\d{1,2}(?::\d{2})?(?::\d{2})? ?(?:am|pm|a\.m\.|p\.m\.)?)'
    $day = $null; $tod = $null
    if ($t -match "^$dayRx(?:,? (?:at )?$timeRx)?$") { $day = $Matches[1]; if ($Matches.Count -gt 2) { $tod = $Matches[2] } }
    elseif ($t -match "^(?:at )?$timeRx(?: $dayRx)?$") { $tod = $Matches[1]; if ($Matches.Count -gt 2) { $day = $Matches[2] } }
    if ($day -or $tod) {
        $span = $null
        if ($tod) {
            $x = $tod -replace '\.', '' -replace ' ', ''
            if ($x -eq 'noon') { $span = [TimeSpan]::FromHours(12) }
            elseif ($x -eq 'midnight') { $span = [TimeSpan]::Zero }
            elseif ($x -match '^(\d{1,2})(?::(\d{2}))?(?::(\d{2}))?(am|pm)?$') {
                $hh = [int]$Matches[1]; $mm = if ($Matches[2]) { [int]$Matches[2] } else { 0 }; $ss = if ($Matches[3]) { [int]$Matches[3] } else { 0 }
                $ap = $Matches[4]
                if (-not $ap -and -not $Matches[2] -and -not $day) { $span = $null }       # a bare number is no time
                elseif ($mm -gt 59 -or $ss -gt 59 -or ($ap -and ($hh -lt 1 -or $hh -gt 12)) -or (-not $ap -and $hh -gt 23)) { throw "'$tod' is not a time of day." }
                else {
                    if ($ap -eq 'am' -and $hh -eq 12) { $hh = 0 } elseif ($ap -eq 'pm' -and $hh -lt 12) { $hh += 12 }
                    $span = New-Object TimeSpan $hh, $mm, $ss
                }
            }
        }
        if ($tod -and $null -eq $span) { $day = $null; $tod = $null }
    }
    if ($day -or $tod) {
        $base = $Now.Date
        if ($day -eq 'yesterday') { $base = $base.AddDays(-1) }
        elseif ($day -and $day -ne 'today') {
            $last = $day.StartsWith('last ')
            $want = [array]::IndexOf($days, ($day -replace '^last ', ''))
            $back = ((7 + [int]$Now.DayOfWeek - $want) % 7)
            if ($last -and $back -eq 0) { $back = 7 }
            $base = $base.AddDays(-$back)
        }
        $r = if ($null -ne $span) { $base.Add($span) } else { $base }
        if (-not $day -and $r -gt $Now) { $r = $r.AddDays(-1) }           # a time of day alone: the most recent one
        return [datetime]::SpecifyKind($r, [DateTimeKind]::Local)
    }
    # a date and time as written in this culture, or ISO
    $p = [datetime]::MinValue
    foreach ($c in @([Globalization.CultureInfo]::CurrentCulture, [Globalization.CultureInfo]::InvariantCulture)) {
        if ([datetime]::TryParse($Text.Trim(), $c, [Globalization.DateTimeStyles]::AssumeLocal -bor [Globalization.DateTimeStyles]::AllowWhiteSpaces, [ref]$p)) {
            if ($Text -notmatch '\d') { break }
            return $p.ToLocalTime()
        }
    }
    throw "'$($Text.Trim())' is not a time I understand. Try ""30 minutes ago"", ""yesterday at 10pm"", ""last monday 22:30"" or ""2026-12-08 21:14""."
}

function Get-TrayExportResolution {
    <# How HWiNFO readings are exported for a window of this length; the same steps as Get-DiagnosticsPlan (Diagnostics.psm1). #>
    param([Parameter(Mandatory)][TimeSpan]$Span)
    if ($Span.TotalMinutes -le 15.01) { 'every sample' } elseif ($Span.TotalHours -le 1.001) { 'HWiNFO readings per 10 seconds' }
    elseif ($Span.TotalHours -le 6.001) { 'HWiNFO readings per minute' } else { 'HWiNFO readings per 5 minutes' }
}

function Test-TrayExportRequest {
    <# The validated export request (ordered: start, end as UTC ISO 8601; label; privacy; id: 32 hex digits naming its outcome), or throws. #>
    param([Parameter(Mandatory)]$Request, [datetime]$Now = [DateTime]::UtcNow)
    $h = @{}
    if ($Request -is [Collections.IDictionary]) { foreach ($k in $Request.Keys) { $h["$k"] = $Request[$k] } } else { foreach ($p in $Request.PSObject.Properties) { $h[$p.Name] = $p.Value } }
    $time = { param($k)
        $v = $h[$k]
        if ($v -is [datetime]) { return $v.ToUniversalTime() }
        $d = [datetime]::MinValue
        if (-not [datetime]::TryParseExact("$v", 'yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$d)) { throw "The $k of the window is not a time." }
        $d }
    $s = & $time 'start'; $e = & $time 'end'
    $now = $Now.ToUniversalTime()
    if ($e -le $s) { throw 'The end of the window must be after its start.' }
    if ($e -gt $now.AddMinutes(1)) { throw 'The end of the window is in the future.' }
    if (($e - $s).TotalHours -gt 24) { throw "That is $([math]::Round(($e - $s).TotalHours, 1)) hours: export at most 24 hours at a time." }
    if ($s -lt $now.AddDays(-400)) { throw 'That is more than 400 days ago.' }
    $label = "$($h['label'])"
    if ($label -notin 'last-30-min', 'crash', 'custom') { throw 'Unknown kind of export.' }
    $privacy = "$($h['privacy'])"
    if ($privacy -cnotin 'shareable', 'full') { throw 'Choose shareable or full.' }
    $id = "$($h['id'])"
    if ($id -cnotmatch '^[0-9a-f]{32}$') { throw 'The request has no valid id.' }
    [ordered]@{ start = $s.ToString('yyyy-MM-ddTHH:mm:ssZ'); end = $e.ToString('yyyy-MM-ddTHH:mm:ssZ'); label = $label; privacy = $privacy; id = $id }
}
function ConvertTo-TrayExportRequest {
    param([Parameter(Mandatory)]$Request)
    $v = Test-TrayExportRequest -Request $Request
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($v | ConvertTo-Json -Compress)))
}
function ConvertFrom-TrayExportRequest {
    param([Parameter(Mandatory)][string]$Encoded)
    if ($Encoded.Length -gt 1024 -or $Encoded -notmatch '^[A-Za-z0-9+/]+={0,2}$') { throw 'Malformed export request.' }
    try { $j = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Encoded)) | ConvertFrom-Json } catch { throw 'Malformed export request.' }
    if ($null -eq $j -or $j -is [array] -or $j.GetType().Name -ne 'PSCustomObject') { throw 'Malformed export request.' }
    # ConvertFrom-Json turns an ISO time into a [datetime] in 7: back to the text Test-TrayExportRequest checks.
    foreach ($k in 'start', 'end') { if ($j.PSObject.Properties[$k] -and $j.$k -is [datetime]) { $j.$k = $j.$k.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } }
    Test-TrayExportRequest -Request $j
}

function Read-TrayExportOutcome {
    <#
    The outcome of the export with request id -Id: diagnostics\tray\<id>.json under -DataRoot, which only the tray's
    account (and administrators) can read. $null when there is none (cancelled, or the window says why).
    #>
    param([Parameter(Mandatory)][string]$DataRoot, [Parameter(Mandatory)][string]$Id)
    if ($Id -cnotmatch '^[0-9a-f]{32}$') { return $null }
    $f = Join-Path $DataRoot "diagnostics\tray\$Id.json"
    try {
        if (-not [IO.File]::Exists($f) -or (New-Object IO.FileInfo $f).Length -gt 64KB) { return $null }
        [IO.File]::ReadAllText($f) | ConvertFrom-Json
    } catch { $null }
}

function Copy-TrayExport {
    <#
    Copies a finished export from the protected store (-Source, readable by this account only through its own ACL)
    to -Destination (the user's exports folder), as this user, not elevated: to a new temporary file, checked against
    -Sha256, then renamed to a name not taken yet. Returns the new path; throws (and keeps nothing) otherwise.
    #>
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination, [Parameter(Mandatory)][string]$Sha256, [string]$DataRoot)
    $src = [IO.Path]::GetFullPath($Source)
    if ($DataRoot -and [IO.Path]::GetDirectoryName($src) -ne [IO.Path]::GetFullPath((Join-Path $DataRoot 'diagnostics\exports'))) { throw 'The export is not in the diagnostics folder.' }
    if ([IO.Path]::GetExtension($src) -ne '.zip' -or $Sha256 -cnotmatch '^[0-9a-f]{64}$') { throw 'Not an export.' }
    [void][IO.Directory]::CreateDirectory($Destination)
    $size = (New-Object IO.FileInfo $src).Length
    if ((New-Object IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetFullPath($Destination)))).AvailableFreeSpace -lt $size + 100MB) { throw "Not enough free space for the export ($([math]::Round($size / 1MB)) MB) in $Destination." }
    $tmp = Join-Path $Destination ('.' + [guid]::NewGuid().ToString('N') + '.partial')
    try {
        $in = [IO.File]::OpenRead($src)
        try { $out = New-Object IO.FileStream($tmp, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write); try { $in.CopyTo($out) } finally { $out.Dispose() } } finally { $in.Dispose() }
        $got = (Get-FileHash -LiteralPath $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($got -ne $Sha256) { throw 'The copy does not match the export (SHA-256).' }
        $name = [IO.Path]::GetFileNameWithoutExtension($src)
        $dest = Join-Path $Destination "$name.zip"; $i = 2
        while ([IO.File]::Exists($dest)) { $dest = Join-Path $Destination "$name-$i.zip"; $i++ }
        [IO.File]::Move($tmp, $dest)
        $dest
    } finally {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
}

function Get-TrayCrashEvent {
    <#
    The crash events of the last -Hours (24) from this PC's Windows logs, newest first, at most -Max: GPU driver
    faults and timeouts, WHEA hardware errors, unexpected restarts, application crashes and hangs. The same
    sources as the dashboard's red markers; read directly from Windows, so the tray needs no credentials.
    -Events: event records to classify instead of reading the logs (tests).
    #>
    param([int]$Hours = 24, [int]$Max = 15, [datetime]$Now = (Get-Date), $Events)
    if ($null -eq $Events) {
        $since = $Now.AddHours(-$Hours)
        $Events = @(
            foreach ($f in @(
                    @{ LogName = 'System'; ProviderName = 'nvlddmkm', 'amdkmdag', 'Display', 'Microsoft-Windows-WHEA-Logger'; Level = 1, 2, 3; StartTime = $since }
                    @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; StartTime = $since }
                    @{ LogName = 'System'; ProviderName = 'EventLog'; Id = 6008; StartTime = $since }
                    @{ LogName = 'Application'; ProviderName = 'Application Error', 'Application Hang'; Id = 1000, 1002; StartTime = $since })) {
                try { Get-WinEvent -FilterHashtable $f -MaxEvents 200 -ErrorAction Stop } catch { Write-Verbose "No events for $($f.ProviderName): $_" }
            })
    }
    $out = foreach ($e in @($Events)) {
        $p = "$($e.ProviderName)"; $id = [int]$e.Id
        $what = switch -Regex ($p) {
            '^(nvlddmkm|amdkmdag|Display)$' { if ($id -in 4101, 153, 14, 13) { 'GPU driver timeout or reset' } else { 'GPU driver error' } }
            'WHEA' { if ([int]$e.Level -le 2) { 'Hardware error (WHEA)' } else { 'Corrected hardware error (WHEA)' } }
            'Kernel-Power' { 'Restarted without shutting down' }
            '^EventLog$' { 'Unexpected shutdown' }
            '^Application Hang$' { 'Application stopped responding' }
            default { 'Application crashed' }
        }
        $detail = "$p $id"
        if ($p -like 'Application*') {
            $prop = $null; try { $prop = @($e.Properties)[0].Value } catch { Write-Verbose "$_" }
            if ("$prop" -match '^[A-Za-z0-9 _.()+\-]{1,64}$') { $detail = "$prop" }
        }
        [pscustomobject]@{ Time = [datetime]$e.TimeCreated; What = $what; Detail = $detail }
    }
    @($out | Sort-Object Time -Descending | Select-Object -First $Max)
}

function Get-TrayAccount {
    <#
    The account an elevated tray action works for (whose profile gets the benchmark, who may read the export), as a
    SID: the one recorded at install, or with the tray for every user (-TrayAllUsers) the account whose tray asked.
    Whichever account approved the UAC prompt, the caller keeps the result out of every profile: in Get-TrayUserStore.
    #>
    param($Settings, [string]$Requester)
    if ($Settings -and $Settings.PSObject.Properties['trayAllUsers'] -and $Settings.trayAllUsers) {
        if ($Requester -notmatch $script:PersonSid) { throw 'The tray for every user must say which account asked (a person''s account SID): upgrade the tray.' }
        return $Requester
    }
    $recorded = if ($Settings -and $Settings.PSObject.Properties['trayUser']) { "$($Settings.trayUser)" } else { '' }
    if (-not $recorded) { throw 'The install records no tray user.' }
    $recorded
}

# The SID of a person's account: of this PC or a domain, or of Microsoft Entra ID.
$script:PersonSid = '^S-1-(5-21|12-1)-\d+(-\d+)+\z'

function Get-TrayUserStore {
    <#
    Where everything that runs with administrator rights keeps an account's benchmark sessions and their outcome:
    <data root>\users\<SID>, which only administrators can change and that account can read. Never the account's
    profile, also not when that account approved the prompt itself: its programs run without elevation, and could
    change the files there or put a junction in the way.
    #>
    param([Parameter(Mandatory)][string]$DataRoot, [Parameter(Mandatory)][ValidateScript({ $_ -match $script:PersonSid })][string]$Sid)
    Join-Path (Join-Path $DataRoot 'users') $Sid
}

function New-TrayStoreSecurity {
    <# The permissions of an account's store and of what is in it: administrators change it, the account reads it. #>
    param([Parameter(Mandatory)][ValidateScript({ $_ -match $script:PersonSid })][string]$Sid, [switch]$Directory)
    $sec = New-AdminOnlySecurity -Directory:$Directory
    $inherit = if ($Directory) { [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit' } else { [Security.AccessControl.InheritanceFlags]::None }
    $sec.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $Sid), 'ReadAndExecute', $inherit, 'None', 'Allow')))
    $sec
}

function Initialize-TrayUserStore {
    <# Creates the store of Get-TrayUserStore (elevated), checks it and returns its path. #>
    param([Parameter(Mandatory)][string]$DataRoot, [Parameter(Mandatory)][ValidateScript({ $_ -match $script:PersonSid })][string]$Sid)
    $users = Join-Path $DataRoot 'users'
    $dir = Get-TrayUserStore -DataRoot $DataRoot -Sid $Sid
    # Before anything is created: a link on the way would send it somewhere else.
    $link = Find-ReparsePointInPath -Path $dir
    if ($link) { throw "$link is a link or junction." }
    if (-not [IO.Directory]::Exists($users)) { New-DirectoryWithSecurity $users (New-AdminOnlySecurity -Directory) }
    if (-not [IO.Directory]::Exists($dir)) { New-DirectoryWithSecurity $dir (New-TrayStoreSecurity -Sid $Sid -Directory) }
    $link = Find-ReparsePointInPath -Path $dir
    if ($link) { throw "$link is a link or junction." }
    $bad = @(Find-ServiceTrustProblem -Path $dir -Ancestors)
    if ($bad.Count) { throw "$($bad[0].Path) can be changed by non-administrators ($($bad[0].Problem))." }
    $dir
}

Export-ModuleMember -Function Get-TrayFrameFact, Get-TrayGpuShare, Update-TrayFrameState, Test-TrayGameName, Resolve-TrayBenchmarkGame, Get-TrayPendingSetup, Get-TrayUpdateState, Get-TrayAccount, Get-TrayUserStore, New-TrayStoreSecurity, Initialize-TrayUserStore, Read-TrayCollectionState, Read-TrayStatusFile, Get-TraySeries, Get-TrayHealth, Get-TraySensorGap, Test-TrayUrl, Read-TraySettings, Compare-TrayVersion, Get-TrayReleaseUrl, Find-TrayPathProblem,
    Test-TrayBenchmarkRequest, ConvertTo-TrayBenchmarkRequest, ConvertFrom-TrayBenchmarkRequest, Test-TrayBenchmarkChoice, ConvertFrom-TrayBenchmarkChoice, Get-TrayBenchmarkSummary, Get-TrayBenchmarkState,
    ConvertFrom-TrayTime, Get-TrayExportResolution, Test-TrayExportRequest, ConvertTo-TrayExportRequest, ConvertFrom-TrayExportRequest, Get-TrayCrashEvent,
    Read-TrayExportOutcome, Copy-TrayExport
