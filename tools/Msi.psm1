# What tools/Build-Msi.ps1 and the tests of the Windows Installer package share: the product code of a version, and
# the staged payload folder the package is built from. Windows PowerShell 5.1 compatible.
Set-StrictMode -Version 2

$script:Repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')
# msi/Package.wxs holds the same value (a test compares them). It never changes: it is how one version finds another.
$script:UpgradeCode = 'F2930C99-528F-490B-9EB3-02D05D1E95F7'

function Get-WtfMsiUpgradeCode { "{$script:UpgradeCode}" }

function Test-WtfMsiVersion {
    <# Whether Windows Installer can compare it: MAJOR.MINOR.PATCH, at most 255.255.65535. #>
    param([AllowEmptyString()][string]$Version)
    if ($Version -notmatch '^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,4})$') { return $false }
    [int]$Matches[1] -le 255 -and [int]$Matches[2] -le 255 -and [int]$Matches[3] -le 65535
}

function Get-WtfMsiProductCode {
    <#
    The ProductCode of a version: a new one for every version (a major upgrade needs that), and always the same for the
    same version. A name-based UUID (RFC 4122 version 5) of the version under the UpgradeCode.
    #>
    param([Parameter(Mandatory)][string]$Version)
    if (-not (Test-WtfMsiVersion $Version)) { throw "'$Version' is not a version Windows Installer can compare (MAJOR.MINOR.PATCH, at most 255.255.65535)." }
    $namespace = $script:UpgradeCode -replace '-', ''
    $bytes = New-Object byte[] 16
    for ($i = 0; $i -lt 16; $i++) { $bytes[$i] = [Convert]::ToByte($namespace.Substring(2 * $i, 2), 16) }      # RFC 4122 byte order
    $sha1 = [Security.Cryptography.SHA1]::Create()
    try { $hash = $sha1.ComputeHash([byte[]]($bytes + [Text.Encoding]::UTF8.GetBytes($Version))) } finally { $sha1.Dispose() }
    $hash[6] = ($hash[6] -band 0x0F) -bor 0x50
    $hash[8] = ($hash[8] -band 0x3F) -bor 0x80
    $hex = -join ($hash[0..15] | ForEach-Object { $_.ToString('X2') })
    '{' + ($hex -replace '^(.{8})(.{4})(.{4})(.{4})(.{12})$', '$1-$2-$3-$4-$5') + '}'
}

function New-WtfMsiPayload {
    <#
    The folder the package is built from: the release's staged files (tools/Build-Release.ps1: <OutDir>\wintelefluxana-
    <version>) and the package's own scripts (msi/scripts) in msi\. Signing, when it comes, signs the scripts in this
    folder; Build-Msi.ps1 takes it as it is.
    #>
    param([Parameter(Mandatory)][string]$ReleaseStage, [Parameter(Mandatory)][string]$Destination)
    $from = (Resolve-Path -LiteralPath $ReleaseStage).ProviderPath.TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $from 'install.ps1'))) { throw "$from is not a staged release (no install.ps1)." }
    if (Test-Path -LiteralPath $Destination) { throw "$Destination already exists; the payload is staged into a new folder." }
    Copy-Item -LiteralPath $from -Destination $Destination -Recurse
    $scripts = Join-Path $Destination 'msi'
    if (Test-Path -LiteralPath $scripts) { throw "The release already has an msi folder; the package's scripts would mix with it." }
    Copy-Item -LiteralPath (Join-Path $script:Repo 'msi\scripts') -Destination $scripts -Recurse
}

function Get-WtfMsiPayloadProblem {
    <#
    Why a folder must not be packaged ('' when nothing is wrong): incomplete, or holding what a release never does. The
    app and the collector (2.0) are optional; one that is there must be an intact package of the same version.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Version)
    $root = (Resolve-Path -LiteralPath $Path).ProviderPath.TrimEnd('\')
    foreach ($must in 'install.ps1', 'uninstall.ps1', 'dependencies.json', 'VERSION', 'LICENSE', 'THIRD-PARTY-NOTICES.txt', 'scripts\Wtf.Common.psm1', 'scripts\Invoke-TrayAction.ps1',
                      'msi\PackageActions.psm1', 'msi\Open-Setup.ps1', 'msi\Remove-Package.ps1', 'msi\Remove-Collector.ps1') {
        if (-not (Test-Path -LiteralPath (Join-Path $root $must) -PathType Leaf)) { return "$must is missing" }
    }
    $have = "$(Get-Content -LiteralPath (Join-Path $root 'VERSION') -TotalCount 1)".Trim()
    if ($have -ne $Version) { return "its VERSION file says '$have', not $Version" }
    foreach ($i in Get-ChildItem -LiteralPath $root -Recurse -Force) {
        $rel = $i.FullName.Substring($root.Length + 1)
        if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { return "$rel is a link or junction" }
        if ($i.PSIsContainer) { if ($rel -eq 'output') { return 'it has an output folder (generated files)' } }
        elseif ($i.Name -like '*.log' -or ($i.Name -like '.env*' -and $i.Name -ne '.env.example')) { return "$rel does not belong in a release" }
    }
    foreach ($kind in 'app', 'collector') {
        $dir = Join-Path $root (Get-ProgramKind -Kind $kind).Folder
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        $state = Get-CollectorPackageState -Path $dir -Kind $kind
        if ($state.Problem) { return "its $kind folder is not an intact package: $($state.Problem)" }
        if ("$($state.Manifest.version)" -ne $Version) { return "its $kind is version $($state.Manifest.version), not $Version" }
    }
    ''
}

function Get-WtfMsiProgramTrustProblem {
    <#
    Why the installer would not trust the app or the collector in a payload ('' when it would, or there is none), without
    any -AllowUntrusted switch. -Required: both must be there, as in every release from 2.0.0 on (Test-ReleaseHasProgram).
    #>
    param([Parameter(Mandatory)][string]$Path, [switch]$Required)
    foreach ($kind in 'app', 'collector') {
        $dir = Join-Path $Path (Get-ProgramKind -Kind $kind).Folder
        if (-not (Test-Path -LiteralPath $dir)) { if ($Required) { return "it has no $kind" }; continue }
        $check = Confirm-CollectorPackage -Path $dir -Kind $kind
        if ($check.Problem) { return "the ${kind}: $("$($check.Problem)".TrimEnd('.'))" }
    }
    ''
}

Export-ModuleMember -Function Get-WtfMsiUpgradeCode, Test-WtfMsiVersion, Get-WtfMsiProductCode, New-WtfMsiPayload, Get-WtfMsiPayloadProblem, Get-WtfMsiProgramTrustProblem
