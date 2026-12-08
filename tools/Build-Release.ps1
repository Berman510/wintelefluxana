<#
.SYNOPSIS
Builds a release: wintelefluxana-<version>.zip from an allowlist of files, plus its SHA-256,
a CycloneDX SBOM of the third-party downloads, and release notes. -SmokeTest then checks the
package from a clean extraction.

.DESCRIPTION
Only files matched by the allowlist below go into the ZIP (never tests, CI files, local output,
.env files or logs); anything unexpected in an allowed folder fails the build instead of being
shipped silently. A VERSION file is added so the scripts report the release version.

Versions are CalVer: YYYY.MM.DD.N (N = build number of that day, from 1). The release workflow
computes N from the existing tags; locally, pass -Version or get YYYY.MM.DD.0 ("local build").

.EXAMPLE
.\tools\Build-Release.ps1 -OutDir .\output\release -SmokeTest
.\tools\Build-Release.ps1 -Version 2026.12.08.1 -PreviousTag v2026.12.07.3 -OutDir dist -SmokeTest
#>
[CmdletBinding()]
param(
    [ValidatePattern('^\d{4}\.\d{2}\.\d{2}\.\d+$')][string]$Version = ((Get-Date).ToUniversalTime().ToString('yyyy.MM.dd') + '.0'),
    [string]$OutDir,
    [string]$PreviousTag,        # release notes = commits since this tag
    [switch]$SmokeTest
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\release' }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$utf8 = New-Object Text.UTF8Encoding $false

# ------------------------------------------------------------------ allowlist (repository-relative, / separators)
$allow = @(
    '^(install|uninstall|setup-influxdb|import-dashboard)\.ps1$'
    '^(README|SECURITY|CONTRIBUTING)\.md$', '^LICENSE$', '^dependencies\.json$'
    '^scripts/[^/]+\.(ps1|psm1|star)$'
    '^docs/[^/]+\.md$'
    '^examples/(dashboard\.json|telegraf\.conf|hardware-profile\.json)$'
    '^deploy/README\.md$'
    '^deploy/influxdb[123]/(docker-compose\.yml|\.env\.example)$'
    '^deploy/influxdb[123]/grafana/provisioning/(datasources|dashboards)/[^/]+\.yaml$'
    '^deploy/influxdb[123]/grafana/provisioning/alerting/\.gitkeep$'
)
# Folders whose every tracked file must be allowlisted (catches a new file nobody decided about).
$checked = '^(scripts|docs|examples|deploy)/'

Push-Location $repo
try {
    $tracked = @(git ls-files) ; if ($LASTEXITCODE) { throw 'git ls-files failed (run from a git checkout).' }
    $dirty = @(git status --porcelain --untracked-files=no)
    $commit = (git rev-parse HEAD).Trim()
} finally { Pop-Location }
$files = @($tracked | Where-Object { $f = $_; @($allow | Where-Object { $f -match $_ }).Count })
$unknown = @($tracked | Where-Object { $_ -match $checked -and $_ -notin $files })
if ($unknown.Count) { throw "Tracked files not covered by the release allowlist (add them or move them): $($unknown -join ', ')" }
foreach ($must in 'install.ps1', 'uninstall.ps1', 'dependencies.json', 'scripts/Wtf.Common.psm1', 'README.md', 'LICENSE') {
    if ($must -notin $files) { throw "$must is missing from the package." }
}
if ($dirty.Count) { Write-Warning "Uncommitted changes in tracked files; the package contains the working-tree versions: $($dirty -join '; ')" }

# ------------------------------------------------------------------ stage and zip
$name = "wintelefluxana-$Version"
$stage = Join-Path $OutDir $name
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
foreach ($f in $files) {
    $dst = Join-Path $stage ($f.Replace('/', '\'))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dst))
    Copy-Item -LiteralPath (Join-Path $repo $f) -Destination $dst
}
[IO.File]::WriteAllText((Join-Path $stage 'VERSION'), "$Version`n", $utf8)
$zip = Join-Path $OutDir "$name.zip"
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
# Entries are rooted at the package folder, so the ZIP extracts to a single folder; / separators for every unzip tool.
$z = [IO.Compression.ZipFile]::Open($zip, 'Create')
try {
    foreach ($file in Get-ChildItem -LiteralPath $stage -Recurse -File -Force | Sort-Object FullName) {
        $rel = $name + '/' + $file.FullName.Substring($stage.Length + 1).Replace('\', '/')
        [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($z, $file.FullName, $rel, 'Optimal')
    }
} finally { $z.Dispose() }
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $name.zip`n", $utf8)

# ------------------------------------------------------------------ SBOM (CycloneDX 1.5): third-party downloads
$deps = (Get-Content -LiteralPath (Join-Path $repo 'dependencies.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
$components = foreach ($p in $deps.dependencies.PSObject.Properties) {
    $d = $p.Value
    [ordered]@{
        type = 'application'; name = $p.Name; version = $d.version
        hashes = @([ordered]@{ alg = 'SHA-256'; content = $d.sha256.ToLower() })
        licenses = @([ordered]@{ expression = $d.license })
        externalReferences = @([ordered]@{ type = 'distribution'; url = $d.url }, [ordered]@{ type = 'website'; url = $d.homepage })
        properties = @([ordered]@{ name = 'wintelefluxana:usedBy'; value = (@($d.usedBy) -join ', ') }, [ordered]@{ name = 'wintelefluxana:signatureRequired'; value = "$([bool]$d.signature.required)".ToLower() })
    }
}
$images = foreach ($p in $deps.containerImages.PSObject.Properties) { if ($p.Name -notlike '_*') {
    $img = "$($p.Value)"; $i = $img.LastIndexOf(':')
    [ordered]@{ type = 'container'; name = $img.Substring(0, $i); version = $img.Substring($i + 1); properties = @([ordered]@{ name = 'wintelefluxana:usedBy'; value = 'deploy/' }) } } }
$sbom = [ordered]@{
    bomFormat = 'CycloneDX'; specVersion = '1.5'; version = 1; serialNumber = "urn:uuid:$([guid]::NewGuid())"
    metadata = [ordered]@{ timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        component = [ordered]@{ type = 'application'; name = 'wintelefluxana'; version = $Version; hashes = @([ordered]@{ alg = 'SHA-256'; content = $hash })
            externalReferences = @([ordered]@{ type = 'vcs'; url = "https://github.com/Berman510/wintelefluxana/tree/$commit" }) } }
    components = @($components) + @($images)
}
[IO.File]::WriteAllText((Join-Path $OutDir "$name.sbom.cdx.json"), ($sbom | ConvertTo-Json -Depth 10), $utf8)

# ------------------------------------------------------------------ release notes
$range = @(if ($PreviousTag) { "$PreviousTag..HEAD" } else { '--max-count=20' })
Push-Location $repo
try { $log = @(git log --no-merges --format='- %s (%h)' @range); if ($LASTEXITCODE) { throw "git log $range failed." } } finally { Pop-Location }
if (-not $log.Count) { $log = @('- No changes listed.') }
$depLines = foreach ($p in $deps.dependencies.PSObject.Properties) { "| $($p.Name) | $($p.Value.version) | $($p.Value.usedBy -join ', ') |" }
$notes = @"
## wintelefluxana $Version

Download **$name.zip**, check it, then follow the [installation guide](https://github.com/Berman510/wintelefluxana/blob/v$Version/docs/installation.md):

``````powershell
(Get-FileHash .\$name.zip -Algorithm SHA256).Hash   # must equal: $hash
``````

### Changes$(if ($PreviousTag) { " since $PreviousTag" })

$($log -join "`n")

### Pinned third-party downloads

Verified by SHA-256 (and Authenticode where published) at install time; details in the SBOM (``$name.sbom.cdx.json``).

| Component | Version | Used by |
|---|---|---|
$($depLines -join "`n")

Built from commit $commit.
"@
[IO.File]::WriteAllText((Join-Path $OutDir "$name.notes.md"), $notes.Replace("`r`n", "`n"), $utf8)
Write-Host "Built $zip ($([math]::Round((Get-Item $zip).Length / 1KB)) KB, $($files.Count + 1) files)"
Write-Host "SHA-256 $hash"

# ------------------------------------------------------------------ smoke test from a clean extraction
if ($SmokeTest) {
    $x = Join-Path $OutDir 'smoke'
    if (Test-Path -LiteralPath $x) { Remove-Item -LiteralPath $x -Recurse -Force }
    Expand-Archive -LiteralPath $zip -DestinationPath $x
    $root = Join-Path $x $name
    if (-not (Test-Path -LiteralPath (Join-Path $root 'install.ps1'))) { throw 'Smoke test: install.ps1 not at the package root.' }
    $got = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force).Count
    if ($got -ne $files.Count + 1) { throw "Smoke test: $got files extracted, expected $($files.Count + 1)." }
    $bad = @(Get-ChildItem -LiteralPath $root -Recurse -File -Force | Where-Object { $_.Name -match '^\.env$|\.log$|\.Tests\.ps1$' -or $_.FullName -match '\\(tests|\.github|output)\\' })
    if ($bad.Count) { throw "Smoke test: files that must not ship: $($bad.FullName -join ', ')" }
    $v = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$root\scripts\Wtf.Common.psm1'; Get-WtfVersion"
    if ("$v".Trim() -ne $Version) { throw "Smoke test: the package reports version '$v', expected $Version." }
    # Offline generation from the shipped example profile: config + dashboard, no network, no admin.
    $gen = Join-Path $x 'gen'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$root\install.ps1" -GenerateOnly -NonInteractive -InfluxUrl http://192.0.2.10:8086 -InfluxVersion 1 `
        -Username telegraf -ProfilePath "$root\examples\hardware-profile.json" -OutputDir $gen | Out-Null
    if ($LASTEXITCODE) { throw "Smoke test: install.ps1 -GenerateOnly exited with $LASTEXITCODE." }
    foreach ($f in 'telegraf.conf', 'dashboard.json') { if (-not (Test-Path -LiteralPath (Join-Path $gen $f))) { throw "Smoke test: -GenerateOnly did not write $f." } }
    if ((Get-Content -LiteralPath (Join-Path $gen 'telegraf.conf') -TotalCount 1) -notmatch [regex]::Escape($Version)) { throw 'Smoke test: the generated config does not carry the release version.' }
    $null = Get-Content -LiteralPath (Join-Path $gen 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    Remove-Item -LiteralPath $x -Recurse -Force
    Write-Host 'Smoke test passed: package contents, version, offline config and dashboard generation.'
}
