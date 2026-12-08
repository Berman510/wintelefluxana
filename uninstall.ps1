<#
.SYNOPSIS
Removes the telegraf service and (unless -KeepFiles) its install folder.
With -Local, also removes the InfluxDB and Grafana that install.ps1 -Local put on this PC.

.DESCRIPTION
Without -Local, data in your InfluxDB server and the Grafana dashboard are not touched.

With -Local: stops and removes the "wintelefluxana InfluxDB" / "wintelefluxana Grafana"
scheduled tasks, the Grafana firewall rule and the programs in C:\Program Files\wintelefluxana.
The collected data, Grafana settings and dashboard in C:\ProgramData\wintelefluxana are KEPT
unless you also pass -RemoveData.

.EXAMPLE
.\uninstall.ps1                       # Telegraf only
.\uninstall.ps1 -Local                # + local InfluxDB/Grafana programs (data kept)
.\uninstall.ps1 -Local -RemoveData    # everything, including the collected history
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InstallDir = 'C:\Program Files\Telegraf',
    [switch]$KeepFiles,
    [switch]$Local,
    [switch]$RemoveData,
    [string]$LocalInstallRoot = (Join-Path $env:ProgramFiles 'wintelefluxana'),
    [string]$LocalDataRoot = (Join-Path $env:ProgramData 'wintelefluxana'),
    [string]$TaskPrefix = 'wintelefluxana'
)
$ErrorActionPreference = 'Stop'
Import-Module CimCmdlets -WhatIf:$false -ErrorAction SilentlyContinue   # avoids -WhatIf noise from the module auto-loading
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'Run from an elevated PowerShell.' }
$svc = Get-Service telegraf -ErrorAction SilentlyContinue
if ($svc -and $PSCmdlet.ShouldProcess('telegraf service', 'Stop and remove')) {
    if ($svc.Status -ne 'Stopped') { Stop-Service telegraf -Force }
    & sc.exe delete telegraf | Out-Null
    Write-Host 'Removed telegraf service'
}
if (-not $KeepFiles -and (Test-Path $InstallDir) -and $PSCmdlet.ShouldProcess($InstallDir, 'Delete folder')) {
    Remove-Item $InstallDir -Recurse -Force
    Write-Host "Deleted $InstallDir"
}

if (-not $Local) {
    if ($RemoveData) { Write-Warning '-RemoveData only applies together with -Local.' }
    return
}

foreach ($name in "$TaskPrefix Grafana", "$TaskPrefix InfluxDB") {
    if ((Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue) -and $PSCmdlet.ShouldProcess("scheduled task '$name'", 'Stop and remove')) {
        Stop-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
        Unregister-ScheduledTask -TaskName $name -Confirm:$false
        Write-Host "Removed scheduled task '$name'"
    }
}
# Grafana's plugins run as separate processes: stop everything still running from the stack's folders.
$roots = @($LocalInstallRoot, $LocalDataRoot) | ForEach-Object { $_.TrimEnd('\') + '\' }
Get-CimInstance Win32_Process | Where-Object {
    $p = $_.ExecutablePath; $p -and @($roots | Where-Object { $p.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) }).Count
} | ForEach-Object { if ($PSCmdlet.ShouldProcess("$($_.Name) (pid $($_.ProcessId))", 'Stop')) { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue } }
Start-Sleep -Seconds 2

Get-NetFirewallRule -DisplayName "$TaskPrefix Grafana*" -ErrorAction SilentlyContinue | ForEach-Object {
    if ($PSCmdlet.ShouldProcess("firewall rule '$($_.DisplayName)'", 'Remove')) { Remove-NetFirewallRule -Name $_.Name; Write-Host "Removed firewall rule '$($_.DisplayName)'" }
}
if ((Test-Path $LocalInstallRoot) -and $PSCmdlet.ShouldProcess($LocalInstallRoot, 'Delete folder')) {
    Remove-Item $LocalInstallRoot -Recurse -Force
    Write-Host "Deleted $LocalInstallRoot"
}
if (Test-Path $LocalDataRoot) {
    if ($RemoveData) {
        if ($PSCmdlet.ShouldProcess($LocalDataRoot, 'Delete folder (all collected data and Grafana settings)')) {
            Remove-Item $LocalDataRoot -Recurse -Force
            Write-Host "Deleted $LocalDataRoot"
        }
    } else {
        Write-Host "Kept $LocalDataRoot (collected data, Grafana settings). Re-run with -RemoveData to delete it."
    }
}
