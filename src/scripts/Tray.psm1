# Logic of the optional tray app (Start-Tray.ps1), without any user interface so it can be tested.
# The tray runs as the signed-in user, never elevated, and never reads a credential: its inputs are
# the collector status file Telegraf writes (allow-listed counters only, see New-TelegrafConfig.ps1
# -StatusFile), the public tray.json the installer writes, and the Telegraf service's state.
# Design and security decisions: docs/tray-design.md.

$script:AdminSids = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464')
# Rights that change something (Modify and FullControl also contain the read bits). 0x50000000: generic all/write.
$script:WriteMask = [int][Security.AccessControl.FileSystemRights]'CreateFiles, AppendData, WriteExtendedAttributes, WriteAttributes, Delete, DeleteSubdirectoriesAndFiles, ChangePermissions, TakeOwnership' -bor 0x50000000
$script:StateRank = @{ Healthy = 0; Paused = 0; Unsupported = 1; Unknown = 2; Degraded = 3; Stale = 4; Unavailable = 5 }

function Read-TrayStatusFile {
    <#
    The newest records of Telegraf's JSON status stream: at most -MaxBytes from the end of the file
    (and of the newest rotated file when the current one is short), opened read-only without blocking
    Telegraf's writes or rotation. A partial first or last line is skipped, not an error; records with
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
        param([string]$f)
        $fs = [IO.File]::Open($f, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try {
            $start = [math]::Max(0, $fs.Length - $readLimit)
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
    $cur = @(if ($files.Count) { try { & $read $Path } catch { $skipped++ } })
    # Too little in the current file (just rotated): the newest older file first.
    if ($rotated.Count -and @($cur | Where-Object { $_.Trim() }).Count -lt 12) { try { $lines += & $read $rotated[0].FullName } catch { $skipped++ } }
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

function Get-TrayHealth {
    <#
    Collector, HWiNFO and InfluxDB health from the status records, the service state and the
    collection interval. Never just "connected": healthy, degraded, stale, unavailable, unsupported
    or unknown, each with a short reason. Counters are compared only between two samples of the same
    output or input; a counter that went down (Telegraf restarted) gives "unknown", not "healthy".
    #>
    param([object[]]$Records = @(), [Parameter(Mandatory)][string]$ServiceState, [int]$IntervalSeconds = 10,
          [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow, [bool]$StatusFileExists = $true, $Pause)
    # Paused on purpose (Set-Collection.ps1) and still stopped: not a failure. Once the collector runs
    # again the pause is over, whatever the record says (a restart ends a pause unless it was kept).
    if ($Pause -and $Pause.Paused -and $ServiceState -ne 'Running') {
        $d = "paused since $($Pause.Since.ToLocalTime().ToString('ddd HH:mm'))$(if ($Pause.KeepAfterRestart) { ', also after a restart' })"
        $p = New-TrayState Paused $d
        return [pscustomobject]@{ Collector = $p; HWiNFO = (New-TrayState Paused 'not read while paused'); InfluxDB = (New-TrayState Paused $(if ($Pause.Scope -eq 'local') { 'stopped with the collector' } else { 'not written while paused' })); Overall = 'Paused' }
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
    elseif (-not $hw.Count) { $res.HWiNFO = New-TrayState Unsupported 'not collected by this configuration' }
    elseif ($hw.Count -lt 2) { $res.HWiNFO = New-TrayState Unknown 'waiting for a second sample' }
    else {
        $d = Get-TrayDelta $hw[-2] $hw[-1] 'metrics_gathered'; $e = Get-TrayDelta $hw[-2] $hw[-1] 'errors'
        if ($null -eq $d -or $d -lt 0) { $res.HWiNFO = New-TrayState Unknown 'collector restarted; waiting for new samples' }
        elseif ($d -eq 0) { $res.HWiNFO = New-TrayState Degraded 'no new readings: HWiNFO closed, or its shared memory stopped (HWiNFO Free: after 12 h)' }
        elseif ($e -gt 0) { $res.HWiNFO = New-TrayState Degraded "readings arriving, with plugin errors" }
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
    [pscustomobject]@{ Collector = $res.Collector; HWiNFO = $res.HWiNFO; InfluxDB = $res.InfluxDB; Overall = $worst }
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
    $s = [ordered]@{ Version = $null; DashboardUrl = $null; CaseDisplayUrl = $null; Remote = $false; StatusFile = $null; SetupDir = $null; ServiceName = 'wintelefluxana-telegraf'; IntervalSeconds = 10 }
    if ("$($j.version)" -match '^\d+\.\d+\.\d+$') { $s.Version = "$($j.version)" }
    foreach ($k in 'dashboardUrl', 'caseDisplayUrl') { if (Test-TrayUrl "$($j.$k)") { $s[$k.Substring(0, 1).ToUpper() + $k.Substring(1)] = "$($j.$k)" } }
    if ($j.PSObject.Properties['remote'] -and $j.remote -eq $true) { $s.Remote = $true }
    foreach ($k in 'statusFile', 'setupDir') { $v = "$($j.$k)"; if ($v -and [IO.Path]::IsPathRooted($v) -and $v -notmatch '^\\\\') { $s[$k.Substring(0, 1).ToUpper() + $k.Substring(1)] = $v } }
    if ("$($j.serviceName)" -match '^[A-Za-z0-9_.-]{1,80}$') { $s.ServiceName = "$($j.serviceName)" }
    $iv = 0; if ([int]::TryParse("$($j.intervalSeconds)", [ref]$iv) -and $iv -ge 1 -and $iv -le 3600) { $s.IntervalSeconds = $iv }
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
        param([string]$p, [int]$mask)
        $acl = Get-Acl -LiteralPath $p
        $o = $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($o -notin $script:AdminSids) { return "$p is owned by $($acl.Owner)" }
        foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
            if ($r.AccessControlType -ne 'Allow' -or ($r.PropagationFlags -band [Security.AccessControl.PropagationFlags]::InheritOnly)) { continue }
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
            $why = & $check $a $replace; if ($why) { return $why }
        }
        $next = Split-Path -Parent $a; if ($next -eq $a) { break }; $a = $next
    }
    $todo = New-Object System.Collections.Generic.Stack[string]; $todo.Push($full)
    while ($todo.Count) {
        $p = $todo.Pop()
        if ([IO.File]::GetAttributes($p) -band [IO.FileAttributes]::ReparsePoint) { return "$p is a link or junction" }
        $why = & $check $p $script:WriteMask; if ($why) { return $why }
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

function Get-TrayBenchmarkSummary {
    <# One line for a finished session: "completed: Name - 142 fps average (sampled), GPU 68 C max". #>
    param([Parameter(Mandatory)]$Session)
    $r = $Session.results
    $val = { param($k) if ($r -and $r.PSObject.Properties[$k] -and $null -ne $r.$k) { [double]$r.$k } else { $null } }
    $parts = @()
    $avg = & $val 'fps_avg'; $low = & $val 'fps_1pct_low'; $kind = 'exact'
    if ($null -eq $avg) { $avg = & $val 'sampled_fps_avg'; $low = & $val 'sampled_fps_1pct_low'; $kind = 'sampled' }
    if ($null -ne $avg) { $parts += "$([math]::Round($avg)) fps average$(if ($null -ne $low) { ", 1% low $([math]::Round($low))" }) ($kind)" }
    $gt = & $val 'gpu_temp_max_c'; if ($null -ne $gt) { $parts += "GPU $([math]::Round($gt)) C max" }
    $len = & $val 'session_duration_s'; if ($null -ne $len) { $parts += $(if ($len -ge 90) { "$([math]::Round($len / 60)) min" } else { "$([math]::Round($len)) s" }) }
    "$($Session.status): $($Session.name)$(if ($parts) { ' - ' + ($parts -join ', ') })"
}

function Get-TrayBenchmarkState {
    <#
    The benchmark sessions saved for this user (the CLI and the tray share them): the running one, if
    any, whether Windows restarted since it started (it was cut short: Stop-Benchmark.ps1 records it
    as interrupted), and the newest finished one. Reads at most the newest -MaxSessions records,
    each at most 2 MB; unreadable records are skipped.
    #>
    param([string]$Root = (Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks'), $BootTime, [int]$MaxSessions = 20)
    $out = [pscustomobject]@{ Running = $null; Interrupted = $false; Last = $null }
    if (-not [IO.Directory]::Exists($Root)) { return $out }
    $dirs = @([IO.Directory]::GetDirectories($Root) | Sort-Object { [IO.Path]::GetFileName($_) } -Descending | Select-Object -First $MaxSessions)
    foreach ($d in $dirs) {
        $f = Join-Path $d 'session.json'
        try {
            $fi = New-Object IO.FileInfo $f
            if (-not $fi.Exists -or $fi.Length -gt 2MB -or ($fi.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
            $s = [IO.File]::ReadAllText($f) | ConvertFrom-Json
            if (-not $s.id -or -not $s.status) { continue }
            $start = if ($s.start -is [datetime]) { $s.start.ToUniversalTime() } else { [DateTime]::Parse("$($s.start)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
        } catch { continue }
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

Export-ModuleMember -Function Read-TrayCollectionState, Read-TrayStatusFile, Get-TraySeries, Get-TrayHealth, Test-TrayUrl, Read-TraySettings, Compare-TrayVersion, Get-TrayReleaseUrl, Find-TrayPathProblem,
    Test-TrayBenchmarkRequest, ConvertTo-TrayBenchmarkRequest, ConvertFrom-TrayBenchmarkRequest, Get-TrayBenchmarkSummary, Get-TrayBenchmarkState
