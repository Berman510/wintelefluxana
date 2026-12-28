<#
.SYNOPSIS
Run by Windows Installer (as SYSTEM, without a window) when the package is uninstalled, before its files are removed.

.DESCRIPTION
It runs uninstall.ps1 -NonInteractive (the local history is kept) only for a collector that was set up or taken over
by the package's installer. Any other collector stays, with its tray and setup folder, and the output (in the Windows
Installer log) says so. Without a collector there is nothing to do, which is also the case after Remove-Package.ps1
has run the uninstaller. A non-zero exit code (the uninstaller's, or an install record that cannot be read or trusted)
makes Windows Installer roll the removal back. Not run by a repair or by an upgrade to another version of the package.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
try {
    $root = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $PSScriptRoot 'PackageActions.psm1') -Force
    Import-Module (Join-Path $root 'scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $root 'scripts\Uninstall.psm1') -Force
    $winPs = "$([Environment]::GetFolderPath('System'))\WindowsPowerShell\v1.0\powershell.exe"
    $found = Get-WtfCollectorRecord -DefaultManifest (Get-WtfManifestPath) -Service @(Get-WtfCollectorService)
    $plan = Get-WtfPackageRemovalPlan -Found $found -PackageVersion (Get-WtfVersion)
    $r = Invoke-WtfCollectorRemoval -Plan $plan -Uninstall {
        param($dataRoot)
        # The uninstaller's output goes to the Windows Installer log; it prints no credentials.
        & $winPs -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'uninstall.ps1') -NonInteractive -DataRoot $dataRoot | Out-Host
        $LASTEXITCODE
    }
    Write-Output $r.Message
    if (-not $r.Code) {
        foreach ($k in $plan.Keep) {
            if (-not "$($k.Manifest.paths.installRoot)") { continue }
            # A tray that cannot be put back does not stop the removal: the collector runs, and the log says what to do.
            try { $done = Restore-WtfTraySetupFolder -InstallRoot "$($k.Manifest.paths.installRoot)" -PackageFolder $root; if ($done) { Write-Output $done } }
            catch { Write-Output "The tray could not be checked: $($_.Exception.Message). If its Settings does not open, run install.ps1 -Upgrade from a release download." }
        }
    }
    exit $r.Code
} catch {
    Write-Output "ERROR: $($_.Exception.Message)"
    exit 1
}
