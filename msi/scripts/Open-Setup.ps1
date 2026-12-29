<#
.SYNOPSIS
Opens the setup wizard of the installed package: the Start menu entry, and the checkbox on the installer's last page.

.DESCRIPTION
Runs without administrator rights. With the app in the package it starts app\wintelefluxana.exe setup, which asks for them
itself; without it, it asks for them (the UAC prompt) and starts install.ps1 -Interactive from the package's folder. It
does nothing as SYSTEM or without a desktop session, and it
starts nothing when the folder is not the installed package's or could be changed by non-administrators.

Exit codes: 0 started, cancelled at the UAC prompt, or nothing to do here | 1 not started.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'PackageActions.psm1') -Force
$me = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not (Test-WtfSetupSession -UserSid $me.User.Value -SessionId ([Diagnostics.Process]::GetCurrentProcess().SessionId) -Interactive ([Environment]::UserInteractive))) {
    Write-Output 'No setup window is opened as SYSTEM or without a desktop session.'
    exit 0
}
function Show-Problem([string]$Text) {
    Add-Type -AssemblyName System.Windows.Forms
    $null = [Windows.Forms.MessageBox]::Show($Text, 'wintelefluxana setup', 'OK', 'Warning')
}
try {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $root 'scripts\Wtf.Common.psm1') -Force
    # Only the installed package's folder, changeable by administrators only, is started elevated.
    $package = Get-WtfPackage -Folder $root
    if (-not $package.IsPackage) {
        $why = if ($package.Problem) { $package.Problem } else { "$root is not the folder of the installed package" }
        Show-Problem "Setup was not started: $why.`n`nRepair or reinstall the wintelefluxana package."
        exit 1
    }
    $launch = Get-WtfSetupLaunch -Folder $root -SystemDirectory ([Environment]::GetFolderPath('System'))
    try { Start-Process @launch } catch [ComponentModel.Win32Exception] { Write-Output 'The administrator prompt was cancelled: nothing was started.' }
} catch {
    Show-Problem "Setup could not be started: $($_.Exception.Message)"
    exit 1
}
exit 0
