<#
.SYNOPSIS
Removes the telegraf service and (unless -KeepFiles) its install folder.
Data already in InfluxDB and the Grafana dashboard are not touched.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$InstallDir = 'C:\Program Files\Telegraf',
    [switch]$KeepFiles
)
$ErrorActionPreference = 'Stop'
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
