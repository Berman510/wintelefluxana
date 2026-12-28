<#
.SYNOPSIS
Turns the unsigned single-file collector package and its signed executable into the signed package:
checks the signature, writes collector-manifest.json over the signed files, checks that install.ps1
would accept the result as signed, smoke-tests it and zips it. Signs nothing and needs no credentials.

.DESCRIPTION
The last job of .github/workflows/sign-collector.yml runs it. It throws, and writes no ZIP, unless:
 - the unsigned package is intact and its manifest is the build job's (-UnsignedManifestSha256);
 - the executable is the one the signing job reported (-SignedSha256), and is the unsigned one plus one
   Authenticode signature: nothing else in the file changed;
 - Windows finds the signature valid, with an RFC 3161 timestamp (the signing certificates live three
   days; without a timestamp the signature would expire with them);
 - Confirm-CollectorPackage, the check install.ps1 makes, accepts the package as 'signed' with this
   repository's own trust policy (src/dependencies.json), without -AllowUntrusted;
 - the smoke test passes.

.EXAMPLE
.\tools\Complete-SignedCollector.ps1 -UnsignedPackage unsigned -SignedExecutable signed\Wtf.Collector.exe -UnsignedManifestSha256 <hash> -SignedSha256 <hash> -OutDir dist
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$UnsignedPackage,
    [Parameter(Mandatory)][string]$SignedExecutable,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$UnsignedManifestSha256,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$SignedSha256,
    [Parameter(Mandatory)][string]$OutDir
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
$UnsignedPackage = (Resolve-Path -LiteralPath $UnsignedPackage).ProviderPath
$SignedExecutable = (Resolve-Path -LiteralPath $SignedExecutable).ProviderPath
$OutDir = [IO.Path]::GetFullPath($OutDir)

# ------------------------------------------------------------------ the two inputs are what the earlier jobs made
$why = Test-CollectorPackage -Path $UnsignedPackage
if ($why) { throw "The unsigned package is not intact: $why" }
$hash = (Get-FileHash -LiteralPath (Join-Path $UnsignedPackage 'collector-manifest.json') -Algorithm SHA256).Hash
if ($hash -ne $UnsignedManifestSha256) { throw "The unsigned package's manifest ($hash) is not the build job's ($UnsignedManifestSha256)." }
$hash = (Get-FileHash -LiteralPath $SignedExecutable -Algorithm SHA256).Hash
if ($hash -ne $SignedSha256) { throw "The signed executable ($hash) is not the signing job's ($SignedSha256)." }

# ------------------------------------------------------------------ the signature, and nothing but the signature
$why = Get-SignedCopyProblem -Unsigned (Join-Path $UnsignedPackage 'Wtf.Collector.exe') -Signed $SignedExecutable
if ($why) { throw "The signed executable is not the built one with a signature added: $why" }
$sig = Get-AuthenticodeSignature -LiteralPath $SignedExecutable
if ("$($sig.Status)" -ne 'Valid') { throw "Windows does not accept the signature: $($sig.Status) ($($sig.StatusMessage))" }
if (-not $sig.TimeStamperCertificate -or -not (Test-Rfc3161Timestamp -Path $SignedExecutable)) { throw 'The signature has no RFC 3161 timestamp: it would stop being valid when the signing certificate expires (three days).' }
Write-Host "Signed by: $($sig.SignerCertificate.Subject)"
Write-Host "Timestamp by: $($sig.TimeStamperCertificate.Subject)"

# ------------------------------------------------------------------ package: the manifest is written after signing
$built = Read-CollectorManifest -Path $UnsignedPackage
$name = "wtf-collector-signed-$($built.version)-$($built.commit)"
$stage = Join-Path $OutDir $name
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
$pkg = Join-Path $stage 'package'
[void][IO.Directory]::CreateDirectory($stage)
Copy-Item -LiteralPath $UnsignedPackage -Destination $pkg -Recurse
Copy-Item -LiteralPath $SignedExecutable -Destination (Join-Path $pkg 'Wtf.Collector.exe') -Force
$count = Write-CollectorManifest -Package $pkg -Version $built.version -Commit $built.commit -Runtime $built.runtime

# ------------------------------------------------------------------ would install.ps1 take it, as signed?
$r = Confirm-CollectorPackage -Path $pkg
if ($r.Problem) { throw "install.ps1 would refuse this package: $($r.Problem)" }
if ($r.Trust -ne 'signed') { throw "install.ps1 would accept this package as '$($r.Trust)', not as signed." }
Write-Host "Accepted by install.ps1's check: $($r.Detail)"

Write-Host (Invoke-CollectorSmokeTest -Package $pkg -LogDirectory $stage)

$zip = Join-Path $OutDir "$name.zip"
$zipHash = Compress-CollectorPackage -Package $pkg -Zip $zip
Write-Host "Signed collector package: $zip ($($count + 1) files)"
Write-Host "SHA-256: $zipHash"
Write-Host "Manifest SHA-256: $($r.ManifestSha256) (what collector.pinned in src/dependencies.json would hold)"
if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value @(
        "### Signed collector $($built.version) ($($built.commit))", ''
        "- Signed by ``$($sig.SignerCertificate.Subject)``, RFC 3161 timestamp by ``$($sig.TimeStamperCertificate.Subject)``"
        "- ``$(Split-Path -Leaf $zip)`` SHA-256 ``$zipHash``"
        "- collector-manifest.json SHA-256 ``$($r.ManifestSha256)``")
}
