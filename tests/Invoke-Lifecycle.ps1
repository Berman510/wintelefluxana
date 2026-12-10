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
5. uninstall: service, program folder, tray and manifest gone.

Refuses to run outside CI unless -AllowOnThisMachine: it installs and removes a real service
under C:\Program Files\wintelefluxana.
#>
[CmdletBinding()]
param([switch]$AllowOnThisMachine, [string]$ResultPath)
$ErrorActionPreference = 'Stop'
# Scope-wide: an error outside the test steps still shows up as a CI annotation.
trap { if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=Lifecycle aborted::$(($_ | Out-String).Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))" }; break }
if ($env:GITHUB_ACTIONS -ne 'true' -and -not $AllowOnThisMachine) { throw 'This test installs a real Windows service. It runs in CI; pass -AllowOnThisMachine to run it here anyway.' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run from an elevated shell.' }
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Tray.psm1') -Force
$svc = 'wintelefluxana-telegraf'
$trayTask = 'wintelefluxana-tray'
$trayDir = Join-Path $env:ProgramFiles 'wintelefluxana\tray'
$statusDir = Join-Path $env:ProgramData 'wintelefluxana\status'
$installDir = Join-Path $env:ProgramFiles 'wintelefluxana\telegraf'
$dataDir = Join-Path $env:ProgramData 'wintelefluxana\telegraf'
$manifest = Get-WtfManifestPath
if (Get-Service $svc -ErrorAction SilentlyContinue) { throw "$svc already exists on this machine; not touching it." }
if (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue) { throw "The task $trayTask already exists on this machine; not touching it." }
function Test-TrayInstalled {
    # Public files only administrators can change, a task that starts the tray for one user, not elevated.
    $task = Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue
    Assert ([bool]$task) 'no tray task'
    Assert ($task.Principal.RunLevel -eq 'Limited' -and $task.Principal.LogonType -eq 'Interactive') "tray task runs $($task.Principal.RunLevel)/$($task.Principal.LogonType)"
    Assert (@($task.Triggers | Where-Object { $_.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger' }).Count -eq 1) 'tray task does not start at sign-in'
    Assert ($task.Actions[0].Execute -like '*\conhost.exe' -and $task.Actions[0].Arguments -like '--headless *Start-Tray.ps1*') "tray task would open a console window: $($task.Actions[0].Execute) $($task.Actions[0].Arguments)"
    foreach ($d in $trayDir, $statusDir) {
        $why = Find-TrayPathProblem -Path $d
        Assert (-not $why) "non-administrators could change ${d}: $why"
        $users = @((Get-Acl -LiteralPath $d).Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-545' -and $_.AccessControlType -eq 'Allow' -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData) })
        Assert ($users.Count -ge 1) "Users cannot read $d"
    }
    foreach ($f in 'Start-Tray.ps1', 'Tray.psm1', 'Set-Collection.ps1', 'Invoke-TrayBenchmark.ps1', 'Wtf.Common.psm1', 'tray.json') { Assert (Test-Path (Join-Path $trayDir $f)) "$f missing" }
    $tj = Get-Content (Join-Path $trayDir 'tray.json') -Raw
    Assert ($tj -notmatch [regex]::Escape($telegrafPw) -and $tj -notmatch '(?i)password|token|secret') 'tray.json mentions a credential'
    $m = Read-WtfManifest -Path $manifest
    Assert ($m.settings.tray -and $m.paths.trayDir -and @($m.scheduledTasks) -contains $trayTask) 'tray not recorded in the manifest'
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
$script:FrameWindow = @'
param([int]$Seconds = 20)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$w = New-Object System.Windows.Window
$w.Title = 'wintelefluxana frame source'; $w.Width = 320; $w.Height = 240; $w.Topmost = $true
$r = New-Object System.Windows.Shapes.Rectangle; $r.Width = 80; $r.Height = 80; $r.Fill = [System.Windows.Media.Brushes]::SteelBlue
$rt = New-Object System.Windows.Media.RotateTransform; $r.RenderTransform = $rt; $r.RenderTransformOrigin = '0.5,0.5'; $w.Content = $r
$a = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 360, [TimeSpan]::FromSeconds(1)); $a.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
$rt.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $a)
$t = New-Object System.Windows.Threading.DispatcherTimer; $t.Interval = [TimeSpan]::FromSeconds($Seconds); $t.Add_Tick({ $w.Close() }); $t.Start()
$null = $w.ShowDialog()
'@
function Invoke-Installer([string[]]$Arguments, [switch]$WithPassword, [int]$ExpectExit = 0) {
    # A child process, like a user running the script; the password reaches -Password as a SecureString through a
    # wrapper (a SecureString cannot be passed on a command line), from an environment variable set for this call only.
    $log = Join-Path $work ("run-{0}.log" -f ($results.Count + 1))
    if ($WithPassword) { $env:WTF_LC_PASSWORD = $telegrafPw }
    try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $wrapper @Arguments *> $log; $code = $LASTEXITCODE }
    finally { Remove-Item Env:\WTF_LC_PASSWORD -ErrorAction SilentlyContinue }
    Write-Host "    install.ps1 $($Arguments -join ' ') -> exit $code$(if ($ExpectExit -and $code -eq $ExpectExit) { ' (the failure this step tests)' })"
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
    if (`$i + 1 -lt `$args.Count -and "`$(`$args[`$i + 1])" -notlike '-*') { `$v = `$args[`$i + 1]; if ("`$v" -in 'true', 'false') { `$v = "`$v" -eq 'true' }; `$h[`$k] = `$v; `$i++ } else { `$h[`$k] = `$true }
}
if (`$env:WTF_LC_PASSWORD) { `$h.Password = ConvertTo-SecureString `$env:WTF_LC_PASSWORD -AsPlainText -Force }
& '$(Join-Path $repo 'src\install.ps1')' @h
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
    $profilePath = Join-Path $PSScriptRoot 'fixtures\profiles\v1-rtx5090-amd.json'
    $base = @('-InfluxUrl', $url, '-InfluxVersion', '1', '-Database', 'pcmetrics', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out'), '-NonInteractive', '-Username', 'telegraf')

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
        $code = Invoke-Installer ($base + @('-VerifyTimeoutSec', '30')) -WithPassword -ExpectExit 4
        Assert ($code -eq 4) "exit $code, expected 4"
        Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue)) 'service left behind'
        Assert (-not (Test-Path (Join-Path $installDir 'telegraf.exe'))) 'telegraf.exe left behind'
        Assert (-not (Test-Path $manifest)) 'manifest written for a failed install'
        'exit 4, nothing left'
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
        "exit $code"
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
        $deadline = (Get-Date).AddSeconds(90); $h = $null
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Seconds 5
            $st = Read-TrayStatusFile -Path $sf
            $h = Get-TrayHealth -Records $st.Records -ServiceState "$((Get-Service $svc).Status)" -StatusFileExists $st.Exists
            if ($h.Collector.State -eq 'Healthy' -and $h.InfluxDB.State -eq 'Healthy') { break }
        }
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
        $code = Invoke-Installer @('-Upgrade', '-NonInteractive', '-VerifyTimeoutSec', '30', '-Interval', '15s', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out3')) -ExpectExit 4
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
    Test-Step 'benchmark from the tray: refused from an unprotected setup folder; a timed session runs, stops itself, is saved and marked' {
        $bs = Join-Path $trayDir 'Invoke-TrayBenchmark.ps1'
        $outcome = Join-Path $env:LOCALAPPDATA 'wintelefluxana\tray-benchmark.json'
        # A refusal is reported on stderr too: judged by the exit code and the outcome file, not as an error here.
        $run = { param([string[]]$a) $ErrorActionPreference = 'Continue'; & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $bs @a *> (Join-Path $work "bench-$($results.Count)-$(Get-Random).log"); $LASTEXITCODE }
        $name = "lifecycle tray benchmark $(Get-Random)"
        $req = ConvertTo-TrayBenchmarkRequest -Request @{ name = $name; durationSeconds = 5 }
        # The installer ran from this checkout, which the runner's user can change: refused.
        $code = & $run @('-Action', 'Start', '-Request', $req)
        Assert ($code -eq 1) "unprotected setup folder: exit $code"
        $o = Get-Content $outcome -Raw | ConvertFrom-Json
        Assert (-not $o.ok -and $o.message -like '*not protected*') "unprotected setup folder: $($o.message)"
        # The same scripts from an admin-only copy (as the release's setup folder is): it runs.
        $setupCopy = Join-Path $env:ProgramFiles "wtf-lc-setup-$(Get-Random)"
        $trayJson = Join-Path $trayDir 'tray.json'; $saved = [IO.File]::ReadAllText($trayJson)
        try {
            Copy-Item (Join-Path $repo 'src') $setupCopy -Recurse
            $j = $saved | ConvertFrom-Json; $j.setupDir = $setupCopy
            [IO.File]::WriteAllText($trayJson, ($j | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
            $code = & $run @('-Action', 'Start', '-Request', $req)
            $o = Get-Content $outcome -Raw | ConvertFrom-Json
            Assert ($code -eq 0 -and $o.ok) "timed session: exit $code, $($o.message)"
            $rec = Join-Path $env:LOCALAPPDATA "wintelefluxana\benchmarks\$($o.session)\session.json"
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
            Remove-Item $setupCopy -Recurse -Force -ErrorAction SilentlyContinue
        }
        Assert (-not (Find-TrayPathProblem -Path $trayDir)) 'tray folder changed'
        'refused unprotected; 5 s session completed, saved, 2 markers'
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
    Test-Step 'frame capture: -FrameCapture installs Intel''s PresentMon admin-only and records it; a benchmark measures real frames of the busiest app without a game name; kept by a plain upgrade' {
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

        # Real frames, no game named: a window that animates, run by a renamed copy of powershell.exe (not a desktop
        # app on the exclude list), is measured from the capture; the exact and sampled values name the same app.
        $bm = Join-Path $repo 'src\scripts'
        Import-Module (Join-Path $bm 'Benchmark.psm1') -Force
        $fdir = (New-Item -ItemType Directory -Force (Join-Path $work 'frames')).FullName
        Copy-Item (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') (Join-Path $fdir 'wtf-frames.exe')
        Set-Content -LiteralPath (Join-Path $fdir 'frames.ps1') -Encoding ascii -Value $script:FrameWindow
        $win = Start-Process (Join-Path $fdir 'wtf-frames.exe') -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $fdir 'frames.ps1'), '-Seconds', '25') -PassThru
        $ids = @()
        try {
            Start-Sleep -Seconds 4
            $out = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') -Name "lifecycle frames $(Get-Random)" -DurationSeconds 8 -NoInflux *>&1 | Out-String
            $s = Get-BenchmarkSession -Id latest; $ids += $s.id
            $r = $s.results
            Assert ($s.status -eq 'completed' -and $s.capture -and $s.capture.version -eq $pin.version) "session: $($s.status), capture $($s.capture | ConvertTo-Json -Compress)`n$out"
            if (-not $r.exact) {
                # What this machine presents at all: its session, dwm, WPF's rendering tier, and a direct capture of every process
                # (PresentMon's own output), with a browser window animating as a second source.
                $diag = New-Object System.Collections.Generic.List[string]
                $diag.Add("session id $([Diagnostics.Process]::GetCurrentProcess().SessionId); dwm running: $([bool](Get-Process dwm -ErrorAction SilentlyContinue)); window still open: $(-not $win.HasExited)")
                try { Add-Type -AssemblyName PresentationCore; $diag.Add("WPF render tier: $([System.Windows.Media.RenderCapability]::Tier -shr 16)") } catch { $diag.Add("WPF tier unknown: $_") }
                $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
                $ep = if ($edge) { Start-Process $edge -ArgumentList @("--user-data-dir=$(Join-Path $work 'edge')", '--no-first-run', '--app=data:text/html,<style>@keyframes s{to{transform:rotate(360deg)}}div{width:80px;height:80px;background:teal;animation:s 1s linear infinite}</style><div></div>') -PassThru }
                Start-Sleep -Seconds 3
                $dcsv = Join-Path $work 'diag.csv'
                $psi = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:ProgramFiles 'wintelefluxana\presentmon\PresentMon.exe'), "--output_file `"$dcsv`" --session_name wtf_diag --stop_existing_session --timed 6 --terminate_after_timed"
                $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
                $pp = [Diagnostics.Process]::Start($psi); $e = $pp.StandardError.ReadToEndAsync(); $o = $pp.StandardOutput.ReadToEnd(); $null = $pp.WaitForExit(30000)
                $diag.Add("PresentMon exit $($pp.ExitCode); stdout: $(($o -split "`n" | Select-Object -Last 12) -join ' | '); stderr: $($e.Result)")
                $diag.Add("apps presenting: $(if (Test-Path $dcsv) { (Import-Csv $dcsv | Group-Object Application | ForEach-Object { "$($_.Name)=$($_.Count)" }) -join ', ' } else { 'no CSV' })")
                if ($ep -and -not $ep.HasExited) { Stop-Process -Id $ep.Id -Force -ErrorAction SilentlyContinue }
                Write-Host ($diag -join "`n")
                throw "no exact values ($($r.notes)). Diagnosis: $($diag -join ' || ')"
            }
            Assert ($r.exact -and $r.app -eq 'wtf-frames' -and $r.app_source -eq 'capture') "exact $($r.exact), app '$($r.app)' ($($r.app_source)); notes: $($r.notes)`n$out"
            Assert ([int]$r.frames -ge 50 -and [double]$r.fps_avg -gt 5 -and $r.capture_complete) "frames $($r.frames), fps $($r.fps_avg), complete $($r.capture_complete)"
            $cap = Join-Path $env:ProgramData "wintelefluxana\captures\$($s.id)"
            Assert ((Test-Path (Join-Path $cap 'presentmon.csv')) -and -not @(Find-ServiceTrustProblem -Path $cap | Where-Object Scope -eq 'tree').Count) "capture folder $cap missing or not admin-only"
            Assert (-not @(Get-Process -Name PresentMon -ErrorAction SilentlyContinue).Count) 'PresentMon still running after a timed session'
            $frames = "$($r.frames) frames, $($r.fps_avg) FPS"

            # A session stopped by Stop-Benchmark: it stops its own PresentMon.
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Start-Benchmark.ps1') -Name "lifecycle stop $(Get-Random)" -NoInflux *>&1
            $s = @(Get-BenchmarkSession -Active)[0]; if ($s) { $ids += $s.id }
            Assert ($s -and $s.capture -and [bool](Get-Process -Id $s.capture.pid -ErrorAction SilentlyContinue)) "untimed capture not running: $($s.capture | ConvertTo-Json -Compress)"
            Assert ((Get-Process -Id $s.capture.pid).Path -eq (Join-Path $env:ProgramData "wintelefluxana\captures\$($s.id)\PresentMon.exe")) 'PresentMon does not run from the session''s capture folder'
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Status aborted -NoInflux *>&1
            Assert (-not (Get-Process -Id $s.capture.pid -ErrorAction SilentlyContinue)) 'PresentMon still running after Stop-Benchmark'
        } finally {
            if (-not $win.HasExited) { Stop-Process -Id $win.Id -Force -ErrorAction SilentlyContinue }
            foreach ($i in $ids) { Remove-Item (Join-Path $env:LOCALAPPDATA "wintelefluxana\benchmarks\$i") -Recurse -Force -ErrorAction SilentlyContinue }
        }
        # A plain upgrade keeps the copy as it is (same file: not downloaded again).
        $hash = (Get-FileHash $pmExe).Hash
        $code = Invoke-Installer @('-Upgrade', '-SkipVerify', '-NonInteractive', '-ProfilePath', $profilePath, '-OutputDir', (Join-Path $work 'out-fc2'))
        Assert ($code -in 0, 10 -and (Get-FileHash $pmExe).Hash -eq $hash -and (& $script:ExactColumns (Join-Path $work 'out-fc2'))) "plain upgrade: exit $code, kept $(Test-Path $pmExe)"
        "installed and recorded (PresentMon $($pin.version)); measured wtf-frames.exe without a game name: $frames; stopped its own PresentMon; kept"
    }
    Test-Step 'untrusted session files: no program or capture path from them is used, no unrelated process is stopped, links are refused' {
        $bm = Join-Path $repo 'src\scripts'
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
            $null = & powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $bm 'Stop-Benchmark.ps1') -Id $id -NoInflux *>&1
            $r = Get-Content -LiteralPath (Join-Path $d 'session.json') -Raw | ConvertFrom-Json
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
            Remove-Item (Join-Path $root $id) -Recurse -Force -ErrorAction SilentlyContinue
        }
        'planted program not run, unrelated process untouched, planted CSV not read, junction refused'
    }
    Test-Step 'frame capture and failed upgrades: turning it off, or on, is rolled back with the rest' {
        $pmDir = Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'; $pmExe = Join-Path $pmDir 'PresentMon.exe'
        $fail = @('-Upgrade', '-NonInteractive', '-VerifyTimeoutSec', '30', '-Interval', '15s', '-ProfilePath', $profilePath)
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
    Test-Step 'uninstall removes everything it installed' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& '$(Join-Path $repo 'src\uninstall.ps1')' -Confirm:`$false; exit `$LASTEXITCODE" *> (Join-Path $work 'uninstall.log')
        $code = $LASTEXITCODE
        Assert ($code -eq 0) "exit $code"
        Assert (-not (Get-Service $svc -ErrorAction SilentlyContinue)) 'service still registered'
        Assert (-not (Test-Path $installDir)) "$installDir still exists"
        Assert (-not (Test-Path $manifest)) 'manifest still exists'
        Assert (-not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'tray task still registered'
        Assert (-not (Test-Path $trayDir) -and -not (Test-Path $statusDir)) 'tray folders still exist'
        Assert (-not (Test-Path (Join-Path $env:ProgramFiles 'wintelefluxana\presentmon'))) 'frame capture folder still exists'
        Assert (-not (Test-Path (Join-Path $env:ProgramData 'wintelefluxana\captures'))) 'benchmark captures still exist'
        Assert (-not @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { "$($_.CommandLine)" -like '*\tray\Start-Tray.ps1*' }).Count) 'tray still running'
        'exit 0'
    }
} finally {
    if ($influx -and -not $influx.HasExited) { Stop-Process -Id $influx.Id -Force }
    if (Get-Service $svc -ErrorAction SilentlyContinue) { Write-Warning "Cleaning up $svc after a failure"; Stop-Service $svc -Force -ErrorAction SilentlyContinue; & sc.exe delete $svc | Out-Null }
    if (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $trayTask -Confirm:$false }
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
