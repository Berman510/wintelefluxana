<#
.SYNOPSIS
Builds the Windows Installer package from a staged payload folder: an UNSIGNED MSI, its SHA-256, and the list of the
payload's files with their hashes.

.DESCRIPTION
The payload folder is the release's staged files plus msi\ (New-WtfMsiPayload in tools/Msi.psm1); the package holds
exactly these bytes. Nothing is signed here, so the names say so; no release has the package yet.

Needs the .NET SDK. WiX Toolset is restored from nuget.org by msi/wintelefluxana.wixproj (pinned, locked); nothing is
installed on the machine. Building installs nothing either. Windows Installer's validation (ICE) runs as part of the
build, and every warning fails it.

.PARAMETER Version
The package's version; must be the one in the payload's VERSION file (default: that one).

.PARAMETER TestBuild
The package is for testing and never published: from 2.0.0 on it may then lack the app or the collector, or have unsigned
ones. Without this switch such a payload is refused.

.EXAMPLE
.\tools\Build-Release.ps1 -OutDir output\release -TestBuild
Import-Module .\tools\Msi.psm1
New-WtfMsiPayload -ReleaseStage output\release\wintelefluxana-1.14.0 -Destination output\msi-payload
.\tools\Build-Msi.ps1 -PayloadDir output\msi-payload -OutDir output\msi -TestBuild
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PayloadDir,
    [string]$Version,
    [string]$OutDir,
    [switch]$TestBuild
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Msi.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\msi' }
$OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir).TrimEnd('\')
$payload = (Resolve-Path -LiteralPath $PayloadDir).ProviderPath.TrimEnd('\')
if (-not $Version) { $Version = "$(Get-Content -LiteralPath (Join-Path $payload 'VERSION') -TotalCount 1)".Trim() }
$productCode = Get-WtfMsiProductCode -Version $Version       # refuses a version Windows Installer cannot compare
$why = Get-WtfMsiPayloadProblem -Path $payload -Version $Version
if ($why) { throw "Not packaging ${payload}: $why." }
if (-not $TestBuild) {
    $why = Get-WtfMsiProgramTrustProblem -Path $payload -Required:(Test-ReleaseHasProgram $Version)
    if ($why) { throw "Not packaging ${payload}: $why. A package of $Version for testing needs -TestBuild." }
}
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw 'The .NET SDK (dotnet) is needed to build the package.' }

$name = "wintelefluxana-$Version-unsigned"
$utf8 = New-Object Text.UTF8Encoding $false
$work = Join-Path $OutDir "build-$Version"
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
[void][IO.Directory]::CreateDirectory($work)

# The licence page: the payload's LICENSE as RTF (ASCII; \ { } escaped, anything else as a Unicode escape).
$rtf = New-Object Text.StringBuilder
[void]$rtf.Append('{\rtf1\ansi\deff0{\fonttbl{\f0 Segoe UI;}}\f0\fs18 ')
foreach ($c in [IO.File]::ReadAllText((Join-Path $payload 'LICENSE')).Replace("`r`n", "`n").Replace("`n`n", [string][char]0x2029).Replace("`n", ' ').Replace([string][char]0x2029, "`n`n").ToCharArray()) {
    if ($c -eq "`n") { [void]$rtf.Append('\par ') }
    elseif ('\{}'.IndexOf($c) -ge 0) { [void]$rtf.Append('\').Append($c) }
    elseif ([int]$c -gt 127) { [void]$rtf.Append('\u').Append([int][int16][int]$c).Append('?') }
    else { [void]$rtf.Append($c) }
}
[void]$rtf.Append('}')
$license = Join-Path $work 'license.rtf'
[IO.File]::WriteAllText($license, $rtf.ToString(), $utf8)

Write-Host "Building an UNSIGNED package of wintelefluxana $Version (ProductCode $productCode) from $payload"
# Forward slashes at the end: a backslash before the closing quote of an argument would escape the quote.
$intermediate = "$($work.Replace('\', '/'))/obj/"
$output = "$($work.Replace('\', '/'))/bin/"
$dotnetArguments = @('build', (Join-Path $repo 'msi\wintelefluxana.wixproj'), '--nologo', '-c', 'Release',
    "-p:PayloadDir=$payload", "-p:ProductVersion=$Version", "-p:ProductCode=$productCode", "-p:LicenseRtf=$license",
    "-p:OutputName=$name", "-p:OutputPath=$output", "-p:BaseIntermediateOutputPath=$intermediate", "-p:MSBuildProjectExtensionsPath=$intermediate")
& dotnet @dotnetArguments | Out-Host
if ($LASTEXITCODE) { throw "The package build failed (dotnet build exit code $LASTEXITCODE)." }
$built = @(Get-ChildItem -LiteralPath (Join-Path $work 'bin') -Recurse -Filter "$name.msi")
if ($built.Count -ne 1) { throw "The build left $($built.Count) files named $name.msi." }
$msi = Join-Path $OutDir "$name.msi"
Copy-Item -LiteralPath $built[0].FullName -Destination $msi -Force
$hash = (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$msi.sha256", "$hash  $name.msi`n", $utf8)

$files = @(Get-ChildItem -LiteralPath $payload -Recurse -File -Force)
$relative = [string[]]@($files | ForEach-Object { $_.FullName.Substring($payload.Length + 1).Replace('\', '/') })
[Array]::Sort($relative, [StringComparer]::Ordinal)
$lines = foreach ($r in $relative) { "$((Get-FileHash -LiteralPath (Join-Path $payload $r) -Algorithm SHA256).Hash.ToLower())  $r" }
$list = Join-Path $OutDir "$name.payload.sha256"
[IO.File]::WriteAllText($list, ($lines -join "`n") + "`n", $utf8)
$scripts = @($files | Where-Object { $_.Extension -in '.ps1', '.psm1' })
$signed = @($scripts | Where-Object { (Get-AuthenticodeSignature -LiteralPath $_.FullName).Status -ne 'NotSigned' })
Write-Host "UNSIGNED package: $msi"
Write-Host "SHA-256 $hash"
Write-Host "Payload: $($files.Count) files, listed with their hashes in $list; $($signed.Count) of $($scripts.Count) scripts carry a signature. The MSI itself is not signed."
Remove-Item -LiteralPath $work -Recurse -Force
[pscustomobject]@{ Msi = $msi; Sha256 = $hash; PayloadList = $list; Version = $Version; ProductCode = $productCode }
