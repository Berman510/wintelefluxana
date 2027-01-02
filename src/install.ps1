<#
.SYNOPSIS
Installs Telegraf + the HWiNFO64 Telegraf plugin as a Windows service ("wintelefluxana-telegraf")
that ships hardware/gaming metrics to InfluxDB (1.x, 2.x or 3.x), and generates a Grafana
dashboard tailored to this PC.

.DESCRIPTION
Prerequisites:
  * HWiNFO64 running with "Shared Memory Support" enabled (HWiNFO Pro: no 12-hour limit).
    HWiNFO is proprietary software by REALiX, not part of this project. The installer finds an
    installed or portable copy (-HWiNFOPath) and checks that it publishes fresh readings; if not, it
    offers to install it through WinGet (HWiNFO's own installer opens, so you review its license),
    to start it, and to turn on the settings collection needs (the INI is backed up first). It asks
    before every change; without a console, -InstallHWiNFO / -ConfigureHWiNFO allow them. An existing
    HWiNFO is never upgraded or uninstalled, and the free version's 12-hour limit is never worked around.
  * InfluxDB reachable from this PC (see setup-influxdb.ps1), or -Local to install one here:
      1.x: a database and a user that can WRITE to it (-Username / -Password)
      2.x: a bucket and an API token that can write to it (-Token, -Organization)
      3.x: a database and an API token (-Token)
    The version is detected automatically; override with -InfluxVersion.
  * Grafana with an InfluxDB datasource using InfluxQL for that database/bucket

Modes (see docs/operations.md):
  (default)      Install, or upgrade/reconfigure an existing wintelefluxana install. Transactional:
                 everything is downloaded, verified, generated and validated in a protected staging
                 folder first; the running service is only stopped once the replacement is ready, and
                 a failed start or failed delivery check restores the previous files, service settings
                 and state.
  -Upgrade       Same, re-using the settings recorded in the install manifest (no parameters needed).
  -Repair        Like -Upgrade, but also re-uses the installed hardware profile (no re-detection).
  -GenerateOnly  Offline: writes hardware-profile.json, telegraf.conf, dashboard.json, canvas.json (2.0) and
                 case-display.json to -OutputDir (without it, from an installed copy: to a new
                 folder in the temporary folder).
                 Contacts nothing (except an unauthenticated version check when -InfluxVersion is
                 'auto'), installs nothing, writes nothing to InfluxDB, needs no credentials or admin.
  -Validate      Checks connectivity, credentials and write (and, with read access, read-back) to
                 InfluxDB; changes nothing on this PC. Writes one marker point to InfluxDB.
  -ListPcs       Shows the PCs the database knows (name, last seen, CPU and graphics card) and what an install
                 would do about the name of this one. With an install here it needs no other parameter.
  -WhatIf        Discovers hardware, generates files (where -GenerateOnly would) and prints every action
                 an install would take.
  Uninstall: uninstall.ps1 (run it without flags to choose what is kept; -RemoveData deletes local data).

Exit codes: 0 success (telemetry delivery verified) | 10 installed, delivery NOT verified (no read
access; check Grafana) | 2 invalid parameters / preflight failed | 3 InfluxDB unreachable or rejected
the credentials | 4 install failed and was rolled back | 5 install failed and the rollback was
incomplete (manual action needed) | 6 conflict with an existing installation (nothing changed) |
7 the installed version is newer than this one (nothing changed) | 1 other.

.EXAMPLE
.\install.ps1 -InfluxUrl http://192.168.1.10:8086 -Database pcmetrics -Username telegraf

.EXAMPLE
# InfluxDB 2.x (bucket "pcmetrics" in organization "home"); prompts for the token
.\install.ps1 -InfluxUrl http://influx:8086 -Organization home

.EXAMPLE
# Upgrade after downloading a new release (same settings, same credentials)
.\install.ps1 -Upgrade

.EXAMPLE
# Move an install made before the namespaced service existed ("telegraf" in C:\Program Files\Telegraf)
.\install.ps1 -InfluxUrl http://influx:8086 -MigrateLegacy

.EXAMPLE
.\install.ps1 -GenerateOnly -InfluxUrl http://influx:8086 -InfluxVersion 1 -ProfilePath .\my-profile.json

.EXAMPLE
# Unattended: install HWiNFO through WinGet if it is missing (its installer still opens for its
# license), turn on shared memory, sensors-only mode and Auto Start, and start it
.\install.ps1 -InfluxUrl http://influx:8086 -NonInteractive -InstallHWiNFO -ConfigureHWiNFO

.EXAMPLE
# No server: install InfluxDB + Grafana on this PC as well
.\install.ps1 -Local
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InfluxUrl,                             # your InfluxDB server (required unless -Local, -Upgrade or -Repair)
    [switch]$Local,                                 # install InfluxDB + Grafana on THIS PC instead (see README: remote is recommended)
    [switch]$GrafanaLan,                            # -Local: let other devices on your network open Grafana
    [securestring]$GrafanaAdminPassword,            # -Local: password for Grafana's "admin" user (prompted on first install)
    [switch]$GrafanaAnonymous,                      # -Local: open dashboards without signing in (read-only); admin password generated if not given
    [switch]$KeepLocalStack,                        # moving a -Local install to a remote InfluxDB: keep the local InfluxDB and Grafana (default: remove them, keep their data)
    [int]$RetentionDays = 30,                       # -Local: days of data to keep (0 = forever)
    [string]$Database = 'pcmetrics',                # 1.x/3.x database, 2.x bucket
    [ValidateSet('auto', '1', '2', '3')][string]$InfluxVersion = 'auto',
    [string]$Username = 'telegraf',                 # 1.x only
    [securestring]$Password,                        # 1.x only (prompted; re-used from the installed config on upgrade)
    [securestring]$Token,                           # 2.x/3.x API token (prompted; re-used on upgrade)
    [string]$Organization,                          # 2.x only (prompted)
    [switch]$ReuseInfluxCredential,                 # use the installed password or token also for another server, version, user or organization than it was given for (default: a new one is needed)
    [string]$ReadUsername,                          # optional read-only 1.x user for the delivery check
    [securestring]$ReadPassword,
    [securestring]$ReadToken,                       # optional read token (2.x/3.x) for the delivery check
    [string]$PcName,                                # the name this PC's data is stored under (default: Windows' name of the PC); Windows' own name does not change
    [string]$ContinuePc,                            # go on with the history of a PC the database knows, under its name: after a reinstall, or with a new mainboard
    [switch]$ListPcs,                               # show the PCs the database knows, and which one this would be; changes nothing
    [string]$CaCertificate,                         # PEM file of a private CA for https:// InfluxDB (copied next to the config)
    [string]$ServiceName = 'wintelefluxana-telegraf',
    [string]$InstallDir = (Join-Path $env:ProgramFiles 'wintelefluxana\telegraf'),
    [string]$DataDir = (Join-Path $env:ProgramData 'wintelefluxana\telegraf'),
    [string]$TelegrafVersion,                       # default: the version pinned in dependencies.json
    [switch]$AllowUnpinnedTelegraf,                 # allow a -TelegrafVersion that is not pinned (signature still verified)
    [string]$OutputDir,                             # default: .\output next to this script (from an installed package: C:\ProgramData\wintelefluxana\output)
    [string]$ProfilePath,                           # reuse an (edited) hardware-profile.json instead of re-detecting
    [string[]]$ExtraProfiles,                       # hardware-profile.json files from your other PCs (keeps their panels in the shared dashboard)
    [ValidateSet('', 'lhm', 'hwinfo')][string]$SensorSource = '',  # 2.0: 'lhm' reads Windows Libre Hardware Monitor sensors through Wtf.Collector (no HWiNFO needed, but it can show fewer sensors); 'hwinfo' (default when the setup files have the collector) reads HWiNFO shared memory through it; '' is the 1.x hwinfo-telegraf-plugin
    [string]$CollectorDir,                          # 2.0: the Wtf.Collector package folder (contents of the wtf-collector-*.zip); default: collector\ next to this script, when it is there; needed with -SensorSource on a new install, and on upgrades that change the collector
    [string]$AppDir,                                # 2.0: the app package folder (contents of the wtf-app-*.zip: wintelefluxana.exe, the tray and the setup window); default: app\ next to this script, when it is there
    [string[]]$ExcludeSensor,                       # 2.0: sensors that are not collected, by id (dashboard-catalog.json lists them): replaces the whole list, @() collects everything. Not given: as it was. What was stored stays
    [string[]]$HideSensor,                          # 2.0: sensors that are collected and not shown on the dashboard, by id; as -ExcludeSensor
    [string[]]$HidePanel,                           # 2.0: dashboard panels that are left out, by key; as -ExcludeSensor
    [switch]$AllowUntrustedApp,                     # 2.0: install an app package that is neither pinned in dependencies.json nor signed (a development build); warned about and recorded
    [switch]$AllowUntrustedCollector,               # 2.0: install a -CollectorDir package that is neither pinned in dependencies.json nor signed (a development build); warned about and recorded
    [ValidatePattern('^\d+(ms|s|m)$')][string]$Interval = '10s',
    [ValidatePattern('^\d+(ms|s|m)$')][string]$HwinfoInterval = '1s',
    [int]$BufferLimit = 0,                          # 0 = sized for -OutageMinutes of outage
    [ValidateRange(1, 1440)][int]$OutageMinutes = 5, # outage the memory buffer should cover (when -BufferLimit is 0)
    [switch]$NoConfigWatch,                         # no driver/BIOS/Windows change markers (Watch-ConfigChanges.ps1)
    [switch]$DiskBuffer,                            # keep unsent metrics on disk across Telegraf restarts
    [string[]]$Services = @('WinDefend', 'Winmgmt', 'Audiosrv', 'Dnscache', 'LanmanServer', 'Spooler'),
    [string]$DashboardTitle = 'Gaming PC Health & Performance',
    [string]$GrafanaDatasource = 'PC Metrics',      # name of your Grafana InfluxDB datasource (preselected in the dashboard)
    [string]$DashboardUid = 'wintelefluxana-gaming',
    [string[]]$Dashboards,                          # which to make: Canvas, Full, Phone, AllPCs (your own Grafana only), Case; or None. Default: Canvas and Full; an install keeps its own
    [ValidateSet('Wide', 'Tall', 'Small', 'None')][string]$CaseDisplay = 'Wide',   # small-screen dashboard (uid wintelefluxana-case): its layout, which also chooses it; None: without
    [switch]$NoKioskLink,                           # no public link for the case display (a kiosk screen then has to sign in: docs/dashboard.md#kiosk-mode-setup)
    [string]$GrafanaUrl,
    [ValidateSet('Canvas', 'Full', 'Phone')][string]$FirstDashboard = 'Canvas',   # what opens first (the tray, a local Grafana's home); when it is not made, another one that is
    [string]$DashboardLink,                         # remote: what the tray's "Open dashboard" opens, used as given ('' removes it)
    [securestring]$GrafanaToken,                    # remote: send the dashboards with a service-account token (Editor); kept admin-only for later upgrades and the tray's refresh, or
    [pscredential]$GrafanaCredential,               # with a Grafana user (Editor; https only), never stored
    [switch]$ForgetGrafanaToken,                    # delete the saved Grafana token (and save none this time)
    [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$DashboardUpdate = 'Ask',   # a dashboard edited in Grafana (import-dashboard.ps1)
    [switch]$WireView,                              # include the Thermal Grizzly WireView Pro II panels before the device is detected
    [switch]$PresentMon,                            # HWiNFO: keep the gaming (PresentMon) panels even if no game ran during install. LibreHardwareMonitor: game FPS and frame times, which the collector gets with Intel's PresentMon (MIT, signed); on by default, -PresentMon:$false turns it off
    [switch]$FrameCapture,                          # exact benchmark FPS: Intel's PresentMon console app (MIT, signed; used if already on this PC, else downloaded). Off by default; -FrameCapture:$false turns it off
    [switch]$Tray,                                  # tray icon for one Windows user: health, links, pause, benchmarks (nothing privileged; docs/tray.md). On by default for a new install when someone is signed in; -Tray:$false leaves it out
    [switch]$ResumeAfterRestart,                    # a pause from the tray ends at the next restart (default: it lasts until Resume)
    [switch]$TrayStartup,                           # 2.0, -Tray: the app's tray starts with Windows (default). -TrayStartup:$false: only from the Start menu. Given outright, it also undoes "Disabled" in Task Manager's Startup apps
    [string]$TrayUser,                              # -Tray: the account it starts for at sign-in (default: whoever is signed in at the console)
    [switch]$TrayAllUsers,                          # -Tray: for every account that signs in to this PC, with benchmarks, exports and pausing (each still asks for administrator approval); -TrayAllUsers:$false goes back to one account
    [switch]$GenerateOnly,
    [switch]$Validate,
    [switch]$Upgrade,
    [switch]$Repair,
    [switch]$MigrateLegacy,                         # replace the pre-2026-12 "telegraf" service made by wintelefluxana
    [switch]$KeepLegacy,                            # leave that old service alone (both will report: not recommended)
    [int]$VerifyTimeoutSec = 0,                     # 0 = max(90 s, 6 collection intervals)
    [switch]$SkipVerify,
    [switch]$Interactive,                           # always ask (the setup wizard); flags pre-fill the answers
    [switch]$ChangeSettings,                        # open the setup wizard at "change the settings of this install" (the tray's Settings)
    [switch]$NonInteractive,                        # never ask: fail with exit code 2 if something required is missing
    [string]$HWiNFOPath,                            # HWiNFO64.exe (or its folder) of a portable or non-standard copy
    [switch]$InstallHWiNFO,                         # without a console: allow installing HWiNFO through WinGet if it is missing (interactive installer)
    [switch]$InstallPawnIO,                         # 2.0, -SensorSource lhm: install the PawnIO driver through WinGet without asking first (its setup opens)
    [switch]$ConfigureHWiNFO,                       # without a console: allow changing HWiNFO's settings (backed up) and starting it
    [switch]$Force                                  # take over an existing service named -ServiceName that is not recorded as wintelefluxana's
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$Scripts = Join-Path $PSScriptRoot 'scripts'
Import-Module (Join-Path $Scripts 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $Scripts 'Influx.psm1') -Force
Import-Module (Join-Path $Scripts 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $Scripts 'Wtf.Tui.psm1') -Force
Import-Module (Join-Path $Scripts 'LocalStack.psm1') -Force
Import-Module (Join-Path $Scripts 'HWiNFO.Setup.psm1') -Force
Import-Module (Join-Path $Scripts 'Grafana.psm1') -Force
Import-Module (Join-Path $Scripts 'DashboardKit.psm1') -Force      # Get-PcDashboardUid
Import-Module (Join-Path $Scripts 'Dashboards.psm1') -Force        # New-WtfDashboardSet (also rescan-hardware.ps1)
Import-Module (Join-Path $Scripts 'FrameCapture.psm1') -Force
Import-Module (Join-Path $Scripts 'Uninstall.psm1') -Force           # what an earlier uninstall kept
Import-Module (Join-Path $Scripts 'SensorProfile.psm1') -Force       # 2.0: the hardware profile from the collector's scan
Import-Module (Join-Path $Scripts 'PawnIO.psm1') -Force              # 2.0: the optional driver LibreHardwareMonitor reads the CPU and motherboard through
Import-Module (Join-Path $Scripts 'CollectorInstall.psm1') -Force    # 2.0: the scan, and the dashboards next to the 1.x ones
Import-Module (Join-Path $Scripts 'AppInstall.psm1') -Force          # 2.0: the app, and the packages that came with this setup folder
Import-Module (Join-Path $Scripts 'AppStartup.psm1') -Force          # 2.0: the app's startup entry and Start menu entry, and starting the tray
Import-Module (Join-Path $Scripts 'SensorChoices.psm1') -Force       # 2.0: what is not collected, and what the dashboard hides
Import-Module (Join-Path $Scripts 'GeneratedFiles.psm1') -Force      # where the generated files are made, and their copies in -OutputDir
Import-Module (Join-Path $Scripts 'PcIdentity.psm1') -Force          # which PC this is: the name its data is stored under
. (Join-Path $Scripts 'Install-Wizard.ps1')

function Read-Answer([string]$Prompt, [switch]$Secure, [string]$Flag) {
    # Prompts only when a person can answer; otherwise fails instead of hanging (scheduled/CI/remote runs).
    if ($NonInteractive -or -not (Test-TuiAvailable)) { Fail 2 "$Prompt is needed but there is no interactive console: pass $Flag." }
    if ($Secure) { Read-Host $Prompt -AsSecureString } else { Read-Host $Prompt }
}
$Plan = [bool]$WhatIfPreference -or $ListPcs; $WhatIfPreference = $false     # -WhatIf: plan only; generation still writes to -OutputDir
# A relative path means PowerShell's current folder. .NET would take the one PowerShell was started in: "cd" does not change it.
foreach ($name in 'OutputDir', 'ProfilePath', 'ExtraProfiles', 'InstallDir', 'DataDir', 'CollectorDir', 'AppDir', 'CaCertificate', 'HWiNFOPath') {
    if (-not $PSBoundParameters.ContainsKey($name)) { continue }
    $full = @(foreach ($p in @($PSBoundParameters[$name] | Where-Object { $_ })) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($p) })
    if ($full.Count) { Set-Variable -Name $name -Value $(if ($name -eq 'ExtraProfiles') { $full } else { $full[0] }) }
}
$LegacyName = 'telegraf'
$ServiceScripts = @('Watch-ConfigChanges.ps1', 'ConfigSnapshot.psm1', 'Sync-EventLog.ps1', 'EventLog.psm1', 'Get-CollectionEvent.ps1', 'Get-DowntimeEvent.ps1')     # run by the service (inputs.exec); live next to telegraf.exe
$script:Actions = New-Object Collections.Generic.List[string]

function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m)   { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }
function Fail([int]$code, [string]$m) { $e = New-Object Exception $m; $e.Data['ExitCode'] = $code; throw $e }
function Planned([string]$m) { $script:Actions.Add($m); if ($Plan) { Info "would: $m" } }

$exitCode = 0
$delivery = 'skipped'
$secretsToScrub = New-Object Collections.Generic.List[string]
$stackTx = @{}       # Install-LocalStack.ps1 fills .Tx: undone if the install fails, completed when it commits
$InstallRoot = $null; $installRootExisted = $null; $dataDirsMade = @(); $collectorStaged = $null; $appStaged = $null; $scanDir = $null; $scan = $null       # 2.0: deleted at the end, whatever happens
$choosePc = $false      # the setup wizard's "Continue another PC's history"
$genDir = $null; $genStaged = $null       # where this run's files are generated; $genStaged: the protected folder of an install, deleted at the end
try {
    # ============================================================== settings / mode
    $modes = @($GenerateOnly, $Validate, $Upgrade, $Repair) | Where-Object { $_ }
    if ($modes.Count -gt 1) { Fail 2 'Use only one of -GenerateOnly, -Validate, -Upgrade, -Repair.' }
    if ($MigrateLegacy -and $KeepLegacy) { Fail 2 'Use either -MigrateLegacy or -KeepLegacy.' }
    if ($PcName -and $ContinuePc) { Fail 2 'Use either -PcName (a name of its own) or -ContinuePc (the history of another PC).' }
    if ($PSBoundParameters.ContainsKey('PcName')) { $why = Get-PcNameProblem $PcName; if ($why) { Fail 2 "-PcName cannot be used: $why" } }
    if ($ContinuePc -and $GenerateOnly) { Fail 2 '-ContinuePc needs a look at the database, which -GenerateOnly does not take: pass -PcName with the name instead.' }
    $ManifestPath = Get-WtfManifestPath -DataRoot (Split-Path -Parent $DataDir)
    # The manifest says what an install replaces and removes, and where. So it must be one only administrators could have
    # written, which is checked before anything in it is used, and it is read once: what was checked is what is used.
    # -GenerateOnly, -Validate and -WhatIf change nothing: there it is a warning.
    $requireTrust = {
        foreach ($r in @($recorded, $keptRecorded) | Where-Object { $_ -and $_.Problem }) {
            if (-not ($GenerateOnly -or $Validate -or $Plan)) { Fail 6 "$($r.Problem). It is not used, and nothing was changed; make it and its folder administrators-only (or move it away) and run the installer again." }
            Write-Warning "$($r.Problem). An install would refuse to use it (exit code 6); this run changes nothing and goes by what it says."
        }
    }
    $notRead = {      # -GenerateOnly and -Validate need no administrator, and nothing of the install
        if (($GenerateOnly -or $Validate) -and $_.Exception.GetBaseException() -is [UnauthorizedAccessException]) { Info "$($_.Exception.Message) This run does not need it." }
        else { Fail 6 "$($_.Exception.Message) Nothing was changed." }
    }
    $manifest = $null; $recorded = $null; $keptRecorded = $null
    try { $recorded = Read-InstallRecord -Path $ManifestPath -Kind manifest -TrustedOnly:(-not ($GenerateOnly -or $Validate -or $Plan)) } catch { . $notRead }
    . $requireTrust
    if ($recorded) { $manifest = $recorded.Record }
    # A Windows Installer package on this PC that is not this copy, or an install newer than this copy: refused before
    # anything is asked or changed. Reading modes go on (-WhatIf says that a real run would stop).
    $package = Get-WtfPackage
    $conflict = Get-InstallConflict -Package $package -InstalledVersion $(if ($manifest) { "$($manifest.version)" })
    if ($conflict -and $Plan) { Write-Warning "An install would stop here (exit code $($conflict.Code)): $($conflict.Message)" }
    elseif ($conflict -and -not $GenerateOnly -and -not $Validate) { Fail $conflict.Code $conflict.Message }
    elseif ($package.Problem) { Write-Warning "Not treated as an installed package: $($package.Problem)." }
    # What an earlier uninstall kept (-KeepLocalStack, -KeepFrameCapture, history, reports): this install takes it over.
    $keptRecord = $null
    if (-not $manifest) {
        $keptFile = Get-KeptRecordPath -DataRoot (Split-Path -Parent $DataDir)
        # Taking it over registers its tasks again and keeps its folders: the same rule.
        try { $keptRecorded = Read-InstallRecord -Path $keptFile -Kind kept -TrustedOnly:(-not ($GenerateOnly -or $Validate -or $Plan)) } catch { . $notRead }
        . $requireTrust
        if ($keptRecorded) { $keptRecord = $keptRecorded.Record }
    }
    # The collector that came with these setup files: used when a sensor source is chosen (or recorded), so the wizard asks for one.
    $collectorFound = if ($CollectorDir) { '' } else { Find-SetupPackage -SetupFolder $PSScriptRoot -Kind collector }
    if ($collectorFound) { $CollectorDir = $collectorFound }
    # ---- setup wizard: on request, or when nothing says what to do and someone is at the console
    if ($ListPcs -and $manifest -and -not ($InfluxUrl -or $Local -or $Upgrade -or $Repair)) { $Upgrade = [switch]$true }
    $nothingChosen = -not ($ListPcs -or $InfluxUrl -or $Local -or $Upgrade -or $Repair -or $Validate)
    if ($ChangeSettings) { $Interactive = [switch]$true }
    if ($Interactive -and $NonInteractive) { Fail 2 'Use either -Interactive or -NonInteractive.' }
    if ($Interactive -and -not (Test-TuiAvailable)) { Fail 2 '-Interactive needs an interactive console; pass the settings as flags instead (see Get-Help .\install.ps1).' }
    if ($Interactive -or ($nothingChosen -and -not $NonInteractive -and (Test-TuiAvailable))) {
        $cur = @{}
        foreach ($k in $MyInvocation.MyCommand.Parameters.Keys) { $cur[$k] = Get-Variable -Name $k -ValueOnly -ErrorAction SilentlyContinue }
        # Frame capture: as recorded (turned off stays off); with nothing recorded, preselected when PresentMon is already on this PC.
        if (-not $PSBoundParameters.ContainsKey('FrameCapture')) {
            $cur.FrameCapture = [switch](Get-FrameCaptureChoice -Settings $(if ($manifest) { $manifest.settings }) -Found (Find-PresentMonConsole -InstallRoot (Split-Path -Parent $InstallDir)))
        }
        if (-not $PSBoundParameters.ContainsKey('PresentMon')) { $cur.GameReadings = Get-GameReadingChoice -Settings $(if ($manifest) { $manifest.settings }) }      # the same option with LibreHardwareMonitor
        $cur.CaseGiven = $PSBoundParameters.ContainsKey('CaseDisplay')      # only then is its default layout a choice
        # The tray: preselected for a new install (an existing one shows what it has).
        if (-not $manifest -and -not $PSBoundParameters.ContainsKey('Tray')) { $cur.Tray = [switch]$true }
        $answers = Invoke-InstallWizard -Current $cur -Manifest $manifest
        if ($null -eq $answers) { Write-Host ''; Write-Host 'Cancelled: nothing was changed.'; exit 0 }
        if ($answers.WhatIfPlan) { $Plan = $true; $answers.Remove('WhatIfPlan') }
        if ($answers.ChoosePc) { $choosePc = $true; $answers.Remove('ChoosePc') }      # which PC is asked once the database can be read
        foreach ($k in @($answers.Keys)) { Set-Variable -Name $k -Value $answers[$k]; $PSBoundParameters[$k] = $answers[$k] }
        $modes = @($GenerateOnly, $Validate, $Upgrade, $Repair) | Where-Object { $_ }
        if ($conflict -and -not ($Plan -or $GenerateOnly -or $Validate)) { Fail $conflict.Code $conflict.Message }     # the wizard can turn -GenerateOnly into an install
        if (-not ($Plan -or $GenerateOnly -or $Validate)) { . $requireTrust }
    }
    if ($Upgrade -or $Repair) {
        if (-not $manifest) {
            Fail 2 "No wintelefluxana installation recorded in $ManifestPath. For a first install (or to move an install made before manifests existed, with -MigrateLegacy) pass -InfluxUrl or -Local."
        }
        # Settings not given on the command line come from the manifest.
        $s = $manifest.settings
        $map = @{ InfluxUrl = 'influxUrl'; Database = 'database'; InfluxVersion = 'influxVersion'; Username = 'username'; Organization = 'organization'
            Interval = 'interval'; HwinfoInterval = 'hwinfoInterval'; BufferLimit = 'bufferLimit'; Services = 'services'; DashboardTitle = 'dashboardTitle'
            GrafanaDatasource = 'grafanaDatasource'; DashboardUid = 'dashboardUid'; ServiceName = 'serviceName'; InstallDir = 'installDir'; DataDir = 'dataDir'
            RetentionDays = 'retentionDays'; OutageMinutes = 'outageMinutes'; CaseDisplay = 'caseDisplay'; FirstDashboard = 'firstDashboard'; TrayUser = 'trayUser'; GrafanaUrl = 'grafanaUrl'; DashboardLink = 'dashboardLink'
            SensorSource = 'sensorSource' }
        foreach ($k in $map.Keys) {
            $v = $s.($map[$k])
            if (-not $PSBoundParameters.ContainsKey($k) -and $null -ne $v -and "$v" -ne '') { Set-Variable -Name $k -Value $v }
        }
        foreach ($k in 'WireView', 'PresentMon', 'DiskBuffer', 'GrafanaLan', 'GrafanaAnonymous', 'NoConfigWatch', 'Tray', 'TrayAllUsers', 'ResumeAfterRestart', 'KeepLocalStack', 'NoKioskLink') {
            $prop = $s.PSObject.Properties[$k.Substring(0, 1).ToLower() + $k.Substring(1)]
            if (-not $PSBoundParameters.ContainsKey($k) -and $prop -and $prop.Value) { Set-Variable -Name $k -Value ([switch]$true) }
        }
        if (-not $PSBoundParameters.ContainsKey('CaCertificate') -and $s.caCertificate -and (Test-Path -LiteralPath $s.caCertificate)) { $CaCertificate = $s.caCertificate }
        if ($manifest.mode -eq 'local' -and -not $PSBoundParameters.ContainsKey('InfluxUrl')) { $Local = [switch]$true; $InfluxUrl = $null }
        if ($Repair -and -not $ProfilePath) {
            $installedProfile = Join-Path $DataDir 'hardware-profile.json'
            if (Test-Path -LiteralPath $installedProfile) { $ProfilePath = $installedProfile }
            # Not one of the other generation (going from 1.x to 2.0 or back, or an unfinished upgrade): then the 1.x
            # profile that upgrade kept, else the hardware is read again.
            if ($ProfilePath -and (Get-ProfileModeProblem -Path $ProfilePath -SensorSource $SensorSource)) {
                $ProfilePath = ''; $kept1x = Join-Path $DataDir 'hardware-profile-1.x.json'
                if (-not $SensorSource -and (Test-Path -LiteralPath $kept1x)) { $ProfilePath = $kept1x }
                Info "The installed hardware profile is not one for this kind of install: $(if ($ProfilePath) { "using $ProfilePath" } else { 'the hardware is read again' })"
            }
        }
        Info "Using the settings recorded in $ManifestPath"
    }
    if ($ListPcs) { $Validate = [switch]$true }      # like it, only the database matters: no packages, no sensors, no HWiNFO
    # No source named: HWiNFO through the 2.0 collector, for a new install and for the first upgrade from 1.x. A repair changes nothing.
    if (-not $PSBoundParameters.ContainsKey('SensorSource') -and -not $SensorSource -and -not ($Repair -or $GenerateOnly -or $Validate)) {
        $SensorSource = Get-DefaultSensorSource -Manifest $manifest -ProfilePath $ProfilePath -HasPackage:([bool]$CollectorDir)
        if ($SensorSource) { Info "Sensors: HWiNFO, through the 2.0 collector (-SensorSource lhm reads them without HWiNFO)$(if ($manifest) { '. The 1.x dashboard and its history stay' })" }
    }
    # A hardware profile is of one generation: 1.x (read from HWiNFO) or 2.0 (the collector's sensor scan).
    if (-not $Validate) {
        if ($ProfilePath) { $why = Get-ProfileModeProblem -Path $ProfilePath -SensorSource $SensorSource; if ($why) { Fail 2 "$why Nothing was changed." } }
        foreach ($x in @($ExtraProfiles | Where-Object { $_ })) { $why = Get-ProfileModeProblem -Path $x -SensorSource $SensorSource -AnySource; if ($why) { Fail 2 "$why Nothing was changed." } }
        if ($GenerateOnly -and $SensorSource -and -not $ProfilePath) {
            Fail 2 ("-GenerateOnly does not run the collector, so with -SensorSource it needs -ProfilePath: a 2.0 hardware profile. An install keeps one " +
                "(hardware-profile.json in its output folder); docs/data-model.md#the-20-hardware-profile says how to make one by hand. Nothing was changed.")
        }
    }
    # The tray is on by default for a new install, for whoever is signed in at the console (or -TrayUser); an upgrade
    # keeps what was chosen. With nobody signed in (a remote or scripted install) it is left out, saying how to add it.
    if (-not $manifest -and -not $PSBoundParameters.ContainsKey('Tray') -and -not $GenerateOnly -and -not $Validate) {
        if ($TrayAllUsers -or $TrayUser -or "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)") { $Tray = [switch]$true }
        else { Info 'Tray icon: not added, nobody is signed in at the console. Add it later: .\install.ps1 -Upgrade -Tray -TrayUser <account> (or -TrayAllUsers)' }
    }
    if ($TrayAllUsers -and $PSBoundParameters.ContainsKey('TrayUser') -and $TrayUser) { Fail 2 'Use either -TrayAllUsers (every account) or -TrayUser (one account).' }
    if ($TrayAllUsers -and $PSBoundParameters.ContainsKey('TrayAllUsers') -and -not $PSBoundParameters.ContainsKey('Tray') -and -not $GenerateOnly -and -not $Validate) { $Tray = [switch]$true }   # the tray for every user is still the tray
    $DataRoot = Split-Path -Parent $DataDir
    $InstallRoot = Split-Path -Parent $InstallDir
    # What the engine writes and deletes.
    $engineDirs = @($InstallDir, $DataRoot) + @('app', 'tray', 'setup', 'presentmon', 'influxdb', 'grafana' | ForEach-Object { Join-Path $InstallRoot $_ })
    if ($GenerateOnly -or $Plan) {
        # Nothing of an install is changed, so the files do not go where one keeps its own, unless -OutputDir names that folder.
        $theirs = @(if ($manifest) { "$($manifest.paths.installRoot)" }) | Where-Object { $_ }
        $preview = Get-PreviewOutput -Default (Get-DefaultOutputDirectory -Package $package -ScriptRoot $PSScriptRoot -DataRoot $DataRoot) -Given $OutputDir `
            -InstallFolder (@($engineDirs) + @($theirs | ForEach-Object { Join-Path $_ 'setup'; Join-Path $_ 'telegraf'; Join-Path $_ 'tray'; Join-Path $_ 'app' })) `
            -OutputFolder (@((Join-Path $DataRoot 'output'), (Join-Path $InstallRoot 'setup\output')) + @($theirs | ForEach-Object { Join-Path $_ 'setup\output' }))
        if ($preview.Problem) { Fail 2 "$($preview.Problem) Nothing was changed." }
        $OutputDir = $preview.Path
        if ($preview.Temporary) { Info "The generated files go to $OutputDir, so that nothing of the install changes (-OutputDir chooses another folder)" }
    }
    if (-not $OutputDir) {
        $OutputDir = Get-DefaultOutputDirectory -Package $package -ScriptRoot $PSScriptRoot -DataRoot $DataRoot
        if ($package.InFolder -and -not $Validate -and -not (Test-WtfElevated)) { Fail 2 "Generated files go to $OutputDir, where only administrators can write: run this elevated, or pass -OutputDir with a folder of yours." }
    }
    # Windows Installer owns the package's folder: nothing the engine writes or deletes may be in it, or around it.
    if ($package.Folder) {
        $clash = @($engineDirs | Where-Object { Test-PathOverlap $_ $package.Folder }) | Select-Object -First 1
        if ($clash) { Fail 2 "The installed package's folder ($($package.Folder)) and $clash overlap: choose another -InstallDir or -DataDir." }
        if (Test-PathWithin -Path ([IO.Path]::GetFullPath($OutputDir)) -Roots @($package.Folder)) { Fail 2 "-OutputDir must not be in the installed package's folder ($($package.Folder))." }
    }
    # A shared Grafana (remote): each PC gets its own dashboard, built from its own hardware, plus the shared All PCs
    # overview. The shared dashboard of earlier versions (one uid for every PC) moves to this PC's own uid, as does a
    # tray link to it. A local install has its own Grafana and one PC: one dashboard, as before.
    $perPc = -not $Local
    # The host tag Telegraf writes: the name the install has until now. The database can say that it becomes another one
    # ('Which PC this is' below), and then everything that is named after the PC is worked out again.
    $pcHere = Get-PcHere -Settings $(if ($manifest) { $manifest.settings })
    $pcFormer = if ($pcHere.name) { $pcHere.name } else { $pcHere.systemName }
    $pcHost = if ($GenerateOnly -and $PcName) { $PcName } else { $pcFormer }
    $given = $PSBoundParameters      # a script block has its own
    $asGiven = @{ Uid = $DashboardUid; Title = $DashboardTitle; Link = $DashboardLink; CaseDisplay = $CaseDisplay }
    $nameDashboards = {
        $DashboardUid = $asGiven.Uid; $DashboardTitle = $asGiven.Title; $DashboardLink = $asGiven.Link; $CaseDisplay = $asGiven.CaseDisplay
        if ($pcHost -cne $pcFormer) {
            # The uids of the former name stay with its dashboards: this PC gets those of its new name, and the tray's link follows.
            if (-not $given.ContainsKey('DashboardUid') -and $DashboardUid -in (Get-PcDashboardUid $pcFormer), (Get-PcDashboardUid $pcFormer -Sensor)) { $DashboardUid = 'wintelefluxana-gaming' }
            foreach ($uidOf in { param($n) Get-PcCanvasUid $n }, { param($n) Get-PcPhoneUid $n }, { param($n) Get-PcCaseDisplayUid $n }, { param($n) Get-PcDashboardUid $n -Sensor }, { param($n) Get-PcDashboardUid $n }) {
                if ($perPc) { $DashboardLink = "$DashboardLink" -replace "/d/$([regex]::Escape((& $uidOf $pcFormer)))(?=[/?#]|$)", "/d/$(& $uidOf $pcHost)" }
            }
        }
        if ($perPc -and -not $given.ContainsKey('DashboardUid') -and $DashboardUid -eq 'wintelefluxana-gaming') { $DashboardUid = Get-PcDashboardUid $pcHost }
        # 2.0: a dashboard of its own, next to this PC's 1.x one, which stays as it is with its history (and back again).
        $dashPlan = Get-CollectorDashboardPlan -SensorSource $SensorSource -Manifest $manifest -PerPc:$perPc -HostName $pcHost -Uid $DashboardUid -UidGiven:$given.ContainsKey('DashboardUid') `
            -Title $DashboardTitle -TitleGiven:$given.ContainsKey('DashboardTitle') -PcUid (Get-PcDashboardUid $pcHost) -SensorPcUid (Get-PcDashboardUid $pcHost -Sensor) -SensorCaseUid (Get-PcCaseDisplayUid $pcHost)
        if ($dashPlan.Problem -and -not $Validate) { Fail 2 "$($dashPlan.Problem) Nothing was changed." }
        $DashboardUid = $dashPlan.Uid; $DashboardTitle = $dashPlan.Title
        $replacedRx = "/d/$([regex]::Escape("$($dashPlan.Replaces)"))(?=[/?#]|$)"
        if ($dashPlan.Replaces -and "$DashboardLink" -match $replacedRx) {
            $DashboardLink = $DashboardLink -replace $replacedRx, "/d/$DashboardUid"
            Info "The tray's Open dashboard now opens $(if ($SensorSource) { 'the 2.0' } else { 'the 1.x' }) dashboard: $(Protect-Url $DashboardLink)"
        }
        $sharedLinkRx = '/d/wintelefluxana-gaming(?=[/?#]|$)'
        if ($perPc -and $DashboardUid -ne 'wintelefluxana-gaming' -and "$DashboardLink" -match $sharedLinkRx) {
            $DashboardLink = $DashboardLink -replace $sharedLinkRx, "/d/$DashboardUid"
            Info "The tray's Open dashboard now opens this PC's own dashboard: $(Protect-Url $DashboardLink)"
        }
        # What opens first. A link to one of this PC's two dashboards follows it; to the canvas overview only once that is in
        # Grafana (a local install puts it there itself, a remote one has to send it: below, after the commit).
        $canvasUid = Get-PcCanvasUid $pcHost; $phoneUid = Get-PcPhoneUid $pcHost
        $caseGiven = $given.ContainsKey('CaseDisplay')
        $choiceArgs = @{ Settings = $(if ($manifest) { $manifest.settings }); FirstDashboard = $FirstDashboard; Local = $Local; Collector2 = [bool]$SensorSource }
        $dashWas = if ($manifest) { Get-DashboardChoice @choiceArgs }      # what the install has until now
        $dashChoice = Get-DashboardChoice @choiceArgs -Given $Dashboards -CaseDisplay $CaseDisplay -CaseGiven:$caseGiven
        if ($dashChoice.Problem) { Fail 2 "$($dashChoice.Problem) Nothing was changed." }
        $CaseDisplay = $dashChoice.Case; $firstKind = $dashChoice.First
        $dashUids = @{ Canvas = $canvasUid; Full = $DashboardUid; Phone = $phoneUid; Case = $dashPlan.CaseUid; AllPCs = 'wintelefluxana-overview2' }
        $linkArgs = @{ MainUid = $DashboardUid; CanvasUid = $canvasUid; PhoneUid = $phoneUid }
        # Without one of those three, an earlier run set the link to this one; else a link to it is the user's own.
        if ($dashWas -and $dashWas.First -in 'Case', 'AllPCs') { $linkArgs.OtherUid = $dashUids[$dashWas.First] }
        if ($perPc -and $firstKind -eq 'Full') { $DashboardLink = Resolve-DashboardLink -Link $DashboardLink @linkArgs -OpenUid $DashboardUid }
    }
    . $nameDashboards
    $dashDropped = @(Get-DroppedDashboard -Was $dashWas -Now $dashChoice -Settings $(if ($manifest) { $manifest.settings }))
    $madeNow = { param([string]$Kind) $dashChoice.Made -contains $Kind }
    $dashFiles = @{ Canvas = 'wintelefluxana-canvas.json'; Full = $dashPlan.File; Phone = 'wintelefluxana-phone.json'; Case = 'wintelefluxana-case.json' }      # in a local Grafana's provisioning folder
    $dashNames = @{ Canvas = 'the Canvas overview'; Full = 'the full dashboard'; Phone = 'the phone overview'; Case = 'the case display'; AllPCs = 'All PCs' }
    $grafanaTokenFile = Join-Path $DataRoot 'grafana-token.json'
    $savedGrafanaToken = $false
    $StatusDir = Join-Path $DataRoot 'status'; $TrayDir = Join-Path $InstallRoot 'tray'; $TrayTask = 'wintelefluxana-tray'
    $wasTray = [bool]($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['tray'] -and $manifest.settings.tray)
    $trayUserSid = $null; $trayUserName = $null
    # Every account: a task for the Users group (Windows starts it in each person's session at their sign-in).
    $usersGroup = $null
    if ($Tray -and $TrayAllUsers -and -not $GenerateOnly) {
        $usersGroup = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545').Translate([Security.Principal.NTAccount]).Value   # BUILTIN\Users, in any language
        $trayUserName = 'every user who signs in'
    }
    elseif ($Tray -and -not $GenerateOnly) {
        # The account the tray starts for: given, recorded, or whoever is signed in at the console
        # (the installer may run elevated as another administrator, so never "the current user").
        $who = if ($TrayUser) { $TrayUser } else { "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)" }
        if (-not $who) { Fail 2 '-Tray starts the tray for one Windows account, and nobody is signed in at the console: pass -TrayUser <account>, or -TrayAllUsers.' }
        try {
            $sid = if ($who -match '^S-1-5-21-[\d-]+$') { New-Object Security.Principal.SecurityIdentifier $who } else { (New-Object Security.Principal.NTAccount $who).Translate([Security.Principal.SecurityIdentifier]) }
            $trayUserSid = $sid.Value; $trayUserName = $sid.Translate([Security.Principal.NTAccount]).Value
        } catch { Fail 2 "-TrayUser '$who' is not an account on this PC." }
        if ($trayUserSid -notmatch '^S-1-5-21-') { Fail 2 "-TrayUser must be a person's account, not '$trayUserName'." }
    }
    # Start with Windows: as asked for, else as recorded (off stays off), else on.
    $startupGiven = $PSBoundParameters.ContainsKey('TrayStartup')
    $startupRecord = if ($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['trayStartup'] -and $manifest.settings.trayStartup -is [bool]) { $manifest.settings.trayStartup } else { $null }
    $startWithWindows = if ($startupGiven) { [bool]$TrayStartup } elseif ($null -ne $startupRecord) { $startupRecord } else { $true }
    if ($startupGiven -and $TrayStartup -and -not $Tray -and -not $GenerateOnly -and -not $Validate) { Write-Warning '-TrayStartup has no effect without the tray (-Tray).' }
    $ManifestPath = Get-WtfManifestPath -DataRoot $DataRoot
    foreach ($r in @($recorded, $keptRecorded) | Where-Object { $_ }) {      # the settings it holds must not lead to another folder than the one it was checked in
        if ((Split-Path -Parent $r.Path) -ine [IO.Path]::GetFullPath($DataRoot).TrimEnd('\')) { Fail 6 "$($r.Path) was used for the settings, but this run would install into $DataRoot. Nothing was changed." }
    }
    $journalPath = Join-Path $DataRoot 'install-transaction.json'
    if (-not $GenerateOnly -and (Test-Path -LiteralPath $journalPath)) {
        # What it says is only shown, and only when nobody but administrators could have written it.
        $j = try { (Read-InstallRecord -Path $journalPath -Kind journal -TrustedOnly).Record } catch { Write-Verbose "The record is not used: $($_.Exception.Message)"; $null }
        Write-Warning ("An earlier install/upgrade did not finish$(if ($j) { " (started $($j.startedUtc), backup: $($j.backup))" }). " +
            "This run replaces it; if it fails too, .\install.ps1 -Repair or .\uninstall.ps1 clean up. Record: $journalPath")
        # The collector folder it may have moved aside is recovered by this run (Repair-CollectorFolder, in the
        # transaction), but only where this run installs: one left under another -InstallDir is reported, not touched.
        $jPrev = if ($j -and $j.PSObject.Properties['collectorPrevious'] -and "$($j.collectorPrevious)") { "$($j.collectorPrevious)" } else { $null }
        if ($jPrev -and (Test-Path -LiteralPath $jPrev) -and [IO.Path]::GetFullPath($jPrev) -ine (Get-CollectorFolderPath -InstallDir $InstallDir).Previous) {
            Write-Warning "That install moved the previous collector to $jPrev, which this run (-InstallDir $InstallDir) does not recover: run the installer with that install's -InstallDir to put it back."
        }
    }
    if ($InfluxUrl) { $InfluxUrl = Protect-Url $InfluxUrl }
    if ($CaCertificate -and -not (Test-Path -LiteralPath $CaCertificate)) { Fail 2 "CA certificate not found: $CaCertificate" }
    if ($Local -and $GenerateOnly) { Fail 2 '-Local installs InfluxDB and Grafana, so it cannot be combined with -GenerateOnly.' }
    if ($Local -and $InfluxUrl) { Fail 2 'Use either -InfluxUrl (your own InfluxDB) or -Local (install one on this PC), not both.' }
    if (-not $Local -and -not $InfluxUrl) { Fail 2 'Pass -InfluxUrl http://<your-influxdb>:8086 (recommended), or -Local to install InfluxDB and Grafana on this PC.' }
    if ($Local -and -not ($Plan -or $Validate -or $GrafanaAnonymous -or $GrafanaAdminPassword) -and -not (Test-Path -LiteralPath (Join-Path $DataRoot 'grafana\data\grafana.db'))) {
        # Asked for here, not when Grafana is set up: an unattended install would wait there for ever.
        $GrafanaAdminPassword = Read-Answer 'Choose a password for signing in to Grafana (the user name is "admin")' -Secure -Flag '-GrafanaAdminPassword, or -GrafanaAnonymous to open the dashboards without signing in'
    }
    if (-not (Test-SafeRemovalPath -Path $InstallDir) -or -not (Test-SafeRemovalPath -Path $DataDir)) {
        Fail 2 "-InstallDir and -DataDir must be dedicated folders at least two levels deep, not reached through a junction or link (got '$InstallDir', '$DataDir')."
    }
    # Uninstall and rollback delete these folders: never adopt one that already holds someone else's files.
    if (-not $GenerateOnly) {
        foreach ($kind in 'InstallDir', 'DataDir') {
            $dir = Get-Variable -Name $kind -ValueOnly
            $key = $kind.Substring(0, 1).ToLower() + $kind.Substring(1)              # installDir / dataDir
            $was = if ($manifest -and $manifest.paths -and $manifest.paths.PSObject.Properties[$key]) { "$($manifest.paths.PSObject.Properties[$key].Value)" } else { '' }
            $sameFolder = $was -and ([IO.Path]::GetFullPath($was).TrimEnd('\') -ieq [IO.Path]::GetFullPath($dir).TrimEnd('\'))
            $foreign = @(Get-UnownedEntry -Path $dir -Kind $kind)
            if (-not $sameFolder -and $foreign.Count) {
                Fail 2 "-$kind '$dir' already contains files wintelefluxana did not create ($(($foreign | Select-Object -First 3) -join ', ')). Nothing was changed. Choose a new or empty folder."
            }
        }
    }
    if (-not $TelegrafVersion) { $TelegrafVersion = (Get-WtfDependency 'telegraf').version }

    # ============================================================== preflight
    Step "Preflight (wintelefluxana $(Get-WtfVersion))"
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $installing = -not ($GenerateOnly -or $Validate -or $Plan)
    if ($installing -and -not $isAdmin) { Fail 2 'Run this from an elevated PowerShell (Run as Administrator), or use -GenerateOnly / -Validate / -WhatIf.' }
    # Before anything is created, staged or run there: a folder above them that others could replace would take them along.
    if ($installing) { foreach ($dir in $InstallDir, (Split-Path -Parent $DataDir)) { $why = Get-AncestorTrustProblem -Path $dir; if ($why) { Fail 4 "$why, so the programs and settings a SYSTEM service uses in $dir could be replaced. Nothing was changed. Restrict that folder's permissions, or choose -InstallDir and -DataDir under C:\Program Files and C:\ProgramData." } } }
    # Anyone may create folders in C:\ProgramData: the data folder is made here, or made ours, or refused, before anything
    # in it is read (choices, stored credentials) or a local InfluxDB and Grafana are installed into it. A missing one is
    # created now, not later: until then someone else could make it.
    if ($installing) {
        $dataDirsMade = @($DataDir, $DataRoot | Where-Object { -not (Test-Path -LiteralPath $_) })       # deleted again at the end if they stay empty
        # The local InfluxDB's and Grafana's data as it was found: new permissions on the data root also change what is below
        # it, and would hide that others could have changed it (from a later -Local install too).
        if (@('influxdb', 'grafana' | Where-Object { Test-Path -LiteralPath (Join-Path $DataRoot $_) }).Count -and ($Local -or -not (Test-AdminOnlyAcl -Path $DataRoot))) {
            $why = Get-StackDataProblem -DataRoot $DataRoot
            if ($why) { Fail 4 "Nothing was changed. $why" }
        }
        foreach ($dir in $DataRoot, $DataDir) {
            $why = Initialize-ProtectedDataDirectory -Path $dir -Recorded:([bool]$manifest) -Recurse:($dir -ieq $DataDir)
            if ($why) { Fail 4 "Cannot use ${dir}: $why" }
        }
    }
    # 2.0: what is not collected and what the dashboard hides (docs/sensor-choices.md). A list that is not given stays as
    # installed. A file that cannot be read stops the install: going on would turn on what someone turned off.
    $choiceLists = [ordered]@{ ExcludeSensor = 'NotCollected'; HideSensor = 'HiddenSensors'; HidePanel = 'HiddenPanels' }
    $choicesGiven = @($choiceLists.Keys | Where-Object { $PSBoundParameters.ContainsKey($_) })
    if ($choicesGiven.Count -and -not $SensorSource) { Fail 2 "-$($choicesGiven -join ', -') needs the 2.0 collector (-SensorSource hwinfo or lhm). Nothing was changed." }
    $choices = $null; $installedChoices = Join-Path $DataDir 'sensor-choices.json'; $installedCatalog = Join-Path $DataDir 'dashboard-catalog.json'
    if ($SensorSource -and -not $Validate) {
        $lists = @{}
        # -GenerateOnly uses nothing of an install: only what is given.
        if ($choicesGiven.Count -lt $choiceLists.Count -and -not $GenerateOnly) {
            $was = try { Read-SensorChoice -Path $installedChoices } catch {
                if ($installing -or $isAdmin) { Fail 2 "$("$($_.Exception.Message)".TrimEnd('.')). Nothing was changed. Put the file right, or delete it: then everything is collected and shown." }
                Write-Warning "$("$($_.Exception.Message)".TrimEnd('.')). What is planned here takes everything as turned on."
                New-SensorChoice
            }
            foreach ($k in $choiceLists.Keys) { $lists[$choiceLists[$k]] = $was.($choiceLists[$k]) }
        }
        # An empty text counts as nothing: 'powershell -File' cannot pass an empty list.
        foreach ($k in $choicesGiven) { $lists[$choiceLists[$k]] = [string[]]@((Get-Variable -Name $k -ValueOnly) | Where-Object { $_ }) }
        try { $choices = New-SensorChoice @lists } catch { Fail 2 "$($_.Exception.Message) Nothing was changed." }
    }
    # 2.0: the collector (-SensorSource), resolved and checked here, before anything is touched.
    # The SYSTEM service runs it, so a package must be intact (its manifest, every file's size and SHA-256,
    # nothing else, no links) AND come from a trusted source: its manifest's SHA-256 pinned in dependencies.json,
    # a signed build, or -AllowUntrustedCollector (Confirm-CollectorPackage). This check of the user's folder
    # only fails early; the package is copied into an admin-only staging folder and checked again there, and
    # that staged copy is what is installed. An upgrade without -CollectorDir keeps the installed collector:
    # checked again, and it must be the one the install manifest records.
    $collectorSource = $null; $collectorInfo = $null; $collectorCheck = $null; $collectorRecovery = $null
    $collectorRecord = if ($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['collector'] -and $manifest.settings.collector -and $manifest.settings.collector -isnot [string]) { $manifest.settings.collector } else { $null }
    $collectorRecordedSha = if ($collectorRecord -and $collectorRecord.PSObject.Properties['manifestSha256']) { "$($collectorRecord.manifestSha256)" } else { '' }
    if ($AllowUntrustedCollector -and -not $SensorSource) { Fail 2 '-AllowUntrustedCollector applies only to the 2.0 collector (-SensorSource lhm|hwinfo). Nothing was changed.' }
    if (-not ($GenerateOnly -or $Validate)) {
        # A killed earlier run may have left the previous collector moved aside: what is done about it is decided
        # now (read-only) and done in the transaction, before anything else there. It never deletes the only copy.
        $collectorRecovery = Get-CollectorRecovery -InstallDir $InstallDir -RecordedSha256 $collectorRecordedSha
        if ($collectorRecovery.Action -eq 'refuse') {
            if ($SensorSource) { Fail 2 "$($collectorRecovery.Message) Nothing was changed." }
            Write-Warning $collectorRecovery.Message
        } elseif ($collectorRecovery.Action -ne 'none') { Info "An unfinished install left the collector moved aside; this run will have $($collectorRecovery.Message)" }
    }
    if ($SensorSource -and -not ($GenerateOnly -or $Validate)) {
        $collectorFolders = Get-CollectorFolderPath -InstallDir $InstallDir
        # The setup folder's own package, already installed and intact: nothing to replace, and its trust was decided then.
        if ($collectorFound -and (Test-SamePackageInstalled -Package $collectorFound -InstallDir $InstallDir -Recorded $collectorRecord -Kind collector)) { $CollectorDir = '' }
        if ($CollectorDir) {
            $CollectorDir = [IO.Path]::GetFullPath($CollectorDir)
            $collectorCheck = Confirm-CollectorPackage -Path $CollectorDir -AllowUntrusted:$AllowUntrustedCollector -Recorded $(if ($collectorFound) { $collectorRecord })
            if ($collectorCheck.Problem) { Fail 2 "The collector package in '$CollectorDir' was not accepted: $("$($collectorCheck.Problem)".TrimEnd('.')). Nothing was changed." }
            $collectorSource = $CollectorDir
        } else {
            # What will be in place once an unfinished install's leftovers are recovered.
            $kept = if ($collectorRecovery -and $collectorRecovery.Action -eq 'restore-previous') { $collectorFolders.Previous } else { $collectorFolders.Directory }
            if (-not (Test-Path -LiteralPath (Join-Path $kept 'Wtf.Collector.exe') -PathType Leaf)) {
                Fail 2 "-SensorSource $SensorSource needs -CollectorDir: the folder from the wtf-collector-*.zip (its contents, with collector-manifest.json). Nothing was changed."
            }
            $collectorCheck = Confirm-CollectorPackage -Path $kept -AllowUntrusted:$AllowUntrustedCollector -Recorded $collectorRecord
            if ($collectorCheck.Problem) { Fail 2 "The collector already installed in $kept was not accepted: $("$($collectorCheck.Problem)".TrimEnd('.')). Nothing was changed. Pass -CollectorDir with a wtf-collector package." }
        }
        $collectorInfo = $collectorCheck.Manifest
        if ($collectorCheck.Trust -eq 'untrusted') {
            Write-Warning ("The collector $(if ($collectorSource) { "package in $collectorSource" } else { "installed in $($collectorFolders.Directory)" }) is a development build: neither pinned in dependencies.json nor signed. " +
                "It $(if ($collectorSource) { 'is installed only because -AllowUntrustedCollector was given' } else { 'was installed with -AllowUntrustedCollector' }), and the SYSTEM service will run it: use it only if you built it yourself or trust where it came from.")
        }
    }
    # 2.0: the app, under the collector's rules. A tray that runs from it is ended when it is replaced; a setup window is not.
    $appPlan = $null
    if (-not ($GenerateOnly -or $Validate)) {
        $appPlan = Get-AppPlan -SetupFolder $PSScriptRoot -InstallRoot $InstallRoot -AppDir $AppDir -AllowUntrusted:$AllowUntrustedApp -Manifest $manifest
        if ($appPlan.Problem) { Fail 2 "$("$($appPlan.Problem)".TrimEnd('.')). Nothing was changed." }
        foreach ($w in $appPlan.Warnings) { Write-Warning $w }
        if ($appPlan.Recovery.Action -in 'drop-previous', 'restore-previous') { Info "An unfinished install left the app moved aside; this run will have $($appPlan.Recovery.Message)" }
        # A kept app from before the startup entry knows neither "tray --startup" nor "open", and its tray would never start. Every
        # install of an app that does has recorded how the tray starts (nothing, without a tray).
        if ($appPlan.Action -eq 'keep' -and -not ($manifest.settings -and $manifest.settings.PSObject.Properties['trayStartup'])) { Fail 2 "The installed app is older than this installer: it cannot be started from the PC's startup items. Pass -AppDir with the app package of this release. Nothing was changed." }
        # How the app starts: a startup entry and a Start menu entry with our name are ours only when they start this install's program.
        if ($Tray -and $startupGiven -and -not $TrayStartup -and $appPlan.Action -eq 'none') { Fail 2 '-TrayStartup:$false needs the app (-AppDir, or a setup folder that has app\): without it the tray can only be started by its scheduled task. Nothing was changed.' }
        $ownPrograms = @($appPlan.Executable) + @(if ($manifest -and $manifest.paths -and $manifest.paths.PSObject.Properties['appDir'] -and "$($manifest.paths.appDir)") { Join-Path "$($manifest.paths.appDir)" 'wintelefluxana.exe' })
        $recordedUser = if ($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['trayUser']) { "$($manifest.settings.trayUser)" }
        $startupUsers = @(@(if ($trayUserSid) { $trayUserSid } elseif ($usersGroup) { Get-DesktopUser | ForEach-Object Sid }; $recordedUser) | Where-Object { $_ } | Select-Object -Unique)      # whose own "Disabled" counts
        $startupWas = Get-StartupState -UserSid $startupUsers
        $startupOurs = Test-OwnExecutable -Path $startupWas.Executable -Own $ownPrograms
        # An earlier version's task that someone turned off in Task Scheduler: they did not want it to start.
        if ($Tray -and -not $startupGiven -and $null -eq $startupRecord -and $TrayTask -in @(if ($manifest) { $manifest.scheduledTasks }) -and "$((Get-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue).State)" -eq 'Disabled') {
            $startWithWindows = $false; Info "The tray's scheduled task is turned off, so the tray will not start with Windows (-TrayStartup turns it on)"
        }
        $wantStartup = [bool]($Tray -and $startWithWindows -and $appPlan.Action -ne 'none')
        if ($startupWas.Command -and -not $startupOurs) {
            $what = "The startup entry 'wintelefluxana' of this PC starts $($startupWas.Command), not this install's program"
            if ($wantStartup) { Fail 6 "$what. Nothing was changed. Remove it (HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Run), or install with -TrayStartup:`$false." }
            Write-Warning "$what. It is left alone."
        }
        $menuPath = Get-StartMenuPath; $menuWas = Get-StartMenuEntry -Path $menuPath
        $menuOurs = $menuWas -and (Test-OwnExecutable -Path $menuWas.Target -Own $ownPrograms)
        if ($menuWas -and -not $menuOurs) { Write-Warning "$menuPath starts $(if ($menuWas.Target) { $menuWas.Target } else { 'something that cannot be read' }), not this install's program: it is left alone, and the app gets no entry in the Start menu." }
        $wantMenu = $menuPath -and $appPlan.Action -ne 'none' -and (-not $menuWas -or $menuOurs)
        $why = if ($installing) { Get-OpenSetupProblem -Folder @(Get-AppReplacedFolder -Plan $appPlan -SetupFolder $PSScriptRoot -InstallRoot $InstallRoot -RefreshesSetup:($Tray -or $appPlan.Action -ne 'none' -or $package.IsPackage)) }
        if ($why) { Fail 2 "$why Nothing was changed." }
    }
    # ---- 2.0: the package is copied and checked again before anything on this PC is changed, and only that copy runs
    # the scan below. (-WhatIf, -GenerateOnly and -Validate neither copy nor run a collector.)
    if ($SensorSource -and $installing) {
        $installRootExisted = Test-Path -LiteralPath $InstallRoot      # before the staging folders may create it
        $installedProfile = Join-Path $DataDir 'hardware-profile.json'       # kept as history when it is a 1.x one (below)
        $keep1x = $dashPlan.From1x -and (Test-Path -LiteralPath $installedProfile) -and (Get-ProfileModeProblem -Path $installedProfile -SensorSource $SensorSource)
        $leftovers = @(Remove-CollectorStagingLeftover -InstallRoot $InstallRoot)
        foreach ($left in $leftovers) { Info "Deleted $left (left by an unfinished install)" }
        # What a refusal below says was changed: only these deleted leftovers, if any.
        $nothingChanged = if ($leftovers.Count) { "Nothing else was changed (only $($leftovers.Count) collector staging folder(s) left by an unfinished install were deleted)." } else { 'Nothing was changed.' }
        if ($collectorSource) {
            # The package is copied (its manifest's file list, one file at a time) into a new admin-only folder in the
            # install root, and checked there again: integrity and trust of exactly the bytes that are moved into place.
            $collectorStaged = New-CollectorStagingDirectory -InstallRoot $InstallRoot
            try { $null = Copy-CollectorPackage -Source $collectorSource -Destination $collectorStaged }
            catch { Fail 2 (Get-CollectorStagingFailureMessage -Source $collectorSource -ErrorRecord $_ -LeftoversRemoved $leftovers.Count) }
            $why = Protect-ServiceTree -Path $collectorStaged
            if ($why) { Fail 4 "$collectorStaged cannot be made administrators-only ($why); the SYSTEM service would run programs from it." }
            $staged = Confirm-CollectorPackage -Path $collectorStaged -AllowUntrusted:$AllowUntrustedCollector -Recorded $(if ($collectorFound) { $collectorRecord })
            if ($staged.Problem) { Fail 2 "The staged copy of the collector package from '$collectorSource' was not accepted: $("$($staged.Problem)".TrimEnd('.')). $nothingChanged" }
            if ($staged.ManifestSha256 -ne $collectorCheck.ManifestSha256) { Fail 2 "The collector package in '$collectorSource' changed while it was copied. $nothingChanged Run the installer again." }
            $collectorCheck = $staged; $collectorInfo = $staged.Manifest
            Ok "Collector $($collectorInfo.version)+$($collectorInfo.commit) staged and checked: every file's SHA-256; $($staged.Trust) ($($staged.Detail))"
        }
    }
    if ($installing -and $appPlan.Action -eq 'install') {
        # As the collector above: copied into an administrators-only folder, checked again there, and that copy is installed.
        if ($null -eq $installRootExisted) { $installRootExisted = Test-Path -LiteralPath $InstallRoot }
        $leftovers = @(Remove-CollectorStagingLeftover -InstallRoot $InstallRoot -Kind app)
        foreach ($left in $leftovers) { Info "Deleted $left (left by an unfinished install)" }
        $appStaged = New-CollectorStagingDirectory -InstallRoot $InstallRoot -Kind app
        try { $null = Copy-CollectorPackage -Source $appPlan.Source -Destination $appStaged -Kind app }
        catch { Fail 2 (Get-CollectorStagingFailureMessage -Source $appPlan.Source -ErrorRecord $_ -LeftoversRemoved $leftovers.Count -Kind app) }
        # Users start it, only administrators may change it: the permissions it keeps when it is moved into place.
        $why = New-PublicReadDirectory -Path $appStaged
        if ($why) { Fail 4 "$appStaged cannot be protected: $why." }
        $staged = Confirm-CollectorPackage -Path $appStaged -AllowUntrusted:$AllowUntrustedApp -Recorded $(if (-not $AppDir) { $appPlan.Recorded }) -Kind app
        if ($staged.Problem) { Fail 2 "The staged copy of the app package from '$($appPlan.Source)' was not accepted: $("$($staged.Problem)".TrimEnd('.')). Nothing else was changed." }
        if ($staged.ManifestSha256 -ne $appPlan.Check.ManifestSha256) { Fail 2 "The app package in '$($appPlan.Source)' changed while it was copied. Nothing else was changed. Run the installer again." }
        $appPlan.Check = $staged
        Ok "App $($staged.Manifest.version)+$($staged.Manifest.commit) staged and checked: every file's SHA-256; $($staged.Trust) ($($staged.Detail))"
    }
    if ($SensorSource -and -not $Validate) { foreach ($line in Get-SensorSourceNote -Source $SensorSource) { Info $line } }      # HWiNFO is the default; LibreHardwareMonitor alone can show fewer sensors
    # ---- ownership: the target service, and the pre-manifest "telegraf" service
    $current = Get-ServiceInfo $ServiceName
    if ($current -and $installing -and -not (Test-RestorableServiceAccount $current.Account)) {
        Fail 6 "Service '$ServiceName' runs as '$($current.Account)'. The installer runs it as LocalSystem and could not put a custom account (and its password) back on rollback. Nothing was changed: set the service back to LocalSystem, or remove it, first."
    }
    $ownedServices = @(if ($manifest) { @($manifest.services) | ForEach-Object { $_.name } })
    if ($current -and $ServiceName -notin $ownedServices) {
        $cfg = Get-ServiceConfigPath $current.PathName
        if (Test-WintelefluxanaConfig $cfg) { Info "Service '$ServiceName' runs a wintelefluxana config; treating it as this project's." }
        elseif (-not $Force -and $installing) { Fail 6 "A service named '$ServiceName' already exists and is not recorded as wintelefluxana's ($($current.PathName)). Nothing was changed. Use -ServiceName to pick another name, or -Force if it really is yours." }
    }
    $legacy = $null; $legacyConf = $null
    if ($ServiceName -ne $LegacyName) {
        $l = Get-ServiceInfo $LegacyName
        if ($l) {
            $lc = Get-ServiceConfigPath $l.PathName
            if (-not (Test-WintelefluxanaConfig $lc)) {
                if ($MigrateLegacy -and $Force) {
                    Write-Warning "Replacing the 'telegraf' service although its config ($lc) was not generated by wintelefluxana (-MigrateLegacy -Force). Its config is backed up; its folder is only deleted if it holds nothing but Telegraf files."
                    $legacy = $l; $legacyConf = $lc
                } elseif ($MigrateLegacy) {
                    Fail 6 ("The existing 'telegraf' service was not set up by wintelefluxana's generator ($($l.PathName)). If it is your own earlier setup and you want " +
                        "it replaced, re-run with -MigrateLegacy -Force (it is backed up and restored if the install fails). Nothing was changed.")
                } else { Info "A separate Telegraf service ('telegraf') exists and is not managed by wintelefluxana: it is left untouched." }
            } elseif ($MigrateLegacy) { $legacy = $l; $legacyConf = $lc; Info "Will replace the previous wintelefluxana install (service 'telegraf', $lc)" }
            elseif ($KeepLegacy) { Write-Warning "Leaving the old 'telegraf' service running: this PC will report its data twice." }
            elseif ($installing) {
                Fail 6 ("Found the previous wintelefluxana install (service 'telegraf', $lc). Re-run with -MigrateLegacy to replace it with " +
                    "'$ServiceName' (its credentials are re-used, and it is restored if the new install fails), or -KeepLegacy to leave it running. Nothing was changed.")
            } else { Info "Note: the previous wintelefluxana install (service 'telegraf') is still present; install with -MigrateLegacy to replace it." }
        }
    }

    # Moving a -Local install to a remote InfluxDB: the local InfluxDB and Grafana are no longer used.
    # Removed by default once the new install has committed (their data folder is kept, as uninstall
    # does); kept on request. Either way they stay in the manifest until they are gone, so uninstall
    # still finds them.
    $oldStack = $null
    $mp = if ($manifest) { $manifest.paths }
    $hasStack = $manifest -and ($manifest.mode -eq 'local' -or ($mp -and $mp.PSObject.Properties['localInfluxDb'] -and $mp.localInfluxDb))
    if ($hasStack -and -not $Local -and -not $GenerateOnly -and -not $Validate) {
        $oldStack = [ordered]@{
            Tasks = @(@($manifest.scheduledTasks) | Where-Object { $_ -and $_ -ne $TrayTask })
            Rules = @(@($manifest.firewallRules) | Where-Object { $_ })
            InfluxHome = $(if ($mp.PSObject.Properties['localInfluxDb']) { $mp.localInfluxDb }); GrafanaHome = $(if ($mp.PSObject.Properties['localGrafana']) { $mp.localGrafana })
            DataRoot = $(if ($mp.PSObject.Properties['localData']) { $mp.localData })
            Remove = $true
        }
        if ($PSBoundParameters.ContainsKey('KeepLocalStack')) { $oldStack.Remove = -not $KeepLocalStack }
        elseif ($manifest.mode -ne 'local') { $oldStack.Remove = -not $KeepLocalStack }   # kept by an earlier upgrade: stays kept unless -KeepLocalStack:$false
        elseif ($Interactive -and -not $Plan) {
            $ans = Read-TuiConfirm -Prompt 'This install moves from the InfluxDB and Grafana on this PC to your server. Remove the local InfluxDB and Grafana? (their collected data is kept on disk)' -Default $true
            if ($null -eq $ans) { Write-Host ''; Write-Host 'Cancelled: nothing was changed.'; exit 0 }
            $oldStack.Remove = [bool]$ans
        }
        if ($oldStack.Remove) { Planned "remove the local InfluxDB and Grafana no longer used (scheduled tasks, firewall rule, program folders); keep their data in $($oldStack.DataRoot)" }
        else { Planned 'keep the local InfluxDB and Grafana running (-KeepLocalStack); uninstall still removes them' }
    }
    # The local InfluxDB and Grafana an earlier uninstall kept: a -Local install takes them over (Install-LocalStack
    # upgrades them in place, with their data); any other install records them again, still kept unless
    # -KeepLocalStack:$false, so uninstall can remove them.
    $keptStack = if ($keptRecord) { Get-KeptStack $keptRecord } else { $null }
    if ($keptStack -and -not $Local -and -not $GenerateOnly -and -not $Validate) {
        $oldStack = $keptStack
        if ($PSBoundParameters.ContainsKey('KeepLocalStack')) { $oldStack.Remove = -not $KeepLocalStack }
        if ($oldStack.Remove) { Planned "remove the local InfluxDB and Grafana an earlier uninstall kept; keep their data in $($oldStack.DataRoot)" }
        else { Planned 'keep the local InfluxDB and Grafana an earlier uninstall kept (running); uninstall can still remove them' }
    }
    # ============================================================== the database: a login, and which PC this is
    # Before anything is installed, so a stop leaves this PC as it was: HWiNFO or a driver may be added below. Only with -Local it
    # comes after the local stack, which has to run first.
    $pawnOffer = $null; $hwinfoSetup = $null
    $whatChanged = {
        $made = @(if ($hwinfoSetup -and @($hwinfoSetup.Changes).Count) { 'the HWiNFO changes listed above' }; if ($pawnOffer -and $pawnOffer.Installed) { 'the PawnIO driver, which is installed now' })
        if ($made.Count) { "Apart from $($made -join ' and '), nothing was changed." } elseif ($installing -and $nothingChanged) { $nothingChanged } else { 'Nothing was changed.' }
    }
    $useDatabase = {
        if (Test-InsecureTransport $InfluxUrl) {
            Write-Warning "$InfluxUrl is plain HTTP: InfluxDB credentials and metrics cross your network unencrypted. Use https:// if your InfluxDB supports it (see docs/security.md)."
        }

        # ============================================================== InfluxDB version + credentials
        Step "Checking InfluxDB at $InfluxUrl"
        $ver = $null
        if ($InfluxVersion -eq 'auto' -or -not $GenerateOnly) {
            try { $ver = Get-InfluxVersion -Url $InfluxUrl }
            catch {
                if ($GenerateOnly) { Fail 2 "Could not reach $InfluxUrl to detect its version ($($_.Exception.Message)). Pass -InfluxVersion 1, 2 or 3 to generate offline." }
                if (-not ($Plan -and $Local)) { Fail 3 $_.Exception.Message }
                Info 'Not there yet: a real run installs it first'
            }
            if ($ver) { Ok "InfluxDB is reachable$(if ($ver.Major) { " (version $($ver.Version))" })" }
        } else { Info "Offline: using InfluxDB $InfluxVersion.x as given" }
        $major = if ($InfluxVersion -ne 'auto') { [int]$InfluxVersion } else { $ver.Major }
        if (-not $major) { Fail 2 "Could not detect the InfluxDB version at $InfluxUrl ($($ver.Product)). Re-run with -InfluxVersion 1, 2 or 3." }

        $plainPw = ''; $plainToken = ''; $canRead = $false
        if (-not $GenerateOnly) {
            # Re-use the secret of the installed (or legacy) config when none is given (upgrade/repair/migration): only for the
            # server and account it was given for. For another one it is asked for, or a run without a console stops here.
            $existingConf = @((Join-Path $DataDir 'telegraf.conf'), $legacyConf) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
            $existing = $null; $notSent = ''; $orReuse = ''
            if ($existingConf -and $isAdmin -and -not $Local -and -not $(if ($major -eq 1) { $Password } else { $Token })) {
                try { $existing = Get-TelegrafSecret -ConfigPath $existingConf -AllowEmpty } catch { Write-Verbose "Could not read the existing credentials from ${existingConf}: $_" }
            }
            if ($existing) {
                $userGiven = $given.ContainsKey('Username')
                $check = @{ Stored = $existing; Url = $InfluxUrl; Major = $major; Username = $(if ($userGiven) { $Username }); Organization = $Organization }
                $notSent = Get-InfluxCredentialProblem @check
                if ($notSent -and -not (Get-InfluxCredentialProblem @check -AnyServer)) {
                    if ($ReuseInfluxCredential) { Write-Warning "-ReuseInfluxCredential: $InfluxUrl gets the InfluxDB $($existing.Kind) of the installed config, which was given for another server or account."; $notSent = '' }
                    else { $orReuse = ', or -ReuseInfluxCredential to use the installed one all the same' }
                }
                if (-not $notSent) {      # the account goes with it: a record without one leaves the default user name here
                    if ($major -eq 1 -and -not $userGiven -and $null -ne $existing.Username) { $Username = $existing.Username }
                    if ($major -eq 2 -and -not $Organization) { $Organization = $existing.Organization }
                } else { if ($existing.Value) { $notSent += ' ' } else { $notSent = $orReuse = '' }; $existing = $null }
            }
            if ($major -eq 1) {
                if ($Password) { $plainPw = ConvertFrom-SecureStringPlain $Password }
                elseif ($existing -and $existing.Kind -eq 'password') { $plainPw = $existing.Value; Info $(if ($plainPw) { "Re-using the InfluxDB password from $existingConf" } else { "No InfluxDB password, as in $existingConf" }) }
                elseif ($Username) { $plainPw = ConvertFrom-SecureStringPlain (Read-Answer "${notSent}InfluxDB 1.x password for user '$Username'" -Secure -Flag "-Password$orReuse") }
            } else {
                if ($Token) { $plainToken = ConvertFrom-SecureStringPlain $Token }
                elseif ($existing -and $existing.Kind -eq 'token') { $plainToken = $existing.Value; Info "Re-using the InfluxDB token from $existingConf" }
                else { $plainToken = ConvertFrom-SecureStringPlain (Read-Answer "${notSent}InfluxDB $major.x API token (needs write access to '$Database')" -Secure -Flag "-Token$orReuse") }
                if ($major -eq 2 -and -not $Organization) { $Organization = Read-Answer 'InfluxDB 2.x organization name' -Flag '-Organization' }
            }
            foreach ($x in $plainPw, $plainToken) { if ($x) { $secretsToScrub.Add($x) } }
            $influxHeaders = New-InfluxHeaders -Major $major -Username $Username -Password $plainPw -Token $plainToken
            $readHeaders = $influxHeaders
            if ($ReadToken) { $readHeaders = New-InfluxHeaders -Major ([math]::Max($major, 2)) -Token (ConvertFrom-SecureStringPlain $ReadToken) }
            elseif ($ReadUsername) { $readHeaders = New-InfluxHeaders -Major 1 -Username $ReadUsername -Password (ConvertFrom-SecureStringPlain $ReadPassword) }
            if ($major -eq 3 -and $ver -and $ver.Version -eq '3.x') {
                try { $v3 = Get-InfluxVersion -Url $InfluxUrl -Headers $influxHeaders; if ($v3.Major -eq 3) { Info "Version $($v3.Version) ($($v3.Product))" } } catch { Write-Verbose "InfluxDB 3 version query failed: $_" }
            }
            Info "Using the InfluxDB $major.x API"
        }

        # ============================================================== connectivity (not in -GenerateOnly / -WhatIf)
        if (-not $GenerateOnly -and -not $Plan) {
            Step 'Test write to InfluxDB'
            $who = if ($major -eq 1) { "User '$Username'" } else { 'The token' }
            $store = if ($major -eq 2) { "bucket '$Database' (organization '$Organization')" } else { "database '$Database'" }
            if ($major -eq 3) {
                # InfluxDB 3 silently creates a missing database on write, so check the name first.
                $names = @()
                try {
                    $dbs = Invoke-InfluxRequest -Rest @{ Uri = $InfluxUrl + '/api/v3/configure/database?format=json'; Headers = $influxHeaders; TimeoutSec = 15 }
                    $names = @($dbs | ForEach-Object { $_.'iox::database' } | Where-Object { $_ -and $_ -ne '_internal' })
                } catch { Write-Verbose "Could not list InfluxDB 3 databases (the token may not allow it): $_" }
                if ($names.Count -and $names -notcontains $Database) {
                    Fail 3 "Database '$Database' does not exist on this InfluxDB 3 server (found: $($names -join ', ')). Create it with setup-influxdb.ps1, or pass -Database with the right name."
                }
            }
            try {
                Invoke-InfluxWrite -Url $InfluxUrl -Major $major -Database $Database -Organization $Organization -Headers $influxHeaders `
                    -Lines "wintelefluxana_install,host=$pcHost ok=1i"
                Ok "$who can write to $store"
            } catch {
                $e = Get-HttpErrorText $_
                switch ($e.Code) {
                    401 { Fail 3 "InfluxDB rejected the $(if ($major -eq 1) { "credentials for '$Username'" } else { 'token' }) (401): $($e.Message)" }
                    403 { Fail 3 "$who has no write permission on $store (403): $($e.Message)" }
                    404 { Fail 3 "Not found (404): $($e.Message). Create the $(if ($major -eq 2) { 'bucket' } else { 'database' }) with setup-influxdb.ps1, or check -Database$(if ($major -eq 2) { ' / -Organization' })." }
                    default { Fail 3 "Test write to InfluxDB failed: $($e.Message)" }
                }
            }
            try { $null = Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Query 'SHOW MEASUREMENTS LIMIT 1' -Headers $readHeaders; $canRead = $true } catch { Write-Verbose "No read access: $_" }
            if ($canRead) { Ok 'Read access available: delivery will be verified end to end' }
            else { Info 'No read access with these credentials: delivery can only be checked through the Telegraf log (pass -ReadUsername/-ReadPassword or -ReadToken to verify end to end).' }
            if ($Validate) { Step 'Done (validate only: nothing was changed on this PC)'; exit 0 }
        }

        # ============================================================== Grafana (remote): check before changing anything
        $grafanaConn = $null
        if ($ForgetGrafanaToken -and (Test-Path -LiteralPath $grafanaTokenFile)) {
            if ($installing) { Remove-Item -LiteralPath $grafanaTokenFile -Force; Info "Deleted the saved Grafana token ($grafanaTokenFile)" }
            else { Info "An install would delete the saved Grafana token ($grafanaTokenFile)" }
        }
        # The token saved by an earlier install (admin-only), only for the Grafana it was given for: upgrades and the tray's
        # refresh send this PC's dashboard without asking for it again.
        if (-not $Local -and $GrafanaUrl -and -not $GrafanaToken -and -not $GrafanaCredential -and -not $ForgetGrafanaToken -and -not $GenerateOnly -and (Test-Path -LiteralPath $grafanaTokenFile)) {
            try {
                $saved = Get-Content -LiteralPath $grafanaTokenFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ((Test-SameServer "$($saved.url)" $GrafanaUrl) -and "$($saved.token)") {
                    $GrafanaToken = New-Object Security.SecureString; foreach ($ch in "$($saved.token)".ToCharArray()) { $GrafanaToken.AppendChar($ch) }; $GrafanaToken.MakeReadOnly()
                    $savedGrafanaToken = $true
                } else { Info "The saved Grafana token is for another Grafana ($(Protect-Url "$($saved.url)")): not used" }
            } catch { Write-Warning "Could not read the saved Grafana token ($grafanaTokenFile): $($_.Exception.Message)" }
        }
        if (-not $Local -and $GrafanaUrl -and ($GrafanaToken -or $GrafanaCredential) -and -not $GenerateOnly) {
            Step "Checking Grafana at $(Protect-Url $GrafanaUrl)"
            $problems = @(); $gCheck = $null
            try {
                $grafanaConn = if ($GrafanaToken) { New-GrafanaConnection -Url $GrafanaUrl -Token $GrafanaToken } else { New-GrafanaConnection -Url $GrafanaUrl -Credential $GrafanaCredential }
                $gCheck = Test-GrafanaConnection $grafanaConn -Datasource $GrafanaDatasource
                $problems = @($gCheck.Problems)
            } catch { $problems = @($_.Exception.Message) }
            if ($problems.Count) {
                $grafanaConn = $null
                foreach ($p in $problems) { Write-Warning $p }
                # Grafana did not get to see the token when there was no connection: then it is not the token's fault.
                if ($savedGrafanaToken -and $gCheck) { Info "That was the Grafana token saved by an earlier install: give a new one with -GrafanaToken (or -ForgetGrafanaToken)." }
                elseif ($savedGrafanaToken) { Info 'The saved Grafana token is kept: run .\install.ps1 -Upgrade again once Grafana can be reached, and the dashboard is sent.' }
                Info 'Going on without sending the dashboard: the end of this run says where it is and how to import it.'
            } else {
                if ($grafanaConn.Root -ne "$($grafanaConn.Given)".TrimEnd('/')) { Info "Grafana's API is at $(Protect-Url $grafanaConn.Root) (found from the address given)" }
                Ok "Grafana $($gCheck.Version): '$($gCheck.Identity)' may create dashboards and use '$GrafanaDatasource'"
                $orgNote = Get-GrafanaOrgAdvice $gCheck; if ($orgNote) { Info $orgNote }
            }
        }

        # ============================================================== which PC this is (docs/data-model.md#which-pc-is-this)
        $pc = [pscustomobject]@{ Id = $(if ("$($pcHere.id)") { "$($pcHere.id)" } else { $pcHere.newId }); Chosen = $(if ($pcHere.chosen -or $PcName) { $pcHost } else { '' }); Key = $null; KeyCreated = 0L; Mark = '' }
        if (-not $GenerateOnly) {
            Step 'Which PC this is'
            $attended = -not $NonInteractive -and -not $Plan -and (Test-TuiAvailable)
            # An install from before the manifest (the old 'telegraf' service) has its name already, as one from before registrations.
            if ($legacy -and -not $manifest) { $pcHere.name = $pcHere.systemName }
            # With this PC's own login when it can read, else the way Grafana reads: its data source has a login that can.
            $readPcs = { param($Reader) Read-PcDatabase -Reader $Reader -Major $major -SystemName $pcHere.systemName -Gpu $pcHere.gpu }
            $pcReader = $null; $pcDb = $null
            if ($ver) { $pcReader = New-PcReader -Url $InfluxUrl -Database $Database -Headers $readHeaders; $pcDb = & $readPcs $pcReader }
            if (-not ($pcDb -and $pcDb.readable) -and $grafanaConn -and $gCheck.DatasourceUid) {
                $viaGrafana = New-PcGrafanaReader -Connection $grafanaConn -DatasourceUid $gCheck.DatasourceUid -Database $Database -Call { param($Connection, $Path) Invoke-GrafanaApi $Connection $Path }
                $found = & $readPcs $viaGrafana
                if ($found.readable) { Info "Looked up through Grafana: $(if ($pcDb -and $pcDb.failed) { 'the login of this PC got no answer' } else { 'the login of this PC can only write' })" }
                # A look-up that failed says more than a login that cannot read.
                if (-not $pcDb -or $found.readable -or ($found.failed -and -not $pcDb.failed)) { $pcReader = $viaGrafana; $pcDb = $found }
            }
            if (-not ($pcDb -and ($pcDb.readable -or $pcDb.failed)) -and $attended -and (-not $manifest -or $ContinuePc -or $choosePc)) {
                # A first install: the database may know this PC from before. Only a login that can read tells.
                $lookup = Read-PcLookupLogin -Major $major -Url $InfluxUrl -Database $Database -Read $readPcs
                if ($lookup) { $pcReader = $lookup.Reader; $pcDb = $lookup.Database }
            }
            if (-not $pcDb) { $pcDb = [pscustomobject]@{ readable = $false; failed = $false; registrations = @(); names = @(); keys = (Select-PcKey); problem = ''; lookedBack = $null } }
            $pcHere.hardware = [string[]]@($pcDb.keys.All | ForEach-Object { Get-PcHardwareMark -Key $_ -Text $pcHere.text })
            # The local InfluxDB an uninstall here kept, from before PCs were registered: nothing but this PC writes to it, so the data is its own.
            if ($Local -and $keptRecord -and $pcDb.readable -and -not $manifest -and -not @($pcDb.registrations).Count) { $pcHere.name = $pcHere.systemName }
            # The ID of an install that failed here after it had registered this PC.
            $pcKept = Get-WtfPendingPc; $pcHadId = "$($pcHere.id)"
            $pcAsked = Use-PcKept -Here $pcHere -Kept $pcKept -Database $pcDb -PcName $PcName -ContinuePc $ContinuePc
            if (-not $pcHadId -and "$($pcHere.id)") { Info "An install of this PC that failed had registered it as $($pcKept.Name): this one goes on with its ID" }
            if ($ListPcs) {
                $list = Get-PcOverview -Here $pcHere -Database $pcDb -PcName $pcAsked -ContinuePc $ContinuePc
                foreach ($line in $list.lines) { Info $line }
                Write-Information -MessageData $list -Tags 'wtf-pcs'      # for Invoke-Setup.ps1, which has the windows' question from it
                exit 0
            }
            $pcBack = Get-PcLookBackText $pcDb.lookedBack
            if ($pcBack -and (-not "$($pcHere.id)" -or $ContinuePc -or $choosePc)) { Info $pcBack }
            $answer = Get-PcAnswer -Here $pcHere -Database $pcDb -PcName $pcAsked -ContinuePc $ContinuePc -Attended:$attended -Choose:$choosePc -Preview:$Plan -Say { param($m) Info $m } `
                -Ask { param($Question, $Decision) Read-PcChoice -Question $Question -Proposed $Decision.name -Selected $Decision.selected } `
                -Again { & $readPcs $pcReader }
            $decision = $answer.Decision
            if ($answer.Cancelled) { Fail 2 "Cancelled. $(& $whatChanged)" }
            if ($answer.Stop -and $Plan) { Write-Warning "An install would $(if (-not $NonInteractive -and (Test-TuiAvailable)) { 'ask here, and without a console stop' } else { 'stop here' }) (exit code 2): $($answer.Stop)" }
            elseif ($answer.Stop) {
                Write-Information -MessageData (Get-PcOverview -Here $pcHere -Database $pcDb) -Tags 'wtf-pcs'      # so that a window can ask it
                Fail 2 "$($answer.Stop) $(& $whatChanged)"
            }
            if ($decision.action -ne 'stop') { $pcHost = $decision.name; $pc.Id = $decision.id }
            # A name that only the failed install had is not one that was given now.
            if (Test-PcNameChosen -Name $pcHost -Here $pcHere -PcName $(if ($PcName -or $answer.PcName -cne $pcAsked) { $answer.PcName })) { $pc.Chosen = $pcHost } else { $pc.Chosen = '' }
            if ($pcHost -cne $pcFormer) { . $nameDashboards }
            switch ($decision.action) {
                'continue' { if ($decision.name -cne $pcFormer -or -not $manifest) { Ok "Continuing the history of $pcHost" } else { Ok "This PC is $pcHost" } }
                'register' { if ($decision.checked) { Ok "This PC's data is stored as $pcHost" } else { Info "This PC's data is stored as $pcHost" } }
                'keep' { Ok "This PC is $pcHost" }
            }
            if ($decision.action -ne 'stop' -and $decision.running.Count) { Write-Warning "Values for $pcHost arrived within the last 2 minutes. If another PC or install still sends them, stop it: their data would mix." }
            if ($decision.shared) { Write-Warning "Another PC is registered as $pcHost, too: when both send, their data is mixed. Give one of them a name of its own: .\install.ps1 -Upgrade -PcName <name>" }
            if ($pcDb.failed) { Write-Warning "The PCs the database knows could not be looked up$(Get-PcProblemText $pcDb.problem): whether another PC stores its data as $pcHost, too, was not checked." }
            elseif (-not $decision.checked -and -not "$($pcHere.id)") { Info "Whether the database knows this PC, or another one of that name, could not be checked: no login here can read it$(Get-PcProblemText $pcDb.problem). Pass -ReadUsername and -ReadPassword, -ReadToken, or a Grafana token." }
            # The mark that recognises this PC after a reinstall needs the database's key; the first install makes it.
            if ($installing -and $pcDb.readable -and $pcHere.text) {
                try {
                    $pcKeys = Initialize-PcKey -Reader $pcReader -Writer { param($Lines) Invoke-InfluxWrite -Url $InfluxUrl -Major $major -Database $Database -Organization $Organization -Headers $influxHeaders -Lines $Lines } -Major $major -HostName $pcHost
                    $pc.Key = $pcKeys.Key; $pc.KeyCreated = $pcKeys.Created; $pc.Mark = Get-PcHardwareMark -Key $pcKeys.Key -Text $pcHere.text
                } catch { Write-Warning "This PC is registered without the mark that recognises it after a reinstall: $((Get-HttpErrorText $_).Message)" }
            } elseif ($installing -and $pcHere.text) {
                # The key an earlier run could read, from the registration the collector repeats: else this one would take the mark away.
                $pcWas = Read-PcRegistrationKey -Path (Join-Path $DataDir 'pc-registration.lp')
                if ($pcWas.Key) { $pc.Key = $pcWas.Key; $pc.KeyCreated = $pcWas.Created; $pc.Mark = Get-PcHardwareMark -Key $pcWas.Key -Text $pcHere.text }
            } elseif ($pcDb.readable -and -not $pcHere.text) { Info 'This PC has no usable hardware ID, so it will not be recognised by itself after a reinstall: setup then lists the PCs the database knows' }
        }
    }
    if (-not $Local) { . $useDatabase }

    # LibreHardwareMonitor's driver, before the scan so that it finds the driver's sensors. Optional: the install goes on without it.
    if ($SensorSource -eq 'lhm' -and ($installing -or $Plan) -and -not $ListPcs) {
        $saidNo = [bool]($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['pawnIODeclined'] -and $manifest.settings.pawnIODeclined) -or ($PSBoundParameters.ContainsKey('InstallPawnIO') -and -not $InstallPawnIO)      # -InstallPawnIO:$false is a no, too
        $pawnOffer = Invoke-PawnIOOffer -CanPrompt:(-not $NonInteractive -and (Test-TuiAvailable)) -AllowInstall:$InstallPawnIO -Declined:$saidNo -Plan:$Plan
        if ($pawnOffer.Planned) { Planned $pawnOffer.Planned }
        if ($pawnOffer.Message) { Info $pawnOffer.Message }
    }
    $needHwinfo = -not $ProfilePath -and -not $Validate -and $SensorSource -ne 'lhm'   # the lhm collector reads Windows sensors itself: no HWiNFO
    if ($needHwinfo) {
        # Found, running and publishing fresh readings; otherwise offers (asks before) install, settings and start.
        # -WhatIf and -GenerateOnly only report. Everything changed is listed and recorded in the manifest.
        if ($HWiNFOPath -and -not (Test-Path -LiteralPath $HWiNFOPath)) { Fail 2 "-HWiNFOPath '$HWiNFOPath' does not exist." }
        $hwinfoSetup = Invoke-HwinfoPrerequisite -Path $HWiNFOPath -CanPrompt:(-not $NonInteractive -and (Test-TuiAvailable)) `
            -AllowInstall:$InstallHWiNFO -AllowConfigure:$ConfigureHWiNFO -Plan:$Plan -ReadOnly:$GenerateOnly
        foreach ($a in $hwinfoSetup.Planned) { Planned "HWiNFO: $a" }
        foreach ($c in $hwinfoSetup.Changes) { Info "Changed: $c" }
        if ($hwinfoSetup.Backup) { Info "HWiNFO settings backup: $($hwinfoSetup.Backup)" }
        if (-not $hwinfoSetup.Ok) { Fail 2 "$($hwinfoSetup.Message) Or pass -ProfilePath to generate from a saved hardware profile." }
        Ok $hwinfoSetup.Message
        if ($hwinfoSetup.Status.Ini -and "$($hwinfoSetup.Status.Ini['MinimalizeSensorsClose'])" -ne '1') { Info "Tip: in HWiNFO's settings, turn on 'Minimize Sensors instead of closing'. Otherwise clicking the sensors window's X quits HWiNFO and collection stops until it is started again." }
        if ($hwinfoSetup.Status.PresentMon -eq 'unavailable') { Info "No PresentMon sensors in HWiNFO: game FPS and frame times are not collected. To get them, turn on PresentMon support in HWiNFO's settings (recent HWiNFO versions); wintelefluxana does not change that setting." }
    }
    if (($installing -or $Plan) -and -not $ListPcs -and $SensorSource -ne 'lhm') {
        # Checked now, not from the status above: HWiNFO registers its logon task when it starts.
        $hwPaths = @(if ($hwinfoSetup -and $hwinfoSetup.Status) { $hwinfoSetup.Status.Installations | ForEach-Object Path })
        $hwAuto = Get-HwinfoAutostart -InstalledPaths $hwPaths -ConsoleUser "$((Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName)"
        $hwAutoMsg = Get-HwinfoAutostartMessage -Autostart $hwAuto
        if ($hwAutoMsg) { Write-Warning $hwAutoMsg }
    }

    # ---- the games' readings with LibreHardwareMonitor, which has none: the collector runs Intel's PresentMon for them
    $useGames = $SensorSource -eq 'lhm' -and (Get-GameReadingChoice -Requested $(if ($PSBoundParameters.ContainsKey('PresentMon')) { [bool]$PresentMon } else { $null }) -Settings $(if ($manifest) { $manifest.settings }))
    # What is recorded: the choice, also when the collector cannot (yet); with HWiNFO what was chosen before stays.
    $gameChoice = $null
    if ($SensorSource -eq 'lhm') { $gameChoice = $(if ($useGames) { 'on' } else { 'off' }) }
    elseif ($manifest -and $manifest.settings.PSObject.Properties['gameReadings']) { $gameChoice = $manifest.settings.gameReadings }
    if ($useGames -and $installing) {
        if (-not (Test-CollectorGame -Directory $(if ($collectorStaged) { $collectorStaged } else { $kept }) -ManifestSha256 $collectorCheck.ManifestSha256)) {
            Write-Warning 'The collector is older than this installer and cannot get game FPS and frame times: there are none until it is upgraded (-Upgrade with -CollectorDir and the collector package of this release).'
            $useGames = $false
        } elseif ($Repair -and $ProfilePath -and -not $PSBoundParameters.ContainsKey('ProfilePath') -and -not @((Read-SensorProfile -Path $ProfilePath).ProcessReadings).Count) {
            Info 'The installed hardware profile is from before the game readings: the hardware is read again'
            $ProfilePath = ''
        }
    }

    # ============================================================== 2.0: the sensor scan
    # Before the local stack, so a PC the collector finds nothing on is left as it was. With a new
    # package the checked, staged copy runs; without one the collector already installed, checked against the manifest.
    if ($SensorSource -and $installing -and -not $ProfilePath) {
        Step "Scanning this PC's sensors ($(if ($SensorSource -eq 'lhm') { 'LibreHardwareMonitor; no HWiNFO needed' } else { 'HWiNFO' }); about 15 seconds)"
        $scanDir = New-CollectorStagingDirectory -InstallRoot $InstallRoot       # administrators-only: the collector writes nowhere else when elevated
        try { $scan = New-CollectorProfile -Directory $(if ($collectorStaged) { $collectorStaged } else { $kept }) -Source $SensorSource -WorkDirectory $scanDir -ManifestSha256 $collectorCheck.ManifestSha256 }
        catch {
            Fail 2 "$($_.Exception.Message) $(& $whatChanged)$(if ($current) { ' The installed version keeps running.' })"
        }
        foreach ($w in $scan.Warnings) { Info "Collector: $w" }
        Ok "Found $(@($scan.Profile.Readings).Count) sensor readings"
    }

    # Refused while nothing is changed yet: choices that leave nothing to collect, and a collector that does not know them.
    if ($SensorSource -and -not $Validate) {
        $unchanged = & $whatChanged
        $why = if ($installing) { Get-CollectorChoiceProblem -Directory $(if ($collectorStaged) { $collectorStaged } else { $kept }) -ManifestSha256 $collectorCheck.ManifestSha256 }
        if ($why) { Fail 2 "$why $unchanged" }
        $known = if ($scan) { $scan.Profile } elseif ($ProfilePath) { Read-SensorProfile -Path $ProfilePath }
        if ($known) {
            $why = Get-SensorChoiceProblem -SensorProfile $known -NotCollected $choices.NotCollected
            if ($why) { Fail 2 "$why $unchanged" }
            $chosenIds = @(if ('ExcludeSensor' -in $choicesGiven) { $choices.NotCollected }; if ('HideSensor' -in $choicesGiven) { $choices.HiddenSensors })
            $unknown = @(Get-UnknownChoice -SensorProfile $known -Id $chosenIds | Select-Object -Unique)
            if ($unknown.Count) { Write-Warning "$($unknown.Count) of the sensors given are not on this PC (now); they are kept for when they are: $(($unknown | Select-Object -First 3) -join ', ')$(if ($unknown.Count -gt 3) { ', ...' })" }
        }
    }

    # ============================================================== local stack
    $stack = $null
    if ($Local) {
        Write-Warning ('-Local runs InfluxDB and Grafana on this gaming PC (about 400 MB of RAM, little CPU). A separate ' +
            'machine (NAS, Home Assistant, home server) is recommended: it costs the PC nothing and keeps your history if this PC is reinstalled.')
        if ($Plan -or $Validate) {
            $InfluxUrl = 'http://127.0.0.1:8086'
            Planned "install/upgrade local InfluxDB $((Get-WtfDependency influxdb).version) and Grafana $((Get-WtfDependency grafana).version) (scripts\Install-LocalStack.ps1)"
        } else {
            $stackArgs = @{ Database = $Database; RetentionDays = $RetentionDays; GrafanaLan = $GrafanaLan; GrafanaAnonymous = $GrafanaAnonymous; Force = ($Force -or $Repair)
                InstallRoot = $InstallRoot; DataRoot = $DataRoot; Transaction = $stackTx }
            $stackArgs.HomeDashboard = $(if ($firstKind) { $dashFiles[$firstKind] } else { '' })
            if ($GrafanaAdminPassword) { $stackArgs.GrafanaAdminPassword = $GrafanaAdminPassword }
            $stack = @(& (Join-Path $Scripts 'Install-LocalStack.ps1') @stackArgs) | Select-Object -Last 1
            $InfluxUrl = $stack.InfluxUrl
        }
        # The local InfluxDB has authentication on (Install-LocalStack.ps1): Telegraf uses its own account.
        if ($GrafanaLan -and $GrafanaAnonymous) {
            Write-Warning ('-GrafanaLan with -GrafanaAnonymous: anyone who can reach this PC on your network can open Grafana without a password ' +
                'and read all collected telemetry (also with their own read-only queries, not only the panels). They cannot change anything.')
        }
        $InfluxVersion = '1'; $Username = ''                  # -WhatIf/-Validate: nothing installed, no account yet
        if ($stack) { $Username = $stack.InfluxUser; $Password = $stack.InfluxPassword }
        elseif ($Plan -and $manifest -and $isAdmin -and (Test-Path -LiteralPath (Join-Path $DataDir 'telegraf.conf'))) {
            # A plan looks at the local InfluxDB that is here, with its own account.
            try {
                $localSecret = Get-TelegrafSecret -ConfigPath (Join-Path $DataDir 'telegraf.conf') -AllowEmpty
                if ($localSecret.Kind -eq 'password' -and $localSecret.Value -and "$(@($localSecret.Urls)[0])" -like 'http://127.0.0.1:*') {
                    $Username = "$($localSecret.Username)"; $Password = New-Object Security.SecureString; foreach ($ch in $localSecret.Value.ToCharArray()) { $Password.AppendChar($ch) }
                }
            } catch { Write-Verbose "The local InfluxDB's account could not be read: $_" }
        }
        if ($GrafanaDatasource -ne 'PC Metrics') { Info "Local Grafana's datasource is named 'PC Metrics'; using that for the dashboard."; $GrafanaDatasource = 'PC Metrics' }
    }
    if ($Local) { . $useDatabase }

    # ============================================================== hardware profile + generated files
    # The kiosk link an earlier run made for the case display (public links live in Grafana until revoked): kept
    # when this run cannot make one (a remote upgrade without a Grafana credential), for the same kind of install and the same name.
    $prevKioskUrl = $null
    if ($manifest -and $manifest.settings.PSObject.Properties['kioskUrl'] -and $manifest.settings.kioskUrl -and $CaseDisplay -ne 'None' -and -not $NoKioskLink -and $pcHost -ceq $pcFormer -and
        "$($manifest.mode)" -eq $(if ($Local) { 'local' } else { 'remote' })) { $prevKioskUrl = "$($manifest.settings.kioskUrl)" }

    $pcRegistration = Join-Path $DataDir 'pc-registration.lp'
    $pcLine = @{ Id = $pc.Id; SystemName = $pcHere.systemName; Hardware = $pc.Mark; Model = (@($pcHere.cpu, $pcHere.gpu | Where-Object { $_ }) -join '; '); Version = (Get-WtfVersion); Key = "$($pc.Key)"; KeyCreated = $pc.KeyCreated }

    Step 'Hardware profile'
    # Changeable only by administrators in the setup folder the tray runs elevated, and in the data folder
    # (Initialize-OutputDirectory); again at the end. A run that does not install changes no permissions and moves nothing.
    $why = Initialize-OutputDirectory -Path $OutputDir -InstallRoot $InstallRoot -DataRoot $DataRoot -Preview:(-not $installing)
    if ($why) { throw "Cannot $(if ($installing) { 'protect' } else { 'write to' }) ${OutputDir}: $why" }
    # An install makes its files in a folder only administrators can change, and uses them from there. -OutputDir gets copies:
    # it can be a user's folder, so nothing is read back from it into what the service runs or what is sent to Grafana.
    $genDir = $OutputDir
    if ($installing) {
        if ($null -eq $installRootExisted) { $installRootExisted = Test-Path -LiteralPath $InstallRoot }
        $genDir = $genStaged = New-CollectorStagingDirectory -InstallRoot $InstallRoot
    }
    # What the generators print names the copies: the protected folder is gone at the end.
    $say = { process { if ($_ -is [Management.Automation.InformationRecord]) { Write-Host "$_".Replace($genDir, $OutputDir) } } }
    $profileFile = Join-Path $genDir 'hardware-profile.json'
    $noProfile = $false; $sensorProfile = $null
    if ($SensorSource -and $Plan -and -not $ProfilePath) {
        # -WhatIf runs no collector: the installed 2.0 profile stands in for the scan, where there is one this account can read.
        $installedProfile = Join-Path $DataDir 'hardware-profile.json'
        if ((Test-Path -LiteralPath $installedProfile -ErrorAction SilentlyContinue) -and -not (Get-ProfileModeProblem -Path $installedProfile -SensorSource $SensorSource)) { $ProfilePath = $installedProfile }
        else { $noProfile = $true }
        Planned "scan this PC's sensors with the collector ($SensorSource) and make its hardware profile, Telegraf config and dashboards from that$(if ($noProfile) { ' (none are generated now: that needs the scan, or -ProfilePath with a 2.0 profile)' })"
    }
    if ($scan) {
        $sensorProfile = $scan.Profile
        Copy-Item -LiteralPath $scan.Path $profileFile -Force
        Info "Made from the sensor scan: $(Join-Path $OutputDir 'hardware-profile.json')"
    } elseif ($noProfile) { Info 'No hardware profile yet: a real run scans the sensors.' }
    elseif ($ProfilePath) {
        if ($SensorSource) { $sensorProfile = Read-SensorProfile -Path $ProfilePath } else {
        $null = Read-HardwareProfile -Path $ProfilePath }      # validates (throws a readable error)
        if ((Resolve-Path -LiteralPath $ProfilePath).Path -ne [IO.Path]::GetFullPath($profileFile)) { Copy-Item -LiteralPath $ProfilePath $profileFile -Force }
        if ($installing) { if ($SensorSource) { $sensorProfile = Read-SensorProfile -Path $profileFile } else { $null = Read-HardwareProfile -Path $profileFile } }      # the copy is what is installed
        Info "Using existing profile $ProfilePath"
    } else { & (Join-Path $Scripts 'Get-HardwareProfile.ps1') -OutFile $profileFile 6>&1 | & $say }

    Step 'Generating Telegraf config and Grafana dashboard'
    $written = @(Get-GeneratedFileName)
    $dashBefore = $null      # to say when an upgrade changed the dashboard someone imported by hand
    if (Test-Path -LiteralPath (Join-Path $OutputDir 'dashboard.json')) { try { $dashBefore = (Get-Content -LiteralPath (Join-Path $OutputDir 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { $dashBefore = $null } }
    if ($SensorSource -and $dashBefore -and @($dashBefore.tags) -contains 'hwinfo') {
        # The 1.x dashboard an earlier run wrote here: kept under another name, not overwritten by the 2.0 one.
        if (-not $noProfile) { Copy-Item -LiteralPath (Join-Path $OutputDir 'dashboard.json') (Join-Path $OutputDir 'dashboard-1.x.json') -Force; $written += 'dashboard-1.x.json' }
        $dashBefore = $null
    }
    $genConf = Join-Path $genDir 'telegraf.conf'
    $caInstalled = if ($CaCertificate) { Join-Path $DataDir 'influxdb-ca.pem' } else { '' }
    $tgArgs = @{ ProfilePath = $profileFile; OutFile = $genConf; InfluxUrl = $InfluxUrl; Database = $Database; InfluxVersion = $major; Organization = "$Organization"
        Username = $Username; InstallDir = $InstallDir; DataDir = $DataDir; Interval = $Interval; HwinfoInterval = $HwinfoInterval; BufferLimit = $BufferLimit
        OutageMinutes = $OutageMinutes; NoConfigWatch = $NoConfigWatch; DiskBuffer = $DiskBuffer; Services = $Services; CaCertificate = $caInstalled }
    $presentMonExe = Join-Path (Get-FrameCaptureDirectory -InstallRoot $InstallRoot) 'PresentMon.exe'
    if ($useGames) { $tgArgs.PresentMonExe = $presentMonExe }
    $profileGames = $false
    if ($SensorSource -eq 'lhm' -and -not $noProfile) { $profileGames = Set-ProfileGameReading -Path $profileFile -Enabled $useGames; $sensorProfile = Read-SensorProfile -Path $profileFile }
    if ($SensorSource) { $tgArgs.SensorSource = $SensorSource }   # 2.0: execd runs Wtf.Collector instead of the hwinfo-telegraf-plugin
    if ($Tray) { $tgArgs.StatusFile = Join-Path $StatusDir 'collector.json' }
    if ($pc.Chosen) { $tgArgs.HostName = $pc.Chosen }
    if (-not $GenerateOnly) { $tgArgs.PcRegistration = $pcRegistration }
    if (-not $noProfile) { & (Join-Path $Scripts 'New-TelegrafConfig.ps1') @tgArgs 6>&1 | & $say }
    # Exact frame capture: -FrameCapture (or the wizard) decides; else the recorded choice; with none (a first
    # install), on when PresentMon's console app is already on this PC (Get-FrameCaptureChoice).
    $pmExisting = Find-PresentMonConsole -InstallRoot $InstallRoot -ExistingOnly
    $pmInstalled = [bool](Test-Path -LiteralPath $presentMonExe -ErrorAction $(if ($installing) { 'Stop' } else { 'SilentlyContinue' }))      # in a folder only administrators may read
    $useCapture = Get-FrameCaptureChoice -Requested $(if ($PSBoundParameters.ContainsKey('FrameCapture')) { [bool]$FrameCapture } else { $null }) `
        -Settings $(if ($manifest) { $manifest.settings }) -Found ($pmExisting -or $pmInstalled)
    $usePresentMon = $useCapture -or $useGames      # one copy for both
    $pmUse = @(if ($useGames) { 'game FPS and frame times' }; if ($useCapture) { 'exact benchmark frame capture' }) -join ' and '
    if ($usePresentMon -and $pmExisting) { Info "PresentMon found at $($pmExisting.Path): used for $pmUse (copied to an administrators-only folder)" }
    # The dashboard's exact columns: with frame capture, and kept once it has been set up on this install, so
    # earlier exact results stay visible after it is turned off (set again below if setting it up fails).
    $wasCapture = [bool]($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['exactColumns'] -and $manifest.settings.exactColumns)
    $dashProfiles = @($profileFile) + @($ExtraProfiles | Where-Object { $_ })
    $dashArgs = @{ ProfilePath = $dashProfiles; OutputDir = $genDir; Title = $DashboardTitle; Uid = $DashboardUid; WireView = $WireView; PresentMon = $(if ($SensorSource -eq 'lhm') { $profileGames } else { [bool]$PresentMon })
        Datasource = $GrafanaDatasource; Interval = $Interval; HwinfoInterval = $HwinfoInterval; CaseDisplay = $CaseDisplay; NoFull = -not (& $madeNow 'Full'); NoOverview = -not (& $madeNow 'AllPCs') }
    if ($perPc) { $dashArgs.HostName = $pcHost }
    if ($SensorSource) {
        $dashArgs.CaseUid = $dashPlan.CaseUid; $dashArgs.CaseHostName = $dashPlan.CaseHostName; $dashArgs.LinkHistory = $dashPlan.Has1x
        if (& $madeNow 'Canvas') { $dashArgs.CanvasHostName = $pcHost }; if (& $madeNow 'Phone') { $dashArgs.PhoneHostName = $pcHost }
        $dashArgs.CanvasSettingsPath = Join-Path $DataDir 'canvas-settings.json'
        # Written here first, from the same lists: the dashboards are made with it, and the install puts it in the data folder.
        $dashArgs.ChoicesPath = Join-Path $genDir 'sensor-choices.json'; $dashArgs.CatalogPath = Join-Path $genDir 'dashboard-catalog.json'
        if (-not $noProfile) {
            Write-SensorChoice -Path $dashArgs.ChoicesPath -Choice $choices
            if (Test-Path -LiteralPath $dashArgs.CatalogPath) { Remove-Item -LiteralPath $dashArgs.CatalogPath -Force }      # never an earlier run's
        }
        if ($WireView) { Info '-WireView has no effect with the 2.0 collector: its dashboards have panels for what the scan found.' }
    }
    $newDashboard = { param([bool]$Exact) New-WtfDashboardSet @dashArgs -FrameCapture:$Exact -DashboardOnly 6>&1 | & $say; Publish-GeneratedFile -From $genDir -To $OutputDir }
    if (-not $noProfile) {
        New-WtfDashboardSet @dashArgs -FrameCapture:($useCapture -or $wasCapture) 6>&1 | & $say
        Publish-GeneratedFile -From $genDir -To $OutputDir
    }
    if ('HidePanel' -in $choicesGiven -and $choices.HiddenPanels.Count -and -not $noProfile -and (Test-Path -LiteralPath $dashArgs.CatalogPath)) {
        $keys = @((Get-Content -LiteralPath $dashArgs.CatalogPath -Raw -Encoding UTF8 | ConvertFrom-Json).sections | ForEach-Object { $_.panels } | ForEach-Object { $_.key })
        $unknown = @($choices.HiddenPanels | Where-Object { $_ -cnotin $keys })
        if ($unknown.Count) { Write-Warning "$($unknown.Count) of the panels given are not on this PC's dashboard (now); they are kept for when they are: $(($unknown | Select-Object -First 3) -join ', ')$(if ($unknown.Count -gt 3) { ', ...' })" }
    }
    $overviewFile = Join-Path $genDir 'overview.json'
    $caseFile = Join-Path $genDir 'case-display.json'
    $canvasFile = Join-Path $genDir 'canvas.json'
    $phoneFile = Join-Path $genDir 'phone.json'

    if (-not $installing -and -not $noProfile) {
        # -OutputDir can name the folder where an install keeps its generated files: the ones just written get its permissions.
        $why = Initialize-OutputDirectory -Path $OutputDir -InstallRoot $InstallRoot -DataRoot $DataRoot -Preview -Written $written
        if ($why) { Write-Warning "The generated files in $OutputDir could not be protected: $why" }
    }
    if ($GenerateOnly) {
        Step 'Done (generate only)'
        Info "Files are in $OutputDir. Nothing was installed, started or written to InfluxDB."
        exit 0
    }

    # ============================================================== plan (-WhatIf)
    $installedConf = Join-Path $DataDir 'telegraf.conf'
    Step 'Planned actions'
    Planned "$(if ($SensorSource) { "download Telegraf $TelegrafVersion, verify SHA-256 / signature" } else { "download Telegraf $TelegrafVersion and hwinfo-telegraf-plugin $((Get-WtfDependency 'hwinfo-telegraf-plugin').version), verify SHA-256 / signature" })"
    Planned "stage binaries and $installedConf (with credentials, SYSTEM/Administrators only) and validate them with telegraf --test"
    if ($current) { Planned "back up the current install to $DataDir\backups, stop service '$ServiceName'" }
    if ($legacy) { Planned "stop the old 'telegraf' service (restored if this install fails)" }
    Planned "copy binaries to $InstallDir and the config to $installedConf"
    if ($collectorRecovery -and $collectorRecovery.Action -in 'drop-previous', 'restore-previous') { Planned "recover the collector folder an unfinished install left: $($collectorRecovery.Message)" }
    if ($SensorSource) {
        $trustText = "$($collectorCheck.Trust)$(if ($collectorCheck.Detail) { ": $($collectorCheck.Detail)" })"
        Planned "$(if ($collectorSource) { "copy the collector package from $collectorSource into an admin-only staging folder in $InstallRoot, check that copy again ($trustText) and move it into place" } else { "keep the collector already installed ($trustText)" }) in $InstallDir\collector (an existing one is moved aside and restored if this install fails)"
    }
    if ($appPlan.Action -eq 'install') { Planned "copy the app from $($appPlan.Source) into an admin-only staging folder in $InstallRoot, check that copy again ($($appPlan.Check.Trust): $($appPlan.Check.Detail)) and move it into place in $($appPlan.Directory) (an existing one is moved aside and restored if this install fails)" }
    elseif ($appPlan.Action -eq 'keep') { Planned "keep the app already installed in $($appPlan.Directory)" }
    if ($dashPlan.From1x) { Planned "keep the 1.x dashboard ($($manifest.dashboardUid)) and hardware profile as history; the 2.0 dashboard gets its own uid ($DashboardUid)" }
    if ($usePresentMon) {
        Planned "PresentMon for $pmUse, in $(Get-FrameCaptureDirectory -InstallRoot $InstallRoot): $(if ($pmExisting) { "a copy of $($pmExisting.Path)" } else { "Intel PresentMon $((Get-WtfDependency 'presentmon').version) (downloaded if not already there; SHA-256 and signature verified)" }), if its version is supported"
    } elseif ($pmInstalled) { Planned "remove PresentMon ($(Get-FrameCaptureDirectory -InstallRoot $InstallRoot))" }
    Planned "$(if ($current) { 'update' } else { 'register' }) service '$ServiceName' (LocalSystem, delayed auto-start, restart on failure) and start it"
    if (-not $SkipVerify) { Planned "$(if ($SensorSource) { 'verify that new collector data arrives in InfluxDB' } else { 'verify that new HWiNFO data arrives in InfluxDB' }); roll back on failure" }
    if ($legacy) { Planned "remove the old 'telegraf' service (config backed up first) and delete $(Split-Path -Parent $legacyConf) only if it holds nothing but Telegraf files" }
    if ($choices -and ($choicesGiven.Count -or $choices.NotCollected.Count -or $choices.HiddenSensors.Count -or $choices.HiddenPanels.Count)) {
        Planned "sensors and panels that are off, in ${installedChoices}: $($choices.NotCollected.Count) sensors not collected, $($choices.HiddenSensors.Count) sensors and $($choices.HiddenPanels.Count) panels not on the dashboard"
    }
    $trayFor = if ($trayUserName) { $trayUserName } else { 'the signed-in user' }
    if ($Tray) {
        Planned "tray for ${trayFor}: status folder $StatusDir and tray files in $TrayDir (users read, administrators change)"
        if ($appPlan.Action -eq 'none') { Planned "task '$TrayTask': it starts the PowerShell tray at $(if ($usersGroup) { 'each user''s' } else { 'their' }) sign-in (not elevated)" }
        elseif ($wantStartup) { Planned "startup entry 'wintelefluxana' of this PC: it starts the tray at $(if ($usersGroup) { 'each user''s' } else { 'their' }) sign-in (not elevated)$(if ($startupWas.Disabled) { if ($startupGiven) { '; it is turned off in Task Manager now, and is turned on again' } else { '; it stays turned off, as set in Task Manager' } })" }
        else { Planned "the tray does not start with Windows$(if ($startupOurs) { ' (remove its startup entry)' }): it starts from the Start menu" }
    }
    elseif ($wasTray) { Planned "remove the tray ($TrayDir, $StatusDir, and what starts it)" }
    if ($wantMenu) { Planned "Start menu entry $menuPath (opens the app)" }
    if ($Tray -and $appPlan.Action -ne 'none' -and $TrayTask -in @(if ($manifest) { $manifest.scheduledTasks })) { Planned "remove the scheduled task '$TrayTask' of the earlier version" }
    Planned "register this PC in the database as $pcHost, and again every day"
    Planned "write the install manifest $ManifestPath"
    if ($Plan) { Step 'WhatIf: nothing was changed'; exit 0 }

    # ============================================================== stage (download, verify, validate)
    Step 'Staging (nothing running is touched yet)'
    $null = New-RestrictedDirectory -Path (Join-Path $DataDir 'logs')
    $stage = (New-RestrictedDirectory -Path (Join-Path $DataRoot ('staging-' + [guid]::NewGuid().ToString('N').Substring(0, 12)))).FullName
    $backup = $null; $transaction = $null
    if ($null -eq $installRootExisted) { $installRootExisted = Test-Path -LiteralPath $InstallRoot }      # 2.0: looked at before its staging folders
    try {
        $tg = Save-WtfDependency -Name 'telegraf' -Directory (Join-Path $stage 'dl') -Version $TelegrafVersion -AllowUnpinned:$AllowUnpinnedTelegraf
        Ok "Telegraf $($tg.Version): $(if ($tg.Pinned) { 'SHA-256 verified, ' })signed by InfluxData"
        $plug = $null
        if (-not $SensorSource) {
            $plug = Save-WtfDependency -Name 'hwinfo-telegraf-plugin' -Directory (Join-Path $stage 'dl')
            Ok "hwinfo-telegraf-plugin $($plug.Version): SHA-256 verified"
        }
        $bin = Join-Path $stage 'bin'; [void][IO.Directory]::CreateDirectory($bin)
        Copy-Item -LiteralPath $tg.Executable (Join-Path $bin 'telegraf.exe')
        if ($plug) { Copy-Item -LiteralPath $plug.Executable (Join-Path $bin 'hwinfo-telegraf-plugin.exe') }
        foreach ($sf in $ServiceScripts) { Copy-Item -LiteralPath (Join-Path $Scripts $sf) (Join-Path $bin $sf) }

        $conf = Get-ServiceConfigText -Path $genConf -Password $plainPw -Token $plainToken
        $stagedConf = Join-Path $stage 'telegraf.conf'
        Write-RestrictedFile -Path $stagedConf -Content $conf
        if ($CaCertificate) { Write-RestrictedFile -Path (Join-Path $stage 'influxdb-ca.pem') -Content (Get-Content -LiteralPath $CaCertificate -Raw) }
        # Every input that can run before installing is gathered once. "telegraf --test" exits 0
        # even when inputs fail, so its E! lines are checked per input. exec/execd/file need the installed
        # files (and exec has side effects); internal has nothing to test.
        $testInputs = @(Get-TelegrafInputName $conf | Where-Object { $_ -notin 'exec', 'execd', 'file', 'internal' })
        $testOut = Invoke-Native -Exe (Join-Path $bin 'telegraf.exe') -Arguments @('--config', $stagedConf, '--test', '--input-filter', ($testInputs -join ':')) -What 'Validating the staged telegraf.conf (telegraf --test)'
        $testErrs = @(Get-TelegrafTestError $testOut)
        # The event log query is generated by this project: if Windows rejects it, crash events would silently not be collected.
        $fatal = @($testErrs | Where-Object { $_.Input -eq 'win_eventlog' })
        if ($fatal.Count) { Fail 1 "Telegraf could not subscribe to the Windows event log: $($fatal[0].Message)" }
        foreach ($e in $testErrs) { Write-Warning "inputs.$($e.Input) reported an error in the test, so its data may be missing: $($e.Message)" }
        Ok "Telegraf accepted the staged config; $($testInputs.Count) inputs tested$(if ($testErrs.Count) { " ($(@($testErrs.Input | Select-Object -Unique).Count) with warnings)" } else { ', no errors' })"

        # ========================================================== transaction
        Step "Installing service '$ServiceName'"
        $transaction = [ordered]@{ Previous = $current; InstallDirExisted = (Test-Path -LiteralPath $InstallDir); LegacyStopped = $false; ServiceCreated = $false; Committed = $false
            ManifestExisted = (Test-Path -LiteralPath $ManifestPath); ManifestBackup = "$ManifestPath.previous"; ManifestWritten = $false
            InstallRootExisted = $installRootExisted; StatusDirExisted = (Test-Path -LiteralPath $StatusDir); TrayDirExisted = (Test-Path -LiteralPath $TrayDir)
            PcName = $null      # the name recorded for everybody (Set-WtfChosenName) as it was, once this run changed it
            TrayTaskTouched = $false; TrayTaskXml = $null; TrayFiles = @{}; FrameCapture = $null
            App = $null
            TraySessions = @(Get-TrayProcess -TrayDir $TrayDir -AppDir $appPlan.Directory | ForEach-Object SessionId | Select-Object -Unique)      # where a tray runs now: it runs there again afterwards, also after a rollback
            Startup = $null; StartMenu = $null      # the startup entry and the Start menu entry as they were, once this run touches them
            Collector = $null }      # the collector folder step (Update-CollectorFolder): reused, installed or replaced
        # Every file this install writes: the ones that exist are backed up; on rollback the others are removed.
        $targetFiles = @((Join-Path $InstallDir 'telegraf.exe'), (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe'), $installedConf, (Join-Path $DataDir 'influxdb-ca.pem'),
            (Join-Path $DataDir 'hardware-profile.json'), $pcRegistration) + @($ServiceScripts | ForEach-Object { Join-Path $InstallDir $_ })
        # 2.0: the 1.x profile kept as history, and the list of readings the new service writes when it starts.
        # What is turned off, and what there is to choose from, change with it.
        if ($SensorSource) { $targetFiles += (Join-Path $DataDir 'hardware-profile-1.x.json'), (Join-Path $DataDir 'collector-profile.json'), $installedChoices, $installedCatalog }
        $existingFiles = @($targetFiles | Where-Object { Test-Path -LiteralPath $_ })
        if ($existingFiles) {
            $backup = (New-RestrictedDirectory -Path (Join-Path $DataDir ('backups\' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')))).FullName
            foreach ($f in $existingFiles) { Copy-Item -LiteralPath $f (Join-Path $backup (Split-Path -Leaf $f)) }
            Protect-ServiceFile -Path @($existingFiles | ForEach-Object { Join-Path $backup (Split-Path -Leaf $_) })      # a copy belongs to the account that made it
            Info "Backed up the current install to $backup"
        }
        $transaction.Backup = $backup
        # Journal: if this process dies mid-way (power loss, killed), the next run finds it and says what to do.
        Write-RestrictedFile -Path $journalPath -Content (ConvertTo-Json -Depth 4 -InputObject ([ordered]@{
            startedUtc = [DateTime]::UtcNow.ToString('o'); serviceName = $ServiceName; serviceExisted = [bool]$current; installDir = $InstallDir
            installDirExisted = $transaction.InstallDirExisted; backup = $backup; manifestExisted = $transaction.ManifestExisted
            frameCapturePrevious = "$(Get-FrameCaptureDirectory -InstallRoot $InstallRoot).previous"
            collectorPrevious = (Get-CollectorFolderPath -InstallDir $InstallDir).Previous; collectorStaging = $collectorStaged; collectorScan = $scanDir
            appPrevious = (Get-CollectorFolderPath -InstallDir $InstallRoot -Kind app).Previous; appStaging = $appStaged }))   # put back (or deleted) by the next run if this one dies
        if ($current -and $current.State -ne 'Stopped') { Stop-Service -Name $ServiceName -Force; Info "Stopped '$ServiceName'" }
        if ($legacy -and $legacy.State -ne 'Stopped') { Stop-Service -Name $LegacyName -Force; $transaction.LegacyStopped = $true; Info "Stopped the old 'telegraf' service" }
        # Nothing is replaced while a program is still in use: a stopped service can take a moment to end.
        foreach ($f in $existingFiles | Where-Object { $_ -like '*.exe' }) { $why = Wait-FileFree -Path $f; if ($why) { Fail 4 "$why. Close it, then run setup again." } }

        # Created admin-only (parents too); an existing folder must already be admin-only, unless the
        # manifest records it as ours (then its ACL is repaired: older versions let it inherit).
        $ours = [bool]($manifest -and $manifest.paths -and "$($manifest.paths.installDir)" -and ([IO.Path]::GetFullPath("$($manifest.paths.installDir)").TrimEnd('\') -ieq [IO.Path]::GetFullPath($InstallDir).TrimEnd('\')))
        # The folder above it stays readable by Users, as Program Files is: the tray checks it (Initialize-InstallRoot).
        $why = Initialize-InstallRoot -Path $InstallRoot
        if ($why) { Fail 4 "Cannot prepare ${InstallRoot}: $why" }
        $why = New-ProtectedInstallDirectory -Path $InstallDir -Repair:$ours
        if ($why) { Fail 4 "$InstallDir can be modified by non-administrators ($why); the SYSTEM service would run programs from it. Choose a protected -InstallDir." }
        Copy-Item -LiteralPath (Join-Path $bin 'telegraf.exe') (Join-Path $InstallDir 'telegraf.exe') -Force
        if (-not $SensorSource) { Copy-Item -LiteralPath (Join-Path $bin 'hwinfo-telegraf-plugin.exe') (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe') -Force }
        foreach ($sf in $ServiceScripts) { Copy-Item -LiteralPath (Join-Path $bin $sf) (Join-Path $InstallDir $sf) -Force }
        Write-RestrictedFile -Path $installedConf -Content $conf
        Write-RestrictedFile -Path $pcRegistration -Content ((@(ConvertTo-PcRegistrationLine @pcLine) -join "`n") + "`n")      # the collector sends it
        $pcNameWas = Get-WtfChosenName
        if ($pcNameWas -cne $pc.Chosen) { $transaction.PcName = @{ Was = $pcNameWas }; Set-WtfChosenName $pc.Chosen }
        # Before the service sends anything: should this install fail, the next try finds the name registered by this PC, by the ID that
        # is kept for it: a rollback leaves it, and the finished install removes it.
        Set-WtfPendingPc -Id $pc.Id -Name $pcHost
        try { Invoke-InfluxWrite -Url $InfluxUrl -Major $major -Database $Database -Organization $Organization -Headers $influxHeaders -Lines (@(ConvertTo-PcRegistrationLine @pcLine -HostName $pcHost -Timestamp ([DateTime]::UtcNow)) -join "`n") }
        catch { Write-Warning "This PC could not be registered in the database now ($((Get-HttpErrorText $_).Message)): the collector does it within 10 minutes." }
        if ($CaCertificate) { Copy-Item -LiteralPath (Join-Path $stage 'influxdb-ca.pem') $caInstalled -Force }
        $kept1x = $null
        if ($SensorSource) {
            # The 1.x hardware profile says what the 1.x history holds: kept next to the 2.0 one.
            $kept1x = Join-Path $DataDir 'hardware-profile-1.x.json'
            if ($keep1x) { Copy-Item -LiteralPath (Join-Path $DataDir 'hardware-profile.json') $kept1x -Force }
            if (-not (Test-Path -LiteralPath $kept1x)) { $kept1x = $null }
        }
        Copy-Item -LiteralPath $profileFile (Join-Path $DataDir 'hardware-profile.json') -Force
        if ($SensorSource) { Write-SensorChoice -Path $installedChoices -Choice $choices }      # the collector reads it when the service starts
        # The 2.0 collector is part of the transaction, like the frame capture folder. What an unfinished install
        # left is recovered first. A new package (checked in its staging folder) is moved into place, the previous
        # folder kept aside until the commit (deleted then, put back on a rollback); a kept collector is left
        # alone, also by a rollback. Only <InstallDir>\collector and collector.previous are ever moved or deleted.
        $collectorDir = (Get-CollectorFolderPath -InstallDir $InstallDir).Directory
        if ($SensorSource) {
            try { $transaction.Collector = Update-CollectorFolder -InstallDir $InstallDir -Staged $collectorStaged -RecordedSha256 $collectorRecordedSha }
            catch {
                # Moving the new folder in failed and the previous one could not be put back either: the rollback must know
                # (it moves collector.previous back, or reports that it could not), so it gets the step the error carries.
                if ($_.Exception.Data['CollectorStep']) { $transaction.Collector = $_.Exception.Data['CollectorStep'] }
                throw
            }
            if ($transaction.Collector.Message) { Info "Collector: $($transaction.Collector.Message)" }
            if ($collectorStaged) {
                $collectorStaged = $null        # moved into place: it is the collector folder now
                $why = Protect-ServiceTree -Path $collectorDir
                if ($why) { Fail 4 "$collectorDir cannot be made administrators-only ($why); the SYSTEM service would run programs from it." }
                # The same bytes as checked in the staging folder (a rename); checked once more where the service runs them.
                $placed = Get-CollectorPackageState -Path $collectorDir
                if ($placed.Problem -or $placed.ManifestSha256 -ne $collectorCheck.ManifestSha256) { Fail 4 "The collector in $collectorDir is not the package that was checked: $(if ($placed.Problem) { $placed.Problem } else { 'its manifest changed' })." }
                Ok "Installed the collector ($($collectorInfo.version)+$($collectorInfo.commit)) in $collectorDir$(if ($transaction.Collector.State -eq 'replaced') { ' (the previous one is kept until the install is committed)' })"
            } else { Info "Keeping the collector already installed in $collectorDir" }
        } elseif ($collectorRecovery -and $collectorRecovery.Action -in 'drop-previous', 'restore-previous') {
            # Not in collector mode, but a killed earlier run left the collector moved aside: put it back (or drop
            # what was kept for a rollback) all the same. A failure here only warns: this install does not use it.
            try { Info "Collector: $(Repair-CollectorFolder -InstallDir $InstallDir -RecordedSha256 $collectorRecordedSha)" } catch { Write-Warning "The collector folder an unfinished install left was not recovered: $($_.Exception.Message)" }
        }
        if ($SensorSource -and (Test-Path -LiteralPath (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe'))) {
            Remove-Item -LiteralPath (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe') -Force   # backed up above: a rollback puts it back
            Info 'Removed hwinfo-telegraf-plugin.exe (the collector replaces it)'
        }
        # Copied files are owned by whoever copied them: give them the admin-only ACL and owner.
        Protect-ServiceFile -Path (@((@('telegraf.exe') + $(if (-not $SensorSource) { 'hwinfo-telegraf-plugin.exe' } else { @() }) + $ServiceScripts) | ForEach-Object { Join-Path $InstallDir $_ }) + (Join-Path $DataDir 'hardware-profile.json') + @(if ($kept1x) { $kept1x }) + @(if ($SensorSource) { $installedChoices }) + @(if ($CaCertificate) { $caInstalled }))
        # Every file the SYSTEM service runs or reads, and the folders above them: a non-administrator
        # who can change any of them can get code run as SYSTEM.
        $trust = @(Find-ServiceTrustProblem -Path $InstallDir, $DataDir -Ancestors)
        $mine = @($trust | Where-Object Scope -eq 'tree')
        if ($mine.Count) { Fail 4 "Files the SYSTEM service uses can be changed by non-administrators: $(($mine | Select-Object -First 3 | ForEach-Object { "$($_.Path) ($($_.Problem))" }) -join '; ')" }
        $above = @($trust | Where-Object Scope -eq 'ancestor') | Select-Object -First 1
        if ($above) { Fail 4 "$($above.Path): $($above.Problem). A non-administrator could replace the folders below it, which the SYSTEM service uses. Restrict that folder's permissions, or choose another -InstallDir or -DataDir." }
        Ok "Installed to $InstallDir; config $installedConf; every file the service uses is admin-only"

        # Frame capture: part of the transaction (the previous folder is kept until the commit and put back on a
        # rollback). Not needed for collecting, so if it cannot be set up the install goes on without it: the
        # previous state is restored, it is reported, and the dashboard and manifest say what is really there.
        $pmRecord = $null
        $committed = Get-PresentMonCopyRecord -Settings $(if ($manifest) { $manifest.settings })
        $prevRecord = if ($committed -isnot [string]) { $committed } else { $null }
        try {
            $transaction.FrameCapture = $null
            $step = Update-FrameCaptureCopy -InstallRoot $InstallRoot -Enable $usePresentMon -Existing $pmExisting -DownloadDirectory (Join-Path $stage 'dl') -Committed $committed
            $transaction.FrameCapture = $step
            $pmRecord = $step.Record
            if ($step.Message) { Ok "PresentMon$(if ($pmUse) { " for $pmUse" }): $($step.Message)" }
        } catch {
            $err = $_.Exception.Message
            $pmDir = Get-FrameCaptureDirectory -InstallRoot $InstallRoot
            # Whatever the step did is undone at once; the step object is lost with the exception, so from the folders.
            try {
                if (Test-Path -LiteralPath "$pmDir.previous") {
                    if (Test-Path -LiteralPath $pmDir) { Remove-SafePath -Path $pmDir -Under @($InstallRoot) }
                    [IO.Directory]::Move("$pmDir.previous", $pmDir)
                } elseif (-not $pmInstalled -and (Test-Path -LiteralPath $pmDir)) { Remove-SafePath -Path $pmDir -Under @($InstallRoot) }
            } catch { Write-Warning "Could not restore ${pmDir}: $($_.Exception.Message)" }
            $pmRecord = if ((Test-Path -LiteralPath (Join-Path $pmDir 'PresentMon.exe')) -and $prevRecord) { $prevRecord } else { $null }
            Write-Warning "PresentMon$(if ($pmUse) { " for $pmUse" }) was not $(if ($usePresentMon) { 'set up' } else { 'removed' }): $err. $(if ($pmRecord) { 'The previous copy stays in use.' } elseif ($usePresentMon) { "$(@(if ($useGames) { 'There are no game FPS and frame times' }; if ($useCapture) { 'benchmarks have no exact FPS' }) -join ', and ') until it is: run again to retry." })"
        }
        $exactColumns = ($useCapture -and [bool]$pmRecord) -or $wasCapture
        if ($exactColumns -ne ($useCapture -or $wasCapture)) { & $newDashboard $exactColumns; Info 'Dashboard generated again, without the exact benchmark columns (no frame capture)' }
        if ($SensorSource) {
            # What there is to choose from, for the settings window: of the dashboard as it is now.
            Copy-Item -LiteralPath $dashArgs.CatalogPath $installedCatalog -Force
            Protect-ServiceFile -Path $installedCatalog
        }

        # The app: the same step as the collector's, in <InstallRoot>\app, whether or not the tray is used (setup is in it too).
        if ($appPlan.Action -eq 'install' -or $appPlan.Recovery.Action -in 'drop-previous', 'restore-previous') {
            # Windows does not rename a folder while a program in it runs. The tray is started again after the commit, or by the rollback.
            if ($appPlan.Action -eq 'install' -or $appPlan.Recovery.Action -eq 'restore-previous') { $null = Stop-TrayProcess -AppDir $appPlan.Directory }
            try { $transaction.App = Update-CollectorFolder -InstallDir $InstallRoot -Staged $appStaged -RecordedSha256 $appPlan.RecordedSha256 -Kind app }
            catch {
                if ($_.Exception.Data['CollectorStep']) { $transaction.App = $_.Exception.Data['CollectorStep'] }      # as for the collector: the rollback must know
                throw
            }
            if ($transaction.App.Message) { Info "App: $($transaction.App.Message)" }
            if ($appStaged) {
                $appStaged = $null        # moved into place: it is the app folder now
                $placed = Get-CollectorPackageState -Path $appPlan.Directory -Kind app
                if ($placed.Problem -or $placed.ManifestSha256 -ne $appPlan.Check.ManifestSha256) { Fail 4 "The app in $($appPlan.Directory) is not the package that was checked: $(if ($placed.Problem) { $placed.Problem } else { 'its manifest changed' })." }
                Ok "Installed the app ($($appPlan.Check.Manifest.version)+$($appPlan.Check.Manifest.commit)) in $($appPlan.Directory)$(if ($transaction.App.State -eq 'replaced') { ' (the previous one is kept until the install is committed)' })"
            }
        }

        # The app's settings window and the tray run the installer elevated from its setup folder: <InstallRoot>\setup, which only
        # administrators can change, refreshed with this package when it runs from elsewhere (a download, a repository checkout).
        # From an installed package it is the package's own folder: Windows Installer keeps it up to date.
        if ($package.IsPackage) { $setupDir = $package.Folder }
        elseif ($Tray -or $appPlan.Action -ne 'none') {
            $transaction.SetupFolder = Update-SetupFolder -Source $PSScriptRoot -InstallRoot $InstallRoot -DataRoot $DataRoot -App $(if ($appPlan.Action -ne 'none') { $appPlan.Directory })
            $setupDir = $transaction.SetupFolder.Directory
            if ($transaction.SetupFolder.Changed) { Ok "Installer for the settings: $setupDir (copied from $PSScriptRoot)" }
        }

        if ($Tray) {
            # Nothing privileged: public files only (users read, administrators change), and the PC's startup entry
            # (below) or a task that starts the tray as that user, not elevated. docs/tray-design.md.
            Import-Module (Join-Path $Scripts 'Tray.psm1') -Force
            foreach ($dir in $StatusDir, $TrayDir) { $why = New-PublicReadDirectory -Path $dir; if ($why) { Fail 4 "Cannot prepare ${dir}: $why" } }
            $trayScripts = 'Start-Tray.ps1', 'Tray.psm1', 'Set-Collection.ps1', 'Invoke-TrayBenchmark.ps1', 'Invoke-TrayExport.ps1', 'Wtf.Common.psm1', 'HWiNFO.psm1'
            foreach ($f in @($trayScripts) + 'tray.json') {
                $tf = Join-Path $TrayDir $f
                $transaction.TrayFiles[$tf] = if (Test-Path -LiteralPath $tf) { [IO.File]::ReadAllText($tf) } else { $null }
            }
            foreach ($f in $trayScripts) { Write-PublicReadFile -Path (Join-Path $TrayDir $f) -Content ([IO.File]::ReadAllText((Join-Path $Scripts $f))) }
            # Local: links to the Grafana installed here. Remote: only the link the user gave, as given; one built from the
            # Grafana address can fail in a browser (a proxy, a sign-in that is refused), so none is guessed.
            $grafanaBase = if ($stack) { "$($stack.GrafanaUrl)".TrimEnd('/') } else { $null }
            $dashLink = $null; $caseLink = $null
            if ($grafanaBase) {
                $opens = if ($firstKind -eq 'Canvas' -and -not (Test-Path -LiteralPath $canvasFile) -and (& $madeNow 'Full')) { 'Full' } else { $firstKind }
                $dashLink = if ($opens) { "$grafanaBase/d/$($dashUids[$opens])" } else { "$grafanaBase/" }
                if ($CaseDisplay -ne 'None') { $caseLink = "$grafanaBase/d/wintelefluxana-case?kiosk&autofitpanels" }
            } elseif ($DashboardLink) { $dashLink = Protect-Url $DashboardLink }
            if ($prevKioskUrl) { $caseLink = $prevKioskUrl }
            $ivSec = if ($Interval -match '^(\d+)s$') { [int]$Matches[1] } elseif ($Interval -match '^(\d+)m$') { 60 * [int]$Matches[1] } else { 1 }
            # Plain variables, not $(if ...) inline: with no output, Windows PowerShell 5.1 writes {} instead of null.
            $trayJson = [ordered]@{ version = Get-WtfVersion; dashboardUrl = $dashLink; caseDisplayUrl = $caseLink; remote = [bool](-not $stack)
                statusFile = (Join-Path $StatusDir 'collector.json'); setupDir = $setupDir; serviceName = $ServiceName; intervalSeconds = [math]::Max(1, $ivSec)
                # 2.0: whose readings, and which kinds this PC gives none of, by fixed names (Get-SensorGap); the profile itself is administrators-only.
                sensorSource = "$SensorSource"; missingReadings = @(if ($SensorSource) { Get-SensorGap -SensorProfile $sensorProfile -NotCollected $choices.NotCollected })
                frameCapture = [bool]($useCapture -and $pmRecord)      # whether benchmarks capture frames: the program is there for the collector too
                # The PC's startup entry starts the app for everyone: whose tray it is, or * for every account.
                startFor = $(if ($usersGroup) { '*' } else { $trayUserSid }) }
            Write-PublicReadFile -Path (Join-Path $TrayDir 'tray.json') -Content ($trayJson | ConvertTo-Json)
            foreach ($dir in @($StatusDir, $TrayDir) + @(if ($appPlan.Action -ne 'none') { $appPlan.Directory })) { $why = Find-TrayPathProblem -Path $dir; if ($why) { Fail 4 "The tray's files must be changeable only by administrators: $why" } }
            $old = Get-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue
            $oldOurs = $TrayTask -in @(if ($manifest) { $manifest.scheduledTasks })
            if ($old -and -not $oldOurs -and $appPlan.Action -eq 'none') { Fail 6 "A scheduled task named '$TrayTask' exists and is not recorded as wintelefluxana's. Nothing was changed: remove it, or install without -Tray." }
            if ($old -and $oldOurs) { $transaction.TrayTaskXml = Export-ScheduledTask -TaskName $TrayTask }
            if ($appPlan.Action -ne 'none') {
                # The app starts from the PC's startup entry (below). The task of an earlier version goes, or it would start twice.
                if ($old -and $oldOurs) { $transaction.TrayTaskTouched = $true; Unregister-ScheduledTask -TaskName $TrayTask -Confirm:$false; Info "Removed the scheduled task '$TrayTask': the app starts from the PC's startup items" }
                elseif ($old) { Write-Warning "A scheduled task named '$TrayTask' exists and is not recorded as wintelefluxana's: it is left alone." }
            } else {
                $winPs = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
                $trayArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$(Join-Path $TrayDir 'Start-Tray.ps1')`""
                # No console window: -WindowStyle Hidden is ignored when Windows Terminal is the default terminal
                # (a visible tab, and closing it ends the tray). Windows' own conhost.exe --headless (Windows 10
                # 2004 and later) gives PowerShell a console without any window.
                $conhost = Join-Path ([Environment]::GetFolderPath('System')) 'conhost.exe'
                $trayAction = if ([Environment]::OSVersion.Version.Build -ge 19041 -and (Test-Path -LiteralPath $conhost)) { New-ScheduledTaskAction -Execute $conhost -Argument "--headless `"$winPs`" $trayArgs" }
                              else { New-ScheduledTaskAction -Execute $winPs -Argument $trayArgs }
                $task = New-ScheduledTask -Description 'wintelefluxana: the tray icon (collector health, dashboard links). Not elevated; exiting it stops nothing else.' `
                    -Action $trayAction `
                    -Trigger $(if ($usersGroup) { New-ScheduledTaskTrigger -AtLogOn } else { New-ScheduledTaskTrigger -AtLogOn -User $trayUserName }) `
                    -Principal $(if ($usersGroup) { New-ScheduledTaskPrincipal -GroupId $usersGroup -RunLevel Limited } else { New-ScheduledTaskPrincipal -UserId $trayUserName -LogonType Interactive -RunLevel Limited }) `
                    -Settings (New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -Disable:(-not $startWithWindows))
                $transaction.TrayTaskTouched = $true
                Register-ScheduledTask -TaskName $TrayTask -InputObject $task -Force | Out-Null
            }
            Ok "Tray prepared for $trayUserName ($(if ($startWithWindows) { "starts at $(if ($usersGroup) { 'each user''s' } else { 'their' }) sign-in, not elevated" } else { 'does not start with Windows' })); status in $StatusDir"
        }

        # How the app starts, both only while they are ours or not there (checked at the preflight, and read again now).
        $now = Get-StartupState -UserSid $startupUsers
        $nowOurs = Test-OwnExecutable -Path $now.Executable -Own $ownPrograms
        if ($wantStartup) {
            if ($now.Command -and -not $nowOurs) { Fail 6 "The startup entry 'wintelefluxana' of this PC now starts $($now.Command), not this install's program." }
            $transaction.Startup = $now
            Set-StartupEntry -Executable $appPlan.Executable
            # Turned off in Task Manager stays off, unless it was asked for now; an entry that is new starts on.
            if ($startupGiven -or -not $now.Command) { Clear-StartupDisabled -UserSid $startupUsers }
        } elseif ($nowOurs) {
            $transaction.Startup = $now
            Remove-StartupEntry; Clear-StartupDisabled -UserSid $startupUsers
            Info 'Removed the startup entry: the tray does not start with Windows'
        }
        $menuNow = Get-StartMenuEntry -Path $menuPath; $menuNowOurs = $menuNow -and (Test-OwnExecutable -Path $menuNow.Target -Own $ownPrograms)
        $menuRecord = $null
        if ($wantMenu -and (-not $menuNow -or $menuNowOurs)) {
            $transaction.StartMenu = @{ Was = $menuNow }
            Set-StartMenuEntry -Path $menuPath -Executable $appPlan.Executable
            $menuRecord = $menuPath
            Ok "In the Start menu: wintelefluxana ($menuPath)"
        } elseif ($menuNowOurs) { $transaction.StartMenu = @{ Was = $menuNow }; Restore-StartMenuEntry -Path $menuPath -Entry $null }      # the app it opens is not used any more

        if ($package.IsPackage) {
            # Retired with or without the tray, and only once the tray points at the package: at no point does it name a
            # folder that is gone. Moved aside now, put back on a rollback, deleted after the commit.
            $transaction.SetupFolder = Switch-SetupFolderToPackage -PackageFolder $package.Folder -InstallRoot $InstallRoot -DataRoot $DataRoot
            if ($transaction.SetupFolder.Changed) { Ok "The earlier installer in $($transaction.SetupFolder.Home) is replaced by the package in $($package.Folder)" }
            elseif ($transaction.SetupFolder.Kept) { Write-Warning "Left alone: $($transaction.SetupFolder.Kept)." }
        }

        $tgExe = Join-Path $InstallDir 'telegraf.exe'
        $binPath = "`"$tgExe`" --config `"$installedConf`" --service-name $ServiceName"
        if (-not $current) {
            $null = Invoke-Native 'sc.exe' @('create', $ServiceName, 'binPath=', $binPath, 'start=', 'delayed-auto', 'DisplayName=', 'wintelefluxana Telegraf') "Registering the $ServiceName service"
            $transaction.ServiceCreated = $true
        } else {
            $null = Invoke-Native 'sc.exe' @('config', $ServiceName, 'binPath=', $binPath, 'start=', 'delayed-auto', 'obj=', 'LocalSystem') "Updating the $ServiceName service"
        }
        $null = Invoke-Native 'sc.exe' @('description', $ServiceName, $(if ($SensorSource) { 'wintelefluxana: Windows / NVIDIA metrics to InfluxDB (Telegraf + Wtf.Collector).' } else { 'wintelefluxana: HWiNFO64 / Windows / NVIDIA metrics to InfluxDB (Telegraf).' })) 'Setting the service description'
        $null = Invoke-Native 'sc.exe' @('failure', $ServiceName, 'reset=', '86400', 'actions=', 'restart/10000/restart/10000/restart/60000') 'Setting restart-on-failure'
        $startedAt = [DateTime]::UtcNow
        # If Telegraf will not start, say why: its own errors from this start, not just "see the log".
        $whyNot = { $e = @(Get-TelegrafLogError -Path (Join-Path $DataDir 'logs\telegraf.log') -Since $startedAt.AddSeconds(-2) | Select-Object -Last 3 | ForEach-Object { $_ -replace '^\S+\s+E!\s+', '' })
                    if ($e.Count) { " Telegraf reported: $($e -join ' | ')" } else { " See $(Join-Path $DataDir 'logs\telegraf.log') and the System event log (Service Control Manager)." } }
        try { Start-Service -Name $ServiceName -ErrorAction Stop } catch { Start-Sleep -Seconds 2; Fail 4 "The $ServiceName service did not start: $($_.Exception.Message).$(& $whyNot)" }
        if (-not (Wait-ServiceRunning -Name $ServiceName -LogPath (Join-Path $DataDir 'logs\telegraf.log') -Since $startedAt)) { Fail 4 "The $ServiceName service stopped right after starting.$(& $whyNot)" }
        Ok "'$ServiceName' is running (delayed auto-start, restarts on failure)"

        # ========================================================== verify delivery
        if (-not $SkipVerify) {
            $timeout = if ($VerifyTimeoutSec -gt 0) { $VerifyTimeoutSec } else {
                $iv = if ($Interval -match '^(\d+)s$') { [int]$Matches[1] } elseif ($Interval -match '^(\d+)m$') { 60 * [int]$Matches[1] } else { 10 }
                [math]::Max(90, 6 * $iv) }
            Step "Verifying that new data reaches InfluxDB (up to $timeout s)"
            $delivery = 'unverified'; $deadline = $startedAt.AddSeconds($timeout); $health = $null
            $log = Join-Path $DataDir 'logs\telegraf.log'
            while ([DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Seconds 5
                if ((Get-Service -Name $ServiceName).Status -eq 'Stopped') { Fail 4 "The $ServiceName service stopped after starting.$(& $whyNot)" }
                $since = [int]([DateTime]::UtcNow - $startedAt).TotalSeconds + 1
                if ($canRead) {
                    try {
                        # Counts only when THIS service's own statistics (internal_gather, tagged wtf_collector by the
                        # generated config) show its sensor source gathering and arrived in InfluxDB: another collector
                        # on this PC cannot satisfy the check.
                        $q = Get-DeliveryCheckQuery -HostName $pcHost -Seconds $since -Source $(if ($SensorSource) { 'wtf' } else { 'hwinfo' })
                        $mk = Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Headers $readHeaders -Query $q.Marker
                        $gathered = 0; if ($mk.series -and $null -ne $mk.series[0].values[0][1]) { $gathered = [double]$mk.series[0].values[0][1] }
                        $r = Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Headers $readHeaders -Query $q.Data
                        $n = 0; if ($r.series) { $n = (@($r.series[0].values[0]) | Select-Object -Skip 1 | Where-Object { $_ } | Measure-Object -Sum).Sum }
                        # 2.0: the collector's own health line is there even when it reads nothing, so it must also say that it wrote readings.
                        if ($SensorSource) { $health = ConvertFrom-CollectorHealth (Invoke-InfluxQL -Url $InfluxUrl -Database $Database -Headers $readHeaders -Query $q.Health) }
                        if ($gathered -gt 0 -and $n -gt 0 -and (-not $SensorSource -or ($health -and $health.Written -gt 0))) { $delivery = 'verified'; Ok "$(if ($SensorSource) { "The collector gathered $gathered readings" } else { "This service's HWiNFO plugin gathered $gathered readings" }), and $n new $(if ($SensorSource -eq 'lhm') { 'sensor' } else { 'HWiNFO' }) values from $pcHost are in InfluxDB"; break }
                    } catch { Write-Verbose "Verification query failed (will retry): $_" }
                }
                # Only this start's errors: the log survives upgrades, and old write errors must not roll back a working install.
                $errs = @(Get-TelegrafLogError -Path $log -Since $startedAt.AddSeconds(-2) -Plugin 'outputs.')
                if ($errs.Count -ge 2) { Fail 4 "Telegraf cannot write to InfluxDB: $(($errs | Select-Object -Last 1) -replace '^\S+\s+E!\s+', '')" }
                if (-not $canRead -and ([DateTime]::UtcNow - $startedAt).TotalSeconds -ge [math]::Min($timeout, 40)) { break }
            }
            if ($canRead -and $delivery -ne 'verified') { Fail 4 "$(if ($SensorSource) { Get-CollectorDeliveryProblem -Health $health -Source $SensorSource -HostName $pcHost -Seconds $timeout -Log $log } else { "No new HWiNFO data from $pcHost reached InfluxDB within $timeout s. Check HWiNFO (shared memory on) and $log." })" }
            if ($delivery -eq 'unverified') { Write-Warning 'Delivery NOT verified (no read access). Telegraf logged no write errors; check Grafana in a minute.' }
        }
        # The ownership record is part of the transaction: if it cannot be written, the install rolls back.
        $svcList = @([ordered]@{ name = $ServiceName; binary = (Join-Path $InstallDir 'telegraf.exe') })
        $tasks = @(); $rules = @(); $deps = [ordered]@{ telegraf = $TelegrafVersion }
        if ($SensorSource) { if ($collectorInfo) { $deps.'wtf-collector' = "$($collectorInfo.version)+$($collectorInfo.commit)" } }   # verified at the preflight; what this install put in place (or kept)
        else { $deps.'hwinfo-telegraf-plugin' = (Get-WtfDependency 'hwinfo-telegraf-plugin').version }
        if ($appPlan.Check) { $deps.'wtf-app' = "$($appPlan.Check.Manifest.version)+$($appPlan.Check.Manifest.commit)" }
        if ($stack) {
            $tasks = @($stack.InfluxTask, $stack.GrafanaTask)
            if ($stack.FirewallRule) { $rules = @($stack.FirewallRule) }
            $deps.influxdb = (Get-WtfDependency influxdb).version; $deps.grafana = (Get-WtfDependency grafana).version
        }
        # HWiNFO that this installer installed (WinGet), kept across upgrades: only that copy can be offered for removal by uninstall.
        # The evidence is the uninstall entry that appeared during the install (key, folder, version); the uninstaller offers
        # removal only while all three are unchanged. Nothing is inferred from names or from what an earlier version logged.
        $hwInstalled = if ($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['hwinfoInstalled']) { $manifest.settings.hwinfoInstalled }
                       elseif ($keptRecord -and $keptRecord.PSObject.Properties['hwinfo']) { $keptRecord.hwinfo } else { $null }     # an uninstall that could not remove it
        if ($hwinfoSetup -and @($hwinfoSetup.Changes | Where-Object { "$_" -like 'installed HWiNFO with WinGet*' }).Count) {
            $e = if ($hwinfoSetup.PSObject.Properties['Installed']) { $hwinfoSetup.Installed } else { $null }
            $hwInstalled = if ($e) { [ordered]@{ id = 'REALiX.HWiNFO'; key = $e.Key; installLocation = $e.InstallLocation; version = $e.Version; recordedAt = [DateTime]::UtcNow.ToString('o') } } else { $null }
            if (-not $e) { Info 'Could not tell which uninstall entry the HWiNFO install added, so the uninstaller will not offer to remove HWiNFO (remove it in Settings > Apps if you want).' }
        }
        # The same for a PawnIO driver this installer installed.
        $pawnInstalled = if ($manifest -and $manifest.settings -and $manifest.settings.PSObject.Properties['pawnIOInstalled']) { $manifest.settings.pawnIOInstalled }
                         elseif ($keptRecord -and $keptRecord.PSObject.Properties['pawnio']) { $keptRecord.pawnio } else { $null }
        if ($pawnOffer -and $pawnOffer.Installed) { $e = $pawnOffer.Installed; $pawnInstalled = [ordered]@{ id = 'namazso.PawnIO'; key = $e.Key; installLocation = $e.InstallLocation; version = $e.Version; recordedAt = [DateTime]::UtcNow.ToString('o') } }
        $captureRecord = $null; if ($useCapture) { $captureRecord = $pmRecord }
        $settings = [ordered]@{ influxUrl = $(if ($Local) { $null } else { $InfluxUrl }); influxVersion = "$major"; database = $Database; username = $Username; organization = $Organization
            interval = $Interval; hwinfoInterval = $HwinfoInterval; bufferLimit = $BufferLimit; diskBuffer = [bool]$DiskBuffer; services = @($Services)
            sensorSource = $SensorSource      # 2.0: 'lhm' or 'hwinfo' (Wtf.Collector via execd); '' is the 1.x hwinfo-telegraf-plugin
            # The collector in place: what a plain -Upgrade keeps (it must still match manifestSha256) and how it was trusted
            # ('pinned', 'signed' or 'untrusted': a development build installed with -AllowUntrustedCollector).
            collector = $(if ($SensorSource -and $collectorCheck) { [ordered]@{ path = $collectorDir; version = "$($collectorInfo.version)"; commit = "$($collectorInfo.commit)"; manifestSha256 = $collectorCheck.ManifestSha256; trust = $collectorCheck.Trust } } else { $null })
            allowUntrustedCollector = [bool]$AllowUntrustedCollector     # this run's opt-in (not carried over by -Upgrade)
            # The app in place (the tray and the setup window), as for the collector. One that is not used stays recorded: uninstall removes it.
            app = $(if ($appPlan.Check) { [ordered]@{ path = $appPlan.Directory; version = "$($appPlan.Check.Manifest.version)"; commit = "$($appPlan.Check.Manifest.commit)"; manifestSha256 = $appPlan.Check.ManifestSha256; trust = $appPlan.Check.Trust } }
                    else { $appPlan.Recorded })
            allowUntrustedApp = [bool]$AllowUntrustedApp
            dashboardTitle = $DashboardTitle; grafanaDatasource = $GrafanaDatasource; dashboardUid = $DashboardUid; serviceName = $ServiceName
            installDir = $InstallDir; dataDir = $DataDir; caCertificate = $(if ($CaCertificate) { $caInstalled } else { $null }); wireView = [bool]$WireView; presentMon = [bool]$PresentMon
            gameReadings = $gameChoice      # source lhm: 'on' or 'off', whether the collector gets the games' readings with PresentMon; $null: never chosen
            presentMonCopy = $pmRecord      # the PresentMon copy in place: path, version, sha256, source ('download' or the copy on this PC); $null: none
            frameCapture = $captureRecord   # the same when benchmarks capture with it; $null: they do not
            frameCaptureChoice = $(if ($useCapture) { 'on' } else { 'off' })      # what was chosen: kept by upgrades, so off stays off
            exactColumns = $exactColumns                                          # the dashboard keeps the exact benchmark columns once capture was set up
            retentionDays = $RetentionDays; caseDisplay = $CaseDisplay; dashboards = @(if ($dashChoice.Names.Count) { $dashChoice.Names } else { 'None' }); firstDashboard = $FirstDashboard; dashboardsToRemove = @($dashDropped | Where-Object { $_ -ne 'AllPCs' }); grafanaLan = [bool]($GrafanaLan -and $Local); grafanaAnonymous = [bool]($GrafanaAnonymous -and $Local); outageMinutes = $OutageMinutes; noConfigWatch = [bool]$NoConfigWatch
            hwinfoChanges = @(if ($hwinfoSetup) { $hwinfoSetup.Changes }); hwinfoInstalled = $hwInstalled; hwinfoSettingsBackup = $(if ($hwinfoSetup) { $hwinfoSetup.Backup })
            pawnIOInstalled = $pawnInstalled; pawnIODeclined = [bool]($pawnOffer -and $pawnOffer.Declined)      # a no is not asked about again
            # Recorded for reference only: -Upgrade moves to the pinned Telegraf unless -TelegrafVersion is given again.
            telegrafVersion = $TelegrafVersion }
        if ($SensorSource) {
            # Which generation the installed profile and dashboard are, and where the 1.x history is (New-UpgradeHistory).
            $history = $null
            if ($dashPlan.From1x) { $history = New-UpgradeHistory -Manifest $manifest -HostName $pcHost -ProfileCopy "$kept1x" }
            elseif ($manifest -and $manifest.settings.PSObject.Properties['upgradedFrom1x']) { $history = $manifest.settings.upgradedFrom1x }
            $settings.hardwareProfileSchema = 2; $settings.upgradedFrom1x = $history
        }
        if ($Tray -and $appPlan.Action -eq 'none') { $tasks = @($tasks) + $TrayTask }
        $settings.tray = [bool]$Tray; $settings.trayUser = $trayUserSid; $settings.trayAllUsers = [bool]($Tray -and $TrayAllUsers); $settings.resumeAfterRestart = [bool]$ResumeAfterRestart
        $settings.trayStartup = $(if ($Tray) { [bool]$startWithWindows } else { $null })      # a tray that is added later starts with Windows
        $settings.keepLocalStack = [bool]($oldStack -and -not $oldStack.Remove)
        $settings.grafanaUrl = $(if ($Local -or -not $GrafanaUrl -or "$(try { ([uri]$GrafanaUrl).UserInfo } catch { 'x' })") { $null } else { $GrafanaUrl })   # never one with a user name or password in it
        $settings.dashboardLink = $(if ($Local -or -not $DashboardLink -or "$(try { ([uri]$DashboardLink).UserInfo } catch { 'x' })") { $null } else { $DashboardLink })
        $settings.pcId = $pc.Id; $settings.pcName = $(if ($pc.Chosen) { $pc.Chosen } else { $null })      # whose name it is, and whether it was chosen ($null: Windows' own)
        $settings.noKioskLink = [bool]$NoKioskLink; $settings.kioskUrl = $prevKioskUrl      # a new link is recorded after the commit
        $paths = @{ installRoot = $InstallRoot; dataRoot = $DataRoot; installDir = $InstallDir; dataDir = $DataDir; config = $installedConf }
        if ($Tray) { $paths.trayDir = $TrayDir; $paths.statusDir = $StatusDir }
        if ($appPlan.Check -or $appPlan.Recorded) { $paths.appDir = $appPlan.Directory }
        if ($menuRecord) { $paths.startMenu = $menuRecord }
        if ($stack) { $paths.localInfluxDb = $stack.InfluxHome; $paths.localGrafana = $stack.GrafanaHome; $paths.localData = $stack.DataRoot }
        if ($oldStack) {
            $tasks = @($tasks) + $oldStack.Tasks; $rules = @($rules) + $oldStack.Rules
            $paths.localInfluxDb = $oldStack.InfluxHome; $paths.localGrafana = $oldStack.GrafanaHome; $paths.localData = $oldStack.DataRoot
        }
        $m = New-WtfManifest -Mode $(if ($Local) { 'local' } else { 'remote' }) -Paths $paths -Services $svcList -ScheduledTasks $tasks -FirewallRules $rules `
            -Dependencies $deps -ManagedFiles @((Join-Path $InstallDir 'telegraf.exe'), $(if ($SensorSource) { $collectorDir } else { (Join-Path $InstallDir 'hwinfo-telegraf-plugin.exe') }), $installedConf, (Join-Path $DataDir 'hardware-profile.json') + @(if ($kept1x) { $kept1x }) + @(if ($paths.appDir) { $paths.appDir })) `
            -DashboardUid $DashboardUid -Settings $settings -Previous $manifest -InstalledFromPackage $package.IsPackage
        $transaction.ManifestWritten = $true      # set first: a half-finished write must be undone too
        Write-WtfManifest -Manifest $m -Path $ManifestPath -BackupPath $(if ($transaction.ManifestExisted) { $transaction.ManifestBackup })
        Ok "Recorded the installation in $ManifestPath"
        $transaction.Committed = $true
        try { Set-WtfPendingPc } catch { Write-Warning "Could not remove the ID kept for another try of this install: $_" }
        if ($keptRecord) {
            # Everything it recorded now belongs to this install (its manifest, or the folders uninstall finds again).
            try { Remove-Item -LiteralPath (Get-KeptRecordPath -DataRoot $DataRoot) -Force; Info 'Took over what an earlier uninstall kept' } catch { Write-Warning "Could not delete the record of what an earlier uninstall kept: $_" }
        }
        if ($stackTx.Tx) { try { Complete-LocalStack $stackTx.Tx } catch { Write-Warning "Could not remove the previous local InfluxDB/Grafana files kept for a rollback: $_" } }
        if ($transaction.SetupFolder) { try { Complete-SetupFolderUpdate -Step $transaction.SetupFolder -InstallRoot $InstallRoot } catch { Write-Warning "Could not remove the previous setup folder kept for a rollback: $_" } }
        if ($transaction.FrameCapture) { try { Complete-FrameCaptureUpdate -Step $transaction.FrameCapture -InstallRoot $InstallRoot } catch { Write-Warning "Could not remove the previous frame capture folder kept for a rollback: $_" } }
        if ($transaction.Collector) { try { Complete-CollectorUpdate -Step $transaction.Collector } catch { Write-Warning "Could not remove the previous collector folder kept for a rollback ($($transaction.Collector.PreviousDirectory)): $_ The next install or upgrade deletes it." } }
        if ($transaction.App) { try { Complete-CollectorUpdate -Step $transaction.App } catch { Write-Warning "Could not remove the previous app folder kept for a rollback ($($transaction.App.PreviousDirectory)): $_ The next install or upgrade deletes it." } }
        if ($oldStack -and $oldStack.Remove) {
            # After the commit: the new install works without them. A failure leaves them recorded in the
            # manifest, so .\uninstall.ps1 (or this upgrade again) can finish the job.
            Step 'Removing the local InfluxDB and Grafana'
            try {
                Remove-LocalStack -Tasks $oldStack.Tasks -FirewallRules $oldStack.Rules -ProgramFolders @($oldStack.InfluxHome, $oldStack.GrafanaHome) -InstallRoot $InstallRoot
                $m.scheduledTasks = @(@($m.scheduledTasks) | Where-Object { $_ -notin $oldStack.Tasks })
                $m.firewallRules = @(@($m.firewallRules) | Where-Object { $_ -notin $oldStack.Rules })
                foreach ($k in 'localInfluxDb', 'localGrafana', 'localData') { $m.paths.Remove($k) }
                $m.settings.keepLocalStack = $false
                Write-WtfManifest -Manifest $m -Path $ManifestPath
                Ok 'Removed the local InfluxDB and Grafana'
                if ($oldStack.DataRoot -and (Test-Path -LiteralPath $oldStack.DataRoot)) { Info "Their data is still in $($oldStack.DataRoot): delete it when you no longer need the history collected on this PC." }
            } catch { Write-Warning "The new install works, but the local InfluxDB and Grafana could not be removed completely: $_ They are still recorded: run .\uninstall.ps1 later, or this upgrade again." }
        }
        Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue
    } catch {
        $failure = $_
        if ($transaction -and -not $transaction.Committed) {
            Write-Host ''; Write-Host '==> Rolling back' -ForegroundColor Yellow
            $rbErrors = @()
            try { if (Get-Service -Name $ServiceName -ErrorAction SilentlyContinue) { Stop-Service -Name $ServiceName -Force -ErrorAction Stop } } catch { $rbErrors += "stop ${ServiceName}: $_" }
            try {
                if ($transaction.ServiceCreated) { $null = Invoke-Native 'sc.exe' @('delete', $ServiceName) 'Removing the new service' -Quiet; Info "Removed the new '$ServiceName' service" }
                elseif ($transaction.Previous) {
                    # Binary, start mode, delayed start, account, description and recovery actions; then re-read
                    # and report anything that still differs instead of claiming a clean rollback.
                    $diff = @(Restore-ServiceConfig -Previous $transaction.Previous)
                    if ($diff.Count) { $rbErrors += "service settings not fully restored: $($diff -join '; ')" }
                    else { Info "Restored the '$ServiceName' service settings (binary, start mode, account, description, recovery actions)" }
                }
            } catch { $rbErrors += "service: $_" }
            try { if ($transaction.SetupFolder) { Undo-SetupFolderUpdate -Step $transaction.SetupFolder -InstallRoot $InstallRoot; Info 'Restored the setup folder' } } catch { $rbErrors += "setup folder: $_" }
            try { if ($transaction.FrameCapture) { Undo-FrameCaptureUpdate -Step $transaction.FrameCapture -InstallRoot $InstallRoot; Info 'Restored the frame capture folder' } } catch { $rbErrors += "frame capture: $_" }
            try {
                # Only what this run changed: a replaced collector comes back, one this run installed goes, a kept one stays.
                if ($transaction.Collector) {
                    $was = $transaction.Collector.State
                    Undo-CollectorUpdate -Step $transaction.Collector
                    if ($was -eq 'replaced') { Info 'Restored the previous collector folder' } elseif ($was -eq 'installed') { Info 'Removed the collector folder this install added' }
                }
                if ($collectorStaged -and (Test-Path -LiteralPath $collectorStaged)) { Remove-SafePath -Path $collectorStaged -Under @($InstallRoot); $collectorStaged = $null }
            } catch { $rbErrors += "collector: $_" }
            try {
                if ($transaction.App) {
                    $was = $transaction.App.State
                    if ($was -in 'replaced', 'installed') { $null = Stop-TrayProcess -AppDir $appPlan.Directory }      # one a sign-in started meanwhile
                    Undo-CollectorUpdate -Step $transaction.App
                    if ($was -eq 'replaced') { Info 'Restored the previous app folder' } elseif ($was -eq 'installed') { Info 'Removed the app folder this install added' }
                }
                if ($appStaged -and (Test-Path -LiteralPath $appStaged)) { Remove-SafePath -Path $appStaged -Under @($InstallRoot); $appStaged = $null }
            } catch { $rbErrors += "app: $_" }
            try {
                if ($transaction.Backup) {
                    foreach ($f in Get-ChildItem -LiteralPath $transaction.Backup -File) {
                        $dest = if ($f.Name -like '*.exe' -or $f.Name -in $ServiceScripts) { Join-Path $InstallDir $f.Name } else { Join-Path $DataDir $f.Name }
                        if ($f.Name -like '*.exe' -and (Test-Path -LiteralPath $dest) -and (Get-FileHash -LiteralPath $dest).Hash -eq (Get-FileHash -LiteralPath $f.FullName).Hash) { continue }      # not replaced yet: nothing to put back, and it may be in use
                        if ($f.Name -like '*.exe') { $null = Wait-FileFree -Path $dest }
                        if ($f.Name -eq 'telegraf.conf') { Write-RestrictedFile -Path $dest -Content ([IO.File]::ReadAllText($f.FullName)) } else { Copy-Item -LiteralPath $f.FullName $dest -Force }
                    }
                    Info "Restored files from $($transaction.Backup)"
                }
                # Files this run added (nothing to restore them to) are removed, then folders it created.
                foreach ($tf in $targetFiles) { if ($tf -notin $existingFiles -and (Test-Path -LiteralPath $tf)) { Remove-Item -LiteralPath $tf -Force } }
                if (-not $transaction.InstallDirExisted -and (Test-Path -LiteralPath $InstallDir)) { Remove-SafePath -Path $InstallDir -Under $InstallRoot }
                if (-not $transaction.InstallRootExisted -and (Test-Path -LiteralPath $InstallRoot) -and -not @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count) { Remove-Item -LiteralPath $InstallRoot -Force }
            } catch { $rbErrors += "files: $_" }
            try {
                if ($transaction.TrayTaskTouched) {
                    if ($transaction.TrayTaskXml) { Register-ScheduledTask -TaskName $TrayTask -Xml $transaction.TrayTaskXml -Force | Out-Null }
                    elseif (Get-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $TrayTask -Confirm:$false }
                }
                foreach ($tf in @($transaction.TrayFiles.Keys)) {
                    if ($null -ne $transaction.TrayFiles[$tf]) { Write-PublicReadFile -Path $tf -Content $transaction.TrayFiles[$tf] }
                    elseif (Test-Path -LiteralPath $tf) { Remove-Item -LiteralPath $tf -Force }
                }
                if (-not $transaction.TrayDirExisted -and (Test-Path -LiteralPath $TrayDir)) { Remove-SafePath -Path $TrayDir -Under $InstallRoot }
                if (-not $transaction.StatusDirExisted -and (Test-Path -LiteralPath $StatusDir)) { Remove-SafePath -Path $StatusDir -Under $DataRoot }
            } catch { $rbErrors += "tray: $_" }
            try { if ($transaction.PcName) { Set-WtfChosenName $transaction.PcName.Was } } catch { $rbErrors += "the recorded PC name: $_" }
            try { if ($transaction.Startup) { Restore-StartupState -State $transaction.Startup; Info 'Restored the startup entry' } } catch { $rbErrors += "startup entry: $_" }
            try { if ($transaction.StartMenu) { Restore-StartMenuEntry -Path $menuPath -Entry $transaction.StartMenu.Was; Info 'Restored the Start menu entry' } } catch { $rbErrors += "Start menu: $_" }
            # Last, with its files and what starts it back: the trays that ran before this run. Not part of the rollback's result: collection does not need them.
            if ($transaction.TraySessions.Count) {
                try {
                    $how = if ($transaction.App -and (Test-Path -LiteralPath $appPlan.Executable)) { @{ Executable = $appPlan.Executable } } elseif (Get-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue) { @{ TaskName = $TrayTask } } elseif (Test-Path -LiteralPath $appPlan.Executable) { @{ Executable = $appPlan.Executable } }
                    if ($how) {
                        $t = Get-TrayStartText -Result (Start-InstalledTray @how -TrayDir $TrayDir -AppDir $appPlan.Directory -SessionId $transaction.TraySessions) -Startup $(if ($startupOurs -or $transaction.TrayTaskXml -or $how.TaskName) { 'on' } else { 'off' }) -App ([bool]$menuOurs)
                        if ($t.Ok) { Info "The previous version is back. $($t.Text)" } else { Write-Warning "The previous version is back. $($t.Text)" }
                    }
                } catch { Write-Warning "The previous tray was not started again: $($_.Exception.Message)" }
            }
            try {
                # Only if this run wrote it: an older .previous from an earlier upgrade must not replace a good manifest.
                if ($transaction.ManifestWritten) {
                    if ($transaction.ManifestExisted) { Write-RestrictedFile -Path $ManifestPath -Content ([IO.File]::ReadAllText($transaction.ManifestBackup)); Info 'Restored the previous installation record' }
                    elseif (Test-Path -LiteralPath $ManifestPath) { Remove-Item -LiteralPath $ManifestPath -Force }
                }
            } catch { $rbErrors += "manifest: $_" }
            try { if ($transaction.Previous -and $transaction.Previous.State -eq 'Running') { Start-Service -Name $ServiceName; Info "Restarted the previous '$ServiceName'" } } catch { $rbErrors += "restart: $_" }
            try { if ($transaction.LegacyStopped) { Start-Service -Name $LegacyName; Info "Restarted the old 'telegraf' service" } } catch { $rbErrors += "legacy: $_" }
            if ($rbErrors) {
                $rbErrors | ForEach-Object { Write-Warning "Rollback: $_" }
                Fail 5 "$($failure.Exception.Message) The rollback was incomplete; see the warnings above. Backup: $($transaction.Backup). Record of this attempt: $journalPath"
            }
            if ($journalPath) { Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue }
            $code = $failure.Exception.Data['ExitCode']; if (-not $code -or $code -lt 4) { $code = 4 }
            Fail $code "$($failure.Exception.Message) (rolled back to the previous state)"
        }
        throw
    } finally {
        if ($stage) { try { Remove-SafePath -Path $stage -Under $DataRoot } catch { Write-Warning "Could not remove the staging folder ${stage}: $_" } }
        # A collector staging folder that was never moved into place (the install failed before, or was refused): only it is deleted.
        if ($collectorStaged -and (Test-Path -LiteralPath $collectorStaged)) {
            try { Remove-SafePath -Path $collectorStaged -Under @($InstallRoot) } catch { Write-Warning "Could not remove the collector staging folder ${collectorStaged}: $_ The next install deletes it." }
        }
        if (-not $installRootExisted -and -not ($transaction -and $transaction.Committed) -and (Test-Path -LiteralPath $InstallRoot) -and -not @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count) {
            try { Remove-Item -LiteralPath $InstallRoot -Force } catch { Write-Verbose "Left the empty $InstallRoot in place: $_" }
        }
    }

    # ============================================================== after commit: cleanup and dashboard
    # The install is committed and working: failures from here on are warnings, never a rollback.
    function Invoke-PostCommit([string]$What, [scriptblock]$Body) {
        try { & $Body } catch { Write-Warning "$What failed: $($_.Exception.Message). The installation itself is complete and working." }
    }
    if ($legacy) { Invoke-PostCommit "Removing the old 'telegraf' service" {
        Step "Removing the old 'telegraf' service"
        $legacyDir = Split-Path -Parent $legacyConf
        $lb = (New-RestrictedDirectory -Path (Join-Path $DataDir ('backups\legacy-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss')))).FullName
        Copy-Item -LiteralPath $legacyConf (Join-Path $lb 'telegraf.conf')
        $null = Invoke-Native 'sc.exe' @('delete', $LegacyName) "Removing the old 'telegraf' service"
        Ok "Removed service 'telegraf' (its config is kept in $lb)"
        $known = '^(telegraf\.exe|hwinfo-telegraf-plugin\.exe|telegraf\.conf(\.bak-\d{8}-\d{6})?|telegraf(\.\d{4}-\d{2}-\d{2}-\d+)?\.log(\.\d+)?)$'
        $others = @(Get-ChildItem -LiteralPath $legacyDir -Force | Where-Object { $_.Name -notmatch $known })
        if ($others.Count) { Info "Left $legacyDir in place: it contains files wintelefluxana did not create ($(($others | Select-Object -First 3 -ExpandProperty Name) -join ', '))." }
        elseif (Test-SafeRemovalPath -Path $legacyDir) { Remove-SafePath -Path $legacyDir; Ok "Deleted $legacyDir" }
    } }

    if ($Tray -or $wasTray) { Invoke-PostCommit 'Tray' {
        $null = Stop-TrayProcess -TrayDir $TrayDir -AppDir $appPlan.Directory      # an older tray keeps running old code otherwise
        if ($Tray) {
            $app = $appPlan.Action -ne 'none'
            $startup = if (-not $startWithWindows) { 'off' } elseif ($app -and (Get-StartupState -UserSid $trayUserSid).Disabled) { 'disabled' } else { 'on' }
            # For whom it starts with Windows, and wherever one ran before this install ended it.
            $who = @{ SessionId = $transaction.TraySessions; Everyone = $startup -eq 'on' -and [bool]$usersGroup; UserSid = @(if ($startup -eq 'on' -and $trayUserSid) { $trayUserSid }) }
            $how = if ($app) { @{ Executable = $appPlan.Executable } } else { @{ TaskName = $TrayTask } }
            $t = Get-TrayStartText -Result $(if ($startup -eq 'on' -or $transaction.TraySessions.Count) { Start-InstalledTray @how @who -TrayDir $TrayDir -AppDir $appPlan.Directory }) -Startup $startup -App ([bool]$menuRecord)
            if ($t.Ok) { Ok $t.Text } else { Write-Warning $t.Text }
        } else {
            if ($TrayTask -in @($manifest.scheduledTasks) -and (Get-ScheduledTask -TaskName $TrayTask -ErrorAction SilentlyContinue)) { Unregister-ScheduledTask -TaskName $TrayTask -Confirm:$false }
            foreach ($x in @(@($TrayDir, $InstallRoot), @($StatusDir, $DataRoot))) { if (Test-Path -LiteralPath $x[0]) { Remove-SafePath -Path $x[0] -Under $x[1] } }
            Ok 'Removed the tray'
        }
    } }

    Invoke-PostCommit 'Pruning old backups' {
        # The last 3 backups; the program files (~350 MB each) only in the newest.
        $null = Invoke-BackupPrune -BackupsDir (Join-Path $DataDir 'backups')
    }

    $dashFile = Join-Path $genDir 'dashboard.json'
    # Grafana as the install itself may use it: the local Grafana's own token, or the checked remote connection.
    $installGrafana = if ($stack -and $stack.GrafanaToken) { New-GrafanaConnection -Url $stack.GrafanaUrl -Root $stack.GrafanaUrl -Token $stack.GrafanaToken } elseif ($grafanaConn) { $grafanaConn } else { $null }
    Invoke-PostCommit 'Dashboard provisioning' { if ($stack) {
        # Grafana reloads a provisioned file when it changes, replacing edits saved in Grafana. So first compare the
        # dashboard in Grafana with the file it was loaded from (needs the install's token; without it, replaced as before).
        $update = if ($DashboardUpdate -eq 'Ask' -and $NonInteractive) { 'Copy' } else { $DashboardUpdate }
        $newFiles = @{ Full = $dashFile; Case = $caseFile; Canvas = $canvasFile; Phone = $phoneFile }
        if ($firstKind -in 'Canvas', 'Phone' -and -not (Test-Path -LiteralPath $newFiles[$firstKind]) -and -not (Test-Path -LiteralPath (Join-Path $stack.DashboardDir $dashFiles[$firstKind]))) {
            # Grafana's home names this file, and shows an error without it: until the overview can be made, the full dashboard stands there.
            $stand = if (Test-Path -LiteralPath $dashFile) { Get-Content -LiteralPath $dashFile -Raw -Encoding UTF8 | ConvertFrom-Json } else {
                [pscustomobject]@{ uid = ''; title = 'WTFA'; tags = @('wintelefluxana'); schemaVersion = 39; panels = @([pscustomobject]@{ id = 1; type = 'text'; title = ''; gridPos = [pscustomobject]@{ h = 6; w = 24; x = 0; y = 0 }
                    options = [pscustomobject]@{ mode = 'markdown'; content = 'This dashboard could not be made. In the tray, choose "Rescan hardware and refresh the dashboard", or upgrade WTFA.' } }) } }
            $stand.uid = $dashUids[$firstKind]; $stand.title = "$($stand.title) (home)"
            [IO.File]::WriteAllText($newFiles[$firstKind], ($stand | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
        }
        foreach ($kind in 'Full', 'Case', 'Canvas', 'Phone') {
            $new = $newFiles[$kind]; $target = Join-Path $stack.DashboardDir $dashFiles[$kind]
            if (-not (Test-Path -LiteralPath $new)) {
                # Not made this time though chosen (said above): the last one stays. No longer chosen: it goes, unless it was edited.
                $dropped = -not (& $madeNow $kind) -and ($kind -eq 'Case' -or -not $SensorSource -or $dashDropped -contains $kind)
                if ($dropped) {
                    switch (Remove-UnchosenDashboard -Connection $installGrafana -TargetFile $target) {
                        'Removed' { Info "Removed $($dashNames[$kind]) from Grafana: it is no longer chosen" }
                        'Edited' { Info "Kept $($dashNames[$kind]): it was edited in Grafana. It is no longer updated; to remove it, delete $target" }
                        'Unknown' { Info "Kept $($dashNames[$kind]): whether it was edited in Grafana could not be checked. To remove it, delete $target" }
                    }
                }
                continue
            }
            $title = (Get-Content -LiteralPath $new -Raw -Encoding UTF8 | ConvertFrom-Json).title
            switch (Update-ProvisionedDashboard -Connection $installGrafana -NewFile $new -TargetFile $target -Choice $update) {
                'Kept' { Info "Kept '$title' as edited in Grafana (the new one is in $(Join-Path $OutputDir (Split-Path -Leaf $new)))" }
                'Copied' { Info "'$title' was edited in Grafana, so it was left alone; the new one is '$title (wintelefluxana $(Get-WtfVersion))' in Grafana" }
            }
        }
        if (-not $installGrafana) { Info 'Dashboards replaced without checking for edits made in Grafana (no Grafana token for wintelefluxana; edits stay in Grafana''s version history).' }
        if ($dashChoice.Made.Count) { Ok "In the local Grafana (within 30 seconds): $(@($dashChoice.Made | ForEach-Object { $dashNames[$_] }) -join ', ')$(if ($CaseDisplay -ne 'None') { " ($CaseDisplay)" })" }
        else { Info 'No dashboard was chosen: the readings are in InfluxDB, and dashboards can be added in the settings window or with -Dashboards.' }
    } elseif ($grafanaConn) {
        if ($dashChoice.Made.Count) { Step "Sending the dashboards to Grafana at $(Protect-Url $GrafanaUrl)" } else { Info 'No dashboard was chosen, so none is sent: dashboards can be added in the settings window or with -Dashboards.' }
        $update = if ($DashboardUpdate -eq 'Ask' -and $NonInteractive) { 'Copy' } else { $DashboardUpdate }
        $folder = Initialize-GrafanaFolder $grafanaConn
        $drawn = @($canvasFile, $phoneFile | Where-Object { Test-Path -LiteralPath $_ })
        $sendCanvas = $drawn.Count -and (Test-CanvasGrafana $gCheck.Version)
        if ($drawn.Count -and -not $sendCanvas) { Info "The Canvas and phone overviews need Grafana 11.6 or newer and this is $($gCheck.Version): they are not sent$(if (& $madeNow 'Full') { ', and the full dashboard opens first' })." }
        $toSend = @(@($dashFile, $(if ($sendCanvas) { $drawn }), $(if ($perPc) { $overviewFile }), $caseFile) | ForEach-Object { $_ } | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
        $null = @(if ($toSend.Count) { & (Join-Path $PSScriptRoot 'import-dashboard.ps1') -Connection $grafanaConn -DashboardUpdate $update -ShownFolder $OutputDir -DashboardPath $toSend })
        # No longer chosen: out of Grafana, unless it was edited there. All PCs belongs to every PC that uses it.
        $left = New-Object Collections.Generic.List[string]
        foreach ($kind in $dashDropped) {
            if ($kind -eq 'AllPCs') { Info 'All PCs stays in Grafana, since other PCs may use it; this PC no longer updates it. Delete it there if nobody does.'; continue }
            if ($dashUids[$kind] -eq 'wintelefluxana-case') { continue }      # one that all 1.x PCs share
            try {
                switch (Remove-UnchosenDashboard -Connection $grafanaConn -Uid $dashUids[$kind] -HostName $pcHost) {
                    'Removed' { Info "Removed $($dashNames[$kind]) of this PC from Grafana: it is no longer chosen" }
                    'NotOurs' { Info "Kept the dashboard $($dashUids[$kind]) in Grafana: it is not one that this PC made" }
                    'Edited' { Info "Kept $($dashNames[$kind]): it was edited in Grafana. It is no longer updated; delete it there if you do not want it." }
                    'Unknown' { $left.Add($kind); Info "Kept $($dashNames[$kind]) for now: Grafana did not say whether it was edited there. The next upgrade asks again; or delete it there." }
                }
            } catch { $left.Add($kind); Write-Warning "$($dashNames[$kind]) is no longer chosen, but stays in Grafana: $($_.Exception.Message) The next upgrade tries again." }
        }
        $m.settings.dashboardsToRemove = $left.ToArray(); Write-WtfManifest -Manifest $m -Path $ManifestPath
        # The tray opens what is in Grafana now: the one that opens first, else the next of the others; without any, Grafana itself.
        if ($DashboardLink -and ($perPc -or $firstKind -in 'Canvas', 'Phone')) {
            $inGrafana = @(@($firstKind) + 'Canvas', 'Full', 'Phone', 'Case', 'AllPCs' | Where-Object { $_ -and $dashChoice.Made -contains $_ -and ($_ -notin 'Canvas', 'Phone' -or (Test-CanvasGrafana $gCheck.Version)) })
            $openKind = Find-GrafanaDashboardKind -Connection $grafanaConn -Kinds $inGrafana -Uids $dashUids
            $opens = if ($null -eq $openKind) { $DashboardLink } else { Resolve-DashboardLink -Link $DashboardLink @linkArgs -OpenUid $(if ($openKind) { $dashUids[$openKind] }) }
            if ($opens -cne $DashboardLink) {
                $DashboardLink = $opens
                if ($m.settings.dashboardLink) { $m.settings.dashboardLink = $DashboardLink; Write-WtfManifest -Manifest $m -Path $ManifestPath }
                if ($Tray) {
                    $tj = Join-Path $TrayDir 'tray.json'
                    $j = Get-Content -LiteralPath $tj -Raw | ConvertFrom-Json; $j.dashboardUrl = Protect-Url $DashboardLink
                    Write-PublicReadFile -Path $tj -Content ($j | ConvertTo-Json)
                }
                Info "The tray's Open dashboard now opens $(if ($openKind) { $dashNames[$openKind] } else { 'Grafana, as there is no dashboard of this PC' }): $(Protect-Url $DashboardLink)$(if ($openKind -in 'Canvas', 'Phone' -and (& $madeNow 'Full')) { ' (-FirstDashboard Full goes back to the full dashboard)' })"
            } elseif ($openKind -in 'Canvas', 'Phone' -and $DashboardLink -notmatch "/d/$([regex]::Escape($dashUids[$openKind]))(?=[/?#]|$)") {
                $file = if ($openKind -eq 'Phone') { $phoneFile } else { $canvasFile }
                if (Test-Path -LiteralPath $file) { Info "The tray's Open dashboard keeps the address you gave it. In Grafana, $($dashNames[$openKind]) is '$((Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json).title)', in the All PCs menu of every dashboard." }
            }
        }
        if ($perPc -and -not $SensorSource -and $DashboardUid -ne 'wintelefluxana-gaming' -and (Set-GrafanaDashboardReplaced $grafanaConn -FolderUid $folder)) {
            Info 'The shared dashboard of earlier versions is kept, its title marked as replaced: open All PCs, or this PC''s own dashboard.'
        }
        if ($perPc -and $dashPlan.Has1x -and $folder) {
            try { if (Move-GrafanaHistoryDashboard $grafanaConn -Uid (Get-PcDashboardUid $pcHost) -FolderUid (Initialize-GrafanaPcFolder $grafanaConn -HostName $pcHost -ParentUid $folder)) { Info 'This PC''s 1.x dashboard is now in the PC''s folder as well.' } }
            catch { Write-Warning "This PC's 1.x dashboard stays where it is: $($_.Exception.Message)" }
        }
        # Grafana's home page still opening a dashboard that does not show every PC: the home moves to this version's All PCs.
        # A 2.0 upgrade does not replace the shared 1.x dashboard, so there only the 1.x overview gives way.
        if ($perPc -and (& $madeNow 'AllPCs')) {
            $oldHome = if ($SensorSource) { @('wintelefluxana-overview') } else { @('wintelefluxana-gaming', 'wintelefluxana-overview') }
            try {
                switch (Move-GrafanaHomeDashboard $grafanaConn -From $oldHome) {
                    'Moved' { Ok 'Grafana''s home dashboard was one of an earlier version: it is All PCs now (Administration > Default preferences)' }
                    'NotAllowed' { Write-Warning ('Grafana''s home dashboard is still one of an earlier version, and this account may not change it (it needs the Admin role). ' +
                        'An admin can choose All PCs in Administration > Default preferences > Home dashboard.') }
                }
            } catch { Write-Warning "Grafana's home dashboard was not checked: $($_.Exception.Message)" }
        }
        # A token given now is kept (administrators only) for this Grafana, so later upgrades and the tray's refresh can
        # send this PC's dashboard. A user name and password are never kept.
        if ($GrafanaToken -and -not $savedGrafanaToken -and -not $ForgetGrafanaToken) {
            $plain = [Runtime.InteropServices.Marshal]::PtrToStringBSTR(($b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($GrafanaToken)))
            try { Write-RestrictedFile -Path $grafanaTokenFile -Content ([ordered]@{ url = "$GrafanaUrl".TrimEnd('/'); token = $plain } | ConvertTo-Json) }
            finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b); $plain = $null }
            Ok "Grafana token saved for later upgrades and the tray's refresh: $grafanaTokenFile (administrators only; -ForgetGrafanaToken deletes it)"
        } elseif ($GrafanaCredential) { Info 'The tray can update this dashboard after a hardware change only with a saved token: give one once with -GrafanaToken.' }
    } elseif ($dashDropped.Count) {
        Info "No longer chosen, but this run has no access to your Grafana: $(@($dashDropped | ForEach-Object { $dashNames[$_] }) -join ', '). What was sent stays there: delete it yourself, or run this again with -GrafanaToken."
    } }

    # No case display, or no public link, any more: one that was made must not go on showing this PC.
    $oldKiosk = if ($manifest -and $manifest.settings.PSObject.Properties['kioskUrl']) { "$($manifest.settings.kioskUrl)" }
    if ($oldKiosk -and "$($manifest.mode)" -ne $(if ($Local) { 'local' } else { 'remote' })) {
        # Of the Grafana this install used before: gone with a local one only when its tasks really are (a failed removal leaves them
        # in the record). Else it is said once, as this run cannot end it.
        $oldRuns = -not $oldStack -or -not $oldStack.Remove -or @($m.scheduledTasks | Where-Object { $_ -in $oldStack.Tasks }).Count
        if ($manifest.mode -ne 'local' -or $oldRuns) { Write-Warning "The case display's public link of the Grafana used until now still works without signing in: $(Protect-Url $oldKiosk). To end it, delete the dashboard '$(Get-KioskDashboardUid $pcFormer)' there." }
    } elseif ($oldKiosk -and ($CaseDisplay -eq 'None' -or $NoKioskLink -or $pcHost -cne $pcFormer)) {
        $why = if ($CaseDisplay -eq 'None') { 'The case display is no longer chosen' } elseif ($NoKioskLink) { '-NoKioskLink is set' } else { "This PC's data is stored as $pcHost now" }
        try {
            if (-not $installGrafana) { throw 'this run has no Grafana token' }
            Remove-KioskDashboard -Connection $installGrafana -HostName $pcFormer -Link $oldKiosk
            Info "$why`: the public link of the case display no longer works"
        } catch {
            Write-Warning "$why, but the public link of the case display may still work without signing in: $($_.Exception.Message). Delete the dashboard '$(Get-KioskDashboardUid $pcFormer)' in Grafana, or run this again with -GrafanaToken."
            if ($pcHost -ceq $pcFormer) { Invoke-PostCommit 'Recording the public link' { $m.settings.kioskUrl = $oldKiosk; Write-WtfManifest -Manifest $m -Path $ManifestPath } }      # so that the next run tries again
        }
    }

    $kioskUrl = $prevKioskUrl; $script:kioskSent = $false
    Invoke-PostCommit 'Kiosk link for the case display' { if ($CaseDisplay -ne 'None' -and -not $NoKioskLink -and $installGrafana -and (Test-Path -LiteralPath $caseFile)) {
        Step 'Kiosk link for the case display'
        $check = Test-GrafanaConnection $installGrafana -Datasource $GrafanaDatasource
        if (-not $check.DatasourceUid) { throw ($check.Problems -join ' ') }
        # An Editor (what sending the dashboards needs) may not share: a note, not a failure, on every upgrade.
        if (-not $check.CanShare) {
            Info "No kiosk link: '$($check.Identity)' may not share dashboards as public links (an organization Admin may; an Editor may not). -NoKioskLink leaves this out; see docs/dashboard.md#kiosk-mode-setup"
            return
        }
        $gpu = if ($SensorSource) { $sensorProfile.Gpu } else { (Read-HardwareProfile -Path $profileFile).Gpu }
        $k = Publish-KioskDashboard $installGrafana -FolderUid $(if (-not $stack) { Initialize-GrafanaPcFolder $installGrafana -HostName $pcHost }) -CaseDisplay $caseFile -HostName $pcHost -Gpu $(if ($gpu) { "$($gpu.Sensor)" }) -DatasourceUid $check.DatasourceUid
        $kioskUrl = $k.Url
        $m.settings.kioskUrl = $kioskUrl
        Write-WtfManifest -Manifest $m -Path $ManifestPath
        if ($Tray) {
            $tj = Join-Path $TrayDir 'tray.json'
            $j = Get-Content -LiteralPath $tj -Raw | ConvertFrom-Json; $j.caseDisplayUrl = $kioskUrl
            Write-PublicReadFile -Path $tj -Content ($j | ConvertTo-Json)
        }
        $script:kioskSent = $true
        Ok "The case display has a public link (no sign-in, this PC only): $kioskUrl"
        Info "            for a screen in the case: .\scripts\Register-CaseDisplay.ps1 -Screen <n>$(if (-not $Tray) { " -Url '$kioskUrl'" }) (docs/dashboard.md#kiosk-mode-setup)"
    } }

    if ($dashPlan.From1x -and $prevKioskUrl -and -not $script:kioskSent) {
        Write-Warning ("The case display's kiosk link still shows the 1.x case display, which gets no new data after this upgrade. Run .\install.ps1 -Upgrade with -GrafanaUrl and " +
            '-GrafanaToken (an organization Admin''s) once: the same link then shows the 2.0 one.')
    }

    $why = Initialize-OutputDirectory -Path $OutputDir -InstallRoot $InstallRoot -DataRoot $DataRoot
    if ($why) { Write-Warning "The generated files in $OutputDir could not be protected: $why" }
    Step 'Done'
    Info "Telegraf:   $InstallDir (service '$ServiceName')"
    Info "Config/log: $installedConf, $(Join-Path $DataDir 'logs\telegraf.log')"
    Info "Generated:  $OutputDir ($(@(@('hardware-profile.json', 'telegraf.conf') + @(@($dashFile, $canvasFile, $phoneFile, $overviewFile, $caseFile) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Split-Path -Leaf $_ })) -join ', '))"
    if ($stack) {
        Info "InfluxDB:   $($stack.InfluxUrl) (task '$($stack.InfluxTask)', keeps $(if ($RetentionDays -gt 0) { "$RetentionDays days" } else { 'data forever' }))"
        $signIn = if ($stack.Anonymous) { 'no sign-in needed; to change settings sign in as admin' + $(if ($stack.AdminPasswordFile) { ", password in $($stack.AdminPasswordFile)" } else { '' }) } else { "sign in with user name 'admin' and your password" }
        Info "Grafana:    $($stack.GrafanaUrl)/$(if ($firstKind) { "d/$($dashUids[$firstKind])" })  ($signIn; task '$($stack.GrafanaTask)')"
        if ($CaseDisplay -ne 'None') { Info "            case display: $($stack.GrafanaUrl)/d/wintelefluxana-case?kiosk&autofitpanels  (docs/dashboard.md#case-display)" }
        if ($GrafanaLan) { Info "            from other devices: http://$($env:COMPUTERNAME):$(([uri]$stack.GrafanaUrl).Port)/$(if ($firstKind) { "d/$($dashUids[$firstKind])" })" }
    } elseif (-not $grafanaConn) {
        if ($dashBefore -and (Test-Path -LiteralPath $dashFile) -and (ConvertTo-ComparableDashboard $dashBefore) -ne (ConvertTo-ComparableDashboard (Get-Content -LiteralPath $dashFile -Raw -Encoding UTF8 | ConvertFrom-Json))) {
            Info 'Dashboard:  this version changed it: import it again (an edited copy in Grafana is not replaced without asking by import-dashboard.ps1)'
        }
        $toImport = @(@($dashFile, $canvasFile, $phoneFile, $overviewFile) | Where-Object { Test-Path -LiteralPath $_ } | ForEach-Object { Join-Path $OutputDir (Split-Path -Leaf $_) }) -join ' and '
        if (-not $dashChoice.Made.Count) { Info 'Dashboard:  none was chosen. The readings are in InfluxDB; the settings window or -Dashboards adds dashboards later.' }
        elseif ($toImport) { Info "Dashboard:  import $toImport in Grafana (Dashboards > New > Import), or run import-dashboard.ps1 -GrafanaUrl <address> -Token <token>" }
        if ($perPc -and $toImport) { Info "            or once with -GrafanaUrl and -GrafanaToken, kept for later upgrades" }
        if (-not $DashboardLink -and $toImport) { Info "            the tray's Open dashboard needs the address you open it at: tray > Settings..., or -DashboardLink" }
    }
    if ($SensorSource) {
        $label = 'Sensors:    '
        foreach ($line in Get-SensorSummary -SensorProfile $sensorProfile -NotCollected $choices.NotCollected) { Info "$label$line"; $label = ' ' * 12 }
        if ($choices.HiddenSensors.Count -or $choices.HiddenPanels.Count) { Info "Hidden:     $($choices.HiddenSensors.Count) sensors and $($choices.HiddenPanels.Count) panels are not on the dashboard; they are collected all the same" }
        if ($dashPlan.Has1x) { Info "1.x:        its dashboard is kept, with what was collected until the upgrade; the 2.0 dashboard's menu '1.x history' opens it" }
        if ($perPc -and $CaseDisplay -ne 'None') { Info "Case display: this PC has its own now, uid $($dashPlan.CaseUid) ($(Join-Path $OutputDir 'case-display.json'); docs/dashboard.md#case-display)" }
    }
    if ($delivery -eq 'unverified') { $exitCode = 10 }
} catch {
    $installError = $_
    # The local stack is part of the install: if anything failed before the commit, put it back too.
    if ($stackTx.Tx -and -not $stackTx.Tx.Done) {
        Write-Host ''; Write-Host '==> Rolling back the local InfluxDB and Grafana' -ForegroundColor Yellow
        $stackErrs = @(try { Undo-LocalStack $stackTx.Tx } catch { "$_" })
        if ($stackErrs.Count) { $stackErrs | ForEach-Object { Write-Warning "Local stack rollback: $_" } } else { Write-Host '    Local InfluxDB and Grafana restored to their previous state' }
    }
    $code = $installError.Exception.Data['ExitCode']; if (-not $code) { $code = 1 }
    $msg = $installError.Exception.Message
    foreach ($s in $secretsToScrub) { if ($s.Length -ge 4) { $msg = $msg.Replace($s, '********') } }
    Write-Host ''; Write-Host "ERROR: $msg" -ForegroundColor Red
    $exitCode = [int]$code
} finally {
    $plainPw = $null; $plainToken = $null
    # The folder the files were generated in, the scan's folder, and a staged collector or app that was not moved into place, also after a refusal or Ctrl+C.
    foreach ($dir in @($genStaged, $scanDir, $collectorStaged, $appStaged) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
        try { Remove-SafePath -Path $dir -Under @($InstallRoot) } catch { Write-Warning "Could not remove the staging folder ${dir}: $_ The next install deletes it." }
    }
    if ($false -eq $installRootExisted -and (Test-Path -LiteralPath $InstallRoot) -and -not @(Get-ChildItem -LiteralPath $InstallRoot -Force).Count) {
        try { Remove-Item -LiteralPath $InstallRoot -Force } catch { Write-Verbose "Left the empty $InstallRoot in place: $_" }
    }
    foreach ($dir in $dataDirsMade | Where-Object { (Test-Path -LiteralPath $_) -and -not @(Get-ChildItem -LiteralPath $_ -Force).Count }) {
        try { [IO.Directory]::Delete($dir, $false) } catch { Write-Verbose "Left the empty $dir in place: $_" }
    }
}
exit $exitCode
