<#
.SYNOPSIS
Scans this PC's hardware again and rebuilds its dashboards, for a device added, removed or swapped.

.DESCRIPTION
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
Import-Module (Join-Path $Scripts 'Grafana.psm1') -Force
Import-Module (Join-Path $Scripts 'DashboardKit.psm1') -Force
Import-Module (Join-Path $Scripts 'Dashboards.psm1') -Force
Import-Module (Join-Path $Scripts 'Wtf.Tui.psm1') -Force
function Step([string]$m) { Write-Host ''; Write-Host "==> $m" -ForegroundColor Cyan }
function Ok([string]$m) { Write-Host "    $m" -ForegroundColor Green }
function Info([string]$m) { Write-Host "    $m" }

if (-not (Test-WtfElevated)) { throw 'Run this from an elevated PowerShell (as administrator): it reads the install''s Grafana token and writes the setup folder.' }
$manifest = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $DataRoot)
if (-not $manifest) { throw "No wintelefluxana installation is recorded in $DataRoot. Install first (install.ps1)." }
$s = $manifest.settings
$get = { param([string]$n, $default) $p = $s.PSObject.Properties[$n]; if ($p -and $null -ne $p.Value -and "$($p.Value)" -ne '') { $p.Value } else { $default } }
$local = "$($manifest.mode)" -eq 'local'
$outputDir = Get-DefaultOutputDirectory -Package (Get-WtfPackage) -ScriptRoot $PSScriptRoot -DataRoot $DataRoot
$installRoot = if ($manifest.paths -and $manifest.paths.PSObject.Properties['installRoot']) { "$($manifest.paths.installRoot)" } else { Split-Path -Parent $PSScriptRoot }
# Changeable only by administrators, as the rest of the setup folder the tray runs elevated (again at the end, for the new files).
$why = Initialize-OutputDirectory -Path $outputDir -InstallRoot $installRoot -DataRoot $DataRoot
if ($why) { throw "Cannot protect ${outputDir}: $why" }
try {
    $profileFile = Join-Path $outputDir 'hardware-profile.json'

    Step 'Scanning the hardware (HWiNFO sensors)'
    # Compared with the install's copy (the last install, upgrade or rescan), else this folder's last scan.
    $dataDir = "$(& $get 'dataDir' '')"
    $installed = if ($dataDir) { Join-Path $dataDir 'hardware-profile.json' } else { $null }
    $old = $null
    foreach ($f in @($installed, $profileFile) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }) {
        try { $old = Read-HardwareProfile -Path $f; break } catch { Write-Verbose "Earlier profile $f not readable: $_" }
    }
    if ($ProfilePath) {
        $null = Read-HardwareProfile -Path $ProfilePath          # validates (a readable error)
        if ([IO.Path]::GetFullPath($ProfilePath) -ne [IO.Path]::GetFullPath($profileFile)) { Copy-Item -LiteralPath $ProfilePath $profileFile -Force }
        Info "Using the profile $ProfilePath"
    } else { & (Join-Path $Scripts 'Get-HardwareProfile.ps1') -OutFile $profileFile }
    $new = Read-HardwareProfile -Path $profileFile
    $diff = Compare-HardwareProfileDevice -Old $old -New $new
    if (-not $old) { Info 'No earlier scan to compare with.' }
    elseif (-not $diff.Added.Count -and -not $diff.Removed.Count) { Info 'The same devices as the last scan.' }
    foreach ($d in $diff.Added) { Ok "New: $d" }
    foreach ($d in $diff.Removed) { Info "Gone: $d" }
    if ($old -and [bool]$old.Gpu.NvidiaSmi -ne [bool]$new.Gpu.NvidiaSmi) {
        Write-Warning "nvidia-smi is $(if ($new.Gpu.NvidiaSmi) { 'here now' } else { 'gone' }): the collector's nvidia-smi input changes only with an upgrade (.\install.ps1 -Upgrade, or tray > Settings...)."
    }

    # The install's copy (an upgrade or -Repair without a new scan uses it) follows the new scan.
    if ($installed -and (Test-Path -LiteralPath $dataDir)) { Copy-Item -LiteralPath $profileFile $installed -Force }

    Step 'Building the dashboards'
    $perPc = -not $local
    $dashArgs = @{ ProfilePath = @($profileFile); OutputDir = $outputDir; Title = (& $get 'dashboardTitle' 'Gaming PC Health & Performance')
        Uid = $(if ($manifest.dashboardUid) { "$($manifest.dashboardUid)" } else { 'wintelefluxana-gaming' }); WireView = [bool](& $get 'wireView' $false)
        PresentMon = [bool](& $get 'presentMon' $false); FrameCapture = [bool](& $get 'exactColumns' $false); Datasource = (& $get 'grafanaDatasource' 'PC Metrics')
        Interval = (& $get 'interval' '10s'); HwinfoInterval = (& $get 'hwinfoInterval' '1s'); CaseDisplay = (& $get 'caseDisplay' 'Wide') }
    if ($perPc) { $dashArgs.HostName = [Net.Dns]::GetHostName() }
    $files = New-WtfDashboardSet @dashArgs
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
        foreach ($pair in @(@($files.Dashboard, 'wintelefluxana.json'), @($files.Case, 'wintelefluxana-case.json'))) {
            if (-not $pair[0]) { continue }
            $title = (Get-Content -LiteralPath $pair[0] -Raw -Encoding UTF8 | ConvertFrom-Json).title
            switch (Update-ProvisionedDashboard -Connection $conn -NewFile $pair[0] -TargetFile (Join-Path $dashDir $pair[1]) -Choice $update) {
                'Kept' { Info "Kept '$title' as edited in Grafana (the new one is in $($pair[0]))" }
                'Copied' { Info "'$title' was edited in Grafana, so it was left alone; the new one is '$title (wintelefluxana $(Get-WtfVersion))'" }
                default { Ok "Updated '$title' (Grafana loads it within 30 seconds)" }
            }
        }
    } else {
        $url = "$(& $get 'grafanaUrl' '')"
        $tokenFile = Join-Path $DataRoot 'grafana-token.json'
        $saved = if (Test-Path -LiteralPath $tokenFile) { Get-Content -LiteralPath $tokenFile -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
        if (-not $url -or -not $saved -or "$($saved.url)".TrimEnd('/') -ne $url.TrimEnd('/') -or -not "$($saved.token)") {
            Step 'Done: import the dashboards'
            Info "No saved Grafana token for this install: import $(@($files.Dashboard, $files.Overview) -join ' and ') in Grafana (Dashboards > New > Import),"
            Info 'or give a token once: .\install.ps1 -Upgrade -GrafanaUrl <address> -GrafanaToken (Read-Host -AsSecureString ''Token''), kept for next time.'
            exit 3      # done, with something to do (Invoke-TrayAction.ps1 keeps the tray's window open)
        }
        Step "Sending the dashboards to Grafana at $(Protect-Url $url)"
        $t = New-Object Security.SecureString; foreach ($ch in "$($saved.token)".ToCharArray()) { $t.AppendChar($ch) }; $t.MakeReadOnly()
        $conn = New-GrafanaConnection -Url $url -Token $t
        $check = Test-GrafanaConnection $conn -Datasource $dashArgs.Datasource
        if (-not $check.Ok) { throw "Nothing was sent: $($check.Problems -join ' ') The dashboards are in $outputDir." }
        $folder = Initialize-GrafanaFolder $conn
        $null = & (Join-Path $PSScriptRoot 'import-dashboard.ps1') -Connection $conn -FolderUid $folder -DashboardUpdate $update `
            -DashboardPath (@($files.Dashboard, $files.Overview, $files.Case) | Where-Object { $_ })
        # The case display's kiosk copy follows the hardware too, when the install made one.
        if ($files.Case -and (& $get 'kioskUrl' '') -and $check.CanShare) {
            $gpu = $new.Gpu
            $null = Publish-KioskDashboard $conn -FolderUid $folder -CaseDisplay $files.Case -HostName ([Net.Dns]::GetHostName()) -Gpu $(if ($gpu) { "$($gpu.Sensor)" }) -DatasourceUid $check.DatasourceUid
            Ok 'Updated the case display''s kiosk copy (same link)'
        }
    }
    Step 'Done'
    Info "The hardware profile and dashboards are in $outputDir."
} finally {
    # New files are owned by whoever wrote them: protected again, also when the rescan stopped early.
    $why = Initialize-OutputDirectory -Path $outputDir -InstallRoot $installRoot -DataRoot $DataRoot
    if ($why) { Write-Warning "The files in $outputDir could not be protected: $why" }
}
