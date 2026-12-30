<#
.SYNOPSIS
Builds both 2.0 programs of a release, still unsigned: the app and the single-file collector, each smoke-tested. Returns
@{ AppPackage; CollectorPackage }, the two package folders, as New-MsiSigningInput.ps1 takes them. Signs nothing.

.DESCRIPTION
Run by the Release workflow's prepare job (tools/Publish-Release.ps1) and by the Signing pilot. Needs the .NET SDK that
src/app/global.json names.

.EXAMPLE
$programs = .\tools\Build-Programs.ps1 -OutDir output\programs
.\tools\New-MsiSigningInput.ps1 -ReleaseStage output\release\wintelefluxana-2.0.0 -HandoffDir handoff @programs
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutDir, [string]$Version)      # -Version: default src\VERSION
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
$OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)      # .NET has its own current folder
$source = Get-BuildSource -Version $Version
$name = "$($source.Version)-$($source.Commit)"
# Out-Host: what dotnet prints is not part of the result.
& (Join-Path $PSScriptRoot 'Build-App.ps1') -OutDir (Join-Path $OutDir 'app') -Version $source.Version | Out-Host
& (Join-Path $PSScriptRoot 'Build-Collector.ps1') -OutDir (Join-Path $OutDir 'collector') -Version $source.Version -SingleFile | Out-Host
$r = @{ AppPackage = Join-Path $OutDir "app\wtf-app-$name\package"; CollectorPackage = Join-Path $OutDir "collector\wtf-collector-single-$name\package" }
foreach ($p in $r.Values) { if (-not (Test-Path -LiteralPath $p -PathType Container)) { throw "The build left no package in $p." } }
$r
