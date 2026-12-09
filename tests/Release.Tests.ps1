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
        & $build -OutDir $o1 3>$null 6>$null | Out-Null
        & $build -OutDir $o2 3>$null 6>$null | Out-Null
        $z = @(Get-ChildItem $o1 -Filter 'wintelefluxana-*.zip')[0]
        $z.Name | Should -Be "wintelefluxana-$((Get-Content (Join-Path $PSScriptRoot '..\src\VERSION') -Raw).Trim()).zip"
        foreach ($n in $z.Name, 'wintelefluxana.zip', ($z.BaseName + '.sbom.cdx.json')) {
            (Get-FileHash (Join-Path $o1 $n)).Hash | Should -Be (Get-FileHash (Join-Path $o2 $n)).Hash -Because $n
        }
        (Get-FileHash (Join-Path $o1 'wintelefluxana.zip')).Hash | Should -Be (Get-FileHash $z.FullName).Hash
        (Get-Content (Join-Path $o1 'wintelefluxana.zip.sha256') -Raw) | Should -Match ('^' + (Get-FileHash $z.FullName).Hash.ToLower() + '  wintelefluxana\.zip')
    }
}

Describe 'Release SBOM (CycloneDX 1.5)' {
    BeforeAll {
        $o = Join-Path $TestDrive 'sbom'
        & (Join-Path $PSScriptRoot '..\tools\Build-Release.ps1') -OutDir $o 3>$null 6>$null | Out-Null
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
param([switch]$Local, [switch]$GrafanaAnonymous, [string]$InfluxUrl, [string]$Database, [int]$RetentionDays)
[IO.File]::WriteAllText((Join-Path $PSScriptRoot 'args.json'), (@{ Local = [bool]$Local; GrafanaAnonymous = [bool]$GrafanaAnonymous
    AnonGiven = $PSBoundParameters.ContainsKey('GrafanaAnonymous'); InfluxUrl = $InfluxUrl; Database = $Database; RetentionDays = $RetentionDays } | ConvertTo-Json))
exit 7
'@)
            $zip = Join-Path $Dir 'wintelefluxana-9.9.9.zip'
            Compress-Archive -Path (Join-Path $Dir 'pkg\wintelefluxana') -DestinationPath $zip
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
    It 'passes installer options through unchanged, including -Switch:$false and quotes (needs admin)' -Skip:(-not $isAdminDiscovery) {
        $fake = (New-TestDirectory 'wtf-get'); $u = New-FakeRelease $fake
        & ([scriptblock]::Create($getSrc)) -Version 9.9.9 -BaseUrl $u -Destination "$fake\setup" -Local -GrafanaAnonymous:$false -InfluxUrl 'http://a b:8086' -Database "it's" -RetentionDays 30 3>$null 6>$null
        $a = Get-Content "$fake\setup\args.json" -Raw | ConvertFrom-Json
        $a.Local | Should -BeTrue; $a.AnonGiven | Should -BeTrue; $a.GrafanaAnonymous | Should -BeFalse
        $a.InfluxUrl | Should -Be 'http://a b:8086'; $a.Database | Should -Be "it's"; $a.RetentionDays | Should -Be 30
        $LASTEXITCODE | Should -Be 7     # the installer's exit code is kept
    }
}
