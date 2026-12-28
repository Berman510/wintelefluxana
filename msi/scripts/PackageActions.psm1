# What the scripts of the Windows Installer package decide (Open-Setup, Remove-Package, Remove-Collector),
# apart from what they do, so every case can be tested without elevating, installing or removing anything.
# Windows PowerShell 5.1 compatible; imports nothing.

function Test-WtfSetupSession {
    <#
    Whether a window may be opened for someone here: not as SYSTEM, not in the services' session 0, and not in a
    session without a desktop (a service, a management agent, a scheduled task that runs while signed out).
    #>
    param([Parameter(Mandatory)][string]$UserSid, [Parameter(Mandatory)][int]$SessionId, [Parameter(Mandatory)][bool]$Interactive)
    $UserSid -ne 'S-1-5-18' -and $SessionId -ne 0 -and $Interactive
}

function Get-WtfSetupLaunch {
    <#
    How the setup wizard is started from the package's folder: Windows PowerShell by its full path, elevated, through
    Invoke-TrayAction.ps1 as the tray does, so the window closes when it worked and stays when there is something to read.
    #>
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$SystemDirectory)
    $root = $Folder.TrimEnd('\')
    @{
        FilePath         = "$SystemDirectory\WindowsPowerShell\v1.0\powershell.exe"
        WorkingDirectory = $SystemDirectory          # not the package's folder: an open window must not keep it from being removed
        Verb             = 'RunAs'
        ArgumentList     = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$root\scripts\Invoke-TrayAction.ps1`"", '-Script', 'install.ps1', '-Interactive')
    }
}

function Invoke-WtfCollectorRemoval {
    <#
    Before Windows Installer removes the package's files (msiexec /x): the collector is uninstalled first, when there
    is one. -Uninstall runs uninstall.ps1 and returns its exit code; anything but 0 stops the removal of the package.
    Returns Code (0: go on) and Message.
    #>
    param([Parameter(Mandatory)][string]$ManifestPath, [Parameter(Mandatory)][scriptblock]$Uninstall)
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        return [pscustomobject]@{ Code = 0; Message = "No collector install is recorded ($ManifestPath): only the package is removed." }
    }
    $code = [int](& $Uninstall)
    if ($code) { return [pscustomobject]@{ Code = $code; Message = "uninstall.ps1 did not finish (exit code $code): the package is not removed. Run uninstall.ps1 from an elevated PowerShell to see why." } }
    [pscustomobject]@{ Code = 0; Message = 'The collector is uninstalled.' }
}

function Invoke-WtfPackageRemoval {
    <#
    The entry in Windows' installed apps: WTFA's uninstaller first, with its choices, then the package. The package
    (and so the entry) is removed only when the uninstaller succeeded AND the install manifest is gone: a cancelled or
    failed uninstall, or one that only showed what it would remove, leaves both.
    -Uninstall runs uninstall.ps1 and returns its exit code; -RemovePackage runs msiexec /x and returns its exit code.
    Returns Code (0: removed; 3: cancelled; otherwise failed), Removed and Message.
    #>
    param([Parameter(Mandatory)][string]$ProductCode, [Parameter(Mandatory)][string]$ManifestPath,
          [Parameter(Mandatory)][scriptblock]$Uninstall, [Parameter(Mandatory)][scriptblock]$RemovePackage)
    $result = { param([int]$code, [bool]$removed, [string]$message) [pscustomobject]@{ Code = $code; Removed = $removed; Message = $message } }
    # Goes to msiexec's command line: a product code and nothing else.
    if ($ProductCode -notmatch '^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$') {
        return (& $result 1 $false "The package's product code is not recorded ('$ProductCode'). Nothing was removed. Repair the package, then try again.")
    }
    if (Test-Path -LiteralPath $ManifestPath) {
        $code = [int](& $Uninstall)
        if ($code -eq 3) { return (& $result 3 $false 'Cancelled: nothing was removed.') }
        if ($code) { return (& $result $code $false "The uninstaller did not finish (exit code $code): see above. wintelefluxana stays in the installed apps, so you can try again.") }
        if (Test-Path -LiteralPath $ManifestPath) { return (& $result 1 $false 'wintelefluxana is still installed, so its package was not removed.') }
    }
    $code = [int](& $RemovePackage $ProductCode)
    if ($code -notin 0, 1641, 3010) { return (& $result $code $false "Windows Installer could not remove the package (exit code $code). Try again from the installed apps.") }
    & $result 0 $true 'wintelefluxana was removed.'
}

Export-ModuleMember -Function Test-WtfSetupSession, Get-WtfSetupLaunch, Invoke-WtfCollectorRemoval, Invoke-WtfPackageRemoval
