<#
.SYNOPSIS
Builds a release: wintelefluxana-<version>.zip from an allowlist of files (and the same bytes as
wintelefluxana.zip, for the permanent "latest" download URL), SHA-256 files, a CycloneDX SBOM of
the pinned third-party components, and release notes. -SmokeTest then checks the package from a
clean extraction.

.DESCRIPTION
Only files matched by the allowlist below go into the ZIP (never tests, CI files, local output,
.env files or logs); anything unexpected in an allowed folder fails the build instead of being
shipped silently. A VERSION file is added so the scripts report the release version.

The ZIP extracts to a single "wintelefluxana" folder. The installation payload (the ZIP, its
stable-name copy, their .sha256 files and get.ps1) depends only on the file tree and the version:
fixed entry order and one fixed entry time, nothing from commit metadata. Two commits with the same
tree (a pull request's test merge and its squash merge) build identical bytes, so the release can
check its rebuild against the ZIP CI tested. Commit-specific facts (commit id, commit time) go only
into the SBOM and the release notes, which are about the published commit; they are deterministic
per commit, so a retried release of the same commit rebuilds them identically.

The version is semver (MAJOR.MINOR.PATCH) from the VERSION file in the repository root, which a
pull request bumps when its merge should be released. The same commit always builds the same
version and bytes, so a retried release finishes instead of making a second one.

.EXAMPLE
.\tools\Build-Release.ps1 -OutDir .\output\release -SmokeTest
.\tools\Build-Release.ps1 -OutDir dist                       # what CI and the release workflow run (version from VERSION)
.\tools\Build-Release.ps1 -Version 1.1.0 -PreviousTag v1.0.0 -OutDir dist -SmokeTest
#>
[CmdletBinding()]
param(
    [ValidatePattern('^\d+\.\d+\.\d+$')][string]$Version,   # default: the VERSION file (semver MAJOR.MINOR.PATCH)
    [string]$OutDir,
    [string]$PreviousTag,        # release notes = commits since this tag
    [switch]$SmokeTest,
    [switch]$KeepSmoke          # keep <OutDir>\smoke (extracted package + generated config) for scanning
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
if (-not $OutDir) { $OutDir = Join-Path $repo 'output\release' }
$OutDir = [IO.Path]::GetFullPath($OutDir)
$utf8 = New-Object Text.UTF8Encoding $false

# ------------------------------------------------------------------ allowlist (repository-relative, / separators)
# What ships lives in src/ and lands at the root of the package, so the package layout (install.ps1
# at the top, scripts\ next to it) is independent of how the repository is organized.
$allow = @(
    '^src/(install|uninstall|setup-influxdb|import-dashboard|rescan-hardware)\.ps1$', '^src/dependencies\.json$'
    '^README\.md$', '^LICENSE$', '^\.github/(SECURITY|CONTRIBUTING)\.md$'
    '^src/scripts/[^/]+\.(ps1|psm1|star|cs)$'
    '^docs/[^/]+\.md$', '^docs/images/[^/]+\.png$'
    '^examples/(dashboard\.json|telegraf\.conf|hardware-profile\.json|transition-map\.json|sensor-profile-lhm\.json|sensor-dashboard-lhm\.json)$'
    '^deploy/README\.md$'
    '^deploy/influxdb[123]/(docker-compose\.yml|\.env\.example)$'
    '^deploy/influxdb[123]/grafana/provisioning/(datasources|dashboards)/[^/]+\.yaml$'
    '^deploy/influxdb[123]/grafana/provisioning/alerting/\.gitkeep$'
)
# Folders whose every tracked file must be allowlisted (catches a new file nobody decided about).
$checked = '^(src|docs|examples|deploy)/'
# Repository path -> path in the package.
function Get-PackagePath([string]$Path) { $Path -replace '^src/', '' -replace '^\.github/(SECURITY|CONTRIBUTING)\.md$', '$1.md' }
# Markdown links written for the repository, rewritten for the package layout.
function Convert-PackageLink([string]$Path, [string]$Text) {
    if ($Path -like '.github/*') { return $Text -replace '\]\(\.\./src/', '](' -replace '\]\(\.\./', '](' }
    $Text -replace '\]\(src/', '](' -replace '\]\(\.\./src/', '](../' -replace '\]\(((?:\.\./)?)\.github/(SECURITY|CONTRIBUTING)\.md', '](${1}${2}.md'
}

Push-Location $repo
try {
    $tracked = @(git ls-files) ; if ($LASTEXITCODE) { throw 'git ls-files failed (run from a git checkout).' }
    $dirty = @(git status --porcelain --untracked-files=no)
    $commit = (git rev-parse HEAD).Trim()
    $commitTime = [DateTimeOffset]::Parse((git show -s --format=%cI HEAD).Trim(), [Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
} finally { Pop-Location }
if (-not $Version) {
    $vf = Join-Path $repo 'src\VERSION'
    if (-not (Test-Path -LiteralPath $vf)) { throw 'No src\VERSION file.' }
    $Version = ([IO.File]::ReadAllText($vf)).Trim()
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "VERSION '$Version' is not MAJOR.MINOR.PATCH." }
}
$files = @($tracked | Where-Object { $f = $_; @($allow | Where-Object { $f -match $_ }).Count })
# src/app/ is the 2.0 app skeleton, a decided non-shipping tree for the 1.x releases: it ships with 2.0.0
# in the signed MSI, which will add its own allowlist entries and signing. Known and deliberate, not silent.
$unknown = @($tracked | Where-Object { $_ -match $checked -and $_ -notin $files -and $_ -notmatch '^src/app/' -and $_ -notin 'src/VERSION', 'src/get.ps1' })   # written below
if ($unknown.Count) { throw "Tracked files not covered by the release allowlist (add them or move them): $($unknown -join ', ')" }
foreach ($must in 'install.ps1', 'uninstall.ps1', 'dependencies.json', 'scripts/Wtf.Common.psm1', 'README.md', 'LICENSE') {
    if ($must -notin @($files | ForEach-Object { Get-PackagePath $_ })) { throw "$must is missing from the package." }
}
if ($dirty.Count) { Write-Warning "Uncommitted changes in tracked files; the package contains the working-tree versions: $($dirty -join '; ')" }

# ------------------------------------------------------------------ stage and zip
$name = "wintelefluxana-$Version"
$top = 'wintelefluxana'                  # folder inside the ZIP: the same for every version
$stage = Join-Path $OutDir $name
if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage | Out-Null
foreach ($f in $files) {
    $dst = Join-Path $stage ((Get-PackagePath $f).Replace('/', '\'))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dst))
    if ($f -match '\.md$') { [IO.File]::WriteAllText($dst, (Convert-PackageLink $f ([IO.File]::ReadAllText((Join-Path $repo $f)))), $utf8) }
    else { Copy-Item -LiteralPath (Join-Path $repo $f) -Destination $dst }
}
[IO.File]::WriteAllText((Join-Path $stage 'VERSION'), "$Version`n", $utf8)
$zip = Join-Path $OutDir "$name.zip"
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Add-Type -AssemblyName System.IO.Compression.FileSystem
# Entries are rooted at one folder, in ordinal order, all with one fixed time: the bytes depend only on the
# files. (Local file times differ between checkouts, and the commit time differs between commits with the
# same tree, such as a pull request's test merge and its squash merge.) / separators for every unzip tool.
$entryTime = [DateTimeOffset]::new(2020, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
$entries = @(Get-ChildItem -LiteralPath $stage -Recurse -File -Force | ForEach-Object { [pscustomobject]@{ Path = $_.FullName; Rel = $top + '/' + $_.FullName.Substring($stage.Length + 1).Replace('\', '/') } })
[Array]::Sort([string[]]($entries | ForEach-Object Rel), [object[]]$entries, [StringComparer]::Ordinal)
$z = [IO.Compression.ZipFile]::Open($zip, 'Create')
try {
    foreach ($e in $entries) {
        $ze = $z.CreateEntry($e.Rel, [IO.Compression.CompressionLevel]::Optimal)
        $ze.LastWriteTime = $entryTime
        $out = $ze.Open(); try { $in = [IO.File]::OpenRead($e.Path); try { $in.CopyTo($out) } finally { $in.Dispose() } } finally { $out.Dispose() }
    }
} finally { $z.Dispose() }
$hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $name.zip`n", $utf8)
# Stable name for https://github.com/Berman510/wintelefluxana/releases/latest/download/wintelefluxana.zip (same bytes).
$stableZip = Join-Path $OutDir 'wintelefluxana.zip'
Copy-Item -LiteralPath $zip -Destination $stableZip -Force
[IO.File]::WriteAllText("$stableZip.sha256", "$hash  wintelefluxana.zip`n", $utf8)
# One-line installer (irm .../latest/download/get.ps1 | iex): this version and this ZIP's hash written in,
# so a release's get.ps1 installs exactly that release's ZIP. Not in the ZIP itself.
$get = [IO.File]::ReadAllText((Join-Path $repo 'src\get.ps1'))
foreach ($k in @(@("`$ownVersion = ''", "`$ownVersion = '$Version'"), @("`$ownSha256 = ''", "`$ownSha256 = '$hash'"))) {
    if (([regex]::Matches($get, [regex]::Escape($k[0]))).Count -ne 1) { throw "src\get.ps1 must contain exactly one line starting with $($k[0])" }
    $get = $get.Replace($k[0], $k[1])
}
# ASCII without a BOM: irm decodes it as text, and iex fails on a leading BOM character.
if ($get -match '[^\x00-\x7F]') { throw 'src\get.ps1 must be plain ASCII (it is run through irm | iex).' }
[IO.File]::WriteAllText((Join-Path $OutDir 'get.ps1'), $get.Replace("`r`n", "`n"), $utf8)

# ------------------------------------------------------------------ website content (docs/website-content.md)
# website-content-<version>.zip: the product facts, docs and screenshots the website shows, checked against this
# tree first (a claim that no longer matches the docs or code fails the build). Its bytes depend only on the tree
# and version, like the package; its manifest names the commit, like the SBOM.
Import-Module (Join-Path $PSScriptRoot 'WebsiteContent.psm1') -Force
$web = Export-WebsiteContent -Repo $repo -OutDir $OutDir -Version $Version -Commit $commit
Write-Host "Website content $(Split-Path -Leaf $web.Zip): SHA-256 $($web.Sha256)"

# ------------------------------------------------------------------ SBOM (CycloneDX 1.5): third-party downloads
# Dependency classes (CycloneDX scope + wintelefluxana:class): installed by every install (required),
# only by -Local (optional), only by the tests (excluded: never on a user's PC), Docker Compose examples
# (optional: the user runs them).
function Get-DependencyClass($usedBy) {
    $u = @($usedBy)
    if ($u | Where-Object { $_ -eq 'install.ps1' }) { return @('required', 'installer') }
    if ($u | Where-Object { $_ -like '*Install-LocalStack*' }) { return @('optional', 'local-stack') }
    if (-not @($u | Where-Object { $_ -notlike 'tests/*' }).Count) { return @('excluded', 'test-only') }
    @('optional', 'other')
}
$deps = (Get-Content -LiteralPath (Join-Path $repo 'src\dependencies.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
$components = foreach ($p in $deps.dependencies.PSObject.Properties) {
    $d = $p.Value
    [ordered]@{
        type = 'application'; name = $p.Name; version = $d.version; scope = (Get-DependencyClass $d.usedBy)[0]
        hashes = @([ordered]@{ alg = 'SHA-256'; content = $d.sha256.ToLower() })
        licenses = @([ordered]@{ expression = $d.license })
        externalReferences = @([ordered]@{ type = 'distribution'; url = $d.url }, [ordered]@{ type = 'website'; url = $d.homepage })
        properties = @([ordered]@{ name = 'wintelefluxana:usedBy'; value = (@($d.usedBy) -join ', ') }, [ordered]@{ name = 'wintelefluxana:class'; value = (Get-DependencyClass $d.usedBy)[1] },
            [ordered]@{ name = 'wintelefluxana:signatureRequired'; value = "$([bool]$d.signature.required)".ToLower() })
    }
}
$images = foreach ($p in $deps.containerImages.PSObject.Properties) { if ($p.Name -notlike '_*') {
    if ("$($p.Value)" -notmatch '^(?<name>[^:@]+):(?<tag>[^@]+)@sha256:(?<digest>[0-9a-f]{64})$') { throw "containerImages.$($p.Name) must be name:tag@sha256:<digest>" }
    $repoPath = if ($Matches.name.Contains('/')) { $Matches.name } else { "library/$($Matches.name)" }
    [ordered]@{ type = 'container'; name = $Matches.name; version = $Matches.tag; scope = 'optional'
        hashes = @([ordered]@{ alg = 'SHA-256'; content = $Matches.digest })
        purl = "pkg:docker/$repoPath@sha256:$($Matches.digest)?tag=$($Matches.tag)"
        properties = @([ordered]@{ name = 'wintelefluxana:usedBy'; value = 'deploy/' }, [ordered]@{ name = 'wintelefluxana:class'; value = 'deploy-example' }) } } }
# Serial number derived from commit + version (a name-based UUID), so the SBOM is reproducible too.
$sha1 = [Security.Cryptography.SHA1]::Create(); $hb = $sha1.ComputeHash([Text.Encoding]::UTF8.GetBytes("wintelefluxana/$commit/$Version")); $sha1.Dispose()
$hb[6] = ($hb[6] -band 0x0F) -bor 0x50; $hb[8] = ($hb[8] -band 0x3F) -bor 0x80
$serial = (-join ($hb[0..15] | ForEach-Object { $_.ToString('x2') })) -replace '^(.{8})(.{4})(.{4})(.{4})(.{12})$', '$1-$2-$3-$4-$5'
$sbom = [ordered]@{
    bomFormat = 'CycloneDX'; specVersion = '1.5'; version = 1; serialNumber = "urn:uuid:$serial"
    metadata = [ordered]@{ timestamp = $commitTime.ToString('yyyy-MM-ddTHH:mm:ssZ')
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

Install or upgrade in one line, in an elevated PowerShell (downloads this version, checks its SHA-256, then starts the installer):

``````powershell
irm https://github.com/Berman510/wintelefluxana/releases/download/v$Version/get.ps1 | iex
``````

Or download **wintelefluxana.zip** (or the identical **$name.zip**), check it, then follow the [installation guide](https://github.com/Berman510/wintelefluxana/blob/v$Version/docs/installation.md):

``````powershell
(Get-FileHash .\wintelefluxana.zip -Algorithm SHA256).Hash   # must equal: $hash
gh attestation verify .\wintelefluxana.zip --repo Berman510/wintelefluxana   # built by this repository's release workflow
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
    $root = Join-Path $x $top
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
    # The one-line installer, as published, against these files (download, verify, extract; no admin).
    $gx = Join-Path $x 'get'
    $gs = [IO.File]::ReadAllText((Join-Path $OutDir 'get.ps1'))
    $cmd = "& ([scriptblock]::Create([IO.File]::ReadAllText('$OutDir\get.ps1'))) -DownloadOnly -Destination '$gx' -BaseUrl '$(([uri]$OutDir).AbsoluteUri)'"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command $cmd | Out-Null
    if ($LASTEXITCODE -or -not (Test-Path -LiteralPath (Join-Path $gx 'install.ps1'))) { throw 'Smoke test: get.ps1 -DownloadOnly did not extract the package.' }
    if ([IO.File]::ReadAllText((Join-Path $gx 'VERSION')).Trim() -ne $Version) { throw 'Smoke test: get.ps1 extracted another version.' }
    if ($gs -notmatch [regex]::Escape("`$ownSha256 = '$hash'")) { throw 'Smoke test: get.ps1 does not carry the ZIP hash.' }
    if (-not $KeepSmoke) { Remove-Item -LiteralPath $x -Recurse -Force }
    Write-Host 'Smoke test passed: package contents, version, offline config and dashboard generation, one-line installer.'
}
