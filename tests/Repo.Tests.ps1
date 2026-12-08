# Repository consistency: documentation links, JSON artifacts, pinned dependencies, generated dashboards.
BeforeDiscovery {
    $repo = Split-Path -Parent $PSScriptRoot
    $script:MdFiles = @(Get-ChildItem $repo -Recurse -Filter *.md -File | Where-Object FullName -notmatch '\\(output|\.git|node_modules)\\' |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repo.Length + 1) } })
    $script:JsonFiles = @(Get-ChildItem $repo -Recurse -Filter *.json -File | Where-Object FullName -notmatch '\\(output|\.git)\\' |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repo.Length + 1) } })
    $script:Profiles = @(Get-ChildItem (Join-Path $repo 'tests\fixtures\profiles') -Filter *.json | ForEach-Object { @{ Path = $_.FullName; Name = $_.Name } })
}
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    function Get-Slug([string]$heading) {
        # GitHub's anchor rule: lower case, drop punctuation except - and _, spaces to -.
        $h = ($heading.Trim() -replace '`', '').ToLowerInvariant()
        $h = [regex]::Replace($h, '[^\p{L}\p{Nd}\s_-]', '')
        $h -replace '\s', '-'
    }
    function Get-Anchors([string]$path) {
        $inCode = $false; $seen = @{}
        foreach ($line in Get-Content -LiteralPath $path -Encoding UTF8) {
            if ($line -match '^\s*```') { $inCode = -not $inCode; continue }
            if ($inCode -or $line -notmatch '^#{1,6}\s+(.+?)\s*#*$') { continue }
            $s = Get-Slug $Matches[1]
            if ($seen.ContainsKey($s)) { $seen[$s]++; "$s-$($seen[$s])" } else { $seen[$s] = 0; $s }
        }
    }
}

Describe 'Documentation links' {
    It '<Name>: every relative link and anchor resolves' -TestCases $script:MdFiles {
        param($Path, $Name)
        $text = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        $text = [regex]::Replace($text, '(?ms)^\s*```.*?^\s*```', '')     # links inside code blocks are examples
        $broken = foreach ($m in [regex]::Matches($text, '\]\(([^)\s]+)\)')) {
            $target = $m.Groups[1].Value
            if ($target -match '^(https?|mailto):') { continue }
            $file, $anchor = $target -split '#', 2
            $resolved = if ($file) { Join-Path (Split-Path -Parent $Path) $file } else { $Path }
            if (-not (Test-Path -LiteralPath $resolved)) { "$target (missing file)"; continue }
            if ($anchor -and $resolved -match '\.md$' -and (Test-Path -LiteralPath $resolved -PathType Leaf)) {
                if ($anchor -notin @(Get-Anchors $resolved)) { "$target (missing anchor)" }
            }
        }
        @($broken) | Should -BeNullOrEmpty
    }
}

Describe 'JSON artifacts' {
    It '<Name> parses' -TestCases $script:JsonFiles {
        param($Path)
        { Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json } | Should -Not -Throw
    }
}

Describe 'Pinned dependencies' {
    BeforeAll { $script:Deps = Get-Content (Join-Path $script:Repo 'dependencies.json') -Raw | ConvertFrom-Json }
    It 'every download is https, versioned in its URL and pinned by SHA-256' {
        foreach ($p in $script:Deps.dependencies.PSObject.Properties) {
            $d = $p.Value
            $d.url | Should -Match '^https://' -Because $p.Name
            $d.url | Should -Match ([regex]::Escape($d.version)) -Because $p.Name
            $d.sha256 | Should -Match '^[0-9A-Fa-f]{64}$' -Because $p.Name
            @($d.usedBy).Count | Should -BeGreaterThan 0 -Because $p.Name
        }
    }
    It 'container images in deploy/ match dependencies.json' {
        $images = @($script:Deps.containerImages.PSObject.Properties | Where-Object Name -NotLike '_*' | ForEach-Object Value)
        $used = @(Get-ChildItem (Join-Path $script:Repo 'deploy') -Recurse -Filter docker-compose.yml | Select-String '^\s*image:\s*(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value } | Sort-Object -Unique)
        $used.Count | Should -BeGreaterThan 0
        foreach ($u in $used) { $images | Should -Contain $u }
    }
}

Describe 'Generated dashboard' {
    It 'from <Name>: unique panel ids, valid layout, every query bound to the datasource variable' -TestCases $script:Profiles {
        param($Path)
        $out = Join-Path ([IO.Path]::GetTempPath()) ("wtf-dash-" + [guid]::NewGuid().ToString('N') + '.json')
        try {
            & (Join-Path $script:Repo 'scripts\New-Dashboard.ps1') -ProfilePath $Path -OutFile $out -WireView 6>$null | Out-Null
            $d = Get-Content -LiteralPath $out -Raw -Encoding UTF8 | ConvertFrom-Json
            $panels = @($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } })
            $ids = @($panels | ForEach-Object id)
            ($ids | Group-Object | Where-Object Count -GT 1) | Should -BeNullOrEmpty
            foreach ($p in $panels) {
                ($p.gridPos.x + $p.gridPos.w) | Should -BeLessOrEqual 24 -Because "panel $($p.id)"
                if ($p.PSObject.Properties['targets']) {
                    foreach ($t in $p.targets) {
                        $t.datasource.uid | Should -Be '${ds}' -Because "panel $($p.id)"
                        # Every query follows the time picker, except freshness checks that deliberately look at the last minutes.
                        $t.query | Should -Match '\$timeFilter|time > now\(\) - \d+[smhd]\b' -Because "panel $($p.id) must be time-bounded"
                    }
                }
            }
            $d.uid | Should -Not -BeNullOrEmpty
        } finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
    }
}
