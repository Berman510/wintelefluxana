# Release decisions, kept free of GitHub calls so tests can cover every scenario
# (out-of-order CI, retries, partial publication). tools/Publish-Release.ps1 does the I/O.
Set-StrictMode -Version 2

function ConvertTo-ReleaseVersion {
    # 'v1.2.3' / '1.2.3' (semver MAJOR.MINOR.PATCH) -> [version] for ordering; $null if not a release tag.
    param([string]$Tag)
    if ($Tag -match '^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$') { return [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) }
    $null
}

function Test-VersionBump {
    <#
    Checks the VERSION file of a change against the target branch and the released tags. Returns
    the problems (empty = fine). Not changing VERSION is fine: the merge then releases nothing.
    A changed VERSION must be MAJOR.MINOR.PATCH, higher than the branch's and than every release.
    #>
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Version, [AllowEmptyString()][string]$BaseVersion, [string[]]$Tags = @())
    $p = New-Object System.Collections.Generic.List[string]
    $v = ConvertTo-ReleaseVersion $Version
    if (-not $v) { $p.Add("VERSION '$Version' is not MAJOR.MINOR.PATCH (for example 1.4.0)"); return $p.ToArray() }
    if ($Version -eq $BaseVersion) { return $p.ToArray() }
    $base = ConvertTo-ReleaseVersion $BaseVersion
    if ($base -and $v -le $base) { $p.Add("VERSION $Version is not higher than the target branch's $BaseVersion") }
    if ($Tags -contains "v$Version") { $p.Add("v$Version is already released") }
    $max = @($Tags | ForEach-Object { ConvertTo-ReleaseVersion $_ } | Where-Object { $_ } | Sort-Object -Descending) | Select-Object -First 1
    if ($max -and $v -le $max -and -not ($Tags -contains "v$Version")) { $p.Add("VERSION $Version is not higher than the latest release v$max") }
    $p.ToArray()
}

function Get-ReleaseRequiredJob {
    <#
    The CI jobs a release needs to have succeeded: every job of .github/workflows/ci.yml, by display
    name. One list for both release paths (master run and pull request run); a test checks it against
    the workflow, so adding a CI job without deciding about it here fails the tests.
    #>
    @('Detect changes', 'Version check', 'Unit tests and lint', 'Unit tests (PowerShell 7)', 'Integration (InfluxDB 1/2/3, Grafana)',
        'Unit test part (5.1 dashboards)', 'Unit test part (5.1 setup)', 'Unit test part (5.1 rest)', 'Unit test part (lint)', 'Unit test part (PowerShell 7 dashboards)', 'Unit test part (PowerShell 7 setup)', 'Unit test part (PowerShell 7 rest)',
        'Integration servers (InfluxDB 1 and Grafana)', 'Integration servers (InfluxDB 2)', 'Integration servers (InfluxDB 3)',
        'Lifecycle part (install and tray)', 'Lifecycle part (frame capture and package)', 'Lifecycle part (2.0 refused and first installs)', 'Lifecycle part (2.0 upgrade)', 'Lifecycle part (2.0 app and tray)',
        'Install lifecycle (install, rollback, upgrade, uninstall)', 'MSI lifecycle (install, upgrade, take-over, uninstall)',
        'Local stack (real InfluxDB + Grafana start, rollback)',
        'Release package (build + smoke test)', 'Secret scan (Gitleaks)', 'Docker Compose examples', 'Traffic statistics tools',
        'Pinned components inventory', 'Website content', 'App build and tests (.NET)', 'Program packages (.NET)',
        'Linux edition', 'Linux edition package (built twice)', 'Linux edition part (Python 3.11)', 'Linux edition part (newest Python)', 'Linux edition part (desktop)', 'Linux edition part (dashboard generator)', 'Linux edition part (canvas generator)',
        'Linux edition install (servers on the PC)', 'Linux edition install (existing servers)', 'Linux edition install (InfluxDB 2 and 3)', 'Linux edition install (failing steps)', 'Linux edition install (interrupted)',
        'Linux edition install (another drive)', 'Linux edition install (going back)', 'Linux edition install (moving to other servers)', 'Linux edition install (InfluxDB and Grafana)')
}

function Test-WorkflowPath([string]$Path, [string]$Expected) { $Path -eq $Expected -or $Path -like "$Expected@*" }

function Test-ReleaseChecksum {
    <#
    Compares the rebuilt ZIP's SHA-256 with the one in the CI run's release-checksum artifact (the
    package CI built and smoke-tested). Returns the problems; empty = the same bytes.
    #>
    param([Parameter(Mandatory)][string]$ArtifactDir, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$ZipHash, [string]$WebsiteZipHash)
    $f = @(Get-ChildItem -LiteralPath $ArtifactDir -Filter "wintelefluxana-$Version.zip.sha256" -ErrorAction SilentlyContinue)
    if (-not $f.Count) { return "the CI run's release-checksum artifact has no wintelefluxana-$Version.zip.sha256 (version mismatch?)" }
    $ci = ([IO.File]::ReadAllText($f[0].FullName)).Trim().Split(' ')[0].ToLower()
    if ($ci -notmatch '^[0-9a-f]{64}$') { return "the CI checksum file is malformed" }
    if ($ci -ne $ZipHash.ToLower()) { return "rebuilt ZIP ($($ZipHash.ToLower())) differs from the one CI tested ($ci)" }
    if ($WebsiteZipHash) {
        # The website content is built in the same CI job (Build-Release.ps1): same tree, same bytes.
        $w = @(Get-ChildItem -LiteralPath $ArtifactDir -Filter "website-content-$Version.zip.sha256" -ErrorAction SilentlyContinue)
        if (-not $w.Count) { return "the CI run's release-checksum artifact has no website-content-$Version.zip.sha256" }
        $wci = ([IO.File]::ReadAllText($w[0].FullName)).Trim().Split(' ')[0].ToLower()
        if ($wci -ne $WebsiteZipHash.ToLower()) { return "rebuilt website content ($($WebsiteZipHash.ToLower())) differs from the one CI built ($wci)" }
    }
}

function Test-PullRequestRunTrust {
    <#
    Checks a pull request's CI run as the evidence for releasing a merge without waiting for the
    master run (the fast path). Returns the problems; empty = trusted. The run must be a successful
    pull_request run of the CI workflow, from this repository (never a fork), with every required job
    successful, and it must have tested exactly the merged tree: identical files mean identical code,
    tests and workflows, so it is as good as a run on the merge commit.
    #>
    param(
        [Parameter(Mandatory)]$Run,
        [object[]]$Jobs = @(),
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][AllowEmptyString()][string]$TestedTree,
        [Parameter(Mandatory)][string]$Tree,
        [string]$HeadSha,                       # the pull request's head commit, as GitHub reports it for the merged PR
        [string]$WorkflowPath = '.github/workflows/ci.yml',
        [string[]]$RequiredJobs = @()
    )
    $p = New-Object System.Collections.Generic.List[string]
    if ("$($Run.repository.full_name)" -ne $Repository) { $p.Add("run belongs to '$($Run.repository.full_name)', not $Repository") }
    if ("$($Run.head_repository.full_name)" -ne $Repository) { $p.Add("run tested code from '$($Run.head_repository.full_name)' (a fork?), not $Repository") }
    if ("$($Run.event)" -ne 'pull_request') { $p.Add("run was triggered by '$($Run.event)', not a pull request") }
    if ("$($Run.conclusion)" -ne 'success') { $p.Add("run concluded '$($Run.conclusion)', not success") }
    if (-not (Test-WorkflowPath "$($Run.path)" $WorkflowPath)) { $p.Add("run is from workflow '$($Run.path)', not $WorkflowPath") }
    if ($HeadSha -and "$($Run.head_sha)" -ne $HeadSha) { $p.Add("run tested head $($Run.head_sha), the pull request's head is $HeadSha") }
    if ($Tree -notmatch '^[0-9a-f]{40}$') { $p.Add("not a tree id: '$Tree'") }
    elseif ("$TestedTree".Trim() -ne $Tree) { $p.Add("run tested tree '$("$TestedTree".Trim())', the merge has $Tree") }
    foreach ($name in $RequiredJobs) {
        $j = @($Jobs | Where-Object { $_.name -eq $name })
        if (-not $j.Count) { $p.Add("required job '$name' did not run") }
        elseif (@($j | Where-Object { $_.conclusion -ne 'success' }).Count) { $p.Add("required job '$name' concluded '$($j[-1].conclusion)'") }
    }
    $p.ToArray()
}

function Test-ReleaseTrigger {
    <#
    Checks the CI run a release is about to be made from (from GET /actions/runs/{id}). Returns the
    problems; empty = trusted. Only a successful push to the default branch of this repository, from
    the CI workflow file, at the expected commit, with every required job successful.
    #>
    param(
        [Parameter(Mandatory)]$Run,
        [object[]]$Jobs = @(),
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][string]$Branch,
        [Parameter(Mandatory)][string]$Sha,
        [string]$WorkflowPath = '.github/workflows/ci.yml',
        [string[]]$RequiredJobs = @()
    )
    $p = New-Object System.Collections.Generic.List[string]
    if ("$($Run.repository.full_name)" -ne $Repository) { $p.Add("run belongs to '$($Run.repository.full_name)', not $Repository") }
    if ("$($Run.head_repository.full_name)" -ne $Repository) { $p.Add("run tested code from '$($Run.head_repository.full_name)' (a fork?), not $Repository") }
    if ("$($Run.event)" -ne 'push') { $p.Add("run was triggered by '$($Run.event)', not a push") }
    if ("$($Run.head_branch)" -ne $Branch) { $p.Add("run is for branch '$($Run.head_branch)', not $Branch") }
    if ("$($Run.conclusion)" -ne 'success') { $p.Add("run concluded '$($Run.conclusion)', not success") }
    if ("$($Run.head_sha)" -ne $Sha) { $p.Add("run tested $($Run.head_sha), not $Sha") }
    if (-not (Test-WorkflowPath "$($Run.path)" $WorkflowPath)) { $p.Add("run is from workflow '$($Run.path)', not $WorkflowPath") }
    foreach ($name in $RequiredJobs) {
        $j = @($Jobs | Where-Object { $_.name -eq $name })
        if (-not $j.Count) { $p.Add("required job '$name' did not run") }
        elseif (@($j | Where-Object { $_.conclusion -ne 'success' }).Count) { $p.Add("required job '$name' concluded '$($j[-1].conclusion)'") }
    }
    $p.ToArray()
}

function Select-PreviousRelease {
    # The newest published release whose commit is a strict ancestor of $Sha (for "changes since").
    param([Parameter(Mandatory)][string]$Sha, [object[]]$Releases = @(), [Parameter(Mandatory)][scriptblock]$IsAncestor)
    $Releases | Where-Object { -not $_.IsDraft -and $_.Sha -ne $Sha -and (& $IsAncestor $_.Sha $Sha) } |
        Sort-Object { ConvertTo-ReleaseVersion $_.Tag } -Descending | Select-Object -First 1
}

function Test-ShouldBeLatest {
    <#
    A release is marked "latest" unless a commit already released is newer on the branch (has $Sha
    as an ancestor). Ordering comes from git ancestry, not from which CI run finished first.
    #>
    param([Parameter(Mandatory)][string]$Sha, [object[]]$Releases = @(), [Parameter(Mandatory)][scriptblock]$IsAncestor)
    $newer = @($Releases | Where-Object { -not $_.IsDraft -and $_.Sha -ne $Sha -and (& $IsAncestor $Sha $_.Sha) })
    -not $newer.Count
}

function Get-ReleaseAction {
    <#
    Decides what to do given the locally built assets and what GitHub already has for the tag.
      $Local:  @{ '<asset name>' = '<sha256>' }   (the deterministic build of this commit)
      $Remote: $null (no release) or @{ IsDraft; Sha (tag/target commit); Assets = @{ name = sha256 } }
    Returns @{ Action; Upload (names); Reason } with Action:
      create   - no release: create a draft, upload, verify, publish
      resume   - a draft from an interrupted attempt: upload what is missing or different, verify, publish
      repair   - published, some assets missing, none different: upload only the missing ones
      complete - published with exactly these bytes: nothing to do
      conflict - published with different bytes, or for another commit: stop, never overwrite
    #>
    param([Parameter(Mandatory)][hashtable]$Local, $Remote, [Parameter(Mandatory)][string]$Sha)
    if ($null -eq $Remote) { return @{ Action = 'create'; Upload = @($Local.Keys | Sort-Object); Reason = 'no release yet' } }
    if ($Remote.Sha -and $Remote.Sha -ne $Sha) { return @{ Action = 'conflict'; Upload = @(); Reason = "the tag/release targets $($Remote.Sha), not $Sha" } }
    $assets = if ($Remote.Assets) { $Remote.Assets } else { @{} }
    $missing = @($Local.Keys | Where-Object { -not $assets.ContainsKey($_) } | Sort-Object)
    $different = @($Local.Keys | Where-Object { $assets.ContainsKey($_) -and "$($assets[$_])".ToLower() -ne "$($Local[$_])".ToLower() } | Sort-Object)
    $extra = @($assets.Keys | Where-Object { -not $Local.ContainsKey($_) } | Sort-Object)
    if ($Remote.IsDraft) {
        return @{ Action = 'resume'; Upload = @($missing + $different); Reason = "draft from an earlier attempt ($($missing.Count) missing, $($different.Count) different)" }
    }
    if ($different.Count -or $extra.Count) {
        return @{ Action = 'conflict'; Upload = @(); Reason = "published release differs: changed $($different -join ', ')$(if ($extra.Count) { "; unexpected $($extra -join ', ')" })" }
    }
    if ($missing.Count) { return @{ Action = 'repair'; Upload = $missing; Reason = "published release lacks $($missing -join ', ')" } }
    @{ Action = 'complete'; Upload = @(); Reason = 'already published with identical assets' }
}

function Test-ReleaseHasMsi {
    <# Whether a version's release contains the signed Windows Installer package: from 1.14.0 on. #>
    param([Parameter(Mandatory)][string]$Version)
    $v = ConvertTo-ReleaseVersion $Version
    if (-not $v) { throw "'$Version' is not MAJOR.MINOR.PATCH." }
    $v -ge [version]'1.14.0'
}

function Test-ReleaseHasProgram {
    <# Whether a version's release contains the compiled app and collector, both signed: every one from 2.0.0 on. #>
    param([Parameter(Mandatory)][string]$Version)
    $v = ConvertTo-ReleaseVersion $Version
    if (-not $v) { throw "'$Version' is not MAJOR.MINOR.PATCH." }
    $v -ge [version]'2.0.0'
}

function Test-ReleaseHasLinux {
    <# Whether a version's release contains the package of the Linux edition: every one after 2.1.2. #>
    param([Parameter(Mandatory)][string]$Version)
    $v = ConvertTo-ReleaseVersion $Version
    if (-not $v) { throw "'$Version' is not MAJOR.MINOR.PATCH." }
    $v -gt [version]'2.1.2'
}

function Get-ReleaseLinuxName {
    <# The files tools/build_linux.py builds for a version's release: the package, its checksum and its SBOM. Nothing before they were part of it. #>
    param([Parameter(Mandatory)][string]$Version)
    if (Test-ReleaseHasLinux $Version) { 'wintelefluxana-linux-x64.tar.gz', 'wintelefluxana-linux-x64.tar.gz.sha256', 'wintelefluxana-linux-x64.sbom.cdx.json' }
}

function Get-ReleaseLinuxProblem {
    <#
    Why the three files of the Linux package in -Path are not this release's ('' when they are): its checksum file, and an SBOM that
    names these bytes, this version and this commit. -CiDir: the CI run's linux-package artifact, which must have the same bytes.
    #>
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Sha, [string]$CiDir)
    $package, $sum, $sbom = Get-ReleaseLinuxName $Version
    foreach ($n in $package, $sum, $sbom) { if (-not (Test-Path -LiteralPath (Join-Path $Path $n) -PathType Leaf)) { return "$n is missing" } }
    $hash = (Get-FileHash -LiteralPath (Join-Path $Path $package) -Algorithm SHA256).Hash.ToLower()
    $line = "$hash  $package`n"
    if ([IO.File]::ReadAllText((Join-Path $Path $sum)) -cne $line) { return "$sum is not the checksum of $package" }
    $about = ([IO.File]::ReadAllText((Join-Path $Path $sbom)) | ConvertFrom-Json).metadata.component
    if ($about.version -cne $Version -or @($about.hashes)[0].content -cne $hash) { return "$sbom is not of this package" }
    if (-not "$(@($about.externalReferences)[0].url)".EndsWith("/tree/$Sha")) { return "$sbom is not of this commit" }
    if ($CiDir) {
        $ci = Join-Path $CiDir $sum
        if (-not (Test-Path -LiteralPath $ci -PathType Leaf)) { return "the CI run's linux-package artifact has no $sum" }
        $built = [IO.File]::ReadAllText($ci)
        if ($built -cne $line) { return "the rebuilt package ($hash) differs from the one CI built ($($built.Trim().Split(' ')[0]))" }
    }
    ''
}

function Get-ReleaseNoteText {
    <#
    The written notes of a version, docs/release-notes-<version>.md in -Repo, for the body of its GitHub release: without
    the page's title, back link and introduction (all before the first "### "), and with links that work outside docs/.
    Nothing when the version has no such file: most releases have only the list of commits.
    #>
    param([Parameter(Mandatory)][string]$Repo, [Parameter(Mandatory)][string]$Version)
    $file = Join-Path $Repo "docs\release-notes-$Version.md"
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return }
    $text = [IO.File]::ReadAllText($file).Replace("`r`n", "`n")
    $at = $text.IndexOf("`n### ")
    if ($at -lt 0) { throw "docs/release-notes-$Version.md has no '### ' section." }
    $base = "https://github.com/Berman510/wintelefluxana/blob/v$Version/"
    $text = [regex]::Replace($text.Substring($at).Trim(), '\]\(\.\./(?=[^)\s])', "]($base")
    [regex]::Replace($text, '\]\((?=[A-Za-z0-9._-]+\.md[)#])', "](${base}docs/")
}

function Test-VersionChanged {
    <# Whether a merge changed VERSION, from the text of the file at its parent commit ('' = there was none). #>
    param([Parameter(Mandatory)][string]$Version, [AllowEmptyString()][AllowNull()][string]$Before)
    "$Before".Trim() -ne $Version
}

function Get-ReleaseAssetName {
    <# The files of a version's release. -WithoutMsi: those tools/Build-Release.ps1 builds. #>
    param([Parameter(Mandatory)][string]$Version, [switch]$WithoutMsi)
    "wintelefluxana-$Version.zip", "wintelefluxana-$Version.zip.sha256", 'wintelefluxana.zip', 'wintelefluxana.zip.sha256', "wintelefluxana-$Version.sbom.cdx.json", 'get.ps1',
        "website-content-$Version.zip", "website-content-$Version.zip.sha256", "website-content-$Version.manifest.json"
    if ($WithoutMsi) { return }
    if (Test-ReleaseHasMsi $Version) { "wintelefluxana-$Version.msi", "wintelefluxana-$Version.msi.sha256" }
    Get-ReleaseLinuxName $Version
}

function Get-ReleaseMsiArtifactName {
    <# The workflow artifact holding the signed and verified package of one version, built from one commit. #>
    param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Sha)
    "verified-msi-$Version-$Sha"
}

function Select-ReleaseMsiArtifact {
    <#
    The newest artifact of that name an earlier attempt left ($null: none). Any workflow run of the repository can
    upload an artifact with any name, a fork's pull request too, so only one made by the Release workflow, on -Branch
    of this repository, counts. -Runs: the artifacts' workflow runs, as the API gives them. (The package's signature
    and content are checked as well, whatever it comes from.)
    #>
    param([Parameter(Mandatory)][string]$Name, [object[]]$Artifacts = @(), [object[]]$Runs = @(), [Parameter(Mandatory)][string]$Repository, [Parameter(Mandatory)][string]$Branch)
    foreach ($a in @($Artifacts | Where-Object { $_ -and $_.name -ceq $Name -and -not $_.expired } | Sort-Object { [long]$_.id } -Descending)) {
        $r = @($Runs | Where-Object { $_ -and "$($_.id)" -eq "$($a.workflow_run.id)" }) | Select-Object -First 1
        if (-not $r -or "$($r.repository.full_name)" -ne $Repository -or "$($r.head_repository.full_name)" -ne $Repository) { continue }
        if ("$($r.event)" -notin 'push', 'workflow_run', 'workflow_dispatch' -or "$($r.head_branch)" -ne $Branch) { continue }
        if (Test-WorkflowPath "$($r.path)" '.github/workflows/release.yml') { return $a }
    }
    $null
}

function Get-ReleaseMsiPlan {
    <#
    Where a release's signed package comes from. A package signed again has other bytes and another package code, and
    Windows Installer refuses it over the first one of the same version (error 1638), so one that exists is used again.
      -Remote:         what GitHub has for the tag, as for Get-ReleaseAction
      -ArtifactSha256: the package an earlier attempt left as an artifact, already verified ('' = none)
    Returns @{ Source; Reason } with Source:
      none     - this version has no package
      release  - the package already uploaded to the release
      artifact - the one an earlier attempt signed and verified
      sign     - there is none yet: sign one
      stop     - the published release has no usable package and must not get another one
    #>
    param([Parameter(Mandatory)][string]$Version, $Remote, [AllowEmptyString()][string]$ArtifactSha256 = '')
    if (-not (Test-ReleaseHasMsi $Version)) { return @{ Source = 'none'; Reason = "releases have the package from 1.14.0 on" } }
    $msi = "wintelefluxana-$Version.msi"
    $assets = if ($Remote -and $Remote.Assets) { $Remote.Assets } else { @{} }
    # The hash of the .sha256 file that goes with a package of a given hash: whether the release's names that package.
    $names = { param([string]$hash) $assets.ContainsKey("$msi.sha256") -and "$($assets["$msi.sha256"])" -eq (Get-TextSha256 "$hash  $msi`n") }
    if ($Remote -and -not $Remote.IsDraft) {
        if ($assets.ContainsKey($msi)) { return @{ Source = 'release'; Reason = 'the package is published' } }
        if ($ArtifactSha256 -and (-not $assets.ContainsKey("$msi.sha256") -or (& $names $ArtifactSha256))) { return @{ Source = 'artifact'; Reason = 'the published release lacks the package an earlier attempt signed' } }
        return @{ Source = 'stop'; Reason = "the published release lacks $msi and no earlier attempt's package matches it; one signed now would be another package of the same version" }
    }
    if ($ArtifactSha256) { return @{ Source = 'artifact'; Reason = 'an earlier attempt signed and verified it' } }
    if ($assets.ContainsKey($msi) -and (& $names "$($assets[$msi])")) { return @{ Source = 'release'; Reason = 'an earlier attempt uploaded it to the draft' } }
    @{ Source = 'sign'; Reason = 'no signed package of this version and commit exists yet' }
}

function Get-TextSha256([string]$Text) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}

function Invoke-PackageSmokeTest {
    <#
    Runs an extracted package from -Root, offline and without administrator rights: the version it reports, and the
    config and dashboard it generates from the shipped example profile into -OutputDir. Throws when something is off.
    #>
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$OutputDir)
    $ErrorActionPreference = 'Stop'
    $v = & powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Import-Module '$Root\scripts\Wtf.Common.psm1'; Get-WtfVersion"
    if ("$v".Trim() -ne $Version) { throw "Smoke test: the package reports version '$v', expected $Version." }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$Root\install.ps1" -GenerateOnly -NonInteractive -InfluxUrl http://192.0.2.10:8086 -InfluxVersion 1 `
        -Username telegraf -ProfilePath "$Root\examples\hardware-profile.json" -OutputDir $OutputDir | Out-Null
    if ($LASTEXITCODE) { throw "Smoke test: install.ps1 -GenerateOnly exited with $LASTEXITCODE." }
    foreach ($f in 'telegraf.conf', 'dashboard.json') { if (-not (Test-Path -LiteralPath (Join-Path $OutputDir $f))) { throw "Smoke test: -GenerateOnly did not write $f." } }
    if ((Get-Content -LiteralPath (Join-Path $OutputDir 'telegraf.conf') -TotalCount 1) -notmatch [regex]::Escape($Version)) { throw 'Smoke test: the generated config does not carry the release version.' }
    $null = Get-Content -LiteralPath (Join-Path $OutputDir 'dashboard.json') -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Invoke-Gh {
    # gh with JSON output parsed; throws on failure. -AllowMissing returns $null for HTTP 404.
    param([string[]]$Arguments, [switch]$Json, [switch]$AllowMissing)
    # Windows PowerShell 5.1: with 'Stop', a native command's stderr line (gh prints 'HTTP 404'
    # there) is thrown before the exit code can be checked. Decide from the exit code instead.
    $ErrorActionPreference = 'Continue'
    $out = & gh @Arguments 2>&1
    if ($LASTEXITCODE) {
        $text = ($out | Out-String)
        if ($AllowMissing -and $text -match 'HTTP 404|Not Found|release not found') { return $null }
        throw "gh $($Arguments[0..1] -join ' ') failed: $($text.Trim())"
    }
    if ($Json) { return (($out | Where-Object { $_ -is [string] }) -join "`n" | ConvertFrom-Json) }
    $out
}

Export-ModuleMember -Function ConvertTo-ReleaseVersion, Test-VersionBump, Get-ReleaseRequiredJob, Test-ReleaseChecksum, Test-PullRequestRunTrust, Test-ReleaseTrigger, Select-PreviousRelease, Test-ShouldBeLatest, Get-ReleaseAction, Test-ReleaseHasMsi, Test-ReleaseHasProgram, Test-ReleaseHasLinux, Get-ReleaseLinuxName, Get-ReleaseLinuxProblem, Test-VersionChanged, Get-ReleaseAssetName, Get-ReleaseMsiArtifactName, Select-ReleaseMsiArtifact, Get-ReleaseMsiPlan, Invoke-PackageSmokeTest, Invoke-Gh, Get-ReleaseNoteText
