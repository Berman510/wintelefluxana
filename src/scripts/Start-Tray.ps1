<#
.SYNOPSIS
The optional wintelefluxana tray icon: collector health at a glance, links to the dashboards,
pause/resume, benchmark sessions and diagnostics exports (elevated, through UAC),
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
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
[DllImport("shell32.dll")] public static extern int SHQueryUserNotificationState(out int state);
'@
}
[Windows.Forms.Application]::EnableVisualStyles()

$script:settings = $null; $script:settingsError = $null; $script:settingsWritten = $null
function Update-TraySetting {
    # Read again only when the file was written: a hardware scan changes the kinds of readings this PC does not give.
    try {
        $written = [IO.File]::GetLastWriteTimeUtc($SettingsPath)
        if ($script:settings -and $written -eq $script:settingsWritten) { return }
        $script:settings = Read-TraySettings -Path $SettingsPath
        $script:settingsWritten = $written; $script:settingsError = $null
    } catch { if (-not $script:settings) { $script:settingsError = $_.Exception.Message } }
}
Update-TraySetting
$version = if ($script:settings -and $script:settings.Version) { $script:settings.Version } else { 'unknown version' }
$stateDir = Join-Path $env:LOCALAPPDATA 'wintelefluxana'
$script:mySid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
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
$miGap = Add-Item 'Not measured' { if ($script:gap) { Show-Message $script:gap.Detail } }      # 2.0 collector: kinds of readings this PC gives none of
$miGap.Visible = $false
$miFinish = Add-Item 'Finish the update...' { Open-PackageSetup }      # shown when the installed package is newer than the collector
$miFinish.Visible = $false
Add-Separator
$miDash = Add-Item 'Open dashboard' { Open-Link $script:settings.DashboardUrl }
$miCase = Add-Item 'Open case display' { Open-Link $script:settings.CaseDisplayUrl }
Add-Separator
$miPause = Add-Item 'Pause collection...' { Invoke-CollectionAction }
$miBench = Add-Item 'Start benchmark...' { Invoke-BenchmarkMenu }
$miBenchCancel = Add-Item 'Cancel benchmark (kept, marked aborted)...' { Invoke-BenchmarkAction -Action Stop -Status aborted }
$miBenchCancel.Visible = $false
$miExport = Add-Item 'Export diagnostics'
$null = Add-Item 'Last 30 minutes...' -Parent $miExport { Invoke-ExportAction -From '30 minutes ago' -To 'now' -Label 'last-30-min' -Title 'Export the last 30 minutes' }
$miCrash = Add-Item 'Around a crash' -Parent $miExport
$null = Add-Item '(reading the event log)' -Disabled -Parent $miCrash
$miCrash.add_DropDownOpening({ try { Update-CrashMenu } catch { Write-Verbose "$_" } })
$null = Add-Item 'Custom range...' -Parent $miExport { Invoke-ExportAction -From '1 hour ago' -To 'now' -Label 'custom' -Title 'Export diagnostics' }
[void]$miExport.DropDownItems.Add((New-Object Windows.Forms.ToolStripSeparator))
$null = Add-Item 'Open exports folder' -Parent $miExport { Open-ExportFolder }
Add-Separator
$miUpdate = Add-Item 'Check for updates' { if ($script:updateUrl) { Open-Link $script:updateUrl } else { Start-UpdateCheck -Manual } }
$null = Add-Item 'Settings...' { Open-Settings }      # the installer's settings window (administrator)
$null = Add-Item 'Rescan hardware...' { Update-Hardware }      # find the hardware again, rebuild this PC's dashboards (rescan-hardware.ps1)
Add-Separator
$null = Add-Item 'Exit' { Stop-Tray }
$miDash.Enabled = [bool]($script:settings -and $script:settings.DashboardUrl)
if (-not $miDash.Enabled) { $miDash.Text = $(if ($script:settings -and $script:settings.Remote) { 'Dashboard: open it in your Grafana' } else { 'Open dashboard (no address configured)' }) }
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
# Once a minute, in the background: does HWiNFO record the game in front under its own name (Update-TrayFrameState)?
$script:frame = $null; $script:frameShell = $null; $script:frameJob = $null; $script:frameSaid = $null
function Start-FrameCheck {
    if ($script:frameJob -or ($script:settings -and $script:settings.SensorSource -eq 'lhm')) { return }      # no HWiNFO: no frame rates to misname
    $id = [uint32]0; [void][Wtf.TrayNative]::GetWindowThreadProcessId([Wtf.TrayNative]::GetForegroundWindow(), [ref]$id)
    if (-not $script:frameShell) { $script:frameShell = [powershell]::Create() }      # one for all checks: the reader is compiled once
    $script:frameShell.Commands.Clear(); $script:frameShell.Streams.Error.Clear()
    [void]$script:frameShell.AddScript({ param($dir, $id)
        if (-not (Get-Module Tray)) { Import-Module (Join-Path $dir 'HWiNFO.psm1'), (Join-Path $dir 'Tray.psm1') }
        Get-TrayFrameFact -ForegroundPid $id }).AddArgument($PSScriptRoot).AddArgument([int]$id)
    $script:frameJob = $script:frameShell.BeginInvoke()
}
function Complete-FrameCheck {
    if (-not $script:frameJob -or -not $script:frameJob.IsCompleted) { return }
    $fact = try { @($script:frameShell.EndInvoke($script:frameJob)) | Select-Object -Last 1 } catch { Write-Verbose "$_"; $null }      # HWiNFO not running, no counters: nothing known
    $script:frameJob = $null
    $running = -not ($script:frame -and $script:frame.Pid) -or [bool](Get-Process -Id $script:frame.Pid -ErrorAction SilentlyContinue | Where-Object ProcessName -eq $script:frame.Game)
    $script:frame = Update-TrayFrameState -State $script:frame -Fact $fact -Running $running
}
$script:busy = $false; $script:lastOverall = $null; $script:gap = $null
function Update-Health {
    if ($script:busy) { return }                     # never overlapping
    $script:busy = $true
    try {
        Update-TraySetting
        if (-not $script:settings) {
            $miCollector.Text = "Settings unreadable: $($script:settingsError)"; $miHwinfo.Text = 'HWiNFO: unknown'; $miInflux.Text = 'InfluxDB: unknown'
            $notify.Icon = $icons.Unknown; $notify.Text = 'wintelefluxana: settings unreadable'; return
        }
        $svc = Get-Service -Name $script:settings.ServiceName -ErrorAction SilentlyContinue
        $svcState = if ($svc) { "$($svc.Status)" } else { 'Missing' }
        # About 3.5 KB for each interval. The 2.0 rules look back over ten intervals or 45 s, the 1.x ones over two intervals.
        $most = if ($script:settings.SensorSource) { 65536 } else { 20000 }
        $st = if ($script:settings.StatusFile) { Read-TrayStatusFile -Path $script:settings.StatusFile -MaxBytes $most } else { @{ Records = @(); Exists = $false } }
        $pause = if ($script:settings.StatusFile) { Read-TrayCollectionState -Path (Join-Path (Split-Path -Parent $script:settings.StatusFile) 'collection.json') } else { $null }
        $h = Get-TrayHealth -Records $st.Records -ServiceState $svcState -IntervalSeconds $script:settings.IntervalSeconds -StatusFileExists $st.Exists -Pause $pause -FrameProblem $(if ($script:frame) { $script:frame.Problem } else { '' }) -SensorSource $script:settings.SensorSource
        $script:gap = if ($script:settings.MissingReadings.Count) { Get-TraySensorGap -Settings $script:settings }
        $miGap.Visible = [bool]$script:gap; if ($script:gap) { $miGap.Text = "$($script:gap.Text)..." }
        $script:paused = $h.Overall -eq 'Paused'
        if (-not $script:collectionProc) {
            $miPause.Text = if ($script:paused) { 'Resume collection...' } else { 'Pause collection...' }
            $miPause.Enabled = $svcState -ne 'Missing'
        }
        foreach ($p in @(@($miCollector, 'Collector', $h.Collector), @($miHwinfo, $h.SensorName, $h.HWiNFO), @($miInflux, 'InfluxDB', $h.InfluxDB))) {
            $t = "$($p[1]): $($p[2].State.ToLower()) - $($p[2].Detail)"
            $p[0].Text = if ($t.Length -gt 110) { $t.Substring(0, 107) + '...' } else { $t }
            $p[0].Image = $dots[$p[2].State]
        }
        $notify.Icon = $icons[$h.Overall]
        if ($script:paused) { Set-NotifyText "wintelefluxana`n$($h.Collector.Detail)" }
        else {
            $line = { param($n, $x) $l = "${n}: $($x.State.ToLower())"; if ($x.State -ne 'Healthy') { $l += " - $($x.Detail)" }; if ($l.Length -gt 36) { $l.Substring(0, 35) + '...' } else { $l } }
            $head = if ($script:bench -and $script:bench.Running -and -not $script:bench.Interrupted) { "wintelefluxana: benchmark running" } else { 'wintelefluxana' }
            Set-NotifyText ("$head`n" + ((& $line 'Collector' $h.Collector), (& $line $h.SensorName $h.HWiNFO), (& $line 'InfluxDB' $h.InfluxDB) -join "`n"))
        }
        $bad = 'Degraded', 'Stale', 'Unavailable'
        $frame = if ($script:frame -and $script:frame.Problem) { $script:frame } else { $null }
        if ($frame) {
            # Found while a game fills the screen, so said when it no longer does; once for each start of the game.
            if ($script:frameSaid -ne $frame.Pid -and -not (Test-Quiet)) {
                $script:frameSaid = $frame.Pid
                $notify.ShowBalloonTip(10000, 'wintelefluxana', "HWiNFO records the frames of $($frame.Game) as $($frame.Label), so the Gaming panels do not show them. Restart HWiNFO to fix it.", 'Warning')
            }
        } elseif ($script:lastOverall -eq 'Healthy' -and $h.Overall -in $bad -and -not (Test-Quiet)) {
            $worst = @($h.Collector, $h.HWiNFO, $h.InfluxDB) | Where-Object { $_.State -eq $h.Overall } | Select-Object -First 1
            $notify.ShowBalloonTip(8000, 'wintelefluxana', "Collection needs attention: $($worst.Detail)", 'Warning')
        }
        $script:lastOverall = $h.Overall
    } catch {
        $miCollector.Text = "Status could not be read: $($_.Exception.Message)"; $notify.Icon = $icons.Unknown
    } finally { $script:busy = $false }
}

# ---------------------------------------------------------------- update check (background, bounded, cached)
$script:update = $null; $script:updateUrl = $null; $script:recheck = $false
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
function Set-UpdateResult([string]$Latest, [switch]$Manual, [switch]$Remembered) {
    # -Remembered: the answer of an earlier check, up to a day old. A newer release may be out by now, so an update in it
    # only changes the menu and is asked for again soon; the balloon waits for that answer.
    $script:recheck = $false
    $state = Get-TrayUpdateState -InstalledVersion $(if ($script:settings) { $script:settings.Version }) -Latest $Latest -Pending $script:pending
    if ($state -eq 'Release') {
        $v = $Latest.TrimStart('v')
        $script:updateUrl = Get-TrayReleaseUrl $v
        $miUpdate.Text = "Update available: $v (open the release page)"
        if ($Remembered) { $script:recheck = $true }
        elseif (-not (Test-Quiet)) { $notify.ShowBalloonTip(8000, 'wintelefluxana', "Version $v is available. Updating needs administrator rights: see the release page.", 'Info') }
    } elseif ($state -eq 'Setup') {
        # Its files are here already: the release page would only offer the same download again.
        $script:updateUrl = $null; $miUpdate.Text = 'Check for updates'
        if ($Manual) { Show-Message "Version $($script:pending.Version) is on this PC already, but not set up yet: collection still runs version $version. Choose '$($miFinish.Text)' in this menu." }
    } elseif ($Manual) {
        if ($state -eq 'Unknown') { Show-Message "Could not compare versions (installed: $version, latest: $Latest)." 'Warning' }
        else { Show-Message "You have the latest version ($version)." }
    }
}
# The Windows Installer package only brings the setup files. When it is newer than the collector (a silent install, or
# setup closed or cancelled), the menu offers to finish, and a balloon says so once per tray start.
$script:pending = $null; $script:pendingSaid = $null
function Update-PendingSetup {
    $was = if ($script:pending) { $script:pending.Version }
    $script:pending = if ($script:settings) { Get-TrayPendingSetup -InstalledVersion $script:settings.Version }
    $miFinish.Visible = [bool]$script:pending
    if (-not $script:pending) { return }
    $v = $script:pending.Version
    $miFinish.Text = "Finish the update to $v..."
    if ($was -ne $v -and $script:ticks) { $s = Read-TrayState; if ($s -and $s.latest) { Set-UpdateResult "$($s.latest)" -Remembered } }      # 'Update available' may be this version
    if ($script:pendingSaid -ne $v -and -not (Test-Quiet)) {
        $script:pendingSaid = $v
        $notify.ShowBalloonTip(10000, 'wintelefluxana', "Version $v is on this PC, but not set up yet: collection still runs version $version. Choose '$($miFinish.Text)' in this menu.", 'Info')
    }
}
function Open-PackageSetup {
    if (-not $script:pending) { return }
    [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::WaitCursor
    try { $why = Find-TrayPathProblem -Path $script:pending.Folder } finally { [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::Default }
    if ($why) { Show-Message "Setup was not started: $why.`n`nRepair or reinstall the wintelefluxana package." 'Warning'; return }
    # Not elevated: Open-Setup.ps1 checks the package again and asks for administrator rights itself, as the Start menu entry does.
    Start-Process -FilePath (Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe') -WindowStyle Hidden `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$($script:pending.OpenSetup)`"")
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
    if ($script:recheck) { return $true }
    $s = Read-TrayState
    if (-not $s -or -not $s.lastCheckUtc) { return $true }
    try { ([DateTime]::UtcNow - [DateTime]::Parse("$($s.lastCheckUtc)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()).TotalHours -ge 24 } catch { $true }
}

# ---------------------------------------------------------------- settings: the installed installer, elevated
function Open-Settings { Start-Installer @('-ChangeSettings') }

function Update-Hardware {
    $ok = [Windows.Forms.MessageBox]::Show(("Scans this PC's hardware again (after adding or changing a GPU, a WireView, a fan controller...) " +
        "and rebuilds its dashboards with the panels for every device found, as administrator. Collection is not interrupted.`n`n" +
        "With your own Grafana, they are sent there when the install has a saved Grafana token; otherwise the window says which files to import."),
        'wintelefluxana', 'OKCancel', 'Information')
    if ($ok -eq 'OK') { Start-Installer @() -Script 'rescan-hardware.ps1' }
}

function Start-Installer([string[]]$Arguments, [string]$Script = 'install.ps1') {
    $setup = if ($script:settings) { $script:settings.SetupDir } else { $null }
    $why = if (-not $setup) { 'no installer folder is recorded' } else {
        [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::WaitCursor
        try { Find-TrayPathProblem -Path $setup } finally { [Windows.Forms.Cursor]::Current = [Windows.Forms.Cursors]::Default }
    }
    $installer = if ($setup) { Join-Path $setup $Script } else { $null }
    if (-not $why -and -not (Test-Path -LiteralPath $installer)) { $why = "$installer is missing" }
    if ($why) {
        Show-Message ("The installer cannot be started from here: $why.`n`nTo change settings, open PowerShell as administrator and run install.ps1 again " +
            "(for example .\install.ps1 -Interactive) from the folder you installed from. See docs/tray.md.") 'Warning'
        return
    }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    # Through Invoke-TrayAction.ps1: the window closes by itself when the script worked, and stays open when
    # it failed or has something to read. A setup folder from before it keeps the window open (-NoExit).
    $action = Join-Path $setup 'scripts\Invoke-TrayAction.ps1'
    $run = if (Test-Path -LiteralPath $action) { @('-File', "`"$action`"", '-Script', $Script) } else { @('-NoExit', '-File', "`"$installer`"") }
    try {
        Start-Process -FilePath $winPs -Verb RunAs -WorkingDirectory $setup -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass') + $run + $Arguments)
    } catch [ComponentModel.Win32Exception] { Write-Verbose 'UAC prompt cancelled' }
}

# ---------------------------------------------------------------- pause / resume: Set-Collection.ps1, elevated
$script:collectionProc = $null; $script:paused = $false
function Invoke-CollectionAction {
    if ($script:collectionProc) { return }
    $action = if ($script:paused) { 'Resume' } else { 'Pause' }
    if ($action -eq 'Pause' -and $script:bench -and $script:bench.Running -and -not $script:bench.Interrupted) {
        Show-Message "A benchmark is running ($($script:bench.Running.Name)): stop it before pausing collection, or it would have no data." 'Warning'; return
    }
    $collectionScript = Join-Path $PSScriptRoot 'Set-Collection.ps1'
    # Only a script that only administrators can change is started elevated (as for Settings).
    $why = Find-TrayPathProblem -Path $PSScriptRoot
    if (-not $why -and -not (Test-Path -LiteralPath $collectionScript)) { $why = "$collectionScript is missing" }
    if ($why) { Show-Message "Collection cannot be paused or resumed from here: $why. See docs/tray.md." 'Warning'; return }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$collectionScript`"", '-Action', $action)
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

# ---------------------------------------------------------------- benchmarks: Invoke-TrayBenchmark.ps1, elevated
# The sessions are files in this account's store %ProgramData%\wintelefluxana\users\<SID>, which it can read
# but not change (Get-TrayUserStore); those started without administrator rights, or before 2.0.1, are in its
# profile. Both are read, so the menu always shows
# what is on disk: a tray restart, a sign-out, a reboot or a crash loses nothing. A session that
# was running when Windows restarted is shown as cut short and is finished as interrupted.
$script:bench = $null; $script:benchProc = $null
$script:bootTime = try { (Get-CimInstance Win32_OperatingSystem).LastBootUpTime } catch { $null }
$benchOutcome = Join-Path $stateDir 'tray-benchmark.json'
$script:userStore = $null
if ($script:settings -and $script:settings.StatusFile) {
    try { $script:userStore = Get-TrayUserStore -DataRoot (Split-Path -Parent (Split-Path -Parent $script:settings.StatusFile)) -Sid $script:mySid } catch { Write-Verbose "$_" }
}
function Show-BenchmarkDialog {
    $st = Read-TrayState
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Start a benchmark - wintelefluxana'; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterScreen'; $f.TopMost = $true; $f.AutoSize = $true; $f.AutoSizeMode = 'GrowAndShrink'; $f.Padding = New-Object Windows.Forms.Padding 10
    $t = New-Object Windows.Forms.TableLayoutPanel; $t.ColumnCount = 3; $t.AutoSize = $true; $t.Dock = 'Fill'
    $row = { param($label, $control, $hint)
        $l = New-Object Windows.Forms.Label; $l.Text = $label; $l.AutoSize = $true; $l.Anchor = 'Left'; $l.Margin = New-Object Windows.Forms.Padding 3, 7, 3, 3
        $h = New-Object Windows.Forms.Label; $h.Text = $hint; $h.AutoSize = $true; $h.Anchor = 'Left'; $h.ForeColor = [Drawing.SystemColors]::GrayText
        $t.Controls.Add($l); $t.Controls.Add($control); $t.Controls.Add($h) }
    $name = New-Object Windows.Forms.TextBox; $name.Width = 260; $name.MaxLength = 100
    $name.Text = if ($st -and $st.benchName) { "$($st.benchName)" } else { 'Benchmark' }
    $game = New-Object Windows.Forms.ComboBox; $game.Width = 260; $game.DropDownStyle = 'DropDown'; $game.MaxLength = 64
    $skip = 'explorer', 'ApplicationFrameHost', 'TextInputHost', 'SystemSettings', 'ShellExperienceHost', 'SearchHost', 'StartMenuExperienceHost', 'powershell', 'pwsh', 'WindowsTerminal', 'HWiNFO64', 'conhost'
    $names = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.ProcessName -notin $skip } | ForEach-Object ProcessName | Sort-Object -Unique)
    foreach ($n in $names) { [void]$game.Items.Add($n) }
    $game.Text = if ($st -and $st.benchGame) { "$($st.benchGame)" } else { '' }
    $len = New-Object Windows.Forms.NumericUpDown; $len.Minimum = 0; $len.Maximum = 7200; $len.Width = 80
    $len.Value = if ($st -and $st.benchDuration) { [math]::Min(7200, [int]$st.benchDuration) } else { 0 }
    $delay = New-Object Windows.Forms.NumericUpDown; $delay.Minimum = 0; $delay.Maximum = 600; $delay.Width = 80
    $delay.Value = if ($st -and $null -ne $st.benchDelay) { [math]::Min(600, [int]$st.benchDelay) } else { 10 }
    $notes = New-Object Windows.Forms.TextBox; $notes.Width = 260; $notes.MaxLength = 500
    & $row 'Name' $name 'same name before and after a change, to compare'
    & $row 'Game' $game 'leave it empty to detect it (also one that opens later), or pick its program'
    & $row 'Length (s)' $len '0 = until you stop it from this menu'
    & $row 'Delay (s)' $delay 'time to switch to the game first'
    & $row 'Notes' $notes 'optional, e.g. driver version or setting changed'
    $buttons = New-Object Windows.Forms.FlowLayoutPanel; $buttons.FlowDirection = 'RightToLeft'; $buttons.AutoSize = $true; $buttons.Dock = 'Fill'
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Cancel'; $cancel.DialogResult = 'Cancel'
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'Start (administrator)'; $ok.AutoSize = $true; $ok.DialogResult = 'OK'
    $buttons.Controls.Add($cancel); $buttons.Controls.Add($ok)
    $t.Controls.Add($buttons); $t.SetColumnSpan($buttons, 3)
    $f.Controls.Add($t); $f.AcceptButton = $ok; $f.CancelButton = $cancel
    $script:benchReq = $null
    $f.add_FormClosing({ param($src, $e)
        if ($src.DialogResult -ne 'OK') { return }
        try { $script:benchReq = Test-TrayBenchmarkRequest -Request @{ name = $name.Text; notes = $notes.Text; game = $game.Text; durationSeconds = [int]$len.Value; delaySeconds = [int]$delay.Value } }
        catch { Show-Message $_.Exception.Message 'Warning'; $e.Cancel = $true; return }
        if (-not $script:benchReq.game) { return }
        $found = Resolve-TrayBenchmarkGame -Game $script:benchReq.game
        if ($found) { $script:benchReq.game = $found; return }
        # With frame capture every program is recorded: when this one does not draw, the one that did is measured.
        if ($(if ($null -ne $script:settings.FrameCapture) { $script:settings.FrameCapture } else { [IO.Directory]::Exists((Join-Path (Split-Path -Parent $PSScriptRoot) 'presentmon')) })) { return }
        $go = [Windows.Forms.MessageBox]::Show(("No program named '$($script:benchReq.game)' is running. This is the program's name, which is often not the game's title: " +
            "start the game and pick it from the list, or leave Game empty to detect it.`n`nStart the benchmark anyway? It has FPS only if that program starts during the delay."), 'wintelefluxana', 'YesNo', 'Warning', 'Button2')
        if ($go -ne 'Yes') { $e.Cancel = $true }
    })
    try { $res = $f.ShowDialog() } finally { $f.Dispose() }
    if ($res -ne 'OK' -or -not $script:benchReq) { return $null }
    Save-TrayState @{ benchName = $script:benchReq.name; benchGame = $script:benchReq.game; benchDuration = $script:benchReq.durationSeconds; benchDelay = $script:benchReq.delaySeconds }
    $script:benchReq
}
function Invoke-BenchmarkMenu {
    Update-Benchmark
    $b = $script:bench
    if ($b -and $b.Running) {
        if ($b.Interrupted) { Invoke-BenchmarkAction -Action Stop -Status interrupted } else { Invoke-BenchmarkAction -Action Stop }
        return
    }
    if ($script:paused) { Show-Message 'Collection is paused: resume it first, or the benchmark would have no data.' 'Warning'; return }
    $req = Show-BenchmarkDialog
    if ($req) { Invoke-BenchmarkAction -Action Start -Request $req }
}
function Invoke-BenchmarkAction([string]$Action, [string]$Status, $Request) {
    if ($script:benchProc -and -not $script:benchProc.Process.HasExited -and $script:benchProc.Action -eq $Action) { return }
    $benchScript = Join-Path $PSScriptRoot 'Invoke-TrayBenchmark.ps1'
    # Only a script that only administrators can change is started elevated (as for Settings).
    $why = Find-TrayPathProblem -Path $PSScriptRoot
    if (-not $why -and -not (Test-Path -LiteralPath $benchScript)) { $why = "$benchScript is missing" }
    if ($why) { Show-Message "Benchmarks cannot be run from here: $why. Use Start-Benchmark.ps1 / Stop-Benchmark.ps1 (docs/benchmarks.md)." 'Warning'; return }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$benchScript`"", '-Action', $Action)
    if ($Request) { $argList += @('-Request', (ConvertTo-TrayBenchmarkRequest -Request $Request)) }   # base64: nothing to quote
    if ($Status) { $argList += @('-Status', $Status) }
    $argList += @('-User', $script:mySid)      # whose tray asked: the tray for every user acts for this account
    try { $p = Start-Process -FilePath $winPs -Verb RunAs -WindowStyle Hidden -ArgumentList $argList -PassThru }
    catch [ComponentModel.Win32Exception] { return }          # UAC prompt cancelled
    # A timed session's process waits for its length: allow for it before giving up on it.
    $limit = 5 + $(if ($Request) { ([int]$Request.durationSeconds + [int]$Request.delaySeconds) / 60 } else { 0 })
    $script:benchProc = @{ Process = $p; Action = $Action; Started = [DateTime]::UtcNow; LimitMinutes = $limit; Delay = $(if ($Request) { [int]$Request.delaySeconds } else { 0 }) }
    Update-Benchmark
}
function Read-BenchmarkOutcome([DateTime]$Since) {
    # The newest outcome since the action started, from the store (or the profile, where versions before 2.0.1 wrote it).
    $files = @(if ($script:userStore) { Join-Path $script:userStore 'tray-benchmark.json' }; $benchOutcome)
    $best = $null; $bestAt = $null
    foreach ($f in $files) {
        try {
            if (-not [IO.File]::Exists($f) -or (New-Object IO.FileInfo $f).Length -gt 64KB) { continue }
            $o = [IO.File]::ReadAllText($f) | ConvertFrom-Json
            $at = if ($o.at -is [datetime]) { $o.at.ToUniversalTime() } else { [DateTime]::Parse("$($o.at)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime() }
            if ($at -lt $Since.AddSeconds(-5)) { continue }      # an older outcome
            if (-not $best -or $at -gt $bestAt) { $best = $o; $bestAt = $at }
        } catch { Write-Verbose "$_" }
    }
    $best
}
function Complete-BenchmarkAction {
    $c = $script:benchProc; if (-not $c) { return }
    if (-not $c.Process.HasExited -and ([DateTime]::UtcNow - $c.Started).TotalMinutes -lt $c.LimitMinutes) { return }
    $script:benchProc = $null
    $o = Read-BenchmarkOutcome $c.Started
    if ($o -and -not $o.ok) { Show-Message "The benchmark did not $($c.Action.ToLower()): $($o.message)" 'Warning' }
    elseif (-not $o -and $c.Process.HasExited) {
        $code = $null; try { $code = $c.Process.ExitCode } catch { Write-Verbose "$_" }
        if ($code) { Show-Message "The benchmark did not $($c.Action.ToLower()) (exit code $code). See docs/tray.md." 'Warning' }
    } elseif ($o -and $o.ok -and $o.message -notlike 'Benchmark started*') {
        # A result: shown even during a game is not useful, so it waits in the menu line too.
        if (-not (Test-Quiet)) { $notify.ShowBalloonTip(10000, 'wintelefluxana benchmark', "$($o.message)", 'Info') }
    }
    Update-Benchmark
}
function Update-Benchmark {
    $roots = @(if ($script:userStore) { Join-Path $script:userStore 'benchmarks' }; Join-Path $stateDir 'benchmarks')
    try { $script:bench = Get-TrayBenchmarkState -Root $roots -BootTime $script:bootTime } catch { $script:bench = $null }
    $b = $script:bench; $c = $script:benchProc
    $short = { param($s) if ($s.Length -gt 40) { $s.Substring(0, 39) + '...' } else { $s } }
    $miBenchCancel.Visible = $false; $miBench.Enabled = $true
    if ($c -and -not $c.Process.HasExited -and $c.Action -eq 'Stop') { $miBench.Text = 'Stopping the benchmark...'; $miBench.Enabled = $false; return }
    if ($b -and $b.Running) {
        $n = & $short $b.Running.Name
        if ($b.Interrupted) { $miBench.Text = "Finish benchmark cut short by a restart: $n..."; return }
        $el = [DateTime]::UtcNow - $b.Running.Start
        $miBench.Text = "Stop benchmark: $n ($([int][math]::Floor($el.TotalMinutes)):$('{0:00}' -f $el.Seconds))..."
        $miBenchCancel.Visible = $true
        return
    }
    if ($c -and -not $c.Process.HasExited -and $c.Action -eq 'Start') {
        $left = $c.Delay - ([DateTime]::UtcNow - $c.Started).TotalSeconds
        $miBench.Text = if ($left -gt 0) { "Benchmark starts in $([int][math]::Ceiling($left)) s: switch to the game" } else { 'Starting the benchmark...' }
        $miBench.Enabled = $false; return
    }
    $miBench.Text = if ($script:paused) { 'Start benchmark... (resume collection first)' } else { 'Start benchmark...' }
    $miBench.Enabled = -not $script:paused
}
$menu.add_Opening({ try { Update-Benchmark } catch { Write-Verbose "$_" } })

# ---------------------------------------------------------------- export diagnostics: Invoke-TrayExport.ps1, elevated
# The window is chosen here (times read as local time, shown back before anything runs); the export runs
# elevated, because reading InfluxDB needs the collector's credentials, in the admin-only diagnostics folder.
# This process (not elevated) then copies the checked ZIP to %LOCALAPPDATA%\wintelefluxana\exports.
$script:exportProc = $null
$exportDir = Join-Path $stateDir 'exports'
function Show-ExportDialog([string]$From, [string]$To, [string]$Label, [string]$Title) {
    $f = New-Object Windows.Forms.Form
    $f.Text = "$Title - wintelefluxana"; $f.FormBorderStyle = 'FixedDialog'; $f.MaximizeBox = $false; $f.MinimizeBox = $false
    $f.StartPosition = 'CenterScreen'; $f.TopMost = $true; $f.AutoSize = $true; $f.AutoSizeMode = 'GrowAndShrink'; $f.Padding = New-Object Windows.Forms.Padding 10
    $t = New-Object Windows.Forms.TableLayoutPanel; $t.ColumnCount = 2; $t.AutoSize = $true; $t.Dock = 'Fill'
    $newLabel = { param($text, [switch]$Grey) $l = New-Object Windows.Forms.Label; $l.Text = $text; $l.AutoSize = $true; $l.MaximumSize = New-Object Drawing.Size 520, 0; $l.Anchor = 'Left'; $l.Margin = New-Object Windows.Forms.Padding 3, 6, 3, 3
        if ($Grey) { $l.ForeColor = [Drawing.SystemColors]::GrayText }; $l }
    $fromBox = New-Object Windows.Forms.TextBox; $fromBox.Width = 300; $fromBox.MaxLength = 60; $fromBox.Text = $From
    $toBox = New-Object Windows.Forms.TextBox; $toBox.Width = 300; $toBox.MaxLength = 60; $toBox.Text = $To
    $fromSeen = & $newLabel '' -Grey; $toSeen = & $newLabel '' -Grey; $span = & $newLabel ''
    $t.Controls.Add((& $newLabel 'From')); $t.Controls.Add($fromBox); $t.Controls.Add((& $newLabel '')); $t.Controls.Add($fromSeen)
    $t.Controls.Add((& $newLabel 'To')); $t.Controls.Add($toBox); $t.Controls.Add((& $newLabel '')); $t.Controls.Add($toSeen)
    $hint = & $newLabel 'For example: 30 minutes ago, now, yesterday at 10pm, last monday 22:30, 2026-12-08 21:14' -Grey
    $t.Controls.Add($hint); $t.SetColumnSpan($hint, 2)
    $t.Controls.Add($span); $t.SetColumnSpan($span, 2)
    $modes = New-Object Windows.Forms.FlowLayoutPanel; $modes.FlowDirection = 'TopDown'; $modes.AutoSize = $true; $modes.Margin = New-Object Windows.Forms.Padding 0, 6, 0, 0
    $share = New-Object Windows.Forms.RadioButton; $share.AutoSize = $true; $share.Checked = $true
    $share.Text = 'Shareable (for a vendor or a forum): hardware telemetry and event IDs; no names, serial numbers, messages or notes'
    $full = New-Object Windows.Forms.RadioButton; $full.AutoSize = $true
    $full.Text = 'Full (for your own analysis): everything recorded, with this PC''s name and event messages. Do not post it.'
    $modes.Controls.Add($share); $modes.Controls.Add($full)
    $t.Controls.Add($modes); $t.SetColumnSpan($modes, 2)
    $what = & $newLabel ("Exports this PC's measurements, Windows events and markers, and an incident report, as one ZIP in your exports " +
        "folder. Reading InfluxDB needs administrator rights. Nothing is uploaded.") -Grey
    $t.Controls.Add($what); $t.SetColumnSpan($what, 2)
    $buttons = New-Object Windows.Forms.FlowLayoutPanel; $buttons.FlowDirection = 'RightToLeft'; $buttons.AutoSize = $true; $buttons.Dock = 'Fill'
    $cancel = New-Object Windows.Forms.Button; $cancel.Text = 'Cancel'; $cancel.DialogResult = 'Cancel'
    $ok = New-Object Windows.Forms.Button; $ok.Text = 'Export (administrator)'; $ok.AutoSize = $true; $ok.DialogResult = 'OK'
    $buttons.Controls.Add($cancel); $buttons.Controls.Add($ok)
    $t.Controls.Add($buttons); $t.SetColumnSpan($buttons, 2)
    $f.Controls.Add($t); $f.AcceptButton = $ok; $f.CancelButton = $cancel
    # Shown back as understood, while typing.
    $refresh = {
        $a = $null; $b = $null
        try { $a = ConvertFrom-TrayTime -Text $fromBox.Text; $fromSeen.Text = $a.ToString('dddd yyyy-MM-dd HH:mm:ss'); $fromSeen.ForeColor = [Drawing.SystemColors]::GrayText }
        catch { $fromSeen.Text = $_.Exception.Message; $fromSeen.ForeColor = [Drawing.Color]::Firebrick }
        try { $b = ConvertFrom-TrayTime -Text $toBox.Text; $toSeen.Text = $b.ToString('dddd yyyy-MM-dd HH:mm:ss'); $toSeen.ForeColor = [Drawing.SystemColors]::GrayText }
        catch { $toSeen.Text = $_.Exception.Message; $toSeen.ForeColor = [Drawing.Color]::Firebrick }
        $span.Text = if ($a -and $b -and $b -gt $a) {
            $d = $b - $a
            $len = if ($d.TotalHours -ge 1) { '{0} h {1:00} min' -f [int][math]::Floor($d.TotalHours), $d.Minutes } else { '{0} min {1:00} s' -f [int][math]::Floor($d.TotalMinutes), $d.Seconds }
            if ($d.TotalHours -gt 24) { "$($len): longer than 24 hours, the most one export holds" } else { "$len, $(Get-TrayExportResolution -Span $d)" }
        } elseif ($a -and $b) { 'The end must be after the start.' } else { '' }
    }
    $fromBox.add_TextChanged($refresh); $toBox.add_TextChanged($refresh); & $refresh
    $script:exportReq = $null
    $f.add_FormClosing({ param($src, $e)
        if ($src.DialogResult -ne 'OK') { return }
        try { $script:exportReq = Test-TrayExportRequest -Request @{ start = (ConvertFrom-TrayTime -Text $fromBox.Text); end = (ConvertFrom-TrayTime -Text $toBox.Text); label = $Label; privacy = $(if ($full.Checked) { 'full' } else { 'shareable' }); id = [guid]::NewGuid().ToString('N') } }
        catch { Show-Message $_.Exception.Message 'Warning'; $e.Cancel = $true }
    })
    try { $res = $f.ShowDialog() } finally { $f.Dispose() }
    if ($res -ne 'OK') { return $null }
    $script:exportReq
}
function Invoke-ExportAction([string]$From, [string]$To, [string]$Label, [string]$Title) {
    if ($script:exportProc -and -not $script:exportProc.Process.HasExited) { Show-Message 'An export is running: wait for it to finish.' 'Information'; return }
    $exportScript = Join-Path $PSScriptRoot 'Invoke-TrayExport.ps1'
    # Only a script that only administrators can change is started elevated (as for Settings).
    $why = Find-TrayPathProblem -Path $PSScriptRoot
    if (-not $why -and -not (Test-Path -LiteralPath $exportScript)) { $why = "$exportScript is missing" }
    if ($why) { Show-Message "Diagnostics cannot be exported from here: $why. Use scripts\Export-Diagnostics.ps1 (docs/tray.md)." 'Warning'; return }
    $req = Show-ExportDialog -From $From -To $To -Label $Label -Title $Title
    if (-not $req) { return }
    $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$exportScript`"", '-Request', (ConvertTo-TrayExportRequest -Request $req), '-User', $script:mySid)   # base64: nothing to quote
    try { $p = Start-Process -FilePath $winPs -Verb RunAs -ArgumentList $argList -PassThru }
    catch [ComponentModel.Win32Exception] { return }          # UAC prompt cancelled
    $script:exportProc = @{ Process = $p; Started = [DateTime]::UtcNow; Id = $req.id }
    $miExport.Text = 'Exporting diagnostics...'
}
function Complete-ExportAction {
    $c = $script:exportProc; if (-not $c) { return }
    if (-not $c.Process.HasExited -and ([DateTime]::UtcNow - $c.Started).TotalMinutes -lt 60) { return }
    $script:exportProc = $null
    $miExport.Text = 'Export diagnostics'
    $dataRoot = if ($script:settings -and $script:settings.StatusFile) { Split-Path -Parent (Split-Path -Parent $script:settings.StatusFile) } else { $null }
    $o = if ($dataRoot) { Read-TrayExportOutcome -DataRoot $dataRoot -Id $c.Id } else { $null }
    if (-not $o -or -not $o.ok) { return }                        # cancelled, or the window shows why and waits
    # The checked ZIP, copied by this (non-elevated) process into this user's exports folder.
    try { $path = Copy-TrayExport -Source "$($o.path)" -Destination $exportDir -Sha256 "$($o.sha256)" -DataRoot $dataRoot }
    catch { Show-Message "The export was made, but could not be copied to your exports folder: $($_.Exception.Message)" 'Warning'; return }
    $ans = [Windows.Forms.MessageBox]::Show("$($o.message).`n`n$(Split-Path -Leaf $path)`n`nShow it in File Explorer?", 'wintelefluxana', 'YesNo', 'Information')
    if ($ans -eq 'Yes') { Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList "/select,`"$path`"" }
}
function Open-ExportFolder {
    [void][IO.Directory]::CreateDirectory($exportDir)
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList "`"$exportDir`""
}
function Update-CrashMenu {
    $miCrash.DropDownItems.Clear()
    $events = @(try { Get-TrayCrashEvent -Hours 24 -Max 15 } catch { Write-Verbose "$_"; @() })
    if (-not $events.Count) { $null = Add-Item 'No crash events in the last 24 hours' -Disabled -Parent $miCrash; return }
    foreach ($ev in $events) {
        $i = New-Object Windows.Forms.ToolStripMenuItem ('{0:ddd HH:mm}  {1} ({2})...' -f $ev.Time, $ev.What, $ev.Detail)
        $i.Tag = $ev.Time
        $i.add_Click({ param($source) try { Invoke-CrashExport $source.Tag } catch { Show-Message "That did not work: $($_.Exception.Message)" 'Warning' } })
        [void]$miCrash.DropDownItems.Add($i)
    }
}
function Invoke-CrashExport([datetime]$At) {
    # 10 minutes before the event to 2 after (or now): every sample, around what led to it.
    $end = $At.AddMinutes(2); if ($end -gt (Get-Date)) { $end = Get-Date }
    Invoke-ExportAction -From $At.AddMinutes(-10).ToString('yyyy-MM-dd HH:mm:ss') -To $end.ToString('yyyy-MM-dd HH:mm:ss') -Label 'crash' -Title 'Export around a crash'
}

# ---------------------------------------------------------------- loop
$script:ticks = 0
$timer = New-Object Windows.Forms.Timer
$timer.Interval = 15000
$timer.add_Tick({
    try {
        Complete-FrameCheck
        if (($script:ticks % 4) -eq 0 -and -not $script:paused) { Start-FrameCheck }
        Update-Health; Update-Benchmark
        Update-PendingSetup
        Complete-UpdateCheck
        $script:ticks++
        # First automatic check about 2 minutes after start, then daily (sooner to confirm a remembered update); never while a game runs.
        if ($script:ticks -ge 8 -and ($script:ticks % 40) -eq 8 -and -not $script:update -and -not (Test-Quiet) -and (Test-UpdateDue)) { Start-UpdateCheck }
    } catch { Write-Verbose "$_" }
})
function Stop-Tray {
    $timer.Stop(); $timer.Dispose(); if ($fast) { $fast.Stop(); $fast.Dispose() }
    if ($script:update) { try { $script:update.PS.Stop(); $script:update.PS.Dispose() } catch { Write-Verbose "$_" } }
    if ($script:frameShell) { try { $script:frameShell.Stop(); $script:frameShell.Dispose() } catch { Write-Verbose "$_" } }
    $notify.Visible = $false; $notify.Dispose(); $menu.Dispose()
    foreach ($i in $icons.Values) { $i.Dispose() }; foreach ($b in $dots.Values) { $b.Dispose() }
    foreach ($h in $script:handles) { [void][Wtf.TrayNative]::DestroyIcon($h) }
    [Windows.Forms.Application]::ExitThread()
}
try { Update-PendingSetup } catch { Write-Verbose "$_" }
$s0 = Read-TrayState
if ($s0 -and $s0.latest) { Set-UpdateResult "$($s0.latest)" -Remembered }
# A pause or resume ends within seconds: check for it twice a second, not only every 15 s.
$fast = New-Object Windows.Forms.Timer
$fast.Interval = 500
$fast.add_Tick({ try { Complete-CollectionAction; Complete-BenchmarkAction; Complete-ExportAction } catch { Write-Verbose "$_" } })
$fast.Start()
Update-Health
Update-Benchmark
# A session cut short by a restart (or a crash) is waiting to be finished: say so once.
if ($script:bench -and $script:bench.Interrupted -and -not (Test-Quiet)) {
    $notify.ShowBalloonTip(10000, 'wintelefluxana benchmark', "The benchmark '$($script:bench.Running.Name)' was cut short by a restart. Finish it from this menu to keep it as interrupted.", 'Warning')
}
$timer.Start()
try { [Windows.Forms.Application]::Run() }
finally { try { $mutex.ReleaseMutex() } catch { Write-Verbose "$_" }; $mutex.Dispose() }
