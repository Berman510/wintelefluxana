<#
.SYNOPSIS
Removes what wintelefluxana installed on this PC, using the install manifest
(C:\ProgramData\wintelefluxana\install-manifest.json) to know exactly what that is.

.DESCRIPTION
Removed: the wintelefluxana Telegraf service, its program folder, its config (which holds the
InfluxDB credentials), logs and backups; the frame-capture copy of PresentMon (-FrameCapture) and the
raw benchmark captures (%ProgramData%\wintelefluxana\captures; the results stay in the sessions);
for a -Local install also the InfluxDB/Grafana scheduled tasks, their firewall rule and their
program folders. A PresentMon installed separately is never removed, nor is HWiNFO.

Kept unless -RemoveData: the local InfluxDB data and Grafana settings/dashboards (-Local installs).
Data in a remote InfluxDB/Grafana is never touched.

Never removed: anything not recorded in the manifest. A service is only removed if it still
runs the recorded program; every folder is checked (no drive roots or system folders, and it
must sit inside the recorded install/data root) before it is deleted.

Installs made before the manifest existed (service "telegraf" in C:\Program Files\Telegraf) are
removed only when their telegraf.conf carries the wintelefluxana header.

Exit codes: 0 done | 1 error | 2 not elevated.

.EXAMPLE
.\uninstall.ps1                 # everything except local InfluxDB/Grafana data
.\uninstall.ps1 -RemoveData     # also the local InfluxDB data and Grafana settings
.\uninstall.ps1 -WhatIf         # show what would be removed
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$RemoveData,
    [string]$DataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [switch]$KeepFiles,                       # remove services/tasks only; leave program and data folders
    [switch]$Local,                           # accepted for compatibility (the manifest says whether a local stack exists)
    [string]$LocalInstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$TaskPrefix = 'wintelefluxana',   # pre-manifest -Local installs only
    [switch]$Interactive                      # always show the menu (shown anyway when run without flags in a console)
)
$ErrorActionPreference = 'Stop'
$wi = $WhatIfPreference; $WhatIfPreference = $false     # module loading would otherwise print -WhatIf noise
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Common.psm1') -Force      # first: it corrects the module path (started from PowerShell 7)
Import-Module CimCmdlets -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot 'scripts\Wtf.Tui.psm1') -Force
$WhatIfPreference = $wi

# ---- menu: with -Interactive, or when run without any flag from a console
if ($Interactive -or ($PSBoundParameters.Count -eq 0 -and (Test-TuiAvailable))) {
    if (-not (Test-TuiAvailable)) { Write-Host '-Interactive needs an interactive console.' -ForegroundColor Red; exit 2 }
    $mm = $null; try { $mm = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot $DataRoot) } catch { Write-Host $_.Exception.Message -ForegroundColor Red; exit 1 }
    $rows = [ordered]@{}
    if ($mm) {
        $rows['Installed'] = "wintelefluxana $($mm.version), $($mm.mode) mode, since $($mm.installedAt)"
        $rows['Service'] = (@($mm.services) | ForEach-Object { $_.name }) -join ', '
        $rows['Program files'] = $mm.paths.installDir
        $rows['Config + logs'] = "$($mm.paths.dataDir) (holds the InfluxDB credentials; always removed)"
        if ($mm.mode -eq 'local') { $rows['Local stack'] = "InfluxDB + Grafana, data in $DataRoot" }
    } else { $rows['Installed'] = 'no install manifest found: only a pre-2026-12 install (if any) is looked for' }
    Show-TuiSummary 'wintelefluxana uninstall' $rows
    $opts = @(@{ Label = 'Remove wintelefluxana'; Description = $(if ($mm -and $mm.mode -eq 'local') { 'keeps the local InfluxDB history and Grafana settings' } else { 'data in your InfluxDB/Grafana server is never touched' }) })
    if ($mm -and $mm.mode -eq 'local') { $opts += @{ Label = 'Remove everything, including local history'; Description = 'deletes the local InfluxDB data and Grafana settings too' } }
    $opts += @{ Label = 'Only show what would be removed'; Description = 'same as -WhatIf' }
    $opts += @{ Label = 'Cancel'; Description = 'nothing is changed' }
    $c = Read-TuiMenu -Title 'What do you want to do?' -Options $opts
    $label = if ($null -ne $c) { $opts[$c].Label } else { 'Cancel' }
    switch -Wildcard ($label) {
        'Remove everything*' { $RemoveData = [switch]$true }
        'Only show*' { $WhatIfPreference = $true }
        'Cancel' { Write-Host 'Cancelled: nothing was changed.'; exit 0 }
    }
}
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfPreference) { Write-Host 'Run from an elevated PowerShell.' -ForegroundColor Red; exit 2 }

function Info([string]$m) { Write-Host "  $m" }
function Remove-OwnedService([string]$name, [string]$binary) {
    $s = Get-ServiceInfo $name
    if (-not $s) { return }
    if ($binary -and $s.PathName -notlike "*$binary*") { Write-Warning "Service '$name' no longer runs $binary ($($s.PathName)); left untouched."; return }
    if ($PSCmdlet.ShouldProcess("service '$name'", 'Stop and remove')) {
        if ($s.State -ne 'Stopped') { Stop-Service -Name $name -Force }
        $null = Invoke-Native 'sc.exe' @('delete', $name) "Removing service $name"
        Info "Removed service '$name'"
    }
}
function Stop-ProcessesUnder([string[]]$roots) {
    $roots = @($roots | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    if (-not $roots.Count) { return }
    Get-CimInstance Win32_Process | Where-Object {
        $p = $_.ExecutablePath; $p -and @($roots | Where-Object { $p.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count
    } | ForEach-Object { if ($PSCmdlet.ShouldProcess("$($_.Name) (pid $($_.ProcessId))", 'Stop')) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
}
function Remove-Folder([string]$path, [string[]]$under, [string]$what, [string]$Kind) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return }
    if ($Kind) {
        # Only what wintelefluxana created: if anything else is in there, delete our entries and keep the folder.
        $foreign = @(Get-UnownedEntry -Path $path -Kind $Kind)
        if ($foreign.Count) {
            foreach ($e in Get-ChildItem -LiteralPath $path -Force | Where-Object { $_.Name -notin $foreign }) {
                if ($PSCmdlet.ShouldProcess($e.FullName, "Delete ($what)")) { Remove-SafePath -Path $e.FullName -Under @($path) }
            }
            Write-Warning "Kept ${path}: it also contains files wintelefluxana did not create ($(($foreign | Select-Object -First 3) -join ', '))."
            return
        }
    }
    if (-not (Test-SafeRemovalPath -Path $path -Under $under)) { Write-Warning "Not deleting '$path': it is not a safe, project-owned folder."; return }
    if ($PSCmdlet.ShouldProcess($path, "Delete folder ($what)")) { Remove-SafePath -Path $path -Under $under; Info "Deleted $path" }
}

$failed = $false
try {
    $manifestPath = Get-WtfManifestPath -DataRoot $DataRoot
    $m = Read-WtfManifest -Path $manifestPath
    if ($m) {
        Write-Host "Removing wintelefluxana $($m.version) ($($m.mode) install, recorded $($m.installedAt))" -ForegroundColor Cyan
        foreach ($s in @($m.services)) { Remove-OwnedService $s.name $s.binary }
        foreach ($t in @($m.scheduledTasks) | Where-Object { $_ }) {
            if ((Get-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess("scheduled task '$t'", 'Stop and remove')) {
                Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $t -Confirm:$false
                Info "Removed scheduled task '$t'"
            }
        }
        if ($m.paths.trayDir -and $PSCmdlet.ShouldProcess('the tray (every signed-in user)', 'Stop')) { Stop-TrayProcess -TrayDir $m.paths.trayDir }
        if ($m.mode -eq 'local' -or $m.paths.PSObject.Properties['localInfluxDb']) {     # also a local stack kept after moving to a remote InfluxDB
            Stop-ProcessesUnder @($m.paths.localInfluxDb, $m.paths.localGrafana)   # Grafana plugins run as separate processes
            if (-not $WhatIfPreference) { Start-Sleep -Seconds 2 }
        }
        foreach ($r in @($m.firewallRules) | Where-Object { $_ }) {
            Get-NetFirewallRule -DisplayName $r -ErrorAction SilentlyContinue | ForEach-Object {
                if ($PSCmdlet.ShouldProcess("firewall rule '$r'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Info "Removed firewall rule '$r'" }
            }
        }
        if (-not $KeepFiles) {
            $installRoot = $m.paths.installRoot; $dataRoot = $m.paths.dataRoot
            Remove-Folder $m.paths.installDir @($installRoot) 'Telegraf program files' -Kind InstallDir
            Remove-Folder $m.paths.localInfluxDb @($installRoot) 'local InfluxDB program files'
            Remove-Folder $m.paths.localGrafana @($installRoot) 'local Grafana program files'
            Remove-Folder $m.paths.trayDir @($installRoot) 'tray program files'
            # The installer copy the tray runs (Settings); get.ps1 -Uninstall deletes it itself when this runs from it.
            $setupDir = Join-Path $installRoot 'setup'
            if ([IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\') -ne $setupDir) { Remove-Folder $setupDir @($installRoot) 'installer copy for the tray' }
            foreach ($l in @(Get-ChildItem -LiteralPath $installRoot -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^setup\.(new|old)-[0-9a-f]{8}$' })) {
                Remove-Folder $l.FullName @($installRoot) 'setup folder left by an unfinished upgrade'
            }
            # Frame capture: only the copy in our own folder; a PresentMon that was on the PC before stays where it was.
            if ($installRoot) {
                Remove-Folder (Join-Path $installRoot 'presentmon') @($installRoot) 'frame capture (PresentMon copy)'
                Remove-Folder (Join-Path $installRoot 'presentmon.previous') @($installRoot) 'frame capture kept by an unfinished upgrade'
            }
            if ($dataRoot) { Remove-Folder (Join-Path $dataRoot 'captures') @($dataRoot) 'raw benchmark frame captures' }
            if ($dataRoot) { Remove-Folder (Join-Path $dataRoot 'diagnostics') @($dataRoot) 'diagnostics exports (copies in your own exports folder stay)' }
            if ($dataRoot) { Remove-Folder (Join-Path $dataRoot 'incidents') @($dataRoot) 'incident reports' }
            Remove-Folder $m.paths.statusDir @($dataRoot) 'collector status for the tray'
            if ((Test-Path -LiteralPath $installRoot) -and -not (Get-ChildItem -LiteralPath $installRoot -Force)) { Remove-Folder $installRoot $null 'empty program folder' }
            # The Telegraf data folder holds the InfluxDB credentials (config + backups): always removed.
            Remove-Folder $m.paths.dataDir @($dataRoot) 'Telegraf config with credentials, logs, backups' -Kind DataDir
            if ($PSCmdlet.ShouldProcess($manifestPath, 'Delete install manifest')) {
                # The manifest, the copy kept by the last upgrade, and the record of an unfinished install.
                foreach ($p in $manifestPath, "$manifestPath.previous", (Join-Path $DataRoot 'install-transaction.json'), (Join-Path $DataRoot 'grafana-token.json')) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
            }
            if ($RemoveData) { Remove-Folder $dataRoot $null 'all local data (InfluxDB history, Grafana settings)' }
            elseif (@(Get-ChildItem -LiteralPath $dataRoot -Force -ErrorAction SilentlyContinue).Count) { Info "Kept $dataRoot (local InfluxDB data / Grafana settings). Re-run with -RemoveData to delete it." }
            else { Remove-Folder $dataRoot $null 'empty data folder' }
        }
    } else {
        # ---- installs from before the manifest existed
        $found = $false
        $legacy = Get-ServiceInfo 'telegraf'
        if ($legacy) {
            $conf = Get-ServiceConfigPath $legacy.PathName
            if (Test-WintelefluxanaConfig $conf) {
                $found = $true
                Write-Host "Removing the pre-manifest wintelefluxana install (service 'telegraf', $conf)" -ForegroundColor Cyan
                Remove-OwnedService 'telegraf' $null
                if (-not $KeepFiles) {
                    $dir = Split-Path -Parent $conf
                    $known = '^(telegraf\.exe|hwinfo-telegraf-plugin\.exe|telegraf\.conf(\.bak-\d{8}-\d{6})?|telegraf(\.\d{4}-\d{2}-\d{2}-\d+)?\.log(\.\d+)?)$'
                    $others = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch $known })
                    if ($others.Count) { Write-Warning "Left $dir in place: it contains files wintelefluxana did not create." } else { Remove-Folder $dir $null 'old Telegraf install' }
                }
            } else { Write-Warning "Service 'telegraf' is not a wintelefluxana install ($($legacy.PathName)); left untouched." }
        }
        foreach ($name in "$TaskPrefix Grafana", "$TaskPrefix InfluxDB") {
            if ((Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess("scheduled task '$name'", 'Stop and remove')) {
                $found = $true
                Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $name -Confirm:$false
                Info "Removed scheduled task '$name'"
            }
        }
        if ($found -or $Local) {
            Stop-ProcessesUnder @((Join-Path $LocalInstallRoot 'influxdb'), (Join-Path $LocalInstallRoot 'grafana'))
            Get-NetFirewallRule -DisplayName "$TaskPrefix Grafana (TCP *)" -ErrorAction SilentlyContinue | ForEach-Object {
                if ($PSCmdlet.ShouldProcess("firewall rule '$($_.DisplayName)'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Info "Removed firewall rule '$($_.DisplayName)'" }
            }
            if (-not $KeepFiles) {
                Remove-Folder (Join-Path $LocalInstallRoot 'influxdb') @($LocalInstallRoot) 'local InfluxDB program files'
                Remove-Folder (Join-Path $LocalInstallRoot 'grafana') @($LocalInstallRoot) 'local Grafana program files'
                if ($RemoveData) { Remove-Folder $DataRoot $null 'all local data' }
                elseif (Test-Path -LiteralPath $DataRoot) { Info "Kept $DataRoot (collected data, Grafana settings). Re-run with -RemoveData to delete it." }
            }
        }
        if (-not $found -and -not $Local) { Write-Host 'No wintelefluxana installation found on this PC.' }
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    $failed = $true
}
if ($failed) { exit 1 }
