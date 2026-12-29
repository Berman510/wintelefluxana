# The PawnIO driver, for the 2.0 collector on LibreHardwareMonitor: LibreHardwareMonitor reads the CPU, the
# motherboard and the memory modules through it. Only with the user's consent, and optional: without it, or when
# installing it fails, the install goes on with fewer sensors.
#
# PawnIO is separate software by namazso with its own license (its setup is freeware, the driver GPL-2.0).
# wintelefluxana never bundles it, never upgrades or replaces one that is there, and removes only the one its
# own installer installed, when asked.
Set-StrictMode -Version 2
Import-Module (Join-Path $PSScriptRoot 'Wtf.Tui.psm1')
Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')   # Get-WingetPath, Invoke-Winget

$script:WingetId = 'namazso.PawnIO'
$script:HomeUrl = 'https://pawnio.eu'
$script:UninstallKeys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\PawnIO'

function Get-PawnIOUninstallEntry {
    <# PawnIO's entry in Windows' installed apps: Key, Version, InstallLocation; nothing when it is not installed. #>
    param([string[]]$Keys = $script:UninstallKeys)
    foreach ($k in $Keys) {
        $e = Get-ItemProperty -LiteralPath $k -ErrorAction SilentlyContinue
        if (-not $e) { continue }
        $value = { param($n) if ($e.PSObject.Properties[$n]) { "$($e.$n)" } else { '' } }
        [pscustomobject]@{ DisplayName = (& $value 'DisplayName'); Version = (& $value 'DisplayVersion'); InstallLocation = (& $value 'InstallLocation')
            Key = "$($e.PSPath)" -replace '^Microsoft\.PowerShell\.Core\\Registry::', '' }
    }
}

function Get-PawnIOSignatureProblem {
    <# Why an installed PawnIO is not the author's ('' when it is): its library must carry namazso's valid signature. #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$InstallLocation)
    if (-not $InstallLocation) { return 'its folder is not recorded in Windows'' installed apps' }
    $file = Join-Path $InstallLocation 'PawnIOLib.dll'
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return "$file is missing" }
    $s = Get-AuthenticodeSignature -LiteralPath $file
    $by = if ($s.SignerCertificate) { $s.SignerCertificate.GetNameInfo([Security.Cryptography.X509Certificates.X509NameType]::SimpleName, $false) } else { 'nobody' }
    if ("$($s.Status)" -ne 'Valid' -or $by -cne 'namazso.eu') { return "$file is not validly signed by namazso.eu (status $($s.Status), signed by $by)" }
    ''
}

function Test-PawnIOWinget { [bool](Get-WingetPath) }

function Invoke-PawnIOWinget {
    <# Runs winget with its output on screen; returns the exit code. #>
    param([Parameter(Mandatory)][string[]]$Arguments)
    Invoke-Winget -Arguments $Arguments
}

function Install-PawnIOPackage {
    <#
    Installs PawnIO from its WinGet package (WinGet checks the download's SHA-256), interactively: PawnIO's own setup
    opens. Never over one that is there. Returns Ok, Message and Entry: the uninstall entry that appeared, which is
    what shows later that this copy is the one wintelefluxana installed.
    #>
    $result = { param([bool]$ok, [string]$message, $entry) [pscustomobject]@{ Ok = $ok; Message = $message; Entry = $entry } }
    if (@(Get-PawnIOUninstallEntry).Count) { return (& $result $false 'PawnIO is already installed; it is left as it is.' $null) }
    if (-not (Test-PawnIOWinget)) { return (& $result $false "WinGet (App Installer) is not available on this PC. You can install PawnIO from $script:HomeUrl yourself." $null) }
    $code = Invoke-PawnIOWinget -Arguments @('install', '--id', $script:WingetId, '--exact', '--source', 'winget', '--interactive')
    $entry = @(Get-PawnIOUninstallEntry) | Select-Object -First 1
    if (-not $entry) { return (& $result $false "PawnIO was not installed (WinGet exit code 0x$('{0:X8}' -f $code): cancelled or failed). You can install it from $script:HomeUrl later." $null) }
    $why = Get-PawnIOSignatureProblem -InstallLocation $entry.InstallLocation
    if ($why) { return (& $result $false "PawnIO was installed, but $why. Remove it in Settings > Apps > Installed apps unless you know why." $entry) }
    & $result $true "PawnIO $($entry.Version) installed through WinGet$(if ($code -in 3010, 1641) { '; Windows asks for a restart before it works. After that, run .\rescan-hardware.ps1 for the new sensors' })" $entry
}

function Uninstall-PawnIOPackage {
    <# Removes PawnIO through WinGet, interactively. Only for the copy the installer installed (uninstall.ps1 checks). #>
    if (-not (Test-PawnIOWinget)) { return [pscustomobject]@{ Ok = $false; Message = 'WinGet (App Installer) is not available on this PC: remove PawnIO in Settings > Apps > Installed apps.' } }
    $code = Invoke-PawnIOWinget -Arguments @('uninstall', '--id', $script:WingetId, '--exact', '--source', 'winget', '--interactive')
    if ($code -in 0, 3010, 1641) { return [pscustomobject]@{ Ok = $true; Message = "PawnIO removed through WinGet$(if ($code) { '; Windows asks for a restart to finish' })" } }
    [pscustomobject]@{ Ok = $false; Message = "WinGet exited with code 0x$('{0:X8}' -f $code): PawnIO was not removed (cancelled or failed). Remove it in Settings > Apps > Installed apps if you want." }
}

function Invoke-PawnIOOffer {
    <#
    Offers the driver when it is missing. Returns Message ('' when there is nothing to say), Planned (what -WhatIf
    would do), Installed (the entry of the PawnIO this run installed) and Declined (a person said no: not asked again
    by the next upgrade). -AllowInstall: consent given on the command line. -Declined: an earlier no. Never throws
    and never stops the install: the driver is optional.
    #>
    param([switch]$CanPrompt, [switch]$AllowInstall, [switch]$Declined, [switch]$Plan)
    $r = [pscustomobject]@{ Message = ''; Planned = ''; Installed = $null; Declined = [bool]$Declined }
    if (@(Get-PawnIOUninstallEntry).Count) { $r.Declined = $false; return $r }
    $how = "To add it later: .\install.ps1 -Upgrade -InstallPawnIO, or install it from $script:HomeUrl and run .\rescan-hardware.ps1."
    if ($Plan) { if ($Declined -and -not $AllowInstall) { $r.Message = $how } else { $r.Planned = "install the PawnIO driver with WinGet ($script:WingetId, its setup opens), if you agree or pass -InstallPawnIO" }; return $r }
    if (-not $AllowInstall) {
        if ($Declined -or -not $CanPrompt) { $r.Message = $how; return $r }
        Write-Host "    PawnIO is a separate kernel driver by namazso ($script:HomeUrl), with its own license; it is not part of wintelefluxana." -ForegroundColor DarkGray
        Write-Host '    Other hardware tools use it too. Without it the install works, with fewer sensors.' -ForegroundColor DarkGray
        $i = Read-TuiMenu -Title 'Install the PawnIO driver?' -Options @(
            [pscustomobject]@{ Label = 'Yes, install it with WinGet'; Description = "package $script:WingetId; its own setup opens. Adds CPU temperatures and power, motherboard, fan and memory module sensors" }
            [pscustomobject]@{ Label = 'No, go on without it'; Description = 'those sensors will be missing; it can be added later' })
        if ($i -ne 0) { $r.Declined = $true; $r.Message = $how; return $r }
    }
    try { $x = Install-PawnIOPackage } catch { $x = [pscustomobject]@{ Ok = $false; Message = "PawnIO could not be installed: $($_.Exception.Message)"; Entry = $null } }
    $r.Declined = $false; $r.Installed = $x.Entry
    $r.Message = if ($x.Ok) { $x.Message } else { "$($x.Message) The install goes on without its sensors." }
    $r
}

Export-ModuleMember -Function Get-PawnIOUninstallEntry, Get-PawnIOSignatureProblem, Test-PawnIOWinget, Invoke-PawnIOWinget, Install-PawnIOPackage, Uninstall-PawnIOPackage, Invoke-PawnIOOffer
