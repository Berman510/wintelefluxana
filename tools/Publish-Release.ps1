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
    [string[]]$RequiredJobs = @('Unit tests and lint', 'Integration (InfluxDB 1/2/3, Grafana)',
        'Install lifecycle (install, rollback, upgrade, uninstall)', 'Release package (build + smoke test)', 'Secret scan (Gitleaks)', 'Docker Compose examples'),
    [switch]$SkipCiArtifactCheck,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
if (-not $Repository) { throw 'Set -Repository or GITHUB_REPOSITORY (owner/name).' }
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
$null = Invoke-GitQuiet fetch --tags --force --quiet origin
$tagSha = Invoke-GitQuiet rev-list -n 1 $tag
if ($tagSha -and $tagSha -ne $sha -and (Test-Ancestor $tagSha $sha)) {
    Write-Host "VERSION is $version, already released as $tag at $($tagSha.Substring(0, 7)); this merge did not bump it, so nothing is released."
    Write-Output2 action skip; Write-Output2 latest false; return
}

# ------------------------------------------------------------------ 1. trust the trigger
if ($FromMergedPullRequest) {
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
            $p = @(Test-PullRequestRunTrust -Run $r -Jobs $rj -Repository $Repository -TestedTree $tested -Tree $tree -RequiredJobs $RequiredJobs)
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
$prev = Select-PreviousRelease -Sha $sha -Releases $releases -IsAncestor ${function:Test-Ancestor}
$b = @{ Version = $version; OutDir = $OutDir; SmokeTest = $true }
if ($prev) { $b.PreviousTag = $prev.Tag }
& (Join-Path $PSScriptRoot 'Build-Release.ps1') @b
$zip = @(Get-ChildItem -LiteralPath $OutDir -Filter 'wintelefluxana-*.zip')[0]
if ($zip.BaseName -ne "wintelefluxana-$version") { throw "Built $($zip.Name), expected wintelefluxana-$version.zip." }
$names = @("$($zip.Name)", "$($zip.Name).sha256", 'wintelefluxana.zip', 'wintelefluxana.zip.sha256', "wintelefluxana-$version.sbom.cdx.json", 'get.ps1')
$local = @{}; foreach ($n in $names) { $local[$n] = (Get-FileHash -LiteralPath (Join-Path $OutDir $n) -Algorithm SHA256).Hash.ToLower() }
$zipHash = $local[$zip.Name]

# ------------------------------------------------------------------ 4. provenance: same bytes as the CI package job built and tested
if (-not $SkipCiArtifactCheck) {
    $dl = Join-Path ([IO.Path]::GetTempPath()) "wtf-ci-$CiRunId"
    if (Test-Path $dl) { Remove-Item $dl -Recurse -Force }
    Invoke-Gh @('run', 'download', "$CiRunId", '--repo', $Repository, '--name', 'release-checksum', '--dir', $dl) | Out-Null
    $ci = @(Get-ChildItem -LiteralPath $dl -Filter "wintelefluxana-$version.zip.sha256")
    if (-not $ci.Count) { throw "The CI run's release-checksum artifact has no wintelefluxana-$version.zip.sha256 (version mismatch)." }
    $ciHash = (Get-Content -LiteralPath $ci[0].FullName -Raw).Split(' ')[0].Trim().ToLower()
    if ($ciHash -ne $zipHash) { throw "Rebuilt ZIP ($zipHash) differs from the one CI tested ($ciHash); not publishing." }
    Write-Host "Rebuilt ZIP matches the CI-tested package: $zipHash"
}

# ------------------------------------------------------------------ 5. what GitHub has for this tag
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
            # Download through the API (works for drafts too) and hash: the bytes are what matter.
            $p = Join-Path $d $a.name
            # (.NET Framework drops the Authorization header on the redirect to the storage host.)
            $ProgressPreference = 'SilentlyContinue'
            Invoke-WebRequest -UseBasicParsing -Uri "https://api.github.com/repos/$Repository/releases/assets/$($a.id)" -OutFile $p `
                -Headers @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/octet-stream'; 'User-Agent' = 'wintelefluxana-release' }
            $state.Assets[$a.name] = (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLower()
        }
        Remove-Item $d -Recurse -Force
    }
    $state
}
$remote = Get-RemoteState
$decision = Get-ReleaseAction -Local $local -Remote $remote -Sha $sha
$latest = Test-ShouldBeLatest -Sha $sha -Releases @($releases | Where-Object { $_.Tag -ne $tag }) -IsAncestor ${function:Test-Ancestor}
Write-Host "Release ${tag}: $($decision.Action) ($($decision.Reason)); latest=$latest"
Write-Output2 version $version; Write-Output2 tag $tag; Write-Output2 latest "$latest".ToLower(); Write-Output2 action $decision.Action
if ($decision.Action -eq 'conflict') { throw "Refusing to touch ${tag}: $($decision.Reason). Investigate before deleting anything." }
if ($DryRun) { Write-Host "Dry run: would upload $($decision.Upload -join ', ')"; return }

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
