<#
.SYNOPSIS
Pauses or resumes collection: the Telegraf service, and with a local install (-Local) the local
InfluxDB and Grafana too. HWiNFO is never touched.

.DESCRIPTION
Run elevated; the tray starts it through the normal UAC prompt after checking that only
administrators can change this folder. It takes no paths: the status folder comes from tray.json
next to this script, the services and tasks from the install manifest, so the tray (which runs as
the user) can choose only the action.

A pause lasts until Resume, also across restarts: the service and tasks are set not to start at
boot until Resume puts back how they started before. An install with -ResumeAfterRestart (a
choice in the installer) ends a pause at the next restart instead. -KeepAfterRestart:$true or
:$false overrides the install's choice for one pause.

The pause is recorded in collection.json in the status folder. Once Telegraf runs again it writes
the paused span to InfluxDB as a dashboard marker (Get-CollectionEvent.ps1), so the gap does not
look like an outage.

.EXAMPLE
.\Set-Collection.ps1 -Action Pause
.\Set-Collection.ps1 -Action Pause -KeepAfterRestart:$false     # this pause ends at the next restart
.\Set-Collection.ps1 -Action Resume
#>
[CmdletBinding()]
param([Parameter(Mandatory)][ValidateSet('Pause', 'Resume')][string]$Action, [switch]$KeepAfterRestart)
$ErrorActionPreference = 'Stop'
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Set-Collection.ps1 needs administrator rights (the tray asks through UAC).'
}
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Tray.psm1') -Force

$tray = Read-TraySettings -Path (Join-Path $PSScriptRoot 'tray.json')
if (-not $tray.StatusFile) { throw 'tray.json names no status folder.' }
$statusDir = Split-Path -Parent $tray.StatusFile
$statePath = Join-Path $statusDir 'collection.json'
# What is read and written there decides what this elevated script does: only in a folder nobody else can change or redirect.
$why = Get-AncestorTrustProblem -Path $statusDir
if (-not $why -and (Test-Path -LiteralPath $statusDir)) { $why = Test-AdminOnlyAcl -Path $statusDir -Explain }
if ($why) { throw "The status folder $statusDir is not protected: $why. Repair: .\install.ps1 -Repair" }
$manifest = Read-WtfManifest -Path (Get-WtfManifestPath -DataRoot (Split-Path -Parent $statusDir))
if (-not $manifest) { throw 'No wintelefluxana installation is recorded.' }
$service = @($manifest.services | ForEach-Object { $_.name } | Where-Object { $_ })[0]
if (-not $service) { throw 'The install manifest records no collector service.' }
$local = $manifest.mode -eq 'local'
# The install decides whether a pause outlasts a restart (default: it does), unless the caller says.
if (-not $PSBoundParameters.ContainsKey('KeepAfterRestart')) { $KeepAfterRestart = [switch](-not ($manifest.settings -and $manifest.settings.resumeAfterRestart)) }
# The local InfluxDB and Grafana tasks (not the tray's own task).
$tasks = if ($local) { @($manifest.scheduledTasks | Where-Object { $_ -and $_ -ne 'wintelefluxana-tray' }) } else { @() }
$roots = if ($local) { @($manifest.paths.localGrafana, $manifest.paths.localInfluxDb) | Where-Object { $_ } } else { @() }

function Write-State($State) {
    # Users read it (the tray shows the pause); only administrators and SYSTEM change it.
    Write-AtomicBytes -Path $statePath -Bytes ((New-Object Text.UTF8Encoding $false).GetBytes(($State | ConvertTo-Json))) -Security (New-PublicReadSecurity)
}
function Stop-Under([string]$Root) {
    # Grafana's plugins run as separate processes; a stopped task does not end them.
    $r = $Root.TrimEnd('\') + '\'
    Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith($r, [StringComparison]::OrdinalIgnoreCase) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue; Wait-Process -Id $_.ProcessId -Timeout 10 -ErrorAction SilentlyContinue }
}

$current = Read-TrayCollectionState -Path $statePath
if ($Action -eq 'Pause') {
    if ($current.Paused -and (Get-Service $service).Status -ne 'Running') { Write-Host 'Collection is already paused.'; exit 0 }
    $svc = Get-CimInstance Win32_Service -Filter "Name='$service'"
    $state = [ordered]@{ state = 'paused'; pausedAt = [DateTime]::UtcNow.ToString('o'); keepAfterRestart = [bool]$KeepAfterRestart
        scope = $(if ($local) { 'local' } else { 'remote' }); serviceStart = $(if ($svc.DelayedAutoStart) { 'delayed-auto' } else { "$($svc.StartMode)".ToLower() }) }
    Write-State $state
    # Telegraf first: stopping it flushes what it holds to InfluxDB, which is still running.
    Stop-Service -Name $service
    if ($local) {
        foreach ($t in $tasks) { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue }
        foreach ($r in $roots) { Stop-Under $r }
    }
    if ($KeepAfterRestart) {
        & sc.exe config $service start= demand | Out-Null
        foreach ($t in $tasks) { Disable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null }
    }
    Write-Host "Paused: $service$(if ($local) { ', the local InfluxDB and Grafana' })$(if ($KeepAfterRestart) { ' (also after a restart)' })."
} else {
    $raw = if ([IO.File]::Exists($statePath)) { [IO.File]::ReadAllText($statePath) | ConvertFrom-Json } else { $null }
    # Put back how things started at boot (a pause kept after a restart changed it).
    $start = "$($raw.serviceStart)"
    if ($start -notin 'auto', 'delayed-auto', 'demand', 'manual') { $start = 'delayed-auto' }
    if ($start -eq 'manual') { $start = 'demand' }
    & sc.exe config $service start= $start | Out-Null
    foreach ($t in $tasks) { Enable-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue | Out-Null }
    if ($local) {
        # InfluxDB before Grafana and Telegraf (Telegraf retries anyway; this avoids a burst of errors).
        foreach ($t in @($tasks | Sort-Object { if ($_ -match 'Influx') { 0 } else { 1 } })) { Start-ScheduledTask -TaskName $t }
    }
    Start-Service -Name $service
    # The record stays "paused" until Telegraf's own check sees it running again and writes the
    # marker (Get-CollectionEvent.ps1); the tray already treats a running collector as resumed.
    Write-Host "Resumed: $service$(if ($local) { ', the local InfluxDB and Grafana' })."
}
