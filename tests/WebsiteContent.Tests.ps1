# Website content contract (tools/WebsiteContent.psm1, docs/website-content.md): every check catches what it is
# for, and the export is deterministic, complete and holds nothing but the allowed files.
BeforeDiscovery {
    $script:hasSchemaCheck = [bool](Get-Command Test-Json -ErrorAction SilentlyContinue) -and (Get-Command Test-Json).Parameters.ContainsKey('SchemaFile')
}
BeforeAll {
    $ErrorActionPreference = 'Stop'
    Import-Module (Join-Path $PSScriptRoot '..\tools\WebsiteContent.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\tools\Release.psm1') -Force
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    $script:repo = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:utf8 = New-Object Text.UTF8Encoding $false

    # A throwaway copy of this checkout (with its uncommitted changes) to break things in.
    # Committed there, so its own clones (below) have every file too.
    $script:copy = Join-Path $TestDrive 'repo'
    $script:git = @('-c', 'gc.auto=0', '-c', 'core.fsmonitor=false', '-c', 'core.autocrlf=false', '-c', 'user.name=wtf-test', '-c', 'user.email=wtf-test@example.invalid', '-c', 'commit.gpgsign=false')
    $ErrorActionPreference = 'Continue'      # git writes progress and line-end notes to stderr
    & git @git clone -q --shared $repo $copy 2>$null
    $files = @(& git -C $repo diff --name-only HEAD 2>$null) + @(& git -C $repo ls-files --others --exclude-standard 2>$null)
    $ErrorActionPreference = 'Stop'
    foreach ($f in $files) {
        $src = Join-Path $repo $f
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            $dst = Join-Path $copy $f; $null = New-Item -ItemType Directory -Force -Path (Split-Path $dst)
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
    }
    $ErrorActionPreference = 'Continue'
    & git -C $copy @git add -A 2>$null
    & git -C $copy @git commit -q --allow-empty -m 'test copy' 2>$null
    $ErrorActionPreference = 'Stop'
    $script:contentPath = Join-Path $copy 'website\content.json'
    $script:original = [IO.File]::ReadAllText($contentPath)

    function Edit-Content([scriptblock]$Change) {
        # Applies $Change to the parsed content.json of the copy and writes it back.
        $c = $script:original | ConvertFrom-Json
        & $Change $c
        [IO.File]::WriteAllText($script:contentPath, ($c | ConvertTo-Json -Depth 20), $script:utf8)
    }
    # All problems as one text, so a test can look for the one it expects among others.
    function Get-Problem { @(Test-WebsiteContent -Repo $script:copy) -join "`n" }
}
AfterAll {
    # git makes its object files read-only, which TestDrive's own cleanup cannot delete.
    foreach ($d in @(Get-ChildItem $TestDrive -Directory -ErrorAction SilentlyContinue)) {
        Get-ChildItem $d.FullName -Recurse -Force -File -ErrorAction SilentlyContinue | ForEach-Object { $_.Attributes = 'Normal' }
        Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}
Describe 'Website content agrees with this repository' {
    It 'has no problems in this checkout' {
        @(Test-WebsiteContent -Repo $repo -Schema) | Should -BeNullOrEmpty
    }
    It 'names every screenshot in docs/images, so none ships without a review record' {
        $c = [IO.File]::ReadAllText((Join-Path $repo 'website\content.json')) | ConvertFrom-Json
        $listed = @($c.screenshots.file | Sort-Object)
        $onDisk = @(Get-ChildItem (Join-Path $repo 'docs\images') -Filter *.png | ForEach-Object { "docs/images/$($_.Name)" } | Sort-Object)
        $listed | Should -Be $onDisk
    }
    It 'claims no owner approval that was not given' {
        $c = [IO.File]::ReadAllText((Join-Path $repo 'website\content.json')) | ConvertFrom-Json
        foreach ($s in $c.screenshots) { if ($s.review.owner.status -eq 'approved') { $s.review.owner.date | Should -Match '^\d{4}-\d{2}-\d{2}$' } }
    }
}

Describe 'Each check catches what it is for' {
    AfterEach { [IO.File]::WriteAllText($script:contentPath, $script:original, $script:utf8) }
    It 'starts from a consistent copy' { Get-Problem | Should -BeNullOrEmpty }
    It 'reports a quote that is not in its file' {
        Edit-Content { param($c) $c.requirements[0].source.quote = 'Windows 95 or later' }
        Get-Problem | Should -Match 'requirements\[0\]\.source: not found in README\.md'
    }
    It 'accepts a quote that differs only in line wrapping and spacing' {
        Edit-Content { param($c) $c.requirements[0].source.quote = $c.requirements[0].source.quote.Replace(' ', "`n   ") }
        Get-Problem | Should -BeNullOrEmpty
    }
    It 'reports a quote from a file claims may not quote' {
        Edit-Content { param($c) $c.requirements[0].source.file = 'tests/WebsiteContent.Tests.ps1' }
        Get-Problem | Should -Match 'is not a file claims may quote'
    }
    It 'reports a default that differs from the script parameter' {
        Edit-Content { param($c) ($c.defaults | Where-Object id -eq 'retention').value = '31' }
        Get-Problem | Should -Match "defaults\.retention: src/install\.ps1 -RetentionDays defaults to '30', content says '31'"
    }
    It 'reports a default for a parameter that does not exist' {
        Edit-Content { param($c) ($c.defaults | Where-Object id -eq 'interval').parameter = '-SampleRate' }
        Get-Problem | Should -Match 'has no parameter -SampleRate'
    }
    It 'reports a command passing a parameter the script does not have' {
        Edit-Content { param($c) $m = $c.commands | Where-Object id -eq 'uninstall-whatif'; $m.text = '.\uninstall.ps1 -WhatIf -Everything' }
        Get-Problem | Should -Match 'commands\.uninstall-whatif: uninstall\.ps1 has no parameter -Everything'
    }
    It 'accepts get.ps1 options and the installer options it passes on' {
        Get-CommandParameterProblem -Command '& $get -Upgrade -Version 1.2.3' -ScriptPath (Join-Path $repo 'src\install.ps1') -Id t | Should -BeNullOrEmpty
        Get-CommandParameterProblem -Command '& $get -Upgrade -Nope' -ScriptPath (Join-Path $repo 'src\install.ps1') -Id t | Should -Match 'no parameter -Nope'
    }
    It 'reports a command its quoted doc does not contain' {
        Edit-Content { param($c) ($c.commands | Where-Object id -eq 'uninstall-defaults').text = '.\uninstall.ps1 -RemoveData' }
        Get-Problem | Should -Match 'commands\.uninstall-defaults: the quoted source does not contain the command text'
    }
    It 'reports a tray menu name the tray does not show' {
        Edit-Content { param($c) ($c.trayMenu | Where-Object id -eq 'settings').label = 'Preferences...' }
        Get-Problem | Should -Match "no menu item 'Preferences\.\.\.'"
    }
    It 'reports a tray submenu item the tray does not show' {
        Edit-Content { param($c) ($c.trayMenu | Where-Object id -eq 'export').items = @('Last hour...') }
        Get-Problem | Should -Match "no submenu item 'Last hour\.\.\.'"
    }
    It 'reports a wizard choice the wizard does not offer' {
        Edit-Content { param($c) ($c.installPaths | Where-Object id -eq 'local').wizardDescription = 'recommended' }
        $p = Get-Problem
        $p | Should -Match "installPaths\.local: the wizard shows no option"
        $p | Should -Match "installPaths\.local: the setup window shows no option"
    }
    It 'reports a pinned version that is not the pinned version' {
        Edit-Content { param($c) (($c.platforms | Where-Object id -eq 'windows').pinned | Where-Object dependency -eq 'grafana').version = '9.0.0' }
        Get-Problem | Should -Match 'platforms\.windows: grafana is pinned at .+, content says 9\.0\.0'
    }
    It 'reports a screenshot whose bytes changed since its review' {
        $png = Join-Path $copy 'docs\images\cpu.png'; $keep = [IO.File]::ReadAllBytes($png)
        try {
            [IO.File]::WriteAllBytes($png, $keep + [byte[]]@(0))
            Get-Problem | Should -Match 'docs/images/cpu\.png changed since its review'
        } finally { [IO.File]::WriteAllBytes($png, $keep) }
    }
    It 'reports a screenshot outside docs/images' {
        Edit-Content { param($c) $c.screenshots[0].file = 'src/icon.png' }
        Get-Problem | Should -Match 'is not a tracked docs/images PNG'
    }
    It 'reports a docs link to a heading that does not exist' {
        Edit-Content { param($c) $c.capabilities[0].docs = 'docs/features.md#no-such-section' }
        Get-Problem | Should -Match 'docs/features\.md#no-such-section: no heading with that anchor'
    }
    It 'reports a doc that may not be exported' {
        Edit-Content { param($c) $c.docs += [pscustomobject]@{ path = 'src/install.ps1'; title = 'x' } }
        Get-Problem | Should -Match 'docs: src/install\.ps1 is not an exportable tracked doc'
    }
    It 'reports a guide that is not in the website''s Documentation section, and one that is listed twice' {
        Edit-Content { param($c) $c.docs = @($c.docs | Where-Object path -ne 'docs/alerting.md') }
        Get-Problem | Should -Match 'docs: docs/alerting\.md is not on the website'
        Edit-Content { param($c) ($c.docs | Where-Object path -eq 'docs/tray.md').PSObject.Properties.Remove('site') }
        Get-Problem | Should -Match 'docs: docs/tray\.md is not on the website'
        Edit-Content { param($c) $c.docs += $c.docs[2] }
        Get-Problem | Should -Match 'docs: docs/installation\.md is listed 2 times'
    }
    It 'reports a page of the website that is meant for developers' {
        Edit-Content { param($c) $c.docs += [pscustomobject]@{ path = 'docs/development.md'; title = 'x'; site = [pscustomobject]@{ group = 'Use'; description = 'x' } } }
        Get-Problem | Should -Match 'docs/development\.md is both'
    }
    It 'reports a website link to anything but the docs or this repository' {
        Edit-Content { param($c) $c.roadmap.next[0].text = 'See [the site](/get-started.html#upgrade).' }
        Get-Problem | Should -Match 'roadmap\.next\[0\]: link target /get-started\.html#upgrade is not a doc or this repository'
    }
    It 'reports a website link to a docs heading that does not exist' {
        Edit-Content { param($c) $c.compatibility.pc[0].notes = 'See [setup](docs/installation.md#nowhere).' }
        Get-Problem | Should -Match 'compatibility\.pc\[0\]\.notes: docs/installation\.md#nowhere has no heading'
    }
    It 'accepts bold, code and links to docs and this repository' {
        Edit-Content { param($c) $c.roadmap.later[0].text = '**Bold** and `code`, [docs](docs/installation.md#uninstall) and [repo](https://github.com/Berman510/wintelefluxana/releases).' }
        Get-Problem | Should -BeNullOrEmpty
    }
    It 'reports stray markup, line breaks and raw HTML in website text' {
        Edit-Content { param($c) $c.roadmap.recent[0].text = 'Half **bold'; $c.roadmap.recent[1].text = "two`nlines"; $c.compatibility.stack[0].label = '<b>ok</b>' }
        $p = Get-Problem
        $p | Should -Match 'roadmap\.recent\[0\]: unbalanced or stray markup'
        $p | Should -Match 'roadmap\.recent\[1\]: control or direction characters'
        $p | Should -Match 'compatibility\.stack\[0\]\.label: raw HTML'
    }
    It 'reports an id used twice' {
        Edit-Content { param($c) $c.commands[1].id = $c.commands[0].id }
        Get-Problem | Should -Match "commands: id 'one-liner' is used 2 times"
    }
    It 'refuses a content schema it does not know' {
        Edit-Content { param($c) $c.schema = 2 }
        Get-Problem | Should -Match 'schema is 2'
    }
    It 'reports a field the schema does not define (PowerShell 7)' -Skip:(-not $hasSchemaCheck) {
        Edit-Content { param($c) $c | Add-Member -NotePropertyName releaseDate -NotePropertyValue '2026-01-01' }
        @(Test-WebsiteContent -Repo $copy -Schema) -join "`n" | Should -Match '(?m)^schema: '
    }
    It 'finds GitHub heading anchors as GitHub makes them' {
        Get-GitHubAnchor 'What has been verified, and how' | Should -Be 'what-has-been-verified-and-how'
        Get-GitHubAnchor '2.0 plan' | Should -Be '20-plan'
        Get-GitHubAnchor 'website/content.json' | Should -Be 'websitecontentjson'
    }
}

Describe 'Website content export' {
    AfterEach { [IO.File]::WriteAllText($script:contentPath, $script:original, $script:utf8) }
    BeforeAll {
        $script:commit = 'a' * 40
        $script:o1 = Join-Path $TestDrive 'w1'; $script:o2 = Join-Path $TestDrive 'w2'
        $script:e1 = Export-WebsiteContent -Repo $copy -OutDir $o1 -Version 9.8.7 -Commit $commit
        $script:e2 = Export-WebsiteContent -Repo $copy -OutDir $o2 -Version 9.8.7 -Commit $commit
        $script:manifest = [IO.File]::ReadAllText($e1.Manifest) | ConvertFrom-Json
        $script:entries = @{}
        $z = [IO.Compression.ZipFile]::OpenRead($e1.Zip)
        try {
            foreach ($e in $z.Entries) {
                $ms = New-Object IO.MemoryStream; $s = $e.Open(); try { $s.CopyTo($ms) } finally { $s.Dispose() }
                $script:entries[$e.FullName] = $ms.ToArray()
            }
        } finally { $z.Dispose() }
    }
    It 'builds identical bytes twice' {
        (Get-FileHash $e1.Zip).Hash | Should -Be (Get-FileHash $e2.Zip).Hash
        [IO.File]::ReadAllText($e1.Manifest) | Should -Be ([IO.File]::ReadAllText($e2.Manifest))
    }
    It 'builds the same bytes from a checkout with CRLF line ends' {
        $crlf = Join-Path $TestDrive 'crlf'
        $ErrorActionPreference = 'Continue'
        & git @git clone -q --shared $copy $crlf 2>$null
        $ErrorActionPreference = 'Stop'
        foreach ($f in 'website/content.json', 'README.md', 'docs/installation.md') {
            $p = Join-Path $crlf $f
            [IO.File]::WriteAllText($p, ([IO.File]::ReadAllText($p).Replace("`r`n", "`n").Replace("`n", "`r`n")), $utf8)
        }
        $e3 = Export-WebsiteContent -Repo $crlf -OutDir (Join-Path $TestDrive 'w3') -Version 9.8.7 -Commit $commit
        $e3.Sha256 | Should -Be $e1.Sha256
    }
    It 'names the version, tag, commit and archive hash in its manifest' {
        $manifest.kind | Should -Be 'wintelefluxana-website-content'
        $manifest.appVersion | Should -Be '9.8.7'; $manifest.tag | Should -Be 'v9.8.7'
        $manifest.sourceCommit | Should -Be $commit
        $manifest.contentRevision | Should -Be 0 -Because "a release tag is revision 0"
        $manifest.archive.name | Should -Be 'website-content-9.8.7.zip'
        $manifest.archive.sha256 | Should -Be $e1.Sha256
        $manifest.archive.bytes | Should -Be (Get-Item $e1.Zip).Length
        [IO.File]::ReadAllText($e1.Sha256File) | Should -Be "$($e1.Sha256)  website-content-9.8.7.zip`n"
        $manifest.documentation.baseUrl | Should -Be 'https://github.com/Berman510/wintelefluxana/blob/v9.8.7/'
    }
    It 'lists exactly the files in the archive, each with its hash and size' {
        @($entries.Keys | Sort-Object) | Should -Be @($manifest.files.path | ForEach-Object { "website-content/$_" } | Sort-Object)
        foreach ($f in $manifest.files) {
            $b = $entries["website-content/$($f.path)"]
            $f.bytes | Should -Be $b.Length -Because $f.path
            $h = [Security.Cryptography.SHA256]::Create()
            (-join ($h.ComputeHash($b) | ForEach-Object { $_.ToString('x2') })) | Should -Be $f.sha256 -Because $f.path
            $h.Dispose()
        }
    }
    It 'holds only the content, its schema, derived values, docs and screenshots' {
        foreach ($k in $entries.Keys) {
            $k | Should -Match '^website-content/(content\.json|content\.schema\.json|derived\.json|README\.md|LICENSE|docs/[^/]+\.md|docs/images/[a-z0-9-]+\.png)$'
        }
        $entries.Keys | Should -Contain 'website-content/docs/images/cpu.png'
        $entries.Keys | Should -Contain 'website-content/docs/website-content.md'
    }
    It 'holds no secrets or local configuration' {
        foreach ($k in @($entries.Keys | Where-Object { $_ -notmatch '\.png$' })) {
            $t = $utf8.GetString($entries[$k])
            $t | Should -Not -Match '-----BEGIN [A-Z ]*PRIVATE KEY|ghp_[A-Za-z0-9]{20}|glsa_[A-Za-z0-9]{20}|AKIA[0-9A-Z]{16}' -Because $k
            $t | Should -Not -Match "`r" -Because "$k has LF line ends"
        }
    }
    It 'derives the version, downloads and pinned components instead of storing them' {
        $d = $utf8.GetString($entries['website-content/derived.json']) | ConvertFrom-Json
        $d.appVersion | Should -Be '9.8.7'
        $d.downloads.zip | Should -Be 'https://github.com/Berman510/wintelefluxana/releases/download/v9.8.7/wintelefluxana.zip'
        $deps = [IO.File]::ReadAllText((Join-Path $copy 'src\dependencies.json')) | ConvertFrom-Json
        @($d.pinnedComponents.name) | Should -Be @($deps.dependencies.PSObject.Properties.Name)
        ($d.pinnedComponents | Where-Object name -eq 'grafana').version | Should -Be $deps.dependencies.grafana.version
    }
    It 'records each screenshot with its provenance and review status' {
        @($manifest.screenshots).Count | Should -Be @(Get-ChildItem (Join-Path $copy 'docs\images') -Filter *.png).Count
        foreach ($s in $manifest.screenshots) {
            $s.provenance.kind | Should -BeIn 'owner-live-dashboard', 'test-data-dashboard', 'terminal-capture', 'app-window'
            $s.review.owner.status | Should -BeIn 'approved', 'pending'
            ($manifest.files | Where-Object path -eq $s.path).sha256 | Should -Be $s.sha256
        }
    }
    It 'refuses to export content that disagrees with the repository' {
        Edit-Content { param($c) ($c.defaults | Where-Object id -eq 'retention').value = '31' }
        { Export-WebsiteContent -Repo $copy -OutDir (Join-Path $TestDrive 'bad') -Version 9.8.7 -Commit $commit } | Should -Throw '*inconsistent*RetentionDays*'
    }
}

Describe 'Website content in the release' {
    It 'checks the rebuilt website content against the CI build' {
        $d = Join-Path $TestDrive 'ci'; $null = New-Item -ItemType Directory -Force $d
        $zip = 'ab' * 32; $web = 'cd' * 32
        [IO.File]::WriteAllText((Join-Path $d 'wintelefluxana-1.2.3.zip.sha256'), "$zip  wintelefluxana-1.2.3.zip`n")
        Test-ReleaseChecksum -ArtifactDir $d -Version 1.2.3 -ZipHash $zip -WebsiteZipHash $web | Should -Match 'no website-content-1\.2\.3\.zip\.sha256'
        [IO.File]::WriteAllText((Join-Path $d 'website-content-1.2.3.zip.sha256'), "$web  website-content-1.2.3.zip`n")
        Test-ReleaseChecksum -ArtifactDir $d -Version 1.2.3 -ZipHash $zip -WebsiteZipHash $web | Should -BeNullOrEmpty
        Test-ReleaseChecksum -ArtifactDir $d -Version 1.2.3 -ZipHash $zip -WebsiteZipHash ('ef' * 32) | Should -Match 'rebuilt website content .+ differs'
    }
    It 'publishes, uploads for comparison and attests the website assets' {
        $pub = [IO.File]::ReadAllText((Join-Path $repo 'tools\Publish-Release.ps1'))
        # What it uploads and compares is one list, for every version (Get-ReleaseAssetName).
        $pub | Should -Match ([regex]::Escape('$names = @(Get-ReleaseAssetName $version -WithoutMsi)'))
        $pub | Should -Match ([regex]::Escape('foreach ($n in $names) { $local[$n] ='))
        foreach ($v in '1.13.2', '1.14.0') { foreach ($n in "website-content-$v.zip", "website-content-$v.zip.sha256", "website-content-$v.manifest.json") { @(Get-ReleaseAssetName $v -WithoutMsi) | Should -Contain $n } }
        $pub | Should -Match '-WebsiteZipHash \$webHash'
        $rel = [IO.File]::ReadAllText((Join-Path $repo '.github\workflows\release.yml'))
        $rel | Should -Match 'dist/website-content-\*\.zip\r?\n'
        $rel | Should -Match 'dist/website-content-\*\.manifest\.json'
        [IO.File]::ReadAllText((Join-Path $repo '.github\workflows\ci.yml')) | Should -Match 'dist/website-content-\*\.zip\.sha256'
    }
}
