# What the scripts of the Windows Installer package decide (Open-Setup, Remove-Package, Remove-Collector),
# apart from what they do, so every case can be tested without elevating, installing or removing anything.
# Windows PowerShell 5.1 compatible; imports nothing (the scripts import Wtf.Common and Uninstall first).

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
    How setup is started from the package's folder. With the app (2.0): app\wintelefluxana.exe setup, which asks for
    administrator rights itself, so it is started as this user. Without it, the setup wizard of 1.x: Windows PowerShell by
    its full path, elevated, through Invoke-TrayAction.ps1 as the tray does, so the window closes when it worked and stays
    when there is something to read.
    #>
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$SystemDirectory)
    $root = $Folder.TrimEnd('\')
    $app = "$root\app\wintelefluxana.exe"
    if ([IO.File]::Exists($app)) { return @{ FilePath = $app; WorkingDirectory = $SystemDirectory; ArgumentList = @('setup') } }
    @{
        FilePath         = "$SystemDirectory\WindowsPowerShell\v1.0\powershell.exe"
        WorkingDirectory = $SystemDirectory          # not the package's folder: an open window must not keep it from being removed
        Verb             = 'RunAs'
        ArgumentList     = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$root\scripts\Invoke-TrayAction.ps1`"", '-Script', 'install.ps1', '-Interactive')
    }
}

function Get-WtfRemovalLaunch {
    <#
    How the Uninstall button's work is started: elevated, and always in a window of its own. The button's own window is
    hidden, and Windows may start the button elevated already, so being elevated does not mean that anyone sees it.
    #>
    param([Parameter(Mandatory)][string]$Script, [Parameter(Mandatory)][string]$SystemDirectory)
    @{
        FilePath         = "$SystemDirectory\WindowsPowerShell\v1.0\powershell.exe"
        WorkingDirectory = $SystemDirectory
        Verb             = 'RunAs'
        WindowStyle      = 'Normal'
        ArgumentList     = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-InWindow')
    }
}

function Get-WtfCollectorRecord {
    <#
    Every collector install that removing the package has to consider: the record in the default data folder, and
    the record of any registered collector service that keeps its config elsewhere (an install with its own -DataDir
    records itself two folders above that config, where uninstall.ps1 looks only with -DataRoot).
    -Service: Name and PathName of the collector services (Get-WtfCollectorService).
    Returns Records (ManifestPath, DataRoot, Manifest; Problem: why the file cannot be read or trusted, as
    uninstall.ps1 judges it) and Unrecorded (names of collector services no record was found for).
    Needs Read-WtfManifest and Get-ServiceConfigPath (Wtf.Common) and Get-ProtectedFileProblem (Uninstall).
    #>
    param([Parameter(Mandatory)][string]$DefaultManifest, [AllowEmptyCollection()][object[]]$Service = @(),
          [scriptblock]$TrustProblem = { param($path) Get-ProtectedFileProblem -Path $path })
    $paths = [ordered]@{ $DefaultManifest = $true }      # keys ignore case, as paths do
    $where = @{}
    foreach ($s in $Service) {
        $config = Get-ServiceConfigPath $s.PathName
        if (-not $config) { continue }
        # [IO.Path], not Join-Path and Split-Path: those fail on a drive that is no longer there.
        $dataDir = [IO.Path]::GetDirectoryName($config)
        $dataRoot = if ($dataDir) { [IO.Path]::GetDirectoryName($dataDir) }
        if (-not $dataRoot) { continue }
        $where[$s.Name] = [IO.Path]::GetFullPath([IO.Path]::Combine($dataRoot, 'install-manifest.json'))
        $paths[$where[$s.Name]] = $true
    }
    $records = @(foreach ($path in @($paths.Keys)) {
            if (-not (Test-Path -LiteralPath $path)) { continue }
            $r = [pscustomobject]@{ ManifestPath = $path; DataRoot = (Split-Path -Parent $path); Manifest = $null; Problem = '' }
            try {
                $r.Problem = "$(& $TrustProblem $path)"
                if (-not $r.Problem) { $r.Manifest = Read-WtfManifest -Path $path }
            } catch { $r.Problem = "$path cannot be read ($($_.Exception.Message))" }
            $r
        })
    $listed = @($records | ForEach-Object { if ($_.Manifest) { @($_.Manifest.services) | ForEach-Object { "$($_.name)" } } })
    [pscustomobject]@{
        Records    = $records
        Unrecorded = @($Service | Where-Object { $_.Name -notin $listed -and -not ($where[$_.Name] -and (Test-Path -LiteralPath $where[$_.Name])) } | ForEach-Object { $_.Name })
    }
}

function Get-WtfPackageRemovalPlan {
    <#
    What removing the package does with what Get-WtfCollectorRecord found. A collector is uninstalled only when its
    last successful install, upgrade or repair ran from the package's folder (installedFromPackage in its manifest):
    one installed from a ZIP or get.ps1 stays, also when the package was installed over it and setup never ran. A
    record newer than the package stays too: an older uninstall.ps1 does not run against it. A record that cannot be
    read or trusted refuses the removal: it is not taken to mean that there is nothing to uninstall.
    Returns Refuse ('' to go on), Uninstall (records), Keep (records) and Notes (what stays, and why).
    #>
    param([Parameter(Mandatory)]$Found, [Parameter(Mandatory)][string]$PackageVersion)
    $uninstall = @(); $keep = @(); $notes = @()
    $refuse = @($Found.Records | Where-Object { $_.Problem } | ForEach-Object { "$($_.Problem). It may not have been written by wintelefluxana's installer, so nothing was uninstalled and the package is not removed. If it is yours, make it and its folder changeable by administrators only and try again." })
    foreach ($r in @($Found.Records | Where-Object { -not $_.Problem })) {
        $flag = $r.Manifest.PSObject.Properties['installedFromPackage']
        $version = "$($r.Manifest.version)"
        if (-not ($flag -and $flag.Value -is [bool] -and $flag.Value)) {
            $keep += $r
            $notes += "The collector recorded in $($r.ManifestPath) was not set up by this package: it stays installed, with its tray and settings. To remove it, run uninstall.ps1 from the release it was installed from."
        } elseif ($version -match '^\d+\.\d+\.\d+$' -and $PackageVersion -match '^\d+\.\d+\.\d+$' -and [version]$version -gt [version]$PackageVersion) {
            $keep += $r
            $notes += "The collector recorded in $($r.ManifestPath) is version $version, newer than this package ($PackageVersion): it stays installed. To remove it, run uninstall.ps1 of version $version."
        } else { $uninstall += $r }
    }
    foreach ($name in $Found.Unrecorded) {
        $notes += "The collector service '$name' has no install record that could be found, so it may remain installed. To remove it, run uninstall.ps1 (with -DataRoot if the install had its own -DataDir)."
    }
    if (-not $Found.Records.Count -and -not $Found.Unrecorded.Count) { $notes += 'No collector install is recorded and no collector service is registered: only the package is removed.' }
    [pscustomobject]@{ Refuse = ($refuse -join ' '); Uninstall = $uninstall; Keep = $keep; Notes = $notes }
}

function Invoke-WtfCollectorRemoval {
    <#
    Before Windows Installer removes the package's files (msiexec /x): the collector is uninstalled first, when the
    plan says so (Get-WtfPackageRemovalPlan). -Uninstall runs uninstall.ps1 for the data folder it is given and returns
    its exit code; anything but 0 stops the removal of the package. Returns Code (0: go on) and Message.
    #>
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][scriptblock]$Uninstall)
    if ($Plan.Refuse) { return [pscustomobject]@{ Code = 1; Message = $Plan.Refuse } }
    $said = @($Plan.Notes)
    foreach ($r in $Plan.Uninstall) {
        if (-not (Test-Path -LiteralPath $r.ManifestPath)) { continue }      # an earlier run of the uninstaller removed it
        $code = [int](& $Uninstall $r.DataRoot)
        if ($code) { return [pscustomobject]@{ Code = $code; Message = "uninstall.ps1 did not finish (exit code $code): the package is not removed. Run uninstall.ps1 from an elevated PowerShell to see why." } }
        $said += "The collector is uninstalled ($($r.ManifestPath))."
    }
    [pscustomobject]@{ Code = 0; Message = ($said -join "`n") }
}

function Invoke-WtfPackageRemoval {
    <#
    The entry in Windows' installed apps: WTFA's uninstaller first, with its choices, then the package. The uninstaller
    runs only for a collector the package set up (Get-WtfPackageRemovalPlan); then the package (and so the entry) is
    removed only when it succeeded AND that install manifest is gone: a cancelled or failed uninstall, or one that only
    showed what it would remove, leaves both. A collector that is not the package's stays, and the message says so.
    -Uninstall runs uninstall.ps1 for the data folder it is given and returns its exit code; -RemovePackage runs
    msiexec /x and returns its exit code. Returns Code (0: removed; 3: cancelled; otherwise failed), Removed and Message.
    #>
    param([Parameter(Mandatory)][string]$ProductCode, [Parameter(Mandatory)]$Plan,
          [Parameter(Mandatory)][scriptblock]$Uninstall, [Parameter(Mandatory)][scriptblock]$RemovePackage)
    $result = { param([int]$code, [bool]$removed, [string]$message) [pscustomobject]@{ Code = $code; Removed = $removed; Message = $message } }
    # Goes to msiexec's command line: a product code and nothing else.
    if ($ProductCode -notmatch '^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$') {
        return (& $result 1 $false "The package's product code is not recorded ('$ProductCode'). Nothing was removed. Repair the package, then try again.")
    }
    if ($Plan.Refuse) { return (& $result 1 $false $Plan.Refuse) }
    foreach ($r in $Plan.Uninstall) {
        if (-not (Test-Path -LiteralPath $r.ManifestPath)) { continue }      # an earlier run of the uninstaller removed it
        $code = [int](& $Uninstall $r.DataRoot)
        if ($code -eq 3) { return (& $result 3 $false 'Cancelled: nothing was removed.') }
        if ($code) { return (& $result $code $false "The uninstaller did not finish (exit code $code): see above. wintelefluxana stays in the installed apps, so you can try again.") }
        if (Test-Path -LiteralPath $r.ManifestPath) { return (& $result 1 $false 'wintelefluxana is still installed, so its package was not removed.') }
    }
    $code = [int](& $RemovePackage $ProductCode)
    if ($code -notin 0, 1641, 3010) { return (& $result $code $false "Windows Installer could not remove the package (exit code $code). Try again from the installed apps.") }
    $done = if ($Plan.Keep.Count -or $Plan.Uninstall.Count -eq 0) { 'The package was removed.' } else { 'wintelefluxana was removed.' }
    & $result 0 $true ((@($Plan.Notes) + $done) -join "`n")
}

function Restore-WtfTraySetupFolder {
    <#
    For a collector that stays: a run of the package's installer that did not finish (a take-over that was killed) can
    have left its tray pointing at the package's folder, which is about to be removed, with the earlier setup folder
    moved aside. That folder is put back and the tray points at it again. -Write writes tray.json (Write-PublicReadFile).
    Returns what was done ('' when the tray does not use the package's folder).
    Needs Restore-InterruptedSetupFolder (Wtf.Common).
    #>
    param([Parameter(Mandatory)][string]$InstallRoot, [Parameter(Mandatory)][string]$PackageFolder,
          [scriptblock]$Write = { param($path, $content) Write-PublicReadFile -Path $path -Content $content })
    $trayJson = Join-Path $InstallRoot 'tray\tray.json'
    if (-not (Test-Path -LiteralPath $trayJson)) { return '' }
    $tray = [IO.File]::ReadAllText($trayJson) | ConvertFrom-Json
    if ("$($tray.setupDir)".TrimEnd('\') -ine $PackageFolder.TrimEnd('\')) { return '' }
    Restore-InterruptedSetupFolder -InstallRoot $InstallRoot
    $setup = Join-Path $InstallRoot 'setup'
    if (-not (Test-Path -LiteralPath (Join-Path $setup 'install.ps1'))) {
        return "The tray's Settings used the package's folder and there is no earlier setup folder: run install.ps1 -Upgrade from a release download."
    }
    $tray.setupDir = $setup
    & $Write $trayJson ($tray | ConvertTo-Json)
    "An earlier setup run did not finish: the tray uses $setup again."
}

Export-ModuleMember -Function Test-WtfSetupSession, Get-WtfSetupLaunch, Get-WtfRemovalLaunch, Get-WtfCollectorRecord, Get-WtfPackageRemovalPlan, Invoke-WtfCollectorRemoval, Invoke-WtfPackageRemoval, Restore-WtfTraySetupFolder
