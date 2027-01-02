<#
.SYNOPSIS
Installs InfluxDB 1.x and Grafana OSS on THIS PC, for people without a server.
Normally called by install.ps1 -Local.

.DESCRIPTION
A separate machine (a NAS, Home Assistant box, home server...) is the better place for
InfluxDB and Grafana: they then cost the gaming PC nothing, and the data survives a crash or
reinstall of that PC. This script exists for when that isn't an option. It keeps the cost low:

  * InfluxDB 1.x: the lightest InfluxDB (one small process, about 100-150 MB RAM).
    Internal monitoring and HTTP request logging are off, the write cache is capped, and data
    older than -RetentionDays is deleted automatically.
  * Grafana OSS: idle unless a dashboard is open (about 300 MB RAM). Usage reporting,
    update checks, the news feed, preinstalled plugins and every data-source plugin except
    InfluxDB (each one is a separate ~75 MB process) are off.
  * Both run as startup scheduled tasks (SYSTEM, below-normal CPU priority, restarted if they
    exit) - no extra service-wrapper software.
  * Both listen on 127.0.0.1 only. -GrafanaLan opens Grafana (not InfluxDB) to your local
    network so you can view the dashboard from another device.
  * The port InfluxDB uses for backup and restore (-InfluxPort + 2), which WTFA does not need, is closed: a
    Windows Filtering Platform filter blocks connections to it on this PC (PortFilter.psm1).
  * InfluxDB listens on 127.0.0.1 only and has authentication on, with three generated accounts
    (<DataRoot>\influxdb\credentials.json, admin-only): wtf_admin for the installer, telegraf with
    ALL on the database (writes; the scripts' reads), and grafana with READ only, so nothing done in
    Grafana (an anonymous viewer included) can change or delete data.
  * -GrafanaAnonymous: dashboards open without signing in (Grafana's anonymous Viewer role: can
    look, cannot change anything). The "admin" account still exists for changes; if no password is
    given, a random one is generated and saved to <DataRoot>\grafana\admin-password.txt (admin-only).

Files: programs in <InstallRoot> (default C:\Program Files\wintelefluxana), data, config and
provisioning in <DataRoot> (default C:\ProgramData\wintelefluxana), readable only by SYSTEM
and Administrators. Grafana gets the "PC Metrics" datasource and the dashboard through its
provisioning folder, so nothing has to be imported.

Downloads are checked against pinned SHA-256 hashes (InfluxData and Grafana don't sign their
Windows binaries). Both programs run as SYSTEM, so they are downloaded and unpacked in an
administrators-only folder in <InstallRoot> and moved into place from there, with a list of their
files that a later upgrade checks. Nothing is started before every file and folder they use can be
changed by administrators only. Folders and tasks with the same names that are not ours are refused.

If anything fails, everything is put back as it was (LocalStack.psm1): by install.ps1 when it calls
this, else by this script.
#>
[CmdletBinding()]
param(
    [string]$InstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [string]$Database = 'pcmetrics',
    [int]$RetentionDays = 30,
    [int]$InfluxPort = 8086,
    [int]$GrafanaPort = 3000,
    [switch]$GrafanaLan,
    [securestring]$GrafanaAdminPassword,
    [switch]$GrafanaAnonymous,              # view dashboards without signing in (Viewer role)
    [string]$DashboardPath,                 # optional: provision this dashboard right away
    [string]$HomeDashboard = 'wintelefluxana.json',   # the provisioned file Grafana opens first (a 2.0 install: wintelefluxana2.json); '' for Grafana's own home page
    [string]$TaskPrefix = 'wintelefluxana',
    [switch]$Force,                         # reinstall/upgrade the programs (data is kept)
    [switch]$ConfigOnly,                    # download + write config files only: no tasks, no ACLs, nothing started
    [hashtable]$Transaction                 # install.ps1: receives .Tx; the caller then completes or undoes the stack (LocalStack.psm1)
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'LocalStack.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Grafana.psm1') -Force
$tx = $null

# ------------------------------------------------------------------ pinned versions (dependencies.json)
$InfluxVersion  = (Get-WtfDependency 'influxdb').version
$GrafanaVersion = (Get-WtfDependency 'grafana').version

# Grafana data-source plugins with a backend process; none of them is used by this dashboard.
$UnusedPlugins = @('cloudwatch', 'elasticsearch', 'grafana-azure-monitor-datasource', 'grafana-postgresql-datasource',
    'grafana-pyroscope-datasource', 'grafana-testdata-datasource', 'graphite', 'jaeger', 'loki', 'mssql', 'mysql',
    'opentsdb', 'parca', 'prometheus', 'stackdriver', 'tempo', 'zipkin')

function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }
function Plain([securestring]$s) { ConvertFrom-SecureStringPlain $s }
function New-StackSecret {
    # 24 characters, letters and digits only: safe inside InfluxQL '...', YAML and grafana.ini without escaping.
    $b = New-Object byte[] 18; [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($b)
    [Convert]::ToBase64String($b).Replace('+', 'x').Replace('/', 'y')
}
function ConvertTo-StackSecureString([string]$Text) {
    $s = New-Object Security.SecureString; foreach ($c in $Text.ToCharArray()) { $s.AppendChar($c) }; $s.MakeReadOnly(); $s
}
function Fwd([string]$p) { $p.Replace('\', '/') }
function Write-Text([string]$path, [string]$text) { Save-StackConfigBackup $tx $path; Write-RestrictedFile -Path $path -Content $text -SkipAcl:$ConfigOnly }
function Register-StackTask([string]$name, [string]$exe, [string]$arguments, [string]$workDir, [string]$description) {
    $action    = New-ScheduledTaskAction -Execute $exe -Argument $arguments -WorkingDirectory $workDir
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew -Priority 7
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $description
    # Made anew, never over another one: a task that is replaced keeps its permissions, whoever made it. One that
    # someone else adds in between makes this fail.
    $why = Get-StackTaskProblem -Name $name -Roots @($workDir)
    if ($why) { throw "Not replaced: $why." }
    if (Get-StackTask $name) { Unregister-ScheduledTask -TaskName $name -Confirm:$false }
    Register-ScheduledTask -TaskName $name -InputObject $task | Out-Null
    Start-ScheduledTask -TaskName $name
}
function Confirm-StackTrust([string]$name, [string]$programHome) {
    $why = Get-StackStartProblem -ProgramHome $programHome -DataRoot $DataRoot
    if ($why) { throw "$name was not started. $why" }
}
function Wait-Http([string]$url, [int]$seconds = 60) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        try { $null = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 5; return $true } catch { Start-Sleep -Seconds 2 }
    }
    $false
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $ConfigOnly) { throw 'Run this from an elevated PowerShell (Run as Administrator).' }

if (-not $Transaction -and -not $ConfigOnly) {
    # Run on its own: the same transaction install.ps1 uses, completed or undone here.
    $own = @{}; $null = $PSBoundParameters.Remove('Transaction')
    try { $done = @(& $PSCommandPath @PSBoundParameters -Transaction $own) | Select-Object -Last 1 }
    catch {
        $failure = $_
        if ($own.Tx) {
            Step 'Rolling back the local InfluxDB and Grafana'
            $left = @(Undo-LocalStack $own.Tx)
            if ($left.Count) { $left | ForEach-Object { Write-Warning "Rollback: $_" } } else { Info 'Restored to their previous state' }
        }
        throw $failure
    }
    try { Complete-LocalStack $own.Tx } catch { Write-Warning "Could not remove the previous files kept for a rollback: $_" }
    return $done
}

$influxHome  = Join-Path $InstallRoot 'influxdb'
$grafanaHome = Join-Path $InstallRoot 'grafana'
$influxExe   = Join-Path $influxHome 'influxd.exe'
$grafanaExe  = Join-Path $grafanaHome 'bin\grafana.exe'
$influxData  = Join-Path $DataRoot 'influxdb'
$grafanaData = Join-Path $DataRoot 'grafana'
$influxConf  = Join-Path $influxData 'influxdb.conf'
$grafanaIni  = Join-Path $grafanaData 'grafana.ini'
$provDir     = Join-Path $grafanaData 'provisioning'
$dashDir     = Join-Path $grafanaData 'dashboards'
$homeLine = if ($HomeDashboard) { "default_home_dashboard_path = $(Fwd (Join-Path $dashDir $HomeDashboard))" } else { '; no dashboard was chosen: Grafana shows its own home page' }
$influxTask  = "$TaskPrefix InfluxDB"
$grafanaTask = "$TaskPrefix Grafana"
$influxUrl   = "http://127.0.0.1:$InfluxPort"
$grafanaBind = if ($GrafanaLan) { '0.0.0.0' } else { '127.0.0.1' }

foreach ($p in @($InfluxPort, ($InfluxPort + 2), $GrafanaPort)) {
    $l = Get-NetTCPConnection -State Listen -LocalPort $p -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($l) {
        $owner = (Get-Process -Id $l.OwningProcess -ErrorAction SilentlyContinue).Path
        if ($owner -notin @($influxExe, $grafanaExe)) { throw "Port $p is already in use by $owner. Stop that program or choose another port (-InfluxPort / -GrafanaPort)." }
    }
}
$influxSha = (Get-WtfDependency 'influxdb').sha256; $grafanaSha = (Get-WtfDependency 'grafana').sha256
# ---- before anything is changed: nothing on the way to our folders that others could replace, and no folder or task of
# someone else's under our names.
$refused = @(
    if (-not $ConfigOnly) {
        foreach ($p in $influxHome, $DataRoot) { Get-AncestorTrustProblem -Path $p }
        Get-StackTaskProblem -Name $influxTask -Roots @($influxHome)
        Get-StackTaskProblem -Name $grafanaTask -Roots @($grafanaHome)
    }
    Get-StackFolderProblem -ProgramHome $influxHome -Executable $influxExe
    Get-StackFolderProblem -ProgramHome $grafanaHome -Executable $grafanaExe
) | Where-Object { $_ }
if (@($refused).Count) { throw "The local InfluxDB and Grafana would run as SYSTEM, and that is not safe here: $(@($refused)[0]). Nothing was changed. Move it away or restrict its permissions, or choose other folders." }
# The data, as it was found and before anything in it is read.
$why = if (-not $ConfigOnly) { Get-StackDataProblem -DataRoot $DataRoot }
if ($why) { throw "Nothing was changed. $why" }
if (-not $ConfigOnly) { foreach ($h in $influxHome, $grafanaHome) { if (Restore-InterruptedStackProgram -ProgramHome $h) { Info "Put back $h, which an unfinished install had moved aside" } } }
# Installed and unchanged: the pinned version is already there, whole and changeable by administrators only, so an
# upgrade keeps it. -Force (install.ps1 -Repair) reinstalls anyway.
$influxWhy = if ($Force) { 'it is reinstalled' } else { Get-StackProgramProblem -ProgramHome $influxHome -Executable $influxExe -Version $InfluxVersion -Sha256 $influxSha -SkipAcl:$ConfigOnly }
$grafanaWhy = if ($Force) { 'it is reinstalled' } else { Get-StackProgramProblem -ProgramHome $grafanaHome -Executable $grafanaExe -Version $GrafanaVersion -Sha256 $grafanaSha -SkipAcl:$ConfigOnly }

$firstGrafanaStart = -not (Test-Path (Join-Path $grafanaData 'data\grafana.db'))
$generatedAdminPassword = $false
$adminPasswordFile = Join-Path $grafanaData 'admin-password.txt'
if ($firstGrafanaStart -and -not $ConfigOnly) {
    if (-not $GrafanaAdminPassword -and $GrafanaAnonymous) {
        # Nobody has to sign in, so nobody has to choose a password: generate one for the rare admin task.
        $GrafanaAdminPassword = ConvertTo-StackSecureString (New-StackSecret)
        $generatedAdminPassword = $true
    }
    if (-not $GrafanaAdminPassword) { $GrafanaAdminPassword = Read-Host 'Choose a password for signing in to Grafana (the user name is "admin")' -AsSecureString }
    $gp = Plain $GrafanaAdminPassword
    if ($gp.Length -lt 8) { throw 'Use a Grafana admin password of at least 8 characters.' }
    # It goes into grafana.ini (go-ini """quoted""", ${VAR}/$__env{} are expanded by Grafana) for the first start only.
    if ($gp -match '"""|[\r\n]|\$\{|\$__') { throw 'The Grafana admin password cannot contain """, a line break, "${" or "$__". Choose another one (you can change it in Grafana later).' }
    $gp = $null
}

# ---- InfluxDB accounts. Authentication is on, so what Grafana can do is limited by its own account:
# READ only. Without it, anyone able to query in Grafana (an anonymous viewer too) could send
# CREATE/DROP/DELETE through the datasource. Kept in an admin-only file; created on the first start.
$influxCredFile = Join-Path $influxData 'credentials.json'
$influxCred = Read-StackCredential -Path $influxCredFile
$newInfluxCred = -not $influxCred
if ($newInfluxCred) {
    $influxCred = [pscustomobject]@{
        admin = [pscustomobject]@{ user = 'wtf_admin'; password = (New-StackSecret) }      # the installer only
        telegraf = [pscustomobject]@{ user = 'telegraf'; password = (New-StackSecret) }    # ALL on the database: writes, and the scripts' reads
        grafana = [pscustomobject]@{ user = 'grafana'; password = (New-StackSecret) } }    # READ on the database
}

if ($Transaction -and -not $ConfigOnly) {
    # What exists now, so install.ps1 can put it back if the install fails later (Undo-LocalStack).
    $tx = New-LocalStackTransaction -InstallRoot $InstallRoot -DataRoot $DataRoot -FirewallRule "$TaskPrefix Grafana (TCP $GrafanaPort)" `
        -Paths @{ InfluxHome = $influxHome; GrafanaHome = $grafanaHome; InfluxData = $influxData; GrafanaData = $grafanaData } `
        -Tasks @{ Influx = $influxTask; Grafana = $grafanaTask }
}
# ---- the data folders: checked above, so those that are there are used as they are; a missing one is made by us.
if (-not $ConfigOnly) {
    $Transaction.Tx = $tx
    foreach ($d in $DataRoot, $influxData, $grafanaData) { $why = New-ProtectedInstallDirectory -Path $d; if ($why) { throw "Cannot use ${d}: $why." } }
}

# ------------------------------------------------------------------ downloads (verified before anything running is touched)
# In <InstallRoot>, administrators-only: what is checked there is renamed into place, so nobody can change it in between.
$tmp = $null; $ownerBefore = $null
try {
    if (-not $ConfigOnly) { $ownerBefore = Set-NewFileOwner }       # Administrators, not the account
    $new = @(
        foreach ($p in @{ Name = 'InfluxDB'; Dependency = 'influxdb'; Version = $InfluxVersion; Sha256 = $influxSha; Home = $influxHome; Exe = $influxExe; Task = $influxTask; Roots = @($influxHome); Why = $influxWhy; Size = '' },
                       @{ Name = 'Grafana'; Dependency = 'grafana'; Version = $GrafanaVersion; Sha256 = $grafanaSha; Home = $grafanaHome; Exe = $grafanaExe; Task = $grafanaTask; Roots = @($grafanaHome, $grafanaData); Why = $grafanaWhy; Size = ' (about 500 MB)' }) {
            if (-not $p.Why) {
                # What is left of an install that was killed: the program in place is the whole new one.
                if (-not $ConfigOnly -and (Test-Path -LiteralPath "$($p.Home).previous")) { Remove-SafePath -Path "$($p.Home).previous" -Under @($InstallRoot) }
                Ok "$($p.Name) $($p.Version) already installed in $($p.Home) (its files are unchanged; -Repair reinstalls it)"
                continue
            }
            Step "Downloading $($p.Name) $($p.Version)$($p.Size)"
            if (Test-Path -LiteralPath $p.Exe) { Info "Not keeping the installed one: $($p.Why)" }
            if (-not $tmp) { $tmp = New-StackStagingDirectory -InstallRoot $InstallRoot -SkipAcl:$ConfigOnly }
            $d = Save-WtfDependency -Name $p.Dependency -Directory $tmp
            # The folder that becomes the program folder: the release's, without the path of the executable in it.
            $p.Staged = $d.Executable.Substring(0, $d.Executable.Length - $p.Exe.Substring($p.Home.Length).Length)
            Write-StackProgramRecord -ProgramHome $p.Staged -Version $p.Version -Sha256 $p.Sha256
            $p
        })
    foreach ($p in $new) {
        if (-not $ConfigOnly) { Stop-StackTask $p.Task $p.Roots }
        Install-StackProgram -Staged $p.Staged -ProgramHome $p.Home -InstallRoot $InstallRoot -Transaction $tx -SkipAcl:$ConfigOnly
        if ($ConfigOnly -and (Test-Path -LiteralPath "$($p.Home).previous")) { Remove-SafePath -Path "$($p.Home).previous" -Under @($InstallRoot) }
        Ok "$($p.Name) $($p.Version) installed to $($p.Home) (SHA-256 verified)"
    }
} finally {
    if ($ownerBefore) { $null = Set-NewFileOwner -Sid $ownerBefore }
    if ($tmp -and (Test-Path -LiteralPath $tmp)) { try { Remove-SafePath -Path $tmp -Under @($InstallRoot) } catch { Write-Warning "Could not remove the staging folder ${tmp}: $_ The next install deletes it." } }
}
# ------------------------------------------------------------------ InfluxDB
Step 'Configuring InfluxDB'
if ($ConfigOnly) { foreach ($d in $influxData, $grafanaData) { [void][IO.Directory]::CreateDirectory($d) } }
if ($newInfluxCred -and -not $ConfigOnly) {
    Write-RestrictedFile -Path $influxCredFile -Content ($influxCred | ConvertTo-Json)
}
Write-Text $influxConf @"
# Generated by wintelefluxana (scripts\Install-LocalStack.ps1). Tuned for low overhead on a gaming PC.
reporting-disabled = true
bind-address = "127.0.0.1:$($InfluxPort + 2)"

[meta]
  dir = "$(Fwd (Join-Path $influxData 'meta'))"

[data]
  dir = "$(Fwd (Join-Path $influxData 'data'))"
  wal-dir = "$(Fwd (Join-Path $influxData 'wal'))"
  index-version = "tsi1"
  cache-max-memory-size = "256m"
  cache-snapshot-memory-size = "25m"
  query-log-enabled = false

[retention]
  enabled = true
  check-interval = "1h"

[monitor]
  store-enabled = false

[continuous_queries]
  enabled = false

[http]
  enabled = true
  bind-address = "127.0.0.1:$InfluxPort"
  # Accounts: wtf_admin (installer), telegraf (ALL on the database), grafana (READ). See credentials.json (admin-only).
  auth-enabled = $(if ($ConfigOnly) { 'false' } else { 'true' })
  log-enabled = false
  flux-enabled = false

[logging]
  level = "warn"
"@
Ok "Wrote $influxConf"

# ------------------------------------------------------------------ Grafana
Step 'Configuring Grafana'
foreach ($d in 'data', 'logs', 'plugins', 'provisioning', 'provisioning\datasources', 'provisioning\dashboards', 'provisioning\plugins', 'provisioning\alerting', 'dashboards') {
    $null = New-RestrictedDirectory -Path (Join-Path $grafanaData $d) -SkipAcl:$ConfigOnly
}
$anonBlock = if ($GrafanaAnonymous) { "`n[auth.anonymous]`n; Dashboards open without signing in, read-only (Viewer). Sign in as admin to change anything.`nenabled = true`norg_role = Viewer`nhide_version = true`n" } else { '' }
function Write-GrafanaIni {
    # grafana.ini needs the plain text (first start only; written to an admin-only file).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
    param([string]$adminPassword)
    $pwLine = if ($adminPassword) { 'admin_password = """' + $adminPassword + '"""' } else { '; admin password is only written here for the first start, then removed; change it in Grafana' }
    Save-StackConfigBackup $tx $grafanaIni
    Write-RestrictedFile -Path $grafanaIni -SkipAcl:$ConfigOnly -Content @"
; Generated by wintelefluxana (scripts\Install-LocalStack.ps1)
[paths]
data = $(Fwd (Join-Path $grafanaData 'data'))
logs = $(Fwd (Join-Path $grafanaData 'logs'))
plugins = $(Fwd (Join-Path $grafanaData 'plugins'))
provisioning = $(Fwd $provDir)

[server]
http_addr = $grafanaBind
http_port = $GrafanaPort

[security]
admin_user = admin
$pwLine

[analytics]
reporting_enabled = false
check_for_updates = false
check_for_plugin_updates = false
feedback_links_enabled = false

[news]
news_feed_enabled = false

[log]
mode = file
level = warn

[users]
allow_sign_up = false
$anonBlock
[dashboards]
; http://127.0.0.1:/ opens the PC dashboard.
$homeLine

[plugins]
; Grafana starts a ~75 MB helper process for every data-source plugin it loads. Only InfluxDB is
; needed here, so skip the rest, and don't download the "preinstalled" app plugins.
preinstall_disabled = true
disable_plugins = $($UnusedPlugins -join ',')
"@
}
Write-GrafanaIni $(if ($firstGrafanaStart -and -not $ConfigOnly) { Plain $GrafanaAdminPassword } else { '' })
$dsFile = Join-Path $provDir 'datasources\wintelefluxana.yaml'
Save-StackConfigBackup $tx $dsFile
Write-RestrictedFile -Path $dsFile -SkipAcl:$ConfigOnly -Content @"
# Generated by wintelefluxana: the local InfluxDB, named to match the dashboard's default.
# Signs in with InfluxDB's read-only "grafana" account: queries made in Grafana cannot change data.
apiVersion: 1
datasources:
  - name: PC Metrics
    uid: wintelefluxana-pc-metrics
    type: influxdb
    access: proxy
    url: $influxUrl
    isDefault: true
    editable: true
    user: $($influxCred.grafana.user)
    jsonData:
      dbName: $Database
      httpMode: GET
      version: InfluxQL
    secureJsonData:
      password: $($influxCred.grafana.password)
"@
Write-Text (Join-Path $provDir 'dashboards\wintelefluxana.yaml') @"
# Generated by wintelefluxana: loads dashboards from this folder. Edits made in Grafana are saved
# (allowUiUpdates) and kept: an upgrade asks before replacing an edited dashboard (-DashboardUpdate).
# Checked every 10 s: with 30 s, Grafana 13.3.2 reloaded the unchanged file over every edit saved in
# Grafana within a cycle (reproduced on its own; 10 s keeps them).
apiVersion: 1
providers:
  - name: wintelefluxana
    type: file
    allowUiUpdates: true
    updateIntervalSeconds: 10
    options:
      path: $(Fwd $dashDir)
"@
if ($DashboardPath) { Write-Text (Join-Path $dashDir 'wintelefluxana.json') ([IO.File]::ReadAllText((Resolve-Path -LiteralPath $DashboardPath).ProviderPath)) }
Ok "Wrote $grafanaIni and provisioning for the 'PC Metrics' datasource and dashboard"

$grafanaUrl = "http://127.0.0.1:$GrafanaPort"
if ($ConfigOnly) {
    Step 'Done (config only: nothing was started or registered)'
    Info "InfluxDB: `"$influxExe`" -config `"$influxConf`""
    Info "Grafana:  `"$grafanaExe`" server --homepath `"$grafanaHome`" --config `"$grafanaIni`""
    Info "Create the database once InfluxDB runs: CREATE DATABASE ""$Database""$(if ($RetentionDays -gt 0) { " WITH DURATION $($RetentionDays)d" })"
    return [pscustomobject]@{ InfluxUrl = $influxUrl; GrafanaUrl = $grafanaUrl; DashboardDir = $dashDir; InfluxConfig = $influxConf; GrafanaConfig = $grafanaIni }
}
# ------------------------------------------------------------------ start
Step 'Starting InfluxDB and Grafana'
Stop-StackTask $influxTask @($influxHome)
Confirm-StackTrust 'InfluxDB' $influxHome
$closedPort = Close-InfluxPort -Port ($InfluxPort + 2) -InfluxHome $influxHome -Transaction $tx      # before it listens there
# The first accounts are checked once (below). This file says that it is still to be done, and whether the InfluxDB was new. A
# rollback leaves it where it leaves the accounts, so the next run checks them; later ones do not, as administrators may have been added.
$uncheckedFile = Join-Path $influxData 'accounts-not-checked.txt'
function Write-UncheckedNote([string]$Server) { Write-RestrictedFile -Path $uncheckedFile -Content "$Server`r`nwintelefluxana: setup has not checked the accounts of this InfluxDB yet. It deletes this file when it has.`r`n" }
$accountsStay = Test-Path -LiteralPath (Join-Path $influxData 'meta')      # in a rollback
$newInflux = -not (Test-Path -LiteralPath (Join-Path $influxData 'meta\meta.db')) -or ((Test-Path -LiteralPath $uncheckedFile) -and [IO.File]::ReadAllText($uncheckedFile).StartsWith('new'))
if ($newInflux) { Write-UncheckedNote 'new' }
$tryAgain = if ($accountsStay) { "Its accounts stay in $influxData, so running setup again is not enough. Find that program first, then move that folder away and run setup again (docs/troubleshooting.md)." } else { 'Run setup again. If this happens again, find that program first.' }
Register-StackTask $influxTask $influxExe "-config `"$influxConf`"" $influxHome 'wintelefluxana: local InfluxDB for HWiNFO/Telegraf metrics'
if (-not (Wait-Http "$influxUrl/ping" 60)) {
    # Note: if the new version already rewrote the data files, the previous version, which the rollback puts back, may not
    # start either (InfluxDB does not promise downgrades); the data folder is left as it is.
    throw "InfluxDB did not start. Run `"$influxExe`" -config `"$influxConf`" in a console to see why."
}
Ok "InfluxDB running at $influxUrl (task '$influxTask')"
if ($closedPort) { Confirm-InfluxPortClosed -Port $closedPort }

$dbq = '"' + $Database.Replace('"', '\"') + '"'
# A fresh server has no databases at all (internal monitoring is off, so no _internal either): no 'series'.
$adminH = New-InfluxHeaders -Major 1 -Username $influxCred.admin.user -Password $influxCred.admin.password
function Invoke-AdminQL([string]$Query) { $null = Invoke-InfluxQL -Url $influxUrl -Post -Query $Query -Headers $adminH }
$users = $null
try { $users = @(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influxUrl -Query 'SHOW USERS' -Headers $adminH)) }
catch {
    # No accounts yet (fresh install, or the first start with authentication after an upgrade):
    # InfluxDB accepts creating the first admin account without signing in.
    $noted = Test-Path -LiteralPath $uncheckedFile
    if (-not $noted) { Write-UncheckedNote 'existing' }
    try { $null = Invoke-InfluxQL -Url $influxUrl -Post -Query "CREATE USER ""$($influxCred.admin.user)"" WITH PASSWORD '$($influxCred.admin.password)' WITH ALL PRIVILEGES" }
    catch {
        if ($newInflux) { throw "The first account of the new InfluxDB could not be made ($($_.Exception.Message)). Another program on this PC may have used it before setup. $tryAgain" }
        # Refused: nothing was made, and the accounts that are there are its owner's. Without an answer, one may have been made.
        if (-not $noted -and "$($_.Exception.Message)" -match '\b401\b') { [IO.File]::Delete($uncheckedFile) }
        throw "InfluxDB already has accounts that $influxCredFile does not match ($($_.Exception.Message)). Restore that file from a backup, or remove InfluxDB's meta folder to start its accounts over (data is kept)."
    }
    $users = @(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influxUrl -Query 'SHOW USERS' -Headers $adminH))
    Ok 'InfluxDB authentication on (accounts in an admin-only file)'
}
foreach ($k in 'telegraf', 'grafana') {
    $u = $influxCred.$k
    if ($users -contains $u.user) { Invoke-AdminQL "SET PASSWORD FOR ""$($u.user)"" = '$($u.password)'" }
    else { Invoke-AdminQL "CREATE USER ""$($u.user)"" WITH PASSWORD '$($u.password)'" }
}
$dbs = @(Get-InfluxQLColumn (Invoke-InfluxQL -Url $influxUrl -Query 'SHOW DATABASES' -Headers $adminH))
if (Test-Path -LiteralPath $uncheckedFile) {
    # Nobody else's account or data in it. Checked after the other two accounts: InfluxDB makes one at a time, so what was asked for before is there by now.
    $r = Invoke-InfluxQL -Url $influxUrl -Query 'SHOW USERS' -Headers $adminH
    $why = Get-FirstStartProblem -User @(Get-InfluxQLColumn $r) -Admin @(Get-InfluxQLColumn $r 1) -Database $dbs -NewServer:$newInflux
    if ($why) { throw "InfluxDB is not used: $why in it is not setup's, so another program on this PC used it while setup made its accounts. $tryAgain" }
    [IO.File]::Delete($uncheckedFile)
}
if ($dbs -notcontains $Database) {
    Invoke-AdminQL ("CREATE DATABASE $dbq" + $(if ($RetentionDays -gt 0) { " WITH DURATION $($RetentionDays)d SHARD DURATION 1d" }))
    Ok "Created database '$Database' (keeps $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'data forever' }))"
} else {
    if ($RetentionDays -gt 0) { Invoke-AdminQL "ALTER RETENTION POLICY ""autogen"" ON $dbq DURATION $($RetentionDays)d SHARD DURATION 1d DEFAULT" }
    Ok "Database '$Database' exists (retention $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'unchanged' }))"
}
Invoke-AdminQL "GRANT ALL ON $dbq TO ""$($influxCred.telegraf.user)"""
Invoke-AdminQL "REVOKE ALL ON $dbq FROM ""$($influxCred.grafana.user)"""   # nothing but READ, also after an older grant
Invoke-AdminQL "GRANT READ ON $dbq TO ""$($influxCred.grafana.user)"""

Stop-StackTask $grafanaTask @($grafanaHome, $grafanaData)
Confirm-StackTrust 'Grafana' $grafanaHome
Register-StackTask $grafanaTask $grafanaExe "server --homepath `"$grafanaHome`" --config `"$grafanaIni`"" $grafanaHome 'wintelefluxana: local Grafana'
if (-not (Wait-Http "$grafanaUrl/api/health" 120)) {
    throw "Grafana did not start. See $(Join-Path $grafanaData 'logs\grafana.log')."
}
Ok "Grafana running at $grafanaUrl (task '$grafanaTask')"
if ($firstGrafanaStart) {
    # The admin password only matters for the first start (it creates the admin user): take it out of the file again.
    $hdr = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("admin:$(Plain $GrafanaAdminPassword)")) }
    try { $null = Invoke-RestMethod -Uri "$grafanaUrl/api/user" -Headers $hdr -TimeoutSec 15; Ok 'Signed in as admin' }
    catch { Write-Warning "Could not sign in to Grafana as admin: $($_.Exception.Message)" }
    Write-GrafanaIni ''
    if ($generatedAdminPassword) {
        Save-StackConfigBackup $tx $adminPasswordFile
        Write-RestrictedFile -Path $adminPasswordFile -Content "Grafana (http://127.0.0.1:$GrafanaPort) user name: admin`r`npassword: $(Plain $GrafanaAdminPassword)`r`n`r`nGenerated by wintelefluxana because dashboards open without signing in. Only needed to change Grafana's settings.`r`nChange it in Grafana (Profile > Change password); this file is not updated then.`r`n"
        Ok "Grafana admin password generated and saved to $adminPasswordFile (readable by administrators only)"
    }
}
if ($GrafanaAnonymous) { Ok 'Dashboards open without signing in (read-only viewer)' }

# ---- A Grafana token for the install itself (service account "wintelefluxana", admin-only file): to see whether
# the dashboards were edited in Grafana before an upgrade replaces them, and to share the case display as a
# public link for a kiosk screen. Made with the admin password when one is at hand: at the first start, from the
# generated password file, or -GrafanaAdminPassword (an install made before 1.8.0 that asked for a password).
$tokenFile = Join-Path $grafanaData 'wintelefluxana-token.txt'
$grafanaToken = $null
if (-not $ConfigOnly) {
    if (Test-Path -LiteralPath $tokenFile) {
        $t = ConvertTo-StackSecureString ((Get-Content -LiteralPath $tokenFile -Raw).Trim())
        # Replaced only when Grafana refuses it: anything else (Grafana still starting, the datasource not
        # provisioned yet) says nothing about the token.
        $why = $null
        try {
            $chk = Test-GrafanaConnection (New-GrafanaConnection -Url $grafanaUrl -Root $grafanaUrl -Token $t) -Datasource 'PC Metrics'
            if ($chk.Identity) { $grafanaToken = $t; if (-not $chk.Ok) { Write-Verbose "Grafana token check: $($chk.Problems -join ' ')" } }
            else { $why = $chk.Problems -join ' ' }
        } catch { $why = $_.Exception.Message }
        if (-not $grafanaToken -and $why -notmatch 'did not accept') { $grafanaToken = $t; Write-Warning "Could not check the Grafana token in $tokenFile ($why); keeping it." }
        elseif (-not $grafanaToken) { Write-Warning "The Grafana token in $tokenFile no longer works ($why); making a new one if the admin password is at hand." }
    }
    if (-not $grafanaToken) {
        $adminPw = $GrafanaAdminPassword
        if (-not $adminPw -and (Test-Path -LiteralPath $adminPasswordFile)) {
            $m = [regex]::Match((Get-Content -LiteralPath $adminPasswordFile -Raw), '(?m)^password: (.+?)\r?$')
            if ($m.Success) { $adminPw = ConvertTo-StackSecureString $m.Groups[1].Value }
        }
        if ($adminPw) {
            try {
                $adm = New-GrafanaConnection -Url $grafanaUrl -Root $grafanaUrl -Credential ([pscredential]::new('admin', $adminPw))
                $grafanaToken = New-GrafanaServiceAccountToken $adm -Name 'wintelefluxana' -Role 'Admin'
                Save-StackConfigBackup $tx $tokenFile
                Write-RestrictedFile -Path $tokenFile -Content (Plain $grafanaToken)
                Ok "Grafana token for wintelefluxana saved to $tokenFile (administrators only; service account 'wintelefluxana')"
            } catch { Write-Warning "Could not make a Grafana token for wintelefluxana: $($_.Exception.Message)" }
        } else {
            Info 'No Grafana token for wintelefluxana (an install made before 1.8.0 that asked for a password): upgrades replace the dashboards without checking for edits, and the case display gets no kiosk link. Run once with -GrafanaAdminPassword to add it.'
        }
    }
}

$rule = $null
if ($GrafanaLan) {
    $rule = "$TaskPrefix Grafana (TCP $GrafanaPort)"
    if (-not (Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort $GrafanaPort -Program $grafanaExe -Profile Private -Action Allow | Out-Null
    }
    Ok "Grafana is reachable from your local network on port $GrafanaPort (firewall rule '$rule', Private networks only)"
}

[pscustomobject]@{ InfluxUrl = $influxUrl; GrafanaUrl = $grafanaUrl; DashboardDir = $dashDir; InfluxTask = $influxTask; GrafanaTask = $grafanaTask
    FirewallRule = $rule; PortFilter = $closedPort; InfluxHome = $influxHome; GrafanaHome = $grafanaHome; DataRoot = $DataRoot
    Anonymous = [bool]$GrafanaAnonymous; AdminPasswordFile = $(if (Test-Path -LiteralPath $adminPasswordFile) { $adminPasswordFile })
    InfluxUser = $influxCred.telegraf.user; InfluxPassword = (ConvertTo-StackSecureString $influxCred.telegraf.password); InfluxCredentialFile = $influxCredFile
    GrafanaToken = $grafanaToken; GrafanaTokenFile = $(if ($grafanaToken) { $tokenFile }) }
