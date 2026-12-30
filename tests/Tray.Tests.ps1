# The tray's logic (src/scripts/Tray.psm1) and the collector status output it reads
# (New-TelegrafConfig.ps1 -StatusFile), including a run of the real Telegraf binary.
BeforeDiscovery { $script:isAdminDiscovery = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
BeforeAll {
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Tray.psm1') -Force
    $script:Telegraf = Get-TestTelegraf
    $script:T0 = 1796797500L
    function New-Rec([string]$Name, [long]$Ts, [hashtable]$Tags, [hashtable]$Fields) { [pscustomobject]@{ name = $Name; timestamp = $Ts; tags = [pscustomobject]$Tags; fields = [pscustomobject]$Fields } }
    # One collection interval: the records Telegraf writes for it.
    function New-Interval([long]$Ts, [double]$Hw = 100, [double]$Written = 50, [double]$Errors = 0, [double]$Dropped = 0, [double]$FileWritten = 20, [double]$Buffer = 0) {
        New-Rec 'internal_agent' $Ts @{ wtf_collector = 'wintelefluxana' } @{ metrics_gathered = $Hw + 10; metrics_written = $Written + $FileWritten }
        New-Rec 'internal_gather' $Ts @{ input = 'execd'; alias = 'hwinfo'; wtf_collector = 'wintelefluxana' } @{ metrics_gathered = $Hw; errors = 0 }
        New-Rec 'internal_write' $Ts @{ output = 'influxdb'; wtf_collector = 'wintelefluxana' } @{ metrics_written = $Written; errors = $Errors; metrics_dropped = $Dropped; buffer_size = $Buffer; buffer_limit = 1000 }
        New-Rec 'internal_write' $Ts @{ output = 'file'; wtf_collector = 'wintelefluxana' } @{ metrics_written = $FileWritten; errors = 0; metrics_dropped = 0; buffer_size = 0; buffer_limit = 1000 }
    }
    function Get-Now([long]$Ts) { [DateTimeOffset]::FromUnixTimeSeconds($Ts) }
    function Write-Lines([string]$Path, [object[]]$Records, [string]$Tail = '') {
        $text = (($Records | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 }) -join "`n") + "`n" + $Tail
        [IO.File]::WriteAllText($Path, $text)
    }
}

Describe 'Tray health (Get-TrayHealth)' {
    It 'is healthy when the service runs, status is fresh, HWiNFO readings increase and InfluxDB writes' {
        $r = @(New-Interval $T0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 120)
        $h = Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 15))
        $h.Collector.State | Should -Be Healthy; $h.HWiNFO.State | Should -Be Healthy; $h.InfluxDB.State | Should -Be Healthy
        $h.HWiNFO.Detail | Should -Match '150 readings'
        $h.Overall | Should -Be Healthy
    }
    It 'reports a stopped or missing service as unavailable, and does not guess the rest' {
        $r = @(New-Interval $T0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 120)
        $h = Get-TrayHealth -Records $r -ServiceState Stopped -Now (Get-Now ($T0 + 15))
        $h.Collector.State | Should -Be Unavailable; $h.Collector.Detail | Should -Match 'stopped'
        $h.HWiNFO.State | Should -Be Unknown; $h.InfluxDB.State | Should -Be Unknown; $h.Overall | Should -Be Unavailable
        (Get-TrayHealth -Records @() -ServiceState Missing).Collector.Detail | Should -Match 'not installed'
    }
    It 'reports old status as stale, not healthy' {
        $r = @(New-Interval $T0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 120)
        $h = Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 200))
        $h.Collector.State | Should -Be Stale; $h.InfluxDB.State | Should -Be Unknown
    }
    It 'reports HWiNFO as degraded when its count stops increasing (closed, or Free''s 12-hour limit)' {
        $r = @(New-Interval $T0 -Hw 500) + @(New-Interval ($T0 + 10) -Hw 500 -Written 120)
        $h = Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))
        $h.HWiNFO.State | Should -Be Degraded; $h.HWiNFO.Detail | Should -Match '12 h'
    }
    It 'says unknown, not healthy, after a counter reset (Telegraf restarted)' {
        $r = @(New-Interval $T0 -Hw 5000 -Written 4000) + @(New-Interval ($T0 + 10) -Hw 30 -Written 10)
        $h = Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))
        $h.HWiNFO.State | Should -Be Unknown; $h.InfluxDB.State | Should -Be Unknown
    }
    It 'does not call InfluxDB healthy because the status file output succeeds' {
        # InfluxDB down: its writes stall with errors, while the file output keeps writing.
        $r = @(New-Interval $T0 -Written 100 -Errors 2 -FileWritten 20) + @(New-Interval ($T0 + 10) -Hw 250 -Written 100 -Errors 3 -FileWritten 40 -Buffer 400)
        $h = Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))
        $h.InfluxDB.State | Should -Be Degraded; $h.InfluxDB.Detail | Should -Match 'cannot write.*40% full'
        $h.Overall | Should -Be Degraded
    }
    It 'reports dropped data, and an idle output as unknown rather than healthy' {
        $r = @(New-Interval $T0 -Written 100 -Dropped 0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 100 -Dropped 50 -Buffer 1000)
        (Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))).InfluxDB.Detail | Should -Match 'dropped'
        $r = @(New-Interval $T0 -Written 100) + @(New-Interval ($T0 + 10) -Hw 250 -Written 100)
        (Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))).InfluxDB.State | Should -Be Unknown
    }
    It 'needs two samples, and says when HWiNFO is not part of the configuration' {
        $h = Get-TrayHealth -Records @(New-Interval $T0) -ServiceState Running -Now (Get-Now ($T0 + 2))
        $h.HWiNFO.Detail | Should -Match 'second sample'; $h.InfluxDB.Detail | Should -Match 'second sample'
        $r = @(New-Interval $T0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 120) | Where-Object { $_.tags.alias -ne 'hwinfo' }
        (Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 12))).HWiNFO.State | Should -Be Unsupported
        (Get-TrayHealth -Records @() -ServiceState Running -StatusFileExists $false).Collector.Detail | Should -Match 'no status file'
    }
}

Describe 'The 2.0 collector''s health in the tray (wtf_collector_health)' {
    BeforeAll {
        # One interval of a 2.0 PC: Telegraf's own records, and the collector's line unless -State is ''.
        function New-Interval2([long]$Ts, [string]$State = 'ok', [int]$Readings = 420, [int]$Written = 420, [int]$Errors = 0, [string]$Source = 'hwinfo') {
            New-Rec 'internal_gather' $Ts @{ input = 'execd'; alias = 'wtf'; wtf_collector = 'wintelefluxana' } @{ metrics_gathered = 10 * ($Ts - $T0) + 5; errors = 0 }
            New-Rec 'internal_write' $Ts @{ output = 'influxdb'; wtf_collector = 'wintelefluxana' } @{ metrics_written = 10 * ($Ts - $T0) + 5; errors = 0; metrics_dropped = 0; buffer_size = 0; buffer_limit = 1000 }
            if ($State) { New-Rec 'wtf_collector_health' $Ts @{ source = $Source } @{ readings = $Readings; written = $Written; errors = $Errors; poll_ms = 3.1; state = $State } }
        }
        function Get-Health2([object[]]$Records, [string]$Source = 'hwinfo', [string]$FrameProblem = '') {
            $end = ($Records | ForEach-Object { [long]$_.timestamp } | Measure-Object -Maximum).Maximum
            Get-TrayHealth -Records $Records -ServiceState Running -Now (Get-Now ($end + 2)) -SensorSource $Source -FrameProblem $FrameProblem
        }
        $script:Repo = Split-Path -Parent $PSScriptRoot
    }
    It 'is healthy when the collector writes readings, named after its source' {
        $h = Get-Health2 (@(New-Interval2 $T0) + @(New-Interval2 ($T0 + 10)))
        $h.HWiNFO.State | Should -Be Healthy; $h.HWiNFO.Detail | Should -Be '420 readings in the last interval'; $h.Overall | Should -Be Healthy; $h.SensorName | Should -Be 'HWiNFO'
        $h = Get-Health2 (@(New-Interval2 $T0 -Source lhm) + @(New-Interval2 ($T0 + 10) -Source lhm)) lhm
        $h.HWiNFO.State | Should -Be Healthy; $h.SensorName | Should -Be 'Sensors'
        # HWiNFO polled more often than it updates: nothing new to write, and nothing wrong.
        $h = Get-Health2 (@(New-Interval2 $T0) + @(New-Interval2 ($T0 + 10) repeated 420 0))
        $h.HWiNFO.State | Should -Be Healthy; $h.HWiNFO.Detail | Should -Be '420 readings in the last interval'
    }
    It 'says <Want> for <Case>' -TestCases @(
        @{ Case = 'HWiNFO closed'; State = 'failed'; Src = 'hwinfo'; Want = 'HWiNFO closed' }
        @{ Case = 'LibreHardwareMonitor failing'; State = 'failed'; Src = 'lhm'; Want = 'LibreHardwareMonitor could not read' }
        @{ Case = 'no sensors at all'; State = 'empty'; Src = 'lhm'; Want = 'LibreHardwareMonitor found no sensors' }
        @{ Case = 'a clock that was set back'; State = 'future'; Src = 'hwinfo'; Want = 'clock do not agree' }
        @{ Case = 'a state from a later version'; State = 'melted'; Src = 'hwinfo'; Want = 'does not know' }
    ) {
        $bad = @(New-Interval2 ($T0 + 10) $State 0 0 1 $Src)
        (Get-Health2 (@(New-Interval2 $T0 -Source $Src) + $bad) $Src).HWiNFO.State | Should -Be Healthy -Because 'one gather without readings happens'
        $h = Get-Health2 (@(New-Interval2 $T0 -Source $Src) + $bad + @(New-Interval2 ($T0 + 20) $State 0 0 1 $Src)) $Src
        $h.HWiNFO.State | Should -Be Degraded; $h.HWiNFO.Detail | Should -Match $Want; $h.Overall | Should -Be Degraded
    }
    It 'says so when readings are read but none can be stored, and when they come with errors' {
        $h = Get-Health2 (@(New-Interval2 $T0) + @(New-Interval2 ($T0 + 10) ok 420 0 420))
        $h.HWiNFO.State | Should -Be Degraded; $h.HWiNFO.Detail | Should -Match '420 were read, none could be written'
        $h = Get-Health2 (@(New-Interval2 $T0) + @(New-Interval2 ($T0 + 10) ok 420 418 2))
        $h.HWiNFO.State | Should -Be Degraded; $h.HWiNFO.Detail | Should -Match 'with 2 errors'
    }
    It 'gives a starting collector time, then says that it is not reporting' {
        $quiet = { param($n, $step) foreach ($i in 1..$n) { New-Interval2 ($T0 + $step * $i) '' } }
        (Get-Health2 @(& $quiet 2 10)).HWiNFO.State | Should -Be Unknown
        (Get-Health2 @(& $quiet 5 1)).HWiNFO.Detail | Should -Match 'first report'
        $h = Get-Health2 @(New-Interval2 $T0 failed 0 0 1)
        $h.HWiNFO.State | Should -Be Unknown -Because 'one bad gather is no failure, also when it is the first'; $h.HWiNFO.Detail | Should -Match 'second report'
        foreach ($r in @(& $quiet 6 10), @(& $quiet 10 1), @(@(New-Interval2 $T0) + @(& $quiet 6 10))) {
            $h = Get-Health2 $r
            $h.HWiNFO.State | Should -Be Degraded; $h.HWiNFO.Detail | Should -Match 'stopped reporting'
        }
    }
    It 'does not take another source''s line for this PC''s, and keeps the misnamed game notice' {
        (Get-Health2 (@(New-Interval2 $T0 -Source hwinfo) + @(New-Interval2 ($T0 + 10) -Source hwinfo)) lhm).HWiNFO.State | Should -Be Unknown
        (Get-Health2 (@(New-Interval2 $T0) + @(New-Interval2 ($T0 + 10))) hwinfo 'restart HWiNFO: x').HWiNFO.State | Should -Be Degraded
    }
    It 'names the kinds of readings this PC does not give, and why' {
        $s = [pscustomobject]@{ SensorSource = 'lhm'; MissingReadings = @('CPU temperature', 'CPU power', 'fan speeds from the motherboard') }
        $g = Get-TraySensorGap -Settings $s -PawnIO $false
        $g.Text | Should -BeExactly 'Not measured: CPU temperature, CPU power and 1 more - the PawnIO driver is not installed'
        $g.Detail | Should -Match 'fan speeds from the motherboard'; $g.Detail | Should -Match '-InstallPawnIO'
        (Get-TraySensorGap -Settings $s -PawnIO $true).Text | Should -Match 'last hardware scan found none'
        $s.MissingReadings = @('drive temperatures'); (Get-TraySensorGap -Settings $s -PawnIO $false).Text | Should -Not -Match 'PawnIO'
        $s.SensorSource = 'hwinfo'; (Get-TraySensorGap -Settings $s -PawnIO $false).Text | Should -BeExactly 'Not measured: drive temperatures - HWiNFO did not list them'
        $s.MissingReadings = @(); Get-TraySensorGap -Settings $s | Should -BeNullOrEmpty
        $s.SensorSource = ''; $s.MissingReadings = @('CPU power'); Get-TraySensorGap -Settings $s | Should -BeNullOrEmpty
    }
    It 'looks for PawnIO where the installer does' {
        $inTray = InModuleScope Tray { $script:PawnIOKeys }
        $src = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\scripts\CollectorInstall.psm1'))
        foreach ($k in $inTray) { $src.Contains("'$k'") | Should -BeTrue -Because $k }
    }
    It 'reads the source and the missing kinds from tray.json, and refuses anything else there' {
        $p = Join-Path $TestDrive 'tray2.json'
        [IO.File]::WriteAllText($p, '{ "version": "2.0.0", "sensorSource": "lhm", "missingReadings": ["CPU power", "x\ny", "C:\\Users\\someone", "drive temperatures"] }')
        $s = Read-TraySettings -Path $p
        $s.SensorSource | Should -BeExactly 'lhm'; $s.MissingReadings | Should -Be @('CPU power', 'drive temperatures')
        [IO.File]::WriteAllText($p, '{ "version": "2.0.0", "sensorSource": "other" }')
        $s = Read-TraySettings -Path $p
        $s.SensorSource | Should -BeExactly ''; @($s.MissingReadings).Count | Should -Be 0
    }
    It 'reads tray.json again when it was written, and keeps what it had while it cannot be read' {
        $file = Join-Path $script:Repo 'src\scripts\Start-Tray.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        $code = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Update-TraySetting', 'Update-Health' }, $true) | Sort-Object Name | ForEach-Object { $_.Extent.Text })
        $code[0] | Should -Match 'Update-TraySetting' -Because 'every look at the status starts with it'
        $r = & {
            param($code, $SettingsPath)
            $script:settings = $null; $script:settingsError = $null; $script:settingsWritten = $null
            . ([scriptblock]::Create($code))
            $n = 0
            foreach ($text in '{ not json', '{ "sensorSource": "lhm", "missingReadings": ["CPU power"] }', '{ "sensorSource": "lhm", "missingReadings": [] }', '{ not json') {
                [IO.File]::WriteAllText($SettingsPath, $text); [IO.File]::SetLastWriteTimeUtc($SettingsPath, [DateTime]::UtcNow.AddMinutes($n++))
                Update-TraySetting
                "$([bool]$script:settings)|$(if ($script:settings) { $script:settings.MissingReadings.Count })|$([bool]$script:settingsError)"
            }
            $same = $script:settings; [IO.File]::WriteAllText($SettingsPath, '{ "sensorSource": "hwinfo" }'); Update-TraySetting; $first = $script:settings; Update-TraySetting
            "$([object]::ReferenceEquals($same, $first))|$([object]::ReferenceEquals($first, $script:settings))"
        } $code[1] (Join-Path $TestDrive 'tray3.json')
        $r | Should -Be @('False||True', 'True|1|False', 'True|0|False', 'True|0|False', 'False|True')
    }
    It 'is told by the installer, and again after a hardware scan, which changes nothing else' {
        $install = [IO.File]::ReadAllText((Join-Path $script:Repo 'src\install.ps1'))
        $install | Should -Match 'sensorSource = "\$SensorSource"; missingReadings = @\(if \(\$SensorSource\) \{ Get-SensorGap -SensorProfile \$sensorProfile -NotCollected \$choices\.NotCollected \}\)'
        $install | Should -Match 'startFor = \$\(if \(\$usersGroup\) \{ ''\*'' \} else \{ \$trayUserSid \}\)' -Because 'the startup entry is the same for every account: the app looks here whose tray it is'
        [IO.File]::ReadAllText((Join-Path $script:Repo 'src\rescan-hardware.ps1')) | Should -Match 'Update-TrayMissingReading -TrayDir'
        Import-Module (Join-Path $script:Repo 'src\scripts\CollectorInstall.psm1') -Force
        $dir = Join-Path $TestDrive 'tray-rescan'; [void][IO.Directory]::CreateDirectory($dir)
        Mock Write-PublicReadFile -ModuleName CollectorInstall { [IO.File]::WriteAllText($Path, $Content) }
        [IO.File]::WriteAllText("$dir\tray.json", '{ "version": "2.0.0", "dashboardUrl": null, "remote": true, "intervalSeconds": 10, "sensorSource": "lhm", "missingReadings": [] }')
        $r = { param($c, $u) [pscustomobject]@{ component = $c; unit = $u; hasValue = $true } }
        $all = @((& $r cpu celsius), (& $r cpu watt), (& $r cpu mhz), (& $r board celsius), (& $r board volt), (& $r board rpm), (& $r dimm celsius), (& $r gpu celsius))
        foreach ($case in @(@{ Readings = $all; Want = @('drive temperatures') }, @{ Readings = $all + (& $r drive celsius); Want = @() })) {
            Update-TrayMissingReading -TrayDir $dir -SensorProfile ([pscustomobject]@{ Readings = $case.Readings })
            $s = Read-TraySettings -Path "$dir\tray.json"
            @($s.MissingReadings) | Should -Be $case.Want; $s.Version | Should -Be '2.0.0'; $s.Remote | Should -BeTrue; $s.SensorSource | Should -Be 'lhm'
        }
        [IO.File]::ReadAllText("$dir\tray.json") | Should -Match '"missingReadings":\s*\[\s*\]'
    }
}

Describe 'Reading the status file (Read-TrayStatusFile)' {
    BeforeEach { $script:d = New-TestDirectory 'wtf-tray'; $script:f = Join-Path $d 'collector.json' }
    AfterEach { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    It 'skips a partial last line and malformed lines, and keeps the rest' {
        Write-Lines $f (@(New-Interval $T0) + @(New-Interval ($T0 + 10))) '{"fields":{"metrics_wri'
        Add-Content -LiteralPath $f -Value 'not json'
        $s = Read-TrayStatusFile -Path $f -Now (Get-Now ($T0 + 20))
        $s.Exists | Should -BeTrue; $s.Records.Count | Should -Be 8; $s.Skipped | Should -Be 1
    }
    It 'reads only the end of a large file, dropping the line cut in half' {
        $many = foreach ($i in 0..199) { New-Interval ($T0 + 10 * $i) }
        Write-Lines $f $many
        $s = Read-TrayStatusFile -Path $f -MaxBytes 4096 -Now (Get-Now ($T0 + 3000))
        $s.Records.Count | Should -BeGreaterThan 4
        $s.Records.Count | Should -BeLessThan 40
        $s.Skipped | Should -Be 0
        ($s.Records | ForEach-Object timestamp | Measure-Object -Maximum).Maximum | Should -Be ($T0 + 1990)
    }
    It 'drops records with a timestamp in the future' {
        Write-Lines $f (@(New-Interval $T0) + @(New-Interval ($T0 + 7200)))
        $s = Read-TrayStatusFile -Path $f -Now (Get-Now ($T0 + 10))
        $s.Records.Count | Should -Be 4; $s.Skipped | Should -Be 4
    }
    It 'also reads the newest rotated file when the current one has just been started' {
        Write-Lines (Join-Path $d 'collector.2026-12-09T06-00-00.json') (@(New-Interval $T0) + @(New-Interval ($T0 + 10)) + @(New-Interval ($T0 + 20)))
        Write-Lines $f @(New-Interval ($T0 + 30))
        $s = Read-TrayStatusFile -Path $f -Now (Get-Now ($T0 + 31))
        @($s.Records | ForEach-Object timestamp | Select-Object -Unique).Count | Should -Be 4
        # Also when the new one has a whole interval of a PC with many inputs: one sample says nothing about InfluxDB.
        Write-Lines $f (@(New-Interval ($T0 + 30)) + @(foreach ($i in 1..20) { New-Rec 'internal_gather' ($T0 + 30) @{ input = "i$i" } @{ errors = 0 } }))
        $s = Read-TrayStatusFile -Path $f -Now (Get-Now ($T0 + 31))
        @($s.Records | ForEach-Object timestamp | Select-Object -Unique) | Should -Be @($T0, ($T0 + 10), ($T0 + 20), ($T0 + 30))
        # Both together stay within the limit: a full current file leaves nothing for the older one.
        @((Read-TrayStatusFile -Path $f -MaxBytes 1024 -Now (Get-Now ($T0 + 31))).Records | ForEach-Object timestamp | Select-Object -Unique) | Should -Be @($T0 + 30)
    }
    It 'reports a missing file, and reads while Telegraf holds the file open for writing' {
        (Read-TrayStatusFile -Path $f).Exists | Should -BeFalse
        Write-Lines $f (@(New-Interval $T0) + @(New-Interval ($T0 + 10)))
        $w = [IO.File]::Open($f, [IO.FileMode]::Append, [IO.FileAccess]::Write, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
        try { (Read-TrayStatusFile -Path $f -Now (Get-Now ($T0 + 12))).Records.Count | Should -Be 8 } finally { $w.Dispose() }
    }
}

Describe 'Tray settings, links and versions' {
    It 'keeps only valid values from tray.json' {
        $d = New-TestDirectory 'wtf-tray'; $p = Join-Path $d 'tray.json'
        @{ version = '1.4.0'; dashboardUrl = 'http://127.0.0.1:3000/d/wintelefluxana-gaming'; caseDisplayUrl = 'javascript:alert(1)'; statusFile = 'C:\ProgramData\wintelefluxana\status\collector.json'
           setupDir = '\\server\share\setup'; serviceName = 'svc & calc'; intervalSeconds = 10 } | ConvertTo-Json | Set-Content -LiteralPath $p -Encoding UTF8
        $s = Read-TraySettings -Path $p
        $s.Version | Should -Be '1.4.0'; $s.DashboardUrl | Should -Match '^http://127\.0\.0\.1:3000/'
        $s.CaseDisplayUrl | Should -BeNullOrEmpty; $s.SetupDir | Should -BeNullOrEmpty
        $s.Remote | Should -BeFalse
        $s.ServiceName | Should -Be 'wintelefluxana-telegraf'; $s.StatusFile | Should -Match 'collector\.json$'
        Remove-Item -LiteralPath $d -Recurse -Force
    }
    It 'a remote install without a link: no link (also from the {} that 1.7.0 wrote), and the tray knows it is remote' {
        $d = New-TestDirectory 'wtf-tray'; $p = Join-Path $d 'tray.json'
        [IO.File]::WriteAllText($p, '{ "version": "1.7.0", "dashboardUrl": { }, "caseDisplayUrl": { }, "remote": true, "intervalSeconds": 10 }')
        $s = Read-TraySettings -Path $p
        $s.DashboardUrl | Should -BeNullOrEmpty; $s.CaseDisplayUrl | Should -BeNullOrEmpty; $s.Remote | Should -BeTrue
        $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\scripts\Start-Tray.ps1'))
        $src | Should -Match ([regex]::Escape("'Dashboard: open it in your Grafana'"))
        Remove-Item -LiteralPath $d -Recurse -Force
    }
    It 'opens only absolute http(s) links without credentials' {
        foreach ($ok in 'http://127.0.0.1:3000/d/x?kiosk&autofitpanels', 'https://grafana.example/d/x') { Test-TrayUrl $ok | Should -BeTrue -Because $ok }
        foreach ($bad in 'file:///C:/Windows/System32/calc.exe', 'javascript:alert(1)', 'http://user:pw@host/', '/d/x', 'calc.exe', '') { Test-TrayUrl $bad | Should -BeFalse -Because $bad }
    }
    It 'compares versions and builds the release page from the version only' {
        Compare-TrayVersion -Current 1.3.0 -Latest v1.4.0 | Should -Be 1
        Compare-TrayVersion -Current 1.10.0 -Latest 1.9.0 | Should -Be -1
        Compare-TrayVersion -Current 1.3.0 -Latest 'v1.3.0' | Should -Be 0
        Compare-TrayVersion -Current 1.3.0 -Latest 'latest; rm' | Should -BeNullOrEmpty
        Get-TrayReleaseUrl 'v1.4.0' | Should -Be 'https://github.com/Berman510/wintelefluxana/releases/tag/v1.4.0'
        { Get-TrayReleaseUrl 'v1.4.0/../../evil' } | Should -Throw
    }
}

Describe 'A package that is newer than the collector (setup not run yet)' {
    BeforeAll {
        $script:Pkg = New-TestDirectory 'wtf-pkg'
        [void][IO.Directory]::CreateDirectory("$($script:Pkg)\msi"); Set-Content "$($script:Pkg)\msi\Open-Setup.ps1" 'x'
        function New-Package([string]$Version, [string]$Folder = $script:Pkg) { [pscustomobject]@{ Version = $Version; InstallFolder = $Folder } }
    }
    AfterAll { Remove-Item -LiteralPath $script:Pkg -Recurse -Force }
    It 'is pending when the package is newer, with the script that opens its setup' {
        $p = Get-TrayPendingSetup -InstalledVersion '1.14.0' -Package (New-Package '1.15.0' "$($script:Pkg)\")
        $p.Version | Should -Be '1.15.0'
        $p.Folder | Should -Be $script:Pkg
        $p.OpenSetup | Should -Be "$($script:Pkg)\msi\Open-Setup.ps1"
    }
    It 'is not pending without a package, with the same or an older one, or when a version is not comparable' {
        Get-TrayPendingSetup -InstalledVersion '1.14.0' -Package $null | Should -BeNullOrEmpty
        foreach ($v in '1.14.0', '1.13.1', 'dev', '') { Get-TrayPendingSetup -InstalledVersion '1.14.0' -Package (New-Package $v) | Should -BeNullOrEmpty -Because "package '$v'" }
        foreach ($v in $null, 'dev') { Get-TrayPendingSetup -InstalledVersion $v -Package (New-Package '1.15.0') | Should -BeNullOrEmpty -Because "installed '$v'" }
    }
    It 'offers nothing it could not open: no folder, a network folder, a quote in it, or no setup script there' {
        foreach ($f in '', '\\server\share\wtfa', 'C:', 'C:\a"b', (Join-Path $script:Pkg 'missing')) {
            Get-TrayPendingSetup -InstalledVersion '1.14.0' -Package (New-Package '1.15.0' $f) | Should -BeNullOrEmpty -Because "folder '$f'"
        }
    }
    It 'sends nobody to the release page for a version whose package is already here' {
        $p = [pscustomobject]@{ Version = '1.15.0' }
        Get-TrayUpdateState -InstalledVersion 1.14.0 -Latest v1.15.0 -Pending $p | Should -Be 'Setup'
        Get-TrayUpdateState -InstalledVersion 1.14.0 -Latest v1.14.0 -Pending $p | Should -Be 'Setup'
        Get-TrayUpdateState -InstalledVersion 1.14.0 -Latest v1.16.0 -Pending $p | Should -Be 'Release'
        Get-TrayUpdateState -InstalledVersion 1.14.0 -Latest v1.15.0 | Should -Be 'Release'
        Get-TrayUpdateState -InstalledVersion 1.15.0 -Latest v1.15.0 | Should -Be 'Current'
        Get-TrayUpdateState -InstalledVersion $null -Latest v1.15.0 -Pending $p | Should -Be 'Unknown'
    }
    It 'shows the menu item, says it once, takes back "Update available" for the same version, and clears after setup' {
        # Start-Tray.ps1's own functions, with stand-ins for the window: the script itself needs a desktop and no elevation.
        $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\src\scripts\Start-Tray.ps1'), [ref]$null, [ref]$null)
        $code = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Update-PendingSetup', 'Set-UpdateResult' }, $true) | ForEach-Object { $_.Extent.Text })
        $code.Count | Should -Be 2
        $r = & {
            param($code, $folder, $module)
            Import-Module $module
            $script:settings = [pscustomobject]@{ Version = '1.14.0' }; $version = '1.14.0'
            $script:found = $null; $script:quiet = $true; $script:pending = $null; $script:pendingSaid = $null; $script:ticks = 1; $script:updateUrl = $null
            $balloons = New-Object Collections.Generic.List[string]
            $notify = [pscustomobject]@{}; $notify | Add-Member ScriptMethod ShowBalloonTip { $balloons.Add("$($args[2])") }
            $miFinish = [pscustomobject]@{ Text = ''; Visible = $false }; $miUpdate = [pscustomobject]@{ Text = 'Check for updates' }
            function Test-Quiet { $script:quiet }
            function Read-TrayState { [pscustomobject]@{ latest = 'v1.15.0' } }
            function Show-Message { }
            function Get-TrayPendingSetup { $script:found }
            foreach ($c in $code) { . ([scriptblock]::Create($c)) }
            $look = { "$($miFinish.Visible)|$($miUpdate.Text)|$([bool]$script:updateUrl)|$($balloons.Count)" }
            Set-UpdateResult 'v1.15.0'; & $look
            $script:found = [pscustomobject]@{ Version = '1.15.0'; Folder = $folder }
            Update-PendingSetup; & $look                                 # during a game: the menu only
            $script:quiet = $false; Update-PendingSetup; Update-PendingSetup; & $look
            $miFinish.Text; $balloons[0]
            $script:found = $null; Update-PendingSetup; & $look
        } $code $script:Pkg (Join-Path $PSScriptRoot '..\src\scripts\Tray.psm1')
        $r[0] | Should -Be 'False|Update available: 1.15.0 (open the release page)|True|0'
        $r[1] | Should -Be 'True|Check for updates|False|0'
        $r[2] | Should -Be 'True|Check for updates|False|1'
        $r[3] | Should -Be 'Finish the update to 1.15.0...'
        $r[4] | Should -BeLike 'Version 1.15.0 is on this PC, but not set up yet: collection still runs version 1.14.0.*'
        $r[5] | Should -BeLike 'False|*|1'
    }
    It 'asks GitHub again before it announces a remembered update, which a newer release may have replaced' {
        $file = Join-Path $PSScriptRoot '..\src\scripts\Start-Tray.ps1'
        $ast = [Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
        $code = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in 'Set-UpdateResult', 'Test-UpdateDue' }, $true) | ForEach-Object { $_.Extent.Text })
        $start = @([IO.File]::ReadAllLines($file) | Where-Object { $_ -match '^if \(\$s0 ' })      # what the tray does with it at start
        $code.Count | Should -Be 2; $start.Count | Should -Be 1
        $r = & {
            param($code, $start, $module)
            Import-Module $module
            $script:settings = [pscustomobject]@{ Version = '1.12.0' }; $script:pending = $null; $script:updateUrl = $null; $script:recheck = $false
            $balloons = New-Object Collections.Generic.List[string]
            $notify = [pscustomobject]@{}; $notify | Add-Member ScriptMethod ShowBalloonTip { $balloons.Add("$($args[2])") }
            $miUpdate = [pscustomobject]@{ Text = 'Check for updates' }
            function Test-Quiet { $false }
            function Read-TrayState { [pscustomobject]@{ latest = 'v1.13.0'; lastCheckUtc = [DateTime]::UtcNow.AddMinutes(-30).ToString('o') } }
            foreach ($c in $code) { . ([scriptblock]::Create($c)) }
            $look = { "$($miUpdate.Text)|$($balloons.Count)|$(Test-UpdateDue)" }
            $s0 = Read-TrayState; . ([scriptblock]::Create($start)); & $look
            Set-UpdateResult 'v1.13.1'; & $look; $balloons[0]
            $script:settings.Version = '1.13.0'; . ([scriptblock]::Create($start)); & $look      # nothing remembered to announce: the daily check is enough
        } $code $start[0] (Join-Path $PSScriptRoot '..\src\scripts\Tray.psm1')
        $r[0] | Should -Be 'Update available: 1.13.0 (open the release page)|0|True'
        $r[1] | Should -Be 'Update available: 1.13.1 (open the release page)|1|False'
        $r[2] | Should -BeLike 'Version 1.13.1 is available.*'
        $r[3] | Should -BeLike '*|1|False'
    }
    It 'reads the registry key the package writes' {
        $src = Join-Path $PSScriptRoot '..'
        $key = 'SOFTWARE\wintelefluxana\Package'
        foreach ($f in 'msi\Package.wxs', 'src\scripts\Wtf.Common.psm1', 'src\scripts\Tray.psm1') { [IO.File]::ReadAllText((Join-Path $src $f)).Contains($key) | Should -BeTrue -Because $f }
    }
}

Describe 'The Settings launcher''s path check (Find-TrayPathProblem)' {
    It 'refuses a folder the user can change (their own TEMP), and one reached through a junction' {
        $d = New-TestDirectory 'wtf-tray'
        [void][IO.Directory]::CreateDirectory("$d\setup"); Set-Content "$d\setup\install.ps1" 'x'
        Find-TrayPathProblem -Path "$d\setup" | Should -Not -BeNullOrEmpty
        $null = & cmd.exe /c mklink /J "$d\via" "$d\setup"
        Find-TrayPathProblem -Path "$d\via" | Should -Match 'link or junction'
        [IO.Directory]::Delete("$d\via", $false); Remove-Item -LiteralPath $d -Recurse -Force
    }
    It 'accepts a folder only administrators can change (needs admin to create one)' -Skip:(-not $isAdminDiscovery) {
        $d = Join-Path $env:ProgramData ('wtf-tray-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][IO.Directory]::CreateDirectory($d)
        try {
            $s = New-Object Security.AccessControl.DirectorySecurity; $s.SetAccessRuleProtection($true, $false)
            $s.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544'))
            $inh = [Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
            foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') { $s.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier $sid), 'FullControl', $inh, 'None', 'Allow'))) }
            $s.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545'), 'ReadAndExecute', $inh, 'None', 'Allow')))
            Set-Acl -LiteralPath $d -AclObject $s
            $f = Join-Path $d 'install.ps1'; Set-Content $f 'x'
            $a = Get-Acl $f; $a.SetOwner((New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544')); Set-Acl $f $a
            Find-TrayPathProblem -Path $d | Should -BeNullOrEmpty
        } finally { Remove-Item -LiteralPath $d -Recurse -Force }
    }
}

Describe 'Collector status output (real Telegraf)' {
    It 'writes only the allow-listed measurements, tags and fields, also after rotation, and never a credential' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        $d = New-TestDirectory 'wtf-status'
        $status = Join-Path $d 'collector.json'
        $gen = Join-Path $d 'generated.conf'
        $fx = (Get-FixtureProfilePaths | Select-Object -First 1).FullName
        & (Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1') -ProfilePath $fx -OutFile $gen -InfluxUrl 'http://127.0.0.1:9' -StatusFile $status 6>$null | Out-Null
        # The generated blocks, as they are (a forced small rotation size to exercise rotation).
        $lines = [IO.File]::ReadAllLines($gen)
        $block = { param($head) $i = [array]::IndexOf($lines, $head); $j = $i; while ($j -lt $lines.Count -and $lines[$j].Trim()) { $j++ }; $lines[$i..($j - 1)] -join "`n" }
        $fileBlock = (& $block '[[outputs.file]]').Replace('rotation_max_size = "256KB"', 'rotation_max_size = "2KB"')
        $internal = & $block '[[inputs.internal]]'
        $conf = @"
[global_tags]
  sentinel_tag = "SENTINEL-GLOBAL-TAG"
[agent]
  interval = "1s"
  flush_interval = "1s"
  hostname = "SENTINEL-HOST"
[[outputs.influxdb]]
  urls = ["http://127.0.0.1:9"]
  database = "SENTINEL-DB"
  username = "SENTINEL-USER"
  password = "SENTINEL-PASSWORD"
  timeout = "1s"
$fileBlock
$internal
[[inputs.mem]]
  alias = "hwinfo"
"@
        $cf = Join-Path $d 'run.conf'; [IO.File]::WriteAllText($cf, $conf, (New-Object Text.UTF8Encoding $false))
        $p = Start-Process -FilePath $script:Telegraf -ArgumentList "--config `"$cf`"" -PassThru -WindowStyle Hidden -RedirectStandardError (Join-Path $d 'err.txt')
        try { Start-Sleep -Seconds 12 } finally { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $p.WaitForExit(5000) | Out-Null }
        $files = @(Get-ChildItem -LiteralPath $d -Filter 'collector*.json')
        $files.Count | Should -BeGreaterThan 1 -Because 'the 2 KB size forces at least one rotation'
        $files.Count | Should -BeLessOrEqual 2 -Because 'one older file is kept'
        $allowedFields = 'metrics_gathered', 'metrics_written', 'metrics_dropped', 'buffer_size', 'buffer_limit', 'errors', 'write_errors', 'gather_errors'
        $recs = @()
        foreach ($f in $files) {
            $raw = [IO.File]::ReadAllText($f.FullName)
            $raw | Should -Not -Match 'SENTINEL' -Because "$($f.Name) must not carry host, database, credentials or global tags"
            $recs += @($raw -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
        }
        # How many records the kept files hold depends on the machine's speed (older rotated files are
        # deleted): the checks below need a few, not a set number (a busy CI runner left exactly 10).
        $recs.Count | Should -BeGreaterOrEqual 3
        foreach ($r in $recs) {
            $r.name | Should -BeIn @('internal_agent', 'internal_gather', 'internal_write')
            @($r.tags.PSObject.Properties.Name) | ForEach-Object { $_ | Should -BeIn @('output', 'input', 'alias', 'wtf_collector') }
            @($r.fields.PSObject.Properties.Name) | ForEach-Object { $_ | Should -BeIn $allowedFields }
            @($r.fields.PSObject.Properties.Value) | ForEach-Object { $_ | Should -BeOfType [ValueType] }
        }
        # The tray can tell the InfluxDB output (failing here) from the status file output.
        $db = @(Get-TraySeries $recs 'internal_write' @{ output = '^influxdb' })
        $db.Count | Should -BeGreaterThan 1
        ($db[-1].fields.errors) | Should -BeGreaterThan 0
        @(Get-TraySeries $recs 'internal_gather' @{ alias = '^hwinfo$' }).Count | Should -BeGreaterThan 1
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'with the 2.0 collector also writes its health line, and nothing else it was not told to' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        $d = New-TestDirectory 'wtf-status2'
        $status = Join-Path $d 'collector.json'; $gen = Join-Path $d 'generated.conf'
        & (Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $PSScriptRoot '..\examples\sensor-profile-lhm.json') -SensorSource lhm -OutFile $gen -InfluxUrl 'http://127.0.0.1:9' -StatusFile $status 6>$null | Out-Null
        $lines = [IO.File]::ReadAllLines($gen)
        $i = [array]::IndexOf($lines, '[[outputs.file]]'); $j = $i; while ($lines[$j].Trim()) { $j++ }
        # What the collector writes, with tags and fields it does not have today.
        [IO.File]::WriteAllText("$d\lines.txt", 'wtf_collector_health,source=lhm,path=SENTINEL-TAG readings=452i,written=450i,errors=2i,poll_ms=309.5,state="ok",message="SENTINEL-FIELD"' + "`n" +
            'wtf_sensor,component=cpu,reading=cpu_power,sensor=cpu,source=lhm,unit=watt value=65.5' + "`n" + 'wtf_annotation,source=lhm title="SENTINEL-NOTE",state="x"' + "`n")
        $conf = "[global_tags]`n  sentinel_tag = ""SENTINEL-GLOBAL-TAG""`n[agent]`n  hostname = ""SENTINEL-HOST""`n$($lines[$i..($j - 1)] -join "`n")`n[[inputs.file]]`n  files = [""$("$d\lines.txt".Replace('\', '/'))""]`n  data_format = ""influx""`n"
        [IO.File]::WriteAllText("$d\run.conf", $conf, (New-Object Text.UTF8Encoding $false))
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $log = & $script:Telegraf --config "$d\run.conf" --once 2>&1 | ForEach-Object { "$_" }; $code = $LASTEXITCODE } finally { $ErrorActionPreference = $eap }
        $code | Should -Be 0 -Because ($log -join "`n")
        $raw = [IO.File]::ReadAllText($status)
        $raw | Should -Not -Match 'SENTINEL'
        $recs = @($raw -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
        $recs.Count | Should -Be 1 -Because 'sensor readings and notes stay out'
        $recs[0].name | Should -Be 'wtf_collector_health'
        @($recs[0].tags.PSObject.Properties.Name) | Should -Be @('source')
        @($recs[0].fields.PSObject.Properties.Name | Sort-Object) | Should -Be @('errors', 'poll_ms', 'readings', 'state', 'written')
        # The tray reads that file.
        $h = Get-TrayHealth -Records (Read-TrayStatusFile -Path $status).Records -ServiceState Running -SensorSource lhm
        $h.HWiNFO.Detail | Should -Match 'with 2 errors'
        Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'the 2.0 collector is given PresentMon with LibreHardwareMonitor only' {
        $d = New-TestDirectory; $gen = Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1'
        $a = @{ ProfilePath = (Join-Path $PSScriptRoot '..\examples\sensor-profile-lhm.json'); OutFile = "$d\t.conf"; InfluxUrl = 'http://127.0.0.1:9' }
        & $gen @a -SensorSource lhm -PresentMonExe 'C:\Program Files\w\PresentMon.exe' 6>$null | Out-Null
        [IO.File]::ReadAllText("$d\t.conf") | Should -Match '"run", "--source", "lhm", .*"--choices", "[^"]+", "--presentmon", "C:\\\\Program Files\\\\w\\\\PresentMon\.exe"\]'
        & $gen @a -SensorSource lhm 6>$null | Out-Null
        [IO.File]::ReadAllText("$d\t.conf") | Should -Not -Match 'presentmon'
        $h = [IO.File]::ReadAllText($a.ProfilePath).Replace('"lhm"', '"hwinfo"'); [IO.File]::WriteAllText("$d\h.json", $h, (New-Object Text.UTF8Encoding $false)); $a.ProfilePath = "$d\h.json"
        { & $gen @a -SensorSource hwinfo -PresentMonExe 'C:\x\PresentMon.exe' 6>$null } | Should -Throw '*is for the sensor source LibreHardwareMonitor*'
    }
    It 'keeps the 1.x allow-lists as they were' {
        $d = New-TestDirectory 'wtf-status'
        & (Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Get-FixtureProfilePaths | Select-Object -First 1).FullName -OutFile "$d\a.conf" -InfluxUrl 'http://127.0.0.1:9' -StatusFile "$d\collector.json" 6>$null | Out-Null
        $t = [IO.File]::ReadAllText("$d\a.conf")
        $t.Contains('  namepass = ["internal_agent", "internal_gather", "internal_write"]') | Should -BeTrue
        $t.Contains('  fieldinclude = ["metrics_gathered", "metrics_written", "metrics_dropped", "buffer_size", "buffer_limit", "errors", "write_errors", "gather_errors"]') | Should -BeTrue
        $t.Contains('  taginclude = ["output", "input", "alias", "wtf_collector"]') | Should -BeTrue
        Remove-Item -LiteralPath $d -Recurse -Force
    }
    It 'is not in the configuration unless asked for (the normal telemetry stream is unchanged)' {
        $d = New-TestDirectory 'wtf-status'
        $fx = (Get-FixtureProfilePaths | Select-Object -First 1).FullName
        $gen = { param($out, $extra) & (Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1') -ProfilePath $fx -OutFile $out -InfluxUrl 'http://127.0.0.1:8086' @extra 6>$null | Out-Null }
        & $gen (Join-Path $d 'a.conf') @{}
        & $gen (Join-Path $d 'b.conf') @{ StatusFile = 'C:\ProgramData\wintelefluxana\status\collector.json' }
        $a = @([IO.File]::ReadAllLines((Join-Path $d 'a.conf')) | Where-Object { $_ -notmatch '^# telegraf\.conf generated' })
        $b = @([IO.File]::ReadAllLines((Join-Path $d 'b.conf')) | Where-Object { $_ -notmatch '^# telegraf\.conf generated' })
        ($a -join "`n") | Should -Not -Match 'outputs\.file'
        @(Compare-Object $a $b | Where-Object SideIndicator -eq '<=').Count | Should -Be 0 -Because 'adding the status output removes or changes nothing else'
        @(Compare-Object $a $b | Where-Object SideIndicator -eq '=>' | ForEach-Object InputObject) -join "`n" | Should -Match '(?s)^# Collector health.*\[\[outputs\.file\]\]'
        Remove-Item -LiteralPath $d -Recurse -Force
    }
}

Describe 'Pausing collection' {
    BeforeEach { $script:d = New-TestDirectory 'wtf-pause'; $script:sp = Join-Path $d 'collection.json' }
    AfterEach { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }
    It 'reads the pause record, and treats a missing or broken one as not paused' {
        (Read-TrayCollectionState -Path $sp).Paused | Should -BeFalse
        Set-Content -LiteralPath $sp -Value '{ not json'
        (Read-TrayCollectionState -Path $sp).Paused | Should -BeFalse
        @{ state = 'paused'; pausedAt = '2026-12-09T20:15:00Z'; keepAfterRestart = $true; scope = 'local' } | ConvertTo-Json | Set-Content -LiteralPath $sp
        $p = Read-TrayCollectionState -Path $sp
        $p.Paused | Should -BeTrue; $p.KeepAfterRestart | Should -BeTrue; $p.Scope | Should -Be 'local'
        $p.Since | Should -Be ([DateTimeOffset]'2026-12-09T20:15:00Z')
    }
    It 'shows a pause as paused, not as a failure, and as over once the collector runs again' {
        $p = [pscustomobject]@{ Paused = $true; Since = [DateTimeOffset]::UtcNow.AddMinutes(-5); KeepAfterRestart = $false; Scope = 'remote' }
        $h = Get-TrayHealth -Records @() -ServiceState Stopped -Pause $p
        $h.Overall | Should -Be Paused; $h.Collector.State | Should -Be Paused; $h.InfluxDB.Detail | Should -Match 'not written'
        $r = @(New-Interval $T0) + @(New-Interval ($T0 + 10) -Hw 250 -Written 120)
        (Get-TrayHealth -Records $r -ServiceState Running -Now (Get-Now ($T0 + 15)) -Pause $p).Overall | Should -Be Healthy
    }
    It 'writes one marker spanning the pause once the collector has started again, then marks the pause ended' {
        # As Telegraf runs it: a child process whose standard output is the line protocol.
        $exe = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
        $file = Join-Path $PSScriptRoot '..\src\scripts\Get-CollectionEvent.ps1'
        $script = { param($StatePath, $CollectorStartedAt) & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file -StatePath $StatePath -CollectorStartedAt $CollectorStartedAt.ToString('o') | Where-Object { $_ } }
        @{ state = 'paused'; pausedAt = '2026-12-09T20:00:00Z'; keepAfterRestart = $false; scope = 'local' } | ConvertTo-Json | Set-Content -LiteralPath $sp
        # Started before the pause ended? Then it is not over: nothing.
        @(& $script -StatePath $sp -CollectorStartedAt ([DateTime]'2026-12-09T19:00:00Z')).Count | Should -Be 0
        $line = @(& $script -StatePath $sp -CollectorStartedAt ([DateTime]'2026-12-09T22:30:00Z'))
        $line.Count | Should -Be 1
        $line[0] | Should -Match '^wtf_collection_pause,scope=local title="Collection paused",text="Paused from the tray for 2\.5 h \(Telegraf, InfluxDB and Grafana stopped\)\.",time_end=1796855400000i 1796846400000000000$'
        (Get-Content -LiteralPath $sp -Raw | ConvertFrom-Json).state | Should -Be 'running'
        @(& $script -StatePath $sp -CollectorStartedAt ([DateTime]'2026-12-09T23:00:00Z')).Count | Should -Be 0 -Because 'one marker per pause'
    }
}

Describe 'Spans on the graphs: benchmark sessions and downtime' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Benchmark.psm1') -Force
        $exe = Join-Path ([Environment]::GetFolderPath('System')) 'WindowsPowerShell\v1.0\powershell.exe'
        $file = Join-Path $PSScriptRoot '..\src\scripts\Get-DowntimeEvent.ps1'
        # As Telegraf runs it: a child process whose standard output is the line protocol. Events go in as JSON.
        $script:Downtime = {
            param($StatePath, [datetime]$Boot, [datetime]$Now, $Events = @())
            $ev = Join-Path $TestDrive 'events.json'
            ConvertTo-Json -InputObject @($Events) -Depth 5 | Set-Content -LiteralPath $ev -Encoding UTF8
            $cmd = "`$e = @(Get-Content -LiteralPath '$ev' -Raw | ConvertFrom-Json | ForEach-Object { `$_ | Where-Object { `$_ } } | ForEach-Object { [pscustomobject]@{ Id = [int]`$_.Id; ProviderName = `$_.ProviderName; TimeCreated = [datetime]::Parse(`$_.TimeCreated, `$null, 'RoundtripKind'); Properties = @(`$_.Props | ForEach-Object { [pscustomobject]@{ Value = [datetime]::Parse(`$_, `$null, 'RoundtripKind') } }) } }); " +
                   "& '$file' -StatePath '$StatePath' -BootTime ([datetime]::Parse('$($Boot.ToString('o'))', `$null, 'RoundtripKind')) -Now ([datetime]::Parse('$($Now.ToString('o'))', `$null, 'RoundtripKind')) -Events `$e"
            & $exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command $cmd
        }
        $script:Ev = { param([int]$Id, [string]$Provider, [datetime]$At, [datetime[]]$Props = @()) [pscustomobject]@{ Id = $Id; ProviderName = $Provider; TimeCreated = $At.ToString('o'); Props = @($Props | ForEach-Object { $_.ToString('o') }) } }
        $script:U = { param([string]$s) [datetime]::Parse($s, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal') }
    }
    It 'turns a finished benchmark session into one span, ending at the restart that cut it short' {
        $s = [pscustomobject]@{ host = 'PC1'; name = 'Cyberpunk, RT'; id = 'cyberpunk-1'; status = 'completed'; start = '2026-12-09T20:00:00Z'; end = '2026-12-09T20:02:30Z' }
        ConvertTo-BenchmarkSpanLine -Session $s | Should -Be 'wtf_benchmark_span,benchmark=Cyberpunk\,\ RT,host=PC1,session=cyberpunk-1,status=completed text="Cyberpunk, RT (completed, 2.5 min)",time_end=1796846550000i,title="Benchmark: Cyberpunk, RT" 1796846400000000000'
        $s.status = 'interrupted'; $s.end = '2026-12-10T07:00:00Z'
        $s | Add-Member -NotePropertyName restartedAt -NotePropertyValue '2026-12-09T20:45:00Z'
        ConvertTo-BenchmarkSpanLine -Session $s | Should -Match 'status=interrupted text="Cyberpunk, RT \(interrupted, 45 min\)",time_end=1796849100000i,'
    }
    It 'records a baseline first, then writes one span per sleep and per shutdown, once' {
        $sp = Join-Path $TestDrive 'downtime.json'
        $boot1 = & $U '2026-12-09T08:00:00Z'
        @(& $Downtime $sp $boot1 (& $U '2026-12-09T09:00:00Z')).Count | Should -Be 0 -Because 'the first run is a baseline'
        # Asleep 10:00 to 11:30 (Power-Troubleshooter 1: sleep and wake times).
        $sleep = & $Ev 1 'Microsoft-Windows-Power-Troubleshooter' (& $U '2026-12-09T11:30:02Z') @((& $U '2026-12-09T10:00:00Z'), (& $U '2026-12-09T11:30:00Z'))
        $l = @(& $Downtime $sp $boot1 (& $U '2026-12-09T11:31:00Z') @($sleep))
        $l.Count | Should -Be 1
        $l[0] | Should -Be 'wtf_downtime,kind=sleep title="Asleep",text="Asleep or hibernated for 90 min (no data is collected meanwhile).",time_end=1796815800000i 1796810400000000000'
        @(& $Downtime $sp $boot1 (& $U '2026-12-09T11:32:00Z') @($sleep)).Count | Should -Be 0 -Because 'each sleep once'
        # Shut down cleanly at 23:00 (last run 22:59), started again at 07:00.
        $null = & $Downtime $sp $boot1 (& $U '2026-12-09T22:59:00Z') @($sleep)
        $off = @((& $Ev 13 'Microsoft-Windows-Kernel-General' (& $U '2026-12-09T23:00:10Z')), (& $Ev 6006 'EventLog' (& $U '2026-12-09T23:00:09Z')), $sleep)
        $l = @(& $Downtime $sp (& $U '2026-12-10T07:00:00Z') (& $U '2026-12-10T07:01:00Z') $off)
        $l.Count | Should -Be 1
        $l[0] | Should -Be 'wtf_downtime,kind=shutdown title="Off",text="Shut down for 8 h until Windows started again.",time_end=1796886000000i 1796857210000000000'
        @(& $Downtime $sp (& $U '2026-12-10T07:00:00Z') (& $U '2026-12-10T07:02:00Z') $off).Count | Should -Be 0 -Because 'each boot once'
    }
    It 'starts a crash span when the collector last ran, and an unexplained one too' {
        $sp = Join-Path $TestDrive 'downtime-crash.json'
        $null = & $Downtime $sp (& $U '2026-12-09T08:00:00Z') (& $U '2026-12-09T12:00:00Z')
        # Power lost after the 12:00 run; Windows started at 12:30 and logged Kernel-Power 41.
        $crash = & $Ev 41 'Microsoft-Windows-Kernel-Power' (& $U '2026-12-09T12:30:20Z')
        $l = @(& $Downtime $sp (& $U '2026-12-09T12:30:00Z') (& $U '2026-12-09T12:31:00Z') @($crash))
        $l[0] | Should -Match '^wtf_downtime,kind=crash title="Off \(unexpected shutdown\)",text="Shut down unexpectedly \(crash, power loss or forced off\); off for about 30 min .*",time_end=1796819400000i 1796817600000000000$'
        # A new boot with nothing logged: "off" from the last run.
        $l = @(& $Downtime $sp (& $U '2026-12-09T14:00:00Z') (& $U '2026-12-09T14:01:00Z'))
        $l[0] | Should -Match '^wtf_downtime,kind=off title="Off",text="Off for about 89 min .*",time_end=1796824800000i 1796819460000000000$'
    }
    It 'is installed next to Telegraf and run every minute' {
        $dir = Join-Path $TestDrive 'tconf'; New-Item -ItemType Directory -Force -Path $dir | Out-Null
        & (Join-Path $PSScriptRoot '..\src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $PSScriptRoot 'fixtures\profiles\v1-rtx4080-intel.json') -OutFile (Join-Path $dir 'telegraf.conf') -InfluxUrl 'http://127.0.0.1:8086' -InstallDir 'C:\wtf\bin' -DataDir 'C:\wtf\data' 6>$null | Out-Null
        $conf = Get-Content -LiteralPath (Join-Path $dir 'telegraf.conf') -Raw
        $conf | Should -Match ([regex]::Escape("alias = ""downtime""`r`n  commands = [[""powershell.exe"", ""-NoProfile"", ""-NonInteractive"", ""-ExecutionPolicy"", ""Bypass"", ""-File"", ""C:\\wtf\\bin\\Get-DowntimeEvent.ps1"", ""-StatePath"", ""C:\\wtf\\data\\downtime-state.json""]]`r`n  interval = ""1m"""))
    }
}

Describe 'Whose tray asked (Get-TrayAccount)' {
    BeforeAll { $script:alice = 'S-1-5-21-1111111111-2222222222-3333333333-1001'; $script:bob = 'S-1-5-21-1111111111-2222222222-3333333333-1002' }
    It 'acts for the recorded account of a one-user tray, whatever the tray says' {
        Get-TrayAccount -Settings ([pscustomobject]@{ trayUser = $alice }) -Requester $bob | Should -Be $alice
        Get-TrayAccount -Settings ([pscustomobject]@{ trayUser = $alice; trayAllUsers = $false }) | Should -Be $alice
    }
    It 'acts for the account whose tray asked when the tray is for every user' {
        Get-TrayAccount -Settings ([pscustomobject]@{ trayUser = $null; trayAllUsers = $true }) -Requester $bob | Should -Be $bob
    }
    It 'refuses a tray for every user that does not say who asked, or names no person' {
        { Get-TrayAccount -Settings ([pscustomobject]@{ trayAllUsers = $true }) } | Should -Throw '*which account asked*'
        { Get-TrayAccount -Settings ([pscustomobject]@{ trayAllUsers = $true }) -Requester 'S-1-5-18' } | Should -Throw '*which account asked*'
        { Get-TrayAccount -Settings ([pscustomobject]@{ trayAllUsers = $true }) -Requester 'S-1-5-32-544' } | Should -Throw '*which account asked*'
    }
    It 'refuses an install that records no tray user' {
        { Get-TrayAccount -Settings ([pscustomobject]@{ tray = $true }) -Requester $bob } | Should -Throw '*records no tray user*'
        { Get-TrayAccount -Settings $null } | Should -Throw '*records no tray user*'
    }
    It 'is used by both elevated tray actions, which the tray tells who asked' {
        foreach ($f in 'Invoke-TrayBenchmark.ps1', 'Invoke-TrayExport.ps1') {
            $src = [IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\src\scripts\$f"))
            $src | Should -Match 'Get-TrayAccount -Settings \$manifest\.settings -Requester \$User' -Because $f
        }
        ([regex]::Matches([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\src\scripts\Start-Tray.ps1')), '''-User'', \$script:mySid')).Count | Should -Be 2
    }
    It 'acts for an account of Microsoft Entra ID too' {
        $entra = 'S-1-12-1-1111111111-1222222222-3333333333-4444444444'
        Get-TrayAccount -Settings ([pscustomobject]@{ trayAllUsers = $true }) -Requester $entra | Should -Be $entra
        Get-TrayUserStore -DataRoot 'C:\x' -Sid $entra | Should -Be "C:\x\users\$entra"
    }
}

Describe 'The store of an account''s elevated benchmarks' {
    BeforeAll {
        $script:bob = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
        $script:isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    It 'is a folder per account under the data root, for a person''s account only' {
        Get-TrayUserStore -DataRoot 'C:\ProgramData\wintelefluxana' -Sid $bob | Should -Be "C:\ProgramData\wintelefluxana\users\$bob"
        foreach ($s in 'S-1-5-18', 'S-1-5-32-544', '..\x', "$bob\..") { { Get-TrayUserStore -DataRoot 'C:\x' -Sid $s } | Should -Throw }
    }
    It 'is where the benchmark scripts keep sessions when the elevated tray action says so' {
        $bm = Join-Path $PSScriptRoot '..\src\scripts\Benchmark.psm1'
        try {
            $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $TestDrive 'users\x\benchmarks'
            Import-Module $bm -Force
            Get-BenchmarkSessionRoot | Should -Be $env:WINTELEFLUXANA_BENCHMARK_ROOT
        } finally {
            Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue
            Import-Module $bm -Force
        }
        # By hand: the profile, but never with administrator rights.
        $own = if ($isAdmin) { Join-Path (Get-TrayUserStore -DataRoot (Get-BenchmarkDataRoot) -Sid ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)) 'benchmarks' } else { Join-Path $env:LOCALAPPDATA 'wintelefluxana\benchmarks' }
        Get-BenchmarkSessionRoot | Should -Be $own
    }
    It 'is listed by the benchmark scripts with this account''s profile, found from the installed tray.json' {
        Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Benchmark.psm1') -Force
        $data = Join-Path $TestDrive 'data'; $sid = 'S-1-5-21-1111111111-2222222222-3333333333-1002'
        $store = Join-Path $data "users\$sid\benchmarks"; $prof = Join-Path $TestDrive 'profile-benchmarks'
        $tj = Join-Path $TestDrive 'tray.json'
        @{ statusFile = (Join-Path $data 'status\telegraf-status.json') } | ConvertTo-Json | Set-Content -LiteralPath $tj
        Get-BenchmarkStoreRoot -TraySettings $tj -Sid $sid | Should -BeNullOrEmpty               # none yet
        foreach ($s in @(@{ R = $prof; Id = '20261209-100000-mine' }, @{ R = $store; Id = '20261209-120000-approved' })) {
            $d = Join-Path $s.R $s.Id; New-Item -ItemType Directory -Force -Path $d | Out-Null
            @{ id = $s.Id; name = $s.Id; status = 'completed'; start = '2026-12-09T10:00:00Z' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $d 'session.json')
        }
        Get-BenchmarkStoreRoot -TraySettings $tj -Sid $sid | Should -Be $store
        Get-BenchmarkStoreRoot -TraySettings $tj -Sid 'S-1-5-18' | Should -BeNullOrEmpty
        @(Get-BenchmarkSession -Root @($prof, $store)).id | Should -Be @('20261209-120000-approved', '20261209-100000-mine')
        # A session of the same id in the profile does not hide or change the store's.
        $d = Join-Path $prof '20261209-120000-approved'; New-Item -ItemType Directory -Force -Path $d | Out-Null
        @{ id = '20261209-120000-approved'; name = 'forged'; status = 'running'; start = '2026-12-09T10:00:00Z' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $d 'session.json')
        @(Get-BenchmarkSession -Root @($store, $prof)).name | Should -Be @('20261209-120000-approved', '20261209-100000-mine')
        @(Get-BenchmarkSession -Root @($store, $prof) -Active).Count | Should -Be 0
        (Get-TrayBenchmarkState -Root @($store, $prof)).Running | Should -BeNullOrEmpty
        (Get-TrayBenchmarkState -Root @($prof, $store)).Running.Name | Should -Be 'forged' -Because 'the first place counts'
        Remove-Item -LiteralPath $d -Recurse -Force
        # Nobody's session is that large.
        [IO.File]::WriteAllText((Join-Path $prof '20261209-100000-mine\session.json'), ('{"id":"20261209-100000-mine","status":"running","notes":"' + ('x' * 2100000) + '"}'))
        @(Get-BenchmarkSession -Root @($prof) -Id '20261209-100000-mine').Count | Should -Be 0
        @{ id = '20261209-100000-mine'; name = 'mine'; status = 'completed'; start = '2026-12-09T10:00:00Z' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $prof '20261209-100000-mine\session.json')
        (Get-BenchmarkSession -Root @($prof, $null) -Id latest).id | Should -Be '20261209-100000-mine'
        foreach ($f in 'Get-Benchmark.ps1', 'Compare-Benchmark.ps1') {
            [IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\src\scripts\$f")) | Should -Match '-Root \$roots' -Because $f
            [IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\src\scripts\$f")) | Should -Match '\$roots = @\(Get-BenchmarkReadRoot\)' -Because $f
        }
        Remove-Module Benchmark -ErrorAction SilentlyContinue
    }
    It 'is made admin-only, readable by that account, and refused through a junction (needs admin)' -Skip:(-not $isAdminDiscovery) {
        Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1')
        $root = Join-Path $env:ProgramData ('wtf-store-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-DirectoryWithSecurity $root (New-AdminOnlySecurity -Directory)
        try {
            $d = Initialize-TrayUserStore -DataRoot $root -Sid $bob
            $d | Should -Be (Get-TrayUserStore -DataRoot $root -Sid $bob)
            Initialize-TrayUserStore -DataRoot $root -Sid $bob | Should -Be $d          # again: kept
            @(Find-ServiceTrustProblem -Path $d -Ancestors).Count | Should -Be 0
            $f = Join-Path $d 'tray-benchmark.json'; Write-Utf8File -Path $f -Content '{}'
            $read = @((Get-Acl -LiteralPath $f).Access | Where-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value -eq $bob })
            $read.Count | Should -BeGreaterThan 0
            ($read | ForEach-Object { [int]$_.FileSystemRights }) | ForEach-Object { ($_ -band [int][Security.AccessControl.FileSystemRights]'WriteData, AppendData, Delete, ChangePermissions, TakeOwnership') | Should -Be 0 }
            Remove-Item -LiteralPath $d -Recurse -Force
            $elsewhere = New-TestDirectory 'wtf-store-elsewhere'
            $null = & cmd.exe /c mklink /J "$d" "$elsewhere"
            { Initialize-TrayUserStore -DataRoot $root -Sid $bob } | Should -Throw '*link or junction*'
            [IO.Directory]::Delete($d, $false); Remove-Item -LiteralPath $elsewhere -Recurse -Force
        } finally { Remove-Item -LiteralPath $root -Recurse -Force }
    }
    Context 'Invoke-TrayBenchmark.ps1 in a made-up install (needs admin)' -Skip:(-not $isAdminDiscovery) {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Wtf.Common.psm1')
            Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Benchmark.psm1') -Force
            $script:me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            $script:src = Join-Path $PSScriptRoot '..\src\scripts'
            # As the tray runs it: Windows PowerShell, for the account that approved the prompt itself. Its profile is a folder of the test.
            $script:RunTray = {
                param([string[]]$Arguments)
                $was = $env:LOCALAPPDATA; $eap = $ErrorActionPreference
                try {
                    $env:LOCALAPPDATA = $prof; $ErrorActionPreference = 'Continue'
                    $out = & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tray\Invoke-TrayBenchmark.ps1') @Arguments 2>&1 | Out-String
                    [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
                } finally { $env:LOCALAPPDATA = $was; $ErrorActionPreference = $eap }
            }
        }
        BeforeEach {
            $script:prof = New-TestDirectory 'wtf-tray-profile'
            $script:root = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ('wtf-tray-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
            New-DirectoryWithSecurity $root (New-AdminOnlySecurity -Directory)
            foreach ($d in 'tray', 'setup\scripts', 'data\status') { $null = New-Item -ItemType Directory -Force -Path (Join-Path $root $d) }
            Copy-Item -Path (Join-Path $src '*.ps*1') -Destination (Join-Path $root 'setup\scripts')
            foreach ($f in 'Invoke-TrayBenchmark.ps1', 'Tray.psm1', 'Wtf.Common.psm1', 'HWiNFO.psm1') { Copy-Item (Join-Path $src $f) (Join-Path $root 'tray') }
            $script:data = Join-Path $root 'data'
            [IO.File]::WriteAllText((Join-Path $root 'tray\tray.json'), (@{ version = '2.0.1'; statusFile = (Join-Path $data 'status\collector.json'); setupDir = (Join-Path $root 'setup') } | ConvertTo-Json))
            [IO.File]::WriteAllText((Join-Path $data 'install-manifest.json'), (@{ product = 'wintelefluxana'; schemaVersion = 1; settings = @{ trayUser = $me } } | ConvertTo-Json))
            $script:store = Join-Path $data "users\$me"
            $script:Own = { $null = & icacls.exe $root /setowner '*S-1-5-32-544' /T /C /Q }          # on a PC where new files belong to the account
            & $Own
        }
        AfterEach { foreach ($d in $root, $prof) { Remove-Item -LiteralPath $d -Recurse -Force } }
        It 'keeps the sessions of the account that approved its own prompt in the store too, and leaves the profile alone' {
            $null = Initialize-TrayUserStore -DataRoot $data -Sid $me
            $id = '20261209-100000-own'; $begin = [DateTime]::UtcNow.AddMinutes(-2).ToString('o')
            $null = Save-BenchmarkSession -Root (Join-Path $store 'benchmarks') -Session ([ordered]@{ schemaVersion = 3; id = $id; name = 'Own run'; notes = ''; host = 'PC1'; game = $null; status = 'running'; start = $begin
                    end = $null; capture = $null; captureProblem = 'the capture watcher did not start'; config = $null; results = $null; influx = $false; synced = $false; gpu = -1 })
            $r = & $RunTray @('-Action', 'Stop', '-User', $me)
            $r.Code | Should -Be 0 -Because $r.Out
            $o = Get-Content -LiteralPath (Join-Path $store 'tray-benchmark.json') -Raw | ConvertFrom-Json
            $o.ok | Should -BeTrue; $o.session | Should -Be $id; $o.message | Should -Match 'completed: Own run.*no exact FPS: the capture watcher did not start'
            (Get-Content -LiteralPath (Join-Path $store "benchmarks\$id\session.json") -Raw | ConvertFrom-Json).status | Should -Be 'completed'
            @(Find-ServiceTrustProblem -Path $store).Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $prof -Recurse -Force -File | Where-Object { $_.FullName -match 'tray-benchmark|session\.json' }).Count | Should -Be 0
        }
        It 'keeps a session started and stopped by hand in that store too, where the tray finds it' {
            $was = $env:LOCALAPPDATA; $eap = $ErrorActionPreference; $ps = "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe"
            try {
                $env:LOCALAPPDATA = $prof; $ErrorActionPreference = 'Continue'
                $out = & $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'setup\scripts\Start-Benchmark.ps1') -Name 'By hand' -NoCapture -NoInflux 2>&1 | Out-String
                $LASTEXITCODE | Should -Be 0 -Because $out
                $b = Get-TrayBenchmarkState -Root @((Join-Path $store 'benchmarks'), (Join-Path $prof 'wintelefluxana\benchmarks'))
                $b.Running.Name | Should -Be 'By hand'
                $out = & $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'setup\scripts\Stop-Benchmark.ps1') -NoInflux 2>&1 | Out-String
                $LASTEXITCODE | Should -Be 0 -Because $out
            } finally { $env:LOCALAPPDATA = $was; $ErrorActionPreference = $eap }
            $s = @(Get-BenchmarkSession -Root (Join-Path $store 'benchmarks')); $s.Count | Should -Be 1; $s[0].status | Should -Be 'completed'
            Test-Path -LiteralPath (Join-Path $prof 'wintelefluxana\benchmarks') | Should -BeFalse
            @(Find-ServiceTrustProblem -Path $store).Count | Should -Be 0
        }
        It 'does not take a session from the profile, and says so in the store' {
            $d = Join-Path $prof 'wintelefluxana\benchmarks\20261209-100000-planted'; $null = New-Item -ItemType Directory -Force -Path $d
            $planted = @{ schemaVersion = 3; id = '20261209-100000-planted'; name = 'planted'; host = 'PC1'; status = 'running'; start = [DateTime]::UtcNow.AddMinutes(-2).ToString('o') } | ConvertTo-Json
            [IO.File]::WriteAllText((Join-Path $d 'session.json'), $planted)
            (& $RunTray @('-Action', 'Stop')).Code | Should -Be 1
            $o = Get-Content -LiteralPath (Join-Path $store 'tray-benchmark.json') -Raw | ConvertFrom-Json
            $o.ok | Should -BeFalse; $o.message | Should -Match 'No benchmark session is running that the tray can stop.*ImportFromProfile'
            [IO.File]::ReadAllText((Join-Path $d 'session.json')) | Should -BeExactly $planted
        }
        It 'writes nothing at all, also not the outcome, when the store is refused' {
            $null = New-Item -ItemType Directory -Path (Join-Path $data 'users'); & $Own
            $elsewhere = New-TestDirectory 'wtf-tray-elsewhere'
            $null = & cmd.exe /c mklink /J "$store" "$elsewhere"
            try {
                $r = & $RunTray @('-Action', 'Stop')
                $r.Code | Should -Be 1; $r.Out | Should -Match 'link or junction'
                @(Get-ChildItem -LiteralPath $elsewhere -Recurse -Force).Count | Should -Be 0
                @(Get-ChildItem -LiteralPath $prof -Recurse -Force -Filter 'tray-benchmark*').Count | Should -Be 0
            } finally { [IO.Directory]::Delete($store, $false); Remove-Item -LiteralPath $elsewhere -Recurse -Force }
        }
        It 'pauses nothing by way of a status folder others can change' {
            Copy-Item (Join-Path $src 'Set-Collection.ps1') (Join-Path $root 'tray')
            Remove-Item -LiteralPath (Join-Path $data 'install-manifest.json')          # nothing here to pause in any case
            $run = { $eap = $ErrorActionPreference; try { $ErrorActionPreference = 'Continue'; & "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File (Join-Path $root 'tray\Set-Collection.ps1') -Action Pause 2>&1 | Out-String } finally { $ErrorActionPreference = $eap } }
            & $run | Should -Match 'No wintelefluxana installation'
            $null = & icacls.exe (Join-Path $data 'status') /grant '*S-1-5-32-545:(OI)(CI)M' /Q
            & $run | Should -Match 'is not protected'
        }
        It 'records a refusal that comes after the store was checked there' {
            $null = & icacls.exe (Join-Path $root 'setup') /grant '*S-1-5-32-545:(OI)(CI)M' /Q
            (& $RunTray @('-Action', 'Stop')).Code | Should -Be 1
            (Get-Content -LiteralPath (Join-Path $store 'tray-benchmark.json') -Raw | ConvertFrom-Json).message | Should -Match 'setup folder is not protected'
            @(Get-ChildItem -LiteralPath $prof -Recurse -Force -Filter 'tray-benchmark*').Count | Should -Be 0
        }
    }
}

Describe 'Benchmarks from the tray' {
    It 'validates a start request and round-trips it through the base64 the elevated script receives' {
        $b64 = ConvertTo-TrayBenchmarkRequest -Request @{ name = '  Cyberpunk built-in, RT  '; game = 'Cyberpunk2077.exe'; durationSeconds = 70; delaySeconds = 10; notes = "after driver 621.47 'quoted' `"double`" & | ;" }
        $b64 | Should -Match '^[A-Za-z0-9+/]+={0,2}$'
        $r = ConvertFrom-TrayBenchmarkRequest -Encoded $b64
        $r.name | Should -BeExactly 'Cyberpunk built-in, RT'
        $r.game | Should -BeExactly 'Cyberpunk2077'
        $r.durationSeconds | Should -Be 70; $r.delaySeconds | Should -Be 10
        $r.notes | Should -BeExactly "after driver 621.47 'quoted' `"double`" & | ;"
    }
    It 'refuses <Why>' -TestCases @(
        @{ Why = 'an empty name'; R = @{ name = '  ' } }
        @{ Why = 'a name over 100 characters'; R = @{ name = 'x' * 101 } }
        @{ Why = 'a line break in the name'; R = @{ name = "a`nb" } }
        @{ Why = 'a control character in the notes'; R = @{ name = 'a'; notes = "x`ty" } }
        @{ Why = 'a path as the game'; R = @{ name = 'a'; game = 'C:\Games\x.exe' } }
        @{ Why = 'a length under 5 s'; R = @{ name = 'a'; durationSeconds = 3 } }
        @{ Why = 'a length over 2 h'; R = @{ name = 'a'; durationSeconds = 7201 } }
        @{ Why = 'a delay over 10 min'; R = @{ name = 'a'; delaySeconds = 601 } }
        @{ Why = 'a length that is not a number'; R = @{ name = 'a'; durationSeconds = '1; rm' } }
    ) {
        { Test-TrayBenchmarkRequest -Request $R } | Should -Throw
    }
    It 'passes the choice of another recorded program the same way' {
        $enc = { param($o) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $o -Compress))) }
        $c = ConvertFrom-TrayBenchmarkChoice -Encoded (& $enc @{ session = '20261209-100000-3dmark-1'; app = "Tom's Game (DX12) & more" })
        $c.session | Should -BeExactly '20261209-100000-3dmark-1'; $c.app | Should -BeExactly "Tom's Game (DX12) & more"
        foreach ($bad in 'not base64!', (& $enc @(1, 2)), ('A' * 4100)) { { ConvertFrom-TrayBenchmarkChoice -Encoded $bad } | Should -Throw '*Malformed*' }
    }
    It 'refuses a choice with <Why>' -TestCases @(
        @{ Why = 'a path as the session'; S = '..\..\Windows'; A = 'game' }
        @{ Why = 'a session that is not an id'; S = 'latest'; A = 'game' }
        @{ Why = 'a line break after the session'; S = "20261209-100000-a`n"; A = 'game' }
        @{ Why = 'no session'; S = $null; A = 'game' }
        @{ Why = 'no program'; S = '20261209-100000-a'; A = '' }
        @{ Why = 'a path as the program'; S = '20261209-100000-a'; A = 'C:\Games\x' }
        @{ Why = 'a quote in the program'; S = '20261209-100000-a'; A = 'x" -Status aborted' }
        @{ Why = 'a line break in the program'; S = '20261209-100000-a'; A = "x`ny" }
        @{ Why = 'a program that is no text'; S = '20261209-100000-a'; A = @('x', 'y') }
        @{ Why = 'a name longer than any'; S = '20261209-100000-a'; A = 'x' * 129 }
    ) {
        { Test-TrayBenchmarkChoice -Request @{ session = $S; app = $A } } | Should -Throw
    }
    It 'refuses a malformed encoded request' {
        { ConvertFrom-TrayBenchmarkRequest -Encoded 'not base64!' } | Should -Throw '*Malformed*'
        { ConvertFrom-TrayBenchmarkRequest -Encoded ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('[1,2]'))) } | Should -Throw '*Malformed*'
        { ConvertFrom-TrayBenchmarkRequest -Encoded ('A' * 4100) } | Should -Throw '*Malformed*'
    }
    Context 'session state on disk (shared with the CLI)' {
        BeforeEach {
            $script:root = Join-Path $TestDrive "bench-$(Get-Random)"
            function New-Session([string]$Id, [string]$Status, [string]$Start, $Results) {
                $d = Join-Path $script:root $Id; New-Item -ItemType Directory -Force -Path $d | Out-Null
                [ordered]@{ id = $Id; name = "run $Id"; status = $Status; start = $Start; end = $null; game = 'Game'; results = $Results } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $d 'session.json')
            }
        }
        It 'finds nothing when there are no sessions' {
            $s = Get-TrayBenchmarkState -Root (Join-Path $TestDrive 'none')
            $s.Running | Should -BeNullOrEmpty; $s.Last | Should -BeNullOrEmpty; $s.Interrupted | Should -BeFalse
        }
        It 'reports the running session and the newest finished one with its summary' {
            New-Session '20261209-100000-a' 'completed' '2026-12-09T10:00:00Z' @{ sampled_fps_avg = 141.6; sampled_fps_1pct_low = 97.2; gpu_temp_max_c = 68.4; session_duration_s = 300 }
            New-Session '20261209-120000-b' 'running' '2026-12-09T12:00:00Z' $null
            $s = Get-TrayBenchmarkState -Root $script:root -BootTime ([datetime]'2026-12-09T08:00:00Z')
            $s.Running.Id | Should -Be '20261209-120000-b'
            $s.Running.Start | Should -Be ([DateTime]::Parse('2026-12-09T12:00:00Z').ToUniversalTime())
            $s.Interrupted | Should -BeFalse
            $s.Last.Summary | Should -Be 'completed: run 20261209-100000-a - 142 fps average, 1% low 97 (sampled), GPU 68 C max, 5 min'
        }
        It 'marks a running session cut short when Windows started after it (reboot or crash), so it survives a tray restart' {
            New-Session '20261209-120000-b' 'running' '2026-12-09T12:00:00Z' $null
            $s = Get-TrayBenchmarkState -Root $script:root -BootTime ([datetime]'2026-12-09T12:30:00Z')
            $s.Running.Name | Should -Be 'run 20261209-120000-b'
            $s.Interrupted | Should -BeTrue
        }
        It 'reads the profile and the account''s store together' {
            New-Session '20261209-100000-a' 'completed' '2026-12-09T10:00:00Z' @{ fps_avg = 200; fps_1pct_low = 150 }
            $profileRoot = $script:root
            $script:root = Join-Path $TestDrive "store-$(Get-Random)"
            New-Session '20261209-120000-b' 'running' '2026-12-09T12:00:00Z' $null
            $s = Get-TrayBenchmarkState -Root @($profileRoot, $script:root, (Join-Path $TestDrive 'none'))
            $s.Running.Id | Should -Be '20261209-120000-b'
            $s.Last.Id | Should -Be '20261209-100000-a'
        }
        It 'names the measured program' {
            New-Session '20261209-100000-a' 'completed' '2026-12-09T10:00:00Z' @{ fps_avg = 200; fps_1pct_low = 150; app = '3DMarkTimeSpy' }
            (Get-TrayBenchmarkState -Root $script:root).Last.Summary | Should -Be 'completed: run 20261209-100000-a - 200 fps average, 1% low 150 (exact, 3DMarkTimeSpy)'
        }
        It 'skips unreadable and oversized records' {
            New-Session '20261209-100000-a' 'completed' '2026-12-09T10:00:00Z' @{ fps_avg = 200; fps_1pct_low = 150 }
            $bad = Join-Path $script:root '20261209-130000-bad'; New-Item -ItemType Directory -Path $bad | Out-Null
            Set-Content -LiteralPath (Join-Path $bad 'session.json') -Value '{ not json'
            $big = Join-Path $script:root '20261209-140000-big'; New-Item -ItemType Directory -Path $big | Out-Null
            [IO.File]::WriteAllText((Join-Path $big 'session.json'), ('{"id":"x","status":"running","start":"2026-12-09T14:00:00Z","pad":"' + ('x' * 2.1MB) + '"}'))
            $s = Get-TrayBenchmarkState -Root $script:root
            $s.Running | Should -BeNullOrEmpty
            $s.Last.Summary | Should -Be 'completed: run 20261209-100000-a - 200 fps average, 1% low 150 (exact)'
        }
    }
}

Describe 'Exporting diagnostics from the tray' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot '..\src\scripts\Diagnostics.psm1') -Force
        # Thursday 2026-12-10 09:15 local time.
        $script:Now = [datetime]::new(2026, 12, 10, 9, 15, 0, [DateTimeKind]::Local)
    }
    It 'reads "<Text>" as <Want>' -TestCases @(
        @{ Text = 'now'; Want = '2026-12-10 09:15:00' }
        @{ Text = '30 minutes ago'; Want = '2026-12-10 08:45:00' }
        @{ Text = '10 min ago'; Want = '2026-12-10 09:05:00' }
        @{ Text = '90s ago'; Want = '2026-12-10 09:13:30' }
        @{ Text = '2 hours ago'; Want = '2026-12-10 07:15:00' }
        @{ Text = 'an hour ago'; Want = '2026-12-10 08:15:00' }
        @{ Text = 'half an hour ago'; Want = '2026-12-10 08:45:00' }
        @{ Text = '3 days ago'; Want = '2026-12-07 09:15:00' }
        @{ Text = 'a week ago'; Want = '2026-12-03 09:15:00' }
        @{ Text = 'today'; Want = '2026-12-10 00:00:00' }
        @{ Text = 'yesterday'; Want = '2026-12-09 00:00:00' }
        @{ Text = 'monday'; Want = '2026-12-07 00:00:00' }
        @{ Text = 'thursday'; Want = '2026-12-10 00:00:00' }
        @{ Text = 'last thursday'; Want = '2026-12-03 00:00:00' }
        @{ Text = 'last monday at 10pm'; Want = '2026-12-07 22:00:00' }
        @{ Text = 'Last Monday 22:30'; Want = '2026-12-07 22:30:00' }
        @{ Text = 'yesterday at 10pm'; Want = '2026-12-09 22:00:00' }
        @{ Text = '10pm yesterday'; Want = '2026-12-09 22:00:00' }
        @{ Text = 'Yesterday 11:45 PM'; Want = '2026-12-09 23:45:00' }
        @{ Text = 'tuesday 14:30'; Want = '2026-12-08 14:30:00' }
        @{ Text = '10pm'; Want = '2026-12-09 22:00:00' }
        @{ Text = '8am'; Want = '2026-12-10 08:00:00' }
        @{ Text = '9:30'; Want = '2026-12-09 09:30:00' }
        @{ Text = 'at 7:05:30 p.m.'; Want = '2026-12-09 19:05:30' }
        @{ Text = '12 am'; Want = '2026-12-10 00:00:00' }
        @{ Text = 'noon'; Want = '2026-12-09 12:00:00' }
        @{ Text = 'midnight'; Want = '2026-12-10 00:00:00' }
        @{ Text = 'today at noon'; Want = '2026-12-10 12:00:00' }
        @{ Text = '2026-12-08 21:14'; Want = '2026-12-08 21:14:00' }
        @{ Text = '2026-12-08T21:14:05'; Want = '2026-12-08 21:14:05' }
    ) {
        (ConvertFrom-TrayTime -Text $Text -Now $Now).ToString('yyyy-MM-dd HH:mm:ss') | Should -BeExactly $Want
    }
    It 'refuses "<Text>"' -TestCases @(
        @{ Text = '' }; @{ Text = 'blah' }; @{ Text = '25:00' }; @{ Text = '13pm' }; @{ Text = '10' }; @{ Text = 'monday 10:61' }
        @{ Text = 'last' }; @{ Text = '5 parsecs ago' }; @{ Text = 'x' * 61 }
    ) {
        { ConvertFrom-TrayTime -Text $Text -Now $Now } | Should -Throw
    }
    It 'validates a request and round-trips it through the base64 the elevated script receives' {
        $s = [DateTime]::UtcNow.AddMinutes(-30); $e = [DateTime]::UtcNow
        $b64 = ConvertTo-TrayExportRequest -Request @{ start = $s.ToLocalTime(); end = $e; label = 'last-30-min'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' }
        $b64 | Should -Match '^[A-Za-z0-9+/]+={0,2}$'
        $r = ConvertFrom-TrayExportRequest -Encoded $b64
        $r.start | Should -BeExactly $s.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $r.end | Should -BeExactly $e.ToString('yyyy-MM-ddTHH:mm:ssZ')
        $r.label | Should -BeExactly 'last-30-min'
        $r.privacy | Should -BeExactly 'shareable'
        $r.id | Should -BeExactly '0123456789abcdef0123456789abcdef'
    }
    It 'refuses <Why>' -TestCases @(
        @{ Why = 'an end before the start'; R = @{ start = [DateTime]::UtcNow; end = [DateTime]::UtcNow.AddMinutes(-5); label = 'custom'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'an end in the future'; R = @{ start = [DateTime]::UtcNow; end = [DateTime]::UtcNow.AddHours(1); label = 'custom'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'more than 24 hours'; R = @{ start = [DateTime]::UtcNow.AddHours(-25); end = [DateTime]::UtcNow; label = 'custom'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'a time that is not ISO 8601 UTC'; R = @{ start = '10pm'; end = [DateTime]::UtcNow; label = 'custom'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'an unknown label'; R = @{ start = [DateTime]::UtcNow.AddMinutes(-5); end = [DateTime]::UtcNow; label = '..\x'; privacy = 'shareable'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'an unknown privacy mode'; R = @{ start = [DateTime]::UtcNow.AddMinutes(-5); end = [DateTime]::UtcNow; label = 'custom'; privacy = 'public'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'no privacy mode'; R = @{ start = [DateTime]::UtcNow.AddMinutes(-5); end = [DateTime]::UtcNow; label = 'custom'; id = '0123456789abcdef0123456789abcdef' } }
        @{ Why = 'an id that is a path'; R = @{ start = [DateTime]::UtcNow.AddMinutes(-5); end = [DateTime]::UtcNow; label = 'custom'; privacy = 'full'; id = '..\..\x' } }
        @{ Why = 'no id'; R = @{ start = [DateTime]::UtcNow.AddMinutes(-5); end = [DateTime]::UtcNow; label = 'custom'; privacy = 'full' } }
    ) {
        { Test-TrayExportRequest -Request $R } | Should -Throw
    }
    It 'refuses a malformed encoded request' {
        { ConvertFrom-TrayExportRequest -Encoded 'not base64!' } | Should -Throw '*Malformed*'
        { ConvertFrom-TrayExportRequest -Encoded ([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('"x"'))) } | Should -Throw '*Malformed*'
        { ConvertFrom-TrayExportRequest -Encoded ('A' * 1100) } | Should -Throw '*Malformed*'
    }
    It 'shows the same resolution as the export uses, for <Minutes> minutes' -TestCases @(
        @{ Minutes = 5 }; @{ Minutes = 15 }; @{ Minutes = 16 }; @{ Minutes = 60 }; @{ Minutes = 61 }; @{ Minutes = 360 }; @{ Minutes = 361 }; @{ Minutes = 1440 }
    ) {
        $e = [DateTime]::UtcNow; $plan = Get-DiagnosticsPlan -Start $e.AddMinutes(-$Minutes) -End $e
        $shown = Get-TrayExportResolution -Span ([TimeSpan]::FromMinutes($Minutes))
        $want = switch ($plan.IntervalSeconds) { 0 { 'every sample' } 10 { 'HWiNFO readings per 10 seconds' } 60 { 'HWiNFO readings per minute' } 300 { 'HWiNFO readings per 5 minutes' } }
        $shown | Should -BeExactly $want
    }
    It 'lists crash events newest first, named by what they are, without paths' {
        $t = [datetime]'2026-12-10 08:00'
        $ev = @(
            [pscustomobject]@{ ProviderName = 'nvlddmkm'; Id = 153; Level = 2; TimeCreated = $t.AddMinutes(-30); Properties = @() }
            [pscustomobject]@{ ProviderName = 'Microsoft-Windows-WHEA-Logger'; Id = 17; Level = 3; TimeCreated = $t.AddMinutes(-20); Properties = @() }
            [pscustomobject]@{ ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 41; Level = 1; TimeCreated = $t.AddMinutes(-10); Properties = @() }
            [pscustomobject]@{ ProviderName = 'Application Error'; Id = 1000; Level = 2; TimeCreated = $t; Properties = @([pscustomobject]@{ Value = 'Game.exe' }) }
            [pscustomobject]@{ ProviderName = 'Application Error'; Id = 1000; Level = 2; TimeCreated = $t.AddMinutes(-5); Properties = @([pscustomobject]@{ Value = 'C:\Users\someone\evil"name.exe' }) }
        )
        $r = @(Get-TrayCrashEvent -Events $ev -Max 4)
        $r.Count | Should -Be 4
        $r[0].What | Should -BeExactly 'Application crashed'; $r[0].Detail | Should -BeExactly 'Game.exe'
        $r[1].Detail | Should -BeExactly 'Application Error 1000'
        $r[2].What | Should -BeExactly 'Restarted without shutting down'
        $r[3].What | Should -BeExactly 'Corrected hardware error (WHEA)'
    }
}

Describe 'The window of a tray action' {
    # Invoke-TrayAction.ps1 runs a setup folder script for the tray, then closes its window when it worked.
    BeforeAll {
        $script:setup = Join-Path ([IO.Path]::GetTempPath()) ('wtf-ta-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-Item -ItemType Directory -Force -Path (Join-Path $script:setup 'scripts') | Out-Null
        Copy-Item (Join-Path $PSScriptRoot '..\src\scripts\Invoke-TrayAction.ps1') (Join-Path $script:setup 'scripts')
        $script:run = {
            param([string]$Body, [string[]]$Arguments = @())
            Set-Content -LiteralPath (Join-Path $script:setup 'rescan-hardware.ps1') -Value $Body
            $sw = [Diagnostics.Stopwatch]::StartNew()
            # Input redirected (one Enter for a Read-Host), as a test cannot press keys.
            $out = "`n" | & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:setup 'scripts\Invoke-TrayAction.ps1') -Script rescan-hardware.ps1 -CloseAfter 1 @Arguments 2>&1
            [pscustomobject]@{ Code = $LASTEXITCODE; Out = ($out | Out-String); Seconds = $sw.Elapsed.TotalSeconds }
        }
    }
    AfterAll { Remove-Item -LiteralPath $script:setup -Recurse -Force -ErrorAction SilentlyContinue }
    It 'closes by itself after a script that worked, and passes the arguments on' {
        $r = & $script:run 'param([string]$Name, [switch]$Flag) "ran with $Name $Flag"; exit 0' @('-Name', 'x', '-Flag')
        $r.Code | Should -Be 0
        $r.Out | Should -Match 'ran with x True'
        $r.Out | Should -Match 'closes in 1 seconds'
        $r.Out | Should -Not -Match 'Press Enter'
    }
    It 'waits for Enter when there is something to do (exit code 3)' {
        $r = & $script:run '"import these files"; exit 3'
        $r.Code | Should -Be 3
        $r.Out | Should -Match 'Press Enter to close'
    }
    It 'waits for Enter after a failure, an exit code or an error' {
        foreach ($body in 'exit 1', 'throw "Grafana unreachable"') {
            $r = & $script:run $body
            $r.Code | Should -Be 1 -Because $body
            $r.Out | Should -Match 'did not finish'
        }
        (& $script:run 'throw "Grafana unreachable"').Out | Should -Match 'Grafana unreachable'
    }
}

Describe 'A game recorded under another program''s name' {
    BeforeAll {
        # 2026-12-28: SWZeroCompany's frames were recorded as powershell.exe for four hours, and the tray said all was well.
        function New-Fact([string]$Label = 'powershell', [string]$Name = 'SWZeroCompany', $Gpu = 95, $LabelGpu = 0, [int]$GamePid = 22232) {
            [pscustomobject]@{ Label = $Label; Pid = $GamePid; Name = $Name; Gpu = $Gpu; LabelGpu = $LabelGpu } }
        function Invoke-Check([object[]]$Facts) { $st = $null; foreach ($f in $Facts) { $st = Update-TrayFrameState -State $st -Fact $f }; $st }
    }
    It 'is said after three checks in a row, not earlier, and makes HWiNFO''s state degraded though readings arrive' {
        (Invoke-Check @((New-Fact), (New-Fact))).Problem | Should -Be ''
        $st = Invoke-Check @((New-Fact), (New-Fact), (New-Fact))
        $st.Problem | Should -Be "restart HWiNFO: it records SWZeroCompany's frames as powershell"
        $now = [DateTimeOffset]::UtcNow; $t = $now.ToUnixTimeSeconds()
        $rec = foreach ($i in 1, 0) { [pscustomobject]@{ name = 'internal_gather'; timestamp = $t - 10 * $i; tags = [pscustomobject]@{ alias = 'hwinfo' }; fields = [pscustomobject]@{ metrics_gathered = 1000 - 400 * $i; errors = 0 } } }
        (Get-TrayHealth -Records $rec -ServiceState Running -Now $now).HWiNFO.State | Should -Be 'Healthy'
        $h = Get-TrayHealth -Records $rec -ServiceState Running -Now $now -FrameProblem $st.Problem
        $h.HWiNFO.State | Should -Be 'Degraded'; $h.HWiNFO.Detail | Should -Match 'restart HWiNFO'
    }
    It 'stays while the game runs, also with another window in front or HWiNFO unreadable; ends when HWiNFO names the game or the game ends' {
        $st = Invoke-Check @((New-Fact), (New-Fact), (New-Fact))
        (Update-TrayFrameState -State $st -Fact (New-Fact -Label 'firefox' -Name 'firefox' -Gpu $null -GamePid 7)).Problem | Should -Not -BeNullOrEmpty
        (Update-TrayFrameState -State $st -Fact $null).Problem | Should -Not -BeNullOrEmpty
        (Update-TrayFrameState -State $st -Fact (New-Fact -Label 'SWZeroCompany' -Gpu $null)).Problem | Should -Be ''
        (Update-TrayFrameState -State $st -Fact $null -Running $false).Problem | Should -Be ''
    }
    It 'no alarm: <why>' -ForEach @(
        @{ why = 'HWiNFO names the game'; f = @{ Label = 'SWZeroCompany'; Gpu = $null } }
        @{ why = 'the named program draws too (a video next to the game)'; f = @{ Label = 'firefox'; LabelGpu = 12 } }
        @{ why = 'the program in front hardly uses the GPU (an editor while a video plays)'; f = @{ Label = 'firefox'; Name = 'notepad'; Gpu = 2 } }
        @{ why = 'Windows'' compositor, named when nothing else draws'; f = @{ Label = 'dwm' } }
        @{ why = 'a desktop app in front: its GPU use is not even measured'; f = @{ Label = 'Discord'; Name = 'firefox'; Gpu = $null } }
    ) { (Invoke-Check @((New-Fact @f), (New-Fact @f), (New-Fact @f), (New-Fact @f))).Problem | Should -Be '' }
    It 'counts only checks in a row, of the same game and the same name' {
        (Invoke-Check @((New-Fact), (New-Fact), $null, (New-Fact))).Problem | Should -Be ''
        (Invoke-Check @((New-Fact), (New-Fact), (New-Fact -GamePid 5))).Problem | Should -Be ''
        (Invoke-Check @((New-Fact), (New-Fact -Label 'pwsh'), (New-Fact))).Problem | Should -Be ''
    }
    It 'reads the facts: the name HWiNFO gives, and the GPU only when the names differ and a game may be in front' {
        InModuleScope Tray {
            function Get-HwinfoSnapshot { }
            Mock Get-HwinfoSnapshot { [pscustomobject]@{ Readings = @([pscustomobject]@{ SensorName = 'CPU'; SensorNameOrig = 'CPU' }, [pscustomobject]@{ SensorName = 'PresentMon [powershell.exe]'; SensorNameOrig = 'PresentMon' }) } }
            Mock Get-TrayGpuShare { @{ 22232 = 91.5; 50 = 0.4; 51 = 0.2 } }
            Mock Get-Process { [pscustomobject]@{ ProcessName = $script:front; Id = 22232 } } -ParameterFilter { $Id }
            Mock Get-Process { [pscustomobject]@{ Id = 50 }, [pscustomobject]@{ Id = 51 } } -ParameterFilter { $Name }
            $script:front = 'SWZeroCompany'
            $f = Get-TrayFrameFact -ForegroundPid 22232
            $f.Label | Should -Be 'powershell'; $f.Gpu | Should -Be 91.5; $f.LabelGpu | Should -BeGreaterThan 0.5; $f.LabelGpu | Should -BeLessThan 0.7
            foreach ($n in 'powershell', 'firefox') { $script:front = $n; (Get-TrayFrameFact -ForegroundPid 22232).Gpu | Should -BeNullOrEmpty }
            Should -Invoke Get-TrayGpuShare -Times 1 -Exactly
            Mock Get-HwinfoSnapshot { [pscustomobject]@{ Readings = @([pscustomobject]@{ SensorName = 'PresentMon'; SensorNameOrig = 'PresentMon' }) } }
            Get-TrayFrameFact -ForegroundPid 22232 | Should -BeNullOrEmpty
        }
    }
    It 'leaves out the same desktop apps as the dashboards' {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\HardwareProfile.psm1') -Force
        InModuleScope Tray { $script:NotGames } | Should -Be (Get-DefaultPresentMonExclude)
    }
}

Describe 'The game a benchmark names' {
    BeforeAll {
        $script:Procs = @([pscustomobject]@{ ProcessName = 'SWZeroCompany'; MainWindowTitle = "STAR WARS Zero Company$([char]0x2122)  " }, [pscustomobject]@{ ProcessName = 'SWZeroCompany'; MainWindowTitle = '' }
            [pscustomobject]@{ ProcessName = 'firefox'; MainWindowTitle = 'News' }, [pscustomobject]@{ ProcessName = 'chrome'; MainWindowTitle = 'News' }, [pscustomobject]@{ ProcessName = 'svc'; MainWindowTitle = '' })
    }
    It "'<g>' is <is>" -ForEach @(
        @{ g = 'SWZeroCompany'; is = 'SWZeroCompany' }, @{ g = 'swzerocompany.exe'; is = 'SWZeroCompany' }
        @{ g = 'Star Wars - Zero Company'; is = 'SWZeroCompany' }      # what was typed on 2026-12-28: no FPS at all
        @{ g = 'News'; is = $null }, @{ g = 'Zero Company'; is = $null }, @{ g = '- -'; is = $null }, @{ g = 'Cyberpunk2077'; is = $null }
    ) { Resolve-TrayBenchmarkGame -Game $g -Process $Procs | Should -Be $is }
}
