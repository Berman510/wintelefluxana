<#
.SYNOPSIS
Builds the Windows Installer package, itself still unsigned, from the release's files with the signed scripts in place of
the unsigned ones. Run by the build job of .github/workflows/signed-msi.yml; needs no credentials.

.DESCRIPTION
Throws, and hands nothing over to be signed, unless:
 - both inputs are what the earlier jobs made (the SHA-256 of each one's list);
 - the signed scripts are exactly the package's scripts, each the unsigned one plus one signature block, validly signed by
   the project with a timestamp (New-SignedPayload);
 - the built package holds exactly the release's files (Get-ReleaseMsiProblem): checked here so that only such a package
   is offered for signing, and again after it.
Writes the handoff msi\ into -HandoffDir and msi-sha256= to $env:GITHUB_OUTPUT when present.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Payload, [Parameter(Mandatory)][AllowEmptyString()][string]$PayloadSha256,
    [Parameter(Mandatory)][string]$SignedScripts, [Parameter(Mandatory)][AllowEmptyString()][string]$SignedScriptsSha256,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [Parameter(Mandatory)][string]$HandoffDir
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
$payloadFiles = Assert-Handoff -Path $Payload -ListSha256 $PayloadSha256 -What 'package files'
$signedFiles = Assert-Handoff -Path $SignedScripts -ListSha256 $SignedScriptsSha256 -What 'signed scripts'

$work = Join-Path ([IO.Path]::GetTempPath()) "wtf-signed-msi-$([guid]::NewGuid().ToString('N'))"
[void][IO.Directory]::CreateDirectory("$work\out")
try {
    $count = New-SignedPayload -Payload $payloadFiles -SignedScripts $signedFiles -Destination "$work\payload"
    Write-Host "$count signed scripts: each is the unsigned one plus a signature, valid, by the project, with a timestamp."
    $built = & (Join-Path $PSScriptRoot 'Build-Msi.ps1') -PayloadDir "$work\payload" -Version $Version -OutDir "$work\msi"
    $why = Get-ReleaseMsiProblem -Path $built.Msi -Payload $payloadFiles -Version $Version -Unsigned
    if ($why) { throw "The built package is not this release's: $why." }
    Copy-Item -LiteralPath $built.Msi -Destination "$work\out\wintelefluxana-$Version.msi"
    $sha = New-Handoff -Source "$work\out" -Destination (Join-Path $HandoffDir 'msi')
} finally { Remove-Item -LiteralPath $work -Recurse -Force }
if ($env:GITHUB_OUTPUT) { "msi-sha256=$sha" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 }
Write-Host "Ready to be signed: wintelefluxana-$Version.msi (SHA-256 $($built.Sha256))"
