<#
.SYNOPSIS
Builds the 2.0 collector (Wtf.Collector) into an installable package for pre-release testing: a
self-contained win-x64 publish, collector-manifest.json (the per-file SHA-256 install.ps1 verifies)
and a ZIP with its .sha256. -SingleFile makes the form the signing workflow signs.

.DESCRIPTION
The collector is built in-house (docs/roadmap.md, 2.0 phase 3), so it is not one of the pinned
third-party downloads in src/dependencies.json. CI runs this script in the "App build and tests
(.NET)" job and uploads the ZIP as the wtf-collector artifact; a developer can run the same script.

The package (a folder, or the ZIP's content) is what install.ps1 -CollectorDir expects:
    Wtf.Collector.exe + the .NET 10 runtime files (self-contained; no trimming, LHM loads its
    hardware providers by reflection), THIRD-PARTY-NOTICES.txt and licenses\, and
    collector-manifest.json:
    { schemaVersion, name, version, commit, builtUtc, runtime, executable, files[] }
The manifest is the install contract: install.ps1 checks every listed file's size and SHA-256 and
fails closed on a mismatch, a missing or extra file, an unsafe path or an unknown schema. That is
integrity only: neither the manifest nor the ZIP's .sha256 (which travels with the ZIP) says who
built the package. install.ps1 trusts a package only when the SHA-256 of its collector-manifest.json
is pinned in src/dependencies.json ("collector"), or when it is a signed single-file build (a package
listing *.runtimeconfig.json or *.deps.json is never accepted as signed), or with
-AllowUntrustedCollector (docs/security.md#the-20-collector-package). Builds from this script are
neither, so they install with -AllowUntrustedCollector.

-SingleFile puts everything in Wtf.Collector.exe: the only program file, with no *.runtimeconfig.json
or *.deps.json, which is what signed trust needs. The .NET host loads it from memory; nothing is
extracted to a temporary folder. The third-party libraries inside must be byte for byte the ones
their NuGet packages hold (LibreHardwareMonitorLib ships unmodified), so nothing is trimmed,
precompiled or compressed; the script checks that. It is still unsigned: only
.github/workflows/sign-collector.yml signs it, and tools/Complete-SignedCollector.ps1 then writes the
manifest again (docs/development.md#signing-the-20-collector).

The smoke test runs the published collector the way Telegraf will - execd with signal = "STDIN",
one newline per gather - and requires exit code 0 and one wtf_collector_health line per gather.
A PC without sensor drivers must still produce them (the collector reports the open error on every
gather instead of exiting), which is what the CI runner exercises too. It then runs the one-shot
sensor scan an install starts with (Wtf.Collector profile): that must give a usable scan, or say that
there are no sensors and write nothing.

This is a test artifact, not the release: the 2.0 MSI phase will package the signed collector
(docs/roadmap.md, phases 3 and 5).

.EXAMPLE
.\tools\Build-Collector.ps1                        # output\collector
.\tools\Build-Collector.ps1 -OutDir dist -NoSmoke  # package only, no run
.\tools\Build-Collector.ps1 -SingleFile            # output\collector, one executable (what gets signed)
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [switch]$SingleFile,
    [switch]$NoSmoke
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\collector' }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$project = Join-Path $repo 'src\app\Wtf.Collector\Wtf.Collector.csproj'

$version = (Get-Content -LiteralPath (Join-Path $repo 'src\VERSION') -Raw).Trim()
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "src\VERSION must be semver MAJOR.MINOR.PATCH, got '$version'" }
$commit = 'unknown'
try {
    $gitCommit = (& git -C $repo rev-parse --short HEAD 2>$null | Select-Object -First 1)
    if ($gitCommit) { $commit = "$gitCommit".Trim() }
} catch {
    # No git (an export, not a checkout): the package still builds; its commit stays unknown.
    Write-Verbose "git is unavailable ($($_.Exception.Message)); the package builds with commit 'unknown'."
}

# ------------------------------------------------------------------ publish
$name = 'wtf-collector-' + $(if ($SingleFile) { 'single-' }) + $version + '-' + $commit
$stage = Join-Path $OutDir $name
$pkg = Join-Path $stage 'package'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force $OutDir | Out-Null }
[void][IO.Directory]::CreateDirectory($pkg)

Write-Host "Publishing Wtf.Collector $version ($commit), win-x64 self-contained$(if ($SingleFile) { ', single file' })..."
# Locked: the lock files pin the win-x64 graph a self-contained publish needs (RuntimeIdentifiers in
# Wtf.Core and Wtf.Collector), so nothing is resolved that the repository has not recorded.
& dotnet restore $project --locked-mode
if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed (exit $LASTEXITCODE)" }
# Each of these is .NET's default today; said here because signed trust and the unmodified libraries rest on them.
$single = @(if ($SingleFile) {
    '-p:PublishSingleFile=true', '-p:IncludeNativeLibrariesForSelfExtract=false', '-p:IncludeAllContentForSelfExtract=false'
    '-p:EnableCompressionInSingleFile=false', '-p:PublishTrimmed=false', '-p:PublishReadyToRun=false', '-p:DebugType=embedded'
})
& dotnet publish $project -c Release -r win-x64 --self-contained --no-restore -o $pkg "-p:InformationalVersion=$version+$commit" @single
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }
if (-not (Test-Path -LiteralPath (Join-Path $pkg 'Wtf.Collector.exe'))) { throw 'publish produced no Wtf.Collector.exe' }

foreach ($f in 'THIRD-PARTY-NOTICES.txt', 'licenses\MPL-2.0.txt', 'licenses\dotnet-LICENSE.txt', 'licenses\dotnet-THIRD-PARTY-NOTICES.txt') {
    if (-not (Test-Path -LiteralPath (Join-Path $pkg $f))) { throw "publish produced no $f (the package must carry the licenses of what it contains)" }
}

if ($SingleFile) {
    $loose = @(Get-ChildItem -LiteralPath $pkg -Recurse -File | Where-Object { $_.Extension -ne '.txt' -and $_.Name -ne 'Wtf.Collector.exe' } | ForEach-Object Name)
    if ($loose.Count) { throw "single-file publish left files next to the executable: $($loose -join ', ')" }
    # The bundled libraries are the published ones, unmodified. Versions come from the lock file.
    $nuget = @(& dotnet msbuild $project -getProperty:NuGetPackageRoot)[0]
    if ($LASTEXITCODE -or -not $nuget) { throw 'dotnet msbuild did not say where the NuGet packages are' }
    $lock = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $project) 'packages.lock.json')) | ConvertFrom-Json
    $locked = @($lock.dependencies.PSObject.Properties)[0].Value
    $library = @{}
    foreach ($id in 'LibreHardwareMonitorLib', 'RAMSPDToolkit-NDD', 'DiskInfoToolkit', 'BlackSharp.Core', 'HidSharp') {
        $library["$id.dll"] = Join-Path "$nuget".Trim() "$($id.ToLowerInvariant())\$($locked.$id.resolved)"
    }
    $why = Get-BundledLibraryProblem -Path (Join-Path $pkg 'Wtf.Collector.exe') -Library $library
    if ($why) { throw "The single-file executable does not hold the third-party libraries as published: $why" }
    Write-Host "Bundled unmodified: $((@($library.Keys) | Sort-Object) -join ', ')"
}

# ------------------------------------------------------------------ manifest (the install contract), smoke test, zip
$runtime = 'win-x64 self-contained ' + $(if ($SingleFile) { 'single-file ' }) + '.NET 10'
$count = Write-CollectorManifest -Package $pkg -Version $version -Commit $commit -Runtime $runtime
if (-not $NoSmoke) {
    Write-Host 'Smoke test: two gathers over stdin, as Telegraf execd (signal = "STDIN") will...'
    Write-Host (Invoke-CollectorSmokeTest -Package $pkg -LogDirectory $stage)
}
$zip = Join-Path $OutDir "$name.zip"
$hash = Compress-CollectorPackage -Package $pkg -Zip $zip

$mb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
Write-Host "Collector package: $zip ($($count + 1) files, $mb MB)"
Write-Host "SHA-256: $hash"
Write-Host "Manifest: $(Join-Path $pkg 'collector-manifest.json') (version $version, commit $commit)"
