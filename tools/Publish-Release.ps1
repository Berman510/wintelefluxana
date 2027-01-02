<#
.SYNOPSIS
Publishes the release for one successful CI run on master: verifies the run, builds the package
deterministically, cross-checks it against the CI package job, then creates or recovers the GitHub
release (draft -> upload -> verify -> publish) and sets "latest" by commit ancestry.

.DESCRIPTION
Run by .github/workflows/release.yml with GH_TOKEN and GITHUB_REPOSITORY set, from a full-history
checkout of the commit. The version is the VERSION file (semver). When a release for that version
already exists on an older commit, VERSION was not bumped by this merge: nothing is released.
Safe to re-run: the version and the bytes are the same every time, so a retry finishes a partial
release instead of making a second one, and a published release is never overwritten.
Writes version=, tag=, latest= and action= to $env:GITHUB_OUTPUT when present.

Fast path (-FromMergedPullRequest, on the push to master): when a successful CI run of the merged pull
request tested exactly the merged file tree, that run is the evidence and the release does not wait for
CI on master. Otherwise nothing happens here, and the release follows the master CI run as before.

Two phases, in two jobs of the workflow, with the signing of the Windows Installer package between them
(.github/workflows/signed-msi.yml; from 1.14.0 on, Test-ReleaseHasMsi):
  -PrepareOnly   steps 0-5: trust, build, decide. Publishes nothing. Outputs msi=none|sign|reuse and writes
                 to -HandoffDir what the next jobs need, with the SHA-256 of each one's list:
                   sign         payload\ and scripts\: the package's files, and those of them to sign. From
                                2.0.0 on (Test-ReleaseHasProgram) with the app and the collector, built here.
                                The signing workflow then makes the release's files.
                   none, reuse  release\: the release's files, and msi\: the package signed earlier for this
                                version and commit. From 2.0.0 on the ZIP is built with that package's programs.
                 In every case, after 2.1.2 (Test-ReleaseHasLinux), linux\: the package of the Linux edition, which
                 is not signed. Built here too, and the same bytes as the CI run's.
  -PreparedDir   steps 5-6 with the release's files and, from 1.14.0 on, the signed and verified package in
                 -MsiDir, and after 2.1.2 the Linux package in -LinuxDir. It builds nothing, and refuses to publish
                 such a version without its packages, or with a ZIP that does not hold the signed package's files.

Recovery: re-run the failed Release workflow run (or: gh workflow run Release -f ci_run_id=<id>).

.EXAMPLE
.\tools\Publish-Release.ps1 -CiRunId 47991233186 -DryRun     # decide and build, publish nothing
#>
[CmdletBinding()]
param(
    [long]$CiRunId,
    [switch]$FromMergedPullRequest,
    [string]$Repository = $env:GITHUB_REPOSITORY,
    [string]$Branch = 'master',
    [string]$OutDir = 'dist',
    [string[]]$RequiredJobs,     # default: Get-ReleaseRequiredJob (every CI job)
    [switch]$SkipCiArtifactCheck,
    [switch]$Requested,          # someone started this for this commit (not a merge): see step 0
    [switch]$PrepareOnly,
    [string]$HandoffDir = 'handoff',
    [string]$PreparedDir, [string]$PreparedSha256,     # the release's files (a handoff), and the SHA-256 of their list
    [string]$MsiDir, [string]$MsiSha256,               # the verified package (a handoff too)
    [string]$LinuxDir, [string]$LinuxSha256,           # the Linux package (a handoff too)
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'SignedMsi.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
if ($PreparedDir -and ($PrepareOnly -or $CiRunId -or $FromMergedPullRequest)) { throw '-PreparedDir publishes what an earlier -PrepareOnly made; it goes with no other mode.' }
$OutDir, $HandoffDir = foreach ($d in $OutDir, $HandoffDir) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($d) }      # .NET has its own current folder
if (-not $Repository) { throw 'Set -Repository or GITHUB_REPOSITORY (owner/name).' }
if (-not $RequiredJobs) { $RequiredJobs = Get-ReleaseRequiredJob }
if (-not $env:GH_TOKEN) { $env:GH_TOKEN = & { $ErrorActionPreference = 'Continue'; "$(& gh auth token 2>$null)".Trim() } }   # local dry runs

function Write-Output2 { param([string]$Name, [string]$Value) if ($env:GITHUB_OUTPUT) { "$Name=$Value" | Out-File -FilePath $env:GITHUB_OUTPUT -Append -Encoding utf8 } }
function Test-Ancestor { param([string]$A, [string]$B) $ErrorActionPreference = 'Continue'; & git -C $repo merge-base --is-ancestor $A $B 2>$null; $LASTEXITCODE -eq 0 }
function Invoke-GitQuiet {
    # git output (stdout) or '' on failure, never a terminating stderr error (see Invoke-Gh).
    $ErrorActionPreference = 'Continue'
    $o = & git -C $repo @args 2>$null
    if ($LASTEXITCODE) { '' } else { ($o | Out-String).Trim() }
}

# ------------------------------------------------------------------ 0. was VERSION bumped?
$sha = (& git -C $repo rev-parse HEAD).Trim()
$version = ([IO.File]::ReadAllText((Join-Path $repo 'src\VERSION'))).Trim()
if (-not (ConvertTo-ReleaseVersion $version)) { throw "VERSION '$version' is not MAJOR.MINOR.PATCH." }
$tag = "v$version"
$hasMsi = Test-ReleaseHasMsi $version
$programs = @(if (Test-ReleaseHasProgram $version) { 'app', 'collector' })
$msiName = "wintelefluxana-$version.msi"
if ($hasMsi -and -not $PreparedDir -and -not $PrepareOnly -and -not $DryRun) { throw "wintelefluxana $version is released with its signed package, which only the Release workflow makes. Use -DryRun to see the decision." }
$null = Invoke-GitQuiet fetch --tags --force --quiet origin
$tagSha = Invoke-GitQuiet rev-list -n 1 $tag
if ($tagSha -and $tagSha -ne $sha -and (Test-Ancestor $tagSha $sha)) {
    if ($PreparedDir) { throw "$tag was released from another commit ($tagSha) while this release waited; nothing was published." }
    Write-Host "VERSION is $version, already released as $tag at $($tagSha.Substring(0, 7)); this merge did not bump it, so nothing is released."
    Write-Output2 action skip; Write-Output2 latest false; return
}

if ($hasMsi -and -not ($Requested -or $PreparedDir -or $DryRun)) {
    # A release that asks for approvals starts from the merge that changed VERSION, never from a later one: if that
    # release was rejected or failed, an unrelated merge must not ask again (docs/development.md, recovering).
    $before = Invoke-GitQuiet show "$sha^:src/VERSION"
    if (-not (Test-VersionChanged -Version $version -Before $before)) {
        Write-Host "This merge did not change VERSION ($version, not released yet), so nothing is released. To release it from this commit, start the Release workflow with its CI run id."
        Write-Output2 action skip; Write-Output2 latest false; return
    }
}

# ------------------------------------------------------------------ 1. trust the trigger
if ($PreparedDir) {
    Write-Host 'The CI run was checked by the prepare phase, and its files are used as it made them.'
} elseif ($FromMergedPullRequest) {
    # Which pull request was merged as this commit, and did one of its CI runs test exactly this tree?
    $tree = Invoke-GitQuiet rev-parse "$sha^{tree}"
    $prs = @(Invoke-Gh @('api', "repos/$Repository/commits/$sha/pulls") -Json | Where-Object { $_.merged_at -and $_.merge_commit_sha -eq $sha -and $_.base.ref -eq $Branch })
    $found = $null; $why = @()
    foreach ($pr in $prs) {
        $cand = @((Invoke-Gh @('api', "repos/$Repository/actions/workflows/ci.yml/runs?event=pull_request&head_sha=$($pr.head.sha)&per_page=20") -Json).workflow_runs | Sort-Object id -Descending)
        foreach ($r in $cand) {
            if ("$($r.conclusion)" -ne 'success') { $why += "run $($r.id): $($r.conclusion)"; continue }
            $dl = Join-Path ([IO.Path]::GetTempPath()) "wtf-pr-$($r.id)"
            if (Test-Path $dl) { Remove-Item $dl -Recurse -Force }
            $tested = ''
            try { Invoke-Gh @('run', 'download', "$($r.id)", '--repo', $Repository, '--name', 'release-checksum', '--dir', $dl) | Out-Null
                  $f = Join-Path $dl 'tested-tree.txt'; if (Test-Path $f) { $tested = (Get-Content -LiteralPath $f -Raw).Trim() } } catch { $why += "run $($r.id): no release-checksum artifact"; continue }
            $rj = @((Invoke-Gh @('api', "repos/$Repository/actions/runs/$($r.id)/jobs?per_page=100") -Json).jobs)
            $p = @(Test-PullRequestRunTrust -Run $r -Jobs $rj -Repository $Repository -TestedTree $tested -Tree $tree -HeadSha "$($pr.head.sha)" -RequiredJobs $RequiredJobs)
            if (-not $p.Count) { $found = $r; break }
            $why += "run $($r.id): $($p -join '; ')"
        }
        if ($found) { break }
    }
    if (-not $found) {
        Write-Host "No pull request run tested exactly this tree ($tree); the release follows the CI run on $Branch."
        foreach ($w in $why) { Write-Host "  $w" }
        Write-Output2 action skip; Write-Output2 latest false; return
    }
    $CiRunId = [long]$found.id
    Write-Host "Fast path: CI run $CiRunId (#$($found.run_number)) of pull request #$($prs[0].number) tested exactly this tree ($tree), every required job green."
} else {
    if (-not $CiRunId) { throw 'Give -CiRunId, or -FromMergedPullRequest.' }
    $run = Invoke-Gh @('api', "repos/$Repository/actions/runs/$CiRunId") -Json
    $jobs = @((Invoke-Gh @('api', "repos/$Repository/actions/runs/$CiRunId/jobs?per_page=100") -Json).jobs)
    $problems = @(Test-ReleaseTrigger -Run $run -Jobs $jobs -Repository $Repository -Branch $Branch -Sha $sha -RequiredJobs $RequiredJobs)
    if ($problems.Count) { throw "Not releasing CI run ${CiRunId}:`n - $($problems -join "`n - ")" }
    Write-Host "CI run $CiRunId (#$($run.run_number)) is a successful $Branch push of $sha with all required jobs green."
}

# ------------------------------------------------------------------ 2. existing releases and their commits
$list = @(Invoke-Gh @('api', "repos/$Repository/releases?per_page=100") -Json)
$releases = @(foreach ($r in $list) {
    if (-not (ConvertTo-ReleaseVersion $r.tag_name)) { continue }
    $c = if ($r.draft) { "$($r.target_commitish)" } else { Invoke-GitQuiet rev-list -n 1 $r.tag_name }
    [pscustomobject]@{ Tag = $r.tag_name; Sha = $c; IsDraft = [bool]$r.draft; Id = $r.id }
})


# ------------------------------------------------------------------ 3. deterministic build
$names = @(Get-ReleaseAssetName $version -WithoutMsi)
$notesName = "wintelefluxana-$version.notes.md"
if ($PreparedDir) {
    $from = Assert-Handoff -Path $PreparedDir -ListSha256 $PreparedSha256 -What 'release files'
    [void][IO.Directory]::CreateDirectory($OutDir)
    foreach ($n in $names + $notesName) { Copy-Item -LiteralPath (Join-Path $from $n) -Destination $OutDir -Force }
} else {
    $prev = Select-PreviousRelease -Sha $sha -Releases $releases -IsAncestor ${function:Test-Ancestor}
    $previousTag = if ($prev) { $prev.Tag } else { '' }
    # From 2.0.0 on this is not what gets published: it lacks the programs, as the build CI tested does, and is compared with
    # that one (step 4). The published ZIP has these files and the signed programs.
    $b = @{ Version = $version; OutDir = $OutDir; SmokeTest = $true; TestBuild = [bool]$programs.Count }
    if ($previousTag) { $b.PreviousTag = $previousTag }
    & (Join-Path $PSScriptRoot 'Build-Release.ps1') @b
    $zip = @(Get-ChildItem -LiteralPath $OutDir -Filter 'wintelefluxana-*.zip')[0]
    if ($zip.BaseName -ne "wintelefluxana-$version") { throw "Built $($zip.Name), expected wintelefluxana-$version.zip." }
}
function Get-LocalHash { $local = @{}; foreach ($n in $names) { $local[$n] = (Get-FileHash -LiteralPath (Join-Path $OutDir $n) -Algorithm SHA256).Hash.ToLower() }; $local }
$local = Get-LocalHash
$zipHash = $local["wintelefluxana-$version.zip"]
$webHash = $local["website-content-$version.zip"]

# ------------------------------------------------------------------ 4. provenance: same bytes as the CI package job built and tested
if (-not $SkipCiArtifactCheck -and -not $PreparedDir) {
    $dl = Join-Path ([IO.Path]::GetTempPath()) "wtf-ci-$CiRunId"
    if (Test-Path $dl) { Remove-Item $dl -Recurse -Force }
    Invoke-Gh @('run', 'download', "$CiRunId", '--repo', $Repository, '--name', 'release-checksum', '--dir', $dl) | Out-Null
    $bad = @(Test-ReleaseChecksum -ArtifactDir $dl -Version $version -ZipHash $zipHash -WebsiteZipHash $webHash)
    if ($bad.Count) { throw "Not publishing: $($bad -join '; ')." }
    Write-Host "Rebuilt ZIP matches the CI-tested package: $zipHash"
}

# ------------------------------------------------------------------ 5. what GitHub has for this tag
function Save-GitHubFile([string]$Resource, [string]$Path) {
    # A release asset or an artifact's ZIP, through the API (works for drafts too): the bytes are what matter.
    # (.NET Framework drops the Authorization header on the redirect to the storage host.)
    # GitHub wants another Accept header for each: with the asset's, an artifact is refused (415); with the artifact's, an
    # asset comes as its JSON description.
    $accept = if ($Resource -like 'releases/assets/*') { 'application/octet-stream' } else { 'application/vnd.github+json' }
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -UseBasicParsing -Uri "https://api.github.com/repos/$Repository/$Resource" -OutFile $Path `
        -Headers @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = $accept; 'User-Agent' = 'wintelefluxana-release' }
}
function Get-RemoteState {
    $r = @($list | Where-Object { $_.tag_name -eq $tag })
    $ref = Invoke-Gh @('api', "repos/$Repository/git/ref/tags/$tag") -Json -AllowMissing
    if (-not $r.Count -and -not $ref) { return $null }
    $state = @{ IsDraft = $false; Sha = $null; Assets = @{} }
    if ($ref) { $state.Sha = "$($ref.object.sha)" }
    if ($r.Count) {
        $state.IsDraft = [bool]$r[0].draft
        if ($r[0].draft) { $state.Sha = "$($r[0].target_commitish)" }
        $d = Join-Path ([IO.Path]::GetTempPath()) "wtf-rel-$version-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
        New-Item -ItemType Directory -Path $d | Out-Null
        foreach ($a in @($r[0].assets)) {
            $p = Join-Path $d $a.name
            Save-GitHubFile "releases/assets/$($a.id)" $p
            $state.Assets[$a.name] = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLower()
        }
        Remove-Item $d -Recurse -Force
    }
    $state
}
$remote = Get-RemoteState

# ------------------------------------------------------------------ the Linux package (after 2.1.2)
$linux = @(Get-ReleaseLinuxName $version)
if ($LinuxDir -and -not $linux.Count) { throw "wintelefluxana $version has no Linux package, and was given one." }
if ($linux.Count) {
    $ci = ''
    if ($PreparedDir) {
        if (-not $LinuxDir) { throw "wintelefluxana $version is not published without its Linux package (-LinuxDir)." }
        $from = Assert-Handoff -Path $LinuxDir -ListSha256 $LinuxSha256 -What 'Linux package files'
    } else {
        # Any Python from 3.11 on gives the same bytes, so the runner's own will do.
        $from = Join-Path $OutDir 'linux'
        & python -I -B (Join-Path $PSScriptRoot 'build_linux.py') --out $from
        if ($LASTEXITCODE) { throw "The Linux package was not built (exit $LASTEXITCODE)." }
        if (-not $SkipCiArtifactCheck) {
            $ci = Join-Path ([IO.Path]::GetTempPath()) "wtf-ci-linux-$CiRunId"
            if (Test-Path $ci) { Remove-Item $ci -Recurse -Force }
            Invoke-Gh @('run', 'download', "$CiRunId", '--repo', $Repository, '--name', 'linux-package', '--dir', $ci) | Out-Null
        }
    }
    $why = Get-ReleaseLinuxProblem -Path $from -Version $version -Sha $sha -CiDir $ci
    if ($why) { throw "Not publishing the Linux package: $why." }
    foreach ($n in $linux) { Copy-Item -LiteralPath (Join-Path $from $n) -Destination $OutDir -Force }
    Write-Host "Linux package: $((Get-FileHash -LiteralPath (Join-Path $OutDir $linux[0]) -Algorithm SHA256).Hash.ToLower())$(if ($ci) { ', as CI built it' })"
}

# ------------------------------------------------------------------ the signed package (1.14.0 and later)
$msiSource = 'none'; $handed = @{}
if ($PreparedDir -and $hasMsi) {
    if (-not $MsiDir) { throw "wintelefluxana $version is not published without its signed package (-MsiDir)." }
    $from = Assert-Handoff -Path $MsiDir -ListSha256 $MsiSha256 -What 'signed package files'
    foreach ($n in $msiName, "$msiName.sha256") { Copy-Item -LiteralPath (Join-Path $from $n) -Destination $OutDir -Force }
    $why = Get-ReleaseSignatureProblem -Path (Join-Path $OutDir $msiName)
    if ($why) { throw "Not publishing ${msiName}: $why." }
    $why = Get-ReleaseZipProblem -Zip (Join-Path $OutDir "wintelefluxana-$version.zip") -Msi (Join-Path $OutDir $msiName) -Program $programs
    if ($why) { throw "Not publishing wintelefluxana-$version.zip with ${msiName}: $why." }
} elseif ($PreparedDir -and $MsiDir) {
    throw "Releases before 1.14.0 have no package; $version was given one."
} elseif ($hasMsi) {
    if ($remote -and $remote.Sha -and $remote.Sha -ne $sha) { throw "Refusing to touch ${tag}: $((Get-ReleaseAction -Local $local -Remote $remote -Sha $sha).Reason). Investigate before deleting anything." }
    $stage = Join-Path $OutDir "wintelefluxana-$version"
    # A package signed for this version and commit before: by an earlier attempt, or on the release already.
    $artifactName = Get-ReleaseMsiArtifactName -Version $version -Sha $sha
    $artifacts = @((Invoke-Gh @('api', "repos/$Repository/actions/artifacts?name=$artifactName&per_page=100") -Json).artifacts)
    $runs = @(foreach ($id in @($artifacts | Where-Object { $_ -and -not $_.expired } | ForEach-Object { $_.workflow_run.id } | Select-Object -Unique)) { Invoke-Gh @('api', "repos/$Repository/actions/runs/$id") -Json })
    $artifact = Select-ReleaseMsiArtifact -Name $artifactName -Artifacts $artifacts -Runs $runs -Repository $Repository -Branch $Branch
    $found = Join-Path ([IO.Path]::GetTempPath()) "wtf-signed-$([guid]::NewGuid().ToString('N'))"
    [void][IO.Directory]::CreateDirectory("$found\msi")
    $artifactHash = ''
    if ($artifact) {
        # By its id: a run whose jobs ran again can hold two artifacts of one name.
        Save-GitHubFile "actions/artifacts/$($artifact.id)/zip" "$found\artifact.zip"
        Expand-WtfZip -Path "$found\artifact.zip" -Destination "$found\artifact"
        $why = Get-HandoffProblem -Path "$found\artifact" -AnyList
        if ($why) { throw "The signed package kept by run $($artifact.workflow_run.id) is damaged: $why." }
        $artifactHash = (Get-FileHash -LiteralPath "$found\artifact\files\$msiName" -Algorithm SHA256).Hash.ToLower()
    }
    $plan = Get-ReleaseMsiPlan -Version $version -Remote $remote -ArtifactSha256 $artifactHash
    Write-Host "Signed package: $($plan.Source) ($($plan.Reason))"
    if ($plan.Source -eq 'stop') { throw "Refusing to touch ${tag}: $($plan.Reason)." }
    $msiSource = $plan.Source
    if ($plan.Source -in 'artifact', 'release') {
        $msi = Join-Path "$found\msi" $msiName
        if ($plan.Source -eq 'artifact') { Copy-Item -LiteralPath "$found\artifact\files\$msiName" -Destination $msi }
        else { Save-GitHubFile "releases/assets/$((@($list | Where-Object { $_.tag_name -eq $tag })[0].assets | Where-Object { $_.name -eq $msiName }).id)" $msi }
        # Checked as if it had just been signed: nothing here depends on where it was found. Its programs are not built again
        # to compare: they carry this project's signature, this version and this commit.
        $null = & (Join-Path $PSScriptRoot 'New-MsiSigningInput.ps1') -ReleaseStage $stage -HandoffDir "$found\check"
        $why = Get-ReleaseMsiProblem -Path $msi -Payload "$found\check\payload\files" -Version $version -Program $programs -Sha $sha
        if ($why) { throw "The signed package found for $version ($($plan.Source)) is not this release's: $why. Investigate; nothing was published." }
        $h = (Get-FileHash -LiteralPath $msi -Algorithm SHA256).Hash.ToLower()
        [IO.File]::WriteAllText("$msi.sha256", "$h  $msiName`n", (New-Object Text.UTF8Encoding $false))
        $handed['msi-sha256'] = New-Handoff -Source "$found\msi" -Destination (Join-Path $HandoffDir 'msi')
        foreach ($n in $msiName, "$msiName.sha256") { Copy-Item -LiteralPath (Join-Path "$found\msi" $n) -Destination $OutDir -Force }
        $msiSource = 'reuse'
        if ($programs.Count) {
            & (Join-Path $PSScriptRoot 'Build-SignedRelease.ps1') -Msi $msi -Version $version -PreviousTag $previousTag -Program $programs -OutDir $OutDir
            $local = Get-LocalHash
        }
    } else {
        $built = if ($programs.Count) { & (Join-Path $PSScriptRoot 'Build-Programs.ps1') -Version $version -OutDir "$found\programs" } else { @{} }
        $handed = & (Join-Path $PSScriptRoot 'New-MsiSigningInput.ps1') -ReleaseStage $stage -HandoffDir $HandoffDir @built
    }
    Remove-Item -LiteralPath $found -Recurse -Force
}
foreach ($n in $linux) { $local[$n] = (Get-FileHash -LiteralPath (Join-Path $OutDir $n) -Algorithm SHA256).Hash.ToLower() }
if ($hasMsi -and $msiSource -ne 'sign') {
    foreach ($n in $msiName, "$msiName.sha256") { $local[$n] = (Get-FileHash -LiteralPath (Join-Path $OutDir $n) -Algorithm SHA256).Hash.ToLower() }
}

$decision = Get-ReleaseAction -Local $local -Remote $remote -Sha $sha
$latest = Test-ShouldBeLatest -Sha $sha -Releases @($releases | Where-Object { $_.Tag -ne $tag }) -IsAncestor ${function:Test-Ancestor}
Write-Host "Release ${tag}: $($decision.Action) ($($decision.Reason)); latest=$latest"
Write-Output2 version $version; Write-Output2 tag $tag; Write-Output2 latest "$latest".ToLower(); Write-Output2 action $decision.Action
if ($decision.Action -eq 'conflict') { throw "Refusing to touch ${tag}: $($decision.Reason). Investigate before deleting anything." }
if ($PrepareOnly) {
    # What the publish phase uploads is what was built and checked here or, with something to sign, what the signing workflow
    # makes from it: then nothing that could be published goes on from here but the Linux package, which has nothing to sign.
    if ($msiSource -ne 'sign') { $handed['files-sha256'] = New-Handoff -Source $OutDir -Destination (Join-Path $HandoffDir 'release') -File ($names + $notesName) }
    if ($linux.Count) { $handed['linux-sha256'] = New-Handoff -Source $OutDir -Destination (Join-Path $HandoffDir 'linux') -File $linux }
    foreach ($k in $handed.Keys) { Write-Output2 $k $handed[$k] }
    Write-Output2 sha $sha; Write-Output2 msi $msiSource; Write-Output2 previous-tag $previousTag
    Write-Host "Prepared $tag; signed package: $msiSource. Nothing was published."; return
}
if ($DryRun) { Write-Host "Dry run: would upload $($decision.Upload -join ', ')$(if ($msiSource -eq 'sign') { ', and the package once it is signed' })"; return }

# ------------------------------------------------------------------ 6. publish
$paths = @($decision.Upload | ForEach-Object { Join-Path $OutDir $_ })
$latestFlag = "--latest=$("$latest".ToLower())"
switch ($decision.Action) {
    'create' {
        Invoke-Gh (@('release', 'create', $tag, '--repo', $Repository, '--draft', '--target', $sha, '--title', "wintelefluxana $version",
            '--notes-file', (Join-Path $OutDir "wintelefluxana-$version.notes.md")) + $paths) | Out-Null
    }
    'resume' { if ($paths.Count) { Invoke-Gh (@('release', 'upload', $tag, '--repo', $Repository, '--clobber') + $paths) | Out-Null } }
    'repair' { Invoke-Gh (@('release', 'upload', $tag, '--repo', $Repository) + $paths) | Out-Null }
}
if ($decision.Action -ne 'complete') {
    # The releases list lags behind a create or upload by a few seconds (a draft has no tag to look up
    # instead): read it again until the release and its assets show, for up to about a minute.
    for ($try = 1; ; $try++) {
        $list = @(Invoke-Gh @('api', "repos/$Repository/releases?per_page=100") -Json)
        $check = Get-ReleaseAction -Local $local -Remote (Get-RemoteState) -Sha $sha
        $ok = $check.Action -eq 'complete' -or ($check.Action -eq 'resume' -and -not $check.Upload.Count)
        if ($ok -or $check.Action -eq 'conflict' -or $try -ge 7) { break }
        Write-Host "Release not fully visible yet ($($check.Reason)); checking again in 10 s"
        Start-Sleep -Seconds 10
    }
    if (-not $ok) { throw "Uploaded assets do not verify: $($check.Reason)" }
    Write-Host 'All assets uploaded and verified by hash.'
}
# Publish the draft (creates the tag at $sha) and set latest explicitly, every time: a retry fixes it too.
Invoke-Gh @('release', 'edit', $tag, '--repo', $Repository, '--draft=false', $latestFlag) | Out-Null
$ref = Invoke-Gh @('api', "repos/$Repository/git/ref/tags/$tag") -Json
if ("$($ref.object.sha)" -ne $sha) { throw "Tag $tag points to $($ref.object.sha), expected $sha." }
Write-Host "Published $tag ($sha)$(if ($latest) { ' as latest' } else { ' (not latest: a newer commit is already released)' })."
