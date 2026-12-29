<#
.SYNOPSIS
Builds the 2.0 app (Wtf.App: wintelefluxana.exe, the tray and the setup window) into an installable package: a
self-contained win-x64 single file, app-manifest.json (the per-file SHA-256 install.ps1 verifies) and a ZIP with its
.sha256.

.DESCRIPTION
The package (a folder, or the ZIP's content) is what install.ps1 -AppDir takes, and what app\ of a setup folder holds:
    wintelefluxana.exe (with the .NET 10 runtime inside), THIRD-PARTY-NOTICES.txt and licenses\, and
    app-manifest.json: { schemaVersion, name, version, commit, builtUtc, runtime, executable, files[] }

It is made and trusted exactly like the collector's (tools/Build-Collector.ps1, docs/security.md#the-20-app-package):
the manifest proves the files belong together, not who built them. install.ps1 trusts a package only when the SHA-256 of
its app-manifest.json is pinned in src/dependencies.json ("app"), or when wintelefluxana.exe is signed by the project,
or with -AllowUntrustedApp. This script signs nothing, so what it builds installs with -AllowUntrustedApp.

The restore is locked, and the packages come only from the lock files. The same commit and SDK build the same program;
only the manifest's build time differs.

The executable is not compressed. Compressed it is 52 MB instead of 116 MB on disk, but the download is the same size
(the ZIP compresses it either way), it starts slower, and it must unpack itself into memory: about 35 MB more for a
tray that runs all day.

The smoke test runs the program with --version. It opens no window.

.EXAMPLE
.\tools\Build-App.ps1                        # output\app
.\tools\Build-App.ps1 -OutDir dist -NoSmoke  # package only, no run
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [string]$Version,      # default: src\VERSION (the signing pilot builds test versions)
    [switch]$NoSmoke
)
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'CollectorPackage.psm1') -Force
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\app' }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$project = Join-Path $repo 'src\app\Wtf.App\Wtf.App.csproj'
$source = Get-BuildSource -Version $Version
$version = $source.Version; $commit = $source.Commit

# ------------------------------------------------------------------ publish
$name = "wtf-app-$version-$commit"
$stage = Join-Path $OutDir $name
$pkg = Join-Path $stage 'package'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
[void][IO.Directory]::CreateDirectory($pkg)

Write-Host "Publishing wintelefluxana.exe $version ($commit), win-x64 self-contained, single file..."
& dotnet restore $project --locked-mode
if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed (exit $LASTEXITCODE)" }
# The version is given whole, commit included: the SDK would add the commit a second time.
& dotnet publish $project -c Release -r win-x64 --self-contained --no-restore -o $pkg "-p:InformationalVersion=$version+$commit" '-p:IncludeSourceRevisionInInformationalVersion=false' "-p:FileVersion=$version" @(Get-SingleFileOption)
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }
$why = Get-PublishedPackageProblem -Package $pkg -Kind app -SingleFile
if ($why) { throw $why }

# ------------------------------------------------------------------ manifest (the install contract), smoke test, zip
$count = Write-CollectorManifest -Package $pkg -Version $version -Commit $commit -Runtime 'win-x64 self-contained single-file .NET 10' -Kind app
if (-not $NoSmoke) { Write-Host (Invoke-AppSmokeTest -Package $pkg -Version "$version+$commit") }
$zip = Join-Path $OutDir "$name.zip"
$hash = Compress-CollectorPackage -Package $pkg -Zip $zip

$mb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
Write-Host "App package: $zip ($($count + 1) files, $mb MB)"
Write-Host "SHA-256: $hash"
Write-Host "Manifest: $(Join-Path $pkg 'app-manifest.json') (version $version, commit $commit)"
