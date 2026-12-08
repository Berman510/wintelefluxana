# Release decisions: ordering, retries and partial publication (tools/Release.psm1). Synthetic data.
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '..\tools\Release.psm1') -Force
    # History on master: a <- b <- c <- d (d newest). IsAncestor(x, y): x is an ancestor of y (or equal).
    $script:order = @{ a = 1; b = 2; c = 3; d = 4 }
    $script:anc = { param($x, $y) $script:order[$x] -le $script:order[$y] }
    $script:assets = @{ 'wintelefluxana-2026.12.08.5.zip' = 'aa'; 'wintelefluxana.zip' = 'aa'; 'wintelefluxana.zip.sha256' = 'bb' }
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

Describe 'Release ordering (latest is decided by ancestry, not completion order)' {
    It 'marks the first release latest' { Test-ShouldBeLatest -Sha c -Releases @() -IsAncestor $anc | Should -BeTrue }
    It 'marks a newer commit latest after an older one' {
        Test-ShouldBeLatest -Sha d -Releases @([pscustomobject]@{ Tag = 'v2026.12.08.3'; Sha = 'c'; IsDraft = $false }) -IsAncestor $anc | Should -BeTrue
    }
    It 'does not mark an older commit latest when its CI finishes after a newer one' {
        $rel = @([pscustomobject]@{ Tag = 'v2026.12.08.4'; Sha = 'd'; IsDraft = $false })
        Test-ShouldBeLatest -Sha c -Releases $rel -IsAncestor $anc | Should -BeFalse
    }
    It 'ignores drafts (an unfinished newer release does not block latest)' {
        $rel = @([pscustomobject]@{ Tag = 'v2026.12.08.4'; Sha = 'd'; IsDraft = $true })
        Test-ShouldBeLatest -Sha c -Releases $rel -IsAncestor $anc | Should -BeTrue
    }
    It 'picks the newest released ancestor as "previous", even with several the same UTC day' {
        $rel = @(
            [pscustomobject]@{ Tag = 'v2026.12.08.2'; Sha = 'a'; IsDraft = $false }
            [pscustomobject]@{ Tag = 'v2026.12.08.10'; Sha = 'b'; IsDraft = $false }   # .10 > .2 numerically
            [pscustomobject]@{ Tag = 'v2026.12.08.12'; Sha = 'd'; IsDraft = $false }   # newer commit: not an ancestor of c
        )
        (Select-PreviousRelease -Sha c -Releases $rel -IsAncestor $anc).Tag | Should -Be 'v2026.12.08.10'
    }
    It 'orders versions numerically across days' {
        (ConvertTo-ReleaseVersion 'v2026.12.09.1') | Should -BeGreaterThan (ConvertTo-ReleaseVersion 'v2026.12.08.99')
        ConvertTo-ReleaseVersion 'v1.2.3' | Should -BeNullOrEmpty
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
        $r.Upload | Should -Be @('wintelefluxana-2026.12.08.5.zip', 'wintelefluxana.zip.sha256')
    }
    It 'does nothing for a retried workflow when the release is complete' {
        (Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $assets.Clone() } -Sha c).Action | Should -Be 'complete'
    }
    It 'adds missing assets to a published release without replacing existing ones' {
        $part = @{ 'wintelefluxana-2026.12.08.5.zip' = 'aa' }
        $r = Get-ReleaseAction -Local $assets -Remote @{ IsDraft = $false; Sha = 'c'; Assets = $part } -Sha c
        $r.Action | Should -Be 'repair'; $r.Upload | Should -Not -Contain 'wintelefluxana-2026.12.08.5.zip'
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

Describe 'Release build is reproducible' {
    It 'builds identical ZIP and SBOM bytes twice from the same commit, with the stable asset equal to the versioned one' {
        $o1 = Join-Path $TestDrive 'r1'; $o2 = Join-Path $TestDrive 'r2'
        $build = Join-Path $PSScriptRoot '..\tools\Build-Release.ps1'
        & $build -BuildNumber 7 -OutDir $o1 3>$null 6>$null | Out-Null
        & $build -BuildNumber 7 -OutDir $o2 3>$null 6>$null | Out-Null
        $z = @(Get-ChildItem $o1 -Filter 'wintelefluxana-*.zip')[0]
        $z.Name | Should -Match '^wintelefluxana-\d{4}\.\d{2}\.\d{2}\.7\.zip$'
        foreach ($n in $z.Name, 'wintelefluxana.zip', ($z.BaseName + '.sbom.cdx.json')) {
            (Get-FileHash (Join-Path $o1 $n)).Hash | Should -Be (Get-FileHash (Join-Path $o2 $n)).Hash -Because $n
        }
        (Get-FileHash (Join-Path $o1 'wintelefluxana.zip')).Hash | Should -Be (Get-FileHash $z.FullName).Hash
        (Get-Content (Join-Path $o1 'wintelefluxana.zip.sha256') -Raw) | Should -Match ('^' + (Get-FileHash $z.FullName).Hash.ToLower() + '  wintelefluxana\.zip')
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