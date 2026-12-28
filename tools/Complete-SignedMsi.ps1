<#
.SYNOPSIS
Checks the signed Windows Installer package against everything it was made from, runs what it installs offline, and hands it
over with its .sha256. Run by the last job of .github/workflows/signed-msi.yml. Signs nothing, installs nothing, publishes
nothing and needs no credentials.

.DESCRIPTION
Throws, and hands nothing over, unless:
 - each input is what the earlier job made (the SHA-256 of its list);
 - the signed package is the built one plus a signature: nothing else in the file changed;
 - it carries the project's signature, valid and with a timestamp, it is this version's product, and it holds exactly the
   release's files, every script the release's plus the project's signature (Get-ReleaseMsiProblem);
 - those files work: the version they report, and the config and dashboard they generate offline (-SkipSmokeTest: not run).
Writes the handoff verified\ into -HandoffDir and msi-sha256= to $env:GITHUB_OUTPUT when present.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Payload, [Parameter(Mandatory)][AllowEmptyString()][string]$PayloadSha256,
    [Parameter(Mandatory)][string]$UnsignedMsi, [Parameter(Mandatory)][AllowEmptyString()][string]$UnsignedMsiSha256,
    [Parameter(Mandatory)][string]$SignedMsi, [Parameter(Mandatory)][AllowEmptyString()][string]$SignedMsiSha256,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$HandoffDir,
    [switch]$SkipSmokeTest
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
$name = "wintelefluxana-$Version.msi"
$payloadFiles = Assert-Handoff -Path $Payload -ListSha256 $PayloadSha256 -What 'package files'
$unsigned = Join-Path (Assert-Handoff -Path $UnsignedMsi -ListSha256 $UnsignedMsiSha256 -What 'unsigned package') $name
$signed = Join-Path (Assert-Handoff -Path $SignedMsi -ListSha256 $SignedMsiSha256 -What 'signed package') $name

$why = Get-SignedMsiCopyProblem -Unsigned $unsigned -Signed $signed
if ($why) { throw "The signed package is not the built one with a signature added: $why." }
$why = Get-ReleaseMsiProblem -Path $signed -Payload $payloadFiles -Version $Version
if ($why) { throw "The signed package is not this release's: $why." }
$sig = Get-AuthenticodeSignature -LiteralPath $signed
Write-Host "Signed by: $($sig.SignerCertificate.Subject)"
Write-Host "Timestamp by: $($sig.TimeStamperCertificate.Subject)"

$work = Join-Path ([IO.Path]::GetTempPath()) "wtf-complete-msi-$([guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory("$work\out")
try {
    if (-not $SkipSmokeTest) {
        $null = Expand-WtfMsi -Path $signed -Destination "$work\files"
        Invoke-PackageSmokeTest -Root "$work\files" -Version $Version -OutputDir "$work\gen"
        Write-Host 'Smoke test passed: the files the package installs report their version and generate a config and a dashboard.'
    }
    Copy-Item -LiteralPath $signed -Destination "$work\out\$name"
    $hash = (Get-FileHash -LiteralPath "$work\out\$name" -Algorithm SHA256).Hash.ToLower()
    [IO.File]::WriteAllText("$work\out\$name.sha256", "$hash  $name`n", (New-Object Text.UTF8Encoding $false))
    $sha = New-Handoff -Source "$work\out" -Destination (Join-Path $HandoffDir 'verified')
} finally { Remove-Item -LiteralPath $work -Recurse -Force }
if ($env:GITHUB_OUTPUT) { "msi-sha256=$sha" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 }
if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value @("### Signed package $Version", ''
        "- ``$name`` SHA-256 ``$hash``", "- Signed by ``$($sig.SignerCertificate.Subject)``, timestamp by ``$($sig.TimeStamperCertificate.Subject)``")
}
Write-Host "Verified: $name (SHA-256 $hash)"
