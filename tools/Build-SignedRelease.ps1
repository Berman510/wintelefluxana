<#
.SYNOPSIS
Builds a release's files around its signed Windows Installer package: the ZIP with the package's own signed programs,
get.ps1, the SBOM, the notes and the website content (tools/Build-Release.ps1). Signs and publishes nothing.

.DESCRIPTION
A signature cannot be made twice with the same bytes. So the signed app and collector are read from the package, which is
kept, and everything else is built from this checkout as always. The same commit and the same package give the same ZIP
every time: a release that failed half-way is finished with the bytes it began with.

Throws unless the ZIP then holds the package's files (Get-ReleaseZipProblem). The caller has checked the package
(Get-ReleaseMsiProblem): its signature, and that its files are this commit's.

-Program: the programs the package has. Without any (before 2.0.0) the ZIP is the one Build-Release.ps1 always makes.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Msi,
    [Parameter(Mandatory)][ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,
    [string]$PreviousTag,
    [AllowEmptyCollection()][string[]]$Program = @(),
    [Parameter(Mandatory)][string]$OutDir,
    [switch]$SkipSmokeTest
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
$OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)      # .NET has its own current folder
$files = Join-Path ([IO.Path]::GetTempPath()) "wtf-signed-release-$([guid]::NewGuid().ToString('N'))"
try {
    $null = Expand-WtfMsi -Path $Msi -Destination $files
    $b = @{ Version = $Version; OutDir = $OutDir; SmokeTest = -not $SkipSmokeTest }
    if ($PreviousTag) { $b.PreviousTag = $PreviousTag }
    if ('app' -in $Program) { $b.AppDir = Join-Path $files 'app' }
    if ('collector' -in $Program) { $b.CollectorDir = Join-Path $files 'collector' }
    & (Join-Path $PSScriptRoot 'Build-Release.ps1') @b
} finally { if (Test-Path -LiteralPath $files) { Remove-Item -LiteralPath $files -Recurse -Force } }
# Build-Release.ps1 loads its modules again; the names used from here on are the ones of this copy.
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
$why = Get-ReleaseZipProblem -Zip (Join-Path $OutDir "wintelefluxana-$Version.zip") -Msi $Msi -Program $Program
if ($why) { throw "The ZIP and the signed package of $Version do not belong together: $why." }
Write-Host "The ZIP holds the files the signed package installs$(if ($Program.Count) { ", the signed $($Program -join ' and ') included" })."
