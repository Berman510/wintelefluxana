<#
.SYNOPSIS
Builds the 2.0 collector (Wtf.Collector) into an installable package for pre-release testing: a
self-contained win-x64 publish, collector-manifest.json (the per-file SHA-256 install.ps1 verifies)
and a ZIP with its .sha256.

.DESCRIPTION
The collector is built in-house (docs/roadmap.md, 2.0 phase 3), so it is not one of the pinned
third-party downloads in src/dependencies.json. CI runs this script in the "App build and tests
(.NET)" job and uploads the ZIP as the wtf-collector artifact; a developer can run the same script.

The package (a folder, or the ZIP's content) is what install.ps1 -CollectorDir expects:
    Wtf.Collector.exe + the .NET 10 runtime files (self-contained; no trimming, LHM loads its
    hardware providers by reflection) and collector-manifest.json:
    { schemaVersion, name, version, commit, builtUtc, runtime, executable, files[] }
The manifest is the install contract: install.ps1 checks every listed file's size and SHA-256 and
fails closed on a mismatch, a missing or extra file, an unsafe path or an unknown schema. That is
integrity only: neither the manifest nor the ZIP's .sha256 (which travels with the ZIP) says who
built the package. install.ps1 trusts a package only when the SHA-256 of its collector-manifest.json
is pinned in src/dependencies.json ("collector"), or when it is a signed single-file build (a package
listing *.runtimeconfig.json or *.deps.json is never accepted as signed), or with
-AllowUntrustedCollector (docs/security.md#the-20-collector-package). Builds from this script are
neither, so they install with -AllowUntrustedCollector.

The smoke test runs the published collector the way Telegraf will - execd with signal = "STDIN",
one newline per gather - and requires exit code 0 and one wtf_collector_health line per gather.
A PC without sensor drivers must still produce them (the collector reports the open error on every
gather instead of exiting), which is what the CI runner exercises too.

This is a test artifact, not the release: the signed 2.0 MSI phase will package and sign the
collector with its own tooling (docs/roadmap.md, phases 3 and 5).

.EXAMPLE
.\tools\Build-Collector.ps1                        # output\collector
.\tools\Build-Collector.ps1 -OutDir dist -NoSmoke  # package only, no run
#>
[CmdletBinding()]
param(
    [string]$OutDir,
    [switch]$NoSmoke
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\collector' }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$utf8 = New-Object Text.UTF8Encoding $false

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
$stage = Join-Path $OutDir ('wtf-collector-' + $version + '-' + $commit)
$pkg = Join-Path $stage 'package'
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Force $OutDir | Out-Null }
[void][IO.Directory]::CreateDirectory($pkg)

Write-Host "Publishing Wtf.Collector $version ($commit), win-x64 self-contained..."
# The solution's lock files track the package graph without a runtime identifier, and locked mode
# rejects the RID a self-contained publish needs (NU1004). This restore writes its own lock file
# into the stage folder, leaving the repository's lock files untouched; the csproj pins every
# package exactly, and pinning + signing the runtime packs for shipping is the MSI phase's job.
$restoreLock = Join-Path $stage 'restore\packages.lock.json'
& dotnet restore (Join-Path $repo 'src\app\Wtf.Collector\Wtf.Collector.csproj') -r win-x64 "--lock-file-path=$restoreLock"
if ($LASTEXITCODE -ne 0) { throw "dotnet restore failed (exit $LASTEXITCODE)" }
& dotnet publish (Join-Path $repo 'src\app\Wtf.Collector\Wtf.Collector.csproj') -c Release -r win-x64 --self-contained --no-restore -o $pkg "-p:InformationalVersion=$version+$commit"
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed (exit $LASTEXITCODE)" }
if (-not (Test-Path -LiteralPath (Join-Path $pkg 'Wtf.Collector.exe'))) { throw 'publish produced no Wtf.Collector.exe' }

# ------------------------------------------------------------------ manifest (the install contract)
$files = @(Get-ChildItem -LiteralPath $pkg -Recurse -File | ForEach-Object {
    [pscustomobject]@{
        path   = $_.FullName.Substring($pkg.Length + 1).Replace('\', '/')
        sha256 = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower()
        bytes  = $_.Length
    }
} | Sort-Object path)
if ($files.Count -lt 2) { throw "publish produced only $($files.Count) file(s)" }

# Fixed text, sorted entries: same commit, same manifest bytes. Paths use / separators and are
# simple names, so no JSON escaping is needed; the manifest is written with LF and no BOM.
$m = New-Object System.Collections.Generic.List[string]
$m.Add('{')
$m.Add('  "schemaVersion": 1,')
$m.Add('  "name": "wtf-collector",')
$m.Add(('  "version": "{0}",' -f $version))
$m.Add(('  "commit": "{0}",' -f $commit))
$m.Add(('  "builtUtc": "{0}",' -f [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')))
$m.Add('  "runtime": "win-x64 self-contained .NET 10",')
$m.Add('  "executable": "Wtf.Collector.exe",')
$m.Add('  "files": [')
for ($i = 0; $i -lt $files.Count; $i++) {
    $comma = if ($i -lt $files.Count - 1) { ',' } else { '' }
    $m.Add(('    {{ "path": "{0}", "sha256": "{1}", "bytes": {2} }}{3}' -f $files[$i].path, $files[$i].sha256, $files[$i].bytes, $comma))
}
$m.Add('  ]')
$m.Add('}')
[IO.File]::WriteAllText((Join-Path $pkg 'collector-manifest.json'), ($m -join "`n") + "`n", $utf8)

# ------------------------------------------------------------------ smoke test (the way Telegraf runs it)
if (-not $NoSmoke) {
    Write-Host 'Smoke test: two gathers over stdin, as Telegraf execd (signal = "STDIN") will...'
    $exe = Join-Path $pkg 'Wtf.Collector.exe'
    $smokeOut = Join-Path $stage 'smoke-out.txt'
    $smokeErr = Join-Path $stage 'smoke-err.txt'
    "`n`n" | & $exe run --source lhm 1>$smokeOut 2>$smokeErr
    $code = $LASTEXITCODE
    $out = Get-Content -LiteralPath $smokeOut -Raw
    if ($code -ne 0) { throw "smoke test: collector exited $code; stderr: $(Get-Content -LiteralPath $smokeErr -Raw)" }
    $outLines = @($out -split "`n" | Where-Object { $_ })
    $health = @($outLines | Where-Object { $_ -like 'wtf_collector_health,source=lhm*' })
    if ($health.Count -lt 2) { throw "smoke test: expected 2 health lines, got $($health.Count)" }
    $bad = @($outLines | Where-Object { $_ -notmatch '^(wtf_sensor|wtf_collector_health),' })
    if ($bad.Count) { throw "smoke test: unexpected stdout line: $($bad[0])" }
    Write-Host "smoke ok: $($health.Count) health lines, $(@($outLines | Where-Object { $_ -like 'wtf_sensor,*' }).Count) sensor lines"
}

# ------------------------------------------------------------------ zip
$zip = Join-Path $OutDir ('wtf-collector-' + $version + '-' + $commit + '.zip')
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
# Compress-Archive writes backslash entry names on Windows PowerShell; the package is consumed on
# Windows only (install.ps1), so this is fine for a test artifact.
Compress-Archive -Path (Join-Path $pkg '*') -DestinationPath $zip -CompressionLevel Optimal
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $(Split-Path -Leaf $zip)`n", $utf8)

$mb = [math]::Round((Get-Item -LiteralPath $zip).Length / 1MB, 1)
Write-Host "Collector package: $zip ($($files.Count + 1) files, $mb MB)"
Write-Host "SHA-256: $hash"
Write-Host "Manifest: $(Join-Path $pkg 'collector-manifest.json') (version $version, commit $commit)"