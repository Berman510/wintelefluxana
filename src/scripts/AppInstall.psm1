# 2.0 program packages of the setup folder (app\ and collector\ next to install.ps1), and what an install does with the
# app (wintelefluxana.exe: the tray and the setup window). Decisions only: install.ps1 stages, moves and records. The
# trust rules and the folder transaction are the collector's (Wtf.Common.psm1, -Kind app).

Import-Module (Join-Path $PSScriptRoot 'Wtf.Common.psm1')

function Find-SetupPackage {
    <#
    The app or collector package that came with the setup files, in -SetupFolder ('' when there is none). A folder of that
    name without its manifest or executable is something else: a repository checkout keeps the app's source code in src\app.
    #>
    param([Parameter(Mandatory)][string]$SetupFolder, [Parameter(Mandatory)][ValidateSet('collector', 'app')][string]$Kind)
    $k = Get-ProgramKind -Kind $Kind
    $dir = Join-Path ([IO.Path]::GetFullPath($SetupFolder)) $k.Folder
    foreach ($f in $k.Manifest, $k.Executable) { if ([IO.File]::Exists((Join-Path $dir $f))) { return $dir } }
    ''
}

function Get-PackageRecord {
    <# What the install manifest records of the installed collector or app ($null: none): path, version, commit, manifestSha256, trust. #>
    param($Manifest, [Parameter(Mandatory)][ValidateSet('collector', 'app')][string]$Kind)
    if (-not $Manifest -or -not $Manifest.settings -or -not $Manifest.settings.PSObject.Properties[$Kind]) { return $null }
    $r = $Manifest.settings.$Kind
    if ($r -and $r -isnot [string] -and $r.PSObject.Properties['manifestSha256'] -and "$($r.manifestSha256)") { $r } else { $null }
}

function Test-SamePackageInstalled {
    <#
    Whether the package in -Package is the one this installation recorded and still has, intact, in <InstallDir>\<kind>.
    Then there is nothing to install, and nothing to ask about its trust again: an upgrade or a change of settings run
    from the setup folder finds the same package there every time.
    #>
    param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$InstallDir, $Recorded, [Parameter(Mandatory)][ValidateSet('collector', 'app')][string]$Kind)
    if (-not $Recorded) { return $false }
    $offered = Get-CollectorPackageState -Path $Package -Kind $Kind
    if ($offered.Problem -or $offered.ManifestSha256 -ine "$($Recorded.manifestSha256)") { return $false }
    $here = Get-CollectorPackageState -Path (Get-CollectorFolderPath -InstallDir $InstallDir -Kind $Kind).Directory -Kind $Kind
    -not $here.Problem -and $here.ManifestSha256 -ieq "$($Recorded.manifestSha256)"
}

function Get-AppPlan {
    <#
    What an install does with the app, decided before anything is changed (reads only). Action:
     - install: the package in Source (-AppDir, or app\ of the setup folder), which passed the collector's checks;
     - keep: the app already installed, intact and the one the install manifest records;
     - none: no app: the PowerShell tray and wizard are used.
    Problem: why the install must stop ('' when it may go on). Warnings: what the user should know. Recovery: what an
    unfinished install left (Get-CollectorRecovery). Check: what Confirm-CollectorPackage said about the app of the plan.
    #>
    param([Parameter(Mandatory)][string]$SetupFolder, [Parameter(Mandatory)][string]$InstallRoot, [string]$AppDir, [switch]$AllowUntrusted, $Manifest, $Policy)
    $folders = Get-CollectorFolderPath -InstallDir $InstallRoot -Kind app
    $recorded = Get-PackageRecord -Manifest $Manifest -Kind app
    if ($recorded -and "$($recorded.path)" -and [IO.Path]::GetFullPath("$($recorded.path)").TrimEnd('\') -ine $folders.Directory) { $recorded = $null }      # another -InstallDir's
    $sha = if ($recorded) { "$($recorded.manifestSha256)" } else { '' }
    $plan = [pscustomobject]@{ Action = 'none'; Source = ''; Directory = $folders.Directory; Executable = Join-Path $folders.Directory (Get-ProgramKind -Kind app).Executable
        Check = $null; Recorded = $recorded; RecordedSha256 = $sha; Recovery = $null; Problem = ''; Warnings = @() }
    $confirm = @{ Kind = 'app' }; if ($Policy) { $confirm.Policy = $Policy }

    $source = if ($AppDir) { [IO.Path]::GetFullPath($AppDir).TrimEnd('\') } else { Find-SetupPackage -SetupFolder $SetupFolder -Kind app }
    $plan.Recovery = Get-CollectorRecovery -InstallDir $InstallRoot -RecordedSha256 $sha -Kind app
    if ($plan.Recovery.Action -eq 'refuse') {
        if ($source) { $plan.Problem = $plan.Recovery.Message; return $plan }
        $plan.Warnings += $plan.Recovery.Message
    }
    # What will be in place once an unfinished install's leftovers are recovered.
    $installed = if ($plan.Recovery.Action -eq 'restore-previous') { $folders.Previous } else { $folders.Directory }

    # The installed app itself as the source is kept when it is recorded; an unrecorded one is installed like any package.
    if ($source -and -not ($recorded -and $source -ieq $folders.Directory) -and -not (Test-SamePackageInstalled -Package $source -InstallDir $InstallRoot -Recorded $recorded -Kind app)) {
        # The package of the setup folder is the recorded one when only the installed copy is damaged: it keeps its trust.
        $check = Confirm-CollectorPackage -Path $source -AllowUntrusted:$AllowUntrusted -Recorded $(if (-not $AppDir) { $recorded }) @confirm
        if ($check.Problem) { $plan.Problem = "The app package in '$source' was not accepted: $("$($check.Problem)".TrimEnd('.'))."; return $plan }
        # A folder named app that no install recorded and that is no app package is someone else's (a custom -InstallDir).
        if (-not $recorded -and (Test-Path -LiteralPath $installed)) {
            $why = Test-CollectorPackage -Path $installed -Kind app
            if ($why) { $plan.Problem = "$installed exists and is not an app wintelefluxana installed ($why): move it away, or choose another -InstallDir."; return $plan }
        }
        $plan.Action = 'install'; $plan.Source = $source; $plan.Check = $check
        if ($check.Trust -eq 'untrusted') {
            $plan.Warnings += "The app package in $source is a development build: neither pinned in dependencies.json nor signed. It is installed only because -AllowUntrustedApp was given: use it only if you built it yourself or trust where it came from."
        }
        return $plan
    }
    if (-not (Test-Path -LiteralPath $installed)) {
        if ($recorded) { $plan.Warnings += "The app this installation recorded is missing from $($folders.Directory), so the PowerShell tray is used. Run the installer of a release that has the app, or pass -AppDir, to put it back." }
        elseif ($AllowUntrusted) { $plan.Problem = '-AllowUntrustedApp applies only to an app package: pass -AppDir, or use a setup folder that has app\.' }
        return $plan
    }
    if (-not $recorded) { return $plan }                    # not ours to use, or to delete
    $check = Confirm-CollectorPackage -Path $installed -Recorded $recorded @confirm
    if ($check.Problem) {
        $plan.Warnings += "The app installed in $($folders.Directory) is not used ($("$($check.Problem)".TrimEnd('.'))): the PowerShell tray is. Run the installer of a release that has the app, or pass -AppDir, to replace it."
        return $plan
    }
    $plan.Action = 'keep'; $plan.Check = $check
    $plan
}

function Get-AppReplacedFolder {
    <#
    The folders with the app's program that an install moves aside: the installed app when it is replaced, and the app of
    <InstallRoot>\setup when that folder is refreshed (-RefreshesSetup: the tray is installed, or a Windows Installer
    package takes over). Never the setup folder the install runs from: Settings opens the setup window there, so that window
    is not in its own way.
    #>
    param([Parameter(Mandatory)]$Plan, [Parameter(Mandatory)][string]$SetupFolder, [Parameter(Mandatory)][string]$InstallRoot, [switch]$RefreshesSetup)
    if ($Plan.Action -eq 'install' -or $Plan.Recovery.Action -eq 'restore-previous') { $Plan.Directory }
    $installed = Join-Path ([IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')) 'setup'
    if ($RefreshesSetup -and [IO.Path]::GetFullPath($SetupFolder).TrimEnd('\') -ine $installed) { Join-Path $installed (Get-ProgramKind -Kind app).Folder }
}

function Get-OpenSetupProblem {
    <#
    Why this install cannot replace the folders it has to ($null when it can): a setup or settings window of the app runs
    from one of them, and Windows does not rename a folder with a running program in it. It is the user's window, so it is not ended.
    #>
    param([string[]]$Folder = @())
    $open = @(foreach ($f in $Folder | Where-Object { $_ }) { Get-AppProcess -AppDir $f | Where-Object { -not $_.Tray } })
    if ($open.Count) { "A wintelefluxana settings or setup window is open and runs from a folder this install replaces: close it, then run the installer again." } else { $null }
}

Export-ModuleMember -Function Find-SetupPackage, Get-PackageRecord, Test-SamePackageInstalled, Get-AppPlan, Get-AppReplacedFolder, Get-OpenSetupProblem
