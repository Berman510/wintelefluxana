<#
.SYNOPSIS
Install lifecycle test: really installs, upgrades, rolls back and uninstalls the Telegraf service.
For CI runners (throw-away Windows VMs). Needs an elevated shell.

.DESCRIPTION
Uses a temporary InfluxDB 1.x without authentication (so the installer has read access and
verifies delivery) and the fixture hardware profile (no HWiNFO needed). Steps:
1. install with delivery verification: no HWiNFO data can arrive on a CI runner, so the
   verification fails and the installer must roll back completely (exit 4, nothing left behind);
2. install with -SkipVerify: service running, admin-only config, manifest written, and
   Telegraf's own metrics really reaching InfluxDB;
3. -Upgrade -SkipVerify: backup made, service running; -Tray: public status and tray files, a limited task;
4. -Upgrade with verification (fails again): rolled back to the previous, still running install;
   the tray kept through a rolled-back upgrade, removed with -Tray false, added again;
5. uninstall: service, program folder, tray and manifest gone; frame capture and reports kept on request,
   recorded, taken over by a new install, and removed by running the uninstaller again;
6. a Windows Installer package's folder (a copy of src and its registry record, no MSI): a failed upgrade from it puts the
   tray's setup folder back, a good one retires it; other copies are refused (exit 6), as is an older version (exit 7);
7. legacy migration: a pre-1.0 "telegraf" service replaced with -MigrateLegacy (password reused), then uninstalled.
8. 2.0 pre-release (only when -CollectorPackage names a wtf-collector zip the app job built, and -AppPackage a wtf-app one): a
   package the installer does not accept, or an unpinned unsigned one without -AllowUntrustedCollector,
   is refused before anything is touched; a failed upgrade to the collector brings the 1.x plugin back;
   -Upgrade -SensorSource lhm -CollectorDir -AllowUntrustedCollector replaces the 1.x plugin with the
   collector (recorded as untrusted), which runs under execd and its health lines reach InfluxDB; a
   plain -Upgrade keeps collector mode (the manifest records the choice); failed upgrades keep a reused
   collector and put a replaced one back; a run killed after moving the collector aside is recovered.
   The runner has no HWiNFO, so every 2.0 run here is one without it: the hardware profile comes from a scan
   with the package's own collector (LibreHardwareMonitor on the runner's few sensors), and delivery is verified.
   Also: the 1.x profile kept and recorded, -Repair, a rescan, a new 2.0 install and its uninstall.
   Faked: scans that find nothing, crash or never end, and a collector that runs but writes nothing, are a test
   double's (tests/CollectorDouble.cs, a package installed with -AllowUntrustedCollector); the installer has no
   switch for it. Its scan, time limit, rollback and checks are the real ones.
9. 2.0 pre-release: the app (wintelefluxana.exe). An untrusted or changed package is refused; a failed upgrade that adds it
   takes it away again and the PowerShell tray stays; app\ of the setup folder installs it, the tray's task is gone and the
   PC's startup items start it, the Start menu opens it; an
   upgrade is refused while its setup window runs, and not blocked by its tray; a failed one puts the previous app back;
   -Repair keeps it; the uninstaller ends its tray and removes it. The programs that run meanwhile are a test double's
   (tests/AppDouble.cs): they hold their file open as the real one does, and need no signed-in user.
   Start with Windows stays off, or turned off in Task Manager, until it is asked for; a startup entry or a shortcut of the
   same name that starts something else is never replaced or removed. Whether the installer starts the tray again can only be
   seen where somebody is signed in: the step says when nobody was.
10. 2.0 pre-release: a sensor that is not collected and a hidden panel (docs/sensor-choices.md): in the config, the choices file
   and the dashboard; kept by an upgrade and a rescan, restored by a failed upgrade; a collector from before the choices is refused.
Frame capture: installed, recorded, rolled back, kept off; a benchmark through the real elevated pipeline
with a synthetic capture; real frames (Invoke-FrameCaptureAcceptance.ps1) only where a probe sees any
(GitHub's hosted runners present none, reported as not run).

Parts (-Part; CI runs each on its own machine, at the same time): install (1 to 4, the tray's actions, 7), capture (frame
capture, 5, 6), collector-refused (2.0 upgrades that are refused or fail, and first 2.0 installs), collector (the 2.0
upgrade and what follows), collector-app (the 2.0 app and its tray, on a 1.x install). Each installs what it needs and uninstalls it at its end; the default runs all, one after another.

Refuses to run outside CI unless -AllowOnThisMachine: it installs and removes a real service
under C:\Program Files\wintelefluxana.
#>
[CmdletBinding()]
param([switch]$AllowOnThisMachine, [string]$ResultPath, [string]$CollectorPackage, [string]$AppPackage,
    [ValidateSet('all', 'install', 'capture', 'collector-refused', 'collector', 'collector-app')][string]$Part = 'all')
$ErrorActionPreference = 'Stop'
# Scope-wide: an error outside the test steps still shows up as a CI annotation.
trap { if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=Lifecycle aborted::$(($_ | Out-String).Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))" }; break }
if ($env:GITHUB_ACTIONS -ne 'true' -and -not $AllowOnThisMachine) { throw 'This test installs a real Windows service. It runs in CI; pass -AllowOnThisMachine to run it here anyway.' }
if (($Part -like 'collector*' -or $CollectorPackage -or $AppPackage) -and -not ($CollectorPackage -and $AppPackage)) { throw 'The 2.0 parts need both -CollectorPackage and -AppPackage.' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run from an elevated shell.' }
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force      # Invoke-AsStandardUser, New-CollectorDouble
Import-Module (Join-Path $repo 'src\scripts\Tray.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Uninstall.psm1') -Force     # Read-KeptRecord
Import-Module (Join-Path $repo 'src\scripts\DashboardKit.psm1') -Force  # Get-PcDashboardUid, Get-PcCaseDisplayUid
Import-Module (Join-Path $repo 'src\scripts\SensorProfile.psm1') -Force # Read-SensorProfile
Import-Module (Join-Path $repo 'src\scripts\SensorChoices.psm1') -Force # Read-SensorChoice
Import-Module (Join-Path $repo 'src\scripts\AppStartup.psm1') -Force    # Get-StartupState, Get-StartMenuEntry, Get-DesktopUser
$svc = 'wintelefluxana-telegraf'
$trayTask = 'wintelefluxana-tray'
$trayDir = Join-Path $env:ProgramFiles 'wintelefluxana\tray'
$statusDir = Join-Path $env:ProgramData 'wintelefluxana\status'
$installDir = Join-Path $env:ProgramFiles 'wintelefluxana\telegraf'
$dataDir = Join-Path $env:ProgramData 'wintelefluxana\telegraf'
$manifest = Get-WtfManifestPath
$rootDir = Join-Path $env:ProgramFiles 'wintelefluxana'
$setupDir = Join-Path $rootDir 'setup'
$appDir = Join-Path $rootDir 'app'
$pkgDir = Join-Path $env:ProgramFiles 'wintelefluxana-setup'       # what the Windows Installer package will own
$pkgKey = 'HKLM:\SOFTWARE\wintelefluxana\Package'
$runKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
$approvedKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run'      # what Task Manager writes
$shortcut = Join-Path ([Environment]::GetFolderPath('CommonPrograms')) 'wintelefluxana.lnk'
$me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if (Get-Service $svc -ErrorAction SilentlyContinue) { throw "$svc already exists on this machine; not touching it." }
if (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue) { throw "The task $trayTask already exists on this machine; not touching it." }
if ((Get-StartupState).Command -or (Test-Path -LiteralPath $shortcut)) { throw 'A startup entry or a Start menu entry "wintelefluxana" already exists on this machine; not touching it.' }
function Wait-TrayHealth([scriptblock]$Until, [int]$Seconds = 90) {
    # What the installed tray would show, from the real service: with the sensor source its tray.json names. The last look when -Until never holds.
    $set = Read-TraySettings -Path (Join-Path $trayDir 'tray.json'); $h = $null
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $st = Read-TrayStatusFile -Path (Join-Path $statusDir 'collector.json')
        $h = Get-TrayHealth -Records $st.Records -ServiceState "$((Get-Service $svc).Status)" -StatusFileExists $st.Exists -IntervalSeconds $set.IntervalSeconds -SensorSource $set.SensorSource
        if (& $Until $h) { break }
    }
    $h
}

function Test-TrayInstalled([switch]$AllUsers, [switch]$App, [switch]$StartupOff) {
    # Public files only administrators can change, a task that starts the tray for one user (or, -AllUsers, for each
    # member of Users at their own sign-in), not elevated. -App: no task, the startup items start the installed app's tray
    # (-StartupOff: they do not), and the Start menu opens it.
    $task = Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue; $entry = Get-StartupState; $link = Get-StartMenuEntry -Path $shortcut
    $m = Read-WtfManifest -Path $manifest
    if ($App) {
        $exe = Join-Path $appDir 'wintelefluxana.exe'
        Assert (-not $task -and @($m.scheduledTasks) -notcontains $trayTask) 'the tray still has a scheduled task, or the manifest records one'
        Assert ($entry.Command -ceq $(if ($StartupOff) { '' } else { "`"$exe`" tray --startup" })) "the startup entry is '$($entry.Command)'"
        Assert ($m.settings.trayStartup -is [bool] -and $m.settings.trayStartup -ne [bool]$StartupOff) "the manifest records trayStartup '$($m.settings.trayStartup)'"
        Assert ($link -and $link.Target -ieq $exe -and $link.Arguments -ceq 'open' -and $m.paths.startMenu -eq $shortcut) "the Start menu entry starts '$($link.Target)' $($link.Arguments), recorded as '$($m.paths.startMenu)'"
        $for = (Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json).startFor
        Assert ($for -ceq $(if ($AllUsers) { '*' } else { $me })) "tray.json says the tray starts for '$for'"
    } else {
    Assert ([bool]$task) 'no tray task'
    Assert (-not $entry.Command -and -not $link) "without the app there is a startup entry ($($entry.Command)) or a Start menu entry ($($link.Target))"
    $logon = if ($AllUsers) { 'Group' } else { 'Interactive' }
    Assert ($task.Principal.RunLevel -eq 'Limited' -and $task.Principal.LogonType -eq $logon) "tray task runs $($task.Principal.RunLevel)/$($task.Principal.LogonType), expected Limited/$logon"
    if ($AllUsers) {
        $gsid = (New-Object Security.Principal.NTAccount $task.Principal.GroupId).Translate([Security.Principal.SecurityIdentifier]).Value
        Assert ($gsid -eq 'S-1-5-32-545' -and -not $task.Principal.UserId) "tray task is for $($task.Principal.GroupId) ($gsid) / '$($task.Principal.UserId)', expected the Users group"
        Assert (-not @($task.Triggers | Where-Object { $_.UserId }).Count) 'the sign-in trigger names one user'
    }
    Assert (@($task.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' }).Count -eq 1) 'tray task does not start at sign-in'
    Assert ($task.Actions[0].Execute -like '*\conhost.exe' -and $task.Actions[0].Arguments -like '--headless *Start-Tray.ps1*') "tray task would open a console window: $($task.Actions[0].Execute) $($task.Actions[0].Arguments)"
    }
    foreach ($d in @($trayDir, $statusDir) + @(if ($App) { $appDir })) {
        $why = Find-TrayPathProblem -Path $d
        Assert (-not $why) "non-administrators could change ${d}: $why"
        $users = @((Get-Acl -LiteralPath $d).Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-545' -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) })
        Assert ($users.Count -ge 1) "Users cannot read $d"
    }
    foreach ($f in 'Start-Tray.ps1', 'Tray.psm1', 'Set-Collection.ps1', 'Invoke-TrayBenchmark.ps1', 'Invoke-TrayExport.ps1', 'Wtf.Common.psm1', 'HWiNFO.psm1', 'tray.json') { Assert (Test-Path (Join-Path $trayDir $f)) "$f missing" }
    $tj = Get-Content (Join-Path $trayDir 'tray.json') -Raw
    Assert ($tj -notmatch [regex]::Escape($telegrafPw) -and $tj -notmatch '(?i)password|token|secret') 'tray.json mentions a credential'
    # As the tray runs, without administrator rights: it reads these folders before it starts anything elevated from them
    # (until 1.13.1 the installer left the setup folder and the folder above closed, so Settings and Rescan were refused).
    foreach ($d in @($trayDir, ($tj | ConvertFrom-Json).setupDir) + @(if ($App) { $appDir })) {
        $why = Invoke-AsStandardUser { try { Find-TrayPathProblem -Path $d } catch { "cannot check: $_" } }
        Assert (-not $why) "the tray, not elevated, would refuse ${d}: $why"
    }
    Assert ($m.settings.tray -and $m.paths.trayDir -and ($App -or @($m.scheduledTasks) -contains $trayTask)) 'tray not recorded in the manifest'
    Assert (-not @(Get-ScheduledTask -TaskName 'wintelefluxana-tray-start-*' -ErrorAction SilentlyContinue).Count) 'the task that started the tray after the install was left behind'
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('wtf-lc-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$results = New-Object Collections.Generic.List[object]
function Test-Step([string]$Name, [scriptblock]$Body) {
    try { $d = & $Body; $ok = $true } catch { $ok = $false; $d = "$_" }
    $results.Add([pscustomobject]@{ Name = $Name; Passed = $ok; Detail = "$d" })
    if (-not $ok) { $tail = @(Get-ChildItem $work -Filter 'run-*.log' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime | Select-Object -Last 1 | ForEach-Object { Get-Content $_.FullName -Tail 25 }) -join "`n"; Write-CiError "Lifecycle: $Name" ("$d`n---- last installer output:`n$tail") }
    Write-Host ("[{0}] {1}{2}" -f $(if ($ok) { '+' } else { '-' }), $Name, $(if ($d) { " - $d" })) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}
function Test-Part([ValidateSet('install', 'capture', 'collector-refused', 'collector', 'collector-app')][string]$Name) {
    if ($Part -ne 'all') { return $Part -eq $Name }
    if ($CollectorPackage -or $Name -notlike 'collector*') { return $true }
    Write-Host "Part '$Name' did not run: pass -CollectorPackage and -AppPackage (wtf-collector-*.zip, wtf-app-*.zip)."; $false
}
function Assert([bool]$c, [string]$m) { if (-not $c) { throw $m } }
function Write-CiError([string]$Title, [string]$Text) {
    # GitHub annotations are readable without signing in (job logs are not), so failures are reported there too.
    if ($env:GITHUB_ACTIONS -ne 'true') { return }
    $enc = $Text.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A')
    if ($enc.Length -gt 3500) { $enc = $enc.Substring($enc.Length - 3500) }
    Write-Host "::error title=$($Title.Replace(',', ' ').Replace(':', ' '))::$enc"
}
# The benchmark table's exact columns in a generated dashboard.
$script:ExactColumns = { param($dir) $d = Get-Content (Join-Path $dir 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $p = @(@($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }) | Where-Object id -eq 803)[0]
    $p.targets[0].query -match '"fps_avg"' }
# A window that animates (WPF), for PresentMon to capture real frames from.
function Invoke-Installer([string[]]$Arguments, [switch]$WithPassword, [int]$ExpectExit = 0, [string]$From = (Join-Path $repo 'src'), [hashtable]$Lists = @{}) {
    # A child process, like a user running the script; the password reaches -Password as a SecureString through a
    # wrapper (a SecureString cannot be passed on a command line), from an environment variable set for this call only.
    $log = Join-Path $work ("run-{0}.log" -f ($results.Count + 1))
    if ($WithPassword) { $env:WTF_LC_PASSWORD = $telegrafPw }
    $env:WTF_LC_FROM = $From
    # Lists of sensor ids reach it through a file: a command line would not carry their quotes and backslashes unchanged.
    if ($Lists.Count) { $env:WTF_LC_LISTS = Join-Path $work 'lists.json'; $plain = @{}; foreach ($k in $Lists.Keys) { $plain[$k] = [string[]]@($Lists[$k] | ForEach-Object { "$_" }) }; [IO.File]::WriteAllText($env:WTF_LC_LISTS, (ConvertTo-Json -InputObject $plain -Compress), (New-Object Text.UTF8Encoding $false)) }
    # When each of the installer's own steps ("==> ...") began: where the time of a run goes is printed below.
    $clock = [Diagnostics.Stopwatch]::StartNew(); $marks = New-Object Collections.Generic.List[object]; $marks.Add(@('start', 0.0))
    $gaps = New-Object Collections.Generic.List[string]; $lineAt = 0.0      # and its longest silences
    try {
        $ErrorActionPreference = 'Continue'      # its stderr is output here; the exit code decides
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $wrapper @Arguments *>&1 |
            ForEach-Object {
                $gap = $clock.Elapsed.TotalSeconds - $lineAt; if ($gap -ge 3) { $gaps.Add(('{0:n0} s before "{1}"' -f $gap, ("$_".Trim() -replace '^(.{60}).*', '$1'))) }
                $lineAt = $clock.Elapsed.TotalSeconds
                if ("$_" -match '^==> (.{1,40})') { $marks.Add(@($Matches[1], $clock.Elapsed.TotalSeconds)) }; $_ } | Out-File -FilePath $log -Width 4096
        $code = $LASTEXITCODE
    }
    finally { Remove-Item Env:\WTF_LC_PASSWORD, Env:\WTF_LC_FROM, Env:\WTF_LC_LISTS -ErrorAction SilentlyContinue }
    Write-Host "    install.ps1 $($Arguments -join ' ')$(($Lists.Keys | Sort-Object | ForEach-Object { " -$_ ($(@($Lists[$_]).Count))" }) -join '') -> exit $code$(if ($ExpectExit -and $code -eq $ExpectExit) { ' (the failure this step tests)' })"
    $marks.Add(@('end', $clock.Elapsed.TotalSeconds))
    $slow = for ($i = 0; $i -lt $marks.Count - 1; $i++) { [pscustomobject]@{ Name = $marks[$i][0]; Seconds = $marks[$i + 1][1] - $marks[$i][1] } }
    Write-Host ("      {0:n0} s: {1}" -f $clock.Elapsed.TotalSeconds, (@($slow | Sort-Object Seconds -Descending | Select-Object -First 4 | ForEach-Object { '{0} {1:n0} s' -f $_.Name, $_.Seconds }) -join '; '))
    if ($gaps.Count) { Write-Host "        $($gaps -join '; ')" }
    # A deliberate failure's output is labelled, so the only unlabelled ERROR lines in a passing run's log are real ones.
    $prefix = if ($ExpectExit -and $code -eq $ExpectExit) { '      expected | ' } else { '      ' }
    if ($code -notin 0, 10) { Get-Content $log -Tail 15 | ForEach-Object { Write-Host "$prefix$_" } }
    $code
}

# ------------------------------------------------------------------ installer wrapper
$wrapper = Join-Path $work 'run-install.ps1'
[IO.File]::WriteAllText($wrapper, @"
`$h = @{}
for (`$i = 0; `$i -lt `$args.Count; `$i++) {
    `$k = "`$(`$args[`$i])".TrimStart('-')
    if (`$i + 1 -lt `$args.Count -and "`$(`$args[`$i + 1])" -notlike '-*') { `$v = `$args[`$i + 1]; if ("`$v" -in 'true', 'false') { `$v = "`$v" -eq 'true' } elseif (`$v -eq '(empty)') { `$v = '' }; `$h[`$k] = `$v; `$i++ } else { `$h[`$k] = `$true }
}
if (`$env:WTF_LC_LISTS) { foreach (`$p in ([IO.File]::ReadAllText(`$env:WTF_LC_LISTS) | ConvertFrom-Json).PSObject.Properties) { `$h[`$p.Name] = [string[]]@(`$p.Value | ForEach-Object { `$_ }) } }
if (`$env:WTF_LC_PASSWORD) { `$h.Password = ConvertTo-SecureString `$env:WTF_LC_PASSWORD -AsPlainText -Force }
& (Join-Path `$env:WTF_LC_FROM 'install.ps1') @h
exit `$LASTEXITCODE
"@, (New-Object Text.UTF8Encoding `$false))

# ------------------------------------------------------------------ downloads once for all installer runs
# The installer reads WTF_DOWNLOAD_CACHE (inherited by its child process) and checks a cached file
# exactly like a download (SHA-256, signature); without it every run downloads Telegraf again.
if (-not $env:WTF_DOWNLOAD_CACHE) {
    $env:WTF_DOWNLOAD_CACHE = Join-Path $work 'cache'
    [void][IO.Directory]::CreateDirectory($env:WTF_DOWNLOAD_CACHE)
    foreach ($n in 'telegraf', 'hwinfo-telegraf-plugin') {
        $dl = Save-WtfDependency -Name $n -Directory (Join-Path $work "fill-$n")
        Copy-Item -LiteralPath $dl.Download -Destination $env:WTF_DOWNLOAD_CACHE
    }
}

# ------------------------------------------------------------------ temporary InfluxDB 1.x (authentication on, like a real server)
$port = Get-FreeTcpPort; $url = "http://127.0.0.1:$port"
$exe = (Save-WtfDependency -Name influxdb -Directory (Join-Path $work 'dl')).Executable
$d = (Join-Path $work 'influx').Replace('\', '/')
$conf = Join-Path $work 'influxdb.conf'
[IO.File]::WriteAllText($conf, "reporting-disabled = true`nbind-address = ""127.0.0.1:$(Get-FreeTcpPort)""`n[meta]`n  dir = ""$d/meta""`n[data]`n  dir = ""$d/data""`n  wal-dir = ""$d/wal""`n[http]`n  bind-address = ""127.0.0.1:$port""`n  log-enabled = false`n  auth-enabled = true`n[logging]`n  level = ""warn""`n")
$influx = Start-Process -FilePath $exe -ArgumentList @('-config', "`"$conf`"") -PassThru -WindowStyle Hidden
try {
    $deadline = (Get-Date).AddSeconds(60)
    while ($true) { try { $null = Invoke-WebRequest -UseBasicParsing -Uri "$url/ping" -TimeoutSec 3; break } catch { if ((Get-Date) -gt $deadline) { throw 'InfluxDB did not start' }; Start-Sleep -Milliseconds 500 } }
    $adminPw = 'A' + [guid]::NewGuid().ToString('N'); $telegrafPw = 'T' + [guid]::NewGuid().ToString('N')
    $null = Invoke-InfluxQL -Url $url -Query "CREATE USER admin WITH PASSWORD '$adminPw' WITH ALL PRIVILEGES" -Post    # allowed while no user exists
    $adminH = New-InfluxHeaders -Major 1 -Username admin -Password $adminPw
    foreach ($q in 'CREATE DATABASE pcmetrics', "CREATE USER telegraf WITH PASSWORD '$telegrafPw'", 'GRANT ALL ON pcmetrics TO telegraf') { $null = Invoke-InfluxQL -Url $url -Query $q -Headers $adminH -Post }
    $noDataSec = '20'      # delivery checks that fail on purpose (no HWiNFO data on a runner); the installer first asks after 15 s
    $profilePath = Join-Path $PSScriptRoot 'fixtures\profiles\v1-rtx5090-amd.json'
    $base = @('-InfluxUrl', $url, '-InfluxVersion', '1', '-Database', 'pcmetrics', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out'), '-NonInteractive', '-Username', 'telegraf',
        '-Dashboards', 'Canvas,Full,AllPCs,Case', '-Tray', 'false')     # the tray is on by default; its own steps add it (and drop these last two)
    $uninstall = {
        param([string[]]$Arguments = @(), [string]$Log)
        # -Command, not -File: -File passes "-Confirm:$false" as a string, which a switch refuses.
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$(Join-Path $repo 'src\uninstall.ps1')' -Confirm:`$false $($Arguments -join ' '); exit `$LASTEXITCODE" *> (Join-Path $work $Log)
        $LASTEXITCODE
    }
    $kept = Join-Path $env:ProgramData 'wintelefluxana\kept-components.json'
    $sessions = Join-Path $env:ProgramData 'wintelefluxana\users'      # benchmarks run with administrator rights
    $report = Join-Path $env:ProgramData 'wintelefluxana\incidents\lifecycle-report.txt'
    $pmDir = Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'
    $output = Join-Path $env:ProgramData 'wintelefluxana\output'
    $nothingLeft = {
        Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue)) 'service still registered'
        Assert (-not (Test-Path $installDir)) "$installDir still exists"
        Assert (-not (Test-Path $manifest)) 'manifest still exists'
        Assert (-not (Test-Path $dataDir)) "$dataDir still exists ($(@(Get-ChildItem -LiteralPath $dataDir -Force -ErrorAction SilentlyContinue | ForEach-Object Name) -join ', ')): the next install would refuse it"
        Assert (-not (Test-Path 'HKLM:\SOFTWARE\wintelefluxana\Pc')) 'the PC''s chosen name or kept ID is still in the registry'
        Assert (-not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'tray task still registered'
        Assert (-not @(Get-ScheduledTask -TaskName 'wintelefluxana-tray-start-*' -ErrorAction SilentlyContinue).Count) 'a task that started the tray is still registered'
        Assert (-not (Get-StartupState).Command -and @((Get-Item -LiteralPath $approvedKey -ErrorAction SilentlyContinue).Property) -notcontains 'wintelefluxana') 'the startup entry, or what Task Manager wrote about it, is still there'
        Assert (-not (Test-Path -LiteralPath $shortcut)) 'the Start menu entry is still there'
        Assert (-not (Test-Path $trayDir) -and -not (Test-Path $statusDir)) 'tray folders still exist'
        Assert (-not (Test-Path $pmDir)) 'frame capture folder still exists'
        Assert (-not (Test-Path (Join-Path $env:ProgramFiles 'wintelefluxana\setup'))) 'the installer copy for the tray still exists'
        Assert (-not (Test-Path (Join-Path $env:ProgramData 'wintelefluxana\captures'))) 'benchmark captures still exist'
        Assert (-not (Test-Path (Join-Path $env:ProgramData 'wintelefluxana\diagnostics'))) 'diagnostics exports still exist'
        Assert (-not @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { "$($_.CommandLine)" -like '*\tray\Start-Tray.ps1*' }).Count) 'tray still running'
        Assert (-not (Test-Path $appDir) -and -not (Test-Path "$appDir.previous")) 'the app still exists'
        Assert (-not @(Get-AppProcess -AppDir $appDir).Count) 'the app still runs'
        Assert (-not (Test-Path $output)) 'the generated files in the data folder still exist'
        'nothing left'
    }
    # The later parts begin with an install of their own, as an earlier one would have left it: with the tray.
    $installForPart = {
        param([string[]]$More = @())
        $code = Invoke-Installer (@($base | Select-Object -SkipLast 2) + @('-Tray', '-TrayUser', $env:USERNAME, '-SkipVerify') + $More) -WithPassword
        Assert ($code -in 0, 10) "exit $code"
        Test-TrayInstalled
        "exit $code"
    }

    if (Test-Part 'install') {

    Test-Step 'refuses an install folder that holds files it did not create' {
        $foreign = Join-Path $env:SystemDrive ('wtf-lc-foreign-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '\telegraf')
        New-Item -ItemType Directory -Force -Path $foreign | Out-Null
        Set-Content -LiteralPath (Join-Path $foreign 'not-ours.txt') -Value 'keep me'
        try {
            $code = Invoke-Installer ($base + @('-InstallDir', $foreign, '-SkipVerify')) -WithPassword -ExpectExit 2
            Assert ($code -eq 2) "exit $code, expected 2"
            Assert ((Get-Content -LiteralPath (Join-Path $foreign 'not-ours.txt')) -eq 'keep me') 'foreign file touched'
            Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue)) 'service created anyway'
            Assert (-not (Test-Path $manifest)) 'manifest written anyway'
        } finally { Remove-Item -LiteralPath (Split-Path -Parent $foreign) -Recurse -Force -ErrorAction SilentlyContinue }
        'exit 2, nothing changed'
    }
    Test-Step 'failed verification rolls a fresh install back completely' {
        $code = Invoke-Installer ($base + @('-VerifyTimeoutSec', $noDataSec)) -WithPassword -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue)) 'service left behind'
        Assert (-not (Test-Path (Join-Path $installDir 'telegraf.exe'))) 'telegraf.exe left behind'
        Assert (-not (Test-Path $manifest)) 'manifest written for a failed install'
        $script:pcKept = Get-WtfPendingPc
        Assert ($pcKept -and $pcKept.Name -ceq (Get-WtfSystemName)) 'the ID it registered this PC with was not kept for the next try'
        'exit 4, nothing left but the ID this PC is registered with'
    }
    Test-Step 'install with -SkipVerify' {
        $code = Invoke-Installer ($base + @('-SkipVerify')) -WithPassword
        Assert ($code -in 0, 10) "exit $code"
        Assert ((Get-Service $svc).Status -eq 'Running') 'service not running'
        $cfg = Join-Path $dataDir 'telegraf.conf'
        Assert (Test-AdminOnlyAcl $cfg) 'telegraf.conf is readable by non-administrators'
        $trust = @(Find-ServiceTrustProblem -Path $installDir, $dataDir | Where-Object Scope -eq 'tree')
        Assert (-not $trust.Count) "files the SYSTEM service uses are changeable by non-administrators: $(($trust | ForEach-Object { "$($_.Path): $($_.Problem)" }) -join '; ')"
        Assert ((Get-Content $cfg -Raw) -notmatch '\$\{INFLUX_') 'placeholder left in the installed config'
        foreach ($sf in 'Watch-ConfigChanges.ps1', 'Sync-EventLog.ps1', 'EventLog.psm1') { Assert (Test-Path (Join-Path $installDir $sf)) "$sf not installed" }
        $m = Read-WtfManifest -Path $manifest
        Assert ($m -and @($m.services | ForEach-Object { $_.name }) -contains $svc) 'manifest missing or without the service'
        Assert ("$($m.settings.pcId)" -ceq $pcKept.Id -and -not (Get-WtfPendingPc)) "it did not go on with the ID of the failed try: '$($m.settings.pcId)', kept '$($pcKept.Id)', still kept '$((Get-WtfPendingPc).Id)'"
        # A remote install: this PC's own dashboard (host fixed) and the All PCs overview, ready to import.
        $pcDash = Get-Content (Join-Path $work 'out\dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $pcUid = 'wintelefluxana-pc-' + ([Net.Dns]::GetHostName().ToLowerInvariant() -replace '[^a-z0-9-]', '-')
        $pcUid = $pcUid.Substring(0, [Math]::Min(40, $pcUid.Length))
        $hv = $pcDash.templating.list | Where-Object name -eq 'host'
        Assert ($pcDash.uid -eq $pcUid -and $m.dashboardUid -eq $pcUid -and $hv.type -eq 'constant' -and $hv.query -eq [Net.Dns]::GetHostName()) "dashboard: uid $($pcDash.uid) (manifest $($m.dashboardUid)), host $($hv.type) '$($hv.query)'"
        Assert ((Get-Content (Join-Path $work 'out\overview.json') -Raw | ConvertFrom-Json).uid -eq 'wintelefluxana-overview2') 'no All PCs overview'
        "exit $code; this PC's own dashboard $pcUid and the All PCs overview"
    }
    Test-Step 'the service delivers its own metrics to InfluxDB' {
        $deadline = (Get-Date).AddSeconds(90); $n = 0
        while ((Get-Date) -lt $deadline -and -not $n) {
            Start-Sleep -Seconds 5
            $r = Invoke-InfluxQL -Url $url -Database pcmetrics -Headers $adminH -Query "SELECT count(""metrics_gathered"") FROM ""internal_agent"" WHERE time > now() - 5m"
            if ($r.series) { $n = $r.series[0].values[0][1] }
        }
        Assert ($n -gt 0) 'no internal_agent points within 90 s'
        "$n internal_agent points"
    }
    Test-Step 'upgrade with -SkipVerify keeps a backup' {
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out2'))
        Assert ($code -in 0, 10) "exit $code"
        Assert (@(Get-ChildItem (Join-Path $dataDir 'backups') -Directory -ErrorAction SilentlyContinue).Count -ge 1) 'no backup folder'
        Assert ((Get-Service $svc).Status -eq 'Running') 'service not running'
        "exit $code"
    }
    Test-Step 'upgrade adds the tray: public allow-listed status, read-only for users, a task that is not elevated' {
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-Tray', '-TrayUser', $env:USERNAME, '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-tray'))
        Assert ($code -in 0, 10) "exit $code"
        Test-TrayInstalled
        $sf = Join-Path $statusDir 'collector.json'
        # What the tray would show, from the real service writing to the real (test) InfluxDB.
        $h = Wait-TrayHealth { param($x) $x.Collector.State -eq 'Healthy' -and $x.InfluxDB.State -eq 'Healthy' }
        Assert ($h.Collector.State -eq 'Healthy') "collector: $($h.Collector.State) ($($h.Collector.Detail))"
        Assert ($h.InfluxDB.State -eq 'Healthy') "InfluxDB: $($h.InfluxDB.State) ($($h.InfluxDB.Detail))"
        $raw = Get-Content -LiteralPath $sf -Raw
        Assert ($raw -notmatch [regex]::Escape($telegrafPw) -and $raw -notmatch [regex]::Escape(":$port") -and $raw -notmatch '(?i)"host"|pcmetrics') 'the status file carries the host, the database, its address or a credential'
        "exit $code; collector $($h.Collector.Detail); InfluxDB $($h.InfluxDB.Detail)"
    }
    Test-Step 'failed upgrade rolls back to the previous running install' {
        $before = (Get-FileHash (Join-Path $dataDir 'telegraf.conf')).Hash
        $manifestBefore = (Get-FileHash $manifest).Hash
        # Distinctive settings the upgrade overwrites; the rollback must put exactly these back.
        & sc.exe description $svc 'lifecycle: custom description' | Out-Null
        & sc.exe failure $svc reset= 1234 actions= restart/7000/restart/8000 | Out-Null
        $svcBefore = Get-ServiceInfo $svc
        Assert ((@($svcBefore.FailureActions) -join ' ') -eq 'restart/7000 restart/8000') "test setup: recovery actions are '$($svcBefore.FailureActions -join ' ')'"
        $code = Invoke-Installer @('-Upgrade', '-NonInteractive', '-VerifyTimeoutSec', $noDataSec, '-Interval', '15s', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out3')) -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
        Assert ((Get-FileHash (Join-Path $dataDir 'telegraf.conf')).Hash -eq $before) 'config not restored'
        Assert ((Get-FileHash $manifest).Hash -eq $manifestBefore) 'install manifest changed'
        $diff = @(Compare-ServiceInfo -Expected $svcBefore -Actual (Get-ServiceInfo $svc))
        Assert (-not $diff.Count) "service settings not restored: $($diff -join '; ')"
        Assert (-not (Test-Path (Join-Path (Split-Path -Parent $manifest) 'install-transaction.json'))) 'transaction record left behind after a clean rollback'
        Test-TrayInstalled
        'exit 4; config, manifest, description, recovery actions and the tray restored; running'
    }
    Test-Step 'upgrade with -Tray false removes the tray, and -Tray adds it again' {
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-Tray', 'false', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-notray'))
        Assert ($code -in 0, 10) "exit $code"
        Assert (-not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'tray task left behind'
        Assert (-not (Test-Path $trayDir) -and -not (Test-Path $statusDir)) 'tray folders left behind'
        Assert ((Get-Content (Join-Path $dataDir 'telegraf.conf') -Raw) -notmatch 'outputs\.file') 'status output still configured'
        $m = Read-WtfManifest -Path $manifest
        Assert (-not $m.settings.tray -and @($m.scheduledTasks) -notcontains $trayTask) 'manifest still records the tray'
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-Tray', '-TrayUser', $env:USERNAME, '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-tray2'))
        Assert ($code -in 0, 10) "exit $code (adding it again)"
        Test-TrayInstalled
        'removed, then added again'
    }
    Test-Step 'folders that 1.13.1 left closed to users are repaired by an upgrade, without opening the collector''s folder' {
        foreach ($d in $setupDir, $rootDir) { Set-Acl -LiteralPath $d -AclObject (New-AdminOnlySecurity -Directory) }
        Assert ([bool](Invoke-AsStandardUser { try { Find-TrayPathProblem -Path $setupDir } catch { "$_" } })) 'test setup: the setup folder is not closed'
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-repair'))
        Assert ($code -in 0, 10) "exit $code"
        Test-TrayInstalled
        foreach ($d in $rootDir, $setupDir) {
            Assert (Invoke-AsStandardUser { try { [IO.File]::WriteAllText((Join-Path $d 'planted.txt'), 'x'); $false } catch { $true } }) "a user can write in $d"
        }
        foreach ($d in $installDir, $dataDir) { Assert (Invoke-AsStandardUser { try { $null = [IO.Directory]::GetFileSystemEntries($d); $false } catch { $true } }) "a user can list $d" }
        "exit $code; the tray can check its folders again; the collector's stay closed"
    }
    Test-Step 'benchmark from the tray: the tray runs an admin-only copy of the installer (not the checkout it ran from); refused from an unprotected folder; a timed session runs, stops itself, is saved and marked' {
        $bs = Join-Path $trayDir 'Invoke-TrayBenchmark.ps1'
        $mine = Get-TrayUserStore -DataRoot (Split-Path -Parent $manifest) -Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $outcome = Join-Path $mine 'tray-benchmark.json'
        # A refusal is reported on stderr too: judged by the exit code and the outcome file, not as an error here.
        $run = { param([string[]]$a) $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $bs @a *> (Join-Path $work "bench-$($results.Count)-$(Get-Random).log"); $LASTEXITCODE }
        $name = "lifecycle tray benchmark $(Get-Random)"
        $req = ConvertTo-TrayBenchmarkRequest -Request @{ name = $name; durationSeconds = 5 }
        # The installer ran from this checkout, which the runner's user can change: the tray records the admin-only copy
        # it made in <InstallRoot>\setup instead (a download or a checkout must never become what the tray runs elevated).
        $trayJson = Join-Path $trayDir 'tray.json'; $saved = [IO.File]::ReadAllText($trayJson)
        $setupDir = Join-Path $env:ProgramFiles 'wintelefluxana\setup'
        Assert (($saved | ConvertFrom-Json).setupDir -eq $setupDir) "tray setup folder: $(($saved | ConvertFrom-Json).setupDir), expected $setupDir"
        Assert ((Test-Path (Join-Path $setupDir 'install.ps1')) -and -not (Find-TrayPathProblem -Path $setupDir)) "$setupDir missing or not admin-only"
        Assert (-not (Test-Path (Join-Path $setupDir 'output'))) 'generated output was copied into the setup folder'
        try {
            # Pointed at the checkout: refused.
            $j = $saved | ConvertFrom-Json; $j.setupDir = (Join-Path $repo 'src')
            [IO.File]::WriteAllText($trayJson, ($j | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
            $code = & $run @('-Action', 'Start', '-Request', $req)
            Assert ($code -eq 1) "unprotected setup folder: exit $code"
            $o = Get-Content $outcome -Raw | ConvertFrom-Json
            Assert (-not $o.ok -and $o.message -like '*not protected*') "unprotected setup folder: $($o.message)"
            # From the setup folder the installer recorded: it runs.
            [IO.File]::WriteAllText($trayJson, $saved, (New-Object Text.UTF8Encoding $false))
            $code = & $run @('-Action', 'Start', '-Request', $req)
            $o = Get-Content $outcome -Raw | ConvertFrom-Json
            Assert ($code -eq 0 -and $o.ok) "timed session: exit $code, $($o.message)"
            $rec = Join-Path $mine "benchmarks\$($o.session)\session.json"
            Assert (-not (Test-Path (Join-Path $env:LOCALAPPDATA "wintelefluxana\benchmarks\$($o.session)"))) 'the session is in the profile'
            $bad = @(Find-ServiceTrustProblem -Path $mine -Ancestors); Assert (-not $bad.Count) "store not admin-only: $($bad | ForEach-Object { "$($_.Path): $($_.Problem)" })"
            $s = Get-Content $rec -Raw | ConvertFrom-Json
            Assert ($s.status -eq 'completed' -and $s.name -eq $name) "session $($s.status) / $($s.name)"
            $r = Invoke-InfluxQL -Url $url -Database pcmetrics -Headers $adminH -Query "SELECT count(""text"") FROM ""wtf_benchmark"" WHERE ""benchmark"" = '$name'"
            $n = if ($r.series) { $r.series[0].values[0][1] } else { 0 }
            Assert ($n -eq 2) "expected 2 benchmark markers (started, completed), found $n"
            $code = & $run @('-Action', 'Stop')
            Assert ($code -eq 1) "stop with nothing running: exit $code"
            Remove-Item (Split-Path -Parent $rec) -Recurse -Force
        } finally {
            [IO.File]::WriteAllText($trayJson, $saved, (New-Object Text.UTF8Encoding $false))
        }
        Assert (-not (Find-TrayPathProblem -Path $trayDir)) 'tray folder changed'
        'the tray runs the admin-only setup copy, not the checkout; refused from the checkout; 5 s session completed, saved, 2 markers'
    }
    Test-Step 'export diagnostics from the tray: made and checked in the admin-only store, readable by the tray''s account only, copied and verified by the tray; a request for the future is refused' {
        $xs = Join-Path $trayDir 'Invoke-TrayExport.ps1'
        $store = Join-Path $env:ProgramData 'wintelefluxana\diagnostics'
        $log = Join-Path $work "export-$(Get-Random).log"
        $run = { param([string[]]$a) $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $xs @a *> $log; $LASTEXITCODE }
        # Refused: an end in the future (the tray checks it too; this side never trusts the request).
        $future = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((@{ start = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'); end = [DateTime]::UtcNow.AddHours(1).ToString('yyyy-MM-ddTHH:mm:ssZ'); label = 'custom'; privacy = 'shareable'; id = 'f' * 32 } | ConvertTo-Json -Compress)))
        $code = & $run @('-Request', $future)
        Assert ($code -eq 1 -and (Get-Content $log -Raw) -match 'future') "future window: exit $code"
        $id = [guid]::NewGuid().ToString('N')
        $req = ConvertTo-TrayExportRequest -Request @{ start = [DateTime]::UtcNow.AddMinutes(-10); end = [DateTime]::UtcNow; label = 'last-30-min'; privacy = 'shareable'; id = $id }
        $code = & $run @('-Request', $req)
        $o = Read-TrayExportOutcome -DataRoot (Join-Path $env:ProgramData 'wintelefluxana') -Id $id
        Assert ($code -eq 0 -and $o -and $o.ok) "export: exit $code, $(if ($o) { $o.message } else { Get-Content $log -Raw })"
        Assert ((Split-Path -Parent "$($o.path)") -eq (Join-Path $store 'exports')) "published at $($o.path)"
        # Nothing in the profile from the elevated side; the store admin-only; the tray's account may read this ZIP and its outcome only.
        Assert (-not (Test-Path (Join-Path $env:LOCALAPPDATA 'wintelefluxana\tray-export.json'))) 'an outcome file in the profile'
        foreach ($d in $store, (Join-Path $store 'work'), (Join-Path $store 'exports'), (Join-Path $store 'tray')) { Assert (-not (Test-AdminOnlyAcl -Path $d -Explain)) "$d is not admin-only: $(Test-AdminOnlyAcl -Path $d -Explain)" }
        Assert (-not @(Get-ChildItem (Join-Path $store 'work') -Force).Count) 'the work folder was left'
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        foreach ($f in "$($o.path)", (Join-Path $store "tray\$id.json")) {
            $rules = @((Get-Acl -LiteralPath $f).Access | Where-Object { $_.AccessControlType -eq 'Allow' } | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value })
            Assert ($rules -contains $me -and $rules -notcontains 'S-1-5-32-545' -and $rules -notcontains 'S-1-1-0' -and $rules -notcontains 'S-1-5-11') "$f access: $($rules -join ', ')"
        }
        $mine = Join-Path $work 'my-exports'
        $zip = Copy-TrayExport -Source "$($o.path)" -Destination $mine -Sha256 "$($o.sha256)" -DataRoot (Join-Path $env:ProgramData 'wintelefluxana')
        $x = Join-Path $work 'export-unzipped'; Expand-Archive -LiteralPath $zip -DestinationPath $x -Force
        $mf = Get-Content (Join-Path $x 'manifest.json') -Raw | ConvertFrom-Json
        Assert ($mf.privacy -eq 'shareable' -and $mf.schemaVersion -eq 1 -and $mf.hwinfoResolution -eq 'raw') "manifest: privacy $($mf.privacy), schema $($mf.schemaVersion), resolution $($mf.hwinfoResolution)"
        $have = @($mf.measurements | Where-Object { $_.rows -gt 0 } | ForEach-Object name)
        foreach ($m in 'win_cpu', 'win_system', 'internal_agent') { Assert ($have -contains $m) "no rows for $m (have: $($have -join ', '))" }
        Assert (-not @($mf.measurements | Where-Object status -eq 'failed').Count) "failed: $(@($mf.measurements | Where-Object status -eq 'failed' | ForEach-Object { "$($_.name): $($_.failure)" }) -join '; ')"
        foreach ($f in $mf.files) { Assert ((Get-FileHash (Join-Path $x $f.name) -Algorithm SHA256).Hash -ieq $f.sha256) "hash mismatch for $($f.name)" }
        foreach ($f in Get-ChildItem $x -Recurse -File) { Assert ([IO.File]::ReadAllText($f.FullName) -notmatch [regex]::Escape($env:COMPUTERNAME)) "$($f.Name) holds the PC name" }
        Assert (Test-Path (Join-Path $x 'report.md')) 'no incident report'
        Remove-Item $mine, $x -Recurse -Force
        "shareable ZIP: $($have.Count) measurements with data, $(@($mf.files).Count) files; store admin-only; copy verified; future refused"
    }
    Test-Step 'tray for every user: a task for the Users group; elevated actions act for the account whose tray asked, in its profile when it approved, else in its store; back to one user' {
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-Tray', '-TrayAllUsers', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-tray-all'))
        Assert ($code -in 0, 10) "exit $code (tray for every user)"
        Test-TrayInstalled -AllUsers
        $m = Read-WtfManifest -Path $manifest
        Assert ($m.settings.trayAllUsers -and -not $m.settings.trayUser) "manifest: trayAllUsers $($m.settings.trayAllUsers), trayUser '$($m.settings.trayUser)'"
        # An upgrade without the flag keeps it.
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-tray-all2'))
        Assert ($code -in 0, 10) "exit $code (upgrade keeping it)"
        Test-TrayInstalled -AllUsers
        $bs = Join-Path $trayDir 'Invoke-TrayBenchmark.ps1'
        $mine = Get-TrayUserStore -DataRoot (Split-Path -Parent $manifest) -Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
        $outcome = Join-Path $mine 'tray-benchmark.json'
        $run = { param([string[]]$a) $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $bs @a *> (Join-Path $work "bench-all-$(Get-Random).log"); $LASTEXITCODE }
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $other = ($me -replace '-\d+$', '-') + '999999'
        $name = "lifecycle all-users benchmark $(Get-Random)"
        $req = ConvertTo-TrayBenchmarkRequest -Request @{ name = $name; durationSeconds = 5 }
        # No account named: refused, and there is no store to say so in.
        $before = if (Test-Path $outcome) { (Get-Item $outcome).LastWriteTimeUtc }
        $code = & $run @('-Action', 'Start', '-Request', $req)
        Assert ($code -eq 1) "no account: exit $code"
        Assert ($before -eq $(if (Test-Path $outcome) { (Get-Item $outcome).LastWriteTimeUtc })) 'an outcome was written for a request of nobody'
        # Another account's tray (a standard account; this administrator approved the prompt): it runs, kept in that
        # account's store, which only administrators can change and it can read; nothing is written in either profile.
        $store = Get-TrayUserStore -DataRoot (Split-Path -Parent $manifest) -Sid $other
        $code = & $run @('-Action', 'Start', '-Request', $req, '-User', $other)
        $o = Get-Content (Join-Path $store 'tray-benchmark.json') -Raw | ConvertFrom-Json
        Assert ($code -eq 0 -and $o.ok) "another account: exit $code, $($o.message)"
        $rec = Join-Path $store "benchmarks\$($o.session)\session.json"
        Assert ((Get-Content $rec -Raw | ConvertFrom-Json).status -eq 'completed') 'store session not completed'
        Assert ($before -eq $(if (Test-Path $outcome) { (Get-Item $outcome).LastWriteTimeUtc })) 'the outcome of this account changed'
        Assert (-not (Test-Path (Join-Path $env:LOCALAPPDATA "wintelefluxana\benchmarks\$($o.session)"))) 'the session is in this profile'
        $bad = @(Find-ServiceTrustProblem -Path $store -Ancestors) + @(Find-ServiceTrustProblem -Path $rec)
        Assert (-not $bad.Count) "store not admin-only: $($bad | ForEach-Object { "$($_.Path): $($_.Problem)" })"
        $reads = @((Get-Acl -LiteralPath $rec).Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $other -and $_.AccessControlType -eq 'Allow' })
        Assert ($reads.Count) 'the account cannot read its session'
        Remove-Item -LiteralPath $store -Recurse -Force
        # This account's tray asked and this account approved: it runs, saved in this account's store.
        $code = & $run @('-Action', 'Start', '-Request', $req, '-User', $me)
        $o = Get-Content $outcome -Raw | ConvertFrom-Json
        Assert ($code -eq 0 -and $o.ok) "own account: exit $code, $($o.message)"
        $rec = Join-Path $mine "benchmarks\$($o.session)\session.json"
        Assert ((Get-Content $rec -Raw | ConvertFrom-Json).status -eq 'completed') 'session not completed'
        Remove-Item (Split-Path -Parent $rec) -Recurse -Force
        # Back to one account.
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-Tray', '-TrayAllUsers', 'false', '-TrayUser', $env:USERNAME, '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-tray-one'))
        Assert ($code -in 0, 10) "exit $code (back to one user)"
        Test-TrayInstalled
        $m = Read-WtfManifest -Path $manifest
        Assert (-not $m.settings.trayAllUsers -and $m.settings.trayUser -eq $me) "manifest: trayAllUsers $($m.settings.trayAllUsers), trayUser '$($m.settings.trayUser)'"
        'Users-group task at each sign-in, kept by an upgrade; refused without an account; another account''s run kept in its admin-only store; ran for this one; back to one user'
    }
    Test-Step 'rescan from the tray''s setup folder: new devices get panels with no flag, the collector is not touched' {
        $setupDir = Join-Path $env:ProgramFiles 'wintelefluxana\setup'
        # The same PC with two devices added (synthetic): a WireView and a device no panel is made for.
        $p = Get-Content $profilePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $add = @(
            @{ Sensor = 'Thermal Grizzly WireView Pro II'; Reading = 'Pin 1 Current'; Field = 'current'; Unit = 'A' }
            @{ Sensor = 'Thermal Grizzly WireView Pro II'; Reading = 'Total Power'; Field = 'power'; Unit = 'W' }
            @{ Sensor = 'Acme FlowMeter X'; Reading = 'Coolant Flow'; Field = 'other'; Unit = 'l/h' }
            @{ Sensor = 'Acme FlowMeter X'; Reading = 'Coolant Temperature'; Field = 'temp'; Unit = [char]0x00B0 + 'C' })
        $p.Readings = @($p.Readings) + @($add | ForEach-Object { [pscustomobject]$_ })
        $newProfile = Join-Path $work 'profile-new-devices.json'
        [IO.File]::WriteAllText($newProfile, ($p | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding $false))
        $before = (Get-Process -Id (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId).StartTime
        # Compared with the profile the install kept: it says what came.
        $out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $setupDir 'rescan-hardware.ps1') -ProfilePath $newProfile -DashboardUpdate Copy *>&1) -join "`n"
        Assert ($LASTEXITCODE -eq 3) "exit $LASTEXITCODE (3: done, the files to be imported by hand)`: $out"
        Assert ($out -match 'New: Acme FlowMeter X' -and $out -match 'New: Thermal Grizzly WireView Pro II') "what came: $out"
        Assert ($out -match 'import') "no saved Grafana token: it should say what to import: $out"
        $d = Get-Content (Join-Path $setupDir 'output\dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $all = @($d.panels | ForEach-Object { $_; if ($_.PSObject.Properties['panels']) { $_.panels } } | Where-Object { $_.type -ne 'row' })
        $titles = @($all | ForEach-Object title)
        Assert ($titles -contains 'Acme FlowMeter X: other readings' -and $titles -contains 'Acme FlowMeter X: temperatures') "other devices: $(($titles | Where-Object { $_ -like 'Acme*' }) -join ', ')"
        Assert (@($all | Where-Object { $_.id -in 361, 362, 363 }).Count -eq 3) "WireView row: $(($all | Where-Object { $_.id -ge 361 -and $_.id -le 369 } | ForEach-Object title) -join ', ')"
        Assert (-not @($titles | Where-Object { $_ -like 'Thermal Grizzly*' }).Count) 'the WireView went to Other devices instead of its own row'
        Assert ((Get-Content (Join-Path $dataDir 'hardware-profile.json') -Raw) -match 'Acme FlowMeter X') 'the installed profile copy was not updated'
        # What it wrote in the setup folder is admin-only, so the tray still runs that folder.
        $trayProblem = Find-TrayPathProblem -Path $setupDir
        Assert (-not $trayProblem) "the tray would refuse the setup folder: $trayProblem"
        $after = (Get-Process -Id (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId).StartTime
        Assert ($after -eq $before) 'the collector was restarted'
        'WireView and an unknown device found with no flag: WireView row and Other devices panels; collector untouched'
    }
    Test-Step 'pause and resume from the tray: stopped, kept after a restart if asked, back as before, marked on the dashboard' {
        $sc = Join-Path $trayDir 'Set-Collection.ps1'
        $run = { param([string[]]$a) & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $sc @a *> (Join-Path $work "pause-$($results.Count).log"); $LASTEXITCODE }
        $before = Get-CimInstance Win32_Service -Filter "Name='$svc'"
        $code = & $run @('-Action', 'Pause'); Assert ($code -eq 0) "pause: exit $code"      # default: kept after a restart
        $now = Get-CimInstance Win32_Service -Filter "Name='$svc'"
        Assert ($now.State -eq 'Stopped') "service $($now.State) after pause"
        Assert ($now.StartMode -eq 'Manual') "start mode $($now.StartMode) (a pause outlasts a restart by default)"
        $p = Read-TrayCollectionState -Path (Join-Path $statusDir 'collection.json')
        Assert ($p.Paused -and $p.KeepAfterRestart) 'pause not recorded'
        Assert ((Get-TrayHealth -Records @() -ServiceState Stopped -Pause $p).Overall -eq 'Paused') 'tray would not show paused'
        $acl = Find-TrayPathProblem -Path $statusDir; Assert (-not $acl) "status folder after pause: $acl"
        Start-Sleep -Seconds 5
        $code = & $run @('-Action', 'Resume'); Assert ($code -eq 0) "resume: exit $code"
        $now = Get-CimInstance Win32_Service -Filter "Name='$svc'"
        Assert ($now.State -eq 'Running') "service $($now.State) after resume"
        Assert ($now.StartMode -eq $before.StartMode -and $now.DelayedAutoStart -eq $before.DelayedAutoStart) "start mode $($now.StartMode)/delayed $($now.DelayedAutoStart), was $($before.StartMode)/$($before.DelayedAutoStart)"
        # The marker comes from Telegraf itself (pause-marker input, every minute) once it runs again.
        $deadline = (Get-Date).AddSeconds(150); $n = 0
        while ((Get-Date) -lt $deadline -and -not $n) {
            Start-Sleep -Seconds 10
            $r = Invoke-InfluxQL -Url $url -Database pcmetrics -Headers $adminH -Query 'SELECT count("time_end") FROM "wtf_collection_pause"'
            if ($r.series) { $n = $r.series[0].values[0][1] }
        }
        Assert ($n -eq 1) "expected 1 pause marker in InfluxDB, found $n"
        Assert (-not (Read-TrayCollectionState -Path (Join-Path $statusDir 'collection.json')).Paused) 'pause record not closed'
        'paused (manual start), resumed (start mode restored), 1 marker'
    }
    Test-Step 'uninstall after the tray was used: its exports, benchmarks, folders and task go too' {
        $code = & $uninstall @('-NonInteractive') 'uninstall-tray.log'
        Assert ($code -eq 0) "exit $code"
        & $nothingLeft
    }
    Test-Step 'legacy migration: an install from before 1.0 (service "telegraf") is replaced with -MigrateLegacy, its password reused, then uninstalled' {
        # What releases before 2026-12 left: telegraf.exe and a generated config in C:\Program Files\Telegraf, run as the service "telegraf".
        $legacyDir = Join-Path $env:ProgramFiles 'Telegraf'
        Assert (-not (Test-Path $legacyDir) -and -not (Get-Service telegraf -ErrorAction SilentlyContinue)) 'test setup: a Telegraf install is already here'
        try {
            New-Item -ItemType Directory -Force -Path $legacyDir | Out-Null
            $tgExe = (Save-WtfDependency -Name telegraf -Directory (Join-Path $work 'dl-legacy')).Executable
            Copy-Item -LiteralPath $tgExe -Destination (Join-Path $legacyDir 'telegraf.exe')
            $lconf = Join-Path $legacyDir 'telegraf.conf'
            [IO.File]::WriteAllText($lconf, (@(
                "# telegraf.conf generated by wintelefluxana for $env:COMPUTERNAME on 2026-12-07T10:00:00"
                '[agent]', '  interval = "10s"', '  omit_hostname = false'
                '[[outputs.influxdb]]', "  urls = [""$url""]", '  database = "pcmetrics"', '  username = "telegraf"', "  password = ""$telegrafPw"""
                '[[inputs.cpu]]', '  percpu = false') -join "`n") + "`n")
            # Telegraf warns on stderr (strict environment variable handling): collected, not thrown.
            $null = & { $ErrorActionPreference = 'Continue'; & (Join-Path $legacyDir 'telegraf.exe') --service install --service-name telegraf --config $lconf 2>&1 }
            Start-Service telegraf
            Assert ((Get-Service telegraf).Status -eq 'Running') 'test setup: the legacy service did not start'
            # No -Password: the migration reuses the one in the legacy config.
            $code = Invoke-Installer @('-InfluxUrl', $url, '-InfluxVersion', '1', '-Database', 'pcmetrics', '-Username', 'telegraf', '-ProfilePath', $profilePath,
                '-OutputDir', (Join-Path $work 'out-legacy'), '-NonInteractive', '-MigrateLegacy', '-SkipVerify')
            Assert ($code -in 0, 10) "migration: exit $code"
            # No -Tray given: on by default for a new install when someone is signed in at the console.
            $console = "$((Get-CimInstance Win32_ComputerSystem).UserName)"
            Assert ([bool](Read-WtfManifest -Path $manifest).settings.tray -eq [bool]$console) "tray by default: $((Read-WtfManifest -Path $manifest).settings.tray), console user '$console'"
            Assert ((Get-Service $svc).Status -eq 'Running') "$svc not running after the migration"
            Assert (-not (Get-Service telegraf -ErrorAction SilentlyContinue)) 'the legacy service is still registered'
            Assert (-not (Test-Path $legacyDir)) "$legacyDir still exists (it held only Telegraf files)"
            $sec = Get-TelegrafSecret -ConfigPath (Join-Path $dataDir 'telegraf.conf')
            Assert ($sec.Kind -eq 'password' -and $sec.Value -eq $telegrafPw) 'the legacy password was not reused'
            Assert (@(Get-ChildItem (Join-Path $dataDir 'backups') -Directory -Filter 'legacy-*' | Where-Object { Test-Path (Join-Path $_.FullName 'telegraf.conf') }).Count -eq 1) 'no backup of the legacy config'
            # The new collector writes with the reused password.
            $deadline = (Get-Date).AddSeconds(60); $n = 0
            while ((Get-Date) -lt $deadline -and -not $n) {
                Start-Sleep -Seconds 5
                $r = Invoke-InfluxQL -Url $url -Database pcmetrics -Headers $adminH -Query 'SELECT count(*) FROM "internal_agent" WHERE time > now() - 1m'
                $n = if ($r.series) { 1 } else { 0 }
            }
            Assert $n 'no data from the migrated collector'
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$(Join-Path $repo 'src\uninstall.ps1')' -Confirm:`$false; exit `$LASTEXITCODE" *> (Join-Path $work 'uninstall-legacy.log')
            Assert ($LASTEXITCODE -eq 0 -and -not (Get-Service $svc -ErrorAction SilentlyContinue) -and -not (Test-Path $manifest)) "uninstall after the migration: exit $LASTEXITCODE"
        } finally {
            if (Get-Service telegraf -ErrorAction SilentlyContinue) { Stop-Service telegraf -Force -ErrorAction SilentlyContinue; & sc.exe delete telegraf | Out-Null }
            Remove-Item $legacyDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        'legacy service replaced, its password reused, its folder removed and its config backed up; data arriving; uninstalled'
    }
    }

    if (Test-Part 'capture') {
    Test-Step 'install for the frame capture and package steps' { & $installForPart }
    Test-Step 'frame capture: -FrameCapture installs Intel''s PresentMon admin-only and records it; a benchmark picks the busiest app without a game name and computes exact statistics (real frames where the machine presents any); kept by a plain upgrade' {
        $pmDir = Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'; $pmExe = Join-Path $pmDir 'PresentMon.exe'
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-FrameCapture', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc'))
        Assert ($code -in 0, 10) "exit $code"
        Assert (Test-Path $pmExe) "$pmExe missing"
        $sig = Get-AuthenticodeSignature $pmExe
        Assert ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match 'Intel Corporation') "signature: $($sig.Status) $($sig.SignerCertificate.Subject)"
        Assert (-not @(Find-ServiceTrustProblem -Path $pmDir | Where-Object Scope -eq 'tree').Count) 'PresentMon folder is not admin-only'
        $pin = Get-WtfDependency 'presentmon'
        $m = Read-WtfManifest -Path $manifest; $rec = $m.settings.frameCapture
        Assert ($rec.path -eq $pmExe -and $rec.version -eq $pin.version -and $rec.sha256 -eq "$($pin.sha256)".ToUpperInvariant() -and $rec.source -eq 'download') "manifest record: $($rec | ConvertTo-Json -Compress)"
        Assert ($m.settings.frameCaptureChoice -eq 'on' -and $m.settings.exactColumns) "manifest choice: $($m.settings.frameCaptureChoice), exactColumns $($m.settings.exactColumns)"
        Assert (& $script:ExactColumns (Join-Path $work 'out-fc')) 'dashboard without the exact columns'
        Copy-Item $pmExe (New-Item -ItemType Directory -Force (Join-Path $work 'pm-saved')).FullName      # a signed copy for the "already on this PC" step

        $bm = Join-Path $repo 'src\scripts'
        Import-Module (Join-Path $bm 'Benchmark.psm1') -Force
        Import-Module (Join-Path $bm 'FrameCapture.psm1') -Force
        # Physical: real frames of a test window, measured without a game name, only where this machine presents frames at
        # all. Hosted runners present none (no GPU): reported as NOT RUN, never as passed. tests\Invoke-FrameCaptureAcceptance.ps1.
        $accept = Join-Path $PSScriptRoot 'Invoke-FrameCaptureAcceptance.ps1'
        $probe = & $accept -Probe
        $physical = if ($probe.Frames -gt 0) {
            $acc = & $accept
            "physical: measured $($acc.App).exe without a game name, $($acc.Frames) frames, $($acc.FpsAvg) FPS"
        } else { "physical capture NOT RUN: no process presents frames on this machine (probe: PresentMon exit $($probe.ExitCode), Windows session $($probe.Session)); run tests\Invoke-FrameCaptureAcceptance.ps1 on a PC with a GPU" }
        Write-Host "    $physical"
        $ids = @()
        try {
            # Deterministic, everywhere: the real elevated pipeline (Start-Benchmark, the admin-only capture folder and its record,
            # Stop-Benchmark) reads a synthetic capture placed where PresentMon writes. Without a game name it must pick the app with
            # the most frames (not dwm, a desktop app with more), use its busiest stream only, and compute exact statistics.
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') -Name "lifecycle synthetic $(Get-Random)" -NoInflux *>&1
            $s = @(Get-BenchmarkSession -Active)[0]; if ($s) { $ids += $s.id }
            Assert ($s -and $s.capture -and $s.capture.version -eq $pin.version) "no capture started: $($s.capture | ConvertTo-Json -Compress)"
            $cap = Get-BenchmarkCapture -Id $s.id
            $crec = Read-BenchmarkCaptureRecord -Capture $cap
            $pmp = if ($crec) { Get-Process -Id $crec.pid -ErrorAction SilentlyContinue }
            Assert ($crec -and $crec.id -eq $s.id -and $pmp -and $pmp.Path -eq $cap.Exe) "capture record $($crec | ConvertTo-Json -Compress); PresentMon from $($pmp.Path), expected $($cap.Exe)"
            # PresentMon warns on stderr that other options are ignored (the session name is not): collected, not thrown.
            $null = & { $ErrorActionPreference = 'Continue'; & $cap.Exe --terminate_existing_session --session_name $cap.SessionName 2>&1 }
            if (-not $pmp.WaitForExit(15000)) { Stop-Process -Id $pmp.Id -Force }
            $rows = New-Object System.Collections.Generic.List[string]
            $rows.Add('Application,ProcessID,SwapChainAddress,Runtime,MsBetweenPresents')
            foreach ($x in 1..1000) { $rows.Add('wtf-frames.exe,4242,0x0000000000001000,DXGI,10.000') }   # the game's main window: 100 FPS
            foreach ($x in 1..200) { $rows.Add('wtf-frames.exe,4242,0x0000000000002000,DXGI,20.000') }    # a second swap chain of it
            foreach ($x in 1..150) { $rows.Add('otherapp.exe,5151,0x0000000000003000,DXGI,16.667') }      # another app, far fewer frames
            foreach ($x in 1..1500) { $rows.Add('dwm.exe,1000,0x0000000000004000,DXGI,8.000') }           # the desktop, most frames of all
            [IO.File]::WriteAllLines($cap.Csv, $rows)
            Assert (-not (Get-ProtectedFolderProblem -Path $cap.Directory)) "capture folder not admin-only: $(Get-ProtectedFolderProblem -Path $cap.Directory)"
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $s.id -NoInflux *>&1
            $r = (Get-BenchmarkSession -Id $s.id).results
            Assert ($r.exact -and $r.app -eq 'wtf-frames' -and $r.app_source -eq 'capture' -and -not $r.app_ambiguous) "exact $($r.exact), app '$($r.app)' ($($r.app_source)), ambiguous $($r.app_ambiguous); notes: $($r.notes)"
            Assert ([int]$r.frames -eq 1000 -and [double]$r.fps_avg -eq 100 -and [double]$r.frametime_p99_ms -eq 10 -and $r.capture_complete) "frames $($r.frames), fps $($r.fps_avg), p99 $($r.frametime_p99_ms), complete $($r.capture_complete)"
            Assert ("$($r.notes)" -match 'busiest \(1000 of 1200 frames\)') "no note about the second stream: $($r.notes)"
            # Afterwards, another recorded program: measured from the same capture, in place of the first result.
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $s.id -App otherapp -NoInflux *>&1
            $again = Get-BenchmarkSession -Id $s.id; $r = $again.results
            Assert ($again.status -eq 'completed' -and $r.app -eq 'otherapp' -and $r.app_source -eq 'chosen' -and [int]$r.frames -eq 150) "other program: $($again.status), app '$($r.app)' ($($r.app_source)), frames $($r.frames)"
            $frames = 'synthetic capture: wtf-frames.exe picked over dwm and otherapp, busiest stream, 1000 frames, 100 FPS; otherapp measured afterwards'

            # The storage budget: a capture whose CSV passes -MaxCaptureMB is ended by its watcher, and the results say so.
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') -Name "lifecycle budget $(Get-Random)" -MaxCaptureMB 10 -NoInflux *>&1
            $s = @(Get-BenchmarkSession -Active)[0]; if ($s) { $ids += $s.id }
            $cap = Get-BenchmarkCapture -Id $s.id
            $crec = Read-BenchmarkCaptureRecord -Capture $cap
            Assert ($crec -and $crec.maxMB -eq 10) "capture record: $($crec | ConvertTo-Json -Compress)"
            $pmp = Get-Process -Id $crec.pid -ErrorAction SilentlyContinue
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.AppendLine('Application,ProcessID,SwapChainAddress,Runtime,MsBetweenPresents')
            foreach ($x in 1..240000) { [void]$sb.AppendLine('wtf-frames.exe,4242,0x0000000000001000,DXGI,10.000') }   # about 12 MB
            [IO.File]::WriteAllText($cap.Csv, $sb.ToString())
            Assert ($pmp -and $pmp.WaitForExit(30000)) 'the watcher did not end the capture past its size budget'
            Assert (Test-Path (Join-Path $cap.Directory 'stopped.json')) 'no note of why the capture ended'
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $s.id -NoInflux *>&1
            $r = (Get-BenchmarkSession -Id $s.id).results
            Assert ($r.exact -and "$($r.capture_stopped)" -match 'size budget \(10 MB\)' -and -not $r.capture_complete -and "$($r.notes)" -match 'ended early') "budget: stopped '$($r.capture_stopped)', complete $($r.capture_complete), notes $($r.notes)"
            $frames += '; a capture past its 10 MB budget ended by its watcher and reported'
            # A session stopped by Stop-Benchmark: it stops its own PresentMon.
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') -Name "lifecycle stop $(Get-Random)" -NoInflux *>&1
            $s = @(Get-BenchmarkSession -Active)[0]; if ($s) { $ids += $s.id }
            Assert ($s -and $s.capture -and [bool](Get-Process -Id $s.capture.pid -ErrorAction SilentlyContinue)) "untimed capture not running: $($s.capture | ConvertTo-Json -Compress)"
            Assert ((Get-Process -Id $s.capture.pid).Path -eq (Join-Path $env:ProgramData "wintelefluxana\captures\$($s.id)\PresentMon.exe")) 'PresentMon does not run from the session''s capture folder'
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Status aborted -NoInflux *>&1
            Assert (-not (Get-Process -Id $s.capture.pid -ErrorAction SilentlyContinue)) 'PresentMon still running after Stop-Benchmark'
        } finally {
            foreach ($i in $ids) { Remove-Item (Join-Path (Get-BenchmarkSessionRoot) $i) -Recurse -Force -ErrorAction SilentlyContinue }
        }
        # A plain upgrade keeps the copy as it is (same file: not downloaded again).
        $hash = (Get-FileHash $pmExe).Hash
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc2'))
        Assert ($code -in 0, 10 -and (Get-FileHash $pmExe).Hash -eq $hash -and (& $script:ExactColumns (Join-Path $work 'out-fc2'))) "plain upgrade: exit $code, kept $(Test-Path $pmExe)"
        "installed and recorded (PresentMon $($pin.version)); $frames; stopped its own PresentMon; kept; $physical"
    }
    Test-Step 'untrusted session files: no program or capture path from them is used, no unrelated process is stopped, links are refused; one in the profile is used only when asked' {
        $bm = Join-Path $repo 'src\scripts'
        Import-Module (Join-Path $bm 'Benchmark.psm1') -Force
        $root = Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks'
        $marker = Join-Path $work 'planted-ran.txt'; $planted = Join-Path $work 'planted.cmd'
        Set-Content -LiteralPath $planted -Encoding ascii -Value "@echo ran > `"$marker`""
        $secret = Join-Path $work 'not-a-capture.csv'
        Set-Content -LiteralPath $secret -Encoding ascii -Value "Application,MsBetweenPresents`r`ngame.exe,10`r`ngame.exe,10`r`ngame.exe,10"
        $victim = Start-Process ping.exe -ArgumentList '-n', '120', '127.0.0.1' -PassThru -WindowStyle Hidden
        $id = '20200101-000000-tampered'; $link = '20200101-000001-link'; $target = Join-Path $work 'link-target'
        try {
            # A running session whose file names a program to run, a CSV to read, an ETW session to stop, and an unrelated process.
            $d = (New-Item -ItemType Directory -Force (Join-Path $root $id)).FullName
            [ordered]@{ schemaVersion = 3; id = $id; name = 'tampered'; status = 'running'; host = $env:COMPUTERNAME; game = $null; start = (Get-Date).AddSeconds(-30).ToUniversalTime().ToString('o')
                capture = @{ pid = $victim.Id; startUtc = $victim.StartTime.ToUniversalTime().ToString('o') }
                presentMon = @{ path = $planted; pid = $victim.Id; csv = $secret; sessionName = 'EventLog-System' }; results = $null; influx = $false } |
                ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $d 'session.json') -Encoding UTF8
            $text = [IO.File]::ReadAllText((Join-Path $d 'session.json'))
            $out = & { $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $id -NoInflux 2>&1 } | Out-String
            Assert ($out -match 'ImportFromProfile' -and -not (Test-Path (Join-Path (Get-BenchmarkSessionRoot) $id))) "a session from the profile was used without asking: $out"
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $id -ImportFromProfile -NoInflux *>&1
            $r = Get-BenchmarkSession -Id $id
            Assert ([IO.File]::ReadAllText((Join-Path $d 'session.json')) -ceq $text) 'the session in the profile was changed'
            Assert (-not (Test-Path $marker)) 'the program named in the session file ran'
            Assert (-not $victim.HasExited) 'an unrelated process named in the session file was stopped'
            Assert ($r.status -eq 'completed' -and -not $r.results.exact) "the CSV named in the session file was used: status $($r.status), exact $($r.results.exact)"
            # A session folder that is a junction: not found, and nothing written through it.
            New-Item -ItemType Directory -Force $target | Out-Null
            Set-Content -LiteralPath (Join-Path $target 'session.json') -Encoding UTF8 -Value "{`"id`":`"$link`",`"status`":`"running`",`"start`":`"2020-01-01T00:00:01Z`"}"
            New-Item -ItemType Junction -Path (Join-Path $root $link) -Target $target | Out-Null
            # Its refusal is an error from the child process: collected, not thrown here.
            $out = & { $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $link -NoInflux 2>&1 } | Out-String
            Assert ($out -match "No session '$link'") "a session through a junction was used: $out"
            Assert ((Get-Content -LiteralPath (Join-Path $target 'session.json') -Raw) -match 'running') 'the file behind the junction was changed'
        } finally {
            Stop-Process -Id $victim.Id -Force -ErrorAction SilentlyContinue
            if (Test-Path (Join-Path $root $link)) { [IO.Directory]::Delete((Join-Path $root $link)) }
            foreach ($x in $root, (Get-BenchmarkSessionRoot)) { Remove-Item (Join-Path $x $id) -Recurse -Force -ErrorAction SilentlyContinue }
        }
        'planted program not run, unrelated process untouched, planted CSV not read, junction refused'
    }
    Test-Step '2.0 setup window: its first look at this PC works without administrator rights, over an install with frame capture' {
        # Everything else here runs elevated, where no file is out of reach. runas's basic user has no administrator rights.
        Assert (Test-Path (Join-Path $env:ProgramFiles 'wintelefluxana\presentmon\PresentMon.exe')) 'this step needs an install with frame capture'
        # A -Local install has Grafana's database in the data folder, just as much out of reach.
        $db = Join-Path $env:ProgramData 'wintelefluxana\grafana\data\grafana.db'; $mine = -not (Test-Path (Join-Path $env:ProgramData 'wintelefluxana\grafana'))
        if ($mine) { $null = New-Item -ItemType File -Path $db -Force }
        $dir = (New-Item -ItemType Directory (Join-Path ([IO.Path]::GetTempPath()) "wtf-look-$([guid]::NewGuid().ToString('N'))")).FullName
        try {
            [IO.File]::WriteAllText("$dir\request.json", '{"schema":1,"operation":"state"}')
            [IO.File]::WriteAllText("$dir\look.cmd", "@powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $repo 'src\scripts\Invoke-Setup.ps1')`" < `"$dir\request.json`" > `"$dir\answer.txt`" 2>&1`r`n@echo done> `"$dir\done.txt`"`r`n")
            & runas.exe /trustlevel:0x20000 "cmd.exe /c $dir\look.cmd" | Out-Null
            $until = (Get-Date).AddSeconds(90); while (-not (Test-Path "$dir\done.txt") -and (Get-Date) -lt $until) { Start-Sleep -Milliseconds 500 }
            Assert (Test-Path "$dir\done.txt") "no answer (runas exit $LASTEXITCODE)"
            $text = Get-Content "$dir\answer.txt" -Raw; $a = @($text -split '\r?\n' | Where-Object { $_ -match '"type":"result"' })[-1] | ConvertFrom-Json
            Assert ($a.ok) "the window would say: $($a.message) $text"
            Assert (-not $a.data.elevated -and $a.data.needsAdministrator) "elevated $($a.data.elevated), needsAdministrator $($a.data.needsAdministrator)"
            'ran without administrator rights and says it needs them for this install'
        } finally {
            Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
            if ($mine) { Remove-Item (Join-Path $env:ProgramData 'wintelefluxana\grafana') -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
    Test-Step 'frame capture and failed upgrades: turning it off, or on, is rolled back with the rest' {
        $pmDir = Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'; $pmExe = Join-Path $pmDir 'PresentMon.exe'
        $fail = @('-Upgrade', '-NonInteractive', '-VerifyTimeoutSec', $noDataSec, '-Interval', '15s', '-ProfilePath', $profilePath)
        $hash = (Get-FileHash $pmExe).Hash; $mHash = (Get-FileHash $manifest).Hash
        $code = Invoke-Installer ($fail + @('-FrameCapture', 'false', '-OutputDir', (Join-Path $work 'out-fc-rb1'))) -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert ((Test-Path $pmExe) -and (Get-FileHash $pmExe).Hash -eq $hash) 'a failed upgrade that turned frame capture off did not put PresentMon back'
        Assert ((Get-FileHash $manifest).Hash -eq $mHash -and -not (Test-Path "$pmDir.previous")) 'manifest changed, or the folder kept for the rollback was left behind'
        # Off for real: removed, recorded as off; the dashboard keeps the exact columns for the earlier results.
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-FrameCapture', 'false', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc3'))
        $m = Read-WtfManifest -Path $manifest
        Assert ($code -in 0, 10 -and -not (Test-Path $pmDir) -and -not (Test-Path "$pmDir.previous")) "turning it off: exit $code, folder left $(Test-Path $pmDir)"
        Assert (-not $m.settings.frameCapture -and $m.settings.frameCaptureChoice -eq 'off') "manifest: $($m.settings.frameCapture | ConvertTo-Json -Compress), choice $($m.settings.frameCaptureChoice)"
        Assert (& $script:ExactColumns (Join-Path $work 'out-fc3')) 'the exact columns went with frame capture (earlier exact results would be hidden)'
        $mHash = (Get-FileHash $manifest).Hash
        $code = Invoke-Installer ($fail + @('-FrameCapture', '-OutputDir', (Join-Path $work 'out-fc-rb2'))) -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert (-not (Test-Path $pmDir) -and -not (Test-Path "$pmDir.previous")) 'a failed upgrade that turned frame capture on left PresentMon installed'
        Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'manifest changed by a failed upgrade'
        'off: rolled back (same file); off for real; on: rolled back (nothing left)'
    }
    Test-Step 'turned off stays off with PresentMon on this PC; turned on, the copy on this PC is used' {
        $pmDir = Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'; $pmExe = Join-Path $pmDir 'PresentMon.exe'
        $onPath = (New-Item -ItemType Directory -Force (Join-Path $work 'pm-on-path')).FullName
        Copy-Item (Join-Path $work 'pm-saved\PresentMon.exe') (Join-Path $onPath 'PresentMon.exe') -Force
        $oldPath = $env:PATH; $env:PATH = "$onPath;$env:PATH"       # the installer runs as a child process with this PATH
        try {
            $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc5'))
            Assert ($code -in 0, 10 -and -not (Test-Path $pmDir)) "plain upgrade with PresentMon on PATH turned frame capture back on: exit $code"
            Assert ((Read-WtfManifest -Path $manifest).settings.frameCaptureChoice -eq 'off') 'choice no longer off'
            $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-FrameCapture', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc6'))
            $rec = (Read-WtfManifest -Path $manifest).settings.frameCapture
            Assert ($code -in 0, 10 -and (Test-Path $pmExe)) "on again: exit $code"
            Assert ($rec.source -eq (Join-Path $onPath 'PresentMon.exe') -and $rec.sha256 -eq (Get-FileHash $pmExe).Hash) "record: $($rec | ConvertTo-Json -Compress)"
        } finally { $env:PATH = $oldPath }
        'stayed off; on again from the copy on PATH (recorded as its source)'
    }
    Test-Step 'uninstall keeping frame capture and reports: the rest removed, what is kept recorded' {
        Assert (Test-Path $pmDir) 'frame capture is not installed at this point (test order changed?)'
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $report) | Out-Null; Set-Content -LiteralPath $report -Value 'kept'
        $session = Join-Path $sessions 'S-1-5-21-1-2-3-1001\benchmarks\lifecycle\session.json'      # the steps before removed theirs
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $session) | Out-Null; Set-Content -LiteralPath $session -Value 'kept'
        $code = & $uninstall @('-KeepFrameCapture', '-KeepReports') 'uninstall-keep.log'
        Assert ($code -eq 0) "exit $code"
        Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue) -and -not (Test-Path $installDir) -and -not (Test-Path $manifest)) 'wintelefluxana itself not removed'
        Assert ((Test-Path (Join-Path $pmDir 'PresentMon.exe')) -and (Test-Path $report)) 'frame capture or the report not kept'
        Assert (Test-Path $session) 'the benchmark sessions (local history) were not kept'
        $rec = Read-KeptRecord -Path $kept
        Assert ($rec -and (@($rec.kept) -join ',') -eq 'frameCapture,localData,reports') "record: $(if ($rec) { $rec | ConvertTo-Json -Compress })"
        Assert (Test-AdminOnlyAcl $kept) 'the record is writable by non-administrators'
        'service, program files and manifest gone; frame capture, benchmark sessions and reports kept and recorded'
    }
    Test-Step 'a new install takes over what an uninstall kept' {
        # With the tray this time, so the ownership steps below have its task to check.
        $code = Invoke-Installer (@($base | Select-Object -SkipLast 2) + @('-Tray', '-TrayUser', $env:USERNAME, '-SkipVerify')) -WithPassword
        Assert ($code -in 0, 10) "exit $code"
        Assert (-not (Test-Path $kept)) 'the record of kept parts is still there'
        Assert ((Get-Service $svc).Status -eq 'Running' -and (Read-WtfManifest -Path $manifest)) 'not installed'
        "exit $code; record gone"
    }
    # ---- a Windows Installer package's folder: a copy of src with the permissions and the record an installed package has
    $pkgState = { @(Get-Item -LiteralPath $pkgDir) + @(Get-ChildItem -LiteralPath $pkgDir -Recurse -Force) | ForEach-Object {
            "$($_.FullName)|$((Get-Acl -LiteralPath $_.FullName).Sddl)|$(if (-not $_.PSIsContainer) { (Get-FileHash -LiteralPath $_.FullName).Hash })" } }
    $setRecord = {
        New-Item -Path $pkgKey -Force | Out-Null
        foreach ($v in @{ InstallFolder = "$pkgDir\"; Version = Get-WtfVersion; ProductCode = '{0F6B1D2A-1111-4222-8333-ABCDEF012345}' }.GetEnumerator()) { Set-ItemProperty -Path $pkgKey -Name $v.Key -Value $v.Value }
    }
    $fromPackage = @('-Upgrade', '-NonInteractive', '-ProfilePath', $profilePath)      # no -OutputDir: the default is under test
    Test-Step 'upgrade from an installed package that fails: the setup folder and the tray are as before, the package''s folder untouched' {
        Assert (-not (Test-Path $pkgDir) -and -not (Test-Path $pkgKey)) 'test setup: a package is already here'
        Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $pkgDir -Recurse
        Remove-Item -LiteralPath (Join-Path $pkgDir 'output') -Recurse -Force -ErrorAction SilentlyContinue
        $why = New-PublicReadDirectory -Path $pkgDir
        Assert (-not $why) "test setup: $why"
        & $setRecord
        $script:pkgBefore = & $pkgState
        $setupBefore = (Get-FileHash (Join-Path $setupDir 'install.ps1')).Hash; $trayBefore = [IO.File]::ReadAllText((Join-Path $trayDir 'tray.json'))
        $code = Invoke-Installer ($fromPackage + @('-VerifyTimeoutSec', $noDataSec)) -From $pkgDir -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert ((Get-FileHash (Join-Path $setupDir 'install.ps1')).Hash -eq $setupBefore) 'the setup folder was not put back'
        Assert (-not @(Get-ChildItem $rootDir -Directory | Where-Object Name -Match '^setup\.').Count) 'a setup.old-* or setup.new-* folder was left'
        Assert ([IO.File]::ReadAllText((Join-Path $trayDir 'tray.json')) -eq $trayBefore) 'tray.json not restored'
        Test-TrayInstalled
        Assert ((Get-Service $svc).Status -eq 'Running') 'service not running again'
        Assert (-not (Compare-Object $pkgBefore (& $pkgState))) 'the package''s folder changed'
        'exit 4; setup folder, tray and service as before'
    }
    Test-Step 'upgrade from an installed package without the tray: the earlier setup folder is removed; generated files are in the data folder' {
        $code = Invoke-Installer ($fromPackage + @('-SkipVerify', '-Tray', 'false')) -From $pkgDir
        Assert ($code -in 0, 10) "exit $code"
        Assert (-not (Test-Path $setupDir)) 'the setup folder is still there'
        Assert (-not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'tray task left behind'
        foreach ($n in 'dashboard.json', 'overview.json') { Assert (Invoke-AsStandardUser { try { $null = [IO.File]::ReadAllText((Join-Path $output $n)); $true } catch { $false } }) "a browser that is not elevated cannot read $n to import it" }
        foreach ($n in 'telegraf.conf', 'hardware-profile.json') {
            Assert (Test-Path (Join-Path $output $n)) "no $n in $output"
            Assert (Invoke-AsStandardUser { try { $null = [IO.File]::ReadAllText((Join-Path $output $n)); $false } catch { $true } }) "every user can read $n"
        }
        Assert (-not (Compare-Object $pkgBefore (& $pkgState))) 'the package''s folder changed'
        "exit $code"
    }
    Test-Step 'upgrade from an installed package with the tray, after a run that was killed: the tray runs the package''s installer; a rescan from it writes in the data folder' {
        # A killed run: the setup folder moved aside, nothing committed or rolled back.
        $old = Join-Path $rootDir 'setup.old-0123abcd'
        Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $old -Recurse
        $code = Invoke-Installer ($fromPackage + @('-SkipVerify', '-Tray', '-TrayUser', $env:USERNAME)) -From $pkgDir
        Assert ($code -in 0, 10) "exit $code"
        Assert (-not (Test-Path $old) -and -not (Test-Path $setupDir)) 'an earlier setup folder is still there'
        Assert ((Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json).setupDir -eq $pkgDir) 'the tray does not use the package''s folder'
        Test-TrayInstalled
        Remove-Item -LiteralPath (Join-Path $output 'dashboard.json')
        $out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pkgDir 'rescan-hardware.ps1') -ProfilePath $profilePath -DashboardUpdate Copy *>&1) -join "`n"
        Assert ($LASTEXITCODE -eq 3 -and (Test-Path (Join-Path $output 'dashboard.json'))) "rescan: exit $LASTEXITCODE (3: done, the files to be imported by hand)`: $out"
        Assert (-not (Compare-Object $pkgBefore (& $pkgState))) 'the package''s folder changed'
        "exit $code; tray and rescan use $pkgDir"
    }
    Test-Step 'refused with nothing changed: another copy on a PC with the package (exit 6), an older version (exit 7)' {
        $state = { (Get-FileHash $manifest).Hash; (Get-FileHash (Join-Path $dataDir 'telegraf.conf')).Hash; (Get-Process -Id (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId).StartTime.Ticks; Test-Path $setupDir }
        $before = (& $state) -join '|'
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-refused')) -ExpectExit 6
        Assert ($code -eq 6) "a checkout on a PC with the package: exit $code, expected 6"
        $older = Join-Path $work 'older'; Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $older -Recurse
        [IO.File]::WriteAllText((Join-Path $older 'VERSION'), "0.0.1`n")
        Remove-Item -Path $pkgKey -Recurse       # without the package: only the version is in the way
        try {
            $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-refused')) -From $older -ExpectExit 7
            Assert ($code -eq 7) "an older version: exit $code, expected 7"
        } finally { & $setRecord }
        Assert (((& $state) -join '|') -eq $before) 'something changed'
        Assert (-not (Test-Path (Join-Path $work 'out-refused'))) 'files were generated'
        'exit 6 and 7; config, manifest and the running service as before'
    }
    Test-Step 'a manifest that non-administrators can change is refused before anything is removed' {
        $acl = Get-Acl -LiteralPath $manifest
        $open = Get-Acl -LiteralPath $manifest
        $open.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Modify', 'Allow')))
        Set-Acl -LiteralPath $manifest -AclObject $open
        try {
            $code = & $uninstall @('-RemoveData') 'uninstall-unprotected.log'
            $log = (Get-Content -LiteralPath (Join-Path $work 'uninstall-unprotected.log') -Raw) -replace '\s+', ' '
            Assert ($code -eq 1 -and $log -match 'can be changed by non-administrators') "exit $code"
            Assert ((Get-Service $svc).Status -eq 'Running' -and (Test-Path $installDir) -and (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'something was removed'
        } finally { Set-Acl -LiteralPath $manifest -AclObject $acl }
        Assert (Test-AdminOnlyAcl $manifest) 'the manifest ACL was not restored'
        'refused with exit 1; service, program files and tray task still there'
    }
    Test-Step 'uninstall after an interrupted one, with a same-named task that runs another program: finishes, keeps that task; then the uninstaller again removes what was kept' {
        # A task named like the tray's that now runs something else is not wintelefluxana's: kept, with the reason.
        Unregister-ScheduledTask -TaskName $trayTask -Confirm:$false
        $other = New-ScheduledTask -Action (New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\notepad.exe')) -Principal (New-ScheduledTaskPrincipal -UserId 'S-1-5-18')
        Register-ScheduledTask -TaskName $trayTask -InputObject $other | Out-Null
        # An earlier uninstall stopped after removing the service: this run finds the manifest and finishes.
        Stop-Service $svc -Force; & sc.exe delete $svc | Out-Null
        try {
            $code = & $uninstall @('-NonInteractive', '-KeepReports') 'uninstall-keep2.log'
            $log = (Get-Content -LiteralPath (Join-Path $work 'uninstall-keep2.log') -Raw) -replace '\s+', ' '
            Assert ($code -eq 0 -and (Test-Path $report) -and (@((Read-KeptRecord -Path $kept).kept) -join ',') -eq 'localData,reports') "first run: exit $code"
            Assert (-not (Test-Path $installDir) -and -not (Test-Path $manifest) -and -not (Test-Path $trayDir)) 'the interrupted uninstall was not finished'
            Assert ((Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue) -and $log -match "Kept scheduled task '$trayTask' runs .*notepad\.exe") 'the other program''s task was removed, or no reason given'
        } finally { Unregister-ScheduledTask -TaskName $trayTask -Confirm:$false -ErrorAction SilentlyContinue }
        $code = & $uninstall @() 'uninstall-again.log'
        Assert ($code -eq 0) "second run: exit $code"
        Assert (-not (Test-Path $report) -and (Test-Path $sessions) -and (@((Read-KeptRecord -Path $kept).kept) -join ',') -eq 'localData') 'the kept report is still there, or the local history is not kept'
        $code = & $uninstall @('-RemoveData') 'uninstall-data.log'
        Assert ($code -eq 0 -and -not (Test-Path $sessions) -and -not (Test-Path $kept)) "with -RemoveData: exit $code, or the benchmark sessions or the record are still there"
        $code = & $uninstall @() 'uninstall-nothing.log'
        Assert ($code -eq 0 -and (Get-Content -LiteralPath (Join-Path $work 'uninstall-nothing.log') -Raw) -match 'No wintelefluxana installation found') "last run (nothing left): exit $code"
        'finished after the interruption; the other task kept with its reason; kept report removed by a second run, benchmark sessions by one with -RemoveData; one more finds nothing and exits 0'
    }
    Test-Step 'nothing of the install is left' { & $nothingLeft }
    Test-Step 'uninstalling left the package''s folder to Windows Installer' {
        try { Assert (-not (Compare-Object $pkgBefore (& $pkgState))) 'the package''s folder changed' }
        finally { Remove-Item -Path $pkgKey -Recurse -Force; Remove-Item -LiteralPath $pkgDir -Recurse -Force }
        'untouched; then removed by this test'
    }
    }

    if ((Test-Part 'collector-refused') -or (Test-Part 'collector') -or (Test-Part 'collector-app')) {
        # ---- 2.0 pre-release: the collector (-SensorSource), on the real 1.x install above ----
        # The CI package is a development build: neither pinned in dependencies.json nor signed, so it installs only
        # with -AllowUntrustedCollector. A second package that differs only in its manifest shows which one is in place.
        $ProgressPreference = 'SilentlyContinue'      # Expand-Archive is many times slower with the progress bar in 5.1
        $pkg = Join-Path $work 'collector-pkg'
        Expand-Archive -LiteralPath $CollectorPackage -DestinationPath $pkg
        $pkg2 = Join-Path $work 'collector-pkg2'
        Copy-Item -LiteralPath $pkg -Destination $pkg2 -Recurse
        $m2 = Join-Path $pkg2 'collector-manifest.json'
        [IO.File]::WriteAllText($m2, ([IO.File]::ReadAllText($m2) -replace '"commit": "([^"]*)"', '"commit": "$1-lc2"'), (New-Object Text.UTF8Encoding $false))
        $pkgSha = (Get-FileHash -LiteralPath (Join-Path $pkg 'collector-manifest.json') -Algorithm SHA256).Hash.ToLower()
        $cdir = Join-Path $installDir 'collector'
        $installRoot = Split-Path -Parent $installDir
        $c20 = @('-NonInteractive', '-SkipVerify')       # no -ProfilePath: the collector scans the runner
        $pcName = [Net.Dns]::GetHostName()
        $uid1x = Get-PcDashboardUid $pcName; $uid20 = Get-PcDashboardUid $pcName -Sensor
        $readLog = { (Get-Content -LiteralPath (Join-Path $work ("run-{0}.log" -f ($results.Count + 1))) -Raw) -replace '\s+', ' ' }     # this step's last installer run
        # A failure inside the transaction, after the collector step and with the new service running: the delivery check
        # with a limit that ends before the first readings can arrive (exit 4), so everything is rolled back.
        $withLateFailure = {
            param([string[]]$Arguments, [hashtable]$Lists = @{})
            $code = Invoke-Installer (@($Arguments | Where-Object { $_ -ne '-SkipVerify' }) + @('-VerifyTimeoutSec', '1')) -ExpectExit 4 -Lists $Lists
            $said = & $readLog
            Assert ($code -ne 4 -or ($said -match 'Verifying that new data reaches InfluxDB' -and $said -match 'Rolling back')) 'it failed before the delivery check, so this was not the rollback to test'
            $code
        }
        $noLeftovers = {
            Assert (-not (Test-Path "$cdir.previous")) 'the collector folder kept for a rollback was left behind'
            Assert (-not @(Get-ChildItem -LiteralPath $installRoot -Directory -Filter 'collector.staging-*' -ErrorAction SilentlyContinue).Count) 'a collector staging folder was left behind'
            Assert (-not (Test-Path "$appDir.previous")) 'the app folder kept for a rollback was left behind'
            Assert (-not @(Get-ChildItem -LiteralPath $installRoot -Directory -Filter 'app.staging-*' -ErrorAction SilentlyContinue).Count) 'an app staging folder was left behind'
        }
        # The app, on a 1.x install: it does not depend on the sensor source. Unsigned like the collector.
        $appPkg = Join-Path $work 'app-pkg'
        Expand-Archive -LiteralPath $AppPackage -DestinationPath $appPkg
        $appSha = { param($dir) Get-TestManifestSha256 $dir app }
        $toApp = @('-Upgrade', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-app'))
        $failLate = @('-VerifyTimeoutSec', $noDataSec, '-Interval', '15s')       # no HWiNFO data arrives: fails after the app and tray steps
    }
    if (Test-Part 'collector-refused') {
        Test-Step 'install for the refused and failed 2.0 upgrades' { & $installForPart @('-FrameCapture') }
        Test-Step '2.0: a collector package the installer does not accept is refused before anything is touched' {
            $bad = Join-Path $work 'collector-bad'
            New-Item -ItemType Directory -Force -Path $bad | Out-Null
            Set-Content -LiteralPath (Join-Path $bad 'collector-manifest.json') -Value '{"schemaVersion":1,"name":"wtf-collector"}'
            $mHash = (Get-FileHash $manifest).Hash
            $code = Invoke-Installer (@('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $bad, '-AllowUntrustedCollector', '-OutputDir', (Join-Path $work 'out-c20-bad')) + $c20) -ExpectExit 2
            Assert ($code -eq 2) "exit $code, expected 2"
            Assert ((Get-Service $svc).Status -eq 'Running') 'the refused package stopped the service'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'the refused package changed the manifest'
            Assert (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')) 'the refused package removed the 1.x plugin'
            'refused before anything was touched: exit 2, service still running, manifest and plugin unchanged'
        }
        Test-Step 'a first -Local install that may not ask for a Grafana password is refused at once instead of waiting' {
            Assert (-not (Test-Path (Join-Path $env:ProgramData 'wintelefluxana\grafana\data\grafana.db'))) 'this machine has a local Grafana already'
            $mHash = (Get-FileHash $manifest).Hash
            $code = Invoke-Installer @('-Local', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-local-nopw')) -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match 'pass -GrafanaAdminPassword, or -GrafanaAnonymous') "exit $code, or another reason than the password"
            Assert ((Get-Service $svc).Status -eq 'Running' -and (Get-FileHash $manifest).Hash -eq $mHash) 'the refused install changed something'
            'exit 2, naming -GrafanaAdminPassword and -GrafanaAnonymous; nothing changed'
        }
        Test-Step '2.0: an intact package that is neither pinned nor signed is refused without -AllowUntrustedCollector' {
            $mHash = (Get-FileHash $manifest).Hash
            $code = Invoke-Installer (@('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $pkg, '-OutputDir', (Join-Path $work 'out-c20-untrusted')) + $c20) -ExpectExit 2
            Assert ($code -eq 2) "exit $code, expected 2"
            Assert ((Get-Service $svc).Status -eq 'Running') 'the refused package stopped the service'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'the refused package changed the manifest'
            Assert (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')) 'the refused package removed the 1.x plugin'
            Assert (-not (Test-Path $cdir)) 'the refused package was installed'
            & $noLeftovers
            'exit 2: not pinned, not signed, no opt-in; nothing changed'
        }
        Test-Step '2.0: a hardware profile of the other generation is refused, -GenerateOnly runs no collector, -WhatIf copies and runs none' {
            $mHash = (Get-FileHash $manifest).Hash; $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId
            $to20 = @('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $pkg, '-AllowUntrustedCollector')
            $code = Invoke-Installer (@($to20) + @('-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-c20-p1')) + $c20) -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match 'is a 1\.x one .*Nothing was changed') "a 1.x profile with -SensorSource: exit $code"
            $example = Join-Path $repo 'examples\sensor-profile-lhm.json'
            $gen = @('-GenerateOnly', '-InfluxUrl', $url, '-InfluxVersion', '1', '-NonInteractive')
            $code = Invoke-Installer ($gen + @('-ProfilePath', $example, '-OutputDir', (Join-Path $work 'out-c20-p2'))) -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match 'is a 2\.0 one') "a 2.0 profile without -SensorSource: exit $code"
            $code = Invoke-Installer ($gen + @('-SensorSource', 'lhm', '-OutputDir', (Join-Path $work 'out-c20-g0'))) -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match '-GenerateOnly does not run the collector') "-GenerateOnly without a profile: exit $code"
            $genDir = Join-Path $work 'out-c20-g1'
            $code = Invoke-Installer ($gen + @('-SensorSource', 'lhm', '-ProfilePath', $example, '-OutputDir', $genDir))
            Assert ($code -eq 0) "-GenerateOnly with a 2.0 profile: exit $code"
            Assert ((Get-Content (Join-Path $genDir 'dashboard.json') -Raw) -match 'wtf_sensor' -and (Get-Content (Join-Path $genDir 'telegraf.conf') -Raw) -match 'alias = "wtf"') '-GenerateOnly did not write the 2.0 files'
            $code = Invoke-Installer (@($to20) + @('-WhatIf', '-OutputDir', (Join-Path $work 'out-c20-plan')) + $c20)
            Assert ($code -eq 0 -and (& $readLog) -match "scan this PC's sensors with the collector") "-WhatIf: exit $code"
            Assert (-not (Test-Path (Join-Path $work 'out-c20-plan\dashboard.json'))) '-WhatIf wrote a dashboard without a scan'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash -and (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId -eq $servicePid) 'the manifest or the service changed'
            Assert (-not (Test-Path $cdir)) 'a collector was installed'
            & $noLeftovers
            'both refused with exit 2; -GenerateOnly needs a 2.0 profile and writes from it; -WhatIf only lists the scan'
        }
        Test-Step '2.0: -Upgrade without -SensorSource changes a 1.x install to the collector with HWiNFO, and leaves one that 2.0 recorded on the plugin (-WhatIf)' {
            $plan = @('-Upgrade', '-WhatIf', '-CollectorDir', $pkg, '-OutputDir', (Join-Path $work 'out-c20-default')) + $c20
            $said = 'HWiNFO, through the 2\.0 collector'
            $kept = [IO.File]::ReadAllBytes($manifest)
            try {
                # -ExpectExit 2: without the source the opt-in for an untrusted package is refused, with it a runner has no HWiNFO.
                $null = Invoke-Installer ($plan + '-AllowUntrustedCollector') -ExpectExit 2
                Assert ((& $readLog) -notmatch $said) 'an install recorded on the 1.x plugin was changed to the collector'
                $m = Get-Content -LiteralPath $manifest -Raw | ConvertFrom-Json; $m.settings.PSObject.Properties.Remove('sensorSource')      # as 1.x wrote it
                [IO.File]::WriteAllText($manifest, ($m | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding $false))
                $null = Invoke-Installer ($plan + '-AllowUntrustedCollector') -ExpectExit 2
                Assert ((& $readLog) -match $said) 'a 1.x install was not changed to the collector'
            } finally { [IO.File]::WriteAllBytes($manifest, $kept) }
            'the recorded choice is kept; a 1.x manifest gives hwinfo'
        }
        Test-Step '2.0: a scan that finds nothing, crashes or never ends fails the upgrade and leaves the 1.x install running, not even restarted (test double)' {
            $files = @($manifest, (Join-Path $dataDir 'telegraf.conf'), (Join-Path $dataDir 'hardware-profile.json'), (Join-Path $installDir 'hwinfo-telegraf-plugin.exe'))
            $before = @($files | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash }) -join ' '; $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId
            # The endless scan runs into the installer's own time limit: a copy of the installer with 15 s instead of 120.
            $quick = Join-Path $work 'src-quick'; Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $quick -Recurse
            $mod = Join-Path $quick 'scripts\CollectorInstall.psm1'; $text = [IO.File]::ReadAllText($mod)
            $changed = $text.Replace('$script:ScanTimeoutSec = 120 ', '$script:ScanTimeoutSec = 15 ')
            Assert ($changed -cne $text) 'test setup: the scan time limit is not where this test changes it'
            [IO.File]::WriteAllText($mod, $changed, (New-Object Text.UTF8Encoding $true))
            $said = foreach ($case in @(@('none', 'found no sensors'), @('crash', 'stopped unexpectedly during the sensor scan'), @('hang', 'did not finish within 15 s and was stopped'))) {
                $double = New-CollectorDouble -Dir (Join-Path $work "double-$($case[0])") -Behaviour $case[0]
                $code = Invoke-Installer (@('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $double, '-AllowUntrustedCollector', '-OutputDir', (Join-Path $work "out-c20-$($case[0])")) + $c20) -ExpectExit 2 -From $(if ($case[0] -eq 'hang') { $quick } else { Join-Path $repo 'src' })
                Assert ($code -eq 2 -and (& $readLog) -match "$($case[1]).*Nothing was changed\. The installed version keeps running") "$($case[0]): exit $code"
                Assert ((@($files | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash }) -join ' ') -eq $before) "$($case[0]): an installed file changed"
                Assert ((Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId -eq $servicePid) "$($case[0]): the service was restarted or stopped"
                Assert (-not (Test-Path $cdir)) "$($case[0]): the collector was installed"
                Assert (-not @(Get-Process -Name 'Wtf.Collector' -ErrorAction SilentlyContinue).Count) "$($case[0]): a collector process is still running"
                & $noLeftovers
                $case[0]
            }
            "$($said -join ', '): exit 2 with the reason, same files, same service process, nothing left"
        }
        Test-Step '2.0: a failed upgrade to the collector rolls back: the 1.x plugin comes back, the new collector folder goes' {
            $plugHash = (Get-FileHash (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')).Hash; $mHash = (Get-FileHash $manifest).Hash
            $code = & $withLateFailure (@('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $pkg, '-AllowUntrustedCollector', '-OutputDir', (Join-Path $work 'out-c20-rb0')) + $c20)
            Assert ($code -eq 4) "exit $code, expected 4"
            Assert ((Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')) -and (Get-FileHash (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')).Hash -eq $plugHash) 'the rollback did not put the 1.x plugin back'
            Assert (-not (Test-Path $cdir)) 'the rollback left the collector folder this install created'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'manifest changed by a failed upgrade'
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            Assert ((Get-ProfileSchemaVersion -Path (Join-Path $dataDir 'hardware-profile.json')) -eq 1) 'the rollback did not put the 1.x hardware profile back'
            Assert (-not (Test-Path (Join-Path $dataDir 'hardware-profile-1.x.json')) -and -not (Test-Path (Join-Path $dataDir 'collector-profile.json'))) 'the rollback left a 2.0 file in the data folder'
            & $noLeftovers
            'exit 4; plugin and 1.x hardware profile restored, collector folder removed, manifest unchanged, running'
        }
        Test-Step '2.0: a collector that runs but writes no readings fails the delivery check and is rolled back (test double)' {
            $mHash = (Get-FileHash $manifest).Hash
            $double = New-CollectorDouble -Dir (Join-Path $work 'double-silent') -Behaviour silent
            $code = Invoke-Installer @('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $double, '-AllowUntrustedCollector', '-NonInteractive', '-VerifyTimeoutSec', '45', '-OutputDir', (Join-Path $work 'out-c20-silent')) -ExpectExit 4
            Assert ($code -eq 4 -and (& $readLog) -match 'runs, but wrote no sensor readings within 45 s \(its state: failed\)') "exit $code"
            Assert ((Get-FileHash $manifest).Hash -eq $mHash -and -not (Test-Path $cdir) -and (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe'))) 'not rolled back'
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            & $noLeftovers
            'its health lines arrived with written=0: exit 4, the 1.x install is back and running'
        }
        Test-Step '2.0 app: a changed package, and one neither pinned nor signed, are refused before anything is touched' {
            $mHash = (Get-FileHash $manifest).Hash; $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AppDir', $appPkg)) -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match 'was not accepted: .*Nothing was changed') "without -AllowUntrustedApp: exit $code"
            $bad = Join-Path $work 'app-bad'; Copy-Item -LiteralPath $appPkg -Destination $bad -Recurse
            [IO.File]::AppendAllText((Join-Path $bad 'THIRD-PARTY-NOTICES.txt'), 'x')
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AppDir', $bad, '-AllowUntrustedApp')) -ExpectExit 2
            Assert ($code -eq 2) "a changed package: exit $code"
            Assert ((Get-FileHash $manifest).Hash -eq $mHash -and (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId -eq $servicePid) 'the manifest or the service changed'
            Assert (-not (Test-Path $appDir)) 'the app was installed'
            Test-TrayInstalled; & $noLeftovers
            'both exit 2; same service process, manifest and tray'
        }
        Test-Step '2.0 app: a failed upgrade that adds the app takes it away again, and the PowerShell tray stays' {
            $mHash = (Get-FileHash $manifest).Hash
            $code = Invoke-Installer ($toApp + $failLate + @('-AppDir', $appPkg, '-AllowUntrustedApp')) -ExpectExit 4
            Assert ($code -eq 4 -and (& $readLog) -match 'Installed the app \(') "exit $code, or it failed before the app was in place"
            Assert (-not (Test-Path $appDir) -and (Get-FileHash $manifest).Hash -eq $mHash) 'the app or its record stayed'
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            Test-TrayInstalled; & $noLeftovers
            'exit 4; no app folder, the task starts the PowerShell tray again'
        }
        # A startup entry and a shortcut with our names that start another program.
        $foreignProgram = Join-Path $env:SystemRoot 'System32\notepad.exe'; $foreignCommand = "`"$foreignProgram`" not-ours"
        Test-Step 'uninstall before the first 2.0 installs; another program''s startup and Start menu entry of the same name stay' {
            try {
                New-ItemProperty -Path $runKey -Name 'wintelefluxana' -Value $foreignCommand -PropertyType String -Force | Out-Null
                Set-StartMenuEntry -Path $shortcut -Executable $foreignProgram
                $code = & $uninstall @('-RemoveData') 'uninstall-before-f20.log'
                Assert ($code -eq 0) "exit $code"
                $log = (Get-Content (Join-Path $work 'uninstall-before-f20.log') -Raw) -replace '\s+', ' '
                Assert ((Get-StartupState).Command -ceq $foreignCommand -and (Get-StartMenuEntry -Path $shortcut).Target -ieq $foreignProgram) 'another program''s entry was removed'
                Assert ($log -match "Left the startup entry 'wintelefluxana'" -and $log -match 'Left the Start menu entry') "the uninstaller did not say what it left: $log"
            } finally { Remove-ItemProperty -Path $runKey -Name 'wintelefluxana' -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $shortcut -ErrorAction SilentlyContinue }
            & $nothingLeft
        }
        # ---- a first 2.0 install, on a PC without HWiNFO and without a 1.x install ----
        $fresh = @('-InfluxUrl', $url, '-InfluxVersion', '1', '-Database', 'pcmetrics', '-Username', 'telegraf', '-NonInteractive', '-Tray', 'false', '-SensorSource', 'lhm', '-AllowUntrustedCollector')
        $root = Join-Path $env:ProgramFiles 'wintelefluxana'
        Test-Step '2.0: a first install whose scan finds nothing leaves nothing behind (test double)' {
            $rootBefore = Test-Path $root
            $code = Invoke-Installer ($fresh + @('-CollectorDir', (Join-Path $work 'double-none'), '-OutputDir', (Join-Path $work 'out-f20-none'))) -WithPassword -ExpectExit 2
            Assert ($code -eq 2) "exit $code, expected 2"
            Assert ((Test-Path $root) -eq $rootBefore -and -not (Test-Path $installDir) -and -not (Test-Path $manifest) -and -not (Get-Service $svc -ErrorAction SilentlyContinue)) 'something was left behind'
            'exit 2; no program folder, service or manifest'
        }
        Test-Step '2.0: a collector from before the choice of sensors is refused, with nothing left behind (test double)' {
            $rootBefore = Test-Path $root
            $double = New-CollectorDouble -Dir (Join-Path $work 'double-nochoices') -Behaviour nochoices
            $code = Invoke-Installer ($fresh + @('-CollectorDir', $double, '-OutputDir', (Join-Path $work 'out-f20-nochoices'))) -WithPassword -ExpectExit 2
            Assert ($code -eq 2 -and (& $readLog) -match 'The collector is older than this installer') "exit $code, expected 2 with the reason"
            Assert ((Test-Path $root) -eq $rootBefore -and -not (Test-Path $installDir) -and -not (Test-Path $manifest) -and -not (Get-Service $svc -ErrorAction SilentlyContinue)) 'something was left behind'
            'exit 2 with the reason: Telegraf would start it again for ever'
        }
        Test-Step '2.0: a first install without HWiNFO: collector, scan, dashboards, verified delivery; then uninstalled completely' {
            $out = Join-Path $work 'out-f20'
            $code = Invoke-Installer ($fresh + @('-CollectorDir', $pkg, '-OutputDir', $out)) -WithPassword
            Assert ($code -eq 0) "exit $code (0: the collector's readings were found in InfluxDB)"
            Assert ((& $readLog) -notmatch 'HWiNFO64 is|Install HWiNFO|HWiNFO settings') 'the install dealt with HWiNFO'
            $m = Read-WtfManifest -Path $manifest
            Assert ($m.dashboardUid -eq $uid20 -and $m.settings.hardwareProfileSchema -eq 2 -and -not $m.settings.upgradedFrom1x) "manifest: $($m.dashboardUid), $($m.settings.upgradedFrom1x)"
            $d = Get-Content (Join-Path $out 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert ($d.uid -eq $uid20 -and -not @($d.links | Where-Object title -eq '1.x history').Count) 'the dashboard links a 1.x one that does not exist'
            Assert (-not (Test-Path (Join-Path $dataDir 'hardware-profile-1.x.json'))) 'a 1.x profile was recorded'
            # The games' readings: the collector runs the installed PresentMon, in a trace session of its own, without -FrameCapture.
            Assert ($m.settings.gameReadings -eq 'on' -and $m.settings.presentMonCopy.sha256 -eq (Get-FileHash (Join-Path $pmDir 'PresentMon.exe')).Hash -and -not $m.settings.frameCapture) "manifest: game readings '$($m.settings.gameReadings)', copy $($m.settings.presentMonCopy | ConvertTo-Json -Compress)"
            $games = @(); $deadline = (Get-Date).AddSeconds(45)
            while (-not $games.Count -and (Get-Date) -lt $deadline) {
                $collectors = @(Get-CimInstance Win32_Process -Filter "Name='Wtf.Collector.exe'" | ForEach-Object ProcessId)
                $games = @(Get-CimInstance Win32_Process -Filter "Name='PresentMon.exe'" | Where-Object { $_.ExecutablePath -eq (Join-Path $pmDir 'PresentMon.exe') -and $collectors -contains $_.ParentProcessId })
                if (-not $games.Count) { Start-Sleep -Seconds 1 }
            }
            Assert ($games.Count -eq 1) "the collector does not run PresentMon: $(@(Get-Content (Join-Path $dataDir 'logs\telegraf.log') -Tail 200 -ErrorAction SilentlyContinue | Where-Object { $_ -match 'PresentMon' } | Select-Object -Last 3) -join ' ')"
            $code = & $uninstall @('-RemoveData') 'uninstall-f20.log'
            Assert ($code -eq 0) "uninstall: exit $code"
            Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue) -and -not (Test-Path $installDir) -and -not (Test-Path $dataDir) -and -not (Test-Path $manifest)) 'the uninstall left something'
            Assert (-not @(Get-Process -Name 'Wtf.Collector' -ErrorAction SilentlyContinue).Count) 'a collector process is still running'
            Assert (-not (Get-Process -Id $games[0].ProcessId -ErrorAction SilentlyContinue) -and -not (Test-Path $pmDir)) 'PresentMon still runs, or its folder is left'
            Assert (-not ((& logman.exe query -ets) -match 'wintelefluxana_games')) 'the trace session is left'
            "$(@($d.panels).Count) top-level panels from the runner's own sensors; delivery verified; PresentMon ran for the games' readings; nothing left after the uninstall"
        }
    }

    if (Test-Part 'collector') {
        Test-Step 'install for the 2.0 upgrade' { & $installForPart @('-FrameCapture') }
        Test-Step '2.0: -Upgrade -SensorSource lhm -AllowUntrustedCollector replaces the 1.x plugin with the collector, which runs under execd and delivers its health lines' {
            # With delivery verified, into the folder that holds the 1.x dashboard. No HWiNFO, no -ProfilePath.
            $out20 = Join-Path $work 'out-c20'; New-Item -ItemType Directory -Force -Path $out20 | Out-Null
            Copy-Item -LiteralPath (Join-Path $work 'out\dashboard.json') -Destination $out20
            $old = Read-WtfManifest -Path $manifest; $profile1x = (Get-FileHash -LiteralPath (Join-Path $dataDir 'hardware-profile.json')).Hash
            $code = Invoke-Installer @('-Upgrade', '-SensorSource', 'lhm', '-CollectorDir', $pkg, '-AllowUntrustedCollector', '-NonInteractive', '-OutputDir', $out20)
            Assert ((& $readLog) -match 'can show fewer sensors than HWiNFO, which is the default') 'the installer did not say that LibreHardwareMonitor alone can show fewer sensors'
            Assert ($code -eq 0) "exit $code (0: the collector's readings were found in InfluxDB)"
            $said = & $readLog
            Assert ($said -match 'sensor readings from LibreHardwareMonitor' -and $said -match 'No values for: ') "the summary does not say what the scan found and missed: $said"
            $p20 = Read-SensorProfile -Path (Join-Path $dataDir 'hardware-profile.json')
            Assert ($p20.Source -eq 'lhm' -and @($p20.Readings).Count -gt 0 -and $p20.ComputerName -eq $env:COMPUTERNAME) 'the installed profile is not this PC''s 2.0 one'
            # The 1.x dashboard and profile stay, next to the 2.0 ones, and the manifest says where.
            $kept1x = Join-Path $dataDir 'hardware-profile-1.x.json'
            Assert ((Get-FileHash -LiteralPath $kept1x).Hash -eq $profile1x -and (Test-AdminOnlyAcl $kept1x)) 'the 1.x hardware profile was not kept, or is not admin-only'
            $d20 = Get-Content (Join-Path $out20 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $d1x = Get-Content (Join-Path $out20 'dashboard-1.x.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert ($d20.uid -eq $uid20 -and $d1x.uid -eq $uid1x -and $d20.title -ne $d1x.title) "dashboards: $($d20.uid) '$($d20.title)', $($d1x.uid) '$($d1x.title)'"
            Assert (@($d20.links | Where-Object { $_.title -eq '1.x history' -and @($_.tags) -contains 'hwinfo' }).Count -eq 1 -and @($d1x.tags) -contains 'hwinfo') 'the 2.0 dashboard does not link the 1.x one'
            Assert ((Get-Content (Join-Path $out20 'case-display.json') -Raw -Encoding UTF8 | ConvertFrom-Json).uid -eq (Get-PcCaseDisplayUid $pcName)) 'the case display still has the uid the 1.x PCs share'
            $cv = Get-Content (Join-Path $out20 'canvas.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert ($cv.uid -ceq (Get-PcCanvasUid $pcName) -and @($cv.panels | Where-Object type -eq 'canvas').Count) "the upgrade made no Canvas overview: $($cv.uid)"
            $m = Read-WtfManifest -Path $manifest; $h = $m.settings.upgradedFrom1x
            Assert ($m.settings.firstDashboard -ceq 'Canvas') "the dashboard that opens first is recorded as '$($m.settings.firstDashboard)'"
            Assert ($m.settings.hardwareProfileSchema -eq 2 -and $m.dashboardUid -eq $uid20) "manifest: schema $($m.settings.hardwareProfileSchema), dashboard $($m.dashboardUid)"
            Assert ($h.dashboardUid -eq $uid1x -and $h.fromVersion -eq "$($old.version)" -and $h.upgradedAt -and $h.hardwareProfile -eq $kept1x -and $h.database -eq 'pcmetrics') "manifest: upgradedFrom1x $($h | ConvertTo-Json -Compress)"
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running after the collector upgrade'
            Assert (Test-Path (Join-Path $cdir 'Wtf.Collector.exe')) 'the collector is not installed'
            & $noLeftovers
            Assert (-not (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe'))) 'the 1.x plugin is still installed'
            Assert (-not (Test-CollectorPackage -Path $cdir)) "the installed collector is not intact: $(Test-CollectorPackage -Path $cdir)"
            $trust = @(Find-ServiceTrustProblem -Path $cdir | Where-Object { $_.Scope -eq 'tree' })
            Assert (-not $trust.Count) "the collector is not admin-only: $(($trust | Select-Object -First 3 | ForEach-Object { "$($_.Path) ($($_.Problem))" }) -join '; ')"
            # TOML strings escape backslashes, so the config shows \\ where the path has \.
            # (-replace replacement strings are literal except $: '\\' here means two backslashes.)
            $exe = (Join-Path $cdir 'Wtf.Collector.exe') -replace '\\', '\\'
            $cfg = Get-Content -LiteralPath (Join-Path $dataDir 'telegraf.conf') -Raw
            Assert ($cfg -match 'inputs\.execd') 'the config does not run the collector as execd'
            Assert ($cfg -match [regex]::Escape($exe)) 'the config does not point at the installed collector'
            Assert ($cfg -match 'alias = "wtf"') 'the execd input does not carry the alias the delivery check queries'
            Assert ($cfg -notmatch 'hwinfo-telegraf-plugin') 'the config still mentions the 1.x plugin'
            $m = Read-WtfManifest -Path $manifest
            Assert ($m.settings.sensorSource -eq 'lhm') "manifest records sensorSource '$($m.settings.sensorSource)'"
            $pkgInfo = Read-CollectorManifest -Path $pkg
            $wantDep = "$($pkgInfo.version)+$($pkgInfo.commit)"
            $gotDep = $m.dependencies.'wtf-collector'
            Assert ($gotDep -eq $wantDep) "the manifest records $gotDep for the collector, expected $wantDep"
            Assert ($m.settings.collector.manifestSha256 -eq $pkgSha -and $m.settings.collector.trust -eq 'untrusted') "the manifest records the collector as $($m.settings.collector | ConvertTo-Json -Compress)"
            Assert ($m.settings.allowUntrustedCollector -eq $true) 'the manifest does not record the -AllowUntrustedCollector opt-in'
            Assert (@($m.managedFiles) -contains $cdir) 'the collector folder is not a managed file'
            # The collector really runs under the service: its health lines reach InfluxDB. A runner
            # without sensor drivers still reports health (the open failure is recorded, not fatal).
            $deadline = (Get-Date).AddSeconds(150); $n = 0
            while ((Get-Date) -lt $deadline -and -not $n) {
                Start-Sleep -Seconds 5
                $r = Invoke-InfluxQL -Url $url -Database pcmetrics -Headers $adminH -Query 'SELECT count("readings") FROM "wtf_collector_health" WHERE "source" = ''lhm'''
                $n = if ($r.series) { $r.series[0].values[0][1] } else { 0 }
            }
            Assert ($n -gt 0) 'no collector health lines in InfluxDB within 150 s'
            # The tray reads the 2.0 collector's own health line, not the 1.x plugin's. What it says depends on the runner's sensors.
            Assert ((Read-TraySettings -Path (Join-Path $trayDir 'tray.json')).SensorSource -eq 'lhm') 'tray.json does not name the sensor source'
            $h = Wait-TrayHealth { param($x) $x.HWiNFO.State -in 'Healthy', 'Degraded' -and $x.InfluxDB.State -eq 'Healthy' }
            Assert ($h.SensorName -eq 'Sensors' -and $h.HWiNFO.State -in 'Healthy', 'Degraded') "the tray does not read the collector's health: $($h.SensorName) $($h.HWiNFO.State) ($($h.HWiNFO.Detail))"
            "the 1.x plugin is gone; the collector (recorded as untrusted) runs under execd and delivered $n health points"
        }
        Test-Step '2.0: a plain -Upgrade keeps collector mode (the manifest records the choice) and the installed collector' {
            $scanned = (Read-SensorProfile -Path (Join-Path $dataDir 'hardware-profile.json')).GeneratedAt
            $code = Invoke-Installer (@('-Upgrade', '-Dashboards', 'Canvas,Full,Phone', '-FirstDashboard', 'Full', '-OutputDir', (Join-Path $work 'out-c20-keep')) + $c20)
            Assert ($code -in 0, 10) "exit $code"
            Assert ((Read-SensorProfile -Path (Join-Path $dataDir 'hardware-profile.json')).GeneratedAt -ne $scanned) 'a plain upgrade did not scan again'
            $m = Read-WtfManifest -Path $manifest
            Assert ($m.dashboardUid -eq $uid20 -and $m.settings.upgradedFrom1x.dashboardUid -eq $uid1x) 'a plain upgrade lost the 2.0 dashboard or the record of the 1.x one'
            Assert (Test-Path (Join-Path $dataDir 'hardware-profile-1.x.json')) 'a plain upgrade removed the 1.x profile'
            Assert ($m.settings.sensorSource -eq 'lhm') 'a plain upgrade did not keep collector mode'
            Assert ($m.settings.firstDashboard -ceq 'Full') '-FirstDashboard Full was not recorded'
            $made = @(Get-ChildItem -LiteralPath (Join-Path $work 'out-c20-keep') -Filter *.json | ForEach-Object Name)
            Assert ("$(@($m.settings.dashboards) -join ',')" -ceq 'Canvas,Full,Phone' -and $m.settings.caseDisplay -eq 'None') "-Dashboards was recorded as '$($m.settings.dashboards)', the case display as '$($m.settings.caseDisplay)'"
            Assert ($made -contains 'phone.json' -and $made -contains 'canvas.json' -and $made -contains 'dashboard.json' -and $made -notcontains 'case-display.json') "-Dashboards Canvas,Full,Phone made: $made"
            Assert (Test-Path (Join-Path $cdir 'Wtf.Collector.exe')) 'a plain upgrade lost the collector'
            Assert ($m.settings.collector.manifestSha256 -eq $pkgSha -and $m.settings.collector.trust -eq 'untrusted') "a plain upgrade recorded the collector as $($m.settings.collector | ConvertTo-Json -Compress)"
            Assert ($m.settings.allowUntrustedCollector -eq $false) 'the opt-in was carried over to a run that did not give it'
            Assert (-not (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe'))) 'a plain upgrade brought the 1.x plugin back'
            $cfg = Get-Content -LiteralPath (Join-Path $dataDir 'telegraf.conf') -Raw
            Assert ($cfg -match 'inputs\.execd') 'a plain upgrade did not keep the execd config'
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running after the plain upgrade'
            'the manifest choice survives: collector mode kept, plugin gone, service running'
        }
        # ---- 2.0: what is turned off (docs/sensor-choices.md) ----
        $choicesFile = Join-Path $dataDir 'sensor-choices.json'; $catalogFile = Join-Path $dataDir 'dashboard-catalog.json'
        $titles = { param([string]$Dir) $d = Get-Content (Join-Path $Dir 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            @(@($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }) | Where-Object type -ne 'row' | ForEach-Object title) }
        $pick = @{ Off = $null; Hidden = $null }
        $testChoices = { param([string]$Dir)
            $c = Read-SensorChoice -Path $choicesFile
            Assert (((@($c.NotCollected) | Sort-Object) -join "`n") -ceq ((@($pick.Off.sensors) | Sort-Object) -join "`n") -and (@($c.HiddenPanels) -join ',') -ceq $pick.Hidden.key -and -not @($c.HiddenSensors).Count) 'the choices file does not hold what was chosen'
            Assert ((Test-AdminOnlyAcl $choicesFile) -and (Test-AdminOnlyAcl $catalogFile)) 'the choices or the catalog are readable by non-administrators'
            $now = & $titles $Dir
            Assert ($now -cnotcontains $pick.Off.title -and $now -cnotcontains $pick.Hidden.title) "the dashboard still has '$($pick.Off.title)' or '$($pick.Hidden.title)'"
            $k = @((Get-Content -LiteralPath $catalogFile -Raw -Encoding UTF8 | ConvertFrom-Json).sections | ForEach-Object { $_.panels } | ForEach-Object { $_.key })
            Assert ($k -ccontains $pick.Off.key -and $k -ccontains $pick.Hidden.key) 'what is off is no longer in the list to choose from'
        }
        Test-Step '2.0: the sensors of one panel are not collected, another panel is hidden; the delivery check passes without them' {
            Assert ((Get-Content -LiteralPath (Join-Path $dataDir 'telegraf.conf') -Raw).Contains('"--choices", "' + $choicesFile.Replace('\', '\\') + '"')) 'the config does not give the collector the choices file'
            Assert ((Test-Path $catalogFile) -and -not @((Read-SensorChoice -Path $choicesFile).NotCollected).Count) 'no catalog after an upgrade, or something is off that nobody turned off'
            $cat = Get-Content -LiteralPath $catalogFile -Raw -Encoding UTF8 | ConvertFrom-Json; $value = @($cat.sensors | Where-Object hasValue | ForEach-Object id)
            $was = & $titles (Join-Path $work 'out-c20-keep')
            $there = @($cat.sections | ForEach-Object { $_.panels } | Where-Object { $t = $_.title; @($was | Where-Object { $_ -ceq $t }).Count -eq 1 })
            # The panel with the fewest sensors. Not p404, which also shows Telegraf's own CPU values and stays for them.
            $pick.Off = $there | Where-Object { $has = @($_.sensors | Where-Object { $_ -and $value -ccontains $_ }).Count; $_.key -ne 'p404' -and $has -and $has -lt $value.Count } | Sort-Object { @($_.sensors).Count } | Select-Object -First 1
            Assert ([bool]$pick.Off) "test setup: no panel of this runner's $($value.Count) sensors with a value can be used"
            $pick.Hidden = $there | Where-Object { $_.key -cne $pick.Off.key } | Select-Object -First 1
            $out = Join-Path $work 'out-c20-choices'
            $code = Invoke-Installer @('-Upgrade', '-NonInteractive', '-OutputDir', $out) -Lists @{ ExcludeSensor = @($pick.Off.sensors); HidePanel = @($pick.Hidden.key) }
            Assert ($code -eq 0) "exit $code (0: the other sensors' readings were found in InfluxDB)"
            & $testChoices $out
            Assert ((& $readLog) -match '\d of them (is|are) turned off') 'the summary does not say how many sensors are off'
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running'
            "off: $(@($pick.Off.sensors).Count) sensors of '$($pick.Off.title)'; hidden: '$($pick.Hidden.title)'"
        }
        Test-Step '2.0: an upgrade and a rescan keep what is off; a failed upgrade restores it; turning everything off is refused' {
            $out = Join-Path $work 'out-c20-choices2'
            $code = Invoke-Installer (@('-Upgrade', '-OutputDir', $out) + $c20)
            Assert ($code -in 0, 10) "exit $code"
            & $testChoices $out
            $files = @($manifest, $choicesFile, $catalogFile, (Join-Path $dataDir 'telegraf.conf')); $hash = { @($files | ForEach-Object { (Get-FileHash -LiteralPath $_).Hash }) -join ' ' }; $before = & $hash
            $code = & $withLateFailure (@('-Upgrade', '-OutputDir', (Join-Path $work 'out-c20-choices3')) + $c20) @{ ExcludeSensor = @(); HidePanel = @() }
            Assert ($code -eq 4 -and (& $hash) -eq $before) "a failed upgrade: exit $code (expected 4), or it changed the choices, the catalog, the manifest or the config"
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            $all = @((Get-Content -LiteralPath $catalogFile -Raw -Encoding UTF8 | ConvertFrom-Json).sensors | ForEach-Object id)
            $code = Invoke-Installer (@('-Repair', '-OutputDir', (Join-Path $work 'out-c20-choices4')) + $c20) -ExpectExit 2 -Lists @{ ExcludeSensor = $all }
            Assert ($code -eq 2 -and (& $hash) -eq $before) "all $($all.Count) sensors off: exit $code (expected 2), or something changed"
            $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $setupDir 'rescan-hardware.ps1') -DashboardUpdate Copy *>&1
            Assert ($LASTEXITCODE -eq 3) "rescan: exit $LASTEXITCODE, expected 3"
            & $testChoices (Join-Path $setupDir 'output')
            'kept, restored, refused, and used by the rescan'
        }
        Test-Step '2.0: empty lists turn everything on again' {
            $out = Join-Path $work 'out-c20-choices5'
            $code = Invoke-Installer (@('-Repair', '-OutputDir', $out) + $c20) -Lists @{ ExcludeSensor = @(); HidePanel = @() }
            Assert ($code -in 0, 10) "exit $code"
            $c = Read-SensorChoice -Path $choicesFile; $now = & $titles $out
            Assert (-not @($c.NotCollected).Count -and -not @($c.HiddenPanels).Count) 'something is still off'
            Assert ($now -ccontains $pick.Off.title -and $now -ccontains $pick.Hidden.title) 'a panel is not back'
            'both panels are back'
        }
        Test-Step '2.0: -Repair reuses the installed 2.0 profile; a rescan runs the installed collector and rebuilds the 2.0 dashboard, collection untouched' {
            $installed = Join-Path $dataDir 'hardware-profile.json'
            $hash = (Get-FileHash -LiteralPath $installed).Hash
            $code = Invoke-Installer (@('-Repair', '-OutputDir', (Join-Path $work 'out-c20-repair')) + $c20)
            Assert ($code -in 0, 10 -and (Get-FileHash -LiteralPath $installed).Hash -eq $hash) "-Repair: exit $code, or it scanned again"
            Assert ((Get-Service $svc).Status -eq 'Running' -and -not (Test-CollectorPackage -Path $cdir)) 'after -Repair the service does not run, or the collector is not intact'
            Assert ((Read-WtfManifest -Path $manifest).settings.firstDashboard -ceq 'Full') 'the choice of the first dashboard was not kept'
            $servicePid = (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId
            $setupDir = Join-Path $env:ProgramFiles 'wintelefluxana\setup'
            $out = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $setupDir 'rescan-hardware.ps1') -DashboardUpdate Copy *>&1) -join "`n"
            Assert ($LASTEXITCODE -eq 3 -and $out -match 'the collector, LibreHardwareMonitor') "rescan: exit $LASTEXITCODE (3: done, the files to be imported by hand): $out"
            $rescanned = Read-SensorProfile -Path $installed
            Assert ((Get-FileHash -LiteralPath $installed).Hash -ne $hash -and $rescanned.Source -eq 'lhm') 'the rescan did not update the installed profile'
            $d = Get-Content (Join-Path $setupDir 'output\dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert ($d.uid -eq $uid20 -and @($d.links | Where-Object title -eq '1.x history').Count -eq 1) "the rescan wrote dashboard $($d.uid)"
            Assert ((Get-Content (Join-Path $setupDir 'output\canvas.json') -Raw -Encoding UTF8 | ConvertFrom-Json).uid -ceq (Get-PcCanvasUid $pcName)) 'the rescan made no Canvas overview'
            Assert ((Get-Content (Join-Path $setupDir 'output\phone.json') -Raw -Encoding UTF8 | ConvertFrom-Json).uid -ceq (Get-PcPhoneUid $pcName)) 'the rescan did not keep the phone overview'
            Assert ((Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId -eq $servicePid) 'the rescan restarted the service'
            & $noLeftovers
            "repaired without a scan; rescanned with the installed collector: $(@($rescanned.Readings).Count) readings"
        }
        Test-Step '2.0: a failed plain -Upgrade keeps the collector it reused (the rollback deletes nothing it did not create)' {
            $mHash = (Get-FileHash $manifest).Hash
            $code = & $withLateFailure (@('-Upgrade', '-OutputDir', (Join-Path $work 'out-c20-rb1')) + $c20)
            Assert ($code -eq 4) "exit $code, expected 4"
            Assert (-not (Test-CollectorPackage -Path $cdir)) "the reused collector is not intact after the rollback: $(Test-CollectorPackage -Path $cdir)"
            Assert ((Get-FileHash (Join-Path $cdir 'collector-manifest.json') -Algorithm SHA256).Hash.ToLower() -eq $pkgSha) 'the rollback replaced the reused collector'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'manifest changed by a failed upgrade'
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            & $noLeftovers
            'exit 4; the reused collector is still in place and intact; running'
        }
        Test-Step '2.0: a failed upgrade that replaces the collector puts the previous one back' {
            $mHash = (Get-FileHash $manifest).Hash
            $code = & $withLateFailure (@('-Upgrade', '-CollectorDir', $pkg2, '-AllowUntrustedCollector', '-OutputDir', (Join-Path $work 'out-c20-rb2')) + $c20)
            Assert ($code -eq 4) "exit $code, expected 4"
            Assert ((Get-FileHash (Join-Path $cdir 'collector-manifest.json') -Algorithm SHA256).Hash.ToLower() -eq $pkgSha) 'the rollback did not put the previous collector back'
            Assert (-not (Test-CollectorPackage -Path $cdir)) "the restored collector is not intact: $(Test-CollectorPackage -Path $cdir)"
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'manifest changed by a failed upgrade'
            Assert ((Get-Service $svc).Status -eq 'Running') 'previous service not running again'
            & $noLeftovers
            'exit 4; the previous collector is back and intact; running'
        }
        Test-Step '2.0: an install killed after moving the collector aside is recovered by the next run (the moved-aside copy is put back, not deleted)' {
            # The state a run killed between its two moves leaves: collector.previous holds the working copy, collector a
            # partial one. Made by hand with the service stopped (its collector process holds files in the folder).
            Stop-Service -Name $svc -Force
            [IO.Directory]::Move($cdir, "$cdir.previous")
            New-Item -ItemType Directory -Path $cdir | Out-Null
            Copy-Item -LiteralPath (Join-Path "$cdir.previous" 'Wtf.Collector.exe') -Destination $cdir
            $code = Invoke-Installer (@('-Upgrade', '-OutputDir', (Join-Path $work 'out-c20-recover')) + $c20)
            Assert ($code -in 0, 10) "exit $code"
            Assert (-not (Test-CollectorPackage -Path $cdir)) "the recovered collector is not intact: $(Test-CollectorPackage -Path $cdir)"
            Assert ((Get-FileHash (Join-Path $cdir 'collector-manifest.json') -Algorithm SHA256).Hash.ToLower() -eq $pkgSha) 'the recovered collector is not the recorded one'
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running after the recovery'
            & $noLeftovers
            'the partial copy was replaced by the one moved aside; running'
        }
        Test-Step '2.0: -Repair -SensorSource '''' goes back to 1.x: the kept 1.x profile, the plugin and the 1.x dashboard' {
            $out = Join-Path $work 'out-c20-back'
            $code = Invoke-Installer (@('-Repair', '-SensorSource', '(empty)', '-OutputDir', $out) + $c20)
            Assert ($code -in 0, 10) "exit $code"
            $m = Read-WtfManifest -Path $manifest
            Assert ($m.dashboardUid -eq $uid1x -and (Get-Content (Join-Path $out 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json).uid -eq $uid1x) "dashboard $($m.dashboardUid), expected the 1.x one, $uid1x"
            Assert (-not $m.settings.PSObject.Properties['hardwareProfileSchema'] -and -not $m.settings.PSObject.Properties['upgradedFrom1x']) 'the manifest of a 1.x install records 2.0 settings'
            Assert ((Get-ProfileSchemaVersion -Path (Join-Path $dataDir 'hardware-profile.json')) -eq 1) 'the installed profile is not the 1.x one'
            Assert (Test-Path (Join-Path $installDir 'hwinfo-telegraf-plugin.exe')) 'the 1.x plugin is not back'
            Assert ((Get-Content -LiteralPath (Join-Path $dataDir 'telegraf.conf') -Raw) -match 'alias = "hwinfo"') 'the config does not run the 1.x plugin'
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running'
            & $noLeftovers
            '1.x profile, plugin, config and dashboard uid; running'
        }
        Test-Step 'uninstall after the 2.0 upgrade' {
            $code = & $uninstall @('-RemoveData') 'uninstall-after-c20.log'
            Assert ($code -eq 0) "exit $code"
            & $nothingLeft
        }
    }
    if (Test-Part 'collector-app') {
        # ---- 2.0: the app ----
        Test-Step 'install for the app steps' { & $installForPart }
        $app1 = New-AppDouble -Dir (Join-Path $work 'app-double1') -Tag 'v1'; $app2 = New-AppDouble -Dir (Join-Path $work 'app-double2') -Tag 'v2'
        $testApp = { param([string]$Package)
            $why = Test-CollectorPackage -Path $appDir -Kind app
            Assert (-not $why) "the installed app is not intact: $why"
            Assert ((& $appSha $appDir) -eq (& $appSha $Package)) 'another app is installed'
            $m = Read-WtfManifest -Path $manifest
            Assert ($m.settings.app.manifestSha256 -eq (& $appSha $Package) -and $m.settings.app.trust -eq 'untrusted' -and $m.paths.appDir -eq $appDir) "the manifest records the app as $($m.settings.app | ConvertTo-Json -Compress)"
            Assert ((Get-Service $svc).Status -eq 'Running') 'service not running'
            Test-TrayInstalled -App; & $noLeftovers
        }
        # What the last run said about the tray, against the processes. Without a signed-in user none can be started. -RealApp: the
        # app itself, not a double, which ends at once where UAC is off (as on GitHub's runners): then that has to be said.
        $trayStarted = { param([switch]$RealApp)
            $said = & $readLog
            if ($RealApp -and $said -match 'The tray did not stay running') {
                Assert (-not @(Get-AppProcess -AppDir $appDir | Where-Object Tray).Count) 'the tray runs, and the installer says that it does not'
                return 'the real tray does not stay running here, and the installer said so'
            }
            if (@(Get-DesktopUser | Where-Object Sid -eq $me).Count) {
                Assert ($said -match 'The tray is running for' -and @(Get-AppProcess -AppDir $appDir | Where-Object Tray).Count) "this account is signed in, and no new tray runs: $([regex]::Match($said, 'The tray (is|was|did)[^!]{0,300}').Value)"
                'a new tray runs'
            } else {
                Assert ($said -match 'The tray was not started: nobody it is for is signed in') 'nobody is signed in, and the installer does not say so'
                'NOT TESTED: nobody is signed in on this machine, so the installer started no tray, and said so'
            }
        }
        $startApp = { param([string]$Command)
            $proc = Start-Process -FilePath (Join-Path $appDir 'wintelefluxana.exe') -ArgumentList $Command -PassThru
            Start-Sleep -Seconds 2
            Assert (@(Get-AppProcess -AppDir $appDir | Where-Object Id -eq $proc.Id).Count -eq 1) "test setup: the app ($Command) does not run"
            $proc
        }
        Test-Step '2.0 app: app\ of the setup folder is installed without -AppDir, the startup items start it instead of the tray''s task, and the notices come along' {
            $src = Join-Path $work 'src-app'; New-Item -ItemType Directory -Path $src | Out-Null
            Get-ChildItem -LiteralPath (Join-Path $repo 'src') | Where-Object Name -ne 'app' | Copy-Item -Destination $src -Recurse
            Copy-Item -LiteralPath $appPkg -Destination (Join-Path $src 'app') -Recurse
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AllowUntrustedApp')) -From $src
            Assert ($code -in 0, 10) "exit $code"
            & $testApp $appPkg
            $in = Join-Path $setupDir 'app'
            Assert (-not (Test-CollectorPackage -Path $in -Kind app)) "the tray's setup folder has no intact app: $(Test-CollectorPackage -Path $in -Kind app)"
            foreach ($d in $setupDir, $appDir) { Assert ((Test-Path (Join-Path $d 'THIRD-PARTY-NOTICES.txt')) -and (Test-Path (Join-Path $d 'licenses\MPL-2.0.txt'))) "$d has no third-party notices" }
            $info = [Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $appDir 'wintelefluxana.exe')).ProductVersion
            Assert ((Read-WtfManifest -Path $manifest).dependencies.'wtf-app' -eq $info) "the manifest does not record the program's version, $info"
            "$info, recorded as untrusted; the PowerShell tray's task is gone; $(& $trayStarted -RealApp)"
        }
        Test-Step '2.0 app: another package replaces it; a running setup or settings window stops an upgrade before anything is touched' {
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AppDir', $app1, '-AllowUntrustedApp'))
            Assert ($code -in 0, 10) "exit $code"
            & $testApp $app1
            foreach ($mode in 'setup', 'settings') {
                $window = & $startApp $mode
                try {
                    $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AppDir', $app2, '-AllowUntrustedApp')) -ExpectExit 2
                    Assert ($code -eq 2 -and (& $readLog) -match 'setup window is open') "exit $code with a $mode window"
                    Assert (-not $window.HasExited) "the user's $mode window was ended"
                } finally { if (-not $window.HasExited) { Stop-Process -Id $window.Id -Force; $window.WaitForExit() } }
                & $testApp $app1
            }
            'replaced; then exit 2 with a setup window and with a settings window open, the window still running'
        }
        Test-Step '2.0 app: a failed upgrade puts the previous app back although its tray was running' {
            $mHash = (Get-FileHash $manifest).Hash; $running = & $startApp 'tray'
            $code = Invoke-Installer ($toApp + $failLate + @('-AppDir', $app2, '-AllowUntrustedApp')) -ExpectExit 4
            Assert ($code -eq 4 -and (& $readLog) -match 'Installed the app \(') "exit $code, or it failed before the app was replaced"
            Assert ($running.HasExited) 'the old tray still runs'
            Assert ((Get-FileHash $manifest).Hash -eq $mHash) 'manifest changed by a failed upgrade'
            & $testApp $app1
            'exit 4; the previous app is back and intact, its startup and Start menu entry too'
        }
        Test-Step '2.0 app: a running tray does not block an upgrade, and -Repair keeps the app' {
            $running = & $startApp 'tray'
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AppDir', $app2, '-AllowUntrustedApp'))
            Assert ($code -in 0, 10) "exit $code"
            Assert ($running.HasExited) 'the old tray still runs'
            & $testApp $app2; $tray = & $trayStarted
            $code = Invoke-Installer @('-Repair', '-SkipVerify', '-NonInteractive', '-OutputDir', (Join-Path $work 'out-app-repair'))
            Assert ($code -in 0, 10) "-Repair: exit $code"
            & $testApp $app2
            "replaced with its tray running: $tray; kept by a run without a package"
        }
        Test-Step '2.0 app: Start with Windows stays off, or turned off in Task Manager, until -TrayStartup asks for it' {
            $keep = $toApp + '-SkipVerify'
            $code = Invoke-Installer ($keep + @('-TrayStartup', 'false'))
            Assert ($code -in 0, 10) "-TrayStartup:`$false: exit $code"
            Test-TrayInstalled -App -StartupOff
            $code = Invoke-Installer $keep
            Assert ($code -in 0, 10) "exit $code"
            Test-TrayInstalled -App -StartupOff
            $code = Invoke-Installer ($keep + '-TrayStartup')
            Assert ($code -in 0, 10) "-TrayStartup: exit $code"
            Test-TrayInstalled -App
            # As Task Manager turns an entry off: an odd first byte, then when.
            if (-not (Test-Path $approvedKey)) { $null = New-Item -Path $approvedKey -Force }
            New-ItemProperty -Path $approvedKey -Name 'wintelefluxana' -PropertyType Binary -Value ([byte[]](3, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8)) -Force | Out-Null
            Assert (Get-StartupState).Disabled 'test setup: the entry does not count as turned off'
            $code = Invoke-Installer $keep
            Assert ($code -in 0, 10 -and (Get-StartupState).Disabled) "a plain upgrade: exit $code, or it turned on what was turned off in Task Manager"
            Test-TrayInstalled -App
            $code = Invoke-Installer ($keep + '-TrayStartup')
            Assert ($code -in 0, 10 -and -not (Get-StartupState).Disabled) "-TrayStartup: exit $code, or it left the entry turned off"
            Test-TrayInstalled -App
            'kept off by upgrades both ways; on when asked for'
        }
        Test-Step '2.0 app: without the tray the Start menu still has the installer to open the settings with' {
            # From a setup folder as a release has it: a checkout has no app package to copy.
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-AllowUntrustedApp', '-Tray', 'false')) -From (Join-Path $work 'src-app')
            Assert ($code -in 0, 10) "-Tray:`$false: exit $code"
            $link = Get-StartMenuEntry -Path $shortcut
            Assert ($link -and $link.Arguments -ceq 'open') 'no Start menu entry'
            Assert (-not (Get-StartupState).Command) 'a startup entry without a tray'
            Assert ((Test-Path (Join-Path $setupDir 'install.ps1')) -and -not (Test-CollectorPackage -Path (Join-Path $setupDir 'app') -Kind app)) 'no setup folder for the settings'
            Assert (-not (Find-TrayPathProblem -Path $setupDir)) 'the setup folder can be changed by others'
            $code = Invoke-Installer ($toApp + @('-SkipVerify', '-Tray', '-TrayStartup'))
            Assert ($code -in 0, 10) "the tray again: exit $code"
            Test-TrayInstalled -App
            'the settings can be opened without a tray'
        }
        Test-Step '2.0 app: another program''s startup entry stops an install that needs the name, and is left alone, like its shortcut' {
            $program = Join-Path $env:SystemRoot 'System32\notepad.exe'; $command = "`"$program`" not-ours"; $keep = $toApp + '-SkipVerify'
            $same = { (Get-StartupState).Command -ceq $command -and (Get-StartMenuEntry -Path $shortcut).Target -ieq $program }
            try {
                New-ItemProperty -Path $runKey -Name 'wintelefluxana' -Value $command -PropertyType String -Force | Out-Null
                Set-StartMenuEntry -Path $shortcut -Executable $program
                $mHash = (Get-FileHash $manifest).Hash
                $code = Invoke-Installer $keep -ExpectExit 6
                Assert ($code -eq 6 -and (& $same) -and (Get-FileHash $manifest).Hash -eq $mHash) "exit $code (expected 6), or something changed"
                $code = Invoke-Installer ($keep + @('-TrayStartup', 'false'))
                Assert ($code -in 0, 10 -and (& $same)) "-TrayStartup:`$false: exit $code, or another program's entry was changed"
                Assert (-not (Read-WtfManifest -Path $manifest).paths.startMenu) 'another program''s Start menu entry is recorded as ours'
            } finally { Remove-ItemProperty -Path $runKey -Name 'wintelefluxana' -ErrorAction SilentlyContinue; Remove-Item -LiteralPath $shortcut -ErrorAction SilentlyContinue }
            $code = Invoke-Installer ($keep + '-TrayStartup')
            Assert ($code -in 0, 10) "after they were gone: exit $code"
            Test-TrayInstalled -App
            'exit 6; installed without the startup entry, both left alone; then both are ours again'
        }
        Test-Step 'uninstall with the app''s tray running' {
            $running = & $startApp 'tray'
            Assert (-not $running.HasExited) 'test setup: no tray runs'
            $code = & $uninstall @('-RemoveData') 'uninstall-after-app.log'
            Assert ($code -eq 0) "exit $code"
            & $nothingLeft
        }
    }
} finally {
    if ($influx -and -not $influx.HasExited) { Stop-Process -Id $influx.Id -Force }
    if (Get-Service $svc -ErrorAction SilentlyContinue) { Write-Warning "Cleaning up $svc after a failure"; Stop-Service $svc -Force -ErrorAction SilentlyContinue; & sc.exe delete $svc | Out-Null }
    foreach ($t in $trayTask, 'wintelefluxana-tray-start-*') { Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false }
    foreach ($k in $runKey, $approvedKey) { Remove-ItemProperty -Path $k -Name 'wintelefluxana' -ErrorAction SilentlyContinue }
    if (Test-Path -LiteralPath $shortcut) { Remove-Item -LiteralPath $shortcut }
}
$failed = @($results | Where-Object { -not $_.Passed })
Write-Host ("Lifecycle: {0} passed, {1} failed" -f ($results.Count - $failed.Count), $failed.Count)
if ($ResultPath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($ResultPath), (ConvertTo-Json -InputObject ([object[]]$results.ToArray()) -Depth 3), (New-Object Text.UTF8Encoding $false)) }
if ($failed.Count) {
    Get-ChildItem $work -Filter *.log | ForEach-Object { Write-Host "---- $($_.Name)"; Get-Content $_.FullName -Tail 40 }
    # What Telegraf and the Service Control Manager said (synthetic test data only; no real host data on a runner).
    $tlog = Join-Path $dataDir 'logs\telegraf.log'
    if (Test-Path $tlog) { Write-Host '---- telegraf.log (last 60 lines)'; Get-Content $tlog -Tail 60 }
    Write-Host '---- System log: Service Control Manager (last 15)'
    Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; StartTime = (Get-Date).AddMinutes(-30) } -MaxEvents 15 -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host "$($_.TimeCreated.ToString('HH:mm:ss')) $($_.Id) $($_.Message -replace '\s+', ' ')" }
}
exit $(if ($failed.Count) { 1 } else { 0 })
