<#
.SYNOPSIS
Run by Windows Installer (as SYSTEM, without a window) when the package is uninstalled, before its files are removed.

.DESCRIPTION
With an install manifest it runs uninstall.ps1 -NonInteractive (the local history is kept); without one there is
nothing to do, which is also the case after Remove-Package.ps1 has run the uninstaller. A non-zero exit code makes
Windows Installer roll the removal back. Not run by a repair or by an upgrade to another version of the package.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
try {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'PackageActions.psm1') -Force
    Import-Module (Join-Path $root 'scripts\Wtf.Common.psm1') -Force
    $winPs = "$([Environment]::GetFolderPath('System'))\WindowsPowerShell\v1.0\powershell.exe"
    $r = Invoke-WtfCollectorRemoval -ManifestPath (Get-WtfManifestPath) -Uninstall {
        # The uninstaller's output goes to the Windows Installer log; it prints no credentials.
        & $winPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'uninstall.ps1') -NonInteractive | Out-Host
        $LASTEXITCODE
    }
    Write-Output $r.Message
    exit $r.Code
} catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
