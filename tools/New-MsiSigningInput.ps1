<#
.SYNOPSIS
Stages what the signing workflow (.github/workflows/signed-msi.yml) starts from: the Windows Installer package's files,
unsigned, and those of them that get a signature. Signs nothing.

.DESCRIPTION
Writes two handoffs (tools/SignedMsi.psm1) into -HandoffDir and returns the SHA-256 of each one's list:
  payload\  everything the package installs: the staged release, msi/scripts and the 2.0 programs (payload-sha256)
  scripts\  its .ps1, .psm1 and .psd1 files and the programs' executables, at the same relative paths (scripts-sha256)
With -WriteOutput they also go to $env:GITHUB_OUTPUT.

-AppPackage and -CollectorPackage are the unsigned package folders of tools/Build-Programs.ps1. They become app\ and
collector\. -ReleaseStage must not have these folders already: a program gets into a release only this way, signed with
the scripts.

Throws when a script could not be signed without a risk of changing what it does, or of a signature that is not valid on
every PC (Get-UnsignableScriptProblem), and when a program could not become a signed one install.ps1 accepts: damaged, of
another version, not a single file, without its licences, or signed already.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ReleaseStage, [Parameter(Mandatory)][string]$HandoffDir, [string]$AppPackage, [string]$CollectorPackage, [switch]$WriteOutput)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Msi.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Wtf.Common.psm1') -Force

$there = @(Get-ProgramInFolder $ReleaseStage)
if ($there.Count) { throw "Not packaging ${ReleaseStage}: it has the $($there -join ' and the ') already. Programs come with -AppPackage and -CollectorPackage, to be signed with the scripts." }
$work = Join-Path ([IO.Path]::GetTempPath()) "wtf-payload-$([guid]::NewGuid().ToString('N'))"
try {
    New-WtfMsiPayload -ReleaseStage $ReleaseStage -Destination $work
    foreach ($p in @(@('app', $AppPackage), @('collector', $CollectorPackage)) | Where-Object { $_[1] }) {
        $k = Get-ProgramKind -Kind $p[0]
        $why = Get-PublishedPackageProblem -Package $p[1] -Kind $p[0] -SingleFile
        if (-not $why -and "$((Get-AuthenticodeSignature -LiteralPath (Join-Path $p[1] $k.Executable)).Status)" -ne 'NotSigned') { $why = "$($k.Executable) carries a signature already" }
        if ($why) { throw "Not packaging the $($p[0]) in $($p[1]): $why." }
        Copy-Item -LiteralPath $p[1] -Destination (Join-Path $work $k.Folder) -Recurse
    }
    $version = "$(Get-Content -LiteralPath (Join-Path $work 'VERSION') -TotalCount 1)".Trim()
    $why = Get-WtfMsiPayloadProblem -Path $work -Version $version
    if ($why) { throw "Not packaging ${ReleaseStage}: $why." }
    $scripts = @(Get-SignableScript $work)
    $bad = @(foreach ($s in $scripts) { $why = Get-UnsignableScriptProblem -Path (Join-Path $work $s); if ($why) { "${s}: $why" } })
    if ($bad.Count) { throw "These scripts cannot be signed safely: $($bad -join '; ')." }
    $programs = @(Get-ProgramInFolder $work)
    $r = @{
        'payload-sha256' = New-Handoff -Source $work -Destination (Join-Path $HandoffDir 'payload')
        'scripts-sha256' = New-Handoff -Source $work -Destination (Join-Path $HandoffDir 'scripts') -File @(Get-SignableFile $work)
    }
} finally { if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force } }
Write-Host "Package files of ${version}, unsigned; to sign: $($scripts.Count) scripts$(if ($programs.Count) { " and the $($programs -join ' and the ')" })."
if ($WriteOutput) { foreach ($k in $r.Keys) { "$k=$($r[$k])" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 } }
$r
