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
        [string]$WorkflowPath = '.github/workflows/ci.yml',
        [string[]]$RequiredJobs = @()
    )
    $p = New-Object System.Collections.Generic.List[string]
    if ("$($Run.repository.full_name)" -ne $Repository) { $p.Add("run belongs to '$($Run.repository.full_name)', not $Repository") }
    if ("$($Run.head_repository.full_name)" -ne $Repository) { $p.Add("run tested code from '$($Run.head_repository.full_name)' (a fork?), not $Repository") }
    if ("$($Run.event)" -ne 'pull_request') { $p.Add("run was triggered by '$($Run.event)', not a pull request") }
    if ("$($Run.conclusion)" -ne 'success') { $p.Add("run concluded '$($Run.conclusion)', not success") }
    if ("$($Run.path)" -notlike "$WorkflowPath*") { $p.Add("run is from workflow '$($Run.path)', not $WorkflowPath") }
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
    if ("$($Run.path)" -notlike "$WorkflowPath*") { $p.Add("run is from workflow '$($Run.path)', not $WorkflowPath") }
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

Export-ModuleMember -Function ConvertTo-ReleaseVersion, Test-VersionBump, Test-PullRequestRunTrust, Test-ReleaseTrigger, Select-PreviousRelease, Test-ShouldBeLatest, Get-ReleaseAction, Invoke-Gh
