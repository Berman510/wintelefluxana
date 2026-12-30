# What the elevated scripts may believe and may touch: the manifest and the other records are checked before they are used,
# nothing an install uses is read back from the output folder, and -GenerateOnly, -WhatIf and -Validate leave an install as
# it is. The real installer runs only in those modes, on a made-up install in TestDrive.

BeforeDiscovery {
    $script:isAdminD = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    foreach ($m in 'Wtf.Common', 'Uninstall', 'GeneratedFiles') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
    function New-RecordedInstall {
        <# The manifest an installer of that version wrote, for folders under Base, as an object. #>
        param([Parameter(Mandatory)][string]$Base, [string]$Version = '1.0.0', [string]$Mode = 'remote')
        $pf = "$Base\pf"; $pd = "$Base\pd"
        $m = [ordered]@{ schemaVersion = 1; product = 'wintelefluxana'; version = $Version; installedAt = '2026-12-01T00:00:00Z'; updatedAt = '2026-12-01T00:00:00Z'; mode = $Mode
            paths = [ordered]@{ installRoot = $pf; dataRoot = $pd; installDir = "$pf\telegraf"; dataDir = "$pd\telegraf"; config = "$pd\telegraf\telegraf.conf" }
            services = @([ordered]@{ name = 'wtf-test-no-such-service'; binary = "$pf\telegraf\telegraf.exe" }); scheduledTasks = @(); firewallRules = @()
            dependencies = [ordered]@{ telegraf = '1.40.0' }; managedFiles = @("$pf\telegraf\telegraf.exe"); dashboardUid = 'wintelefluxana-gaming'
            settings = [ordered]@{ influxUrl = 'http://127.0.0.1:1'; influxVersion = '1'; database = 'pcmetrics'; username = 'telegraf'; serviceName = 'wtf-test-no-such-service'
                installDir = "$pf\telegraf"; dataDir = "$pd\telegraf"; caCertificate = $null } }
        if ($Mode -eq 'local') {
            $m.settings.influxUrl = $null; $m.scheduledTasks = @('wintelefluxana InfluxDB', 'wintelefluxana Grafana'); $m.firewallRules = @('wintelefluxana Grafana (TCP 3000)')
            $m.paths.localInfluxDb = "$pf\influxdb"; $m.paths.localGrafana = "$pf\grafana"; $m.paths.localData = $pd
        }
        if ([version]$Version -ge [version]'1.4.0') { $m.paths.trayDir = "$pf\tray"; $m.paths.statusDir = "$pd\status"; $m.scheduledTasks += 'wintelefluxana-tray' }
        if ([version]$Version -ge [version]'1.14.0') { $m.installedFromPackage = $false }
        if ([version]$Version -ge [version]'2.0.0') { $m.paths.appDir = "$pf\app"; $m.paths.startMenu = 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\wintelefluxana.lnk'; $m.settings.sensorSource = 'hwinfo' }
        $m | ConvertTo-Json -Depth 10 | ConvertFrom-Json
    }
    function Save-Record($Record, [string]$Folder, [string]$Name = 'install-manifest.json') {
        [void][IO.Directory]::CreateDirectory($Folder); $p = Join-Path $Folder $Name
        [IO.File]::WriteAllText($p, ($Record | ConvertTo-Json -Depth 10)); $p
    }
    $script:Trusted = { '' }
}

Describe 'The install manifest' {
    BeforeEach { $script:base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)) }
    It 'of version <Version> (<Mode>) is accepted' -ForEach @(
        @{ Version = '1.0.0'; Mode = 'remote' }, @{ Version = '1.0.0'; Mode = 'local' }, @{ Version = '1.13.1'; Mode = 'remote' }, @{ Version = '1.14.0'; Mode = 'local' }
        @{ Version = '2.0.0'; Mode = 'remote' }, @{ Version = '2.0.0'; Mode = 'local' }) {
        $r = Read-InstallRecord -Path (Save-Record (New-RecordedInstall $base $Version $Mode) "$base\pd") -Kind manifest -TrustedOnly -TrustProblem $Trusted
        $r.Problem | Should -Be ''; $r.Record.version | Should -Be $Version; $r.Record.paths.installDir | Should -Be "$base\pf\telegraf"
    }
    It 'is accepted with a CA certificate, folders written with /, and a kept local InfluxDB and Grafana in an earlier install folder' {
        $m = New-RecordedInstall $base '1.12.0' 'local'; $m.mode = 'remote'
        $m.settings.caCertificate = "$base\pd\telegraf\influxdb-ca.pem"; $m.settings.installDir = "$base\pf\telegraf".Replace('\', '/')
        $m.paths.localInfluxDb = 'D:\earlier\influxdb'; $m.paths.localGrafana = 'D:\earlier\grafana'
        (Read-InstallRecord -Path (Save-Record $m "$base\pd") -Kind manifest -TrustProblem $Trusted).Record.mode | Should -Be 'remote'
    }
    It 'is refused when <Why>' -ForEach @(
        @{ Why = 'it names another data folder'; Change = { param($m) $m.paths.dataRoot = 'C:\Users'; $m.paths.dataDir = 'C:\Users\telegraf' }; Text = 'another data folder' }
        @{ Why = 'its settings lead to another data folder'; Change = { param($m) $m.settings.dataDir = 'C:\elsewhere\telegraf' }; Text = 'settings name another dataDir' }
        @{ Why = 'its settings lead to another program folder'; Change = { param($m) $m.settings.installDir = 'C:\Windows\System32' }; Text = 'settings name another installDir' }
        @{ Why = 'its program folder is not in its install folder'; Change = { param($m) $m.paths.installDir = 'C:\Windows\System32' }; Text = 'installDir * is not a folder in' }
        @{ Why = 'a folder is on another PC'; Change = { param($m) $m.paths.installRoot = '\\server\share' }; Text = 'not a full path on this PC' }
        @{ Why = 'a folder is relative'; Change = { param($m) $m.paths.installRoot = 'pf' }; Text = 'not a full path on this PC' }
        @{ Why = 'a folder has a wildcard'; Change = { param($m) $m.paths.trayDir = 'C:\*' }; Text = 'not a full path on this PC' }
        @{ Why = 'a folder climbs out'; Change = { param($m) $m.paths.dataDir = "$($m.paths.dataRoot)\..\..\telegraf" }; Text = 'dataDir * is not a folder in' }
        @{ Why = 'its tray folder is another one'; Change = { param($m) $m.paths.trayDir = 'C:\Windows' }; Text = 'its trayDir is C:\Windows' }
        @{ Why = 'its Grafana is another folder'; Change = { param($m) $m.paths | Add-Member localGrafana 'C:\Windows' }; Text = 'not a folder named grafana' }
        @{ Why = 'its config is another file'; Change = { param($m) $m.paths.config = 'C:\Windows\win.ini' }; Text = 'its config is' }
        @{ Why = 'its CA certificate is somewhere else'; Change = { param($m) $m.settings.caCertificate = 'C:\Users\Public\ca.pem' }; Text = 'CA certificate' }
        @{ Why = 'a service runs another program'; Change = { param($m) $m.services[0].binary = 'C:\Windows\System32\svchost.exe' }; Text = 'not the telegraf.exe in' }
        @{ Why = 'a service name is a wildcard'; Change = { param($m) $m.services[0].name = '*' }; Text = "names a service '*'" }
        @{ Why = 'its settings name another service'; Change = { param($m) $m.settings.serviceName = 'Spooler' }; Text = "service 'Spooler' that it does not list" }
        @{ Why = 'it lists a task of Windows'; Change = { param($m) $m.scheduledTasks = @('\Microsoft\Windows\Defrag\ScheduledDefrag') }; Text = 'scheduled task' }
        @{ Why = 'it lists another program''s task'; Change = { param($m) $m.scheduledTasks = @('GoogleUpdate') }; Text = 'scheduled task' }
        @{ Why = 'it lists another firewall rule'; Change = { param($m) $m.firewallRules = @('Core Networking') }; Text = 'firewall rule' }
        @{ Why = 'it has no paths'; Change = { param($m) $m.paths = $null }; Text = 'lists no folders' }
        @{ Why = 'its schema is no number'; Change = { param($m) $m.schemaVersion = $true }; Text = 'no valid schema version' }
        @{ Why = 'it is from a newer version'; Change = { param($m) $m.schemaVersion = 99 }; Text = 'newer wintelefluxana' }
        @{ Why = 'it is another product''s'; Change = { param($m) $m.product = 'x' }; Text = 'not a wintelefluxana manifest' }) {
        $m = New-RecordedInstall $base '1.13.1'; & $Change $m
        $p = Save-Record $m "$base\pd"
        { Read-InstallRecord -Path $p -Kind manifest -TrustProblem $Trusted } | Should -Throw "*$([Management.Automation.WildcardPattern]::Escape($Text).Replace('`*', '*'))*"
    }
    It 'that is damaged says so: <Text>' -ForEach @(@{ Text = '' }, @{ Text = '{ "product": ' }, @{ Text = '[1, 2]' }, @{ Text = '"x"' }) {
        [void][IO.Directory]::CreateDirectory($base); $p = "$base\install-manifest.json"; [IO.File]::WriteAllText($p, $Text)
        { Read-InstallRecord -Path $p -Kind manifest -TrustProblem $Trusted } | Should -Throw '*is damaged*not used*'
        Read-InstallRecord -Path "$base\none.json" -Kind manifest | Should -BeNullOrEmpty
    }
    It 'that others could have written is not even read when it has to be trusted; otherwise the reason comes with it' {
        $p = Save-Record (New-RecordedInstall $base) "$base\pd"
        $r = Read-InstallRecord -Path $p -Kind manifest -TrustedOnly      # the test's folder belongs to an account
        $r.Problem | Should -Match 'can be changed by non-administrators'; $r.Record | Should -BeNullOrEmpty
        $r = Read-InstallRecord -Path $p -Kind manifest
        $r.Problem | Should -Match 'can be changed by non-administrators'; $r.Record.product | Should -Be 'wintelefluxana'
        [IO.File]::WriteAllText($p, 'not JSON')
        (Read-InstallRecord -Path $p -Kind manifest -TrustedOnly).Problem | Should -Match 'can be changed by non-administrators' -Because 'its content is not looked at'
    }
    It 'cannot be changed, replaced or moved between the check and its use' {
        $p = Save-Record (New-RecordedInstall $base) "$base\pd"; $script:done = New-Object Collections.Generic.List[string]
        $r = Read-InstallRecord -Path $p -Kind manifest -TrustedOnly -TrustProblem {
            $file = $args[0]
            foreach ($try in @{ N = 'write'; Do = { [IO.File]::WriteAllText($file, '{}') } }, @{ N = 'delete'; Do = { [IO.File]::Delete($file) } }, @{ N = 'move'; Do = { [IO.File]::Move($file, "$file.old") } },
                @{ N = 'move the folder'; Do = { [IO.Directory]::Move((Split-Path -Parent $file), "$base\other") } }) {
                try { & $try.Do; $script:done.Add($try.N) } catch { Write-Verbose "refused: $_" }
            }
            ''
        }
        @($script:done) | Should -BeNullOrEmpty; $r.Record.version | Should -Be '1.0.0'
    }
    It 'is trusted where only administrators can change it (elevated runs only)' -Skip:(-not $isAdminD) {
        $root = Join-Path $env:ProgramData ('wtf-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            $null = New-RestrictedDirectory -Path "$root\pd"
            Write-RestrictedFile -Path "$root\pd\install-manifest.json" -Content (New-RecordedInstall $root '2.0.0' | ConvertTo-Json -Depth 10)
            $r = Read-InstallRecord -Path "$root\pd\install-manifest.json" -Kind manifest -TrustedOnly
            $r.Problem | Should -Be ''; $r.Record.version | Should -Be '2.0.0'
            # A standard user is told so, in a way install.ps1 can tell from a damaged one (-GenerateOnly goes on without it).
            $at = "$root\pd\install-manifest.json"
            Invoke-AsStandardUser { try { $null = Read-InstallRecord -Path $at -Kind manifest; 'read' } catch { "$($_.Exception.GetType().Name): $($_.Exception.Message)" } } | Should -BeLike 'UnauthorizedAccessException: *cannot be read*'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'What an uninstall kept, and the journal of an unfinished install' {
    BeforeEach {
        $script:base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:kept = [pscustomobject]@{ schemaVersion = 1; product = 'wintelefluxana'; version = '1.12.0'; dataRoot = "$base\pd"; installRoot = "$base\pf"; kept = @('localStack')
            localStack = [pscustomobject]@{ influxHome = "$base\pf\influxdb"; grafanaHome = "$base\pf\grafana"; tasks = @('wintelefluxana InfluxDB'); firewallRules = @('wintelefluxana Grafana (TCP 3000)') } }
    }
    It 'the kept record is read under the same rule' {
        $p = Save-Record $kept "$base\pd" 'kept-components.json'
        (Read-InstallRecord -Path $p -Kind kept -TrustedOnly -TrustProblem $Trusted).Record.kept | Should -Be 'localStack'
        $r = Read-InstallRecord -Path $p -Kind kept -TrustedOnly; $r.Problem | Should -Not -BeNullOrEmpty; $r.Record | Should -BeNullOrEmpty
    }
    It 'a kept record that names <Name> is refused' -ForEach @(
        @{ Name = 'a task of Windows'; Change = { param($k) $k.localStack.tasks = @('\Microsoft\Windows\Defrag\ScheduledDefrag') }; Text = '*scheduled task*' }
        @{ Name = 'another firewall rule'; Change = { param($k) $k.localStack.firewallRules = @('Core Networking') }; Text = '*firewall rule*' }
        @{ Name = 'another data folder'; Change = { param($k) $k.dataRoot = 'C:\Users' }; Text = '*another data folder*' }) {
        & $Change $kept
        { Read-InstallRecord -Path (Save-Record $kept "$base\pd" 'kept-components.json') -Kind kept -TrustProblem $Trusted } | Should -Throw $Text
    }
    It 'a journal somebody else could have written is not used' {
        $p = Save-Record ([pscustomobject]@{ backup = 'planted'; collectorPrevious = 'C:\Windows' }) "$base\pd" 'install-transaction.json'
        $r = Read-InstallRecord -Path $p -Kind journal -TrustedOnly; $r.Record | Should -BeNullOrEmpty; $r.Problem | Should -Not -BeNullOrEmpty
        (Read-InstallRecord -Path $p -Kind journal -TrustedOnly -TrustProblem $Trusted).Record.backup | Should -Be 'planted'
    }
}

Describe 'The scripts that change the PC' {
    BeforeAll {
        function Get-ScriptAst([string]$Name) { [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Repo "src\$Name"), [ref]$null, [ref]$null) }
        function Get-Call($Ast) { @($Ast.FindAll({ param($n) $n -is [Management.Automation.Language.CommandAst] }, $true)) }
    }
    It '<_> reads the records only with the check' -ForEach 'install.ps1', 'uninstall.ps1', 'rescan-hardware.ps1' {
        $calls = Get-Call (Get-ScriptAst $_)
        @($calls | Where-Object { "$($_.GetCommandName())" -in 'Read-WtfManifest', 'Read-KeptRecord' }) | Should -BeNullOrEmpty
        @($calls | Where-Object { $_.GetCommandName() -in 'Get-Content', 'Copy-Item' -and $_.Extent.Text -match '\$(manifestPath|keptPath|keptFile|journalPath)\b' }) | Should -BeNullOrEmpty
        $reads = @($calls | Where-Object { $_.GetCommandName() -eq 'Read-InstallRecord' }); $reads.Count | Should -BeGreaterThan 0
        foreach ($r in $reads) { $r.Extent.Text | Should -Match '-TrustedOnly' }
    }
    It '<File> decides whether the manifest is trusted before the first use of what it says' -ForEach @(
        @{ File = 'install.ps1'; Decides = '. $requireTrust'; Uses = 'manifest' }, @{ File = 'uninstall.ps1'; Decides = 'if ($recorded -and $recorded.Problem)'; Uses = 'm' }
        @{ File = 'rescan-hardware.ps1'; Decides = 'if ($recorded -and $recorded.Problem)'; Uses = 'manifest' }) {
        $ast = Get-ScriptAst $File
        $at = $ast.Extent.Text.IndexOf($Decides); $at | Should -BeGreaterThan 0
        $use = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.MemberExpressionAst] -and $n.Expression.Extent.Text -eq "`$$Uses" }, $true) | ForEach-Object { $_.Extent.StartOffset } | Sort-Object)[0]
        $use | Should -BeGreaterThan $at
    }
    It '<File> takes nothing it installs or sends from the output folder' -ForEach @(
        # What may be made from the output folder: messages, the dashboard of an earlier run (compared, to say that it changed).
        @{ File = 'install.ps1'; Folder = 'OutputDir'; Made = 'OutputDir', 'dashBefore', 'genDir', 'newDashboard', 'preview', 'say', 'toImport', 'why' }
        @{ File = 'rescan-hardware.ps1'; Folder = 'outputDir'; Made = 'why', 'say' }) {
        $ast = Get-ScriptAst $File
        $uses = { param($Node) @($Node.FindAll({ param($n) $n -is [Management.Automation.Language.VariableExpressionAst] -and $n.VariablePath.UserPath -eq $Folder }, $true)).Count -gt 0 }
        $made = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] }, $true) | Where-Object { & $uses $_.Right } | ForEach-Object { $_.Left.Extent.Text.TrimStart('$') } | Sort-Object -Unique)
        @($made | Where-Object { $_ -notin $Made }) | Should -BeNullOrEmpty
        $says = 'Join-Path', 'Info', 'Fail', 'Test-Path', 'Write-Warning', 'Write-Host', 'ForEach-Object', 'Initialize-OutputDirectory', 'Publish-GeneratedFile', 'Get-PreviewOutput', 'Test-PathWithin', 'Invoke-PostCommit'
        $given = @(Get-Call $ast | Where-Object { "$($_.GetCommandName())" -notin $says -and (& $uses $_) } | ForEach-Object { $_.Extent.Text })
        # import-dashboard.ps1 gets the folder for its messages only.
        @($given | Where-Object { $_ -notmatch "^(Get-Content|Copy-Item) -LiteralPath \(Join-Path \`$OutputDir 'dashboard\.json'\)" -and ($_ -replace '-ShownFolder \$OutputDir') -match '\$OutputDir\b' }) | Should -BeNullOrEmpty
        $ast.Extent.Text | Should -Match '\$genDir = (\$genStaged = )?New-CollectorStagingDirectory -InstallRoot \$installRoot'
        foreach ($rx in '\$profileFile = Join-Path \$genDir ', '\$dashArgs = @\{[^\n]*OutputDir = \$genDir;', 'CatalogPath = Join-Path \$genDir ') { $ast.Extent.Text | Should -Match $rx }
    }
    It 'the credentials go into the config from the protected folder' {
        $t = (Get-ScriptAst 'install.ps1').Extent.Text
        $t | Should -Match '\$genConf = Join-Path \$genDir '; $t | Should -Match '\$conf = Get-ServiceConfigText -Path \$genConf '
        [regex]::Matches($t, '\$conf\s*=').Count | Should -Be 1
    }
}

Describe 'Generated files and their copies' {
    BeforeEach {
        $script:base = Join-Path $TestDrive ([guid]::NewGuid().ToString('N').Substring(0, 8)); $script:gen = "$base\gen"; $script:out = "$base\out"
        foreach ($d in $gen, $out) { [void][IO.Directory]::CreateDirectory($d) }
        $null = & (Join-Path $script:Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $script:Repo 'examples\hardware-profile.json') -OutFile "$gen\telegraf.conf" -InfluxUrl 'http://influx.example.lan:8086' -InfluxVersion 1 -Username 'telegraf' `
            -InstallDir 'C:\x\telegraf' -DataDir 'C:\y\telegraf' 6>$null
        [IO.File]::WriteAllText("$gen\dashboard.json", '{"title":"x"}')
    }
    It 'a changed copy in the output folder does not reach the config the service gets, and the copy never holds the password' {
        Publish-GeneratedFile -From $gen -To $out
        [IO.File]::ReadAllText("$out\telegraf.conf") | Should -Match '\$\{INFLUX_PASSWORD\}'
        [IO.File]::AppendAllText("$out\telegraf.conf", "`n[[inputs.exec]]`n  commands = [`"C:\\Users\\Public\\planted.exe`"]`n")
        $conf = Get-ServiceConfigText -Path "$gen\telegraf.conf" -Password 'S3cret"$x' -Token ''
        $conf | Should -Not -Match 'planted'; $conf | Should -Match 'password = "S3cret\\"\$\$x"'; $conf | Should -Not -Match 'INFLUX_PASSWORD'
        foreach ($f in Get-ChildItem $gen, $out -File) { [IO.File]::ReadAllText($f.FullName) | Should -Not -Match 'S3cret' }
    }
    It 'stops when a placeholder is left' {
        [IO.File]::WriteAllText("$gen\telegraf.conf", 'password = "${INFLUX_PASSWORD}"')
        { Get-ServiceConfigText -Path "$gen\telegraf.conf" -Password 'x' -Token '' } | Should -Throw '*Could not insert*'
    }
    It 'replaces earlier copies, removes an overview and case display that were not made, and leaves everything else' {
        foreach ($n in 'dashboard.json', 'overview.json', 'case-display.json', 'dashboard-1.x.json', 'mine.txt') { [IO.File]::WriteAllText("$out\$n", 'earlier') }
        Publish-GeneratedFile -From $gen -To $out
        [IO.File]::ReadAllText("$out\dashboard.json") | Should -Be '{"title":"x"}'
        @(Get-ChildItem $out | ForEach-Object Name | Sort-Object) | Should -Be @('dashboard-1.x.json', 'dashboard.json', 'mine.txt', 'telegraf.conf' | Sort-Object)
        Publish-GeneratedFile -From $out -To "$out\"      # the same folder: nothing to do
        "$out\dashboard.json" | Should -Exist
    }
    It 'a link planted under the name of a copy is replaced, not written through (elevated runs only)' -Skip:(-not $isAdminD) {
        [IO.File]::WriteAllText("$base\victim.txt", 'as it was'); $null = New-Item -ItemType SymbolicLink -Path "$out\telegraf.conf" -Target "$base\victim.txt"
        Publish-GeneratedFile -From $gen -To $out
        [IO.File]::ReadAllText("$base\victim.txt") | Should -Be 'as it was'; [IO.File]::ReadAllText("$out\telegraf.conf") | Should -Match 'generated by wintelefluxana'
    }
    It 'where a run that installs nothing writes: <Name>' -ForEach @(
        @{ Name = 'a download'; Default = 'D:\wtfa\output'; Given = ''; Temporary = $false; Path = 'D:\wtfa\output' }
        @{ Name = 'an installed copy'; Default = 'C:\pf\setup\output'; Given = ''; Temporary = $true }
        @{ Name = 'a package'; Default = 'C:\pd\output'; Given = ''; Temporary = $true }
        @{ Name = 'a folder that was asked for'; Default = 'C:\pf\setup\output'; Given = 'D:\mine'; Temporary = $false; Path = 'D:\mine' }
        @{ Name = 'the folder for generated files, asked for'; Default = 'C:\pd\output'; Given = 'C:\PD\output\'; Temporary = $false; Path = 'C:\PD\output\' }
        @{ Name = 'the folder of the service''s config'; Default = 'C:\pd\output'; Given = 'C:\pd\telegraf'; Refused = $true }
        @{ Name = 'the program folder'; Default = 'C:\pd\output'; Given = 'C:\pf\setup\scripts\..'; Refused = $true }) {
        $r = Get-PreviewOutput -Default $Default -Given $Given -InstallFolder 'C:\pf\setup', 'C:\pf\telegraf', 'C:\pd' -OutputFolder 'C:\pf\setup\output', 'C:\pd\output'
        [bool]$r.Problem | Should -Be ([bool]$Refused); if ($Refused) { return }
        $r.Temporary | Should -Be $Temporary
        if ($Temporary) { $r.Path | Should -BeLike "$([IO.Path]::GetTempPath())wintelefluxana-preview-*"; $r.Path | Should -Not -Exist } else { $r.Path | Should -Be $Path }
    }
}

Describe 'Runs that install nothing leave an install as it is' {
    BeforeAll {
        $script:base = Join-Path $TestDrive 'pc'; $script:Temp = Join-Path $TestDrive 'temp'; [void][IO.Directory]::CreateDirectory($Temp)
        $script:Shell = (Get-Process -Id $PID).Path
        function Get-FolderState([string]$Path) {
            foreach ($i in @(Get-Item -LiteralPath $Path) + @(Get-ChildItem -LiteralPath $Path -Recurse -Force) | Sort-Object FullName) {
                $what = if ($i.PSIsContainer) { 'folder' } else { "$($i.Length) $((Get-FileHash -LiteralPath $i.FullName -Algorithm SHA256).Hash) $($i.LastWriteTimeUtc.Ticks)" }
                "$($i.FullName) | $what | $((Get-Acl -LiteralPath $i.FullName).Sddl)"
            }
        }
        function New-InstalledCopy([string]$Name) {
            <# An install as 1.x leaves it: its setup folder with generated files and old incident reports, and its data folder. #>
            $b = "$base\$Name"; $setup = "$b\pf\setup"; $data = "$b\ProgramData\wintelefluxana"
            foreach ($d in "$setup\output\incidents\2026", "$b\pf\telegraf", "$data\telegraf\logs", "$data\output\incidents") { [void][IO.Directory]::CreateDirectory($d) }
            foreach ($f in 'install.ps1', 'dependencies.json', 'VERSION', 'scripts') { Copy-Item -LiteralPath (Join-Path $script:Repo "src\$f") -Destination $setup -Recurse }
            $example = Join-Path $script:Repo 'examples\hardware-profile.json'
            $m = New-RecordedInstall 'C:\none' '1.13.1' 'local'
            $text = ($m | ConvertTo-Json -Depth 10).Replace('C:\\none\\pd', $data.Replace('\', '\\')).Replace('C:\\none\\pf', "$b\pf".Replace('\', '\\'))
            $files = @{ "$data\install-manifest.json" = $text; "$data\grafana-token.json" = '{"url":"http://127.0.0.1:1","token":"synthetic"}'; "$data\install-transaction.json" = '{"startedUtc":"then","backup":"planted-backup"}'
                "$data\telegraf\telegraf.conf" = "# telegraf.conf generated by wintelefluxana 1.13.1`n"; "$data\telegraf\hardware-profile.json" = [IO.File]::ReadAllText($example); "$b\pf\telegraf\telegraf.exe" = 'not a program'
                "$setup\output\incidents\2026\crash.md" = 'crash'; "$setup\output\dashboard.json" = '{"title":"installed","uid":"u","tags":[]}'; "$setup\output\telegraf.conf" = 'installed'; "$data\output\incidents\crash.md" = 'crash' }
            foreach ($f in $files.Keys) { [IO.File]::WriteAllText($f, $files[$f]) }
            [pscustomobject]@{ Base = $b; Setup = $setup; Data = $data; ProgramData = "$b\ProgramData"; Before = @(Get-FolderState $b); Temp = $null; ExitCode = $null; Text = ''; Process = $null; Read = $null }
        }
        function Start-Installer($Copy, [string]$Call) {
            $Copy.Temp = "$Temp\$(Split-Path -Leaf $Copy.Base)"; [void][IO.Directory]::CreateDirectory($Copy.Temp)
            $psi = New-Object Diagnostics.ProcessStartInfo $Shell, "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$($Copy.Setup)\install.ps1`" -NonInteractive -InstallDir `"$($Copy.Base)\pf\telegraf`" $Call"
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardOutput = $true
            $psi.EnvironmentVariables['ProgramData'] = $Copy.ProgramData; $psi.EnvironmentVariables['TEMP'] = $Copy.Temp; $psi.EnvironmentVariables['TMP'] = $Copy.Temp
            $Copy.Process = [Diagnostics.Process]::Start($psi); $Copy.Read = $Copy.Process.StandardOutput.ReadToEndAsync()
        }
        $generate = "-GenerateOnly -InfluxUrl http://influx.example.lan:8086 -InfluxVersion 1 -ProfilePath `"$(Join-Path $script:Repo 'examples\hardware-profile.json')`""
        $calls = [ordered]@{
            generate = "$generate -ForgetGrafanaToken"
            whatif   = '-Repair -WhatIf -ForgetGrafanaToken'
            validate = '-Validate -InfluxUrl http://127.0.0.1:1 -InfluxVersion 1 -Username x -ForgetGrafanaToken'
            asked    = $null; service = $null; redirect = '-Repair -WhatIf'
        }
        $script:Copies = @{}
        foreach ($n in $calls.Keys) { $Copies[$n] = New-InstalledCopy $n }
        $calls.asked = "$generate -OutputDir `"$($Copies.asked.Setup)\output`""; $calls.service = "$generate -OutputDir `"$($Copies.service.Data)\telegraf`""
        $p = "$($Copies.redirect.Data)\install-manifest.json"; $m = [IO.File]::ReadAllText($p) | ConvertFrom-Json; $m.paths.trayDir = 'C:\Windows'; $m.settings.installDir = 'C:\Windows\System32'
        [IO.File]::WriteAllText($p, ($m | ConvertTo-Json -Depth 10)); $Copies.redirect.Before = @(Get-FolderState $Copies.redirect.Base)
        foreach ($set in @('generate', 'whatif', 'validate'), @('asked', 'service', 'redirect')) {
            foreach ($n in $set) { Start-Installer $Copies[$n] $calls[$n] }
            foreach ($n in $set) { $c = $Copies[$n]; $c.Text = $c.Read.Result -replace '\r?\n\s*', ' '; $c.Process.WaitForExit(); $c.ExitCode = $c.Process.ExitCode }
        }
        function Get-Change($Copy) { @(Compare-Object $Copy.Before @(Get-FolderState $Copy.Base) | ForEach-Object { "$($_.SideIndicator) $($_.InputObject)" }) }
    }
    It '-GenerateOnly writes its files to a temporary folder, says where, and changes nothing' {
        $c = $Copies.generate; $c.ExitCode | Should -Be 0 -Because $c.Text
        Get-Change $c | Should -BeNullOrEmpty
        $out = @(Get-ChildItem $c.Temp -Directory -Filter 'wintelefluxana-preview-*'); $out | Should -HaveCount 1
        foreach ($f in 'telegraf.conf', 'dashboard.json', 'hardware-profile.json') { "$($out[0].FullName)\$f" | Should -Exist }
        $c.Text | Should -Match ([regex]::Escape($out[0].Name))
    }
    It '-WhatIf of a repair plans it and changes nothing: no permissions, no incident reports, no saved Grafana token' {
        $c = $Copies.whatif; $c.ExitCode | Should -Be 0 -Because $c.Text
        $c.Text | Should -Match 'WhatIf: nothing was changed'; ($c.Text -replace '\s+', ' ') | Should -Match 'An install would refuse to use it \(exit code 6\)'
        Get-Change $c | Should -BeNullOrEmpty
        $c.Text | Should -Not -Match 'planted-backup' -Because 'anyone could have written that journal'
    }
    It '-Validate changes nothing, also when it fails' {
        $c = $Copies.validate; $c.ExitCode | Should -Be 3 -Because $c.Text
        Get-Change $c | Should -BeNullOrEmpty
    }
    It '-GenerateOnly into the install''s own output folder, asked for, writes its files and touches nothing else there' {
        $c = $Copies.asked; $c.ExitCode | Should -Be 0 -Because $c.Text
        $names = 'telegraf.conf', 'dashboard.json', 'hardware-profile.json', 'overview.json', 'case-display.json'
        $other = @(Get-Change $c | Where-Object { $line = $_; -not @($names | Where-Object { $line.Contains("\setup\output\$_ |") }).Count })
        $other | Should -BeNullOrEmpty
        [IO.File]::ReadAllText("$($c.Setup)\output\telegraf.conf") | Should -Match 'generated by wintelefluxana'
        if (Test-WtfElevated) { Test-AdminOnlyAcl -Path "$($c.Setup)\output\telegraf.conf" | Should -BeTrue -Because 'the tray refuses a setup folder with a file others can change' }
    }
    It '-GenerateOnly does not write its telegraf.conf over the service''s' {
        $c = $Copies.service; $c.ExitCode | Should -Be 2 -Because $c.Text
        $c.Text | Should -Match 'is in a folder of the install'; Get-Change $c | Should -BeNullOrEmpty
    }
    It 'a manifest that leads somewhere else is refused, also by a run that installs nothing' {
        $c = $Copies.redirect; $c.ExitCode | Should -Be 6 -Because $c.Text
        $c.Text | Should -Match 'is not a manifest this install can have written.*Nothing was changed'; Get-Change $c | Should -BeNullOrEmpty
    }
}

Describe 'The output folder of an install, for a run that installs nothing (needs admin)' -Skip:(-not $isAdminD) {
    BeforeEach { $script:root = Join-Path $env:ProgramData ('wtf-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
    AfterEach { if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force } }
    It 'only the files just written get permissions; reports stay' {
        $null = New-RestrictedDirectory -Path "$root\pd"; $out = "$root\pd\output"
        Initialize-OutputDirectory -Path $out -DataRoot "$root\pd" | Should -BeNullOrEmpty
        [void][IO.Directory]::CreateDirectory("$out\incidents"); foreach ($n in 'mine.txt', 'incidents\crash.md', 'dashboard.json', 'telegraf.conf') { [IO.File]::WriteAllText("$out\$n", 'x') }
        $state = { foreach ($n in '', 'mine.txt', 'incidents', 'incidents\crash.md') { "$n $((Get-Acl -LiteralPath (Join-Path $out $n)).Sddl)" } }
        $before = & $state
        Initialize-OutputDirectory -Path $out -DataRoot "$root\pd" -Preview -Written 'dashboard.json', 'telegraf.conf' | Should -BeNullOrEmpty
        & $state | Should -Be $before
        (Get-Acl "$out\dashboard.json").Sddl | Should -Match 'BU\)'; (Get-Acl "$out\telegraf.conf").Sddl | Should -Not -Match 'BU\)'
    }
    It 'a data folder others can change is refused, not taken over' {
        [void][IO.Directory]::CreateDirectory("$root\pd"); $null = & icacls.exe "$root\pd" /grant '*S-1-5-32-545:(OI)(CI)M' /Q; $before = (Get-Acl "$root\pd").Sddl
        Initialize-OutputDirectory -Path "$root\pd\output" -DataRoot "$root\pd" -Preview | Should -Match 'does not change its permissions'
        (Get-Acl "$root\pd").Sddl | Should -Be $before; "$root\pd\output" | Should -Not -Exist
    }
}
