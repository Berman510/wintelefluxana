<#
.SYNOPSIS
Stages what the signing workflow (.github/workflows/signed-msi.yml) starts from: the Windows Installer package's files,
unsigned, and the scripts among them that get a signature. Signs nothing.

.DESCRIPTION
Writes two handoffs (tools/SignedMsi.psm1) into -HandoffDir and returns the SHA-256 of each one's list:
  payload\  everything the package installs: the staged release and msi/scripts (payload-sha256)
  scripts\  its .ps1, .psm1 and .psd1 files, at the same relative paths (scripts-sha256)
With -WriteOutput they also go to $env:GITHUB_OUTPUT. Throws when a script could not be signed without a risk of changing
what it does, or of a signature that is not valid on every PC (Get-UnsignableScriptProblem), or when the release has an
app or a collector the installer would not trust: those are signed before the release is built, not here.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ReleaseStage, [Parameter(Mandatory)][string]$HandoffDir, [switch]$WriteOutput)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Msi.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force

$work = Join-Path ([IO.Path]::GetTempPath()) "wtf-payload-$([guid]::NewGuid().ToString('N'))"
try {
    New-WtfMsiPayload -ReleaseStage $ReleaseStage -Destination $work
    $version = "$(Get-Content -LiteralPath (Join-Path $work 'VERSION') -TotalCount 1)".Trim()
    $why = Get-WtfMsiPayloadProblem -Path $work -Version $version
    if ($why) { throw "Not packaging ${ReleaseStage}: $why." }
    $why = Get-WtfMsiProgramTrustProblem -Path $work
    if ($why) { throw "Not packaging ${ReleaseStage}: $why." }
    $scripts = @(Get-SignableScript $work)
    $bad = @(foreach ($s in $scripts) { $why = Get-UnsignableScriptProblem -Path (Join-Path $work $s); if ($why) { "${s}: $why" } })
    if ($bad.Count) { throw "These scripts cannot be signed safely: $($bad -join '; ')." }
    $r = @{
        'payload-sha256' = New-Handoff -Source $work -Destination (Join-Path $HandoffDir 'payload')
        'scripts-sha256' = New-Handoff -Source $work -Destination (Join-Path $HandoffDir 'scripts') -File $scripts
    }
} finally { if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force } }
Write-Host "Package files of ${version}, unsigned; $($scripts.Count) scripts to sign."
if ($WriteOutput) { foreach ($k in $r.Keys) { "$k=$($r[$k])" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 } }
$r
