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
  * InfluxDB runs without authentication because it only accepts connections from this PC.

Files: programs in <InstallRoot> (default C:\Program Files\wintelefluxana), data, config and
provisioning in <DataRoot> (default C:\ProgramData\wintelefluxana), readable only by SYSTEM
and Administrators. Grafana gets the "PC Metrics" datasource and the dashboard through its
provisioning folder, so nothing has to be imported.

Downloads are checked against pinned SHA-256 hashes (InfluxData and Grafana don't sign their
Windows binaries).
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
    [string]$DashboardPath,                 # optional: provision this dashboard right away
    [string]$TaskPrefix = 'wintelefluxana',
    [switch]$Force,                         # reinstall/upgrade the programs (data is kept)
    [switch]$ConfigOnly                     # download + write config files only: no tasks, no ACLs, nothing started
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
Import-Module (Join-Path $PSScriptRoot 'Influx.psm1') -Force

# ------------------------------------------------------------------ pinned versions
$InfluxVersion  = '1.13.2'
$InfluxZipUrl   = "https://dl.influxdata.com/influxdb/releases/v$InfluxVersion/influxdb-$InfluxVersion-windows_amd64.zip"
$InfluxSha256   = '5E61905D8A50D1775AE329183A1C2B4F798ABD6328B812A7BF27870AE2FE87BB'
$GrafanaVersion = '13.3.2'
$GrafanaZipUrl  = "https://dl.grafana.com/oss/release/grafana-$GrafanaVersion.windows-amd64.zip"
$GrafanaSha256  = '29137867C59D769B256959B264EE82E02B11CF87E44403BC58EBD2F230302319'

# Grafana data-source plugins with a backend process; none of them is used by this dashboard.
$UnusedPlugins = @('cloudwatch', 'elasticsearch', 'grafana-azure-monitor-datasource', 'grafana-postgresql-datasource',
    'grafana-pyroscope-datasource', 'grafana-testdata-datasource', 'graphite', 'jaeger', 'loki', 'mssql', 'mysql',
    'opentsdb', 'parca', 'prometheus', 'stackdriver', 'tempo', 'zipkin')

function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }
function Plain([securestring]$s) { if (-not $s) { return '' }; [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
function Fwd([string]$p) { $p.Replace('\', '/') }
function Write-Text([string]$path, [string]$text) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path) | Out-Null
    [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false))
}
function Protect-Path([string]$path) {
    # SYSTEM + Administrators only (config files hold the Grafana admin password on first start)
    $acl = Get-Acl $path
    $acl.SetAccessRuleProtection($true, $false)
    @($acl.Access) | ForEach-Object { [void]$acl.RemoveAccessRule($_) }
    $inherit = if ((Get-Item $path).PSIsContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', $inherit, 'None', 'Allow')))
    }
    Set-Acl $path $acl
}
function Get-Verified([string]$url, [string]$sha, [string]$dir) {
    $zip = Join-Path $dir (Split-Path $url -Leaf)
    Info $url
    (New-Object Net.WebClient).DownloadFile($url, $zip)
    $got = (Get-FileHash $zip -Algorithm SHA256).Hash
    if ($got -ne $sha) { throw "SHA-256 mismatch for $(Split-Path $url -Leaf) (got $got, expected $sha). Aborting." }
    $x = Join-Path $dir ([IO.Path]::GetFileNameWithoutExtension($zip))
    Expand-Archive $zip -DestinationPath $x -Force
    $x
}
function Stop-StackTask([string]$name, [string[]]$roots) {
    # Stops the task and every process running from its folders. Grafana's data-source plugins run as
    # separate processes that keep running (orphaned) if only grafana.exe is stopped.
    if (Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) { Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $p = $_.ExecutablePath; $p -and @($roots | Where-Object { $p.StartsWith($_.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase) }).Count
    } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Seconds 2
}
function Register-StackTask([string]$name, [string]$exe, [string]$arguments, [string]$workDir, [string]$description) {
    $action    = New-ScheduledTaskAction -Execute $exe -Argument $arguments -WorkingDirectory $workDir
    $trigger   = New-ScheduledTaskTrigger -AtStartup
    $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
    $settings  = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew -Priority 7
    $task = New-ScheduledTask -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description $description
    Register-ScheduledTask -TaskName $name -InputObject $task -Force | Out-Null
    Start-ScheduledTask -TaskName $name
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
$haveInflux = Test-Path $influxExe; $haveGrafana = Test-Path $grafanaExe
$firstGrafanaStart = -not (Test-Path (Join-Path $grafanaData 'data\grafana.db'))
if ($firstGrafanaStart -and -not $GrafanaAdminPassword) {
    $GrafanaAdminPassword = Read-Host 'Choose a password for the Grafana "admin" user' -AsSecureString
}
if ($firstGrafanaStart -and (Plain $GrafanaAdminPassword).Length -lt 8) { throw 'Use a Grafana admin password of at least 8 characters.' }

# ------------------------------------------------------------------ downloads
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('wintelefluxana-local-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    if (-not $haveInflux -or $Force) {
        Step "Downloading InfluxDB $InfluxVersion"
        $x = Get-Verified $InfluxZipUrl $InfluxSha256 $tmp
        $src = (Get-ChildItem $x -Recurse -Filter influxd.exe | Select-Object -First 1).DirectoryName
        Stop-StackTask $influxTask @($influxHome)
        New-Item -ItemType Directory -Force -Path $influxHome | Out-Null
        Copy-Item (Join-Path $src '*') $influxHome -Recurse -Force
        Ok "InfluxDB $InfluxVersion installed to $influxHome (SHA-256 verified)"
    } else { Ok "InfluxDB already installed in $influxHome (use -Force to reinstall)" }

    if (-not $haveGrafana -or $Force) {
        Step "Downloading Grafana $GrafanaVersion (about 500 MB)"
        $x = Get-Verified $GrafanaZipUrl $GrafanaSha256 $tmp
        $src = (Get-ChildItem $x -Directory | Select-Object -First 1).FullName
        Stop-StackTask $grafanaTask @($grafanaHome, $grafanaData)
        if (Test-Path $grafanaHome) { Remove-Item $grafanaHome -Recurse -Force }
        New-Item -ItemType Directory -Force -Path $grafanaHome | Out-Null
        Copy-Item (Join-Path $src '*') $grafanaHome -Recurse -Force
        Ok "Grafana $GrafanaVersion installed to $grafanaHome (SHA-256 verified)"
    } else { Ok "Grafana already installed in $grafanaHome (use -Force to reinstall)" }
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------ InfluxDB
Step 'Configuring InfluxDB'
New-Item -ItemType Directory -Force -Path $influxData | Out-Null
if (-not $ConfigOnly) { Protect-Path $DataRoot }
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
  auth-enabled = false
  log-enabled = false
  flux-enabled = false

[logging]
  level = "warn"
"@
Ok "Wrote $influxConf"

# ------------------------------------------------------------------ Grafana
Step 'Configuring Grafana'
foreach ($d in 'data', 'logs', 'plugins', 'provisioning\datasources', 'provisioning\dashboards', 'provisioning\plugins', 'provisioning\alerting', 'dashboards') {
    New-Item -ItemType Directory -Force -Path (Join-Path $grafanaData $d) | Out-Null
}
function Write-GrafanaIni([string]$adminPassword) {
    $pwLine = if ($adminPassword) { "admin_password = """ + $adminPassword.Replace('"', '\"') + '"' } else { '; admin password was set on first start; change it in Grafana' }
    Write-Text $grafanaIni @"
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

[plugins]
; Grafana starts a ~75 MB helper process for every data-source plugin it loads. Only InfluxDB is
; needed here, so skip the rest, and don't download the "preinstalled" app plugins.
preinstall_disabled = true
disable_plugins = $($UnusedPlugins -join ',')
"@
}
Write-GrafanaIni $(if ($firstGrafanaStart) { Plain $GrafanaAdminPassword } else { '' })
Write-Text (Join-Path $provDir 'datasources\wintelefluxana.yaml') @"
# Generated by wintelefluxana: the local InfluxDB, named to match the dashboard's default.
apiVersion: 1
datasources:
  - name: PC Metrics
    uid: wintelefluxana-pc-metrics
    type: influxdb
    access: proxy
    url: $influxUrl
    isDefault: true
    editable: true
    jsonData:
      dbName: $Database
      httpMode: GET
      version: InfluxQL
"@
Write-Text (Join-Path $provDir 'dashboards\wintelefluxana.yaml') @"
# Generated by wintelefluxana: loads dashboards from this folder. Edits made in Grafana can be saved
# (allowUiUpdates), but re-running install.ps1 -Local replaces the dashboard file.
apiVersion: 1
providers:
  - name: wintelefluxana
    type: file
    allowUiUpdates: true
    updateIntervalSeconds: 30
    options:
      path: $(Fwd $dashDir)
"@
if ($DashboardPath) { Copy-Item $DashboardPath (Join-Path $dashDir 'wintelefluxana.json') -Force }
Ok "Wrote $grafanaIni and provisioning for the 'PC Metrics' datasource and dashboard"

$grafanaUrl = "http://127.0.0.1:$GrafanaPort"
if ($ConfigOnly) {
    Step 'Done (config only: nothing was started or registered)'
    Info "InfluxDB: `"$influxExe`" -config `"$influxConf`""
    Info "Grafana:  `"$grafanaExe`" server --homepath `"$grafanaHome`" --config `"$grafanaIni`""
    Info "Create the database once InfluxDB runs: CREATE DATABASE ""$Database""$(if ($RetentionDays -gt 0) { " WITH DURATION $($RetentionDays)d" })"
    return [pscustomobject]@{ InfluxUrl = $influxUrl; GrafanaUrl = $grafanaUrl; DashboardDir = $dashDir; InfluxConfig = $influxConf; GrafanaConfig = $grafanaIni }
}
if (-not $ConfigOnly) { Protect-Path $DataRoot }

# ------------------------------------------------------------------ start
Step 'Starting InfluxDB and Grafana'
Stop-StackTask $influxTask @($influxHome)
Register-StackTask $influxTask $influxExe "-config `"$influxConf`"" $influxHome 'wintelefluxana: local InfluxDB for HWiNFO/Telegraf metrics'
if (-not (Wait-Http "$influxUrl/ping" 60)) { throw "InfluxDB did not start. Run `"$influxExe`" -config `"$influxConf`" in a console to see why." }
Ok "InfluxDB running at $influxUrl (task '$influxTask')"

$dbq = '"' + $Database.Replace('"', '\"') + '"'
$dbs = @((Invoke-InfluxQL -Url $influxUrl -Query 'SHOW DATABASES').series[0].values | ForEach-Object { $_[0] })
if ($dbs -notcontains $Database) {
    $null = Invoke-InfluxQL -Url $influxUrl -Post -Query ("CREATE DATABASE $dbq" + $(if ($RetentionDays -gt 0) { " WITH DURATION $($RetentionDays)d SHARD DURATION 1d" }))
    Ok "Created database '$Database' (keeps $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'data forever' }))"
} else {
    if ($RetentionDays -gt 0) { $null = Invoke-InfluxQL -Url $influxUrl -Post -Query "ALTER RETENTION POLICY ""autogen"" ON $dbq DURATION $($RetentionDays)d SHARD DURATION 1d DEFAULT" }
    Ok "Database '$Database' exists (retention $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'unchanged' }))"
}

Stop-StackTask $grafanaTask @($grafanaHome, $grafanaData)
Register-StackTask $grafanaTask $grafanaExe "server --homepath `"$grafanaHome`" --config `"$grafanaIni`"" $grafanaHome 'wintelefluxana: local Grafana'
if (-not (Wait-Http "$grafanaUrl/api/health" 120)) { throw "Grafana did not start. See $(Join-Path $grafanaData 'logs\grafana.log')." }
Ok "Grafana running at $grafanaUrl (task '$grafanaTask')"
if ($firstGrafanaStart) {
    # The admin password only matters for the first start (it creates the admin user): take it out of the file again.
    $hdr = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("admin:$(Plain $GrafanaAdminPassword)")) }
    try { $null = Invoke-RestMethod -Uri "$grafanaUrl/api/user" -Headers $hdr -TimeoutSec 15; Ok 'Signed in as admin' }
    catch { Write-Warning "Could not sign in to Grafana as admin: $($_.Exception.Message)" }
    Write-GrafanaIni ''
}

if ($GrafanaLan) {
    $rule = "$TaskPrefix Grafana (TCP $GrafanaPort)"
    if (-not (Get-NetFirewallRule -DisplayName $rule -ErrorAction SilentlyContinue)) {
        New-NetFirewallRule -DisplayName $rule -Direction Inbound -Protocol TCP -LocalPort $GrafanaPort -Program $grafanaExe -Profile Private -Action Allow | Out-Null
    }
    Ok "Grafana is reachable from your local network on port $GrafanaPort (firewall rule '$rule', Private networks only)"
}

[pscustomobject]@{ InfluxUrl = $influxUrl; GrafanaUrl = $grafanaUrl; DashboardDir = $dashDir; InfluxTask = $influxTask; GrafanaTask = $grafanaTask }
