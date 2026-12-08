<#
.SYNOPSIS
Installs Telegraf + the HWiNFO64 Telegraf plugin as a Windows service that ships
hardware/gaming metrics to InfluxDB (1.x, 2.x or 3.x), and generates a Grafana
dashboard tailored to this PC.

.DESCRIPTION
Prerequisites (not installed by this script):
  * HWiNFO64 running with "Shared Memory Support" enabled (HWiNFO Pro: no 12-hour limit)
  * InfluxDB reachable from this PC (see setup-influxdb.ps1):
      1.x: a database and a user that can WRITE to it (-Username / -Password)
      2.x: a bucket and an API token that can write to it (-Token, -Organization)
      3.x: a database and an API token (-Token)
    The version is detected automatically; override with -InfluxVersion.
  * Grafana with an InfluxDB datasource using InfluxQL for that database/bucket

What it does:
  1. Reads HWiNFO shared memory and writes output\hardware-profile.json
  2. Generates output\telegraf.conf and output\dashboard.json for this hardware
  3. Checks it can write to InfluxDB with the given credentials
  4. Downloads Telegraf (verifies InfluxData's code signature) and the
     hwinfo-telegraf-plugin (verifies a pinned SHA-256)
  5. Installs/updates the "telegraf" Windows service (auto start, restart on failure)
  6. Verifies data arrives, and optionally imports the dashboard into Grafana

Run with -GenerateOnly to just produce the config + dashboard without installing.
No InfluxDB/Grafana server? -Local installs both on this PC (a separate machine is recommended;
see README "Where to run InfluxDB and Grafana").

.EXAMPLE
.\install.ps1 -InfluxUrl http://192.168.1.10:8086 -Database pcmetrics -Username telegraf

.EXAMPLE
# InfluxDB 2.x (bucket "pcmetrics" in organization "home"); prompts for the token
.\install.ps1 -InfluxUrl http://influx:8086 -Organization home

.EXAMPLE
# InfluxDB 3.x Core/Enterprise; prompts for the token
.\install.ps1 -InfluxUrl http://influx:8181

.EXAMPLE
.\install.ps1 -InfluxUrl http://influx:8086 -GrafanaUrl http://grafana:3000 -GrafanaToken (Read-Host -AsSecureString)

.EXAMPLE
.\install.ps1 -GenerateOnly -InfluxUrl http://influx:8086

.EXAMPLE
# No server: install InfluxDB + Grafana on this PC as well
.\install.ps1 -Local
#>
[CmdletBinding()]
param(
    [string]$InfluxUrl,                             # your InfluxDB server (required unless -Local)
    [switch]$Local,                                 # install InfluxDB + Grafana on THIS PC instead (see README: remote is recommended)
    [switch]$GrafanaLan,                            # -Local: let other devices on your network open Grafana
    [securestring]$GrafanaAdminPassword,            # -Local: password for Grafana's "admin" user (prompted on first install)
    [int]$RetentionDays = 30,                       # -Local: days of data to keep (0 = forever)
    [string]$Database = 'pcmetrics',                # 1.x/3.x database, 2.x bucket
    [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto',
    [string]$Username = 'telegraf',                 # 1.x only
    [securestring]$Password,                        # 1.x only (prompted)
    [securestring]$Token,                           # 2.x/3.x API token (prompted)
    [string]$Organization,                          # 2.x only (prompted)
    [string]$InstallDir = 'C:\Program Files\Telegraf',
    [string]$TelegrafVersion = '1.40.4',
    [string]$OutputDir = (Join-Path $PSScriptRoot 'output'),
    [string]$ProfilePath,                         # reuse an (edited) hardware-profile.json instead of re-detecting
    [string[]]$ExtraProfiles,                     # hardware-profile.json files from your other PCs (keeps their panels in the shared dashboard)
    [string]$Interval = '10s',
    [string[]]$Services = @('WinDefend', 'Winmgmt', 'Audiosrv', 'Dnscache', 'LanmanServer', 'Spooler'),
    [string]$DashboardTitle = 'Gaming PC Health & Performance',
    [string]$GrafanaDatasource = 'PC Metrics',      # name of your Grafana InfluxDB datasource (preselected in the dashboard)
    [string]$DashboardUid = 'wintelefluxana-gaming',
    [string]$GrafanaUrl,
    [securestring]$GrafanaToken,
    [switch]$WireView,                            # include the Thermal Grizzly WireView Pro II panels before the device is detected
    [switch]$GenerateOnly,
    [switch]$Force                                # replace an existing telegraf service/config (a backup is kept)
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$PluginVersion = '1.2.0'
$PluginUrl     = "https://github.com/zachstence/hwinfo-telegraf-plugin/releases/download/v$PluginVersion/hwinfo-telegraf-plugin-$PluginVersion.exe"
$PluginSha256  = '27DD53BE33C5DD7F9CFC7A37E619EE010FE3BFF2A028F9E9AC2EB924A4634EBC'
$TelegrafUrl   = "https://dl.influxdata.com/telegraf/releases/telegraf-$($TelegrafVersion)_windows_amd64.zip"
$Scripts       = Join-Path $PSScriptRoot 'scripts'

function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }
# Runs a native program. Windows PowerShell 5.1 turns anything a program writes to stderr into an
# error record, which $ErrorActionPreference = 'Stop' makes fatal - and Telegraf writes normal
# warnings ("W! ...") to stderr. So run with 'Continue', capture everything, and judge by exit code.
function Invoke-Native([string]$exe, [string[]]$arguments, [string]$what) {
    $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $exe @arguments 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $eap }
    if ($code -ne 0) {
        $out | Where-Object { $_ -match '\S' } | Select-Object -Last 15 | ForEach-Object { Write-Host "      $_" -ForegroundColor Yellow }
        throw "$what failed (exit code $code)."
    }
    $out
}
function Plain([securestring]$s) { if (-not $s) { return '' }; [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) }
Import-Module (Join-Path $Scripts 'Influx.psm1') -Force

# ------------------------------------------------------------------ preflight
Step 'Preflight'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $GenerateOnly -and -not $isAdmin) { throw 'Run this from an elevated PowerShell (Run as Administrator), or use -GenerateOnly.' }
if (-not (Get-Process HWiNFO64 -ErrorAction SilentlyContinue)) { throw 'HWiNFO64 is not running. Start it (sensors window) with Shared Memory Support enabled, then re-run.' }
Ok 'HWiNFO64 is running'
$hwTask = Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.State -ne 'Disabled' -and ($_.Actions.Execute -match 'HWiNFO') }
$hwRun  = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run', 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -ErrorAction SilentlyContinue |
          ForEach-Object { $_.PSObject.Properties.Value } | Where-Object { "$_" -match 'HWiNFO' }
if (-not $hwTask -and -not $hwRun) { Write-Warning 'HWiNFO64 does not appear to start with Windows. Enable HWiNFO Settings > "Auto Start" so metrics resume after a reboot.' }

$stack = $null
if ($Local) {
    if ($GenerateOnly) { throw '-Local installs InfluxDB and Grafana, so it cannot be combined with -GenerateOnly.' }
    if ($InfluxUrl) { throw 'Use either -InfluxUrl (your own InfluxDB) or -Local (install one on this PC), not both.' }
    Write-Warning ('-Local runs InfluxDB and Grafana on this gaming PC (about 400 MB of RAM, little CPU). A separate ' +
        'machine (NAS, Home Assistant, home server) is recommended: it costs the PC nothing and keeps your history if this PC is reinstalled.')
    $stackArgs = @{ Database = $Database; RetentionDays = $RetentionDays; GrafanaLan = $GrafanaLan; Force = $Force }
    if ($GrafanaAdminPassword) { $stackArgs.GrafanaAdminPassword = $GrafanaAdminPassword }
    $stack = @(& (Join-Path $Scripts 'Install-LocalStack.ps1') @stackArgs) | Select-Object -Last 1
    $InfluxUrl = $stack.InfluxUrl; $InfluxVersion = '1'; $Username = ''      # local InfluxDB only listens on 127.0.0.1, no auth
    if ($GrafanaDatasource -ne 'PC Metrics') { Info "Local Grafana's datasource is named 'PC Metrics'; using that for the dashboard."; $GrafanaDatasource = 'PC Metrics' }
} elseif (-not $InfluxUrl) {
    throw 'Pass -InfluxUrl http://<your-influxdb>:8086 (recommended), or -Local to install InfluxDB and Grafana on this PC.'
}

Step "Checking InfluxDB at $InfluxUrl"
$ver = Get-InfluxVersion -Url $InfluxUrl
Ok "InfluxDB is reachable$(if ($ver.Major) { " (version $($ver.Version))" })"
$major = if ($InfluxVersion -ne 'auto') { [int]$InfluxVersion } else { $ver.Major }
if (-not $major) { throw "Could not detect the InfluxDB version at $InfluxUrl ($($ver.Product)). Re-run with -InfluxVersion 1, 2 or 3." }
if ($major -eq 1) {
    if (-not $Password -and $Username) { $Password = Read-Host "InfluxDB 1.x password for user '$Username'" -AsSecureString }
    $plainPw = Plain $Password; $plainToken = ''
} else {
    if (-not $Token) { $Token = Read-Host "InfluxDB $major.x API token (needs write access to '$Database')" -AsSecureString }
    $plainToken = Plain $Token; $plainPw = ''
    if ($major -eq 2 -and -not $Organization) { $Organization = Read-Host 'InfluxDB 2.x organization name' }
}
$influxHeaders = New-InfluxHeaders -Major $major -Username $Username -Password $plainPw -Token $plainToken
if ($major -eq 3 -and $ver.Version -eq '3.x') {
    try { $v3 = Get-InfluxVersion -Url $InfluxUrl -Headers $influxHeaders; if ($v3.Major -eq 3) { Info "Version $($v3.Version) ($($v3.Product))" } } catch { }
}
Info "Using the InfluxDB $major.x API"

# ------------------------------------------------------------------ hardware profile + generated files
Step 'Discovering hardware from HWiNFO shared memory'
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
if ($ProfilePath) { Copy-Item $ProfilePath (Join-Path $OutputDir 'hardware-profile.json') -Force; Info "Using existing profile $ProfilePath" }
else { & (Join-Path $Scripts 'Get-HardwareProfile.ps1') -OutFile (Join-Path $OutputDir 'hardware-profile.json') }
$profileFile = Join-Path $OutputDir 'hardware-profile.json'

Step 'Generating Telegraf config and Grafana dashboard'
$genConf = Join-Path $OutputDir 'telegraf.conf'
& (Join-Path $Scripts 'New-TelegrafConfig.ps1') -ProfilePath $profileFile -OutFile $genConf -InfluxUrl $InfluxUrl -Database $Database `
    -InfluxVersion $major -Organization "$Organization" -Username $Username -InstallDir $InstallDir -Interval $Interval -Services $Services
& (Join-Path $Scripts 'New-Dashboard.ps1') -ProfilePath (@($profileFile) + @($ExtraProfiles | Where-Object { $_ })) -OutFile (Join-Path $OutputDir 'dashboard.json') -Title $DashboardTitle -Uid $DashboardUid -WireView:$WireView -Datasource $GrafanaDatasource

# ------------------------------------------------------------------ InfluxDB connectivity
Step 'Test write to InfluxDB'
$who = if ($major -eq 1) { "User '$Username'" } else { 'The token' }
$store = if ($major -eq 2) { "bucket '$Database' (organization '$Organization')" } else { "database '$Database'" }
if ($major -eq 3) {
    # InfluxDB 3 silently creates a missing database on write, so check the name first.
    try {
        $dbs = Invoke-RestMethod -Uri ($InfluxUrl.TrimEnd('/') + '/api/v3/configure/database?format=json') -Headers $influxHeaders -TimeoutSec 15
        $names = @($dbs | ForEach-Object { $_.'iox::database' } | Where-Object { $_ -and $_ -ne '_internal' })
        if ($names.Count -and $names -notcontains $Database) {
            throw "Database '$Database' does not exist on this InfluxDB 3 server (found: $($names -join ', ')). Create it with setup-influxdb.ps1, or pass -Database with the right name."
        }
    } catch { if ("$_" -match 'does not exist on this') { throw } }
}
try {
    Invoke-InfluxWrite -Url $InfluxUrl -Major $major -Database $Database -Organization $Organization -Headers $influxHeaders `
        -Lines "wintelefluxana_install,host=$env:COMPUTERNAME ok=1i"
    Ok "$who can write to $store"
} catch {
    $e = Get-HttpErrorText $_
    switch ($e.Code) {
        401 { throw "InfluxDB rejected the $(if ($major -eq 1) { "credentials for '$Username'" } else { 'token' }) (401): $($e.Message)" }
        403 { throw "$who has no write permission on $store (403): $($e.Message)" }
        404 { throw "Not found (404): $($e.Message). Create the $(if ($major -eq 2) { 'bucket' } else { 'database' }) with setup-influxdb.ps1, or check -Database$(if ($major -eq 2) { ' / -Organization' })." }
        default { throw "Test write to InfluxDB failed: $($e.Message)" }
    }
}

if ($GenerateOnly) {
    Step 'Done (generate only)'
    Info "Files are in $OutputDir. Nothing was installed."
    return
}

# ------------------------------------------------------------------ downloads
Step 'Downloading Telegraf and the HWiNFO plugin'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("wintelefluxana-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $zip = Join-Path $tmp 'telegraf.zip'
    Info $TelegrafUrl
    Invoke-WebRequest -UseBasicParsing -Uri $TelegrafUrl -OutFile $zip
    Expand-Archive $zip -DestinationPath (Join-Path $tmp 'telegraf') -Force
    $tgExe = Get-ChildItem (Join-Path $tmp 'telegraf') -Recurse -Filter telegraf.exe | Select-Object -First 1
    if (-not $tgExe) { throw 'telegraf.exe not found in the downloaded archive' }
    $sig = Get-AuthenticodeSignature $tgExe.FullName
    if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'InfluxData') {
        throw "telegraf.exe signature check failed ($($sig.Status), $($sig.SignerCertificate.Subject)). Aborting."
    }
    Ok "Telegraf $TelegrafVersion downloaded; signed by InfluxData"

    $plug = Join-Path $tmp 'hwinfo-telegraf-plugin.exe'
    Info $PluginUrl
    Invoke-WebRequest -UseBasicParsing -Uri $PluginUrl -OutFile $plug
    $hash = (Get-FileHash $plug -Algorithm SHA256).Hash
    if ($hash -ne $PluginSha256) { throw "hwinfo-telegraf-plugin SHA-256 mismatch (got $hash, expected $PluginSha256). Aborting." }
    Ok "hwinfo-telegraf-plugin v$PluginVersion downloaded; SHA-256 verified"

    # -------------------------------------------------------------- service install
    Step "Installing to $InstallDir"
    $svc = Get-Service telegraf -ErrorAction SilentlyContinue
    $installedConf = Join-Path $InstallDir 'telegraf.conf'
    if ($svc -or (Test-Path $installedConf)) {
        if (-not $Force) { throw "A telegraf service/config already exists. Re-run with -Force to replace it (the old telegraf.conf is backed up)." }
        if ($svc -and $svc.Status -ne 'Stopped') { Stop-Service telegraf -Force; Info 'Stopped existing telegraf service' }
        if (Test-Path $installedConf) {
            $bak = "$installedConf.bak-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
            Copy-Item $installedConf $bak; Info "Backed up existing config to $bak"
        }
    }
    New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
    Copy-Item $tgExe.FullName (Join-Path $InstallDir 'telegraf.exe') -Force
    Copy-Item $plug (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe') -Force

    # Installed copy carries the real password/token; restrict it to SYSTEM + Administrators.
    function TomlEsc([string]$s) { $s -replace '\\', '\\' -replace '"', '\"' }
    $conf = (Get-Content $genConf -Raw).
        Replace('password = "${INFLUX_PASSWORD}"   # install.ps1 puts the real password in the installed copy only', "password = ""$(TomlEsc $plainPw)""").
        Replace('token = "${INFLUX_TOKEN}"   # install.ps1 puts the real token in the installed copy only', "token = ""$(TomlEsc $plainToken)""")
    if ($conf -match '\$\{INFLUX_(PASSWORD|TOKEN)\}') { throw 'Could not insert the InfluxDB credentials into telegraf.conf' }
    [IO.File]::WriteAllText($installedConf, $conf, (New-Object Text.UTF8Encoding $false))
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', 'Allow')))
    }
    Set-Acl $installedConf $acl
    Ok 'telegraf.conf installed (readable only by SYSTEM and Administrators)'

    $tgInstalled = Join-Path $InstallDir 'telegraf.exe'
    $null = Invoke-Native $tgInstalled @('--config', $installedConf, '--test', '--input-filter', 'cpu') 'Validating telegraf.conf (telegraf --test)'
    Ok 'Telegraf accepted the config'

    if (-not (Get-Service telegraf -ErrorAction SilentlyContinue)) {
        $null = Invoke-Native $tgInstalled @('--service', 'install', '--service-name', 'telegraf', '--config', $installedConf) 'Registering the telegraf service'
        Info 'Registered telegraf service'
    } else {
        # make sure the existing service points at this install
        $null = Invoke-Native 'sc.exe' @('config', 'telegraf', 'binPath=', "`"$tgInstalled`" --config `"$installedConf`" --service-name telegraf") 'Updating the telegraf service path'
    }
    $null = Invoke-Native 'sc.exe' @('config', 'telegraf', 'start=', 'delayed-auto') 'Setting delayed auto-start'
    $null = Invoke-Native 'sc.exe' @('failure', 'telegraf', 'reset=', '86400', 'actions=', 'restart/10000/restart/10000/restart/60000') 'Setting restart-on-failure'
    Start-Service telegraf
    Ok 'telegraf service started (delayed auto-start, restarts on failure)'
} finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ------------------------------------------------------------------ verify
Step 'Verifying data reaches InfluxDB (about 30 seconds)'
Start-Sleep -Seconds 30
$verified = $false
try {
    $q = "SELECT count(""temp"") FROM ""hwinfo"" WHERE time > now() - 1m AND ""host"" = '$env:COMPUTERNAME'"
    $r = Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Query $q -Headers $influxHeaders
    $n = $r.series[0].values[0][1]
    if ($n -gt 0) { Ok "$n HWiNFO temperature points received in the last minute"; $verified = $true }
} catch { Info "Could not read back from InfluxDB (the $(if ($major -eq 1) { 'user' } else { 'token' }) may only be allowed to write) - checking the Telegraf log instead." }
if (-not $verified) {
    $log = Join-Path $InstallDir 'telegraf.log'
    $errs = Get-Content $log -ErrorAction SilentlyContinue | Select-String ' E! ' | Where-Object { $_ -notmatch 'No config found' } | Select-Object -Last 5
    if ($errs) { Write-Warning "Telegraf logged errors:"; $errs | ForEach-Object { Write-Warning $_.Line } }
    else { Info "No errors in $log. Check Grafana in a minute." }
}

# ------------------------------------------------------------------ Grafana
$dashFile = Join-Path $OutputDir 'dashboard.json'
if ($stack) {
    Copy-Item $dashFile (Join-Path $stack.DashboardDir 'wintelefluxana.json') -Force
    Ok "Dashboard provisioned into the local Grafana (it appears within 30 seconds)"
} elseif ($GrafanaUrl -and $GrafanaToken) {
    Step "Importing dashboard into Grafana at $GrafanaUrl"
    & (Join-Path $PSScriptRoot 'import-dashboard.ps1') -GrafanaUrl $GrafanaUrl -Token $GrafanaToken -DashboardPath $dashFile
}

Step 'Done'
Info "Telegraf:   $InstallDir (service 'telegraf', log telegraf.log)"
Info "Generated:  $OutputDir (hardware-profile.json, telegraf.conf, dashboard.json)"
if ($stack) {
    Info "InfluxDB:   $($stack.InfluxUrl) (task '$($stack.InfluxTask)', keeps $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'data forever' }))"
    Info "Grafana:    $($stack.GrafanaUrl)/d/$DashboardUid  (user 'admin'; task '$($stack.GrafanaTask)')"
    if ($GrafanaLan) { Info "            from other devices: http://$($env:COMPUTERNAME):$(([uri]$stack.GrafanaUrl).Port)/d/$DashboardUid" }
} elseif (-not ($GrafanaUrl -and $GrafanaToken)) { Info "Dashboard:  import $dashFile in Grafana (Dashboards > New > Import), or run import-dashboard.ps1" }
