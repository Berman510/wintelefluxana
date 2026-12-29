<#
.SYNOPSIS
Checks the signed Windows Installer package against everything it was made from, runs what it installs offline, hands it
over with its .sha256, and builds the release's other files around it. Run by the last job of
.github/workflows/signed-msi.yml. Signs nothing, installs nothing, publishes
nothing and needs no credentials.

.DESCRIPTION
Throws, and hands nothing over, unless:
 - each input is what the earlier job made (the SHA-256 of its list);
 - the signed package is the built one plus a signature: nothing else in the file changed;
 - it carries the project's signature, valid and with a timestamp, it is this version's product, and it holds exactly the
   release's files, every script and program the release's plus the project's signature (Get-ReleaseMsiProblem);
 - those files work: the version they report, the config and dashboard they generate offline, and the programs' own smoke
   tests (-SkipSmokeTest: not run);
 - the ZIP built from this checkout and the package's signed programs holds the package's files (Build-SignedRelease.ps1).
Writes two handoffs into -HandoffDir: verified\ (the package: msi-sha256) and release\ (the release's other files:
files-sha256). Both hashes go to $env:GITHUB_OUTPUT when present.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Payload, [Parameter(Mandatory)][AllowEmptyString()][string]$PayloadSha256,
    [Parameter(Mandatory)][string]$UnsignedMsi, [Parameter(Mandatory)][AllowEmptyString()][string]$UnsignedMsiSha256,
    [Parameter(Mandatory)][string]$SignedMsi, [Parameter(Mandatory)][AllowEmptyString()][string]$SignedMsiSha256,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [string]$Sha,              # the commit; needed when the release has the 2.0 programs
    [string]$PreviousTag,      # the release notes list the changes since this release
    [Parameter(Mandatory)][string]$HandoffDir,
    [switch]$SkipSmokeTest
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Wtf.Common.psm1') -Force
$name = "wintelefluxana-$Version.msi"
$payloadFiles = Assert-Handoff -Path $Payload -ListSha256 $PayloadSha256 -What 'package files'
$unsigned = Join-Path (Assert-Handoff -Path $UnsignedMsi -ListSha256 $UnsignedMsiSha256 -What 'unsigned package') $name
$signed = Join-Path (Assert-Handoff -Path $SignedMsi -ListSha256 $SignedMsiSha256 -What 'signed package') $name

$why = Get-SignedMsiCopyProblem -Unsigned $unsigned -Signed $signed
if ($why) { throw "The signed package is not the built one with a signature added: $why." }
$why = Get-ReleaseMsiProblem -Path $signed -Payload $payloadFiles -Version $Version -Sha $Sha
if ($why) { throw "The signed package is not this release's: $why." }
$sig = Get-AuthenticodeSignature -LiteralPath $signed
Write-Host "Signed by: $($sig.SignerCertificate.Subject)"
Write-Host "Timestamp by: $($sig.TimeStamperCertificate.Subject)"

$programs = @(Get-ProgramInFolder $payloadFiles)
$work = Join-Path ([IO.Path]::GetTempPath()) "wtf-complete-msi-$([guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory("$work\out")
try {
    if (-not $SkipSmokeTest) {
        $null = Expand-WtfMsi -Path $signed -Destination "$work\files"
        Invoke-PackageSmokeTest -Root "$work\files" -Version $Version -OutputDir "$work\gen"
        Write-Host 'Smoke test passed: the files the package installs report their version and generate a config and a dashboard.'
        if ('app' -in $programs) { Write-Host (Invoke-AppSmokeTest -Package "$work\files\app" -Version "$Version+$((Read-CollectorManifest -Path "$work\files\app" -Kind app).commit)") }
        if ('collector' -in $programs) { Write-Host (Invoke-CollectorSmokeTest -Package "$work\files\collector" -LogDirectory $work) }
    }
    Copy-Item -LiteralPath $signed -Destination "$work\out\$name"
    $hash = (Get-FileHash -LiteralPath "$work\out\$name" -Algorithm SHA256).Hash.ToLower()
    [IO.File]::WriteAllText("$work\out\$name.sha256", "$hash  $name`n", (New-Object Text.UTF8Encoding $false))
    & (Join-Path $PSScriptRoot 'Build-SignedRelease.ps1') -Msi $signed -Version $Version -PreviousTag $PreviousTag -Program $programs -OutDir "$work\release" -SkipSmokeTest:$SkipSmokeTest
    $output = [ordered]@{
        'msi-sha256' = New-Handoff -Source "$work\out" -Destination (Join-Path $HandoffDir 'verified')
        'files-sha256' = New-Handoff -Source "$work\release" -Destination (Join-Path $HandoffDir 'release') -File (@(Get-ReleaseAssetName $Version -WithoutMsi) + "wintelefluxana-$Version.notes.md")
    }
} finally { Remove-Item -LiteralPath $work -Recurse -Force }
if ($env:GITHUB_OUTPUT) { foreach ($k in $output.Keys) { "$k=$($output[$k])" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 } }
if ($env:GITHUB_STEP_SUMMARY) {
    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Encoding UTF8 -Value @("### Signed package $Version", ''
        "- ``$name`` SHA-256 ``$hash``", "- Signed programs in it and in the ZIP: $(if ($programs.Count) { $programs -join ', ' } else { 'none' })",
        "- Signed by ``$($sig.SignerCertificate.Subject)``, timestamp by ``$($sig.TimeStamperCertificate.Subject)``")
}
Write-Host "Verified: $name (SHA-256 $hash)"
