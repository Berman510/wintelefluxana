# Repository consistency: documentation links, JSON artifacts, pinned dependencies, generated dashboards.
BeforeDiscovery {
    $repo = Split-Path -Parent $PSScriptRoot
    $script:MdFiles = @(Get-ChildItem $repo -Recurse -Filter *.md -File | Where-Object FullName -notmatch '\\(output|\.git|node_modules)\\' |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repo.Length + 1) } })
    $script:JsonFiles = @(Get-ChildItem $repo -Recurse -Filter *.json -File | Where-Object FullName -notmatch '\\(output|\.git|bin|obj|node_modules)\\' |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repo.Length + 1) } })
    $script:Profiles = @(Get-ChildItem (Join-Path $repo 'tests\fixtures\profiles') -Filter *.json | ForEach-Object { @{ Path = $_.FullName; Name = $_.Name } })
    $script:PsFiles = @(Get-ChildItem $repo -Recurse -Include *.ps1, *.psm1, *.psd1 -File | Where-Object FullName -notmatch '\\(output|\.git|node_modules)\\' |
        ForEach-Object { @{ Path = $_.FullName; Name = $_.FullName.Substring($repo.Length + 1) } })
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

Describe 'PowerShell files parse' {
    # A script that does not parse fails only when it runs (as "$version:" in a string did once), so check them all.
    It '<Name> has no parse errors' -ForEach $script:PsFiles {
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
        @($errors | ForEach-Object { "line $($_.Extent.StartLineNumber): $($_.Message)" }) | Should -BeNullOrEmpty
    }
}

Describe 'Module exports' {
    # A function a module defines but does not export works in its own tests (they run in the module) and
    # fails only when a script calls it: install.ps1 called Get-CollectorFolderPath that way once.
    It 'every module function the scripts in src call is exported' {
        $parse = { param($f) $e = $null; [Management.Automation.Language.Parser]::ParseFile($f, [ref]$null, [ref]$e) }
        $hidden = @{}
        foreach ($m in Get-ChildItem (Join-Path $script:Repo 'src\scripts') -Filter *.psm1) {
            $exported = @((Import-Module $m.FullName -Force -PassThru -DisableNameChecking).ExportedFunctions.Keys)
            foreach ($fn in (& $parse $m.FullName).FindAll({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] -and $a.Parent -isnot [Management.Automation.Language.FunctionDefinitionAst] }, $false)) {
                if ($exported -notcontains $fn.Name) { $hidden[$fn.Name] = $m.Name }
            }
        }
        $calls = foreach ($s in Get-ChildItem (Join-Path $script:Repo 'src') -Recurse -Include *.ps1 -File) {
            $defined = @((& $parse $s.FullName).FindAll({ param($a) $a -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object Name)
            foreach ($c in (& $parse $s.FullName).FindAll({ param($a) $a -is [Management.Automation.Language.CommandAst] }, $true)) {
                $n = $c.GetCommandName()
                if ($n -and $hidden.ContainsKey($n) -and $defined -notcontains $n) { "$($s.Name) calls $n, which $($hidden[$n]) does not export" }
            }
        }
        @($calls | Sort-Object -Unique) | Should -BeNullOrEmpty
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
        # An empty key (npm's lock file names its root package "") is valid JSON that ConvertFrom-Json refuses without -AsHashtable.
        { (Get-Content -LiteralPath $Path -Raw -Encoding UTF8) -replace '""(\s*):', '"_"$1:' | ConvertFrom-Json } | Should -Not -Throw
    }
}

Describe 'Pinned dependencies' {
    BeforeAll { $script:Deps = Get-Content (Join-Path $script:Repo 'src\dependencies.json') -Raw | ConvertFrom-Json }
    It 'every download is https, versioned in its URL and pinned by SHA-256' {
        foreach ($p in $script:Deps.dependencies.PSObject.Properties) {
            $d = $p.Value
            $d.url | Should -Match '^https://' -Because $p.Name
            $d.url | Should -Match ([regex]::Escape($d.version)) -Because $p.Name
            $d.sha256 | Should -Match '^[0-9A-Fa-f]{64}$' -Because $p.Name
            @($d.usedBy).Count | Should -BeGreaterThan 0 -Because $p.Name
        }
    }
    It 'the Grafana transformation check runs Grafana''s own code at the version shipped, from its lock file' {
        # tests/grafana-data: @grafana/data applies the transition dashboards' transformations in the integration test.
        $pkg = Get-Content (Join-Path $script:Repo 'tests\grafana-data\package.json') -Raw | ConvertFrom-Json
        # Read as text: the lock file's root entry has an empty name, which ConvertFrom-Json in Windows PowerShell refuses.
        $lock = Get-Content (Join-Path $script:Repo 'tests\grafana-data\package-lock.json') -Raw
        $pkg.dependencies.'@grafana/data' | Should -BeExactly $script:Deps.dependencies.grafana.version
        $lock | Should -Match ('"node_modules/@grafana/data": \{\s*"version": "' + [regex]::Escape($script:Deps.dependencies.grafana.version) + '"')
        $resolved = @([regex]::Matches($lock, '"resolved": "([^"]+)"') | ForEach-Object { $_.Groups[1].Value })
        $resolved.Count | Should -BeGreaterThan 100
        @($resolved | Where-Object { $_ -notmatch '^https://registry\.npmjs\.org/' }) | Should -BeNullOrEmpty
        ([regex]::Matches($lock, '"integrity": "sha512-')).Count | Should -Be $resolved.Count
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
            & (Join-Path $script:Repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $Path -OutFile $out -WireView 6>$null | Out-Null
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
                        # Grafana 13 sends $__range* to InfluxDB unexpanded ("missing parameter: __range_s"): only use
                        # what its InfluxQL backend expands ($timeFilter, $__interval) and the dashboard's own variables.
                        $t.query | Should -Not -Match '\$__range' -Because "panel $($p.id)"
                    }
                }
            }
            $d.uid | Should -Not -BeNullOrEmpty
        } finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
    }
}

Describe 'Generated case display dashboard' {
    BeforeAll {
        function New-Case([string]$Path, [string]$Shape, [string[]]$Tiles) {
            $out = Join-Path ([IO.Path]::GetTempPath()) ("wtf-case-" + [guid]::NewGuid().ToString('N') + '.json')
            $a = @{ ProfilePath = $Path; OutFile = $out; Shape = $Shape; PresentMon = $true }; if ($Tiles) { $a.Tiles = $Tiles }
            try { & (Join-Path $script:Repo 'src\scripts\New-CaseDisplayDashboard.ps1') @a 6>$null | Out-Null; Get-Content -LiteralPath $out -Raw -Encoding UTF8 | ConvertFrom-Json }
            finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
        }
    }
    It 'from <Name>: every shape fills whole lines without overlap, live and time-bounded' -TestCases $script:Profiles {
        param($Path)
        foreach ($shape in 'Wide', 'Tall', 'Small') {
            $d = New-Case $Path $shape
            $d.uid | Should -Be 'wintelefluxana-case'; $d.refresh | Should -Be '5s'; $d.time.from | Should -Be 'now-5m'
            @($d.panels | Where-Object type -ne 'stat').Count | Should -Be 0 -Because 'tiles only, no row headers'
            @($d.panels).Count | Should -BeGreaterOrEqual 4 -Because "$shape needs CPU/GPU tiles on every fixture"
            foreach ($line in @($d.panels | Group-Object { $_.gridPos.y })) {
                ($line.Group | ForEach-Object { $_.gridPos.w } | Measure-Object -Sum).Sum | Should -Be 24 -Because "$shape line y=$($line.Name)"
                $x = 0; foreach ($p in @($line.Group | Sort-Object { $_.gridPos.x })) { $p.gridPos.x | Should -Be $x; $x += $p.gridPos.w }
            }
            if ($shape -eq 'Wide') { @($d.panels | ForEach-Object { $_.gridPos.y } | Select-Object -Unique).Count | Should -Be 1 }
            if ($shape -eq 'Tall') { @($d.panels | Where-Object { $_.gridPos.w -ne 24 }).Count | Should -Be 0 }
            foreach ($t in @($d.panels | ForEach-Object { $_.targets })) {
                $t.datasource.uid | Should -Be '${ds}'; $t.query | Should -Match '\$timeFilter'; $t.query | Should -Not -Match '\$__range'
            }
            @($d.templating.list | Where-Object { $_.hide -ne 2 }).Count | Should -Be 0 -Because 'a kiosk shows no variable pickers'
        }
    }
    It 'uses the chosen tiles in the chosen order' {
        $fx = @(Get-ChildItem (Join-Path $script:Repo 'tests\fixtures\profiles') -Filter *.json)[0].FullName
        $d = New-Case $fx 'Wide' @('GpuTemp', 'CpuTemp')
        @($d.panels | Sort-Object { $_.gridPos.x } | ForEach-Object title) | Should -Be @('GPU temp', 'CPU temp')
        @($d.panels | ForEach-Object { $_.gridPos.w }) | Should -Be @(12, 12)
    }
}

Describe 'Shipped examples and fixtures are safe to publish' {
    # Generic rules (never a list of real identifiers: that list would itself be published).
    BeforeAll {
        $repo = Split-Path -Parent $PSScriptRoot
        $script:Files = @(Get-ChildItem (Join-Path $repo 'examples') -File) + @(Get-ChildItem (Join-Path $repo 'tests\fixtures') -Recurse -File)
        $script:Placeholders = @('MY-GAMING-PC', 'EXAMPLE-PC', 'IT-TEST-PC', 'LC-TEST-PC', 'GAMING-PC', 'REDACTED',
            'stra\u00dfe-\u00e4', 'PC-\u00e9')      # as the JSON of pc-identity.json writes them: made up to compare letters outside ASCII
    }
    It 'uses only documentation, loopback or generic home-LAN IPv4 addresses' {
        $bad = foreach ($f in $Files) {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '(?<![\d.])(\d{1,3}(?:\.\d{1,3}){3})(?![\d.])')) {
                $ip = $m.Groups[1].Value
                if ($ip -notmatch '^(192\.0\.2|198\.51\.100|203\.0\.113)\.|^127\.|^0\.0\.0\.0$|^192\.168\.1\.\d+$|^255\.') { "$($f.Name): $ip" }
            }
        }
        @($bad) | Should -BeNullOrEmpty
    }
    It 'contains no user profile paths, UNC shares or e-mail addresses' {
        $bad = foreach ($f in $Files) {
            $t = [IO.File]::ReadAllText($f.FullName)
            if ($t -match '(?i)[A-Z]:\\{1,2}Users\\{1,2}(?!Public|Default|<|\$|%|example)[A-Za-z0-9._ -]+') { "$($f.Name): profile path $($Matches[0])" }
            if ($t -match '(?<![\\\w])\\\\{2}(?:\\\\)?[A-Za-z0-9-]{2,}\\{1,2}[A-Za-z0-9$]') { if ($Matches[0] -notmatch '\\\\[.?]') { "$($f.Name): UNC path $($Matches[0])" } }
            if ($t -match '[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+\.[A-Za-z]{2,}') { if ($Matches[0] -notmatch '@(example\.(com|org|net)|users\.noreply\.github\.com)$') { "$($f.Name): e-mail $($Matches[0])" } }
        }
        @($bad) | Should -BeNullOrEmpty
    }
    It 'names hosts only with placeholders' {
        $bad = foreach ($f in $Files | Where-Object Extension -eq '.json') {
            $t = [IO.File]::ReadAllText($f.FullName)
            foreach ($m in [regex]::Matches($t, '"(?:ComputerName|computerName|hostname|hostName|host)"\s*:\s*"([^"]*)"')) {
                if ($m.Groups[1].Value -and $m.Groups[1].Value -notin $Placeholders -and $m.Groups[1].Value -notmatch '^TEST-[A-Z0-9]+-PC$') { "$($f.Name): $($m.Groups[1].Value)" }
            }
        }
        @($bad) | Should -BeNullOrEmpty
    }
    It 'carries no drive serial numbers' {
        $bad = foreach ($f in $Files | Where-Object Extension -eq '.json') {
            foreach ($m in [regex]::Matches([IO.File]::ReadAllText($f.FullName), '"[A-Za-z]*[Ss]erial[A-Za-z]*"\s*:\s*"([^"]+)"')) { "$($f.Name): $($m.Value)" }
        }
        @($bad) | Should -BeNullOrEmpty
    }
    It 'keeps credentials as placeholders in the example Telegraf config' {
        $conf = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) 'examples\telegraf.conf'))
        foreach ($m in [regex]::Matches($conf, '(?m)^\s*(password|token|api_key|secret)\s*=\s*"([^"]*)"')) {
            $m.Groups[2].Value | Should -Match '^(\$\{[A-Z_]+\})?$' -Because "$($m.Groups[1].Value) must be an environment placeholder"
        }
    }
}
Describe 'Install options survive upgrade and repair' {
    It 'every install.ps1 parameter is either recorded and restored, or listed here as one-off with a reason' {
        $path = Join-Path (Split-Path -Parent $PSScriptRoot) 'src\install.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $params = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $oneOff = @{
            Force = 'action'; GenerateOnly = 'mode'; Validate = 'mode'; Upgrade = 'mode'; Repair = 'mode'; Interactive = 'UI'; ChangeSettings = 'UI'; NonInteractive = 'UI'
            OutputDir = 'where generated files go this run'; SkipVerify = 'this run'; VerifyTimeoutSec = 'this run'; MigrateLegacy = 'one-time migration'; KeepLegacy = 'one-time migration'
            Password = 'secret: kept in the service environment, never in the manifest'; Token = 'secret'; ReadUsername = 'verification only'; ListPcs = 'mode'; PcName = 'restored from the recorded name (settings.pcName, Get-PcHere)'; ContinuePc = 'an action for this run: the name and ID it takes over are recorded'; ReadPassword = 'secret'; ReadToken = 'secret'; ReuseInfluxCredential = 'consent for this run only'
            GrafanaToken = 'secret'; GrafanaCredential = 'secret'; ForgetGrafanaToken = 'an action for this run (deletes the saved token)'; DashboardUpdate = 'a choice for this run''s dashboard import'; GrafanaAdminPassword = 'secret'; GrafanaUrl = 'dashboard import target this run'
            ProfilePath = 'repair reuses the installed profile; upgrade re-detects hardware'; ExtraProfiles = 'dashboard merge input this run'
            TelegrafVersion = 'recorded, not restored: upgrade moves to the pinned version'; AllowUnpinnedTelegraf = 'goes with -TelegrafVersion'
            CaCertificate = 'restored from the installed copy (special case)'; Local = 'restored from the manifest mode'
            FrameCapture = 'restored from the recorded choice (frameCaptureChoice, Get-FrameCaptureChoice)'
            HWiNFOPath = 'this run: a running HWiNFO is found by its process'; InstallHWiNFO = 'consent for this run only'; ConfigureHWiNFO = 'consent for this run only'; InstallPawnIO = 'consent for this run only'
            CollectorDir = 'this run: the package source; an upgrade without it re-verifies the installed collector in place'
            AllowUntrustedCollector = 'consent for this run only (the installed collector keeps the trust recorded in settings.collector)'
            AppDir = 'this run: the package source; an upgrade without it takes app\ of the setup folder, or keeps the installed app'
            AllowUntrustedApp = 'consent for this run only (the installed app keeps the trust recorded in settings.app)'
            ExcludeSensor = 'kept in sensor-choices.json, and read from it'; HideSensor = 'kept in sensor-choices.json'; HidePanel = 'kept in sensor-choices.json'
            Dashboards = 'restored from the recorded choice (settings.dashboards, Get-DashboardChoice)'
            TrayStartup = 'restored from the recorded choice, off or on (settings.trayStartup, $startWithWindows)'
        }
        $text = [IO.File]::ReadAllText($path)
        $restore = [regex]::Match($text, '(?s)\$map = @\{(.*?)\}').Groups[1].Value + [regex]::Match($text, "foreach \(\`$k in ('[^)]*)\)").Groups[1].Value
        $saved = [regex]::Match($text, '(?s)\$settings = \[ordered\]@\{(.*?)\n\s+\$paths').Groups[1].Value
        $saved | Should -Not -BeNullOrEmpty
        $missing = foreach ($p in $params | Where-Object { -not $oneOff.ContainsKey($_) }) {
            $key = $p.Substring(0, 1).ToLower() + $p.Substring(1)
            if ($saved -notmatch "\b$key\s*=") { "$p not saved in the manifest" }
            if ($restore -notmatch "\b$p\b") { "$p not restored on upgrade/repair" }
        }
        @($missing) | Should -BeNullOrEmpty
    }
}
Describe 'Downloads and archives run without a progress bar' {
    It 'every module that downloads or unpacks turns the progress bar off for its own functions' {
        # A module's functions do not see the calling script's $ProgressPreference. In Windows
        # PowerShell 5.1 a progress bar makes Invoke-WebRequest and Expand-Archive many times slower.
        $missing = foreach ($f in Get-ChildItem (Join-Path $script:Repo 'src\scripts') -Filter *.psm1) {
            $t = Get-Content $f.FullName -Raw
            if ($t -match '(?m)^\s*[^#\r\n]*\b(Invoke-WebRequest|Invoke-RestMethod|Expand-Archive|Compress-Archive)\b' -and
                $t -notmatch "(?m)^\`$ProgressPreference = 'SilentlyContinue'") { $f.Name }
        }
        @($missing) | Should -BeNullOrEmpty
    }
    It 'holds when the caller is started the way get.ps1 starts install.ps1 (& from a command)' {
        $p = Join-Path $TestDrive 'caller.ps1'
        Set-Content -LiteralPath $p -Value @(
            '$ProgressPreference = ''SilentlyContinue'''
            "Import-Module '$(Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1')' -Force"
            "Import-Module '$(Join-Path $script:Repo 'src\scripts\Influx.psm1')' -Force"
            '& (Get-Module Wtf.Common) { $ProgressPreference }; & (Get-Module Influx) { $ProgressPreference }')
        $exe = if ($PSVersionTable.PSEdition -eq 'Core') { (Get-Process -Id $PID).Path } else { 'powershell.exe' }
        $out = & $exe -NoProfile -ExecutionPolicy Bypass -Command "`$ProgressPreference = 'Continue'; & '$p'"
        @($out) | Should -Be @('SilentlyContinue', 'SilentlyContinue')
    }
}

Describe 'The unit test checks branch protection requires' {
    It 'run every part of the test script, and each file in one part' {
        $repo = Split-Path -Parent $PSScriptRoot
        $ci = [IO.File]::ReadAllText((Join-Path $repo '.github\workflows\ci.yml')) -replace "`r`n", "`n"
        $run = [IO.File]::ReadAllText((Join-Path $repo 'tests\Invoke-Tests.ps1')) -replace "`r`n", "`n"
        $parts = @([regex]::Match($run, "\[ValidateSet\('all', ([^)]+)\)\]\[string\]\`$Part").Groups[1].Value -split ',\s*' | ForEach-Object { $_.Trim("'") } | Sort-Object)
        $of = { param($Job) @([regex]::Matches([regex]::Match($ci, "(?ms)^  ${Job}:\n.*?(?=^  \S)").Value, 'part: ([a-z-]+) \}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object) }
        & $of 'test-parts' | Should -Be $parts
        & $of 'test-pwsh-parts' | Should -Be @($parts | Where-Object { $_ -ne 'lint' }) -Because 'lint runs once'
        # A name without a file would leave the file in another part, or nowhere anyone looks for it.
        $named = @([regex]::Matches([regex]::Match($run, '(?ms)^\$parts = @\{\n(.*?)^\}').Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
        $named.Count | Should -BeGreaterThan 5; @($named | Select-Object -Unique).Count | Should -Be $named.Count
        foreach ($n in $named) { Join-Path $repo "tests\$n.Tests.ps1" | Should -Exist }
        $tools = [regex]::Match($run, "dashboards = ([^\n]+)").Groups[1].Value
        Import-Module (Join-Path $repo 'tools\CiGroups.psm1') -Force
        foreach ($n in [regex]::Matches($tools, "'([^']+)'")) { Test-CiGroupInput -Group dashboards -Path "tests/$($n.Groups[1].Value).Tests.ps1" | Should -BeTrue }
    }
}

Describe 'The integration check branch protection requires' {
    It 'covers every InfluxDB version and Grafana, and passes only when each of its jobs did' {
        $ci = [IO.File]::ReadAllText((Join-Path (Split-Path -Parent $PSScriptRoot) '.github\workflows\ci.yml')) -replace "`r`n", "`n"
        $servers = [regex]::Match($ci, '(?ms)^  integration-servers:\n.*?(?=^  \S)').Value
        @([regex]::Matches($servers, "version: '(\d)', grafana: '(true|false)'") | ForEach-Object { $_.Groups[1].Value + $_.Groups[2].Value }) | Should -Be '1true', '2false', '3false'
        $servers | Should -Not -Match 'continue-on-error'
        $check = [regex]::Match($ci, '(?ms)^  integration:\n.*?(?=^  \S)').Value
        $check | Should -Match '(?m)^    name: Integration \(InfluxDB 1/2/3, Grafana\)$'
        $check | Should -Match 'needs: \[changes, integration-servers\]'
        $check | Should -Match 'if: \$\{\{ always\(\) && ' -Because 'a skipped required check counts as passed'
        $check | Should -Match 'RESULT: \$\{\{ needs\.integration-servers\.result \}\}'
        $check | Should -Match '(?m)^          \[ "\$RESULT" = success \]$'
        # The one other way to pass: nothing was due, and nothing ran (a job that is due and skipped is a failure).
        $check | Should -Match 'if \[ "\$DUE" = false \] && \[ "\$RESULT" = skipped \]; then'
        @([regex]::Matches($check, 'exit 0')).Count | Should -Be 1
    }
}

Describe 'The lifecycle check branch protection requires' {
    BeforeAll {
        $script:lcRepo = Split-Path -Parent $PSScriptRoot
        $script:lcText = [IO.File]::ReadAllText((Join-Path $lcRepo 'tests\Invoke-Lifecycle.ps1'))
        $script:lcCi = [IO.File]::ReadAllText((Join-Path $lcRepo '.github\workflows\ci.yml')) -replace "`r`n", "`n"
    }
    It 'runs every part of the script, and passes only when each of its jobs did' {
        $parts = @([regex]::Match($lcText, "\[ValidateSet\('all', ([^)]+)\)\]\[string\]\`$Part").Groups[1].Value -split ',\s*' | ForEach-Object { $_.Trim("'") } | Sort-Object)
        $parts.Count | Should -BeGreaterThan 3
        $jobs = [regex]::Match($lcCi, '(?ms)^  lifecycle-parts:\n.*?(?=^  \S)').Value
        @([regex]::Matches($jobs, 'part: ([a-z-]+) \}') | ForEach-Object { $_.Groups[1].Value } | Sort-Object) | Should -Be $parts
        $jobs | Should -Not -Match 'continue-on-error'
        $check = [regex]::Match($lcCi, '(?ms)^  lifecycle:\n.*?(?=^  \S)').Value
        $check | Should -Match '(?m)^    name: Install lifecycle \(install, rollback, upgrade, uninstall\)$'
        $check | Should -Match 'needs: \[changes, lifecycle-parts\]'
        $check | Should -Match 'if: \$\{\{ always\(\) && ' -Because 'a skipped required check counts as passed'
        $check | Should -Match 'RESULT: \$\{\{ needs\.lifecycle-parts\.result \}\}'
        $check | Should -Match '(?m)^          \[ "\$RESULT" = success \]$'
        # The one other way to pass: nothing was due, and nothing ran (a job that is due and skipped is a failure).
        $check | Should -Match 'if \[ "\$DUE" = false \] && \[ "\$RESULT" = skipped \]; then'
        @([regex]::Matches($check, 'exit 0')).Count | Should -Be 1
    }
    It 'gets both compiled packages from a job of its own, which builds and smoke-tests them' {
        $app = [regex]::Match($lcCi, '(?ms)^  packages:\n.*?(?=^  \S|^  #)').Value
        $jobs = [regex]::Match($lcCi, '(?ms)^  lifecycle-parts:\n.*?(?=^  \S)').Value
        $jobs | Should -Match 'needs: \[changes, packages\]'
        foreach ($k in 'collector', 'app') {
            $app | Should -Match "(?m)^          \.\\tools\\Build-$k\.ps1 -OutDir output\\$k`$"
            $app | Should -Match "(?m)^          name: wtf-$k`$"; $jobs | Should -Match "(?m)^          name: wtf-$k`$"
            $jobs | Should -Match "-$($k)Package \`$"
        }
        $app | Should -Not -Match '-NoSmoke'
    }
    It 'has no step outside a part: it would run in every job, or in none' {
        $ast = [Management.Automation.Language.Parser]::ParseInput($lcText, [ref]$null, [ref]$null)
        $steps = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-Step' }, $true))
        $steps.Count | Should -BeGreaterThan 40
        foreach ($s in $steps) {
            $p = $s.Parent; while ($p -and -not ($p -is [Management.Automation.Language.IfStatementAst] -and $p.Clauses[0].Item1.Extent.Text -match "Test-Part '")) { $p = $p.Parent }
            [bool]$p | Should -BeTrue -Because "line $($s.Extent.StartLineNumber) belongs to a part"
        }
    }
}
