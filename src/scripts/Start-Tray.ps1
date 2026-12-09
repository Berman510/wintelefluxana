<#
.SYNOPSIS
The optional wintelefluxana tray icon: collector health at a glance, links to the dashboards,
update notices, and the installer's settings (elevated, with the normal UAC prompt).

.DESCRIPTION
Runs as the signed-in user and refuses to run elevated. It reads only public files: the status
file Telegraf writes (its own counters, allow-listed) and tray.json (links and version, written by
the installer). It never reads a credential and never changes the collector: exiting the tray
stops nothing else. One copy runs per Windows session.

Every action has a way without the tray: see docs/tray.md. Design and security decisions:
docs/tray-design.md.

.EXAMPLE
.\Start-Tray.ps1          # normally started at sign-in by the scheduled task the installer creates (-Tray)
#>
[CmdletBinding()]
param([string]$SettingsPath)      # default: tray.json next to this script
$ErrorActionPreference = 'Stop'
if (-not $SettingsPath) { $SettingsPath = Join-Path $PSScriptRoot 'tray.json' }   # ($PSScriptRoot is empty in a 5.1 param default)
Add-Type -AssemblyName System.Windows.Forms, System.Drawing

$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (([Security.Principal.WindowsPrincipal]$me).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    [void][Windows.Forms.MessageBox]::Show('The wintelefluxana tray does not run as administrator. Start it normally (it starts by itself when you sign in).', 'wintelefluxana', 'OK', 'Information')
    return
}
$created = $false
$mutex = New-Object Threading.Mutex($true, 'Local\wintelefluxana-tray', [ref]$created)
if (-not $created) {
    # Another copy holds it, or one that was just ended (upgrade, sign-out) has not released it yet:
    # wait briefly. An ended copy's lock arrives as "abandoned", which is ours to take.
    $owned = $false
    try { $owned = $mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { $mutex.Dispose(); return }    # already running in this session
}

Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force
if (-not ('Wtf.TrayNative' -as [type])) {
    Add-Type -Namespace Wtf -Name TrayNative -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool DestroyIcon(IntPtr handle);
[DllImport("shell32.dll")] public static extern int SHQueryUserNotificationState(out int state);
'@
}
[Windows.Forms.Application]::EnableVisualStyles()

$script:settings = $null; $script:settingsError = $null
try { $script:settings = Read-TraySettings -Path $SettingsPath } catch { $script:settingsError = $_.Exception.Message }
$version = if ($script:settings -and $script:settings.Version) { $script:settings.Version } else { 'unknown version' }
$stateDir = Join-Path $env:LOCALAPPDATA 'wintelefluxana'
$stateFile = Join-Path $stateDir 'tray-state.json'

# ---------------------------------------------------------------- icons
# A bar-chart tile (telemetry) with a status overlay: green, amber or red dot; a grey pause badge;
# a blue "starting" arrow while there is not enough data yet. Drawn at the system's small-icon size
# (16, 20, 24 or 32 px with display scaling), dark tile so it reads on light and dark taskbars.
$script:handles = New-Object System.Collections.Generic.List[IntPtr]
$green = [Drawing.Color]::FromArgb(46, 160, 67); $amber = [Drawing.Color]::FromArgb(240, 160, 32)
$red = [Drawing.Color]::FromArgb(229, 72, 77); $grey = [Drawing.Color]::FromArgb(138, 143, 152); $blue = [Drawing.Color]::FromArgb(59, 160, 255)
function New-RoundedPath([float]$X, [float]$Y, [float]$W, [float]$H, [float]$R) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $p.AddArc($X, $Y, 2 * $R, 2 * $R, 180, 90); $p.AddArc($X + $W - 2 * $R, $Y, 2 * $R, 2 * $R, 270, 90)
    $p.AddArc($X + $W - 2 * $R, $Y + $H - 2 * $R, 2 * $R, 2 * $R, 0, 90); $p.AddArc($X, $Y + $H - 2 * $R, 2 * $R, 2 * $R, 90, 90)
    $p.CloseFigure(); $p
}
function New-StatusIcon($Overlay) {      # a colour (dot), 'pause' or 'starting'
    $s = [math]::Max(16, [Windows.Forms.SystemInformation]::SmallIconSize.Width)
    $b = New-Object Drawing.Bitmap $s, $s
    $g = [Drawing.Graphics]::FromImage($b)
    try {
        $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([Drawing.Color]::Transparent)
        $u = $s / 16.0
        $tile = New-RoundedPath (0.5 * $u) (0.5 * $u) (15 * $u) (15 * $u) (3.5 * $u)
        $br = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(255, 24, 36, 52)); $g.FillPath($br, $tile); $br.Dispose()
        $pen = New-Object Drawing.Pen ([Drawing.Color]::FromArgb(255, 70, 92, 120)), ([float]$u); $g.DrawPath($pen, $tile); $pen.Dispose(); $tile.Dispose()
        $bars = @(@(2.6, 8.6, [Drawing.Color]::FromArgb(47, 128, 237)), @(5.6, 5.8, [Drawing.Color]::FromArgb(59, 160, 255)), @(8.6, 2.8, [Drawing.Color]::FromArgb(120, 200, 255)))
        foreach ($bar in $bars) {
            $br = New-Object Drawing.SolidBrush $bar[2]
            $g.FillRectangle($br, [float]($bar[0] * $u), [float]($bar[1] * $u), [float](2.3 * $u), [float]((12.8 - $bar[1]) * $u)); $br.Dispose()
        }
        if ($Overlay) {
            $d = 6.6 * $u; $x = $s - $d; $y = $s - $d
            $ring = New-Object Drawing.SolidBrush ([Drawing.Color]::FromArgb(255, 24, 36, 52)); $g.FillEllipse($ring, [float]($x - $u), [float]($y - $u), [float]($d + 2 * $u), [float]($d + 2 * $u)); $ring.Dispose()
            switch ($Overlay) {
                'pause' {
                    $br = New-Object Drawing.SolidBrush $grey; $g.FillEllipse($br, [float]$x, [float]$y, [float]$d, [float]$d); $br.Dispose()
                    $w = New-Object Drawing.SolidBrush ([Drawing.Color]::White)
                    $g.FillRectangle($w, [float]($x + 1.8 * $u), [float]($y + 1.6 * $u), [float](1.1 * $u), [float](3.4 * $u))
                    $g.FillRectangle($w, [float]($x + 3.7 * $u), [float]($y + 1.6 * $u), [float](1.1 * $u), [float](3.4 * $u)); $w.Dispose()
                }
                'starting' {
                    $pen = New-Object Drawing.Pen $blue, ([float](1.6 * $u))
                    $g.DrawArc($pen, [float]($x + 1.1 * $u), [float]($y + 1.1 * $u), [float]($d - 2.2 * $u), [float]($d - 2.2 * $u), 300, 270); $pen.Dispose()
                    $br = New-Object Drawing.SolidBrush $blue
                    $cx = $x + $d - 1.2 * $u; $cy = $y + 2.0 * $u
                    $g.FillPolygon($br, [Drawing.PointF[]]@((New-Object Drawing.PointF ([float]($cx - 2.2 * $u)), ([float]($cy - 0.6 * $u))), (New-Object Drawing.PointF ([float]($cx + 0.9 * $u)), ([float]($cy - 2.0 * $u))), (New-Object Drawing.PointF ([float]($cx + 0.9 * $u)), ([float]($cy + 1.4 * $u))))); $br.Dispose()
                }
                default { $br = New-Object Drawing.SolidBrush $Overlay; $g.FillEllipse($br, [float]$x, [float]$y, [float]$d, [float]$d); $br.Dispose() }
            }
        }
    } finally { $g.Dispose() }
    $h = $b.GetHicon(); $b.Dispose(); $script:handles.Add($h)
    [Drawing.Icon]::FromHandle($h)
}
function New-MenuDot([Drawing.Color]$Color) {
    $b = New-Object Drawing.Bitmap 16, 16; $g = [Drawing.Graphics]::FromImage($b)
    try { $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias; $br = New-Object Drawing.SolidBrush $Color; $g.FillEllipse($br, 3, 3, 10, 10); $br.Dispose() } finally { $g.Dispose() }
    $b
}
$icons = @{
    Healthy = New-StatusIcon $green; Degraded = New-StatusIcon $amber; Stale = New-StatusIcon $red; Unavailable = New-StatusIcon $red
    Paused = New-StatusIcon 'pause'; Unknown = New-StatusIcon 'starting'; Unsupported = New-StatusIcon 'starting'
}
$dots = @{ Healthy = New-MenuDot $green; Degraded = New-MenuDot $amber; Stale = New-MenuDot $red; Unavailable = New-MenuDot $red
    Paused = New-MenuDot $grey; Unknown = New-MenuDot ([Drawing.Color]::FromArgb(140, 140, 140)); Unsupported = New-MenuDot ([Drawing.Color]::FromArgb(140, 140, 140)) }

# ---------------------------------------------------------------- menu
$menu = New-Object Windows.Forms.ContextMenuStrip
function Add-Item([string]$Text, [scriptblock]$OnClick, [switch]$Disabled, $Parent) {
    $i = New-Object Windows.Forms.ToolStripMenuItem $Text
    if ($Disabled) { $i.Enabled = $false }
    if ($OnClick) { $i.Tag = $OnClick; $i.add_Click({ param($source) try { & $source.Tag } catch { Show-Message "That did not work: $($_.Exception.Message)" 'Warning' } }) }
    if ($Parent) { [void]$Parent.DropDownItems.Add($i) } else { [void]$menu.Items.Add($i) }
    $i
}
function Add-Separator { [void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator)) }
function Show-Message([string]$Text, [string]$Icon = 'Information') { [void][Windows.Forms.MessageBox]::Show($Text, 'wintelefluxana', 'OK', $Icon) }
function Open-Link([string]$Url) {
    if (-not (Test-TrayUrl $Url)) { Show-Message "Not opening '$Url': only http and https links are opened." 'Warning'; return }
    Start-Process -FilePath ([uri]$Url).AbsoluteUri
}

$miTitle = Add-Item "wintelefluxana $version" -Disabled
$miTitle.Font = New-Object Drawing.Font($miTitle.Font, [Drawing.FontStyle]::Bold)
$miCollector = Add-Item 'Collector: checking...' -Disabled
$miHwinfo = Add-Item 'HWiNFO: checking...' -Disabled
$miInflux = Add-Item 'InfluxDB: checking...' -Disabled
Add-Separator
$miDash = Add-Item 'Open dashboard' { Open-Link $script:settings.DashboardUrl }
$miCase = Add-Item 'Open case display' { Open-Link $script:settings.CaseDisplayUrl }
Add-Separator
$miPause = Add-Item 'Pause collection...' { Invoke-CollectionAction }
Add-Separator
$miUpdate = Add-Item 'Check for updates' { if ($script:updateUrl) { Open-Link $script:updateUrl } else { Start-UpdateCheck -Manual } }
$miSettingsMenu = Add-Item 'Settings'
$miKeep = Add-Item 'Stay paused after a restart' { Save-TrayState @{ keepPausedAfterRestart = $miKeep.Checked } } -Parent $miSettingsMenu
$miKeep.CheckOnClick = $true
$null = Add-Item 'Change the installation (administrator)...' { Open-Settings } -Parent $miSettingsMenu
Add-Separator
$null = Add-Item 'Exit' { Stop-Tray }
$miDash.Enabled = [bool]($script:settings -and $script:settings.DashboardUrl)
if (-not $miDash.Enabled) { $miDash.Text = 'Open dashboard (no address configured)' }
$miCase.Visible = [bool]($script:settings -and $script:settings.CaseDisplayUrl)

$notify = New-Object Windows.Forms.NotifyIcon
$notify.Icon = $icons.Unknown
$notify.Text = 'wintelefluxana: checking'
function Set-NotifyText([string]$Text) {
    # Windows shows up to 127 characters; .NET Framework's setter refuses more than 63, so a longer
    # tooltip is set on its field and the icon refreshed (falls back to 63 if that ever changes).
    if ($Text.Length -gt 127) { $Text = $Text.Substring(0, 127) }
    if ($Text.Length -le 63) { $notify.Text = $Text; return }
    try {
        $t = [Windows.Forms.NotifyIcon]
        $t.GetField('text', [Reflection.BindingFlags]'NonPublic, Instance').SetValue($notify, $Text)
        if ($notify.Visible) { [void]$t.GetMethod('UpdateIcon', [Reflection.BindingFlags]'NonPublic, Instance').Invoke($notify, @($true)) }
    } catch { $notify.Text = $Text.Substring(0, 63) }
}
$notify.ContextMenuStrip = $menu
$notify.add_DoubleClick({ try { if ($script:settings.DashboardUrl) { Open-Link $script:settings.DashboardUrl } } catch { Write-Verbose "$_" } })
$notify.Visible = $true

# ---------------------------------------------------------------- quiet while a game or presentation runs
function Test-Quiet {
    # SHQueryUserNotificationState: 2 busy (full screen), 3 Direct3D full screen, 4 presentation, 6 quiet time.
    $s = 0
    try { if ([Wtf.TrayNative]::SHQueryUserNotificationState([ref]$s) -eq 0) { return $s -in 2, 3, 4, 6 } } catch { Write-Verbose "$_" }
    $false
}

# ---------------------------------------------------------------- health
$script:busy = $false; $script:lastOverall = $null
function Update-Health {
    if ($script:busy) { return }                     # never overlapping
    $script:busy = $true
    try {
        if (-not $script:settings) {
            $miCollector.Text = "Settings unreadable: $($script:settingsError)"; $miHwinfo.Text = 'HWiNFO: unknown'; $miInflux.Text = 'InfluxDB: unknown'
            $notify.Icon = $icons.Unknown; $notify.Text = 'wintelefluxana: settings unreadable'; return
        }
        $svc = Get-Service -Name $script:settings.ServiceName -ErrorAction SilentlyContinue
        $svcState = if ($svc) { "$($svc.Status)" } else { 'Missing' }
        $st = if ($script:settings.StatusFile) { Read-TrayStatusFile -Path $script:settings.StatusFile -MaxBytes 20000 } else { @{ Records = @(); Exists = $false } }
        $pause = if ($script:settings.StatusFile) { Read-TrayCollectionState -Path (Join-Path (Split-Path -Parent $script:settings.StatusFile) 'collection.json') } else { $null }
        $h = Get-TrayHealth -Records $st.Records -ServiceState $svcState -IntervalSeconds $script:settings.IntervalSeconds -StatusFileExists $st.Exists -Pause $pause
        $script:paused = $h.Overall -eq 'Paused'
        if (-not $script:collectionProc) {
            $miPause.Text = if ($script:paused) { 'Resume collection...' } else { 'Pause collection...' }
            $miPause.Enabled = $svcState -ne 'Missing'
        }
        foreach ($p in @(@($miCollector, 'Collector', $h.Collector), @($miHwinfo, 'HWiNFO', $h.HWiNFO), @($miInflux, 'InfluxDB', $h.InfluxDB))) {
            $t = "$($p[1]): $($p[2].State.ToLower()) - $($p[2].Detail)"
            $p[0].Text = if ($t.Length -gt 110) { $t.Substring(0, 107) + '...' } else { $t }
            $p[0].Image = $dots[$p[2].State]
        }
        $notify.Icon = $icons[$h.Overall]
        if ($script:paused) { Set-NotifyText "wintelefluxana`n$($h.Collector.Detail)" }
        else {
            $line = { param($n, $x) $l = "${n}: $($x.State.ToLower())"; if ($x.State -ne 'Healthy') { $l += " - $($x.Detail)" }; if ($l.Length -gt 36) { $l.Substring(0, 35) + '...' } else { $l } }
            Set-NotifyText ("wintelefluxana`n" + ((& $line 'Collector' $h.Collector), (& $line 'HWiNFO' $h.HWiNFO), (& $line 'InfluxDB' $h.InfluxDB) -join "`n"))
        }
        $bad = 'Degraded', 'Stale', 'Unavailable'
        if ($script:lastOverall -eq 'Healthy' -and $h.Overall -in $bad -and -not (Test-Quiet)) {
            $worst = @($h.Collector, $h.HWiNFO, $h.InfluxDB) | Where-Object { $_.State -eq $h.Overall } | Select-Object -First 1
            $notify.ShowBalloonTip(8000, 'wintelefluxana', "Collection needs attention: $($worst.Detail)", 'Warning')
        }
        $script:lastOverall = $h.Overall
    } catch {
        $miCollector.Text = "Status could not be read: $($_.Exception.Message)"; $notify.Icon = $icons.Unknown
    } finally { $script:busy = $false }
}

# ---------------------------------------------------------------- update check (background, bounded, cached)
$script:update = $null; $script:updateUrl = $null
function Read-TrayState { try { if (Test-Path -LiteralPath $stateFile) { return Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json } } catch { Write-Verbose "$_" }; $null }
function Save-TrayState([hashtable]$Values) {
    # Merges into the per-user state (update check result, tray preferences).
    try {
        [void][IO.Directory]::CreateDirectory($stateDir)
        $s = [ordered]@{}
        $old = Read-TrayState
        if ($old) { foreach ($p in $old.PSObject.Properties) { $s[$p.Name] = $p.Value } }
        foreach ($k in $Values.Keys) { $s[$k] = $Values[$k] }
        $s | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding UTF8
    } catch { Write-Verbose "$_" }
}
function Set-UpdateResult([string]$Latest, [switch]$Manual) {
    $cmp = if ($script:settings) { Compare-TrayVersion -Current $script:settings.Version -Latest $Latest } else { $null }
    if ($cmp -eq 1) {
        $v = $Latest.TrimStart('v')
        $script:updateUrl = Get-TrayReleaseUrl $v
        $miUpdate.Text = "Update available: $v (open the release page)"
        if (-not (Test-Quiet)) { $notify.ShowBalloonTip(8000, 'wintelefluxana', "Version $v is available. Updating needs administrator rights: see the release page.", 'Info') }
    } elseif ($Manual) {
        if ($null -eq $cmp) { Show-Message "Could not compare versions (installed: $version, latest: $Latest)." 'Warning' }
        else { Show-Message "You have the latest version ($version)." }
    }
}
function Start-UpdateCheck([switch]$Manual) {
    if ($script:update) { return }
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $r = Invoke-RestMethod -Uri 'https://api.github.com/repos/Berman510/wintelefluxana/releases/latest' -TimeoutSec 15 -UseBasicParsing `
            -Headers @{ 'User-Agent' = 'wintelefluxana-tray'; Accept = 'application/vnd.github+json' }
        "$($r.tag_name)"
    })
    $script:update = @{ PS = $ps; Handle = $ps.BeginInvoke(); Manual = [bool]$Manual; Started = [DateTime]::UtcNow }
}
function Complete-UpdateCheck {
    $u = $script:update; if (-not $u) { return }
    if (-not $u.Handle.IsCompleted) {
        if (([DateTime]::UtcNow - $u.Started).TotalSeconds -lt 30) { return }
        try { $u.PS.Stop() } catch { Write-Verbose "$_" }
        $u.PS.Dispose(); $script:update = $null
        if ($u.Manual) { Show-Message 'Could not check for updates (no answer from GitHub within 30 seconds).' 'Warning' }
        return
    }
    $script:update = $null
    try {
        $out = @($u.PS.EndInvoke($u.Handle)); $latest = "$($out | Select-Object -Last 1)"
        if ($u.PS.HadErrors -or $latest -notmatch '^v?\d+\.\d+\.\d+$') { throw "unexpected answer$(if ($u.PS.Streams.Error.Count) { ": $($u.PS.Streams.Error[0])" })" }
        Save-TrayState @{ lastCheckUtc = [DateTime]::UtcNow.ToString('o'); latest = $latest }
        Set-UpdateResult $latest -Manual:$u.Manual
    } catch {
        if ($u.Manual) { Show-Message "Could not check for updates: $($_.Exception.Message)" 'Warning' }
    } finally { $u.PS.Dispose() }
}
function Test-UpdateDue {
    $s = Read-TrayState
    if (-not $s -or -not $s.lastCheckUtc) { return $true }
    try { ([DateTime]::UtcNow - [DateTime]::Parse("$($s.lastCheckUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()).TotalHours -ge 24 } catch { $true }
}

# ---------------------------------------------------------------- settings: the installed installer, elevated
function Open-Settings {
    $setup = if ($script:settings) { $script:settings.SetupDir } else { $null }
    $why = if (-not $setup) { 'no installer folder is recorded' } else {
        [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::WaitCursor
        try { Find-TrayPathProblem -Path $setup } finally { [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::Default }
    }
    $installer = if ($setup) { Join-Path $setup 'install.ps1' } else { $null }
    if (-not $why -and -not (Test-Path -LiteralPath $installer)) { $why = "$installer is missing" }
    if ($why) {
        Show-Message ("Settings cannot be opened from here: $why.`n`nTo change settings, open PowerShell as administrator and run install.ps1 again " +
            "(for example .\install.ps1 -Interactive) from the folder you installed from. See docs/tray.md.") 'Warning'
        return
    }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    try {
        Start-Process -FilePath $winPs -Verb RunAs -WorkingDirectory $setup -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', "`"$installer`"", '-Interactive')
    } catch [ComponentModel.Win32Exception] { Write-Verbose 'UAC prompt cancelled' }
}

# ---------------------------------------------------------------- pause / resume: Set-Collection.ps1, elevated
$script:collectionProc = $null; $script:paused = $false
function Invoke-CollectionAction {
    if ($script:collectionProc) { return }
    $action = if ($script:paused) { 'Resume' } else { 'Pause' }
    $collectionScript = Join-Path $PSScriptRoot 'Set-Collection.ps1'
    # Only a script that only administrators can change is started elevated (as for Settings).
    $why = Find-TrayPathProblem -Path $PSScriptRoot
    if (-not $why -and -not (Test-Path -LiteralPath $collectionScript)) { $why = "$collectionScript is missing" }
    if ($why) { Show-Message "Collection cannot be paused or resumed from here: $why. See docs/tray.md." 'Warning'; return }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$collectionScript`"", '-Action', $action)
    if ($action -eq 'Pause' -and $miKeep.Checked) { $argList += '-KeepAfterRestart' }
    try { $p = Start-Process -FilePath $winPs -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru }
    catch [ComponentModel.Win32Exception] { return }          # UAC prompt cancelled
    $script:collectionProc = @{ Process = $p; Action = $action; Started = [DateTime]::UtcNow }
    $miPause.Text = if ($action -eq 'Pause') { 'Pausing...' } else { 'Resuming...' }; $miPause.Enabled = $false
}
function Complete-CollectionAction {
    $c = $script:collectionProc; if (-not $c) { return }
    if (-not $c.Process.HasExited -and ([DateTime]::UtcNow - $c.Started).TotalMinutes -lt 3) { return }
    $script:collectionProc = $null
    $code = $null; try { $code = $c.Process.ExitCode } catch { Write-Verbose "$_" }
    if ($c.Process.HasExited -and $code) { Show-Message "$($c.Action) did not complete (exit code $code). Run scripts\Set-Collection.ps1 -Action $($c.Action) from an elevated PowerShell to see why." 'Warning' }
    Update-Health
}

# ---------------------------------------------------------------- loop
$script:ticks = 0
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 15000
$timer.add_Tick({
    try {
        Update-Health
        Complete-UpdateCheck
        $script:ticks++
        # First automatic check about 2 minutes after start, then daily; never while a game runs.
        if ($script:ticks -ge 8 -and ($script:ticks % 40) -eq 8 -and -not $script:update -and -not (Test-Quiet) -and (Test-UpdateDue)) { Start-UpdateCheck }
    } catch { Write-Verbose "$_" }
})
function Stop-Tray {
    $timer.Stop(); $timer.Dispose(); if ($fast) { $fast.Stop(); $fast.Dispose() }
    if ($script:update) { try { $script:update.PS.Stop(); $script:update.PS.Dispose() } catch { Write-Verbose "$_" } }
    $notify.Visible = $false; $notify.Dispose(); $menu.Dispose()
    foreach ($i in $icons.Values) { $i.Dispose() }; foreach ($b in $dots.Values) { $b.Dispose() }
    foreach ($h in $script:handles) { [void][Wtf.TrayNative]::DestroyIcon($h) }
    [Windows.Forms.Application]::ExitThread()
}
$s0 = Read-TrayState
if ($s0 -and $s0.latest) { Set-UpdateResult "$($s0.latest)" }      # remembered result: no request needed
$miKeep.Checked = [bool]($s0 -and $s0.keepPausedAfterRestart)
# A pause or resume ends within seconds: check for it twice a second, not only every 15 s.
$fast = New-Object Windows.Forms.Timer
$fast.Interval = 500
$fast.add_Tick({ try { Complete-CollectionAction } catch { Write-Verbose "$_" } })
$fast.Start()
Update-Health
$timer.Start()
try { [Windows.Forms.Application]::Run() }
finally { try { $mutex.ReleaseMutex() } catch { Write-Verbose "$_" }; $mutex.Dispose() }
