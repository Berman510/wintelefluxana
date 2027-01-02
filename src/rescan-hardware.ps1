<#
.SYNOPSIS
Scans this PC's hardware again and rebuilds its dashboards, for a device added, removed or swapped.

.DESCRIPTION
An install with the 2.0 collector (-SensorSource) is scanned with that collector instead of HWiNFO: the installed
one, checked against the install manifest before it runs. A scan that fails or finds nothing changes nothing.
What you turned off (sensors that are not collected, or not shown, and panels) stays off; a new device is on.

For after you add or change hardware (a GPU, a Thermal Grizzly WireView, a fan controller, a drive):
  1. HWiNFO's sensors are read again into a new hardware profile, and the devices that came or went
     are listed. The collector already sends every HWiNFO sensor, so their data is in InfluxDB as soon
     as HWiNFO sees them; nothing about collection changes here.
  2. The dashboards are rebuilt with the install's recorded settings: the panels of every device found,
     a device no panel is made for under "Other devices (found by HWiNFO)".
  3. They go where the install's dashboards are:
       - a local install (-Local): its own Grafana, as install.ps1 provisions them;
       - your own Grafana: sent with the token saved by the install (-GrafanaToken, kept admin-only),
         in the wintelefluxana folder. Without a saved token, this says which files to import.
     A dashboard edited in Grafana is not replaced without asking (-DashboardUpdate, as install.ps1).

Exit codes: 0 done; 3 done, but the dashboards are to be imported by hand (no saved Grafana token);
anything else failed.

The tray's "Rescan hardware..." runs this. Run it from an elevated PowerShell in the setup folder
(C:\Program Files\wintelefluxana\setup). The files go to output\ there, or for an install from a Windows
Installer package to C:\ProgramData\wintelefluxana\output. One thing needs the full upgrade: starting or stopping
nvidia-smi collection when an NVIDIA GPU arrives or leaves; this says so when it is the case.

.EXAMPLE
.\rescan-hardware.ps1
#>
[CmdletBinding()]
param(
    [ValidateSet('Ask', 'Keep', 'Copy', 'Replace')][string]$DashboardUpdate = 'Ask',
    [string]$ProfilePath,          # use this hardware profile (an edited one, or a test's) instead of scanning
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana')
)
$ErrorActionPreference = 'Stop'
$Scripts = Join-Path $PSScriptRoot 'scripts'
Import-Module (Join-Path $Scripts 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $Scripts 'HardwareProfile.psm1') -Force
Import-Module (Join-Path $Scripts 'Uninstall.psm1') -Force             # the install manifest, checked before it is used
Import-Module (Join-Path $Scripts 'GeneratedFiles.psm1') -Force
Import-Module (Join-Path $Scripts 'Grafana.psm1') -Force
Import-Module (Join-Path $Scripts 'DashboardKit.psm1') -Force
Import-Module (Join-Path $Scripts 'Dashboards.psm1') -Force
Import-Module (Join-Path $Scripts 'Wtf.Tui.psm1') -Force
Import-Module (Join-Path $Scripts 'SensorProfile.psm1') -Force
Import-Module (Join-Path $Scripts 'CollectorInstall.psm1') -Force      # 2.0: the scan
Import-Module (Join-Path $Scripts 'SensorChoices.psm1') -Force         # 2.0: what is turned off
Import-Module (Join-Path $Scripts 'PcIdentity.psm1') -Force            # the CPU and graphics card this PC is registered with
Import-Module (Join-Path $Scripts 'FrameCapture.psm1') -Force          # 2.0: whether the games' readings are wanted
function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m) { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }

if (-not (Test-WtfElevated)) { throw 'Run this from an elevated PowerShell (as administrator): it reads the install''s Grafana token and writes the setup folder.' }
# It says which folders are written to and which programs run, so it must be one only administrators could have written.
$recorded = Read-InstallRecord -Path (Get-WtfManifestPath -DataRoot $DataRoot) -Kind manifest -TrustedOnly
if ($recorded -and $recorded.Problem) { throw "$($recorded.Problem). It is not used, and nothing was changed. If it is yours, make it and its folder changeable by administrators only and run this again." }
$manifest = if ($recorded) { $recorded.Record }
if (-not $manifest) { throw "No wintelefluxana installation is recorded in $DataRoot. Install first (install.ps1)." }
$s = $manifest.settings
$get = { param([string]$n, $default) $p = $s.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { $p.Value } else { $default } }
# 2.0: the collector scans, and the dashboards are the 2.0 ones ('' for a 1.x install, which reads HWiNFO).
$sensorSource = "$(& $get 'sensorSource' '')"
if ($sensorSource -and [int](& $get 'hardwareProfileSchema' 0) -lt 2) { throw 'This install runs the 2.0 collector, but still has a 1.x hardware profile and dashboard. Run .\install.ps1 -Upgrade once: it scans the sensors and makes the 2.0 ones.' }
if ($ProfilePath) { $why = Get-ProfileModeProblem -Path $ProfilePath -SensorSource $sensorSource; if ($why) { throw "$why Nothing was changed." } }
# What is turned off. One that cannot be read stops this here: the dashboards would show what someone turned off.
$choicesFile = if ($sensorSource) { Join-Path "$(& $get 'dataDir' (Join-Path $DataRoot 'telegraf'))" 'sensor-choices.json' }
$choices = if ($choicesFile) { try { Read-SensorChoice -Path $choicesFile } catch { throw "$("$($_.Exception.Message)".TrimEnd('.')). Nothing was changed. Put the file right, or delete it: then everything is collected and shown." } }
$readProfile = { param([string]$p) if ($sensorSource) { Read-SensorProfile -Path $p } else { Read-HardwareProfile -Path $p } }
$local = "$($manifest.mode)" -eq 'local'
$outputDir = Get-DefaultOutputDirectory -Package (Get-WtfPackage) -ScriptRoot $PSScriptRoot -DataRoot $DataRoot
$installRoot = if ($manifest.paths -and $manifest.paths.PSObject.Properties['installRoot']) { "$($manifest.paths.installRoot)" } else { Split-Path -Parent $PSScriptRoot }
# Changeable only by administrators, as the rest of the setup folder the tray runs elevated (again at the end, for the new files).
$why = Initialize-OutputDirectory -Path $outputDir -InstallRoot $installRoot -DataRoot $DataRoot
if ($why) { throw "Cannot protect ${outputDir}: $why" }
$genDir = $null
try {
    # The files are made in a folder only administrators can change, and what the install keeps or Grafana gets is taken from
    # there. $outputDir gets copies: nothing is read back from it, except to say what changed since the last scan.
    $genDir = New-CollectorStagingDirectory -InstallRoot $installRoot
    $say = { process { if ($_ -is [Management.Automation.InformationRecord]) { Write-Host "$_".Replace($genDir, $outputDir) } } }
    $profileFile = Join-Path $genDir 'hardware-profile.json'

    Step "Scanning the hardware ($(if ($sensorSource -eq 'lhm') { 'the collector, LibreHardwareMonitor' } elseif ($sensorSource) { 'the collector, HWiNFO' } else { 'HWiNFO sensors' }))"
    # Compared with the install's copy (the last install, upgrade or rescan), else this folder's last scan.
    $dataDir = "$(& $get 'dataDir' '')"
    $installed = if ($dataDir) { Join-Path $dataDir 'hardware-profile.json' } else { $null }
    $old = $null
    foreach ($f in @($installed, (Join-Path $outputDir 'hardware-profile.json')) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
        try { $old = & $readProfile $f; break } catch { Write-Verbose "Earlier profile $f not readable: $_" }
    }
    if ($ProfilePath) {
        $null = & $readProfile $ProfilePath          # validates (a readable error)
        Copy-Item -LiteralPath $ProfilePath $profileFile -Force
        Info "Using the profile $ProfilePath"
    } elseif ($sensorSource) {
        $collector = Get-InstalledCollector -InstallDir "$($manifest.paths.installDir)" -Recorded (& $get 'collector' $null)
        $scanDir = New-CollectorStagingDirectory -InstallRoot $installRoot       # administrators-only: the collector writes nowhere else when elevated
        try {
            $scan = New-CollectorProfile -Directory $collector.Directory -Source $sensorSource -WorkDirectory $scanDir -ManifestSha256 $collector.ManifestSha256
            Copy-Item -LiteralPath $scan.Path $profileFile -Force
        } catch { throw "$($_.Exception.Message) The dashboards and the recorded hardware profile were not changed." }
        finally { try { Remove-SafePath -Path $scanDir -Under @($installRoot) } catch { Write-Warning "Could not remove ${scanDir}: $_ The next install deletes it." } }
        foreach ($w in $scan.Warnings) { Info "Collector: $w" }
    } else { & (Join-Path $Scripts 'Get-HardwareProfile.ps1') -OutFile $profileFile 6>&1 | & $say }
    # As the install chose (install.ps1 -PresentMon): a scan lists the games' readings, whether or not they are wanted.
    $games = if ($sensorSource -eq 'lhm') { Set-ProfileGameReading -Path $profileFile -Enabled (Get-GameReadingChoice -Settings $s) } else { [bool](& $get 'presentMon' $false) }
    $new = & $readProfile $profileFile
    if ($sensorSource) { $why = Get-SensorChoiceProblem -SensorProfile $new -NotCollected $choices.NotCollected; if ($why) { throw "$why Change it with .\install.ps1 -Upgrade or in the settings window. The dashboards and the recorded hardware profile were not changed." } }
    $diff = Compare-HardwareProfileDevice -Old $old -New $new
    if (-not $old) { Info 'No earlier scan to compare with.' }
    elseif (-not $diff.Added.Count -and -not $diff.Removed.Count) { Info 'The same devices as the last scan.' }
    foreach ($d in $diff.Added) { Ok "New: $d" }
    foreach ($d in $diff.Removed) { Info "Gone: $d" }
    if ($sensorSource) { foreach ($line in Get-SensorSummary -SensorProfile $new -NotCollected $choices.NotCollected) { Info $line } }
    if ($old -and [bool]$old.Gpu.NvidiaSmi -ne [bool]$new.Gpu.NvidiaSmi) {
        Write-Warning "nvidia-smi is $(if ($new.Gpu.NvidiaSmi) { 'here now' } else { 'gone' }): the collector's nvidia-smi input changes only with an upgrade (.\install.ps1 -Upgrade, or tray > Settings...)."
    }

    # The install's copy (an upgrade or -Repair without a new scan uses it) follows the new scan.
    if ($installed -and (Test-Path -LiteralPath $dataDir)) {
        Copy-Item -LiteralPath $profileFile $installed -Force
        # The collector reads it again within 10 minutes, and sends what changed.
        try { $null = Update-PcRegistrationFile -Path (Join-Path $dataDir 'pc-registration.lp') } catch { Write-Warning "The CPU and graphics card this PC is registered with were not updated: $($_.Exception.Message)" }
    }
    if ($sensorSource -and $manifest.paths -and $manifest.paths.PSObject.Properties['trayDir'] -and $manifest.paths.trayDir) {
        try { Update-TrayMissingReading -TrayDir "$($manifest.paths.trayDir)" -SensorProfile $new -NotCollected $choices.NotCollected } catch { Write-Warning "The tray's list of missing readings was not updated: $($_.Exception.Message)" }
    }

    Step 'Building the dashboards'
    $perPc = -not $local
    $choice = Get-DashboardChoice -Settings $s -CaseDisplay (& $get 'caseDisplay' 'Wide') -Local:$local -Collector2:([bool]$sensorSource)      # as the install chose
    $dashArgs = @{ ProfilePath = @($profileFile); OutputDir = $genDir; Title = (& $get 'dashboardTitle' 'Gaming PC Health & Performance')
        Uid = $(if ($manifest.dashboardUid) { "$($manifest.dashboardUid)" } else { 'wintelefluxana-gaming' }); WireView = [bool](& $get 'wireView' $false)
        PresentMon = $games; FrameCapture = [bool](& $get 'exactColumns' $false); Datasource = (& $get 'grafanaDatasource' 'PC Metrics')
        Interval = (& $get 'interval' '10s'); HwinfoInterval = (& $get 'hwinfoInterval' '1s'); CaseDisplay = $choice.Case; NoFull = $choice.Made -notcontains 'Full'; NoOverview = $choice.Made -notcontains 'AllPCs' }
    if ($perPc) { $dashArgs.HostName = Get-WtfHostName }
    $dashName = 'wintelefluxana.json'
    if ($sensorSource) {
        $pc = Get-WtfHostName
        $plan = Get-CollectorDashboardPlan -SensorSource $sensorSource -Manifest $manifest -PerPc:$perPc -HostName $pc -Uid $dashArgs.Uid -UidGiven -Title $dashArgs.Title -TitleGiven `
            -PcUid (Get-PcDashboardUid $pc) -SensorPcUid (Get-PcDashboardUid $pc -Sensor) -SensorCaseUid (Get-PcCaseDisplayUid $pc)
        $dashArgs.CaseUid = $plan.CaseUid; $dashArgs.CaseHostName = $plan.CaseHostName; $dashArgs.LinkHistory = $plan.Has1x; $dashName = $plan.File
        if ($choice.Made -contains 'Canvas') { $dashArgs.CanvasHostName = $pc }; if ($choice.Made -contains 'Phone') { $dashArgs.PhoneHostName = $pc }
        $dashArgs.CanvasSettingsPath = Join-Path (Split-Path -Parent $choicesFile) 'canvas-settings.json'
        $dashArgs.ChoicesPath = $choicesFile; $dashArgs.CatalogPath = Join-Path $genDir 'dashboard-catalog.json'
    }
    $files = New-WtfDashboardSet @dashArgs 6>&1 | ForEach-Object { if ($_ -is [Management.Automation.InformationRecord]) { $_ | & $say } else { $_ } }
    Publish-GeneratedFile -From $genDir -To $outputDir
    if ($sensorSource) {
        # What there is to choose from now, for the settings window.
        $catalog = Join-Path (Split-Path -Parent $choicesFile) 'dashboard-catalog.json'
        Copy-Item -LiteralPath $dashArgs.CatalogPath $catalog -Force
        Protect-ServiceFile -Path $catalog
    }
    $update = if ($DashboardUpdate -eq 'Ask' -and -not (Test-TuiAvailable)) { 'Copy' } else { $DashboardUpdate }

    if ($local) {
        Step 'Updating the dashboards in the local Grafana'
        $grafanaData = Join-Path $DataRoot 'grafana'
        $port = 3000
        $ini = Join-Path $grafanaData 'grafana.ini'
        if (Test-Path -LiteralPath $ini) { $m = Select-String -LiteralPath $ini -Pattern '^\s*http_port\s*=\s*(\d+)' | Select-Object -First 1; if ($m) { $port = [int]$m.Matches[0].Groups[1].Value } }
        $conn = $null
        $tokenFile = Join-Path $grafanaData 'wintelefluxana-token.txt'
        if (Test-Path -LiteralPath $tokenFile) {
            $t = New-Object Security.SecureString; foreach ($ch in (Get-Content -LiteralPath $tokenFile -Raw).Trim().ToCharArray()) { $t.AppendChar($ch) }; $t.MakeReadOnly()
            $conn = New-GrafanaConnection -Url "http://127.0.0.1:$port" -Root "http://127.0.0.1:$port" -Token $t
        }
        $dashDir = Join-Path $grafanaData 'dashboards'
        foreach ($pair in @(@($files.Dashboard, $dashName), @($files.Case, 'wintelefluxana-case.json'), @($files.Canvas, 'wintelefluxana-canvas.json'), @($files.Phone, 'wintelefluxana-phone.json'))) {
            if (-not $pair[0]) { continue }
            $title = (Get-Content -LiteralPath $pair[0] -Raw -Encoding UTF8 | ConvertFrom-Json).title
            switch (Update-ProvisionedDashboard -Connection $conn -NewFile $pair[0] -TargetFile (Join-Path $dashDir $pair[1]) -Choice $update) {
                'Kept' { Info "Kept '$title' as edited in Grafana (the new one is in $(Join-Path $outputDir (Split-Path -Leaf $pair[0])))" }
                'Copied' { Info "'$title' was edited in Grafana, so it was left alone; the new one is '$title (wintelefluxana $(Get-WtfVersion))'" }
                default { Ok "Updated '$title' (Grafana loads it within 30 seconds)" }
            }
        }
    } elseif (-not $choice.Made.Count) { Info 'This install makes no dashboards: nothing to send.' } else {
        $url = "$(& $get 'grafanaUrl' '')"
        $tokenFile = Join-Path $DataRoot 'grafana-token.json'
        $saved = if (Test-Path -LiteralPath $tokenFile) { Get-Content -LiteralPath $tokenFile -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
        if (-not $url -or -not $saved -or -not (Test-SameServer "$($saved.url)" $url) -or -not "$($saved.token)") {
            Step 'Done: import the dashboards'
            Info "No saved Grafana token for this install: import $(@($files.Dashboard, $files.Canvas, $files.Phone, $files.Overview, $files.Case | Where-Object { $_ } | ForEach-Object { Join-Path $outputDir (Split-Path -Leaf $_) }) -join ' and ') in Grafana (Dashboards > New > Import),"
            Info 'or give a token once: .\install.ps1 -Upgrade -GrafanaUrl <address> -GrafanaToken (Read-Host -AsSecureString ''Token''), kept for next time.'
            exit 3      # done, with something to do (Invoke-TrayAction.ps1 keeps the tray's window open)
        }
        Step "Sending the dashboards to Grafana at $(Protect-Url $url)"
        $t = New-Object Security.SecureString; foreach ($ch in "$($saved.token)".ToCharArray()) { $t.AppendChar($ch) }; $t.MakeReadOnly()
        $conn = New-GrafanaConnection -Url $url -Token $t
        $check = Test-GrafanaConnection $conn -Datasource $dashArgs.Datasource
        if (-not $check.Ok) { throw "Nothing was sent: $($check.Problems -join ' ') The dashboards are in $outputDir." }
        $drawn = @($files.Canvas, $files.Phone | Where-Object { $_ }); $sendCanvas = $drawn.Count -and (Test-CanvasGrafana $check.Version)
        if ($drawn.Count -and -not $sendCanvas) { Info "The Canvas and phone overviews need Grafana 11.6 or newer and this is $($check.Version): they are not sent." }
        $toSend = @(@($files.Dashboard, $(if ($sendCanvas) { $drawn }), $files.Overview, $files.Case) | ForEach-Object { $_ } | Where-Object { $_ })
        if ($toSend.Count) { $null = & (Join-Path $PSScriptRoot 'import-dashboard.ps1') -Connection $conn -DashboardUpdate $update -ShownFolder $outputDir -DashboardPath $toSend }
        # The case display's kiosk copy follows the hardware too, when the install made one.
        if ($files.Case -and (& $get 'kioskUrl' '') -and $check.CanShare) {
            $gpu = $new.Gpu
            $null = Publish-KioskDashboard $conn -FolderUid (Initialize-GrafanaPcFolder $conn -HostName (Get-WtfHostName)) -CaseDisplay $files.Case -HostName (Get-WtfHostName) -Gpu $(if ($gpu) { "$($gpu.Sensor)" }) -DatasourceUid $check.DatasourceUid
            Ok 'Updated the case display''s kiosk copy (same link)'
        }
    }
    Step 'Done'
    Info "The hardware profile and dashboards are in $outputDir."
} finally {
    if ($genDir) { try { Remove-SafePath -Path $genDir -Under @($installRoot) } catch { Write-Warning "Could not remove ${genDir}: $_ The next install deletes it." } }
    # New files are owned by whoever wrote them: protected again, also when the rescan stopped early.
    $why = Initialize-OutputDirectory -Path $outputDir -InstallRoot $installRoot -DataRoot $DataRoot
    if ($why) { Write-Warning "The files in $outputDir could not be protected: $why" }
}
