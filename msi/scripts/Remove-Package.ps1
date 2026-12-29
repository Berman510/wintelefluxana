<#
.SYNOPSIS
The Uninstall button of the entry in Windows' installed apps: WTFA's uninstaller, then the package.

.DESCRIPTION
Opens a window of its own, with administrator rights (the UAC prompt, unless Windows gave them already). For a collector that was set up or taken over by the package's
installer, it runs uninstall.ps1 -Interactive, with its choices of what to keep, and removes the package (msiexec /x)
only when that succeeded and the install manifest is gone: a cancelled or failed uninstall leaves the package and the
entry, so it can be run again. Any other collector stays, and only the package is removed; the window says so. With
nothing installed but the package, only the package is removed.

.PARAMETER InWindow
This is that window: do the work here.

.PARAMETER NonInteractive
Ask nothing: uninstall.ps1's defaults (the local history is kept), msiexec without a window. Needs to be elevated
already. For scripts and tests.

Exit codes: 0 removed | 2 not elevated (-NonInteractive, -InWindow) | 3 cancelled (nothing removed) | 1223 the administrator prompt
was cancelled | otherwise the uninstaller's or Windows Installer's exit code (the package stays).
#>
[CmdletBinding()]
param([switch]$NonInteractive, [switch]$InWindow)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$system = [Environment]::GetFolderPath('System')
$winPs = "$system\WindowsPowerShell\v1.0\powershell.exe"
$elevated = @([Security.Principal.WindowsIdentity]::GetCurrent().Groups | ForEach-Object { $_.Value }) -contains 'S-1-5-32-544'
if (-not $NonInteractive -and -not $InWindow) {
    # Also when elevated already: the button starts this script hidden, and the uninstaller's menu has to be seen.
    Import-Module (Join-Path $PSScriptRoot 'PackageActions.psm1') -Force
    $launch = Get-WtfRemovalLaunch -Script $PSCommandPath -SystemDirectory $system
    try { $p = Start-Process @launch -Wait -PassThru } catch [ComponentModel.Win32Exception] { exit 1223 }
    exit $p.ExitCode
}
if (-not $elevated) { Write-Output 'Run from an elevated PowerShell.'; exit 2 }
$code = 1
try {
    Set-Location -LiteralPath $system                 # not the package's folder, which is about to be removed
    Import-Module (Join-Path $PSScriptRoot 'PackageActions.psm1') -Force
    Import-Module (Join-Path $root 'scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $root 'scripts\Uninstall.psm1') -Force
    $package = Get-WtfPackage -Folder $root
    if (-not $package.InFolder) { throw "$root is not the folder of the installed package. Nothing was removed." }
    $manifest = Get-WtfManifestPath
    $found = Get-WtfCollectorRecord -DefaultManifest $manifest -Service @(Get-WtfCollectorService)
    $plan = Get-WtfPackageRemovalPlan -Found $found -PackageVersion (Get-WtfVersion)
    # Waits for the process itself, not for what it leaves running; .Handle is read so that ExitCode stays readable.
    function Wait-Exit([Diagnostics.Process]$Process) { $null = $Process.Handle; $Process.WaitForExit(); $Process.ExitCode }
    $uninstall = {
        param($dataRoot)
        $how = if ($NonInteractive) { '-NonInteractive' } else { '-Interactive' }
        # -NoNewWindow and not "&": capturing this block's result would redirect the uninstaller's output, and its
        # menu needs the console.
        Wait-Exit (Start-Process -FilePath $winPs -NoNewWindow -PassThru -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$root\uninstall.ps1`"", $how, '-DataRoot', "`"$dataRoot`""))
    }
    $removePackage = {
        param($productCode)
        $quiet = if ($NonInteractive) { '/qn' } else { '/passive' }
        Wait-Exit (Start-Process -FilePath "$system\msiexec.exe" -PassThru -ArgumentList @('/x', $productCode, $quiet, '/norestart'))
    }
    $r = Invoke-WtfPackageRemoval -ProductCode $package.ProductCode -Plan $plan -Uninstall $uninstall -RemovePackage $removePackage
    $code = $r.Code
    Write-Host ''
    Write-Host $r.Message -ForegroundColor $(if ($r.Removed) { 'Green' } else { 'Yellow' })
    if ($r.Removed -and (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $manifest) 'kept-components.json'))) {
        Write-Host 'Some parts were kept. To remove them later, run uninstall.ps1 from a release download.'
    }
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    $code = 1
}
if (-not $NonInteractive) { $null = Read-Host 'Press Enter to close this window' }
exit $code
