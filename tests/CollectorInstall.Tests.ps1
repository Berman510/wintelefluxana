# 2.0 installs without HWiNFO: the scan with the collector, the profile checks, what is said about missing sensors, and the
# dashboards next to the 1.x ones (src/scripts/CollectorInstall.psm1). The scans run a test double (tests/CollectorDouble.cs);
# how install.ps1 uses them is tested by tests/Invoke-Lifecycle.ps1.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Repo = Get-RepoRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\DashboardKit.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Dashboards.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\SensorProfile.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\CollectorInstall.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\SensorChoices.psm1') -Force
    $script:Tmp = New-TestDirectory 'collector-install'
    $script:Facts = [pscustomobject]@{ ComputerName = 'TEST-PC'; SystemDrive = 'C:'; LogicalProcessors = 16; NvidiaSmiAvailable = $false }
    $script:Doubles = @{}
    function Get-Double([string]$Behaviour) {
        if (-not $script:Doubles[$Behaviour]) {
            $script:Doubles[$Behaviour] = New-CollectorDouble -Dir (Join-Path $script:Tmp "double-$Behaviour") -Behaviour $Behaviour
            if (Test-WtfElevated) { $why = Protect-ServiceTree -Path $script:Doubles[$Behaviour]; if ($why) { throw $why } }      # as installed: an elevated scan refuses a folder an account owns
        }
        $script:Doubles[$Behaviour]
    }
    function New-WorkFolder { $d = Join-Path $script:Tmp ([guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($d); $d }
    function Invoke-DoubleScan([string]$Behaviour, [string]$Work, [int]$TimeoutSec = 60, [string]$Source = 'lhm') {
        $dir = Get-Double $Behaviour
        New-CollectorProfile -Directory $dir -Source $Source -WorkDirectory $Work -ManifestSha256 (Get-TestManifestSha256 $dir) -Seconds 1 -TimeoutSec $TimeoutSec -HostFacts $script:Facts
    }
    $script:Work2 = New-WorkFolder
    $script:Scan = Invoke-DoubleScan 'ok' $script:Work2
    $script:Profile2 = $script:Scan.Path
    $script:Profile1 = Join-Path $script:Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
    # A copy of the scanned profile with some readings' hasValue off (-Without: component and unit).
    function New-ProfileWithout([string[]]$Without) {
        $p = Read-SensorProfile -Path $script:Profile2
        foreach ($r in $p.Readings) { if ("$($r.component) $($r.unit)" -in $Without) { $r.hasValue = $false } }
        $p
    }
}
AfterAll { Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'The sensor scan of a 2.0 install' {
    It 'makes a valid 2.0 hardware profile from the collector''s scan, without HWiNFO' {
        $script:Scan.Profile.SchemaVersion | Should -Be 2
        $script:Scan.Profile.Source | Should -BeExactly 'lhm'
        $script:Scan.Profile.ComputerName | Should -Be 'TEST-PC'
        @((Read-SensorProfile -Path $script:Profile2).Readings).Count | Should -Be 302
        $script:Scan.Warnings | Should -Be @('a test double made this scan')
    }
    It 'gives the collector no .NET startup settings from the caller''s environment' {
        $env:DOTNET_STARTUP_HOOKS = 'C:\evil.dll'; $env:CORECLR_PROFILER = '{0}'
        try { $r = Invoke-DoubleScan 'ok' (New-WorkFolder) } finally { Remove-Item Env:DOTNET_STARTUP_HOOKS, Env:CORECLR_PROFILER }
        $r.Warnings | Should -Be @('a test double made this scan')
    }
    It 'fails with a helpful message and no profile when the scan is <Behaviour>' -ForEach @(
        @{ Behaviour = 'none'; Message = '*found no sensors*virtual machine*no readings from lhm; nothing was written*' }
        @{ Behaviour = 'crash'; Message = '*stopped unexpectedly during the sensor scan (exit code -1073741819; it said: test double: crashing)*' }
        @{ Behaviour = 'garbage'; Message = '*sensor scan could not be used:*' }
        @{ Behaviour = 'nofile'; Message = '*wrote no file*' }
        @{ Behaviour = 'old'; Message = '*Use a collector package made for this version*' }
    ) {
        $work = New-WorkFolder; $err = $null
        try { $null = Invoke-DoubleScan $Behaviour $work } catch { $err = $_ }
        $err | Should -Not -BeNullOrEmpty
        $err.Exception.Message | Should -BeLike $Message
        $err.Exception.Data['ExitCode'] | Should -Be 2
        Test-Path -LiteralPath (Join-Path $work 'hardware-profile.json') | Should -BeFalse
    }
    It 'names HWiNFO''s shared memory when the hwinfo source finds nothing' {
        { Invoke-DoubleScan 'none' (New-WorkFolder) -Source hwinfo } | Should -Throw '*HWiNFO must be running, with Shared Memory Support on*'
    }
    It 'ends a scan that takes too long, with the processes it started' {
        $work = New-WorkFolder; $sw = [Diagnostics.Stopwatch]::StartNew()
        { Invoke-DoubleScan 'hang' $work -TimeoutSec 4 } | Should -Throw '*did not finish within 4 s and was stopped*'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 40
        $child = [int](Get-Content -LiteralPath (Join-Path $work 'child.txt'))
        Get-Process -Id $child -ErrorAction SilentlyContinue | Where-Object ProcessName -eq 'Wtf.Collector' | Should -BeNullOrEmpty
    }
    It 'does not run a collector that was changed after it was checked' {
        $dir = New-CollectorDouble -Dir (Join-Path $script:Tmp 'changed') -Behaviour ok
        $sha = Get-TestManifestSha256 $dir
        [IO.File]::WriteAllText((Join-Path $dir 'lib\Helper.dll'), 'dll changed')
        $work = New-WorkFolder
        { New-CollectorProfile -Directory $dir -Source lhm -WorkDirectory $work -ManifestSha256 $sha -HostFacts $script:Facts } | Should -Throw '*is not intact, so it was not run*'
        @(Get-ChildItem -LiteralPath $work).Count | Should -Be 0
    }
    It 'does not run another intact collector than the one that was checked' {
        $work = New-WorkFolder
        { New-CollectorProfile -Directory (Get-Double 'ok') -Source lhm -WorkDirectory $work -ManifestSha256 ('0' * 64) -HostFacts $script:Facts } | Should -Throw '*is not the one that was checked, so it was not run*'
        @(Get-ChildItem -LiteralPath $work).Count | Should -Be 0
    }
    It 'refuses, elevated, a collector folder that others can change' {
        Mock -ModuleName CollectorInstall Test-WtfElevated { $true }
        Mock -ModuleName CollectorInstall Find-ServiceTrustProblem { [pscustomobject]@{ Path = "$Path"; Problem = 'Users can write'; Scope = 'tree' } }
        { Invoke-DoubleScan 'ok' (New-WorkFolder) } | Should -Throw '*can be changed by non-administrators*so it was not run*'
    }
    It 'runs again only the installed collector that the manifest records' {
        $install = New-WorkFolder
        $dir = New-CollectorDouble -Dir (Join-Path $install 'collector') -Behaviour ok
        $sha = Get-TestManifestSha256 $dir
        $c = Get-InstalledCollector -InstallDir $install -Recorded ([pscustomobject]@{ manifestSha256 = $sha })
        $c.Directory | Should -Be $dir
        $c.ManifestSha256 | Should -Be $sha
        { Get-InstalledCollector -InstallDir $install -Recorded ([pscustomobject]@{ manifestSha256 = 'f' * 64 }) } | Should -Throw
        { Get-InstalledCollector -InstallDir $install -Recorded $null } | Should -Throw '*does not record its collector*'
    }
}

Describe 'The scan part of the collector package''s smoke test' {
    BeforeAll { Import-Module (Join-Path $script:Repo 'tools\CollectorPackage.psm1') -Force }
    It 'passes for a usable scan, and for the documented "no readings" answer' {
        Test-CollectorScan -Package (Get-Double 'ok') -LogDirectory (New-WorkFolder) | Should -BeLike 'scan ok: a hardware profile with 302 readings'
        Test-CollectorScan -Package (Get-Double 'none') -LogDirectory (New-WorkFolder) | Should -BeLike 'scan ok: no sensors here*'
    }
    It 'fails when the scan is <Behaviour>' -ForEach @(
        @{ Behaviour = 'crash'; Message = '*the sensor scan exited -1073741819*' }
        @{ Behaviour = 'garbage'; Message = '*the sensor scan is not usable*' }
        @{ Behaviour = 'nofile'; Message = '*exited 0 and wrote no file*' }
        @{ Behaviour = 'old'; Message = '*the sensor scan exited 2*' }
    ) {
        $dir = Get-Double $Behaviour; $log = New-WorkFolder
        { Test-CollectorScan -Package $dir -LogDirectory $log } | Should -Throw $Message
        @(Get-ChildItem -LiteralPath $log).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $env:ProgramData -Filter 'wtf-collector-smoke-*' -Force).Count | Should -Be 0
    }
}

Describe 'The sensor source of a run that names none' {
    BeforeAll { function New-Recorded($Settings) { [pscustomobject]@{ settings = [pscustomobject]$Settings } } }
    It 'is HWiNFO through the collector for a new install and for an upgrade from 1.x' {
        Get-DefaultSensorSource -HasPackage | Should -BeExactly 'hwinfo'
        Get-DefaultSensorSource -HasPackage -Manifest (New-Recorded @{ interval = '10s' }) | Should -BeExactly 'hwinfo'
    }
    It 'is what 2.0 recorded: the source, or the 1.x plugin' {
        Get-DefaultSensorSource -HasPackage -Manifest (New-Recorded @{ sensorSource = 'lhm' }) | Should -BeExactly 'lhm'
        Get-DefaultSensorSource -HasPackage -Manifest (New-Recorded @{ sensorSource = '' }) | Should -BeExactly ''
    }
    It 'is the 1.x plugin with a 1.x hardware profile, and without a collector package' {
        Get-DefaultSensorSource -HasPackage -ProfilePath $script:Profile1 | Should -BeExactly ''
        Get-DefaultSensorSource -HasPackage -ProfilePath $script:Profile2 | Should -BeExactly 'hwinfo'
        Get-DefaultSensorSource -Manifest (New-Recorded @{ interval = '10s' }) | Should -BeExactly ''
    }
}

Describe 'Which hardware profile a run may use' {
    It 'accepts a 2.0 profile of the chosen source, and a 1.x one without a source' {
        Get-ProfileModeProblem -Path $script:Profile2 -SensorSource lhm | Should -BeNullOrEmpty
        Get-ProfileModeProblem -Path $script:Profile1 | Should -BeNullOrEmpty
        Get-ProfileModeProblem -Path (Join-Path $script:Repo 'tests\fixtures\profiles\v0-rtx3080-amd.json') | Should -BeNullOrEmpty
    }
    It 'refuses the other generation, and the other source' {
        Get-ProfileModeProblem -Path $script:Profile1 -SensorSource lhm | Should -BeLike '*is a 1.x one*'
        Get-ProfileModeProblem -Path $script:Profile2 | Should -BeLike '*is a 2.0 one*Add -SensorSource*'
        Get-ProfileModeProblem -Path $script:Profile2 -SensorSource hwinfo | Should -BeLike "*of 'lhm', not of 'hwinfo'*"
        Get-ProfileModeProblem -Path $script:Profile2 -SensorSource hwinfo -AnySource | Should -BeNullOrEmpty
    }
    It 'reports an unreadable file and a scan only for a 2.0 run (a 1.x run reports it itself)' {
        Get-ProfileModeProblem -Path (Join-Path $script:Tmp 'none.json') -SensorSource lhm | Should -Not -BeNullOrEmpty
        Get-ProfileModeProblem -Path (Join-Path $script:Tmp 'none.json') | Should -BeNullOrEmpty
        Get-ProfileModeProblem -Path (Join-Path $script:Work2 'scan.json') -SensorSource lhm | Should -BeLike '*is a sensor scan, not a hardware profile*'
    }
}

Describe 'What the installer says about the sensor source' {
    It 'says that LibreHardwareMonitor alone can show fewer sensors, and that HWiNFO is the default' {
        $text = @(Get-SensorSourceNote -Source lhm -PawnIO $true) -join "`n"
        $text | Should -BeLike '*LibreHardwareMonitor, without HWiNFO. It can show fewer sensors than HWiNFO, which is the default.*'
        $text | Should -BeLike '*Often missing: some CPU, GPU and memory temperatures*Game FPS and frame times come from Intel PresentMon*-SensorSource hwinfo.*'
        $text | Should -Not -BeLike '*PawnIO*'
    }
    It 'adds what is missing without the PawnIO driver' {
        @(Get-SensorSourceNote -Source lhm -PawnIO $false) -join "`n" | Should -BeLike '*PawnIO driver is not installed*CPU temperatures and power, and the motherboard, fan and memory module sensors*'
    }
    It 'says that HWiNFO must be there when it is the source, and nothing about fewer sensors' {
        $text = @(Get-SensorSourceNote -Source hwinfo -PawnIO $false) -join "`n"
        $text | Should -BeLike '*HWiNFO (the default, and the most complete)*installed and running*'
        $text | Should -Not -Match 'fewer|PawnIO'
    }
}

Describe 'What the summary says about missing sensors' {
    It 'names what has no value and the missing driver' {
        $p = New-ProfileWithout 'cpu celsius', 'cpu watt', 'cpu mhz', 'board celsius', 'board volt', 'board rpm', 'dimm celsius'
        @(Get-SensorGap -SensorProfile $p) | Should -Contain 'CPU temperature'
        $text = @(Get-SensorSummary -SensorProfile $p -PawnIO $false) -join "`n"
        $text | Should -BeLike '*No values for: CPU temperature, CPU power, CPU clock speeds, motherboard temperatures*'
        $text | Should -BeLike '*PawnIO driver*not installed on this PC. *-InstallPawnIO*rescan-hardware.ps1*'
    }
    It 'does not blame the driver when it is there, or for a drive' {
        $p = New-ProfileWithout 'cpu celsius'
        @(Get-SensorSummary -SensorProfile $p -PawnIO $true) -join "`n" | Should -BeLike '*PawnIO driver is installed, so that is not the reason*'
        # Everything but the drive temperatures has a value: a profile as small as that needs.
        $all = 'cpu celsius', 'cpu watt', 'cpu mhz', 'board celsius', 'board volt', 'board rpm', 'dimm celsius', 'gpu celsius'
        $p = [pscustomobject]@{ Source = 'lhm'; Readings = @($all | ForEach-Object { $c, $u = $_ -split ' '; [pscustomobject]@{ component = $c; unit = $u; hasValue = $true } }) }
        @(Get-SensorGap -SensorProfile $p) | Should -Be @('drive temperatures')
        $text = @(Get-SensorSummary -SensorProfile $p -PawnIO $false) -join "`n"
        $text | Should -BeLike '*gave LibreHardwareMonitor no value for: drive temperatures.*'
        $text | Should -Not -BeLike '*PawnIO*'
    }
    It 'finds the driver by its uninstall entry' {
        Test-PawnIOInstalled -Key 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion' | Should -BeTrue
        Test-PawnIOInstalled -Key 'HKLM:\SOFTWARE\wintelefluxana-no-such-key' | Should -BeFalse
    }
}

Describe 'Sensors that are turned off' {
    BeforeAll {
        $script:P2 = Read-SensorProfile -Path $script:Profile2
        function Get-Id([string]$Kind, $From = $script:P2) { @($From.Readings | Where-Object { -not $Kind -or "$($_.component) $($_.unit)" -eq $Kind } | ForEach-Object { Get-SensorChoiceId -Reading $_ }) }
    }
    It 'are not called missing: they are there, and somebody turned them off' {
        $off = Get-Id 'gpu celsius'; $off.Count | Should -BeGreaterThan 0
        (@(Get-SensorGap -SensorProfile $P2 -NotCollected $off) -join ',') | Should -Be (@(Get-SensorGap -SensorProfile $P2) -join ',')
        $lines = @(Get-SensorSummary -SensorProfile $P2 -PawnIO $true -NotCollected $off)
        $lines[1] | Should -Match "^$($off.Count) of them (is|are) turned off"
        $lines -join ' ' | Should -Not -Match 'GPU temperature'
        @(Get-SensorSummary -SensorProfile $P2 -PawnIO $true) -join ' ' | Should -Not -Match 'turned off:'
    }
    It 'a kind without a value is no gap when all of it is turned off, and is one when a part is' {
        $p = New-ProfileWithout 'gpu celsius'; $off = Get-Id 'gpu celsius' $p
        Get-SensorGap -SensorProfile $p | Should -Contain 'GPU temperature'
        Get-SensorGap -SensorProfile $p -NotCollected $off | Should -Not -Contain 'GPU temperature'
        if ($off.Count -gt 1) { Get-SensorGap -SensorProfile $p -NotCollected $off[0] | Should -Contain 'GPU temperature' }
        Get-SensorGap -SensorProfile $p -NotCollected 'something|else' | Should -Contain 'GPU temperature'
    }
    It 'the tray is told the same after a scan' {
        Mock Write-PublicReadFile -ModuleName CollectorInstall { [IO.File]::WriteAllText($Path, $Content) }
        $dir = New-WorkFolder; [IO.File]::WriteAllText("$dir\tray.json", '{ "startFor": "*", "missingReadings": [] }')
        $p = New-ProfileWithout 'gpu celsius'
        Update-TrayMissingReading -TrayDir $dir -SensorProfile $p -NotCollected (Get-Id 'gpu celsius' $p)
        $j = [IO.File]::ReadAllText("$dir\tray.json") | ConvertFrom-Json; $j.missingReadings | Should -Not -Contain 'GPU temperature'; $j.startFor | Should -Be '*'
        Update-TrayMissingReading -TrayDir $dir -SensorProfile $p
        ([IO.File]::ReadAllText("$dir\tray.json") | ConvertFrom-Json).missingReadings | Should -Contain 'GPU temperature'
    }
    It 'cannot be all of them, nor all that have a value' {
        Get-SensorChoiceProblem -SensorProfile $P2 -NotCollected @() | Should -BeNullOrEmpty
        Get-SensorChoiceProblem -SensorProfile $P2 -NotCollected (Get-Id) | Should -Match 'nothing would be collected'
        Get-SensorChoiceProblem -SensorProfile $P2 -NotCollected (Get-Id | Select-Object -Skip 1) | Should -BeNullOrEmpty -Because 'one with a value is left'
        $p = New-ProfileWithout 'gpu celsius'
        $rest = @($p.Readings | Where-Object { $_.hasValue } | ForEach-Object { Get-SensorChoiceId -Reading $_ })
        Get-SensorChoiceProblem -SensorProfile $p -NotCollected $rest | Should -Match 'nothing would be collected'
    }
    It 'ids are compared exactly, and one this PC does not have is named; a game''s only exists while it runs' {
        $id = (Get-Id)[0]
        @(Get-UnknownChoice -SensorProfile $P2 -Id $id, 'gone|x', $id.ToUpperInvariant(), 'presentmon|fps|fps') | Should -Be @('gone|x', $id.ToUpperInvariant())
        @(Get-UnknownChoice -SensorProfile $P2 -Id @()).Count | Should -Be 0
    }
    It 'a collector from before the choices is refused; one that knows them, or does not answer clearly, is not' {
        $dir = Get-Double 'nochoices'
        Get-CollectorChoiceProblem -Directory $dir -ManifestSha256 (Get-TestManifestSha256 $dir) | Should -Match 'older than this installer.*-CollectorDir'
        $dir = Get-Double 'ok'
        Get-CollectorChoiceProblem -Directory $dir -ManifestSha256 (Get-TestManifestSha256 $dir) | Should -BeNullOrEmpty
        { Get-CollectorChoiceProblem -Directory $dir -ManifestSha256 ('0' * 64) } | Should -Throw '*not the one that was checked*'
        # What the real one answers to the same question (src/app/Wtf.Collector/Program.cs).
        [IO.File]::ReadAllText((Join-Path $script:Repo 'src\app\Wtf.Collector\Program.cs')) | Should -Match '"usage: Wtf\.Collector run [^"]*--choices'
    }
    It 'only a collector that clearly does not know --presentmon cannot get the games'' readings' {
        $dir = Get-Double 'nogames'
        Test-CollectorGame -Directory $dir -ManifestSha256 (Get-TestManifestSha256 $dir) | Should -BeFalse
        $dir = Get-Double 'ok'
        Test-CollectorGame -Directory $dir -ManifestSha256 (Get-TestManifestSha256 $dir) | Should -BeTrue
        { Test-CollectorGame -Directory $dir -ManifestSha256 ('0' * 64) } | Should -Throw '*not the one that was checked*'
        # What the real one answers to the same question (src/app/Wtf.Collector/Program.cs).
        [IO.File]::ReadAllText((Join-Path $script:Repo 'src\app\Wtf.Collector\Program.cs')) | Should -Match '"usage: Wtf\.Collector run [^"]*--presentmon'
    }
    It 'a rescan has every command it calls, from the modules it loads' {
        $path = Join-Path $script:Repo 'src\rescan-hardware.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
        $own = @($ast.FindAll({ $args[0] -is [Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object Name)
        $loaded = @([regex]::Matches([IO.File]::ReadAllText($path), "Import-Module \(Join-Path \`$Scripts '([\w.]+)\.psm1'\)") | ForEach-Object { $_.Groups[1].Value })
        $loaded.Count | Should -BeGreaterThan 5
        $known = @(foreach ($m in $loaded) { (Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -PassThru).ExportedFunctions.Keys })
        $called = @($ast.FindAll({ $args[0] -is [Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ } | Select-Object -Unique)
        $ours = @(Get-ChildItem (Join-Path $script:Repo 'src\scripts') -Filter *.psm1 | ForEach-Object { [regex]::Matches([IO.File]::ReadAllText($_.FullName), '(?m)^function ([\w-]+)') } | ForEach-Object { $_.Groups[1].Value })
        @($called | Where-Object { $_ -in $ours -and $_ -notin $known -and $_ -notin $own }) | Should -BeNullOrEmpty
    }
    It 'a rescan uses the recorded choices, and refreshes the list to choose from' {
        $t = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\rescan-hardware.ps1'))
        $t | Should -Match '\$dashArgs\.ChoicesPath = \$choicesFile; \$dashArgs\.CatalogPath'
        $t.IndexOf('Read-SensorChoice -Path $choicesFile') | Should -BeGreaterThan 0
        $t.IndexOf('Read-SensorChoice -Path $choicesFile') | Should -BeLessThan $t.IndexOf('Initialize-OutputDirectory -Path $outputDir') -Because 'an unreadable file stops it before anything is written'
        $t.IndexOf('Get-SensorChoiceProblem') | Should -BeLessThan $t.IndexOf('Copy-Item -LiteralPath $profileFile $installed')
        $t | Should -Match 'Protect-ServiceFile -Path \$catalog'
    }
}

Describe 'The dashboards of a 2.0 PC' {
    BeforeAll {
        $script:Uids = @{ HostName = 'PC-1'; PcUid = 'wintelefluxana-pc-pc-1'; SensorPcUid = 'wintelefluxana-pc2-pc-1'; SensorCaseUid = 'wintelefluxana-case2-pc-1' }
        $script:M1 = [pscustomobject]@{ version = '1.13.1'; mode = 'remote'; dashboardUid = 'wintelefluxana-pc-pc-1'
            settings = [pscustomobject]@{ dashboardTitle = 'My PC'; influxUrl = 'http://influx:8086'; database = 'pcmetrics'; retentionDays = 30; grafanaUrl = 'http://grafana:3000' } }
        $script:M2 = [pscustomobject]@{ version = '2.0.0'; mode = 'remote'; dashboardUid = 'wintelefluxana-pc2-pc-1'
            settings = [pscustomobject]@{ dashboardTitle = 'My PC 2.0'; hardwareProfileSchema = 2; upgradedFrom1x = [pscustomobject]@{ dashboardUid = 'wintelefluxana-pc-pc-1'; dashboardTitle = 'My PC' } } }
    }
    It 'leaves a 1.x run as it was' {
        $p = Get-CollectorDashboardPlan -Manifest $script:M1 -PerPc -Uid 'wintelefluxana-pc-pc-1' -Title 'My PC' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-pc-pc-1'; $p.Title | Should -BeExactly 'My PC'; $p.File | Should -Be 'wintelefluxana.json'
        $p.Replaces, $p.Problem | Should -Be @($null, $null); $p.From1x | Should -BeFalse
    }
    It 'gives an upgrade from 1.x a dashboard of its own, and says so' {
        $p = Get-CollectorDashboardPlan -SensorSource lhm -Manifest $script:M1 -PerPc -Uid 'wintelefluxana-pc-pc-1' -Title 'My PC' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-pc2-pc-1'; $p.Title | Should -BeExactly 'My PC 2.0'
        $p.From1x | Should -BeTrue; $p.Has1x | Should -BeTrue; $p.Replaces | Should -BeExactly 'wintelefluxana-pc-pc-1'
        $p.CaseUid | Should -BeExactly 'wintelefluxana-case2-pc-1'; $p.CaseHostName | Should -Be 'PC-1'; $p.Problem | Should -BeNullOrEmpty
    }
    It 'uses the short title for a dashboard that still has one of the names it was made with' {
        foreach ($t in 'Gaming PC Health & Performance', 'Gaming PC Health & Performance 2.0', 'PC Health & Performance') {
            (Get-CollectorDashboardPlan -SensorSource lhm -PerPc -Uid 'wintelefluxana-pc-pc-1' -Title $t @Uids).Title | Should -BeExactly 'PC Health & Performance'
            (Get-CollectorDashboardPlan -SensorSource lhm -Manifest $script:M2 -PerPc -Uid 'wintelefluxana-pc2-pc-1' -Title $t @Uids).Title | Should -BeExactly 'PC Health & Performance'
        }
    }
    It 'keeps them on later upgrades, still linked to the 1.x one' {
        $p = Get-CollectorDashboardPlan -SensorSource lhm -Manifest $script:M2 -PerPc -Uid 'wintelefluxana-pc2-pc-1' -Title 'My PC 2.0' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-pc2-pc-1'; $p.Title | Should -BeExactly 'My PC 2.0'
        $p.From1x | Should -BeFalse; $p.Has1x | Should -BeTrue; $p.Replaces | Should -BeNullOrEmpty
    }
    It 'has no 1.x dashboard after a new install' {
        $p = Get-CollectorDashboardPlan -SensorSource lhm -PerPc -Uid 'wintelefluxana-pc-pc-1' -Title 'Gaming PC' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-pc2-pc-1'; $p.From1x | Should -BeFalse; $p.Has1x | Should -BeFalse
    }
    It 'uses its own file and uid on a local install, and the case display its screen may already show' {
        $m = $script:M1 | ConvertTo-Json -Depth 5 | ConvertFrom-Json; $m.mode = 'local'; $m.dashboardUid = 'wintelefluxana-gaming'
        $p = Get-CollectorDashboardPlan -SensorSource lhm -Manifest $m -Uid 'wintelefluxana-gaming' -Title 'Gaming PC' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-gaming2'; $p.File | Should -Be 'wintelefluxana2.json'
        $p.CaseUid | Should -BeExactly 'wintelefluxana-case'; $p.CaseHostName | Should -Be ''
    }
    It 'refuses the 1.x dashboard''s uid, now and on later upgrades' {
        foreach ($m in $script:M1, $script:M2) {
            (Get-CollectorDashboardPlan -SensorSource lhm -Manifest $m -PerPc -Uid 'wintelefluxana-pc-pc-1' -UidGiven -Title 'x' @Uids).Problem | Should -BeLike "*is this PC's 1.x dashboard*"
        }
    }
    It 'keeps a uid and title that were given' {
        $p = Get-CollectorDashboardPlan -SensorSource lhm -Manifest $script:M1 -PerPc -Uid 'mine' -UidGiven -Title 'Mine' -TitleGiven @Uids
        $p.Uid | Should -BeExactly 'mine'; $p.Title | Should -BeExactly 'Mine'; $p.Problem | Should -BeNullOrEmpty
    }
    It 'returns to the 1.x dashboard when going back' {
        $p = Get-CollectorDashboardPlan -Manifest $script:M2 -PerPc -Uid 'wintelefluxana-pc2-pc-1' -Title 'My PC 2.0' @Uids
        $p.Uid | Should -BeExactly 'wintelefluxana-pc-pc-1'; $p.Title | Should -BeExactly 'My PC'; $p.Replaces | Should -BeExactly 'wintelefluxana-pc2-pc-1'
    }
    It 'records what removing the 1.x dashboard later needs' {
        $at = [DateTime]::new(2027, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)
        $h = New-UpgradeHistory -Manifest $script:M1 -HostName 'PC-1' -ProfileCopy 'C:\x\hardware-profile-1.x.json' -At $at
        $h.upgradedAt | Should -BeLike '2027-01-02T03:04:05*Z'; $h.dashboardUid | Should -BeExactly 'wintelefluxana-pc-pc-1'; $h.dashboardTitle | Should -Be 'My PC'
        $h.fromVersion | Should -Be '1.13.1'; $h.database | Should -Be 'pcmetrics'; $h.host | Should -Be 'PC-1'; $h.hardwareProfile | Should -Be 'C:\x\hardware-profile-1.x.json'
        $h.retentionDays | Should -BeNullOrEmpty -Because 'the retention of a server that wintelefluxana did not install is not known'
        $m = $script:M1 | ConvertTo-Json -Depth 5 | ConvertFrom-Json; $m.mode = 'local'
        (New-UpgradeHistory -Manifest $m -HostName 'PC-1').retentionDays | Should -Be 30
    }
}

Describe 'The generated 2.0 dashboards' {
    BeforeAll {
        $script:Out = New-WorkFolder
        $script:Files = New-WtfDashboardSet -ProfilePath $script:Profile2 -OutputDir $script:Out -Title 'My PC 2.0' -Uid 'wintelefluxana-pc2-test-pc' -HostName 'TEST-PC' `
            -CaseUid (Get-PcCaseDisplayUid 'TEST-PC') -CaseHostName 'TEST-PC' -LinkHistory
        $script:Main = Get-Content -LiteralPath $script:Files.Dashboard -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:Case = Get-Content -LiteralPath $script:Files.Case -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    It 'are made from the scanned profile, and read only the 2.0 data' {
        $script:Main.uid | Should -BeExactly 'wintelefluxana-pc2-test-pc'
        $text = Get-Content -LiteralPath $script:Files.Dashboard -Raw
        $text | Should -BeLike '*wtf_sensor*'
        $text | Should -Not -BeLike '*FROM \"hwinfo\"*'
    }
    It 'link the 1.x dashboards by the tag that only those have' {
        $link = @($script:Main.links | Where-Object title -eq '1.x history')
        $link.Count | Should -Be 1
        @($link[0].tags) | Should -Be @('wintelefluxana', 'hwinfo')
        @($script:Main.tags) | Should -Not -Contain 'hwinfo'
        $old = New-WtfDashboardSet -ProfilePath $script:Profile1 -OutputDir (New-WorkFolder) -Title 'My PC' -Uid 'wintelefluxana-pc-test-pc' -HostName 'TEST-PC'
        $d = Get-Content -LiteralPath $old.Dashboard -Raw -Encoding UTF8 | ConvertFrom-Json
        @($d.tags) | Should -Contain 'hwinfo'; @($d.tags) | Should -Contain 'wintelefluxana'
        (Get-Content -LiteralPath $old.Case -Raw -Encoding UTF8 | ConvertFrom-Json).uid | Should -BeExactly 'wintelefluxana-case'
    }
    It 'have no 1.x menu without a 1.x dashboard' {
        $f = New-WtfDashboardSet -ProfilePath $script:Profile2 -OutputDir (New-WorkFolder) -Title 'x' -Uid 'wintelefluxana-gaming2' -CaseUid 'wintelefluxana-case'
        $d = Get-Content -LiteralPath $f.Dashboard -Raw -Encoding UTF8 | ConvertFrom-Json
        @($d.links | Where-Object title -eq '1.x history').Count | Should -Be 0
        (Get-Content -LiteralPath $f.Case -Raw -Encoding UTF8 | ConvertFrom-Json).uid | Should -BeExactly 'wintelefluxana-case'
    }
    It 'have a case display of this PC alone, which cannot replace the 1.x PCs'' one' {
        $script:Case.uid | Should -BeExactly 'wintelefluxana-case2-test-pc'
        $script:Case.title | Should -BeLike '*: TEST-PC'
        $v = @($script:Case.templating.list | Where-Object name -eq 'host')[0]
        $v.type | Should -Be 'constant'; $v.query | Should -Be 'TEST-PC'
    }
    It 'include the canvas overview of this PC, which links to its full dashboard' {
        $f = New-WtfDashboardSet -ProfilePath $script:Profile2 -OutputDir (New-WorkFolder) -Title 'x' -Uid 'wintelefluxana-gaming2' -CanvasHostName 'TEST-PC' -CanvasSettingsPath (Join-Path $script:Out 'none.json')
        $d = Get-Content -LiteralPath $f.Canvas -Raw -Encoding UTF8 | ConvertFrom-Json
        $d.uid | Should -BeExactly 'wtf-canvas-test-pc' -Because 'one made by hand with 2.1.0 is updated, not doubled'
        @($d.links | Where-Object title -eq 'Full dashboard')[0].url | Should -BeExactly '/d/wintelefluxana-gaming2'
        @($d.tags) | Should -Contain (Get-PcDashboardTag)
    }
    It 'follow the owner''s canvas settings' {
        $o = New-WorkFolder; $set = Join-Path $o 'canvas-settings.json'
        $make = { (Get-Content -LiteralPath (New-WtfDashboardSet -ProfilePath $script:Profile2 -OutputDir $o -Title 'x' -Uid 'u' -CanvasHostName 'TEST-PC' -CanvasSettingsPath $set).Canvas -Raw) }
        $plain = & $make
        [IO.File]::WriteAllText($set, '{"schemaVersion":1,"textSize":"large"}')
        & $make | Should -Not -BeExactly $plain
    }
    It 'are made without the canvas overview when that fails, and an earlier file of it goes' {
        $o = New-WorkFolder; $set = Join-Path $o 'canvas-settings.json'
        [IO.File]::WriteAllText($set, 'not json'); [IO.File]::WriteAllText((Join-Path $o 'canvas.json'), 'old')
        $f = New-WtfDashboardSet -ProfilePath $script:Profile2 -OutputDir $o -Title 'x' -Uid 'u' -CanvasHostName 'TEST-PC' -CanvasSettingsPath $set -WarningVariable warned -WarningAction SilentlyContinue
        $f.Canvas | Should -BeNullOrEmpty; Test-Path -LiteralPath (Join-Path $o 'canvas.json') | Should -BeFalse
        Test-Path -LiteralPath $f.Dashboard | Should -BeTrue
        "$warned" | Should -BeLike 'The Canvas overview was not made:*'
    }
    It 'have no canvas overview from a 1.x profile' {
        $f = New-WtfDashboardSet -ProfilePath $script:Profile1 -OutputDir (New-WorkFolder) -Title 'x' -Uid 'u' -CanvasHostName 'TEST-PC'
        $f.Canvas | Should -BeNullOrEmpty
    }
    It 'open <To> first: <Link>' -ForEach @(
        @{ To = 'canvas'; Link = 'https://g.lan/d/main-1'; Expected = 'https://g.lan/d/canvas-1' }
        @{ To = 'canvas'; Link = 'https://g.lan/grafana/d/main-1/pc-health?orgId=1&from=now-6h'; Expected = 'https://g.lan/grafana/d/canvas-1?orgId=1&from=now-6h' }
        @{ To = 'main'; Link = 'https://g.lan/d/canvas-1/canvas-overview'; Expected = 'https://g.lan/d/main-1' }
        @{ To = 'canvas'; Link = 'https://g.lan/d/main-10/other'; Expected = 'https://g.lan/d/main-10/other' }
        @{ To = 'canvas'; Link = 'https://ha.lan/a0d7b954_grafana'; Expected = 'https://ha.lan/a0d7b954_grafana' }
        @{ To = 'canvas'; Link = ''; Expected = '' }
    ) {
        Resolve-DashboardLink -Link $Link -MainUid 'main-1' -CanvasUid 'canvas-1' -OpenUid "$To-1" | Should -BeExactly $Expected
    }
    It 'keeps every case display uid within Grafana''s 40 characters' {
        (Get-PcCaseDisplayUid ('A' * 63)).Length | Should -Be 40
        Get-PcCaseDisplayUid 'My_PC' | Should -BeExactly 'wintelefluxana-case2-my-pc'
    }
    It 'refuses a PC''s own case display from a 1.x profile' {
        { & (Join-Path $script:Repo 'src\scripts\New-CaseDisplayDashboard.ps1') -ProfilePath $script:Profile1 -OutFile (Join-Path $script:Out 'x.json') -HostName 'PC' } | Should -Throw '*-HostName needs a 2.0 hardware profile*'
    }
    It 'names a device that was replaced in the same place' {
        $a = Read-SensorProfile -Path $script:Profile2; $b = Read-SensorProfile -Path $script:Profile2
        foreach ($r in $b.Readings) { if ($r.sensor -eq 'gpu[0]') { $r.sourceSensorName = 'Another GPU' } }
        $d = Compare-HardwareProfileDevice -Old $a -New $b
        $d.Added | Should -Be @('gpu[0]: Another GPU')
        @($d.Removed).Count | Should -Be 1
        @((Compare-HardwareProfileDevice -Old $a -New $a).Added).Count | Should -Be 0
    }
}

Describe 'The delivery check of a 2.0 install' {
    BeforeAll {
        $script:Reply = { param($written, $state) [pscustomobject]@{ series = @([pscustomobject]@{ name = 'wtf_collector_health'; columns = @('time', 'written', 'readings', 'state'); values = @(, @('1970-01-01T00:00:00Z', $written, 9, $state)) }) } }
        $script:Say = @{ Source = 'lhm'; HostName = 'PC-1'; Seconds = 90; Log = 'C:\x\telegraf.log' }
    }
    It 'reads what the collector says it wrote' {
        $h = ConvertFrom-CollectorHealth (& $script:Reply 452 'ok')
        $h.Written | Should -Be 452; $h.Readings | Should -Be 9; $h.State | Should -Be 'ok'
        ConvertFrom-CollectorHealth ([pscustomobject]@{ statement_id = 0 }) | Should -BeNullOrEmpty
        (ConvertFrom-CollectorHealth (& $script:Reply $null 'failed')).Written | Should -Be 0
    }
    It 'says which part did not deliver' {
        Get-CollectorDeliveryProblem -Health $null @Say | Should -BeLike '*did not report within 90 s*'
        Get-CollectorDeliveryProblem -Health (ConvertFrom-CollectorHealth (& $script:Reply 0 'failed')) @Say | Should -BeLike '*runs, but wrote no sensor readings*its state: failed*'
        Get-CollectorDeliveryProblem -Health (ConvertFrom-CollectorHealth (& $script:Reply 5 'ok')) @Say | Should -BeLike '*wrote 5 sensor readings, but*'
    }
}
