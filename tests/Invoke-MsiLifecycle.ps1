<#
.SYNOPSIS
Lifecycle test of the Windows Installer package: builds two UNSIGNED test versions and really installs, upgrades,
repairs, fails and uninstalls them, with a real collector service. For CI runners (throw-away Windows VMs) only.

.DESCRIPTION
The packages are 99.0.1 and 99.0.2 of this tree (test versions, never released), built with tools/Build-Msi.ps1. 99.0.1
is a package without the 2.0 programs, as 1.x has; 99.0.2 has the app and the collector as a release has them
(tools/Build-Programs.ps1), only unsigned. So that install.ps1 checks and accepts them without an -AllowUntrusted switch,
the dependencies.json in that test package, and nowhere else, pins the two.

The collector is installed by the package's own install.ps1 (what the wizard runs) against a temporary InfluxDB 1.x with
the fixture hardware profile, and, for the take-over, by the published 1.13.1 (its ZIP, and its get.ps1; both pinned
by SHA-256). After each step: one copy of the installer, one entry in Windows' installed apps, the service's state.

Forced failures use a copy of a built package with one more action that fails after the files are installed, a
stand-in uninstaller, and an install manifest that is not trusted.

A collector the package did not set up (1.13.1 with the package installed over it) must stay, as it was, when the
package is removed; one the package's install.ps1 set up or took over is uninstalled.

Refuses to run outside CI unless -AllowOnThisMachine: it installs and removes packages and a real service under
C:\Program Files, and runs msiexec as SYSTEM.
#>
[CmdletBinding()]
param([switch]$AllowOnThisMachine, [string]$ResultPath, [string]$LogDirectory)
$ErrorActionPreference = 'Stop'
trap { if ($env:GITHUB_ACTIONS -eq 'true') { Write-Host "::error title=MSI lifecycle aborted::$(($_ | Out-String).Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A'))" }; break }
if ($env:GITHUB_ACTIONS -ne 'true' -and -not $AllowOnThisMachine) { throw 'This test installs packages and a real Windows service. It runs in CI; pass -AllowOnThisMachine to run it here anyway.' }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run from an elevated shell.' }
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Influx.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Tray.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\AppStartup.psm1') -Force
Import-Module (Join-Path $repo 'tools\Msi.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force      # Invoke-AsStandardUser

$system = [Environment]::GetFolderPath('System')
$winPs = "$system\WindowsPowerShell\v1.0\powershell.exe"
$svc = 'wintelefluxana-telegraf'
$trayTask = 'wintelefluxana-tray'
$systemTask = 'wtf-msi-lifecycle-system'
$rootDir = Join-Path $env:ProgramFiles 'wintelefluxana'
$setupDir = Join-Path $rootDir 'setup'
$trayDir = Join-Path $rootDir 'tray'
$dataDir = Join-Path $env:ProgramData 'wintelefluxana\telegraf'
$manifest = Get-WtfManifestPath
$pkgDir = Join-Path $env:ProgramFiles 'wintelefluxana-setup'
$pkgKey = 'HKLM:\SOFTWARE\wintelefluxana\Package'
$shortcut = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\wintelefluxana setup.lnk'
$appShortcut = Get-StartMenuPath
$appDir = Join-Path $rootDir 'app'
$profilePath = Join-Path $PSScriptRoot 'fixtures\profiles\v1-rtx5090-amd.json'
$old = '99.0.1'; $new = '99.0.2'
foreach ($x in @(@('the service', [bool](Get-Service $svc -ErrorAction SilentlyContinue)), @('an install manifest', (Test-Path $manifest)),
                 @('a package record', (Test-Path $pkgKey)), @($pkgDir, (Test-Path $pkgDir)), @($setupDir, (Test-Path $setupDir)))) {
    if ($x[1]) { throw "This machine already has $($x[0]); not touching it." }
}

$work = Join-Path ([IO.Path]::GetTempPath()) ('wtf-msilc-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$logs = if ($LogDirectory) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($LogDirectory) } else { Join-Path $work 'logs' }
foreach ($d in $work, $logs) { [void][IO.Directory]::CreateDirectory($d) }
$results = New-Object Collections.Generic.List[object]
$script:runs = 0
$script:lastLog = $null

# ------------------------------------------------------------------ test helpers
function Assert([bool]$c, [string]$m) { if (-not $c) { throw $m } }
function Write-CiError([string]$Title, [string]$Text) {
    # GitHub annotations are readable without signing in (job logs are not), so failures are reported there too.
    if ($env:GITHUB_ACTIONS -ne 'true') { return }
    $enc = $Text.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A')
    if ($enc.Length -gt 3500) { $enc = $enc.Substring($enc.Length - 3500) }
    Write-Host "::error title=$($Title.Replace(',', ' ').Replace(':', ' '))::$enc"
}
function Get-LogProblem([string]$Log) {
    if (-not $Log -or -not (Test-Path -LiteralPath $Log)) { return '' }
    $lines = @(Get-Content -LiteralPath $Log)
    $hit = @($lines | Select-String -Pattern 'return value 3|WixQuietExec|^Error |: Error |ERROR:' -Context 3, 1 | Select-Object -Last 8 | ForEach-Object { $_.ToString() })
    if (-not $hit.Count) { $hit = @($lines | Select-Object -Last 25) }
    $hit -join "`n"
}
function Test-Step([string]$Name, [scriptblock]$Body) {
    $script:lastLog = $null
    try { $d = & $Body; $ok = $true } catch { $ok = $false; $d = "$_" }
    $results.Add([pscustomobject]@{ Name = $Name; Passed = $ok; Detail = "$d" })
    if (-not $ok) {
        $text = "$d`n---- $($script:lastLog):`n$(Get-LogProblem $script:lastLog)"
        Write-CiError "MSI lifecycle: $Name" $text
        Write-Host $text
    }
    Write-Host ("[{0}] {1}{2}" -f $(if ($ok) { '+' } else { '-' }), $Name, $(if ($d) { " - $d" })) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
}
function New-LogPath([string]$Name) { $script:runs++; Join-Path $logs ('{0:d2}-{1}.log' -f $script:runs, $Name) }

# ------------------------------------------------------------------ Windows Installer
function Invoke-Msi([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string[]]$Arguments, [int]$Expect = 0) {
    <# msiexec without a window, with a verbose log; returns the log's path. #>
    $log = New-LogPath "msi-$Name"; $script:lastLog = $log
    $p = Start-Process -FilePath "$system\msiexec.exe" -ArgumentList ($Arguments + @('/qn', '/norestart', '/l*v', "`"$log`"")) -PassThru
    $null = $p.Handle
    if (-not $p.WaitForExit(600000)) { $p.Kill(); throw "msiexec did not finish within 10 minutes ($Name)" }
    Write-Host "    msiexec $($Arguments -join ' ') -> $($p.ExitCode)$(if ($Expect -and $p.ExitCode -eq $Expect) { ' (the failure this step tests)' })"
    Assert ($p.ExitCode -eq $Expect) "msiexec exit $($p.ExitCode), expected $Expect ($Name)"
    $log
}
function Get-LogText([string]$Log) { [IO.File]::ReadAllText($Log) }
# The deferred uninstaller action: scheduled (ran), or skipped by its condition. Both are asserted, so a changed log
# format fails a step instead of passing it.
function Assert-CollectorRemovalRan([string]$Log) { Assert ((Get-LogText $Log) -match 'Action=RemoveCollector,') 'Windows Installer did not run the uninstaller action' }
function Assert-CollectorRemovalSkipped([string]$Log) {
    $t = Get-LogText $Log
    Assert ($t -notmatch 'Action=RemoveCollector,') 'Windows Installer ran the uninstaller action'
    Assert ($t -match 'Skipping action: RemoveCollector \(condition is false\)') 'the log does not say the uninstaller action was skipped'
}
function New-FailingMsi([string]$Source, [string]$Destination) {
    <# A copy of a built package with one more action, after the files are installed, that fails: a forced failure in the middle. #>
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
    $installer = New-Object -ComObject WindowsInstaller.Installer
    $com = { param($o, $kind, $member, [object[]]$values) $o.GetType().InvokeMember($member, $kind, $null, $o, $values) }
    $db = & $com $installer 'InvokeMethod' 'OpenDatabase' @("$Destination", [int]1)
    foreach ($sql in @(
            "INSERT INTO ``CustomAction`` (``Action``,``Type``,``Source``,``Target``) VALUES ('WtfTestFail', 3106, 'TARGETDIR', '""[System64Folder]cmd.exe"" /c exit 1')",
            "INSERT INTO ``InstallExecuteSequence`` (``Action``,``Condition``,``Sequence``) VALUES ('WtfTestFail', 'NOT REMOVE=""ALL""', 4001)")) {
        $view = & $com $db 'InvokeMethod' 'OpenView' @("$sql")
        $null = & $com $view 'InvokeMethod' 'Execute' @()
        $null = & $com $view 'InvokeMethod' 'Close' @()
        $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($view)
    }
    $summary = & $com $db 'GetProperty' 'SummaryInformation' @([int]3)
    $null = & $com $summary 'SetProperty' 'Property' @([int]9, "{$([guid]::NewGuid().ToString().ToUpperInvariant())}")      # another package code
    $null = & $com $summary 'InvokeMethod' 'Persist' @()
    $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($summary)
    $null = & $com $db 'InvokeMethod' 'Commit' @()
    foreach ($o in $db, $installer) { $null = [Runtime.InteropServices.Marshal]::FinalReleaseComObject($o) }
    [GC]::Collect(); [GC]::WaitForPendingFinalizers()
}

# ------------------------------------------------------------------ what is on the PC
function Get-InstalledAppsEntry {
    foreach ($viewName in 'Registry64', 'Registry32') {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]$viewName)
        $all = $base.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
        foreach ($n in $all.GetSubKeyNames()) {
            $k = $all.OpenSubKey($n)
            if ("$($k.GetValue('DisplayName', ''))" -like 'wintelefluxana*') {
                [pscustomobject]@{ Key = $n; Version = "$($k.GetValue('DisplayVersion', ''))"; Hidden = [int]$k.GetValue('SystemComponent', 0) -eq 1; UninstallString = "$($k.GetValue('UninstallString', ''))" }
            }
            $k.Dispose()
        }
        $all.Dispose(); $base.Dispose()
    }
}
function Assert-StartMenu {
    <#
    Our entries in the Start menu, for every user and for this one: the package's "wintelefluxana setup" with -Package, and
    with -App the installed app's "wintelefluxana". One of each at the most, and never two that open the same.
    #>
    param([switch]$Package, [switch]$App)
    $folders = @([Environment]::GetFolderPath('CommonPrograms'), [Environment]::GetFolderPath('Programs'), [Environment]::GetFolderPath('CommonStartup'), [Environment]::GetFolderPath('Startup')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
    $found = @(Get-ChildItem -LiteralPath $folders -Recurse -File -Filter '*.lnk' | Where-Object { $_.Name -like '*wintelefluxana*' -or "$((Get-StartMenuEntry -Path $_.FullName).Target)$((Get-StartMenuEntry -Path $_.FullName).Arguments)" -like '*wintelefluxana*' } | ForEach-Object FullName | Sort-Object -Unique)
    $want = @(@(if ($Package) { $shortcut }) + @(if ($App) { $appShortcut }) | Sort-Object)
    Assert (($found -join '|') -ieq ($want -join '|')) "Start menu entries: $($found -join ', '); expected: $($want -join ', ')"
    if ($Package) { $l = Get-StartMenuEntry -Path $shortcut; Assert ($l.Target -ieq $winPs -and $l.Arguments -like "*-File `"$pkgDir\msi\Open-Setup.ps1`"") "the package's entry starts $($l.Target) $($l.Arguments)" }
    if ($App) { $l = Get-StartMenuEntry -Path $appShortcut; Assert ($l.Target -ieq (Join-Path $appDir 'wintelefluxana.exe') -and $l.Arguments -ceq 'open') "the app's entry starts $($l.Target) $($l.Arguments)" }
}
function Assert-Notice([string]$Folder, [switch]$Program) {
    <# The third-party notices and licences in an installed folder are this tree's; a program's folder also has .NET's. #>
    foreach ($f in @('THIRD-PARTY-NOTICES.txt') + @(Get-ChildItem -LiteralPath (Join-Path $repo 'src\licenses') -File | ForEach-Object { "licenses\$($_.Name)" })) {
        Assert ((Test-Path -LiteralPath (Join-Path $Folder $f)) -and (Get-FileHash -LiteralPath (Join-Path $Folder $f)).Hash -eq (Get-FileHash -LiteralPath (Join-Path $repo "src\$f")).Hash) "$Folder has no $f, or another one"
    }
    if ($Program) { foreach ($f in 'dotnet-LICENSE.txt', 'dotnet-THIRD-PARTY-NOTICES.txt') { Assert (Test-Path -LiteralPath (Join-Path $Folder "licenses\$f")) "$Folder has no licenses\$f" } }
}
function Assert-InstalledProgram([ValidateSet('app', 'collector')][string]$Kind) {
    <# The program of 99.0.2 is installed: intact, recorded as trusted by its pin without any opt-in, with its notices. Returns its folder. #>
    $m = Read-WtfManifest -Path $manifest; $r = $m.settings.$Kind
    Assert ($r -and $r.trust -eq 'pinned' -and $r.version -eq $new -and $r.manifestSha256 -eq $programs[$Kind]) "the manifest records the $Kind as $($r | ConvertTo-Json -Compress)"
    Assert (-not $m.settings."allowUntrusted$Kind") "installed with an -AllowUntrusted switch"
    $why = Test-CollectorPackage -Path $r.path -Kind $Kind
    Assert (-not $why) "the installed $Kind is not intact: $why"
    Assert-Notice $r.path -Program
    $r.path
}
function Get-SetupProcess {
    <# A setup window that was opened: the launcher, or the installer it starts. The tests' own installer runs go through a wrapper. #>
    @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { "$($_.CommandLine)" -match 'Open-Setup\.ps1|Invoke-TrayAction\.ps1' })
}
function Get-CollectorState {
    <# One line that changes when the service is restarted or stopped, or when the install or its config changes. #>
    $s = Get-CimInstance Win32_Service -Filter "Name='$svc'"
    if (-not $s) { return 'absent' }
    $started = if ($s.ProcessId) { (Get-Process -Id $s.ProcessId).StartTime.Ticks } else { 0 }
    "$($s.State)|$($s.ProcessId)|$started|$(if (Test-Path $manifest) { (Get-FileHash $manifest).Hash })|$(if (Test-Path (Join-Path $dataDir 'telegraf.conf')) { (Get-FileHash (Join-Path $dataDir 'telegraf.conf')).Hash })"
}
function Assert-State {
    <#
    -Package: the installed package's version ('' for none). -Setup: an installer copy of an earlier install is still in
    <InstallRoot>\setup. -Service: Running or absent. One installed-apps entry with a package, none without.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Package, [switch]$Setup, [Parameter(Mandatory)][ValidateSet('Running', 'absent')][string]$Service)
    $entries = @(Get-InstalledAppsEntry)
    $visible = @($entries | Where-Object { -not $_.Hidden }); $hidden = @($entries | Where-Object { $_.Hidden })
    $seen = "entries: $(($entries | ForEach-Object { "$($_.Key) $($_.Version)$(if ($_.Hidden) { ' hidden' })" }) -join ', ')"
    if ($Package) {
        $code = Get-WtfMsiProductCode $Package
        Assert (Test-Path (Join-Path $pkgDir 'install.ps1')) "no installer in $pkgDir"
        Assert (((Get-Content (Join-Path $pkgDir 'VERSION') -TotalCount 1).Trim()) -eq $Package) "$pkgDir is not $Package"
        $record = Get-ItemProperty -Path $pkgKey
        Assert ($record.Version -eq $Package -and $record.ProductCode -eq $code -and $record.InstallFolder -eq "$pkgDir\") "record: $($record.Version) $($record.ProductCode) $($record.InstallFolder)"
        Assert ($visible.Count -eq 1 -and $visible[0].Key -eq 'wintelefluxana' -and $visible[0].Version -eq $Package) "installed apps should show one entry, $Package; $seen"
        Assert ($hidden.Count -eq 1 -and $hidden[0].Key -eq $code) "one Windows Installer product, $code; $seen"
        Assert (Test-Path $shortcut) 'no Start menu entry'
    } else {
        # The listing only when the folder is there: for one that is not, -Recurse searches all of Program Files for its name (minutes).
        if (Test-Path $pkgDir) { throw "$pkgDir is still there: $((Get-ChildItem $pkgDir -Recurse -Force -ErrorAction SilentlyContinue | Select-Object -First 5 -ExpandProperty FullName) -join ', ')" }
        Assert (-not (Test-Path $pkgKey)) 'the package record is still there'
        Assert (-not $entries.Count) "installed apps should show nothing; $seen"
        Assert (-not (Test-Path $shortcut)) 'the Start menu entry is still there'
    }
    Assert ([bool](Test-Path $setupDir) -eq [bool]$Setup) "$setupDir $(if ($Setup) { 'is missing' } else { 'is there: a second installer copy' })"
    Assert (-not @(Get-ChildItem $rootDir -Directory -ErrorAction SilentlyContinue | Where-Object Name -Match '^setup\.').Count) 'a setup.old-* or setup.new-* folder was left'
    $s = Get-Service $svc -ErrorAction SilentlyContinue
    if ($Service -eq 'Running') { Assert ($s -and $s.Status -eq 'Running') "the service is $(if ($s) { $s.Status } else { 'absent' }), expected running" }
    else { Assert (-not $s) "the service is still registered ($($s.Status))" }
}
function Get-TrayState {
    <# The tray and the installer copy it runs: their files, its tray.json's setup folder among them, and its task. #>
    @(Get-FileList $trayDir) + @(Get-FileList $setupDir) + @(Export-ScheduledTask -TaskName $trayTask) -join "`n"
}
function Get-FileList([string]$Folder) {
    $at = (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\')
    Get-ChildItem -LiteralPath $at -Recurse -File -Force | ForEach-Object { "$($_.FullName.Substring($at.Length + 1))|$((Get-FileHash -LiteralPath $_.FullName).Hash)" } | Sort-Object
}
function Assert-PackageFiles([string]$Payload) {
    $diff = @(Compare-Object @(Get-FileList $Payload) @(Get-FileList $pkgDir))
    Assert (-not $diff.Count) "$pkgDir differs from the payload: $(($diff | Select-Object -First 5 | ForEach-Object { "$($_.SideIndicator) $($_.InputObject.Split('|')[0])" }) -join ', ')"
}

function Get-WindowText([int]$ProcessId) {
    <# The texts of a program's windows, for the message when it waits for something nobody answers. #>
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    $mine = New-Object Windows.Automation.PropertyCondition ([Windows.Automation.AutomationElement]::ProcessIdProperty), $ProcessId
    @([Windows.Automation.AutomationElement]::RootElement.FindAll('Children', $mine) | ForEach-Object { $_.FindAll('Subtree', [Windows.Automation.Condition]::TrueCondition) } |
            ForEach-Object { $_.Current.Name } | Where-Object { $_ } | Select-Object -Unique -First 40) -join ' | '
}
function Wait-App {
    <# Runs a window of the app until -Done says so or it ends by itself; closes it. Returns its exit code. #>
    param([Parameter(Mandatory)][string]$Program, [Parameter(Mandatory)][string]$Arguments, [scriptblock]$Done = { $false }, [int]$Minutes = 6)
    $p = Start-Process -FilePath $Program -ArgumentList $Arguments -PassThru
    $null = $p.Handle
    $deadline = (Get-Date).AddMinutes($Minutes)
    while (-not $p.HasExited -and -not (& $Done)) {
        if ((Get-Date) -gt $deadline) { $shows = Get-WindowText $p.Id; $p.Kill(); throw "the window of '$Arguments' was still open after $Minutes minutes. It shows: $shows" }
        Start-Sleep -Seconds 2
    }
    if (-not $p.HasExited) { Start-Sleep -Seconds 5; $null = $p.CloseMainWindow(); if (-not $p.WaitForExit(30000)) { $p.Kill(); throw "the window of '$Arguments' did not close" } }
    $p.ExitCode
}

# ------------------------------------------------------------------ the installer and the uninstaller, as a person runs them
function Invoke-Installer {
    <# install.ps1 of -From in a child process; the password reaches -Password as a SecureString, from a variable set for this call. #>
    param([string[]]$Arguments, [switch]$WithPassword, [string]$From = $pkgDir, [string]$Name = 'install')
    $log = New-LogPath $Name; $script:lastLog = $log
    if ($WithPassword) { $env:WTF_LC_PASSWORD = $telegrafPw }
    $env:WTF_LC_FROM = $From
    try { & $winPs -NoProfile -ExecutionPolicy Bypass -File $wrapper @Arguments *> $log; $code = $LASTEXITCODE }
    finally { Remove-Item Env:\WTF_LC_PASSWORD, Env:\WTF_LC_FROM -ErrorAction SilentlyContinue }
    Write-Host "    install.ps1 ($Name) -> exit $code"
    if ($code -notin 0, 10) { Get-Content $log -Tail 20 | ForEach-Object { Write-Host "      $_" }; throw "install.ps1 exit $code" }
}
function Invoke-UninstallButton([int]$Expect = 0) {
    <# The installed apps entry's script, elevated already, asking nothing; returns its output. #>
    $log = New-LogPath 'uninstall-button'; $script:lastLog = $log
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & $winPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $pkgDir 'msi\Remove-Package.ps1') -NonInteractive *> $log; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $eap }
    Write-Host "    Remove-Package.ps1 -NonInteractive -> exit $code$(if ($Expect -and $code -eq $Expect) { ' (what this step tests)' })"
    Assert ($code -eq $Expect) "Remove-Package.ps1 exit $code, expected $Expect`: $(Get-Content $log -Raw)"
    Get-Content $log -Raw
}
function Invoke-AsSystem([Parameter(Mandatory)][string]$Command) {
    <# Runs a command as SYSTEM through a scheduled task, as management tools install; returns its output and exit code. #>
    $id = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $script = Join-Path $work "system-$id.ps1"; $out = Join-Path $work "system-$id.out"; $done = Join-Path $work "system-$id.code"
    [IO.File]::WriteAllText($script, "& { $Command } *> '$out'`r`n[IO.File]::WriteAllText('$done', `"`$LASTEXITCODE`")`r`n", (New-Object Text.UTF8Encoding $true))
    $action = New-ScheduledTaskAction -Execute $winPs -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
    Register-ScheduledTask -TaskName $systemTask -Action $action -Principal (New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -RunLevel Highest) -Force | Out-Null
    try {
        Start-ScheduledTask -TaskName $systemTask
        $deadline = (Get-Date).AddMinutes(10)
        while (-not (Test-Path -LiteralPath $done)) { Assert ((Get-Date) -lt $deadline) 'the SYSTEM task did not finish within 10 minutes'; Start-Sleep -Seconds 2 }
        Start-Sleep -Seconds 1
        [pscustomobject]@{ Code = [IO.File]::ReadAllText($done); Output = if (Test-Path -LiteralPath $out) { Get-Content -LiteralPath $out -Raw } else { '' } }
    } finally { Unregister-ScheduledTask -TaskName $systemTask -Confirm:$false }
}

$wrapper = Join-Path $work 'run-install.ps1'
[IO.File]::WriteAllText($wrapper, @"
`$h = @{}
for (`$i = 0; `$i -lt `$args.Count; `$i++) {
    `$k = "`$(`$args[`$i])".TrimStart('-')
    if (`$i + 1 -lt `$args.Count -and "`$(`$args[`$i + 1])" -notlike '-*') { `$v = `$args[`$i + 1]; if ("`$v" -in 'true', 'false') { `$v = "`$v" -eq 'true' }; `$h[`$k] = `$v; `$i++ } else { `$h[`$k] = `$true }
}
if (`$env:WTF_LC_PASSWORD) { `$h.Password = ConvertTo-SecureString `$env:WTF_LC_PASSWORD -AsPlainText -Force }
& (Join-Path `$env:WTF_LC_FROM 'install.ps1') @h
exit `$LASTEXITCODE
"@, (New-Object Text.UTF8Encoding $false))

# ------------------------------------------------------------------ the packages under test, and the published 1.13.1
$msi = @{}; $payload = @{}; $failing = @{}
$programs = @{}      # the SHA-256 of each 2.0 program's manifest, as the test package pins it
foreach ($v in $old, $new) {
    Write-Host "Building the test packages: $v"
    $with = @{}
    if ($v -eq $new) {
        $built = & (Join-Path $repo 'tools\Build-Programs.ps1') -Version $v -OutDir (Join-Path $work 'programs')
        $with = @{ AppDir = $built.AppPackage; CollectorDir = $built.CollectorPackage }
    }
    & (Join-Path $repo 'tools\Build-Release.ps1') -Version $v -OutDir (Join-Path $work "release-$v") -TestBuild @with 6>$null 3>$null | Out-Null
    $payload[$v] = Join-Path $work "payload-$v"
    New-WtfMsiPayload -ReleaseStage (Join-Path $work "release-$v\wintelefluxana-$v") -Destination $payload[$v]
    if ($v -eq $new) {
        $deps = Join-Path $payload[$v] 'dependencies.json'; $text = [IO.File]::ReadAllText($deps)
        foreach ($k in 'collector', 'app') {
            $programs[$k] = (Get-FileHash -LiteralPath (Join-Path $payload[$v] "$k\$((Get-ProgramKind -Kind $k).Manifest)") -Algorithm SHA256).Hash.ToLower()
            $pin = [regex]"(?s)(\r?\n  `"$k`": \{.*?`"pinned`": \[)\]"
            Assert ($pin.IsMatch($text)) "no empty $k.pinned in dependencies.json"
            $text = $pin.Replace($text, "`$1{ `"version`": `"$v`", `"manifestSha256`": `"$($programs[$k])`" }]", 1)
        }
        [IO.File]::WriteAllText($deps, $text, (New-Object Text.UTF8Encoding $false))
    }
    $msi[$v] = (& (Join-Path $repo 'tools\Build-Msi.ps1') -PayloadDir $payload[$v] -Version $v -OutDir (Join-Path $work 'msi') -TestBuild).Msi
    $failing[$v] = Join-Path $work "msi\failing-$v.msi"
    New-FailingMsi $msi[$v] $failing[$v]
}
$published = Join-Path $work '1.13.1'; [void][IO.Directory]::CreateDirectory($published)
foreach ($f in @(@('get.ps1', 'e93a3dbbac873a4c6b49517730e706e77a7f08d01d17d55d0cd0d4f616e5f458'),
                 @('wintelefluxana-1.13.1.zip', '2e7e30280740d6706208ca100100a0a1bd071c394a49de680cad3377b752f013'))) {
    $to = Join-Path $published $f[0]
    Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/Berman510/wintelefluxana/releases/download/v1.13.1/$($f[0])" -OutFile $to
    $have = (Get-FileHash -LiteralPath $to -Algorithm SHA256).Hash
    if ($have -ne $f[1]) { throw "$($f[0]) of v1.13.1 has SHA-256 $have, expected $($f[1])" }
}

# ------------------------------------------------------------------ downloads once, then a temporary InfluxDB 1.x
if (-not $env:WTF_DOWNLOAD_CACHE) {
    $env:WTF_DOWNLOAD_CACHE = Join-Path $work 'cache'
    [void][IO.Directory]::CreateDirectory($env:WTF_DOWNLOAD_CACHE)
    foreach ($n in 'telegraf', 'hwinfo-telegraf-plugin') {
        $dl = Save-WtfDependency -Name $n -Directory (Join-Path $work "fill-$n")
        Copy-Item -LiteralPath $dl.Download -Destination $env:WTF_DOWNLOAD_CACHE
    }
}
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
    $connect = @('-InfluxUrl', $url, '-InfluxVersion', '1', '-Database', 'pcmetrics', '-Username', 'telegraf', '-ProfilePath', $profilePath,
        '-OutputDir', (Join-Path $work 'out'), '-NonInteractive', '-SkipVerify', '-Tray', '-TrayUser', $env:USERNAME)
    $upgrade = @('-Upgrade', '-NonInteractive', '-SkipVerify', '-ProfilePath', $profilePath)

    # ---------------------------------------------------------------- the package on its own
    Test-Step 'fresh install (msiexec /i /qn): the package only, no window, no collector' {
        $log = Invoke-Msi 'fresh' @('/i', "`"$($msi[$old])`"")
        Assert-State -Package $old -Service absent
        Assert (-not (Test-Path $manifest)) 'an install manifest was written'
        Assert-StartMenu -Package
        Assert ((Get-LogText $log) -notmatch 'OpenSetup') 'setup was offered or started without an interface'
        Start-Sleep -Seconds 3
        Assert (-not (Get-SetupProcess).Count) 'a setup process is running'
        "$old installed; one installed-apps entry"
    }
    Test-Step 'the installed folder is accepted as the package: the payload byte for byte, and only administrators can change it' {
        Assert-PackageFiles $payload[$old]
        # No double quotes in the command: Windows PowerShell drops them from a native program's arguments.
        $r = & $winPs -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$pkgDir\scripts\Wtf.Common.psm1'; `$p = Get-WtfPackage; (`$p.IsPackage, `$p.Problem) -join '|'"
        Assert ("$r" -eq 'True|') "Get-WtfPackage: $r ($((Get-Acl $pkgDir).Sddl))"
        Assert (Invoke-AsStandardUser { try { [IO.File]::WriteAllText((Join-Path $pkgDir 'planted.txt'), 'x'); $false } catch { $true } }) 'a user can write in the package folder'
        Assert (Invoke-AsStandardUser { try { [IO.File]::AppendAllText((Join-Path $pkgDir 'msi\Remove-Collector.ps1'), '#'); $false } catch { $true } }) 'a user can change the script SYSTEM runs'
        $link = (New-Object -ComObject WScript.Shell).CreateShortcut($shortcut)
        Assert ($link.TargetPath -eq $winPs -and $link.Arguments -like "*-File `"$pkgDir\msi\Open-Setup.ps1`"") "Start menu entry: $($link.TargetPath) $($link.Arguments)"
        $entry = @(Get-InstalledAppsEntry | Where-Object { -not $_.Hidden })[0]
        Assert ($entry.UninstallString -like "`"$winPs`" *-File `"$pkgDir\msi\Remove-Package.ps1`"") "UninstallString: $($entry.UninstallString)"
        'Get-WtfPackage accepts it; files equal the payload'
    }
    Test-Step 'msiexec /x with no collector install: only the package is removed' {
        $log = Invoke-Msi 'remove-bare' @('/x', (Get-WtfMsiProductCode $old))
        Assert-CollectorRemovalRan $log
        Assert ((Get-LogText $log) -match 'No collector install is recorded') 'the action did not say there is nothing to uninstall'
        Assert-State -Package '' -Service absent
        'removed'
    }
    Test-Step 'a failure in the middle of an install leaves nothing behind' {
        $log = Invoke-Msi 'fail-install' @('/i', "`"$($failing[$old])`"") -Expect 1603
        Assert ((Get-LogText $log) -match 'WtfTestFail') 'the forced failure did not happen'
        Assert-State -Package '' -Service absent
        'exit 1603, nothing left'
    }
    Test-Step 'installed by SYSTEM (as management tools do): no window, and Open-Setup opens none there' {
        $log = New-LogPath 'msi-system'; $script:lastLog = $log
        $r = Invoke-AsSystem "& '$system\msiexec.exe' /i '$($msi[$old])' /qn /norestart /l*v '$log' | Out-Null"
        Assert ($r.Code -eq '0') "msiexec as SYSTEM: exit $($r.Code) $($r.Output)"
        Assert-State -Package $old -Service absent
        $r = Invoke-AsSystem "& '$winPs' -NoProfile -NonInteractive -ExecutionPolicy Bypass -File '$pkgDir\msi\Open-Setup.ps1'"
        Assert ($r.Code -eq '0' -and $r.Output -match 'No setup window') "Open-Setup as SYSTEM: exit $($r.Code) $($r.Output)"
        Start-Sleep -Seconds 3
        Assert (-not (Get-SetupProcess).Count) 'a setup process is running'
        'installed; no setup process'
    }

    # ---------------------------------------------------------------- with a collector
    Test-Step 'the collector is set up by the package''s install.ps1 (what the wizard runs): one installer copy, the tray uses it' {
        Invoke-Installer -Arguments $connect -WithPassword
        Assert-State -Package $old -Service Running
        $tj = Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json
        Assert ($tj.setupDir -eq $pkgDir) "the tray uses $($tj.setupDir)"
        Assert-PackageFiles $payload[$old]
        'service running; tray uses the package folder'
    }
    Test-Step 'a failed upgrade (forced in the middle) keeps the old version, and the collector keeps running untouched' {
        $before = Get-CollectorState
        $log = Invoke-Msi 'fail-upgrade' @('/i', "`"$($failing[$new])`"") -Expect 1603
        Assert ((Get-LogText $log) -match 'WtfTestFail') 'the forced failure did not happen'
        Assert-CollectorRemovalSkipped $log
        Assert-State -Package $old -Service Running
        Assert-PackageFiles $payload[$old]
        Assert ((Get-CollectorState) -eq $before) "collector changed: $before -> $(Get-CollectorState)"
        'exit 1603; the old package is back; same service process'
    }
    Test-Step "upgrade $old -> $new keeps the collector running: no uninstaller, same service process" {
        $before = Get-CollectorState
        $log = Invoke-Msi 'upgrade' @('/i', "`"$($msi[$new])`"")
        Assert-CollectorRemovalSkipped $log
        Assert-State -Package $new -Service Running
        Assert-PackageFiles $payload[$new]
        Assert ((Get-CollectorState) -eq $before) "collector changed: $before -> $(Get-CollectorState)"
        # What the tray goes by: the package is newer than the collector, so setup still has to run.
        $pending = Get-TrayPendingSetup -InstalledVersion "$((Read-WtfManifest -Path $manifest).version)"
        Assert-StartMenu -Package          # the app is in the package; it is installed, with its entry, by install.ps1
        foreach ($d in $pkgDir, (Join-Path $pkgDir 'app'), (Join-Path $pkgDir 'collector')) { Assert-Notice $d -Program:($d -ne $pkgDir) }
        Assert ($pending -and $pending.Version -eq $new) "the tray would not offer to finish the update (pending: '$($pending.Version)')"
        Assert (-not (Find-TrayPathProblem -Path $pending.Folder)) "the tray would refuse the package's folder: $(Find-TrayPathProblem -Path $pending.Folder)"
        "$new; one entry; service, manifest and config untouched; the tray offers to finish the update"
    }
    Test-Step 'then the new package''s install.ps1 -Upgrade' {
        Invoke-Installer -Arguments $upgrade -Name 'upgrade'
        Assert-State -Package $new -Service Running
        Assert ((Read-WtfManifest -Path $manifest).version -eq $new) "manifest version $((Read-WtfManifest -Path $manifest).version)"
        Assert (-not (Get-TrayPendingSetup -InstalledVersion $new)) 'the tray still offers to finish the update'
        # The package's app\ is installed without a switch, and starts the tray instead of the scheduled task.
        Assert ((Assert-InstalledProgram app) -eq $appDir) 'the app is in another folder'
        Assert (-not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'the earlier tray task is still there'
        Assert ((Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json).setupDir -eq $pkgDir) 'the tray does not use the package folder'
        Assert-StartMenu -Package -App
        Assert-PackageFiles $payload[$new]
        "collector upgraded to $new; nothing left to finish; the app installed as pinned; one Start menu entry each for the app and setup"
    }
    Test-Step 'the package''s collector: -Upgrade -SensorSource lhm takes it from the package folder, without an -AllowUntrusted switch' {
        # Without PawnIO, and a recorded no: setup would ask about it at every upgrade otherwise.
        Invoke-Installer -Arguments @('-Upgrade', '-SensorSource', 'lhm', '-InstallPawnIO', 'false', '-NonInteractive', '-SkipVerify') -Name 'to-collector'
        Assert ((Read-WtfManifest -Path $manifest).settings.pawnIODeclined) 'the no to PawnIO was not recorded'
        Assert-State -Package $new -Service Running
        $at = Assert-InstalledProgram collector
        Assert ((Get-Content -LiteralPath (Join-Path $dataDir 'telegraf.conf') -Raw).Contains((Join-Path $at 'Wtf.Collector.exe').Replace('\', '\\'))) 'the config does not run the installed collector'
        $null = Assert-InstalledProgram app
        Assert-StartMenu -Package -App
        "$at runs, accepted as pinned"
    }
    Test-Step 'the setup window that follows an update (setup --start upgrade --now) upgrades without a click' {
        $before = Read-WtfManifest -Path $manifest; $stamp = (Get-Item -LiteralPath $manifest).LastWriteTimeUtc
        $service = (Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId
        # Done when the manifest is new and no installer runs any more: then the window shows the result.
        $code = Wait-App (Join-Path $pkgDir 'app\wintelefluxana.exe') "setup --setup-dir `"$pkgDir`" --start upgrade --now" -Done {
            (Get-Item -LiteralPath $manifest).LastWriteTimeUtc -gt $stamp -and -not @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { "$($_.CommandLine)" -like "*$pkgDir*" }).Count }
        Assert ($code -eq 0) "the window ended with $code"
        $m = Read-WtfManifest -Path $manifest
        Assert ($m.version -eq $new -and $m.settings.sensorSource -eq $before.settings.sensorSource -and $m.settings.influxUrl -eq $before.settings.influxUrl) 'the settings were not kept'
        Assert ((Get-CimInstance Win32_Service -Filter "Name='$svc'").ProcessId -ne $service) 'the collector was not upgraded'
        Assert-State -Package $new -Service Running
        $null = Assert-InstalledProgram app; $null = Assert-InstalledProgram collector
        'upgraded with the recorded settings; service running'
    }
    Test-Step 'a downgrade is refused with a message, and nothing changes' {
        $before = Get-CollectorState
        $log = Invoke-Msi 'downgrade' @('/i', "`"$($msi[$old])`"") -Expect 1603
        Assert ((Get-LogText $log) -match 'A newer version of wintelefluxana is already installed') 'no message about the newer version'
        Assert-State -Package $new -Service Running
        Assert-PackageFiles $payload[$new]
        Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        'exit 1603'
    }
    Test-Step 'Uninstall button: a cancelled (3) or failed (1) uninstaller keeps the package, its entry and the collector' {
        $before = Get-CollectorState
        $uninstaller = Join-Path $pkgDir 'uninstall.ps1'
        foreach ($code in 3, 1) {
            # A stand-in for the uninstaller's answer; the repair below puts the real one back.
            [IO.File]::WriteAllText($uninstaller, "param([switch]`$NonInteractive, [switch]`$Interactive)`r`nexit $code`r`n", (New-Object Text.UTF8Encoding $false))
            $out = Invoke-UninstallButton -Expect $code
            Assert ($out -match $(if ($code -eq 3) { 'Cancelled: nothing was removed' } else { 'did not finish' })) "output: $out"
            Assert-State -Package $new -Service Running
            Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        }
        # The entry's own command, as Windows runs it: hidden and, here, elevated already. The menu must not be hidden with it.
        $note = Join-Path $work 'button-window.txt'
        [IO.File]::WriteAllText($uninstaller, (@('param([switch]$Interactive, [string]$DataRoot)'
            '$me = Get-CimInstance Win32_Process -Filter "ProcessId=$PID"; $up = Get-CimInstance Win32_Process -Filter "ProcessId=$($me.ParentProcessId)"'
            "[IO.File]::WriteAllText('$note.tmp', `"`$([bool]`$Interactive)|`$(`$up.ProcessId)|`$(`$up.CommandLine)`"); Move-Item '$note.tmp' '$note'; exit 3") -join "`r`n"), (New-Object Text.UTF8Encoding $false))
        $command = @(Get-InstalledAppsEntry | Where-Object { -not $_.Hidden })[0].UninstallString
        Assert ($command -match '^"([^"]+)" (.+)$') "UninstallString: $command"
        $button = Start-Process -FilePath $Matches[1] -ArgumentList $Matches[2] -PassThru; $window = $null
        try {
            $until = [DateTime]::UtcNow.AddSeconds(60)
            while (-not (Test-Path -LiteralPath $note) -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 500 }
            Assert (Test-Path -LiteralPath $note) 'the button did not reach the uninstaller'
            $interactive, $window, $line = (Get-Content -LiteralPath $note -Raw) -split '\|', 3
            Assert ($interactive -eq 'True' -and $line -match '-InWindow' -and $line -notmatch 'Hidden') "the uninstaller's menu ran in: $line"
        } finally { foreach ($id in $window, $button.Id) { if ($id) { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue } } }
        Assert-State -Package $new -Service Running
        'exit 3 and 1; package, entry and collector kept; the button opens the menu in a window of its own'
    }
    Test-Step 'repair restores changed and missing files and runs no uninstaller' {
        $before = Get-CollectorState
        Remove-Item -LiteralPath (Join-Path $pkgDir 'app\wintelefluxana.exe'), (Join-Path $pkgDir 'collector\licenses\MPL-2.0.txt')
        Remove-Item -LiteralPath (Join-Path $pkgDir 'scripts\Invoke-TrayAction.ps1')
        $log = Invoke-Msi 'repair' @('/fa', (Get-WtfMsiProductCode $new))
        Assert-CollectorRemovalSkipped $log
        Assert-PackageFiles $payload[$new]
        Assert-State -Package $new -Service Running
        Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        Assert-StartMenu -Package -App
        'files restored; collector untouched'
    }
    Test-Step 'an install manifest that is not trusted: msiexec /x fails and rolls back, and the Uninstall button keeps the package' {
        $before = Get-CollectorState
        $acl = Get-Acl -LiteralPath $manifest
        $open = Get-Acl -LiteralPath $manifest
        $open.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'Modify', 'Allow')))
        Set-Acl -LiteralPath $manifest -AclObject $open          # refused, as uninstall.ps1 refuses such a manifest
        try {
            $log = Invoke-Msi 'remove-refused' @('/x', (Get-WtfMsiProductCode $new)) -Expect 1603
            Assert-CollectorRemovalRan $log
            Assert ((Get-LogText $log) -match 'can be changed by non-administrators') 'the action did not say why'
            Assert ((Get-LogText $log) -match 'the package is not removed') 'the action did not report the failure'
            Assert-State -Package $new -Service Running
            Assert-PackageFiles $payload[$new]
            $null = Invoke-UninstallButton -Expect 1
            Assert-State -Package $new -Service Running
        } finally { Set-Acl -LiteralPath $manifest -AclObject $acl }
        Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        'exit 1603 and 1; nothing removed'
    }
    Test-Step 'uninstaller error: msiexec /x fails and rolls back, and the collector stays' {
        $before = Get-CollectorState
        $uninstaller = Join-Path $pkgDir 'uninstall.ps1'
        [IO.File]::WriteAllText($uninstaller, "param([switch]`$NonInteractive, [string]`$DataRoot)`r`nexit 1`r`n", (New-Object Text.UTF8Encoding $false))
        try {
            $log = Invoke-Msi 'remove-failed-uninstall' @('/x', (Get-WtfMsiProductCode $new)) -Expect 1603
            Assert-CollectorRemovalRan $log
            Assert ((Get-LogText $log) -match 'uninstall\.ps1 did not finish') 'the action did not report the failure'
        } finally { Copy-Item -LiteralPath (Join-Path $payload[$new] 'uninstall.ps1') -Destination $uninstaller -Force }
        Assert-State -Package $new -Service Running
        Assert-PackageFiles $payload[$new]
        Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        'exit 1603; nothing removed'
    }
    Test-Step 'msiexec /x /qn uninstalls the collector first, then the package' {
        $log = Invoke-Msi 'remove' @('/x', (Get-WtfMsiProductCode $new))
        Assert-CollectorRemovalRan $log
        Assert ((Get-LogText $log) -match 'The collector is uninstalled') 'the action did not report the uninstall'
        Assert-State -Package '' -Service absent
        Assert (-not (Test-Path $manifest) -and -not (Test-Path $trayDir) -and -not (Test-Path $appDir)) 'the install was not removed'
        Assert (-not (Get-StartupState).Command) 'the app still starts with Windows'
        Assert-StartMenu
        'collector and package removed'
    }

    # ---------------------------------------------------------------- take-over of the published 1.13.1
    Test-Step 'published 1.13.1 from its ZIP: a failed and then a good package install leave it running untouched' {
        $zip = Join-Path $work 'zip-1.13.1'
        Expand-Archive -LiteralPath (Join-Path $published 'wintelefluxana-1.13.1.zip') -DestinationPath $zip
        Invoke-Installer -Arguments $connect -WithPassword -From (Join-Path $zip 'wintelefluxana') -Name 'zip-1.13.1'
        Assert-State -Package '' -Setup -Service Running
        $before = Get-CollectorState
        $null = Invoke-Msi 'fail-over-1.13.1' @('/i', "`"$($failing[$old])`"") -Expect 1603
        Assert-State -Package '' -Setup -Service Running
        Assert ((Get-CollectorState) -eq $before) 'the failed install changed the collector'
        $null = Invoke-Msi 'over-zip' @('/i', "`"$($msi[$old])`"")
        # Until setup runs from the package, the earlier installer copy is still there.
        Assert-State -Package $old -Setup -Service Running
        Assert ((Get-CollectorState) -eq $before) 'installing the package changed the collector'
        '1.13.1 running through both'
    }
    Test-Step 'removed again without setup (msiexec /x /qn): the 1.13.1 collector, its tray and setup folder stay as they were' {
        $before = Get-CollectorState; $tray = Get-TrayState
        $log = Invoke-Msi 'remove-not-ours' @('/x', (Get-WtfMsiProductCode $old))
        Assert-CollectorRemovalRan $log
        Assert ((Get-LogText $log) -match 'was not set up by this package') 'the action did not say the collector stays'
        Assert-State -Package '' -Setup -Service Running
        Assert ((Get-CollectorState) -eq $before) "collector changed: $before -> $(Get-CollectorState)"
        Assert ((Get-TrayState) -eq $tray) 'the tray or its setup folder changed'
        'package removed; 1.13.1 untouched'
    }
    Test-Step 'the same with the Uninstall button: only the package is removed, and it says so' {
        $before = Get-CollectorState; $tray = Get-TrayState
        $null = Invoke-Msi 'over-zip-again' @('/i', "`"$($msi[$old])`"")
        $out = Invoke-UninstallButton
        Assert ($out -match 'was not set up by this package' -and $out -notmatch 'wintelefluxana was removed') "output: $out"
        Assert-State -Package '' -Setup -Service Running
        Assert ((Get-CollectorState) -eq $before) "collector changed: $before -> $(Get-CollectorState)"
        Assert ((Get-TrayState) -eq $tray) 'the tray or its setup folder changed'
        $null = Invoke-Msi 'over-zip-takeover' @('/i', "`"$($msi[$old])`"")       # for the take-over that follows
        Assert-State -Package $old -Setup -Service Running
        'package removed; 1.13.1 untouched'
    }
    Test-Step 'the package''s installer takes it over: one installer copy, and get.ps1 now refuses this PC' {
        Invoke-Installer -Arguments $upgrade -Name 'takeover-zip'
        Assert-State -Package $old -Service Running
        Assert ((Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json).setupDir -eq $pkgDir) 'the tray does not use the package folder'
        Assert ((Read-WtfManifest -Path $manifest).version -eq $old) 'manifest not upgraded'
        $before = Get-CollectorState
        $log = New-LogPath 'get-refused'; $script:lastLog = $log
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { & $winPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $repo 'src\get.ps1') -Version 1.13.1 -BaseUrl ([uri]$published).AbsoluteUri *> $log; $code = $LASTEXITCODE }
        finally { $ErrorActionPreference = $eap }
        $text = (Get-Content $log -Raw) -replace '\r?\n', ''      # the error view wraps at the console's width, mid-word too
        Assert ($code -ne 0 -and $text -match 'as a ?Windows ?Installer ?package') "get.ps1: exit $code, $text"
        Assert-State -Package $old -Service Running
        Assert ((Get-CollectorState) -eq $before) 'the collector changed'
        'taken over; get.ps1 refused'
    }
    Test-Step 'Uninstall button: the uninstaller, then the package; Windows Installer does not uninstall a second time' {
        # The button's msiexec has no log option: Windows Installer's logging policy, for this step, writes one to TEMP.
        $policy = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer'
        $hadKey = Test-Path $policy; $was = if ($hadKey) { (Get-ItemProperty $policy).Logging }
        $since = Get-Date
        if (-not $hadKey) { New-Item -Path $policy -Force | Out-Null }       # -Force on an existing key would empty it
        Set-ItemProperty -Path $policy -Name Logging -Value 'voicewarmupx'
        try { $out = Invoke-UninstallButton }
        finally {
            if (-not $hadKey) { Remove-Item -Path $policy }
            elseif ($was) { Set-ItemProperty -Path $policy -Name Logging -Value $was }
            else { Remove-ItemProperty -Path $policy -Name Logging }
        }
        Assert ($out -match 'wintelefluxana was removed') "output: $out"
        Assert-State -Package '' -Service absent
        Assert (-not (Test-Path $manifest)) 'the manifest is still there'
        $mlog = @(Get-ChildItem $env:TEMP -Filter 'MSI*.LOG' -File | Where-Object { $_.LastWriteTime -ge $since } | Where-Object { (Get-LogText $_.FullName) -match 'RemoveCollector' })
        Assert ($mlog.Count -ge 1) 'no Windows Installer log of the removal'
        $script:lastLog = $mlog[-1].FullName
        Copy-Item $mlog[-1].FullName (New-LogPath 'msi-button')
        Assert ((Get-LogText $mlog[-1].FullName) -match 'No collector install is recorded') 'Windows Installer ran the uninstaller again'
        'removed; the uninstaller ran once'
    }
    Test-Step 'published 1.13.1 through get.ps1, then the package and its installer take over' {
        $log = New-LogPath 'get-1.13.1'; $script:lastLog = $log
        $getWrapper = Join-Path $work 'run-get.ps1'
        $quote = { param([string]$s) "'" + $s.Replace("'", "''") + "'" }
        $line = "& $(& $quote (Join-Path $published 'get.ps1')) -BaseUrl $(& $quote ([uri]$published).AbsoluteUri) -InfluxUrl $(& $quote $url) -InfluxVersion 1 -Database pcmetrics -Username telegraf " +
            "-Password (ConvertTo-SecureString `$env:WTF_LC_PASSWORD -AsPlainText -Force) -ProfilePath $(& $quote $profilePath) -OutputDir $(& $quote (Join-Path $work 'out-get')) -NonInteractive -SkipVerify -Tray -TrayUser $(& $quote $env:USERNAME)"
        [IO.File]::WriteAllText($getWrapper, "$line`r`nexit `$LASTEXITCODE`r`n", (New-Object Text.UTF8Encoding $true))
        $env:WTF_LC_PASSWORD = $telegrafPw
        try { & $winPs -NoProfile -ExecutionPolicy Bypass -File $getWrapper *> $log; $code = $LASTEXITCODE }
        finally { Remove-Item Env:\WTF_LC_PASSWORD -ErrorAction SilentlyContinue }
        Assert ($code -in 0, 10) "get.ps1: exit $code, $((Get-Content $log -Tail 20) -join "`n")"
        Assert-State -Package '' -Setup -Service Running
        Assert ((Read-WtfManifest -Path $manifest).version -eq '1.13.1') 'not 1.13.1'
        $before = Get-CollectorState
        $null = Invoke-Msi 'over-get' @('/i', "`"$($msi[$new])`"")
        Assert-State -Package $new -Setup -Service Running
        Assert ((Get-CollectorState) -eq $before) 'installing the package changed the collector'
        Invoke-Installer -Arguments $upgrade -Name 'takeover-get'
        Assert-State -Package $new -Service Running
        Assert ((Get-Content (Join-Path $trayDir 'tray.json') -Raw | ConvertFrom-Json).setupDir -eq $pkgDir) 'the tray does not use the package folder'
        $null = Assert-InstalledProgram app
        Assert-StartMenu -Package -App
        'taken over; one installer copy; the app installed'
    }
    Test-Step 'and msiexec /x /qn removes it all' {
        $log = Invoke-Msi 'remove-after-get' @('/x', (Get-WtfMsiProductCode $new))
        Assert-CollectorRemovalRan $log
        Assert ((Get-LogText $log) -match 'The collector is uninstalled') 'the taken-over collector was not uninstalled'
        Assert-State -Package '' -Service absent
        Assert (-not (Test-Path $manifest) -and -not (Test-Path $trayDir) -and -not (Test-Path $appDir) -and -not (Get-ScheduledTask -TaskName $trayTask -ErrorAction SilentlyContinue)) 'something of the install is left'
        Assert-StartMenu
        'nothing left'
    }
    Test-Step 'the update the tray starts (update --version) downloads, checks and installs a published, signed package' {
        # The app of this tree in an install that says it is 2.0.0, and the published 2.1.0. Its setup does not know --now yet and ends
        # at once: what a new setup does with it is tested above.
        $tj = Join-Path $trayDir 'tray.json'
        foreach ($d in $rootDir, $appDir, $trayDir) { [void][IO.Directory]::CreateDirectory($d) }
        try {
            Copy-Item -Path (Join-Path $payload[$new] 'app\*') -Destination $appDir -Recurse
            [IO.File]::WriteAllText($tj, (@{ version = '2.0.0' } | ConvertTo-Json), (New-Object Text.UTF8Encoding $false))
            & "$system\icacls.exe" $rootDir /setowner '*S-1-5-32-544' /T /C /Q | Out-Null
            $code = Wait-App (Join-Path $appDir 'wintelefluxana.exe') 'update --version 2.1.0'
            Assert ($code -eq 0) "the update ended with $code"
            Assert ((Get-ItemProperty -Path $pkgKey).Version -eq '2.1.0' -and (Test-Path (Join-Path $pkgDir 'install.ps1'))) '2.1.0 is not installed'
            Assert (-not @(Get-ChildItem -LiteralPath $rootDir -Force | Where-Object { $_.Name -like 'app.staging-*' -or $_.Name -eq 'update.lock' }).Count) 'the download or the lock was left behind'
            $log = @(Get-ChildItem -LiteralPath (Join-Path $env:ProgramData 'wintelefluxana') -Recurse -Filter 'msi.log')
            Assert ($log.Count -eq 1 -and $log[0].Length -gt 0) 'no log of Windows Installer'
            foreach ($f in $log[0].FullName, $log[0].DirectoryName) {
                $who = @((Get-Acl -LiteralPath $f).Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique) -join ','
                Assert ($who -eq 'S-1-5-18,S-1-5-32-544') "$f is open to $who"
            }
            '2.0.0 -> the 2.1.0 package; nothing left of the download; the log for administrators only'
        } finally {
            Get-Process -Name wintelefluxana -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $pkgKey) { $null = Invoke-Msi 'remove-after-update' @('/x', (Get-WtfMsiProductCode '2.1.0')) }
            foreach ($d in $appDir, $trayDir) { if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force } }
        }
    }
} finally {
    foreach ($e in @(Get-InstalledAppsEntry | Where-Object { $_.Hidden -and $_.Key -match '^\{' })) {
        Write-Warning "Cleaning up $($e.Key) after a failure"
        Start-Process -FilePath "$system\msiexec.exe" -ArgumentList '/x', $e.Key, '/qn', '/norestart' -Wait
    }
    if ($influx -and -not $influx.HasExited) { Stop-Process -Id $influx.Id -Force }
    if (Get-Service $svc -ErrorAction SilentlyContinue) { Write-Warning "Cleaning up $svc"; Stop-Service $svc -Force -ErrorAction SilentlyContinue; & sc.exe delete $svc | Out-Null }
    foreach ($t in $trayTask, $systemTask) { if (Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $t -Confirm:$false } }
}
$failed = @($results | Where-Object { -not $_.Passed })
Write-Host ("MSI lifecycle: {0} passed, {1} failed" -f ($results.Count - $failed.Count), $failed.Count)
if ($ResultPath) { [IO.File]::WriteAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath), (ConvertTo-Json -InputObject ([object[]]$results.ToArray()) -Depth 3), (New-Object Text.UTF8Encoding $false)) }
exit $(if ($failed.Count) { 1 } else { 0 })
