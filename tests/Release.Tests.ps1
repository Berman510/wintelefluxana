# Release decisions: ordering, retries and partial publication (tools/Release.psm1). Synthetic data.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\tools\Release.psm1') -Force
    # History on master: a <- b <- c <- d (d newest). IsAncestor(x, y): x is an ancestor of y (or equal).
    $script:order = @{ a = 1; b = 2; c = 3; d = 4 }
    $script:anc = { param($x, $y) $script:order[$x] -le $script:order[$y] }
    $script:assets = @{ 'wintelefluxana-1.0.5.zip' = 'aa'; 'wintelefluxana.zip' = 'aa'; 'wintelefluxana.zip.sha256' = 'bb' }
    function New-Run {
        param([hashtable]$Override = @{})
        $r = [ordered]@{ repository = @{ full_name = 'o/r' }; head_repository = @{ full_name = 'o/r' }; event = 'push'; head_branch = 'master'
            conclusion = 'success'; head_sha = 'c'; path = '.github/workflows/ci.yml'; run_number = 5 }
        foreach ($k in $Override.Keys) { $r[$k] = $Override[$k] }
        [pscustomobject]$r
    }
}

Describe 'Release trigger trust' {
    It 'accepts a successful master push of this repository at the expected commit' {
        Test-ReleaseTrigger -Run (New-Run) -Jobs @(@{ name = 'unit'; conclusion = 'success' }) -Repository o/r -Branch master -Sha c -RequiredJobs unit | Should -BeNullOrEmpty
    }
    It 'rejects <case>' -ForEach @(
        @{ case = 'a fork'; o = @{ head_repository = @{ full_name = 'evil/r' } }; m = 'a fork' }
        @{ case = 'a pull request'; o = @{ event = 'pull_request' }; m = 'not a push' }
        @{ case = 'another branch'; o = @{ head_branch = 'feature' }; m = 'branch' }
        @{ case = 'a failed run'; o = @{ conclusion = 'failure' }; m = 'concluded' }
        @{ case = 'another commit'; o = @{ head_sha = 'b' }; m = 'tested b' }
        @{ case = 'another workflow'; o = @{ path = '.github/workflows/other.yml' }; m = 'workflow' }
    ) {
        $p = @(Test-ReleaseTrigger -Run (New-Run $o) -Repository o/r -Branch master -Sha c)
        $p.Count | Should -Be 1
        $p[0] | Should -BeOfType [string]
        $p[0] | Should -Match $m
    }
    It 'rejects a run where a required job was skipped or missing' {
        $p = Test-ReleaseTrigger -Run (New-Run) -Jobs @(@{ name = 'unit'; conclusion = 'skipped' }) -Repository o/r -Branch master -Sha c -RequiredJobs unit, lifecycle
        $p | Should -HaveCount 2
        ($p -join ' ') | Should -Match "'unit' concluded 'skipped'"
        ($p -join ' ') | Should -Match "'lifecycle' did not run"
    }
}

Describe 'Fast path: releasing a merge from its pull request''s CI run' {
    BeforeAll {
        $script:tree = 'a' * 40
        function New-PrRun([hashtable]$Override = @{}) { $o = @{ event = 'pull_request'; head_branch = 'feature'; head_sha = 'p' }; foreach ($k in $Override.Keys) { $o[$k] = $Override[$k] }; New-Run $o }
        $script:ok = @(@{ name = 'unit'; conclusion = 'success' })
    }
    It 'accepts a successful pull request run of this repository that tested exactly the merged tree' {
        Test-PullRequestRunTrust -Run (New-PrRun) -Jobs $ok -Repository o/r -TestedTree "$tree`r`n" -Tree $tree -RequiredJobs unit | Should -BeNullOrEmpty
    }
    It 'rejects <case>' -ForEach @(
        @{ case = 'a fork''s pull request'; o = @{ head_repository = @{ full_name = 'evil/r' } }; tested = ('a' * 40); m = 'a fork' }
        @{ case = 'a push run (that is the normal path)'; o = @{ event = 'push' }; tested = ('a' * 40); m = 'not a pull request' }
        @{ case = 'a failed run'; o = @{ conclusion = 'failure' }; tested = ('a' * 40); m = 'concluded' }
        @{ case = 'another workflow'; o = @{ path = '.github/workflows/other.yml' }; tested = ('a' * 40); m = 'workflow' }
        @{ case = 'a run that tested other files (master moved before the merge)'; o = @{}; tested = ('b' * 40); m = 'tested tree' }
        @{ case = 'a run from before the tree was recorded'; o = @{}; tested = ''; m = 'tested tree' }
    ) {
        $p = @(Test-PullRequestRunTrust -Run (New-PrRun $o) -Jobs $ok -Repository o/r -TestedTree $tested -Tree $tree -RequiredJobs unit)
        $p.Count | Should -Be 1
        $p[0] | Should -Match $m
    }
    It 'rejects a run where a required job was skipped or missing, and a malformed tree id' {
        $p = @(Test-PullRequestRunTrust -Run (New-PrRun) -Jobs @(@{ name = 'unit'; conclusion = 'skipped' }) -Repository o/r -TestedTree $tree -Tree $tree -RequiredJobs unit, lifecycle)
        $p | Should -HaveCount 2
        @(Test-PullRequestRunTrust -Run (New-PrRun) -Jobs $ok -Repository o/r -TestedTree 'x' -Tree 'not-a-tree' -RequiredJobs unit)[0] | Should -Match 'not a tree id'
    }
    It 'rejects a run of another head commit than the merged pull request''s (a stale run)' {
        @(Test-PullRequestRunTrust -Run (New-PrRun @{ head_sha = 'old' }) -Jobs $ok -Repository o/r -TestedTree $tree -Tree $tree -HeadSha p -RequiredJobs unit)[0] | Should -Match 'head'
        Test-PullRequestRunTrust -Run (New-PrRun) -Jobs $ok -Repository o/r -TestedTree $tree -Tree $tree -HeadSha p -RequiredJobs unit | Should -BeNullOrEmpty
    }
    It 'matches the workflow file exactly (not a file whose name starts the same)' {
        @(Test-PullRequestRunTrust -Run (New-PrRun @{ path = '.github/workflows/ci.yml.copy' }) -Jobs $ok -Repository o/r -TestedTree $tree -Tree $tree -RequiredJobs unit)[0] | Should -Match 'workflow'
        @(Test-ReleaseTrigger -Run (New-Run @{ path = '.github/workflows/ci.yml2' }) -Repository o/r -Branch master -Sha c)[0] | Should -Match 'workflow'
        Test-PullRequestRunTrust -Run (New-PrRun @{ path = '.github/workflows/ci.yml@refs/pull/10/merge' }) -Jobs $ok -Repository o/r -TestedTree $tree -Tree $tree -RequiredJobs unit | Should -BeNullOrEmpty
    }
}

Describe 'Required release jobs (one policy, kept in step with the CI workflow)' {
    It 'lists exactly the jobs of ci.yml, by display name' {
        $lines = [IO.File]::ReadAllLines((Join-Path $PSScriptRoot '..\.github\workflows\ci.yml'))
        # Each job's first 4-space "name:" between its id line and the next job id line. A matrix job counts once per entry.
        $names = New-Object System.Collections.Generic.List[string]; $inJobs = $false; $want = $false; $matrix = $null
        foreach ($l in $lines) {
            if ($l -match '^jobs:\s*$') { $inJobs = $true; continue }
            if (-not $inJobs) { continue }
            if ($l -match '^\S') { break }
            if ($l -match '^  [a-z][a-z0-9_-]*:\s*$') { $want = $true; $matrix = $null; continue }
            if ($want -and $l -match '^    name:\s*(.+?)\s*$') {
                $name = $Matches[1].Trim("'", '"'); $want = $false
                if ($name.Contains('${{ matrix.name }}')) { $matrix = $name } else { $names.Add($name) }
            } elseif ($matrix -and $l -match '^          - \{ name: ([^,}]+),') { $names.Add($matrix.Replace('${{ matrix.name }}', $Matches[1].Trim())) }
        }
        @($names).Count | Should -BeGreaterThan 5
        @($names | Where-Object { $_ -match '\$\{\{' }) | Should -HaveCount 0
        @($names | Sort-Object) | Should -Be @(Get-ReleaseRequiredJob | Sort-Object)
    }
    It 'includes both lifecycle jobs: the scripts'' and the Windows Installer package''s' {
        Get-ReleaseRequiredJob | Should -Contain 'Install lifecycle (install, rollback, upgrade, uninstall)'
        Get-ReleaseRequiredJob | Should -Contain 'MSI lifecycle (install, upgrade, take-over, uninstall)'
    }
    It 'is what the publisher uses unless told otherwise' {
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\tools\Publish-Release.ps1'))
        $src | Should -Match '\$RequiredJobs = Get-ReleaseRequiredJob'
        $src | Should -Not -Match "RequiredJobs = @\('"
    }
}

Describe 'Release checksum check (rebuild against the CI-tested ZIP)' {
    BeforeAll { $script:h = 'ab' * 32 }
    It '<case>' -ForEach @(
        @{ case = 'accepts the same hash'; file = "$('ab' * 32)  wintelefluxana-1.2.3.zip`n"; zip = ('AB' * 32); m = $null }
        @{ case = 'rejects another hash'; file = "$('cd' * 32)  wintelefluxana-1.2.3.zip`n"; zip = ('ab' * 32); m = 'differs' }
        @{ case = 'rejects a malformed file'; file = "nonsense`n"; zip = ('ab' * 32); m = 'malformed' }
    ) {
        $d = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText((Join-Path $d 'wintelefluxana-1.2.3.zip.sha256'), $file)
        $p = @(Test-ReleaseChecksum -ArtifactDir $d -Version 1.2.3 -ZipHash $zip)
        if ($m) { $p[0] | Should -Match $m } else { $p | Should -BeNullOrEmpty }
    }
    It 'rejects an artifact without this version''s checksum' {
        $d = Join-Path $TestDrive 'other'; [void][IO.Directory]::CreateDirectory($d)
        [IO.File]::WriteAllText((Join-Path $d 'wintelefluxana-1.2.2.zip.sha256'), "$h  wintelefluxana-1.2.2.zip`n")
        @(Test-ReleaseChecksum -ArtifactDir $d -Version 1.2.3 -ZipHash $h)[0] | Should -Match 'no wintelefluxana-1\.2\.3'
    }
}

Describe 'Release ordering (latest is decided by ancestry, not completion order)' {
    It 'marks the first release latest' { Test-ShouldBeLatest -Sha c -Releases @() -IsAncestor $anc | Should -BeTrue }
    It 'marks a newer commit latest after an older one' {
        Test-ShouldBeLatest -Sha d -Releases @([pscustomobject]@{ Tag = 'v1.0.3'; Sha = 'c'; IsDraft = $false }) -IsAncestor $anc | Should -BeTrue
    }
    It 'does not mark an older commit latest when its CI finishes after a newer one' {
        $rel = @([pscustomobject]@{ Tag = 'v1.0.4'; Sha = 'd'; IsDraft = $false })
        Test-ShouldBeLatest -Sha c -Releases $rel -IsAncestor $anc | Should -BeFalse
    }
    It 'ignores drafts (an unfinished newer release does not block latest)' {
        $rel = @([pscustomobject]@{ Tag = 'v1.0.4'; Sha = 'd'; IsDraft = $true })
        Test-ShouldBeLatest -Sha c -Releases $rel -IsAncestor $anc | Should -BeTrue
    }
    It 'picks the newest released ancestor as "previous", even with several the same UTC day' {
        $rel = @(
            [pscustomobject]@{ Tag = 'v1.0.2'; Sha = 'a'; IsDraft = $false }
            [pscustomobject]@{ Tag = 'v1.0.10'; Sha = 'b'; IsDraft = $false }   # .10 > .2 numerically
            [pscustomobject]@{ Tag = 'v1.0.12'; Sha = 'd'; IsDraft = $false }   # newer commit: not an ancestor of c
        )
        (Select-PreviousRelease -Sha c -Releases $rel -IsAncestor $anc).Tag | Should -Be 'v1.0.10'
    }
    It 'orders versions numerically across days' {
        (ConvertTo-ReleaseVersion 'v1.10.0') | Should -BeGreaterThan (ConvertTo-ReleaseVersion 'v1.9.99')
        (ConvertTo-ReleaseVersion '2.0.0') | Should -BeGreaterThan (ConvertTo-ReleaseVersion 'v1.99.0')
        foreach ($x in 'v2026.12.08.5', '1.2', '1.2.3-beta', '01.2.3', 'v1.2.3.4', '') { ConvertTo-ReleaseVersion $x | Should -BeNullOrEmpty -Because $x }
    }
}

Describe 'Release publication is idempotent and recoverable' {
    It 'creates a release when none exists' {
        $r = Get-ReleaseAction -Local $assets -Remote $null -Sha c
        $r.Action | Should -Be 'create'; $r.Upload | Should -HaveCount 3
    }
    It 'resumes a draft left by an interrupted attempt, uploading only missing or broken assets' {
        $r = Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $true; Sha = 'c'; Assets = @{ 'wintelefluxana.zip' = 'aa'; 'wintelefluxana.zip.sha256' = 'truncated' } } -Sha c
        $r.Action | Should -Be 'resume'
        $r.Upload | Should -Be @('wintelefluxana-1.0.5.zip', 'wintelefluxana.zip.sha256')
    }
    It 'does nothing for a retried workflow when the release is complete' {
        (Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $assets.Clone() } -Sha c).Action | Should -Be 'complete'
    }
    It 'adds missing assets to a published release without replacing existing ones' {
        $part = @{ 'wintelefluxana-1.0.5.zip' = 'aa' }
        $r = Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $part } -Sha c
        $r.Action | Should -Be 'repair'; $r.Upload | Should -Not -Contain 'wintelefluxana-1.0.5.zip'
    }
    It 'refuses to overwrite a published release with different bytes' {
        $diff = $assets.Clone(); $diff['wintelefluxana.zip'] = 'ff'
        (Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $diff } -Sha c).Action | Should -Be 'conflict'
    }
    It 'refuses when the tag already points at another commit' {
        (Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'b'; Assets = @{} } -Sha c).Action | Should -Be 'conflict'
    }
    It 'refuses when a published release has unexpected extra assets' {
        $extra = $assets.Clone(); $extra['payload.exe'] = '00'
        (Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $extra } -Sha c).Action | Should -Be 'conflict'
    }
}

Describe 'The signed package of a release (from 1.14.0 on)' {
    BeforeAll {
        $script:msi = 'wintelefluxana-1.14.0.msi'
        function Get-Sha([string]$Text) { $h = [Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-', '').ToLower() } finally { $h.Dispose() } }
        $script:a = 'a' * 64; $script:b = 'b' * 64
        $script:listed = @{ $msi = $a; "$msi.sha256" = (Get-Sha "$a  $msi`n") }
        function New-MsiRun([hashtable]$Set = @{}) {
            $r = [ordered]@{ id = 7; repository = @{ full_name = 'o/r' }; head_repository = @{ full_name = 'o/r' }; event = 'push'; head_branch = 'master'; path = '.github/workflows/release.yml' }
            foreach ($k in $Set.Keys) { $r[$k] = $Set[$k] }
            [pscustomobject]$r
        }
        function New-Artifact([hashtable]$Set = @{}) {
            $r = [ordered]@{ id = 70; name = 'verified-msi-1.14.0-c'; expired = $false; workflow_run = @{ id = 7 } }
            foreach ($k in $Set.Keys) { $r[$k] = $Set[$k] }
            [pscustomobject]$r
        }
    }
    It 'is part of <v>: <has>' -ForEach @(@{ v = '1.13.1'; has = $false }, @{ v = '1.13.99'; has = $false }, @{ v = '1.14.0'; has = $true }, @{ v = '1.14.1'; has = $true }, @{ v = '2.0.0'; has = $true }, @{ v = '0.0.99'; has = $false }) {
        Test-ReleaseHasMsi $v | Should -Be $has
    }
    It 'the signed app and collector are part of <v>: <has>' -ForEach @(@{ v = '1.15.0'; has = $false }, @{ v = '1.99.99'; has = $false }, @{ v = '2.0.0'; has = $true }, @{ v = '2.1.0'; has = $true }, @{ v = '10.0.0'; has = $true }, @{ v = '0.0.99'; has = $false }) {
        Test-ReleaseHasProgram $v | Should -Be $has
    }
    It 'adds two files to the release, and to nothing before 1.14.0' {
        $old = @(Get-ReleaseAssetName 1.13.2); $old | Should -HaveCount 9; $old -join ' ' | Should -Not -Match '\.msi'
        @(Get-ReleaseAssetName 1.14.0 | Where-Object { $_ -notin @(Get-ReleaseAssetName 1.14.0 -WithoutMsi) }) | Should -Be @($msi, "$msi.sha256")
    }
    It 'the Linux package is part of <v>: <has>' -ForEach @(@{ v = '2.1.1'; has = $false }, @{ v = '2.1.2'; has = $false }, @{ v = '2.1.3'; has = $true }, @{ v = '2.2.0'; has = $true }, @{ v = '10.0.0'; has = $true }, @{ v = '0.0.99'; has = $false }) {
        Test-ReleaseHasLinux $v | Should -Be $has
        $linux = 'wintelefluxana-linux-x64.tar.gz', 'wintelefluxana-linux-x64.tar.gz.sha256', 'wintelefluxana-linux-x64.sbom.cdx.json'
        @(Get-ReleaseAssetName $v | Where-Object { $_ -in $linux }) | Should -Be @(if ($has) { $linux })
        @(Get-ReleaseAssetName $v -WithoutMsi | Where-Object { $_ -in $linux }) | Should -BeNullOrEmpty -Because 'Build-Release.ps1 does not build them'
    }
    It 'the names are those the build writes and a Linux PC looks for' {
        $repo = Split-Path -Parent $PSScriptRoot; $name, $sum, $sbom = Get-ReleaseLinuxName 2.1.3
        $build = [IO.File]::ReadAllText("$repo\tools\build_linux.py")
        $build | Should -Match "(?m)^PACKAGE = ""$([regex]::Escape($name))""\r?$"; $build | Should -Match "(?m)^SBOM = ""$([regex]::Escape($sbom))""\r?$"
        $sum | Should -BeExactly "$name.sha256"
        foreach ($f in 'linux\root\update', 'linux\ltfa\updates.py', 'docs\linux.md') { [IO.File]::ReadAllText("$repo\$f") | Should -Match ([regex]::Escape($name)) -Because $f }
    }
    It 'a merge changed VERSION or it did not: <Before>' -ForEach @(@{ Before = "1.13.1`n"; is = $true }, @{ Before = "1.14.0`r`n"; is = $false }, @{ Before = ''; is = $true }) { Test-VersionChanged -Version 1.14.0 -Before $Before | Should -Be $is }
    It 'comes from <source> for <case>' -ForEach @(
        @{ case = 'a version before 1.14.0'; v = '1.13.2'; r = $null; h = ''; source = 'none' }
        @{ case = 'a first attempt'; v = '1.14.0'; r = $null; h = ''; source = 'sign' }
        @{ case = 'a retry after a failed publish'; v = '1.14.0'; r = $null; h = 'a'; source = 'artifact' }
        @{ case = 'a draft without the package'; v = '1.14.0'; r = @{ IsDraft = $true }; h = ''; source = 'sign' }
        @{ case = 'a draft with it, its artifact gone'; v = '1.14.0'; r = @{ IsDraft = $true; Listed = $true }; h = ''; source = 'release' }
        @{ case = 'a draft with it and the artifact'; v = '1.14.0'; r = @{ IsDraft = $true; Listed = $true }; h = 'a'; source = 'artifact' }
        @{ case = 'a draft with a half-uploaded package'; v = '1.14.0'; r = @{ IsDraft = $true; Listed = $true; Msi = 'c' }; h = ''; source = 'sign' }
        @{ case = 'a published release'; v = '1.14.0'; r = @{ Listed = $true }; h = ''; source = 'release' }
        @{ case = 'a published release and another artifact'; v = '1.14.0'; r = @{ Listed = $true }; h = 'b'; source = 'release' }
        @{ case = 'a published release that lost the package, the artifact there'; v = '1.14.0'; r = @{ Listed = $true; Msi = '' }; h = 'a'; source = 'artifact' }
        @{ case = 'a published release that lost the package, another artifact'; v = '1.14.0'; r = @{ Listed = $true; Msi = '' }; h = 'b'; source = 'stop' }
        @{ case = 'a published release that lost the package, no artifact'; v = '1.14.0'; r = @{ Listed = $true; Msi = '' }; h = ''; source = 'stop' }
        @{ case = 'a published release that never had one'; v = '1.14.0'; r = @{ }; h = ''; source = 'stop' }
    ) {
        $remote = $null
        if ($null -ne $r) {
            $remote = @{ IsDraft = [bool]$r.IsDraft; Sha = 'c'; Assets = @{ 'wintelefluxana.zip' = 'z' } }
            if ($r.Listed) { foreach ($k in $listed.Keys) { $remote.Assets[$k] = $listed[$k] } }
            if ($r.ContainsKey('Msi')) { if ($r.Msi) { $remote.Assets[$msi] = $r.Msi * 64 } else { $remote.Assets.Remove($msi) } }
        }
        $hash = if ($h) { $h * 64 } else { '' }
        (Get-ReleaseMsiPlan -Version $v -Remote $remote -ArtifactSha256 $hash).Source | Should -Be $source
    }
    It 'takes the newest artifact the Release workflow of this repository left' {
        $s = Select-ReleaseMsiArtifact -Name verified-msi-1.14.0-c -Repository o/r -Branch master -Artifacts @((New-Artifact), (New-Artifact @{ id = 100 }), (New-Artifact @{ id = 200; name = 'other' })) -Runs (New-MsiRun)
        $s.id | Should -Be 100
    }
    It 'does not take one from <case>' -ForEach @(
        @{ case = 'a pull request'; Run = @{ event = 'pull_request' } }
        @{ case = 'a fork'; Run = @{ head_repository = @{ full_name = 'evil/r' } } }
        @{ case = 'another branch'; Run = @{ head_branch = 'feature' } }
        @{ case = 'another workflow'; Run = @{ path = '.github/workflows/signing-pilot.yml' } }
        @{ case = 'a workflow file with a similar name'; Run = @{ path = '.github/workflows/release.yml.yml' } }
        @{ case = 'a run that is not known'; Run = @{ id = 8 } }
        @{ case = 'the past (expired)'; Artifact = @{ expired = $true } }
        @{ case = 'another commit'; Artifact = @{ name = 'verified-msi-1.14.0-d' } }
    ) {
        if (-not $Run) { $Run = @{} }; if (-not $Artifact) { $Artifact = @{} }
        Select-ReleaseMsiArtifact -Name verified-msi-1.14.0-c -Repository o/r -Branch master -Artifacts (New-Artifact $Artifact) -Runs (New-MsiRun $Run) | Should -BeNullOrEmpty
    }
}

Describe 'Publish-Release.ps1, its two phases (a stand-in repository, build and GitHub)' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
        $script:Utf8 = New-Object Text.UTF8Encoding $false
        $script:Tools = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools'
        $script:Folders = New-Object System.Collections.Generic.List[string]
        function Invoke-GitIn([string]$Dir) { $ErrorActionPreference = 'Continue'; $o = & git -C $Dir -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.autocrlf=false @args 2>&1; if ($LASTEXITCODE) { throw "git $args failed: $o" }; "$o" }
        function New-StandInRepository([string]$Version, [string]$Before = '1.13.1') {
            # The scripts under test with two stand-ins: a build that writes one line per file, and a payload of one script.
            $r = New-TestDirectory 'publish'; $script:Folders.Add($r)
            foreach ($d in 'tools', 'src\scripts') { [void][IO.Directory]::CreateDirectory("$r\$d") }
            foreach ($f in 'Publish-Release.ps1', 'Release.psm1', 'SignedMsi.psm1', 'Msi.psm1', 'CollectorPackage.psm1') { Copy-Item (Join-Path $script:Tools $f) "$r\tools" }
            Copy-Item (Join-Path $script:Tools '..\src\scripts\*.psm1') "$r\src\scripts"
            [IO.File]::WriteAllText("$r\tools\Build-Release.ps1", @'
param($Version, $OutDir, [switch]$SmokeTest, $PreviousTag, [switch]$TestBuild)
Import-Module (Join-Path $PSScriptRoot 'Release.psm1') -Force
if ([bool]$TestBuild -ne (Test-ReleaseHasProgram $Version)) { throw 'only a build without the programs it should have is a test build' }
$null = New-Item -ItemType Directory -Force -Path "$OutDir\wintelefluxana-$Version"
foreach ($n in @(Get-ReleaseAssetName $Version -WithoutMsi) + "wintelefluxana-$Version.notes.md") { [IO.File]::WriteAllText("$((Resolve-Path $OutDir).ProviderPath)\$n", "$n`n") }
'@, $script:Utf8)
            [IO.File]::WriteAllText("$r\tools\New-MsiSigningInput.ps1", @'
param($ReleaseStage, $HandoffDir, $AppPackage, $CollectorPackage)
[IO.File]::AppendAllText("$PSScriptRoot\..\signing-input.txt", "app=$AppPackage collector=$CollectorPackage`n")
$s = "$HandoffDir-stage"; [void][IO.Directory]::CreateDirectory($s); [IO.File]::WriteAllText("$s\a.ps1", "1`n")
@{ 'payload-sha256' = New-Handoff -Source $s -Destination "$HandoffDir\payload"; 'scripts-sha256' = New-Handoff -Source $s -Destination "$HandoffDir\scripts" }
'@, $script:Utf8)
            [IO.File]::WriteAllText("$r\tools\Build-Programs.ps1", 'param($Version, $OutDir) @{ AppPackage = "app-$Version"; CollectorPackage = "collector-$Version" }', $script:Utf8)
            [IO.File]::WriteAllText("$r\tools\build_linux.py", "stand-in: see python in drive.ps1`n", $script:Utf8)
            $null = Invoke-GitIn $r init -q -b master
            foreach ($v in $Before, $Version) { [IO.File]::WriteAllText("$r\src\VERSION", "$v`n", $script:Utf8); $null = Invoke-GitIn $r add -A; $null = Invoke-GitIn $r commit -q --allow-empty -m $v }
            $r
        }
        function Invoke-Publish([string]$Repo, [string]$Arguments, [string]$ArtifactZip) {
            <#
            In a process of its own, with a gh that knows one good CI run and no release, and notes every call.
            -ArtifactZip: the signed package an earlier release run kept, served the way GitHub's API does.
            Its python is a stand-in for tools/build_linux.py. `$env:CI_LINUX is the hash CI has for the Linux package ('' = no artifact).
            #>
            [IO.File]::WriteAllText("$Repo\drive.ps1", @"
`$ErrorActionPreference = 'Stop'
`$env:TEMP = `$env:TMP = (New-Item -ItemType Directory -Force -Path '$Repo\temp').FullName      # what the script downloads stays in here
`$global:Sha = (& git -C '$Repo' rev-parse HEAD).Trim(); `$global:Created = `$false
function global:gh {
    `$global:LASTEXITCODE = 0; `$line = "`$args"
    [IO.File]::AppendAllText('$Repo\gh.txt', "`$line``n")
    if (`$line -match 'actions/runs/5/jobs') { '{"jobs":[{"name":"unit","conclusion":"success"}]}' }
    elseif (`$line -match 'actions/runs/5') { '{"id":5,"run_number":5,"event":"push","head_branch":"master","conclusion":"success","head_sha":"' + `$global:Sha + '","path":".github/workflows/ci.yml","repository":{"full_name":"o/r"},"head_repository":{"full_name":"o/r"}}' }
    elseif (`$line -match 'actions/runs/6') { '{"id":6,"event":"push","head_branch":"master","path":".github/workflows/release.yml","repository":{"full_name":"o/r"},"head_repository":{"full_name":"o/r"}}' }
    elseif (`$line -match 'actions/artifacts\?name=([^&]+)') { if ('$ArtifactZip') { '{"artifacts":[{"id":7,"expired":false,"workflow_run":{"id":6},"name":"' + `$Matches[1] + '"}]}' } else { '{"artifacts":[]}' } }
    elseif (`$line -match '/releases\?') { '[]' }
    elseif (`$line -match '^run download 5 .*--name (\S+) --dir (.+)`$') {
        `$name, `$dir = `$Matches[1], `$Matches[2]
        if (`$name -eq 'linux-package' -and -not `$env:CI_LINUX) { `$global:LASTEXITCODE = 1; return 'no artifact matches any of the names' }
        `$null = New-Item -ItemType Directory -Force -Path `$dir
        if (`$name -eq 'linux-package') { [IO.File]::WriteAllText("`$dir\wintelefluxana-linux-x64.tar.gz.sha256", "`$env:CI_LINUX  wintelefluxana-linux-x64.tar.gz`n") }
        else { foreach (`$f in Get-ChildItem '$Repo\dist\*.zip') { [IO.File]::WriteAllText("`$dir\`$(`$f.Name).sha256", (Get-FileHash `$f.FullName).Hash.ToLower() + "  `$(`$f.Name)`n") } }
    }
    elseif (`$line -match 'git/ref/tags') { `$global:LASTEXITCODE = 1; 'HTTP 404' }
    elseif (`$line -match '^release create') { `$global:LASTEXITCODE = 1; 'stand-in: stopped at the upload' }
    else { `$global:LASTEXITCODE = 1; "unexpected: `$line" }
}
function global:Invoke-WebRequest {
    param([switch]`$UseBasicParsing, `$Uri, `$OutFile, `$Headers)
    if (`$Uri -notmatch 'actions/artifacts/7/zip`$') { throw "unexpected: `$Uri" }
    if (`$Headers.Accept -notmatch '^application/(vnd\.github\+)?json`$') { throw "415 Unsupported 'Accept' header: '`$(`$Headers.Accept)'. Must accept 'application/json'." }
    Copy-Item -LiteralPath '$ArtifactZip' -Destination `$OutFile
}
function global:python {
    `$global:LASTEXITCODE = 0
    if ("`$args" -notmatch '^-I -B \S.*build_linux\.py --out (.+)`$') { throw "unexpected: python `$args" }
    `$to = `$Matches[1]; `$null = New-Item -ItemType Directory -Force -Path `$to; `$p = "`$to\wintelefluxana-linux-x64.tar.gz"
    if (`$env:LINUX_FAILS) { `$global:LASTEXITCODE = 1; return }
    [IO.File]::WriteAllText(`$p, 'linux'); `$h = (Get-FileHash `$p).Hash.ToLower()
    [IO.File]::WriteAllText("`$p.sha256", "`$h  wintelefluxana-linux-x64.tar.gz`n")
    `$version = [IO.File]::ReadAllText('$Repo\src\VERSION').Trim()
    [IO.File]::WriteAllText("`$to\wintelefluxana-linux-x64.sbom.cdx.json", '{"metadata":{"component":{"version":"' + `$version + '","hashes":[{"alg":"SHA-256","content":"' + `$h + '"}],"externalReferences":[{"type":"vcs","url":"https://github.com/o/r/tree/' + `$global:Sha + '"}]}}}')
}
Set-Location '$Repo'
& '$Repo\tools\Publish-Release.ps1' -Repository o/r -RequiredJobs unit $Arguments
"@, $script:Utf8)
            $saved = $env:GITHUB_OUTPUT, $env:GH_TOKEN; $env:GITHUB_OUTPUT = "$Repo\out.txt"; $env:GH_TOKEN = 'none'
            $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
            try { $o = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$Repo\drive.ps1" 2>&1 | Out-String }
            finally { $ErrorActionPreference = $eap; $env:GITHUB_OUTPUT, $env:GH_TOKEN = $saved }
            $out = @{}; if (Test-Path "$Repo\out.txt") { foreach ($l in [IO.File]::ReadAllLines("$Repo\out.txt")) { $k, $x = $l.TrimStart([char]0xFEFF) -split '=', 2; $out[$k] = $x }; [IO.File]::Delete("$Repo\out.txt") }
            $gh = if (Test-Path "$Repo\gh.txt") { [IO.File]::ReadAllText("$Repo\gh.txt") } else { '' }
            if ($gh) { [IO.File]::Delete("$Repo\gh.txt") }
            [pscustomobject]@{ Text = $o -replace '\s+', ' '; Out = $out; Gh = $gh }
        }
        $script:Prepare = '-PrepareOnly -CiRunId 5 -SkipCiArtifactCheck'
    }
    AfterAll { foreach ($d in $script:Folders) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue } }
    It 'a merge that changes no version ends at once: nothing built, nothing to sign, no approval' {
        $r = New-StandInRepository 1.14.0 -Before 1.14.0
        $x = Invoke-Publish $r $Prepare
        $x.Out.action | Should -Be 'skip' -Because $x.Text
        $x.Out.ContainsKey('msi') | Should -BeFalse
        $x.Gh | Should -BeNullOrEmpty; Test-Path "$r\handoff" | Should -BeFalse
        (Invoke-Publish $r "$Prepare -Requested").Out.msi | Should -Be 'sign'      # started by hand for this commit
    }
    It '1.14.0: prepares everything for signing, publishes nothing, then refuses to publish without the package' {
        $r = New-StandInRepository 1.14.0
        $x = Invoke-Publish $r $Prepare
        $x.Out.action | Should -Be 'create' -Because $x.Text
        $x.Out.msi | Should -Be 'sign'
        foreach ($k in 'payload', 'scripts') { $x.Out["$k-sha256"] | Should -Match '^[0-9a-f]{64}$' }
        $x.Gh | Should -Not -Match '(?m)^release '
        # The release's files come from the signing workflow then: nothing that could be published goes on from here.
        $x.Out.ContainsKey('files-sha256') | Should -BeFalse; "$r\handoff\release" | Should -Not -Exist
        [IO.File]::ReadAllText("$r\signing-input.txt").Trim() | Should -Be 'app= collector='
        Import-Module (Join-Path $script:Tools 'SignedMsi.psm1') -Force
        $files = New-Handoff -Source "$r\dist" -Destination "$r\handoff\release" -File @(@(Get-ReleaseAssetName 1.14.0 -WithoutMsi) + 'wintelefluxana-1.14.0.notes.md')
        $y = Invoke-Publish $r "-PreparedDir handoff\release -PreparedSha256 $files -OutDir dist2"
        $y.Text | Should -Match 'not published without its signed package'; $y.Gh | Should -Not -Match '(?m)^release '
        # With a package that is not signed by the project: refused too.
        [void][IO.Directory]::CreateDirectory("$r\m"); foreach ($n in 'wintelefluxana-1.14.0.msi', 'wintelefluxana-1.14.0.msi.sha256') { [IO.File]::WriteAllText("$r\m\$n", 'not a package') }
        $sha = New-Handoff -Source "$r\m" -Destination "$r\handoff\msi"
        $z = Invoke-Publish $r "-PreparedDir handoff\release -PreparedSha256 $files -OutDir dist3 -MsiDir handoff\msi -MsiSha256 $sha"
        $z.Text | Should -Match 'Not publishing wintelefluxana-1\.14\.0\.msi'; $z.Gh | Should -Not -Match '(?m)^release '
    }
    It '2.0.0: the app and the collector are built and go to be signed; the build without them is only compared with CI''s' {
        $r = New-StandInRepository 2.0.0 -Before 1.15.0
        $x = Invoke-Publish $r $Prepare
        $x.Out.msi | Should -Be 'sign' -Because $x.Text
        [IO.File]::ReadAllText("$r\signing-input.txt").Trim() | Should -Be 'app=app-2.0.0 collector=collector-2.0.0'
        $x.Out.ContainsKey('files-sha256') | Should -BeFalse; "$r\handoff\release" | Should -Not -Exist
        $x.Gh | Should -Not -Match '(?m)^release '
    }
    It 'downloads the package an earlier run kept, with the header GitHub accepts for artifacts, and still checks it' {
        # The backup run after 1.15.0 stopped at this download: GitHub answers 415 to application/octet-stream here.
        Import-Module (Join-Path $script:Tools 'SignedMsi.psm1') -Force
        $r = New-StandInRepository 1.14.0
        [void][IO.Directory]::CreateDirectory("$r\k"); foreach ($n in 'wintelefluxana-1.14.0.msi', 'wintelefluxana-1.14.0.msi.sha256') { [IO.File]::WriteAllText("$r\k\$n", 'not a package') }
        $null = New-Handoff -Source "$r\k" -Destination "$r\kept"
        Compress-Archive -Path "$r\kept\*" -DestinationPath "$r\kept.zip"
        $x = Invoke-Publish $r $Prepare -ArtifactZip "$r\kept.zip"
        $x.Text | Should -Not -Match '415'
        $x.Text | Should -Match 'Signed package: artifact'
        $x.Text | Should -Match "The signed package found for 1\.14\.0 \(artifact\) is not this release's"
        $x.Gh | Should -Not -Match '(?m)^release '
    }
    It '1.13.2: publishes without a package or a signature, as before' {
        $r = New-StandInRepository 1.13.2
        $x = Invoke-Publish $r $Prepare
        $x.Out.msi | Should -Be 'none' -Because $x.Text; $x.Out.ContainsKey('scripts-sha256') | Should -BeFalse
        $y = Invoke-Publish $r "-PreparedDir handoff\release -PreparedSha256 $($x.Out['files-sha256']) -OutDir dist2"
        $y.Gh | Should -Match '(?m)^release create v1\.13\.2 .*--draft'
        $y.Gh | Should -Not -Match '\.msi'
    }
    Context 'the Linux package, from the version after 2.1.2 on' {
        BeforeAll {
            Import-Module (Join-Path $script:Tools 'SignedMsi.psm1') -Force
            $script:LinuxHash = '{0}' -f ([BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::ASCII.GetBytes('linux'))) -replace '-').ToLower()
            $script:Checked = '-PrepareOnly -CiRunId 5'
            function Invoke-PublishStep([string]$Repo, [hashtable]$Out, [string]$More) {
                # What the publish job does, up to the signed package: that one comes after the Linux package is checked.
                $files = New-Handoff -Source "$Repo\dist" -Destination "$Repo\handoff\release" -File @(@(Get-ReleaseAssetName $Out.version -WithoutMsi) + "wintelefluxana-$($Out.version).notes.md")
                Invoke-Publish $Repo "-PreparedDir handoff\release -PreparedSha256 $files -OutDir dist2 $More"
            }
        }
        AfterEach { $env:CI_LINUX = $env:LINUX_FAILS = $null }
        It 'is built from the commit, compared with the one CI built and handed over, while the rest waits to be signed' {
            $r = New-StandInRepository 2.1.3 -Before 2.1.2; $env:CI_LINUX = $LinuxHash
            $x = Invoke-Publish $r $Checked
            $x.Out.msi | Should -Be 'sign' -Because $x.Text
            $x.Out.ContainsKey('files-sha256') | Should -BeFalse -Because 'the files with the signed programs are not made yet'
            Get-HandoffProblem -Path "$r\handoff\linux" -ListSha256 $x.Out['linux-sha256'] | Should -BeNullOrEmpty
            @(Get-ChildItem "$r\handoff\linux\files" | ForEach-Object Name | Sort-Object) | Should -Be @(Get-ReleaseLinuxName 2.1.3 | Sort-Object)
            $x.Gh | Should -Match '(?m)^run download 5 .*--name linux-package '; $x.Gh | Should -Not -Match '(?m)^release '
        }
        It 'stops the release when <Name>' -ForEach @(
            @{ Name = 'CI built another one'; Ci = 'a' * 64; Said = 'differs from the one CI built' }
            @{ Name = 'CI built none'; Ci = ''; Said = 'no artifact matches' }
            @{ Name = 'it cannot be built'; Ci = 'a' * 64; Fails = '1'; Said = 'The Linux package was not built' }
        ) {
            $r = New-StandInRepository 2.1.3 -Before 2.1.2; $env:CI_LINUX = $Ci; $env:LINUX_FAILS = $Fails
            $x = Invoke-Publish $r $Checked
            $x.Text | Should -Match $Said; $x.Out.ContainsKey('action') | Should -BeFalse; $x.Out.ContainsKey('linux-sha256') | Should -BeFalse
            $x.Gh | Should -Not -Match '(?m)^release '
        }
        It 'is not published without it, with a changed one, or with one of another commit' {
            $r = New-StandInRepository 2.1.3 -Before 2.1.2; $env:CI_LINUX = $LinuxHash
            $x = Invoke-Publish $r $Checked; $sha = $x.Out['linux-sha256']
            $y = Invoke-PublishStep $r $x.Out ''
            $y.Text | Should -Match 'not published without its Linux package'; $y.Gh | Should -Not -Match '(?m)^release '
            Remove-Item "$r\handoff\release" -Recurse
            $y = Invoke-PublishStep $r $x.Out "-LinuxDir handoff\linux -LinuxSha256 $sha"
            $y.Text | Should -Match 'not published without its signed package' -Because 'the Linux package is the right one'
            # The same files, handed over again with an SBOM of another commit.
            Copy-Item "$r\handoff\linux\files" "$r\other" -Recurse; $sbom = "$r\other\wintelefluxana-linux-x64.sbom.cdx.json"
            [IO.File]::WriteAllText($sbom, ([IO.File]::ReadAllText($sbom) -replace '/tree/[0-9a-f]{40}', "/tree/$('b' * 40)"))
            $again = New-Handoff -Source "$r\other" -Destination "$r\handoff\other"; Remove-Item "$r\handoff\release" -Recurse
            $y = Invoke-PublishStep $r $x.Out "-LinuxDir handoff\other -LinuxSha256 $again"
            $y.Text | Should -Match 'is not of this commit'; $y.Gh | Should -Not -Match '(?m)^release '
            [IO.File]::WriteAllText("$r\handoff\linux\files\wintelefluxana-linux-x64.tar.gz", 'other'); Remove-Item "$r\handoff\release" -Recurse
            $y = Invoke-PublishStep $r $x.Out "-LinuxDir handoff\linux -LinuxSha256 $sha"
            $y.Text | Should -Match 'wintelefluxana-linux-x64\.tar\.gz is not the listed file'; $y.Gh | Should -Not -Match '(?m)^release '
        }
        It 'is uploaded with the other files, once the signed package is there too' {
            # What is signed is the subject of ReleaseSigning.Tests.ps1: here the two checks of it say yes.
            $r = New-StandInRepository 2.1.3 -Before 2.1.2; $env:CI_LINUX = $LinuxHash
            $x = Invoke-Publish $r $Checked
            $module = "$r\tools\SignedMsi.psm1"
            [IO.File]::WriteAllText($module, [IO.File]::ReadAllText($module).Replace('Export-ModuleMember ', "function Get-ReleaseSignatureProblem { '' }`nfunction Get-ReleaseZipProblem { '' }`nExport-ModuleMember "), $script:Utf8)
            [void][IO.Directory]::CreateDirectory("$r\m"); foreach ($n in 'wintelefluxana-2.1.3.msi', 'wintelefluxana-2.1.3.msi.sha256') { [IO.File]::WriteAllText("$r\m\$n", $n) }
            $sha = New-Handoff -Source "$r\m" -Destination "$r\handoff\msi"
            $y = Invoke-PublishStep $r $x.Out "-MsiDir handoff\msi -MsiSha256 $sha -LinuxDir handoff\linux -LinuxSha256 $($x.Out['linux-sha256'])"
            $create = [regex]::Match($y.Gh, '(?m)^release create v2\.1\.3 .*$').Value
            $create | Should -Match '--draft' -Because $y.Text
            @([regex]::Matches($create, '(?<=dist2\\)\S+') | ForEach-Object Value | Where-Object { $_ -notlike '*.notes.md' } | Sort-Object) | Should -Be @(Get-ReleaseAssetName 2.1.3 | Sort-Object)
            $y.Gh | Should -Not -Match '--draft=false' -Because 'the upload did not work'
        }
        It 'is not part of an older release, which is made and checked as before' {
            $r = New-StandInRepository 2.1.2 -Before 2.1.1
            $x = Invoke-Publish $r $Checked
            $x.Out.msi | Should -Be 'sign' -Because $x.Text
            $x.Out.ContainsKey('linux-sha256') | Should -BeFalse; $x.Gh | Should -Not -Match 'linux-package'; "$r\handoff\linux" | Should -Not -Exist
            [void][IO.Directory]::CreateDirectory("$r\l"); [IO.File]::WriteAllText("$r\l\wintelefluxana-linux-x64.tar.gz", 'x'); $sha = New-Handoff -Source "$r\l" -Destination "$r\handoff\linux"
            (Invoke-PublishStep $r $x.Out "-LinuxDir handoff\linux -LinuxSha256 $sha").Text | Should -Match '2\.1\.2 has no Linux package'
        }
    }
    It 'refuses prepared files that changed on the way' {
        $r = New-StandInRepository 1.13.2
        $x = Invoke-Publish $r $Prepare
        [IO.File]::WriteAllText("$r\handoff\release\files\get.ps1", 'other')
        $y = Invoke-Publish $r "-PreparedDir handoff\release -PreparedSha256 $($x.Out['files-sha256']) -OutDir dist2"
        $y.Text | Should -Match 'get\.ps1 is not the listed file'; $y.Gh | Should -Not -Match '(?m)^release '
    }
}

Describe 'Release notes: the package alone does not update the collector' {
    BeforeAll {
        $script:out = Join-Path ([IO.Path]::GetTempPath()) ('notes-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        foreach ($v in '1.13.2', '1.14.0') { & (Join-Path $PSScriptRoot '..\tools\Build-Release.ps1') -Version $v -OutDir "$out\$v" 6>$null 3>$null | Out-Null }
        $script:with = [IO.File]::ReadAllText("$out\1.14.0\wintelefluxana-1.14.0.notes.md"); $script:without = [IO.File]::ReadAllText("$out\1.13.2\wintelefluxana-1.13.2.notes.md")
    }
    AfterAll { [IO.Directory]::Delete($out, $true) }
    It 'says so first, in bold, when the release has the package' {
        $with | Should -Match '\*\*Installing or upgrading the package does not install or update the collector\. Setup does\.\*\*'
        $with | Should -Match '\*\*A silent install \(`msiexec /qn`\) opens no setup window, so run both steps: the package, then setup\*\*'
        $with | Should -Match 'https://github\.com/Berman510/wintelefluxana/blob/v1\.14\.0/docs/installation\.md#with-the-windows-installer-package'
        $with.IndexOf('does not install or update the collector') | Should -BeLessThan $with.IndexOf('irm https://')
    }
    It 'says nothing about a package a release does not have' { $without | Should -Not -Match '(?i)\.msi|msiexec|### Windows Installer|does not install or update|Without the package' }
    It 'tells how to get and check the Linux package, in a release that has it' {
        $with | Should -Not -Match '(?i)linux-x64'
        & (Join-Path $PSScriptRoot '..\tools\Build-Release.ps1') -Version 2.1.3 -TestBuild -OutDir "$out\2.1.3" 6>$null 3>$null | Out-Null
        $linux = [IO.File]::ReadAllText("$out\2.1.3\wintelefluxana-2.1.3.notes.md")
        $linux | Should -Match '(?m)^### Linux \(beta\)$'
        $linux | Should -Match 'https://github\.com/Berman510/wintelefluxana/blob/v2\.1\.3/docs/linux\.md'
        $linux | Should -Match '(?m)^sha256sum -c wintelefluxana-linux-x64\.tar\.gz\.sha256$'
        $linux | Should -Match '(?m)^gh attestation verify wintelefluxana-linux-x64\.tar\.gz --repo Berman510/wintelefluxana'
    }
    It 'links to a part of the guide that exists' {
        [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\docs\installation.md')) | Should -Match '(?m)^#+ With the Windows Installer package\s*$'
    }
}

Describe 'Release notes: the written notes of a version' {
    BeforeAll {
        $script:notesRepo = Join-Path ([IO.Path]::GetTempPath()) ('notes-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Path "$notesRepo\docs" -Force | Out-Null
        [IO.File]::WriteAllText("$notesRepo\docs\release-notes-3.1.0.md", ("# Release notes: 3.1.0`r`n`r`n[Back](../README.md)`r`n`r`n### Highlights`r`n`r`n" +
                "- [a](tray.md#x), [b](features.md), [c](../README.md#y), [d](https://example.org/z.md), [e](#here)`r`n"))
        [IO.File]::WriteAllText("$notesRepo\docs\release-notes-3.2.0.md", "# Release notes: 3.2.0`nnothing")
        $script:text = Get-ReleaseNoteText -Repo $notesRepo -Version '3.1.0'
        $script:base = 'https://github.com/Berman510/wintelefluxana/blob/v3.1.0/'
    }
    AfterAll { [IO.Directory]::Delete($notesRepo, $true) }
    It 'start at the first section' { $text | Should -Match '\A### Highlights\n' }
    It 'link to the documentation of that version' {
        $text.Contains("[a](${base}docs/tray.md#x), [b](${base}docs/features.md), [c](${base}README.md#y), [d](https://example.org/z.md), [e](#here)") | Should -BeTrue -Because $text
    }
    It 'are nothing for a version without them, and an error without a section' {
        Get-ReleaseNoteText -Repo $notesRepo -Version '3.1.1' | Should -BeNullOrEmpty
        { Get-ReleaseNoteText -Repo $notesRepo -Version '3.2.0' } | Should -Throw '*has no*section*'
    }
    It 'are in the notes Build-Release.ps1 writes, before the commits, for 2.0.0' {
        & (Join-Path $PSScriptRoot '..\tools\Build-Release.ps1') -Version 2.0.0 -TestBuild -OutDir "$notesRepo\out" 6>$null 3>$null | Out-Null
        $body = [IO.File]::ReadAllText("$notesRepo\out\wintelefluxana-2.0.0.notes.md")
        $body | Should -Match '(?s)\n### User-facing changes\n.+\n### Upgrading from 1\.x\n.+\n### All commits'
        $body.Length | Should -BeLessThan 100000 -Because 'GitHub takes at most 125,000 characters'
        $body | Should -Not -Match '\]\((?!https://|#)' -Because 'a relative link does not work on the release page'
    }
}

Describe 'VERSION bump check (pull requests)' {
    It 'accepts <case>' -TestCases @(
        @{ case = 'no change (merge releases nothing)'; v = '1.2.0'; b = '1.2.0'; tags = @('v1.2.0') }
        @{ case = 'a minor bump'; v = '1.3.0'; b = '1.2.0'; tags = @('v1.0.0', 'v1.2.0') }
        @{ case = 'a major bump'; v = '2.0.0'; b = '1.9.4'; tags = @('v1.9.4') }
        @{ case = 'the first version (no VERSION on the target yet, old calver tags ignored)'; v = '1.0.0'; b = ''; tags = @('v2026.12.08.18') }
    ) { @(Test-VersionBump -Version $v -BaseVersion $b -Tags $tags) | Should -BeNullOrEmpty }
    It 'rejects <case>' -TestCases @(
        @{ case = 'a version that is not semver'; v = '1.3'; b = '1.2.0'; tags = @(); rx = 'not MAJOR.MINOR.PATCH' }
        @{ case = 'a lower version than the branch'; v = '1.1.0'; b = '1.2.0'; tags = @(); rx = 'not higher than the target' }
        @{ case = 'a version already released'; v = '1.2.0'; b = '1.1.0'; tags = @('v1.2.0'); rx = 'already released' }
        @{ case = 'a version below the latest release'; v = '1.2.1'; b = '1.2.0'; tags = @('v1.3.0'); rx = 'latest release v1.3.0' }
    ) { (@(Test-VersionBump -Version $v -BaseVersion $b -Tags $tags) -join '; ') | Should -Match $rx }
    It 'the repository VERSION file is valid semver' {
        ConvertTo-ReleaseVersion ((Get-Content (Join-Path $PSScriptRoot '..\src\VERSION') -Raw).Trim()) | Should -Not -BeNullOrEmpty
    }
}

Describe 'Release build is reproducible' {
    It 'builds identical ZIP and SBOM bytes twice from the same commit, with the stable asset equal to the versioned one' {
        $o1 = Join-Path $TestDrive 'r1'; $o2 = Join-Path $TestDrive 'r2'
        $build = Join-Path $PSScriptRoot '..\tools\Build-Release.ps1'
        & $build -OutDir $o1 -TestBuild 3>$null 6>$null | Out-Null
        & $build -OutDir $o2 -TestBuild 3>$null 6>$null | Out-Null
        $z = @(Get-ChildItem $o1 -Filter 'wintelefluxana-*.zip')[0]
        $z.Name | Should -Be "wintelefluxana-$((Get-Content (Join-Path $PSScriptRoot '..\src\VERSION') -Raw).Trim()).zip"
        foreach ($n in $z.Name, 'wintelefluxana.zip', ($z.BaseName + '.sbom.cdx.json')) {
            (Get-FileHash (Join-Path $o1 $n)).Hash | Should -Be (Get-FileHash (Join-Path $o2 $n)).Hash -Because $n
        }
        (Get-FileHash (Join-Path $o1 'wintelefluxana.zip')).Hash | Should -Be (Get-FileHash $z.FullName).Hash
        (Get-Content (Join-Path $o1 'wintelefluxana.zip.sha256') -Raw) | Should -Match ('^' + (Get-FileHash $z.FullName).Hash.ToLower() + '  wintelefluxana\.zip')
    }
    It 'builds the same installation payload from two commits with the same tree, and an SBOM naming each commit' {
        # A pull request's test merge and its squash merge: same files, different commit ids and times.
        $ErrorActionPreference = 'Continue'
        $src = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $d = Join-Path $TestDrive 'twin'
        & git clone -q --shared $src $d 2>$null; $LASTEXITCODE | Should -Be 0
        # This checkout's uncommitted tracked changes too, so the test checks the code under test.
        foreach ($f in @(& git -C $src diff --name-only HEAD)) { if (Test-Path -LiteralPath (Join-Path $src $f)) { Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $d $f) -Force } }
        $id = @('-c', 'user.name=wtf-test', '-c', 'user.email=wtf-test@example.invalid', '-c', 'commit.gpgsign=false')
        $env:GIT_AUTHOR_DATE = $env:GIT_COMMITTER_DATE = '2026-01-02T03:04:05Z'
        & git -C $d @id commit -q -a --allow-empty -m 'first' 2>$null
        $env:GIT_AUTHOR_DATE = $env:GIT_COMMITTER_DATE = '2026-06-07T08:09:10Z'
        & git -C $d @id commit -q --allow-empty -m 'second, same tree' 2>$null
        Remove-Item Env:GIT_AUTHOR_DATE, Env:GIT_COMMITTER_DATE
        $c1 = (& git -C $d rev-parse HEAD~1).Trim(); $c2 = (& git -C $d rev-parse HEAD).Trim()
        $c1 | Should -Not -Be $c2
        (& git -C $d rev-parse "$c1^{tree}") | Should -Be (& git -C $d rev-parse "$c2^{tree}")
        $out = @{}
        foreach ($c in $c1, $c2) {
            & git -C $d checkout -q $c 2>$null; $LASTEXITCODE | Should -Be 0
            $out[$c] = Join-Path $TestDrive "twin-$c"
            & (Join-Path $d 'tools\Build-Release.ps1') -OutDir $out[$c] -TestBuild 3>$null 6>$null | Out-Null
        }
        $z = @(Get-ChildItem $out[$c1] -Filter 'wintelefluxana-*.zip')[0]
        foreach ($n in $z.Name, "$($z.Name).sha256", 'wintelefluxana.zip', 'wintelefluxana.zip.sha256', 'get.ps1') {
            (Get-FileHash (Join-Path $out[$c1] $n)).Hash | Should -Be (Get-FileHash (Join-Path $out[$c2] $n)).Hash -Because "$n depends only on the tree and version"
        }
        # The release's check of its rebuild (commit 2) against what CI built (commit 1) passes.
        $version = $z.BaseName.Substring(15)
        Test-ReleaseChecksum -ArtifactDir $out[$c1] -Version $version -ZipHash (Get-FileHash (Join-Path $out[$c2] $z.Name)).Hash | Should -BeNullOrEmpty
        # The SBOM is about the published commit: its id and time.
        foreach ($c in $c1, $c2) {
            $bom = Get-Content (Join-Path $out[$c] ($z.BaseName + '.sbom.cdx.json')) -Raw | ConvertFrom-Json
            $bom.metadata.component.externalReferences[0].url | Should -Match "/tree/$c$"
        }
        $t1 = (Get-Content (Join-Path $out[$c1] ($z.BaseName + '.sbom.cdx.json')) -Raw | ConvertFrom-Json).metadata.timestamp
        $t2 = (Get-Content (Join-Path $out[$c2] ($z.BaseName + '.sbom.cdx.json')) -Raw | ConvertFrom-Json).metadata.timestamp
        "$t1" | Should -Not -Be "$t2"
    }
}

Describe 'The Windows package takes nothing of the Linux edition' {
    BeforeAll {
        $ErrorActionPreference = 'Continue'
        $src = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
        $script:clone = Join-Path $TestDrive 'linux'
        & git clone -q --shared $src $clone 2>$null
        # This checkout's uncommitted tracked changes, as above.
        foreach ($f in @(& git -C $src diff --name-only HEAD)) { if (Test-Path -LiteralPath (Join-Path $src $f)) { Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $clone $f) -Force } }
        # Files of the Linux edition in folders the build checks, made up where this checkout has none, and a link to a Linux
        # guide from each side of the package (README.md and docs\).
        $script:linuxFiles = 'docs/linux-spike.md', 'examples/sensor-scan-kernel.json', 'examples/sensor-profile-kernel.json'
        foreach ($f in $linuxFiles) { if (-not (Test-Path -LiteralPath (Join-Path $clone $f))) { [IO.File]::WriteAllText((Join-Path $clone $f), "{}`n") } }
        [IO.File]::AppendAllText((Join-Path $clone 'README.md'), "`n[From the root](docs/linux-spike.md#result)`n")
        [IO.File]::AppendAllText((Join-Path $clone 'docs\roadmap.md'), "`n[From docs](linux-spike.md)`n")
        $script:id = @('-c', 'user.name=wtf-test', '-c', 'user.email=wtf-test@example.invalid', '-c', 'commit.gpgsign=false')
        & git -C $clone add -- $linuxFiles 2>$null
        & git -C $clone @id commit -q -a -m 'with the Linux files' 2>$null
        $script:version = (Get-Content (Join-Path $src 'src\VERSION') -Raw).Trim()
        $script:out = Join-Path $TestDrive 'linux-out'
        $script:failed = ''
        try { & (Join-Path $clone 'tools\Build-Release.ps1') -OutDir $out -TestBuild 3>$null 6>$null | Out-Null } catch { $script:failed = "$_" }
        $script:packed = @{}
        $zip = Join-Path $out "wintelefluxana-$version.zip"
        if (Test-Path -LiteralPath $zip) {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $z = [IO.Compression.ZipFile]::OpenRead($zip)
            try { foreach ($e in $z.Entries) { $reader = New-Object IO.StreamReader $e.Open(); try { $packed[$e.FullName] = $reader.ReadToEnd() } finally { $reader.Dispose() } } } finally { $z.Dispose() }
        }
    }
    It 'builds with them in the repository' {
        $failed | Should -BeNullOrEmpty
        $packed.Count | Should -BeGreaterThan 20
    }
    It 'packs none of them' {
        $packed.Keys | Should -Contain 'wintelefluxana/examples/sensor-profile-lhm.json'
        @($packed.Keys | Where-Object { $_ -match '/linux/|-kernel\.json$|/docs/linux' }) | Should -BeNullOrEmpty
    }
    It 'links to the Linux guide on GitHub, at this version, where the package has no copy' {
        $url = "https://github.com/Berman510/wintelefluxana/blob/v$version/docs/linux-spike.md"
        $packed['wintelefluxana/README.md'] | Should -Match ([regex]::Escape("[From the root]($url#result)"))
        $packed['wintelefluxana/docs/roadmap.md'] | Should -Match ([regex]::Escape("[From docs]($url)"))
        @($packed.Keys | Where-Object { $_ -like '*.md' -and $packed[$_] -match '\]\((docs/)?linux[a-z0-9-]*\.md' }) | Should -BeNullOrEmpty
    }
    It 'still stops at an example nobody decided about' {
        $ErrorActionPreference = 'Continue'
        [IO.File]::WriteAllText((Join-Path $clone 'examples\sensor-profile-other.json'), "{}`n")
        & git -C $clone add -- examples/sensor-profile-other.json 2>$null
        & git -C $clone @id commit -q -m 'one more' 2>$null
        { & (Join-Path $clone 'tools\Build-Release.ps1') -OutDir (Join-Path $TestDrive 'other-out') -TestBuild 3>$null 6>$null } |
            Should -Throw '*not covered by the release allowlist*: examples/sensor-profile-other.json'
    }
}

Describe 'A release with the compiled 2.0 packages (-AppDir, -CollectorDir)' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
        Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1') -Force
        $script:buildRelease = Join-Path $PSScriptRoot '..\tools\Build-Release.ps1'
        $script:packs = @{ app = (New-TestCollectorPackage -Dir (Join-Path $TestDrive 'a') -Kind app); collector = (New-TestCollectorPackage -Dir (Join-Path $TestDrive 'c')) }      # both say 1.13.0
    }
    It 'carries both where install.ps1 finds them, intact, with the notices, and names what is inside in the SBOM' {
        $o = Join-Path $TestDrive 'output\with'      # below a folder named output, as the default -OutDir is
        $said = & $buildRelease -Version 1.13.0 -OutDir $o -AppDir $packs.app -CollectorDir $packs.collector -SmokeTest 3>&1 6>$null | Out-String -Width 4000
        $said | Should -Match 'only with -AllowUntrustedApp'; $said | Should -Match 'only with -AllowUntrustedCollector'
        $x = Join-Path $TestDrive 'x'; Expand-Archive -LiteralPath (Join-Path $o 'wintelefluxana-1.13.0.zip') -DestinationPath $x
        foreach ($k in 'app', 'collector') {
            Test-CollectorPackage -Path "$x\wintelefluxana\$k" -Kind $k | Should -BeNullOrEmpty
            Get-TestManifestSha256 "$x\wintelefluxana\$k" $k | Should -Be (Get-TestManifestSha256 $packs[$k] $k)
        }
        "$x\wintelefluxana\THIRD-PARTY-NOTICES.txt" | Should -Exist
        "$x\wintelefluxana\licenses\MPL-2.0.txt" | Should -Exist
        $bom = [IO.File]::ReadAllText((Join-Path $o 'wintelefluxana-1.13.0.sbom.cdx.json')) | ConvertFrom-Json
        foreach ($n in 'wtf-app', 'wtf-collector', 'LibreHardwareMonitorLib') { @($bom.components | Where-Object name -eq $n).Count | Should -Be 1 -Because $n }
        @($bom.components | Where-Object name -eq 'wtf-app')[0].hashes[0].content | Should -Be (Get-FileHash -LiteralPath "$($packs.app)\wintelefluxana.exe").Hash.ToLower()
    }
    It 'takes neither another version nor a changed package' {
        { & $buildRelease -Version 1.14.0 -OutDir (Join-Path $TestDrive 'v') -AppDir $packs.app 3>$null 6>$null } | Should -Throw '*Not adding the app*it is version 1.13.0, and the release is 1.14.0*'
        $bad = New-TestCollectorPackage -Dir (Join-Path $TestDrive 'bad'); [IO.File]::WriteAllText("$bad\Wtf.Collector.exe", 'exe xx')
        { & $buildRelease -Version 1.13.0 -OutDir (Join-Path $TestDrive 'v') -CollectorDir $bad 3>$null 6>$null } | Should -Throw '*Not adding the collector*does not match its SHA-256*'
    }
    It 'from 2.0.0 on, a release is not built without the app and the collector, or with unsigned ones; only a test build is' {
        $o = Join-Path $TestDrive 'v2'; $two = @{}
        foreach ($k in 'app', 'collector') { $two[$k] = New-SingleFileDouble -Dir (Join-Path $TestDrive "two-$k") -Kind $k -Version 2.0.0 -Commit abc1234 }
        $build = { & $buildRelease -Version 2.0.0 -OutDir $o @args 3>$null 6>$null | Out-Null }
        $build | Should -Throw '*2.0.0 is not released without the app: pass -AppDir*'
        { & $build -AppDir $two.app } | Should -Throw '*2.0.0 is not released without the collector: pass -CollectorDir*'
        { & $build -CollectorDir $two.collector } | Should -Throw '*not released without the app*'
        { & $build -AppDir $two.app -CollectorDir $two.collector } | Should -Throw '*Not adding the app*not an app release this installer trusts*'
        "$o\wintelefluxana-2.0.0.zip" | Should -Not -Exist
        & $build -AppDir $two.app -CollectorDir $two.collector -TestBuild
        "$o\wintelefluxana-2.0.0.zip" | Should -Exist
    }
    It 'New-TestPackage.ps1 makes an unpacked setup folder of them that says what it is, and replaces only its own' {
        $version = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\VERSION')).Trim()
        $mine = @{}
        foreach ($k in 'app', 'collector') {
            $mine[$k] = New-TestCollectorPackage -Dir (Join-Path $TestDrive "t-$k") -Kind $k
            $mf = Join-Path $mine[$k] "$k-manifest.json"; $m = [IO.File]::ReadAllText($mf) | ConvertFrom-Json; $m.version = $version
            [IO.File]::WriteAllText($mf, (ConvertTo-Json -InputObject $m -Depth 5))
        }
        $o = Join-Path $TestDrive 'tp'; $new = Join-Path $PSScriptRoot '..\tools\New-TestPackage.ps1'; $t = Join-Path $o "test-$version"
        $run = { & $new -OutDir $o -AppPackage $mine.app -CollectorPackage $mine.collector 3>$null 6>$null | Out-Null }
        [void][IO.Directory]::CreateDirectory($t); [IO.File]::WriteAllText("$t\mine.txt", 'keep')
        $run | Should -Throw '*is not a test folder of this script*'
        "$t\mine.txt" | Should -Exist
        Remove-Item -LiteralPath $t -Recurse
        & $run
        [IO.File]::ReadAllText("$t\DEVELOPMENT-BUILD.txt") | Should -Match "^DEVELOPMENT BUILD - for testing only(.|\n)*Version:  $([regex]::Escape($version)) (.|\n)*not signed"
        foreach ($f in 'install.ps1', 'scripts\Invoke-Setup.ps1', 'VERSION', 'docs\installation.md') { "$t\$f" | Should -Exist }
        foreach ($k in 'app', 'collector') { (Confirm-CollectorPackage -Path "$t\$k" -Kind $k -AllowUntrusted).Trust | Should -Be 'untrusted' }
        [IO.File]::WriteAllText("$t\left.txt", 'x')
        & $run
        "$t\left.txt" | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $o | ForEach-Object Name) | Should -Be @("test-$version") -Because 'nothing it worked with stays'
    }
}

Describe 'Release SBOM (CycloneDX 1.5)' {
    BeforeAll {
        $o = Join-Path $TestDrive 'sbom'
        & (Join-Path $PSScriptRoot '..\tools\Build-Release.ps1') -OutDir $o -TestBuild 3>$null 6>$null | Out-Null
        $script:zip = @(Get-ChildItem $o -Filter 'wintelefluxana-*.zip')[0]
        $script:bom = Get-Content (Join-Path $o ($zip.BaseName + '.sbom.cdx.json')) -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:deps = Get-Content (Join-Path $PSScriptRoot '..\src\dependencies.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    It 'has the required top-level fields and describes this ZIP' {
        $bom.bomFormat | Should -Be 'CycloneDX'; $bom.specVersion | Should -Be '1.5'; $bom.version | Should -Be 1
        $bom.serialNumber | Should -Match '^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
        "$($bom.metadata.timestamp)" | Should -Not -BeNullOrEmpty
        $bom.metadata.component.name | Should -Be 'wintelefluxana'
        $bom.metadata.component.hashes[0].content | Should -Be (Get-FileHash $zip.FullName).Hash.ToLower()
    }
    It 'lists every pinned download and image once, with a valid type, scope, hash and class' {
        $names = @($deps.dependencies.PSObject.Properties.Name) + @($deps.containerImages.PSObject.Properties | Where-Object Name -NotLike '_*' | ForEach-Object { ($_.Value -split '[:@]')[0] })
        @($bom.components).Count | Should -Be $names.Count
        foreach ($c in $bom.components) {
            $c.type | Should -BeIn @('application', 'container', 'library', 'framework', 'file') -Because $c.name
            $c.scope | Should -BeIn @('required', 'optional', 'excluded') -Because $c.name
            "$($c.name)" | Should -Not -BeNullOrEmpty; "$($c.version)" | Should -Not -BeNullOrEmpty -Because $c.name
            $c.hashes[0].alg | Should -Be 'SHA-256' -Because $c.name
            $c.hashes[0].content | Should -Match '^[0-9a-f]{64}$' -Because $c.name
            @($c.properties | Where-Object name -eq 'wintelefluxana:class').Count | Should -Be 1 -Because $c.name
            @($c.properties | Where-Object name -eq 'wintelefluxana:class')[0].value | Should -BeIn @('installer', 'local-stack', 'test-only', 'deploy-example', 'other') -Because $c.name
            if ($c.type -eq 'container') { $c.purl | Should -Match '^pkg:docker/[a-z0-9._/-]+@sha256:[0-9a-f]{64}\?tag=' }
        }
    }
    It 'marks only what every install downloads as required' {
        @($bom.components | Where-Object scope -eq 'required' | ForEach-Object name | Sort-Object) | Should -Be @('hwinfo-telegraf-plugin', 'telegraf')
        @($bom.components | Where-Object { $_.name -in 'influxdb', 'grafana' -and $_.type -eq 'application' } | ForEach-Object scope | Select-Object -Unique) | Should -Be 'optional'
    }
}

Describe 'Invoke-Gh under Windows PowerShell (regression: first release run failed on an expected 404)' {
    BeforeAll {
        # A fake gh: prints to stderr and exits 1 for "missing", prints JSON for "ok".
        $script:fake = Join-Path ([IO.Path]::GetTempPath()) ('fakegh-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][IO.Directory]::CreateDirectory($fake)
        [IO.File]::WriteAllText((Join-Path $fake 'gh.cmd'), "@echo off`r`nif ""%2""==""missing"" (echo gh: Not Found ^(HTTP 404^) 1>&2 & exit /b 1)`r`nif ""%2""==""broken"" (echo gh: Server Error ^(HTTP 500^) 1>&2 & exit /b 1)`r`necho {""ok"": true}`r`n")
        $script:savedPath = $env:PATH; $env:PATH = "$fake;$env:PATH"
        # Module functions see the global preference: 'Stop' there reproduces the script's conditions.
        $script:savedEap = $global:ErrorActionPreference; $global:ErrorActionPreference = 'Stop'
    }
    AfterAll { $env:PATH = $savedPath; $global:ErrorActionPreference = $savedEap; [IO.Directory]::Delete($fake, $true) }
    It 'returns $null for an expected 404 instead of throwing on gh''s stderr' {
        Invoke-Gh @('api', 'missing') -Json -AllowMissing | Should -BeNullOrEmpty
    }
    It 'still fails on a 404 that is not allowed, and on other errors, with gh''s message' {
        { Invoke-Gh @('api', 'missing') -Json } | Should -Throw '*HTTP 404*'
        { Invoke-Gh @('api', 'broken') -Json -AllowMissing } | Should -Throw '*HTTP 500*'
    }
    It 'parses JSON on success' { (Invoke-Gh @('api', 'ok') -Json).ok | Should -BeTrue }
}
BeforeDiscovery { $script:isAdminDiscovery = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
Describe 'One-line installer (src/get.ps1)' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
        $script:getSrc = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\get.ps1'))
        $script:isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        # A fake release 9.9.9 whose install.ps1 records the parameters it was given.
        function New-FakeRelease([string]$Dir) {
            $pkg = Join-Path $Dir 'pkg\wintelefluxana'; [void][IO.Directory]::CreateDirectory($pkg)
            [IO.File]::WriteAllText((Join-Path $pkg 'VERSION'), "9.9.9`n")
            [IO.File]::WriteAllText((Join-Path $pkg 'install.ps1'), @'
param([switch]$Local, [switch]$GrafanaAnonymous, [string]$InfluxUrl, [string]$Database, [int]$RetentionDays, [securestring]$GrafanaToken, [pscredential]$GrafanaCredential)
$plain = { param($s) if ($s) { [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s)) } }
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'args.json'), (@{ Local = [bool]$Local; GrafanaAnonymous = [bool]$GrafanaAnonymous
    AnonGiven = $PSBoundParameters.ContainsKey('GrafanaAnonymous'); InfluxUrl = $InfluxUrl; Database = $Database; RetentionDays = $RetentionDays
    Token = (& $plain $GrafanaToken); User = $(if ($GrafanaCredential) { $GrafanaCredential.UserName }); Pw = $(if ($GrafanaCredential) { & $plain $GrafanaCredential.Password }) } | ConvertTo-Json))
exit 7
'@)
            $zip = Join-Path $Dir 'wintelefluxana-9.9.9.zip'
            Compress-Archive -Path (Join-Path $Dir 'pkg\wintelefluxana') -DestinationPath $zip
            [IO.File]::WriteAllText("$zip.sha256", "$((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())  wintelefluxana-9.9.9.zip`n")
            ([uri]$Dir).AbsoluteUri
        }
        # A folder only administrators can change (where an elevated run is allowed to install).
        function New-AdminOnlyDirectory {
            $d = Join-Path $env:ProgramData ('wtf-get-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            [void][IO.Directory]::CreateDirectory($d)
            $s = New-Object Security.AccessControl.DirectorySecurity
            $s.SetAccessRuleProtection($true, $false)
            $s.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
            $inh = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
            foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') { $s.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', $inh, 'None', 'Allow'))) }
            $s.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', $inh, 'None', 'Allow')))
            Set-Acl -LiteralPath $d -AclObject $s
            $d
        }
        # A release whose ZIP has an entry that climbs out of the extraction folder (correct hash).
        function New-EscapingRelease([string]$Dir) {
            Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
            $zip = Join-Path $Dir 'wintelefluxana-9.9.9.zip'
            $z = [IO.Compression.ZipFile]::Open($zip, 'Create')
            try { foreach ($n in 'wintelefluxana/install.ps1', 'wintelefluxana/VERSION', '../escaped.txt') { $w = New-Object IO.StreamWriter($z.CreateEntry($n).Open()); $w.Write('x'); $w.Dispose() } } finally { $z.Dispose() }
            [IO.File]::WriteAllText("$zip.sha256", "$((Get-FileHash $zip -Algorithm SHA256).Hash.ToLower())  wintelefluxana-9.9.9.zip`n")
            ([uri]$Dir).AbsoluteUri
        }
    }
    It 'is plain ASCII with the two lines the release build fills in' {
        $getSrc | Should -Not -Match '[^\x00-\x7F]'
        ([regex]::Matches($getSrc, [regex]::Escape("`$ownVersion = ''"))).Count | Should -Be 1
        ([regex]::Matches($getSrc, [regex]::Escape("`$ownSha256 = ''"))).Count | Should -Be 1
        $getSrc | Should -Not -Match '(?m)^\s*exit\b'    # piped into iex it runs in the user's own window
    }
    It 'piped into iex without arguments it leaves no variables behind' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        $before = @(Get-Variable -Scope 0 | ForEach-Object Name)
        { $getSrc | Invoke-Expression } | Should -Throw '*repository copy and has no version*'
        @(Get-Variable -Scope 0 | ForEach-Object Name | Where-Object { $_ -notin $before -and $_ -ne 'before' }) | Should -BeNullOrEmpty
    }
    It 'refuses a download whose SHA-256 does not match, and extracts nothing' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        [IO.File]::WriteAllText("$fake\wintelefluxana-9.9.9.zip.sha256", ('0' * 64) + "  wintelefluxana-9.9.9.zip`n")
        { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\setup" } | Should -Throw '*Checksum mismatch*'
        Test-Path "$fake\setup" | Should -BeFalse
        @(Get-ChildItem $fake -Filter 'setup.new-*').Count | Should -Be 0
    }
    It 'does not replace a folder that is not an earlier setup folder' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        New-Item -ItemType Directory "$fake\setup" | Out-Null; Set-Content "$fake\setup\mine.txt" 'keep'
        { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\setup" } | Should -Throw '*not an earlier wintelefluxana setup folder*'
        Get-Content "$fake\setup\mine.txt" | Should -Be 'keep'
    }
    It 'says what to close when a program runs from the earlier setup folder, and leaves the folder as it was' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        New-Item -ItemType Directory "$fake\setup\app" | Out-Null
        foreach ($f in 'install.ps1', 'VERSION', 'app\wintelefluxana.exe') { Set-Content "$fake\setup\$f" 'old' }
        $open = [IO.File]::Open("$fake\setup\app\wintelefluxana.exe", 'Open', 'Read', 'Read')      # as the running program holds it
        try { { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\setup" } | Should -Throw '*nothing was changed*setup window*close it and try again*' }
        finally { $open.Dispose() }
        Get-Content "$fake\setup\VERSION" | Should -Be 'old'
        @(Get-ChildItem $fake -Directory | ForEach-Object Name | Where-Object { $_ -like 'setup.*' }).Count | Should -Be 0
    }
    It 'passes installer options through unchanged, including -Switch:$false and quotes (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        $prot = New-AdminOnlyDirectory
        try {
            & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -Local -GrafanaAnonymous:$false -InfluxUrl 'http://a b:8086' -Database "it's" -RetentionDays 30 3>$null 6>$null
            $LASTEXITCODE | Should -Be 7     # the installer's exit code is kept
            $a = Get-Content "$prot\setup\args.json" -Raw | ConvertFrom-Json
            $a.Local | Should -BeTrue; $a.AnonGiven | Should -BeTrue; $a.GrafanaAnonymous | Should -BeFalse
            $a.InfluxUrl | Should -Be 'http://a b:8086'; $a.Database | Should -Be "it's"; $a.RetentionDays | Should -Be 30
        } finally { Remove-Item -LiteralPath $prot -Recurse -Force }
    }
    It 'without options it opens the setup window of a release that has the app, and waits for it; with options, or without the app, the console installer runs (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $null = New-FakeRelease $fake
        # The app's stand-in writes down how it was started, next to itself.
        $app = Join-Path $fake 'pkg\wintelefluxana\app'; [void][IO.Directory]::CreateDirectory($app)
        [IO.File]::WriteAllText("$fake\app.cs", 'using System; using System.IO; static class P { static int Main(string[] a) { File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "started.txt"), string.Join(" ", a) + "|" + Environment.CurrentDirectory); return 3; } }')
        $null = & (Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo /target:winexe "/out:$app\wintelefluxana.exe" "$fake\app.cs"
        Remove-Item "$fake\wintelefluxana-9.9.9.zip*"
        Compress-Archive -Path (Join-Path $fake 'pkg\wintelefluxana') -DestinationPath "$fake\wintelefluxana-9.9.9.zip"
        [IO.File]::WriteAllText("$fake\wintelefluxana-9.9.9.zip.sha256", (Get-FileHash "$fake\wintelefluxana-9.9.9.zip" -Algorithm SHA256).Hash.ToLower())
        $u = ([uri]$fake).AbsoluteUri
        $getSrc | Should -Match ([regex]::Escape('[Environment]::UserInteractive -and'))
        $prot = New-AdminOnlyDirectory
        try {
            $run = { param([bool]$Someone, [object[]]$More = @()) & ([scriptblock]::Create($getSrc.Replace('[Environment]::UserInteractive', "`$$Someone"))) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" @More 3>$null 6>$null }
            & $run $true
            $LASTEXITCODE | Should -Be 3
            [IO.File]::ReadAllText("$prot\setup\app\started.txt") | Should -Be "setup|$([Environment]::GetFolderPath('System'))"
            Test-Path "$prot\setup\args.json" | Should -BeFalse
            foreach ($case in @{ Someone = $true; More = @('-Local') }, @{ Someone = $false; More = @() }) {
                & $run $case.Someone $case.More
                $LASTEXITCODE | Should -Be 7
                Test-Path "$prot\setup\app\started.txt" | Should -BeFalse
                (Get-Content "$prot\setup\args.json" -Raw | ConvertFrom-Json).Local | Should -Be ([bool]$case.More.Count)
            }
        } finally { Remove-Item -LiteralPath $prot -Recurse -Force }
    }
    It 'names a mistyped option with the closest one, runs nothing, and never takes it as -Version (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        $prot = New-AdminOnlyDirectory
        try {
            # The typo from a real install: two dashes and a misspelling. Before, it was bound to -Version.
            { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -InfluxUrl 'http://x:8086' --Databse pcmetrics 3>$null 6>$null } |
                Should -Throw "*Unknown option '--Databse' for install.ps1 (options start with one dash). Did you mean -Database?*"
            { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -Retention 30 -Locl 3>$null 6>$null } |
                Should -Throw "*Unknown option '-Locl'*Did you mean -Local?*"
            Test-Path "$prot\setup\args.json" | Should -BeFalse          # the installer never ran
            # A unique start of a name is fine, as in PowerShell itself.
            & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -Retention 14 3>$null 6>$null
            (Get-Content "$prot\setup\args.json" -Raw | ConvertFrom-Json).RetentionDays | Should -Be 14
        } finally { Remove-Item -LiteralPath $prot -Recurse -Force }
    }
    It 'passes a token and a credential to the installer as secure values, and an installer that cannot start fails (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        $prot = New-AdminOnlyDirectory
        try {
            $tok = ConvertTo-SecureString 'glsa_test-123' -AsPlainText -Force
            $cred = New-Object pscredential "o'brien", (ConvertTo-SecureString "pa's wd" -AsPlainText -Force)
            & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -GrafanaToken $tok -GrafanaCredential $cred -GrafanaAnonymous:$false 3>$null 6>$null
            $r = Get-Content "$prot\setup\args.json" -Raw | ConvertFrom-Json
            "$($r.Token)|$($r.User)|$($r.Pw)|$($r.AnonGiven)|$($r.GrafanaAnonymous)" | Should -Be "glsa_test-123|o'brien|pa's wd|True|False"
            # A value the installer cannot take stops it before it runs: a failure, not exit 0.
            Remove-Item "$prot\setup\args.json"
            & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$prot\setup" -RetentionDays 'many' 3>$null 6>$null *>$null
            $LASTEXITCODE | Should -Be 1
            Test-Path "$prot\setup\args.json" | Should -BeFalse
        } finally { Remove-Item -LiteralPath $prot -Recurse -Force }
    }
    It 'binds nothing by position' {
        $getSrc | Should -Match 'CmdletBinding\(PositionalBinding = \$false\)'
    }
    It 'will not run the installer from a folder a standard user can change (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake    # under TEMP: the user can write there
        { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$fake\setup" 3>$null 6>$null } | Should -Throw '*changeable only by administrators*'
        Test-Path "$fake\setup" | Should -BeFalse
        @(Get-ChildItem $fake -Filter 'setup.new-*').Count | Should -Be 0
    }
    It 'refuses a ZIP entry that would land outside the extraction folder, and leaves nothing behind' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-EscapingRelease $fake
        { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\out\setup" 3>$null 6>$null } | Should -Throw '*outside its folder*'
        Test-Path "$fake\out\escaped.txt" | Should -BeFalse
        Test-Path "$fake\escaped.txt" | Should -BeFalse
        Test-Path "$fake\out\setup" | Should -BeFalse
        @(Get-ChildItem "$fake\out" -Filter 'setup.new-*').Count | Should -Be 0
    }
    It 'refuses a destination reached through a junction' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        $real = Join-Path $fake 'real'; [void][IO.Directory]::CreateDirectory($real)
        $null = & cmd.exe /c mklink /J "$fake\via" "$real"
        { & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\via\setup" 3>$null 6>$null } | Should -Throw '*link or junction*'
        @(Get-ChildItem $real -Force).Count | Should -Be 0
        [IO.Directory]::Delete("$fake\via", $false)
    }
    It 'replaces an earlier setup folder of its own, and the new one is complete' {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\setup" 6>$null
        Set-Content "$fake\setup\stale.txt" 'from before'
        & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$fake\setup" 6>$null
        Test-Path "$fake\setup\install.ps1" | Should -BeTrue
        Test-Path "$fake\setup\stale.txt" | Should -BeFalse
        @(Get-ChildItem $fake | Where-Object Name -Match '^setup\.(new|old)-').Count | Should -Be 0     # no .new- or .old- folders left
    }
    Context 'on a PC that already has an install' {
        BeforeAll {
            # The same script with its registry key, data folder and setup folder pointed at test ones.
            function New-TestGet([string]$Dir, [string]$Key) {
                $t = $getSrc
                foreach ($r in @(@("`$packageHive = 'LocalMachine'", "`$packageHive = 'CurrentUser'"), @("`$packageKey = 'SOFTWARE\wintelefluxana\Package'", "`$packageKey = '$Key'"),
                        @("Join-Path `$env:ProgramData 'wintelefluxana'", "'$Dir\pd'"), @("`$setupFolder = Join-Path `$env:ProgramFiles 'wintelefluxana\setup'", "`$setupFolder = '$Dir\pf\setup'"))) {
                    ([regex]::Matches($t, [regex]::Escape($r[0]))).Count | Should -Be 1 -Because $r[0]
                    $t = $t.Replace($r[0], $r[1])
                }
                [scriptblock]::Create($t)
            }
            function New-ManifestFile([string]$Dir, [string]$Version) {
                [void][IO.Directory]::CreateDirectory("$Dir\pd")
                [IO.File]::WriteAllText("$Dir\pd\install-manifest.json", (@{ product = 'wintelefluxana'; schemaVersion = 1; version = $Version; paths = @{ installRoot = "$Dir\pf" } } | ConvertTo-Json))
            }
            function New-EarlierSetup([string]$Dir) { [void][IO.Directory]::CreateDirectory("$Dir\pf\setup"); foreach ($f in 'install.ps1', 'VERSION') { [IO.File]::WriteAllText("$Dir\pf\setup\$f", 'earlier') } }
        }
        BeforeEach {
            $script:dir = New-TestDirectory 'wtf-get'; $script:rel = New-TestDirectory 'wtf-rel'; $script:u = New-FakeRelease $rel
            $script:key = "Software\wintelefluxana-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            $script:get = New-TestGet $dir $key
            New-EarlierSetup $dir
            function Set-Package([string]$Folder, [switch]$WithoutFolder) {
                if (-not $WithoutFolder) { [void][IO.Directory]::CreateDirectory($Folder); [IO.File]::WriteAllText("$Folder\install.ps1", 'package') }
                $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($key); $k.SetValue('InstallFolder', "$Folder\"); $k.SetValue('Version', '1.14.0'); $k.Dispose()
            }
        }
        AfterEach { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($key, $false); Remove-Item -LiteralPath $dir, $rel -Recurse -Force -ErrorAction SilentlyContinue }
        It 'as a Windows Installer package: <what> stops before downloading or changing anything (needs admin)' -Skip:(-not $isAdminDiscovery) -TestCases @(
            @{ what = 'an install'; opt = @{}; dest = 'pf\setup'; rx = '*Nothing was downloaded or changed*releases*' }
            @{ what = '-Uninstall'; opt = @{ Uninstall = $true }; dest = 'pf\setup'; rx = '*Settings > Apps > Installed apps*' }
            @{ what = '-DownloadOnly over the setup folder'; opt = @{ DownloadOnly = $true }; dest = 'pf\setup'; rx = '*pass -Destination with another folder*' }
            @{ what = '-DownloadOnly into the package''s folder'; opt = @{ DownloadOnly = $true }; dest = 'pf\wintelefluxana-setup'; rx = '*belongs to the package*' }
        ) {
            Set-Package "$dir\pf\wintelefluxana-setup"
            # A release address that does not exist: reaching the download would fail with another message.
            { & $get -Version 9.9.9 -BaseUrl 'file:///C:/no-such-release' -Destination "$dir\$dest" @opt 6>$null } | Should -Throw $rx
            [IO.File]::ReadAllText("$dir\pf\setup\install.ps1") | Should -Be 'earlier'
            [IO.File]::ReadAllText("$dir\pf\wintelefluxana-setup\install.ps1") | Should -Be 'package'
            @(Get-ChildItem "$dir\pf").Count | Should -Be 2
        }
        It 'as a Windows Installer package: -DownloadOnly to a folder of your own still works' {
            Set-Package "$dir\pf\wintelefluxana-setup"
            & $get -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$dir\mine" 6>$null
            [IO.File]::ReadAllText("$dir\mine\VERSION").Trim() | Should -Be '9.9.9'
        }
        It 'a record left by a package whose folder is gone does not block it' {
            Set-Package "$dir\pf\wintelefluxana-setup" -WithoutFolder
            & $get -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$dir\pf\setup" 6>$null
            [IO.File]::ReadAllText("$dir\pf\setup\VERSION").Trim() | Should -Be '9.9.9'
        }
        It 'of a newer version: <what> stops before downloading or changing anything (needs admin)' -Skip:(-not $isAdminDiscovery) -TestCases @(
            @{ what = 'an install'; opt = @{}; rx = '*uninstall first (the local history is kept)*' }
            @{ what = '-Uninstall'; opt = @{ Uninstall = $true }; rx = '*with -Version 10.0.0*' }
            @{ what = '-DownloadOnly over the setup folder'; opt = @{ DownloadOnly = $true }; rx = '*pass -Destination with another folder*' }
        ) {
            New-ManifestFile $dir '10.0.0'      # newer than 9.9.9 as a version, older as text
            { & $get -Version 9.9.9 -BaseUrl 'file:///C:/no-such-release' -Destination "$dir\pf\setup" @opt 6>$null } | Should -Throw $rx
            [IO.File]::ReadAllText("$dir\pf\setup\install.ps1") | Should -Be 'earlier'
        }
        It 'of a newer version: -DownloadOnly to a folder of your own, and of an older or the same version: go on' {
            New-ManifestFile $dir '10.0.0'
            & $get -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$dir\mine" 6>$null
            Test-Path "$dir\mine\install.ps1" | Should -BeTrue
            foreach ($v in '9.9.8', '9.9.9') {
                New-ManifestFile $dir $v
                & $get -Version 9.9.9 -BaseUrl $u -DownloadOnly -Destination "$dir\pf\setup" 6>$null
                [IO.File]::ReadAllText("$dir\pf\setup\VERSION").Trim() | Should -Be '9.9.9'
            }
        }
        It '-Uninstall: the setup folder goes only when the install is gone (<case>) (needs admin)' -Skip:(-not $isAdminDiscovery) -TestCases @(
            @{ case = 'removed'; code = 0; removes = $true; stays = $false }
            @{ case = 'cancelled'; code = 3; removes = $false; stays = $true }
            @{ case = '-WhatIf or -KeepFiles: exit 0 with the install still there'; code = 0; removes = $false; stays = $true }
            @{ case = 'failed'; code = 1; removes = $false; stays = $true }
        ) {
            New-ManifestFile $dir '9.9.9'
            # A stand-in for uninstall.ps1, in the fake release.
            Remove-Item "$rel\*.zip*"
            [IO.File]::WriteAllText("$rel\pkg\wintelefluxana\uninstall.ps1", "param([switch]`$KeepFiles)`n$(if ($removes) { "Remove-Item -LiteralPath '$dir\pd\install-manifest.json'" })`nexit $code")
            Compress-Archive -Path "$rel\pkg\wintelefluxana" -DestinationPath "$rel\wintelefluxana-9.9.9.zip"
            [IO.File]::WriteAllText("$rel\wintelefluxana-9.9.9.zip.sha256", (Get-FileHash "$rel\wintelefluxana-9.9.9.zip" -Algorithm SHA256).Hash)
            $prot = New-AdminOnlyDirectory
            try {
                & $get -Version 9.9.9 -BaseUrl $u -Uninstall -Destination "$prot\inner\setup" 3>$null 6>$null
                $LASTEXITCODE | Should -Be $code
                Test-Path "$prot\inner\setup\uninstall.ps1" | Should -Be $stays
            } finally { Remove-Item -LiteralPath $prot -Recurse -Force }
        }
    }
    It 'starts Windows PowerShell by its full path in the Windows folder, not through PATH' {
        $getSrc | Should -Match "GetFolderPath\('System'\)\) 'WindowsPowerShell\\v1\.0\\powershell\.exe'"
        $getSrc | Should -Not -Match '(?m)^\s*&\s*powershell(\.exe)?\s'
    }
}
