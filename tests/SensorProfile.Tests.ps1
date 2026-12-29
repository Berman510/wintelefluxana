# The 2.0 hardware profile (src/scripts/SensorProfile.psm1, docs/data-model.md): built from a sensor scan and facts
# about the host, validated, written and read. Scans here are synthetic; examples/sensor-profile-lhm.json is made from
# tests/fixtures/scans/lhm-reference-scan.json, which the .NET tests keep in step with the collector's scan.
# This file is ASCII on purpose (Windows PowerShell 5.1 reads a script without a BOM as ANSI): non-ASCII test text is
# built from [char] codes.

BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $Repo 'src\scripts\HardwareProfile.psm1') -Force
    Import-Module (Join-Path $Repo 'src\scripts\SensorProfile.psm1') -Force
    $script:Utf8 = New-Object Text.UTF8Encoding $false
    $script:Scans = 0

    function New-Reading {
        <# One reading as the collector's scan lists it; the key is made from the identity, as the collector does. #>
        param([string]$Component = 'cpu', [string]$Sensor = 'cpu', [string]$Reading = 'cpu_package_temperature', [string]$Unit = 'celsius',
            $Tags = @{ cpuIndex = '0' }, [string]$SensorName = 'AMD Ryzen 7 9850X3D', [string]$ReadingName = 'Core (Tctl/Tdie)',
            [string]$Source = 'lhm', [bool]$HasValue = $true, [string]$Key)
        $t = [ordered]@{}
        foreach ($k in @($Tags.Keys | Sort-Object)) { $t[$k] = $Tags[$k] }
        if (-not $Key) { $Key = (@($Component, $Sensor, $Reading, $Unit) + @($t.Keys | ForEach-Object { "$_=$($t[$_])" })) -join '|' }
        [ordered]@{ metricKey = $Key; component = $Component; sensor = $Sensor; reading = $Reading; unit = $Unit; source = $Source
            tags = $t; sourceSensorName = $SensorName; sourceReadingName = $ReadingName; hasValue = $HasValue }
    }
    function New-GpuReading([int]$Index, [string]$Name, [string]$Reading = 'gpu_temperature', [string]$Kind = 'discrete', [string]$Unit = 'celsius', [string]$Source = 'lhm') {
        New-Reading -Component gpu -Sensor "gpu[$Index]" -Reading $Reading -Unit $Unit -Tags @{ gpuIndex = "$Index"; gpuKind = $Kind } -SensorName $Name -ReadingName $Reading -Source $Source
    }
    function New-ProcessReading([string]$Process, [string]$Reading = 'framerate_presented_avg', [string]$Unit = 'fps', [string]$Source = 'hwinfo') {
        $id = ($Process.ToLowerInvariant() -replace '[^a-z0-9]+', '_')
        New-Reading -Component other -Sensor "other[presentmon_$id]" -Reading $Reading -Unit $Unit -Tags @{ process = $Process } -SensorName "PresentMon [$Process]" -ReadingName $Reading -Source $Source
    }
    function Write-Scan {
        <# The file the collector writes: UTF-8 without a BOM. #>
        param([object[]]$Readings = @(), [hashtable]$Change = @{})
        $doc = [ordered]@{ schemaVersion = 1; kind = 'scan'; generatedUtc = '2026-12-27T12:34:56.7890000+00:00'; readings = [object[]]$Readings }
        foreach ($k in $Change.Keys) { if ($null -eq $Change[$k]) { $doc.Remove($k) } else { $doc[$k] = $Change[$k] } }
        $script:Scans++
        $path = Join-Path $TestDrive "scan$($script:Scans).json"
        [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $doc -Depth 8), $script:Utf8)
        $path
    }
    function New-HostFacts([bool]$Smi = $true) {
        Get-SensorProfileHostFact -ComputerName 'TEST-A-PC' -SystemDrive 'C:' -LogicalProcessors 16 -NvidiaSmiAvailable $Smi
    }
    function New-FromReading([object[]]$Readings, [bool]$Smi = $true) { New-SensorProfile -ScanPath (Write-Scan $Readings) -HostFacts (New-HostFacts $Smi) }
    function New-ValidProfile {
        New-FromReading @((New-Reading), (New-GpuReading 0 'NVIDIA GeForce RTX 5090'))
    }
    function Get-ChangedProfileProblem([scriptblock]$Change) {
        $p = New-ValidProfile
        & $Change $p
        @(Test-SensorProfile -Profile $p) -join "`n"
    }
}

Describe 'New-SensorProfile' {
    It 'makes a schema 2 profile from a scan and the host facts' {
        $p = New-ValidProfile
        $p.SchemaVersion | Should -Be 2
        $p.GeneratedBy | Should -Be 'wintelefluxana/scripts/SensorProfile.psm1'
        $p.GeneratorVersion | Should -Be 'dev'
        $p.GeneratedAt | Should -BeExactly '2026-12-27T12:34:56Z'
        $p.ComputerName | Should -Be 'TEST-A-PC'
        $p.SystemDrive | Should -Be 'C:'
        $p.LogicalProcessors | Should -Be 16
        $p.Source | Should -BeExactly 'lhm'
        @($p.Readings).Count | Should -Be 2
        @($p.ProcessReadings).Count | Should -Be 0
        @(Test-SensorProfile -Profile $p).Count | Should -Be 0
    }
    It 'keeps each reading''s identity, source names and hasValue' {
        $p = New-FromReading @((New-Reading -HasValue $false), (New-Reading -Reading cpu_bus_clock -Unit mhz -ReadingName 'Bus Speed'))
        $r = @($p.Readings | Where-Object reading -eq 'cpu_package_temperature')[0]
        @($r.PSObject.Properties.Name) | Should -Be @('metricKey', 'component', 'sensor', 'reading', 'unit', 'source', 'tags', 'sourceSensorName', 'sourceReadingName', 'hasValue')
        $r.metricKey | Should -BeExactly 'cpu|cpu|cpu_package_temperature|celsius|cpuIndex=0'
        $r.tags.cpuIndex | Should -BeExactly '0'
        $r.sourceSensorName | Should -Be 'AMD Ryzen 7 9850X3D'
        $r.sourceReadingName | Should -Be 'Core (Tctl/Tdie)'
        $r.hasValue | Should -BeFalse
    }
    It 'lists readings in ordinal order of their keys, whatever order the scan has' {
        $rows = 'b', 'A', 'a', 'B', '_x' | ForEach-Object { New-Reading -Reading "r$_" -Key "k|$_" }
        $p = New-FromReading $rows
        @($p.Readings | ForEach-Object metricKey) | Should -BeExactly @('k|A', 'k|B', 'k|_x', 'k|a', 'k|b')
    }
    It 'names the CPU and its vendor from <Name>' -ForEach @(
        @{ Name = 'LHM (AMD)'; Source = 'lhm'; Sensors = @('AMD Ryzen 7 9850X3D'); Full = 'AMD Ryzen 7 9850X3D'; Short = 'Ryzen 7 9850X3D'; Vendor = 'AMD' }
        @{ Name = 'LHM (Intel)'; Source = 'lhm'; Sensors = @('Intel Core i9-12900K'); Full = 'Intel Core i9-12900K'; Short = 'Core i9-12900K'; Vendor = 'Intel' }
        @{ Name = 'HWiNFO''s several CPU sensors'; Source = 'hwinfo'; Full = 'Intel Core i9-12900K'; Short = 'Core i9-12900K'; Vendor = 'Intel'
            Sensors = @('CPU [#0]: Intel Core i9-12900K: Enhanced', 'CPU [#0]: Intel Core i9-12900K: C-State Residency', 'CPU [#0]: Intel Core i9-12900K', 'CPU [#0]: Intel Core i9-12900K: DTS') }
        @{ Name = 'a maker it does not know'; Source = 'lhm'; Sensors = @('Snapdragon X Elite'); Full = 'Snapdragon X Elite'; Short = 'Snapdragon X Elite'; Vendor = 'Unknown' }
    ) {
        $i = 0
        $rows = @($Sensors | ForEach-Object { $i++; New-Reading -Reading "r$i" -SensorName $_ -Source $Source })
        $p = New-FromReading $rows
        $p.Cpu.Name | Should -BeExactly $Full
        $p.Cpu.ShortName | Should -BeExactly $Short
        $p.Cpu.Vendor | Should -Be $Vendor
    }
    It 'describes one GPU, with the property names the 1.x profile has' {
        $p = New-FromReading @((New-Reading), (New-GpuReading 0 'NVIDIA GeForce RTX 5090'), (New-GpuReading 0 'NVIDIA GeForce RTX 5090' 'gpu_power' -Unit watt))
        @($p.Gpus).Count | Should -Be 1
        $g = @($p.Gpus)[0]
        $g.Sensor | Should -BeExactly 'gpu[0]'
        $g.GpuIndex | Should -Be 0
        $g.Name | Should -Be 'NVIDIA GeForce RTX 5090'
        $g.Vendor | Should -Be 'NVIDIA'
        $g.Integrated | Should -BeFalse
        $g.Readings | Should -Be 2
        $g.HasPcieCounters | Should -BeFalse
        $p.Gpu.Sensor | Should -BeExactly 'gpu[0]'
        $p.Gpu.ShortName | Should -Be 'RTX 5090'
        $p.Gpu.Vendor | Should -Be 'NVIDIA'
        $p.Gpu.NvidiaSmi | Should -BeTrue
    }
    It 'takes the discrete GPU as the primary one, also when the integrated one has more readings' {
        $rows = @((New-Reading)
            (New-GpuReading 0 'NVIDIA GeForce RTX 5090')
            (New-GpuReading 1 'AMD Radeon(TM) Graphics' -Kind integrated)
            (New-GpuReading 1 'AMD Radeon(TM) Graphics' 'gpu_power' -Kind integrated -Unit watt))
        $p = New-FromReading $rows
        @($p.Gpus | ForEach-Object GpuIndex) | Should -Be @(0, 1)
        @($p.Gpus | ForEach-Object Vendor) | Should -Be @('NVIDIA', 'AMD')
        @($p.Gpus | ForEach-Object Integrated) | Should -Be @($false, $true)
        $p.Gpu.GpuIndex | Should -Be 0
    }
    It 'takes the discrete GPU with the most readings of two, and reads HWiNFO''s GPU names and PCIe counters' {
        $a = 'dGPU [#0]: AMD Radeon RX 6400'
        $b = 'dGPU [#1]: NVIDIA GeForce RTX 4080: ASUS ROG STRIX RTX 4080'
        $rows = @((New-GpuReading 0 $a -Source hwinfo)
            (New-GpuReading 1 $b -Source hwinfo)
            (New-GpuReading 1 $b 'recovery_count' -Unit none -Source hwinfo))
        $p = New-FromReading $rows
        $p.Gpu.GpuIndex | Should -Be 1
        $p.Gpu.Name | Should -BeExactly 'NVIDIA GeForce RTX 4080: ASUS ROG STRIX RTX 4080'
        $p.Gpu.HasPcieCounters | Should -BeTrue
        @($p.Gpus | ForEach-Object HasPcieCounters) | Should -Be @($false, $true)
        @($p.Gpus)[0].Name | Should -BeExactly 'AMD Radeon RX 6400'
    }
    It 'takes an integrated GPU as the primary one when there is no other' {
        $p = New-FromReading @((New-GpuReading 0 'Intel(R) UHD Graphics 770' -Kind integrated))
        $p.Gpu.GpuIndex | Should -Be 0
        $p.Gpu.Integrated | Should -BeTrue
        $p.Gpu.Vendor | Should -Be 'Intel'
        $p.Gpu.NvidiaSmi | Should -BeFalse
    }
    It 'has no GPU on a PC without one' {
        $p = New-FromReading @((New-Reading))
        @($p.Gpus).Count | Should -Be 0
        $p.Gpu.Sensor | Should -BeNullOrEmpty
        $p.Gpu.GpuIndex | Should -BeNullOrEmpty
        $p.Gpu.Vendor | Should -Be 'Unknown'
        $p.Gpu.NvidiaSmi | Should -BeFalse
        $p.Gpu.HasPcieCounters | Should -BeFalse
        @(Test-SensorProfile -Profile $p).Count | Should -Be 0
        # Written as nulls, not as empty objects, and still valid when read back.
        $out = Join-Path $TestDrive 'nogpu.json'
        Write-SensorProfile -Profile $p -Path $out
        [IO.File]::ReadAllText($out) | Should -Not -Match '\{\s*\},?\s*"GpuIndex"|"(Sensor|GpuIndex|Name|ShortName)":\s*\{'
        $back = Read-SensorProfile -Path $out
        $null -eq $back.Gpu.Sensor | Should -BeTrue
        $null -eq $back.Gpu.ShortName | Should -BeTrue
    }
    It 'leaves the CPU name empty, not wrong, when the scan has no CPU reading' {
        $p = New-FromReading @((New-GpuReading 0 'NVIDIA GeForce RTX 5090'))
        $out = Join-Path $TestDrive 'nocpu.json'
        Write-SensorProfile -Profile $p -Path $out
        $back = Read-SensorProfile -Path $out
        $null -eq $back.Cpu.Name | Should -BeTrue
        $null -eq $back.Cpu.ShortName | Should -BeTrue
        $back.Cpu.Vendor | Should -Be 'Unknown'
    }
    It 'uses nvidia-smi only for an NVIDIA GPU and only when it is there' {
        (New-FromReading @((New-GpuReading 0 'NVIDIA GeForce RTX 5090')) -Smi $false).Gpu.NvidiaSmi | Should -BeFalse
        (New-FromReading @((New-GpuReading 0 'AMD Radeon RX 7900 XTX'))).Gpu.NvidiaSmi | Should -BeFalse
    }
    It 'summarises the per-process readings, keeping no process names' {
        $rows = @((New-Reading -Source hwinfo)
            (New-ProcessReading 'dwm.exe')
            (New-ProcessReading 'MyGame.exe')
            (New-ProcessReading 'MyGame.exe' 'frame_time_presented_avg' 'ms')
            (New-ProcessReading 'dwm.exe' 'frame_time_presented_avg' 'ms'))
        $p = New-FromReading $rows
        @($p.Readings).Count | Should -Be 1
        $p.PresentMon.Enabled | Should -BeTrue
        $p.PresentMon.State | Should -Be 'active'
        @($p.PresentMon.Exclude) | Should -Contain 'dwm'
        @($p.ProcessReadings).Count | Should -Be 2
        @($p.ProcessReadings | ForEach-Object reading) | Should -BeExactly @('frame_time_presented_avg', 'framerate_presented_avg')
        $k = @($p.ProcessReadings)[1]
        @($k.PSObject.Properties.Name) | Should -Be @('component', 'sensor', 'reading', 'unit')
        $k.component | Should -BeExactly 'other'
        $k.sensor | Should -BeExactly 'other[presentmon]'
        $k.unit | Should -BeExactly 'fps'
        ($p | ConvertTo-Json -Depth 10) | Should -Not -Match 'MyGame|dwm\.exe'
    }
    It 'says when only desktop apps present, and when there are no PresentMon readings' {
        (New-FromReading @((New-Reading -Source hwinfo), (New-ProcessReading 'dwm.exe'))).PresentMon.State | Should -Be 'inactive'
        $none = New-FromReading @((New-Reading))
        $none.PresentMon.Enabled | Should -BeFalse
        $none.PresentMon.State | Should -Be 'unavailable'
    }
    It 'accepts keys and names that differ only in case: InfluxDB tags are case-sensitive' {
        $rows = @((New-Reading -Reading vcore -Tags @{ rail = 'core' }), (New-Reading -Reading vcore -Tags @{ rail = 'Core' }))
        $p = New-FromReading $rows
        @($p.Readings).Count | Should -Be 2
        @($p.Readings | ForEach-Object { $_.tags.rail }) | Should -BeExactly @('Core', 'core')
    }
    It 'refuses two readings with one key, or with one series under two keys' {
        { New-FromReading @((New-Reading), (New-Reading)) } | Should -Throw '*listed twice*'
        { New-FromReading @((New-Reading -Key 'a'), (New-Reading -Key 'b')) } | Should -Throw '*same series*'
    }
    It 'refuses a scan that mixes sources, also when only a per-process reading differs' {
        { New-FromReading @((New-Reading), (New-Reading -Reading r2 -Source hwinfo)) } | Should -Throw '*one source*'
        { New-FromReading @((New-Reading), (New-ProcessReading 'dwm.exe')) } | Should -Throw '*one source*'
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'the collector''s own profile (no kind)'; Change = @{ kind = $null }; Message = '*not a sensor scan*' }
        @{ Name = 'another kind'; Change = @{ kind = 'Scan' }; Message = '*not a sensor scan*' }
        @{ Name = 'a newer scan format'; Change = @{ schemaVersion = 2 }; Message = '*schemaVersion*2*' }
        @{ Name = 'a scan without a schemaVersion'; Change = @{ schemaVersion = $null }; Message = '*schemaVersion*' }
        @{ Name = 'a scan without a time'; Change = @{ generatedUtc = $null }; Message = '*generatedUtc*' }
        @{ Name = 'a scan without readings'; Change = @{ readings = $null }; Message = '*no readings*' }
    ) {
        $path = Write-Scan @((New-Reading)) $Change
        { New-SensorProfile -ScanPath $path -HostFacts (New-HostFacts) } | Should -Throw $Message
    }
    It 'refuses a file that is missing or not JSON, readably' {
        { New-SensorProfile -ScanPath (Join-Path $TestDrive 'none.json') -HostFacts (New-HostFacts) } | Should -Throw 'Sensor scan not found*'
        $bad = Join-Path $TestDrive 'bad.json'
        [IO.File]::WriteAllText($bad, '{ "kind": ')
        { New-SensorProfile -ScanPath $bad -HostFacts (New-HostFacts) } | Should -Throw '*is not valid JSON*'
        [IO.File]::WriteAllText($bad, '[1, 2]')
        { New-SensorProfile -ScanPath $bad -HostFacts (New-HostFacts) } | Should -Throw '*not a JSON object*'
    }
    It 'refuses a scan whose only readings are per-process ones' {
        { New-FromReading @((New-ProcessReading 'dwm.exe')) } | Should -Throw '*Readings is missing or empty*'
    }
}

Describe 'The games'' readings' {
    It 'a scan''s processReadings are in the profile without a game running, and can be turned off and on again' {
        $scan = [IO.File]::ReadAllText((Join-Path $script:Repo 'tests\fixtures\scans\lhm-reference-scan.json')) | ConvertFrom-Json
        @($scan.processReadings).Count | Should -Be 23
        $file = Join-Path $TestDrive 'games.json'
        Copy-Item -LiteralPath (Join-Path $script:Repo 'examples\sensor-profile-lhm.json') -Destination $file
        $on = Read-SensorProfile -Path $file
        @(Get-ProfileGameReading $on).Count | Should -Be 23
        Set-ProfileGameReading -Path $file -Enabled $false | Should -BeFalse
        $off = Read-SensorProfile -Path $file
        $off.PresentMon.Enabled | Should -BeFalse; $off.PresentMon.State | Should -Be 'unavailable'; @($off.ProcessReadings).Count | Should -Be 23
        @(Get-ProfileGameReading $off).Count | Should -Be 0
        @(Get-ProfileGameReading @($off, $on)).Count | Should -Be 23 -Because 'one dashboard can be made of several PCs'
        Set-ProfileGameReading -Path $file -Enabled $true | Should -BeTrue
        (Read-SensorProfile -Path $file).PresentMon.State | Should -Be 'inactive'
    }
    It 'a profile that lists none has none to turn on, and HWiNFO''s are left as its scan found them' {
        $file = Join-Path $TestDrive 'nogames.json'
        $p = Read-SensorProfile -Path (Join-Path $script:Repo 'examples\sensor-profile-lhm.json')
        $p.ProcessReadings = @(); $p.PresentMon.Enabled = $false; $p.PresentMon.State = 'unavailable'
        Write-SensorProfile -Profile $p -Path $file
        Set-ProfileGameReading -Path $file -Enabled $true | Should -BeFalse
        $p = Read-SensorProfile -Path (Join-Path $script:Repo 'examples\sensor-profile-lhm.json')
        $p.Source = 'hwinfo'; foreach ($r in $p.Readings) { $r.source = 'hwinfo' }
        Write-SensorProfile -Profile $p -Path $file
        Set-ProfileGameReading -Path $file -Enabled $false | Should -BeTrue
    }
}

Describe 'Hostile names' {
    It 'keeps quotes, slashes and InfluxQL fragments as the data they are' {
        $evil = 'x'' OR "host" =~ /.*/; DROP SERIES FROM /.*/ -- \ $timeFilter'
        $row = New-Reading -Sensor "drive[$evil]" -Reading $evil -Tags @{ driveId = $evil } -SensorName $evil -ReadingName $evil -Key $evil
        $p = New-FromReading @($row)
        $out = Join-Path $TestDrive 'evil.json'
        Write-SensorProfile -Profile $p -Path $out
        $r = @((Read-SensorProfile -Path $out).Readings)[0]
        foreach ($v in $r.metricKey, $r.reading, $r.tags.driveId, $r.sourceSensorName, $r.sourceReadingName) { $v | Should -BeExactly $evil }
        $r.sensor | Should -BeExactly "drive[$evil]"
    }
    It 'refuses a line break or another control character in <Field>' -ForEach @(
        @{ Field = 'the key'; A = @{ Key = "a`nb" } }
        @{ Field = 'the sensor'; A = @{ Sensor = "a`r`nb" } }
        @{ Field = 'the reading'; A = @{ Reading = "a`tb" } }
        @{ Field = 'a tag value'; A = @{ Tags = @{ rail = "a`nb" } } }
        @{ Field = 'a C1 control'; A = @{ Sensor = "a$([char]0x85)b" } }
    ) {
        { New-FromReading @((New-Reading @A)) } | Should -Throw '*readings`[0`]*'
    }
    It 'cleans a control character out of a display name instead of refusing the PC' {
        $p = New-FromReading @((New-Reading -SensorName "Some$([char]0)$([char]0)CPU`n" -ReadingName "Core$([char]0x7F)1"))
        $r = @($p.Readings)[0]
        $r.sourceSensorName | Should -BeExactly 'Some CPU'
        $r.sourceReadingName | Should -BeExactly 'Core 1'
        $r.metricKey | Should -BeExactly 'cpu|cpu|cpu_package_temperature|celsius|cpuIndex=0'
        $p.Cpu.Name | Should -BeExactly 'Some CPU'
    }
    It 'names a sensor by its identity when nothing of its display name is left' {
        $r = @((New-FromReading @((New-Reading -SensorName "$([char]0)" -ReadingName "$([char]0)"))).Readings)[0]
        $r.sourceSensorName | Should -BeExactly 'cpu'
        $r.sourceReadingName | Should -BeExactly ''
    }
    It 'refuses a component, unit or tag key that could change a query (<Name>)' -ForEach @(
        @{ Name = 'component'; A = @{ Component = "cpu' OR '1' = '1" }; Message = '*component*unknown*' }
        @{ Name = 'component case'; A = @{ Component = 'CPU' }; Message = '*component*unknown*' }
        @{ Name = 'unit'; A = @{ Unit = 'celsius" FROM x' }; Message = '*unit*unknown*' }
        @{ Name = 'tag key'; A = @{ Tags = @{ 'a" = ''1'' OR "b' = '0' } }; Message = '*not a plain name*' }
        @{ Name = 'tag key with a final line break'; A = @{ Tags = @{ "rail`n" = '0' } }; Message = '*not a plain name*' }
        @{ Name = 'reserved tag'; A = @{ Tags = @{ host = 'other-pc' } }; Message = '*reserved*' }
        @{ Name = 'empty tag value'; A = @{ Tags = @{ rail = '' } }; Message = '*no text value*' }
        @{ Name = 'number as tag value'; A = @{ Tags = @{ rail = 5 } }; Message = '*no text value*' }
    ) {
        { New-FromReading @((New-Reading @A)) } | Should -Throw $Message
    }
    It 'puts no control character into its own messages' {
        $p = New-ValidProfile
        @($p.Readings)[0].sensor = "a$([char]27)[2J`nb"
        $problems = @(Test-SensorProfile -Profile $p)
        $problems.Count | Should -BeGreaterThan 0
        ($problems -join '') | Should -Not -Match '\p{Cc}'
    }
}

Describe 'Test-SensorProfile' {
    It 'accepts HWiNFO''s second reading under one name (tag hwinfoReading)' {
        $rows = @((New-Reading -Source hwinfo), (New-Reading -Source hwinfo -Tags @{ cpuIndex = '0'; hwinfoReading = '12345' }))
        @((New-FromReading $rows).Readings).Count | Should -Be 2
    }
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a missing SchemaVersion'; Change = { param($p) $p.PSObject.Properties.Remove('SchemaVersion') }; Message = 'SchemaVersion is missing' }
        @{ Name = 'a 1.x SchemaVersion'; Change = { param($p) $p.SchemaVersion = 1 }; Message = '1\.x hardware profile' }
        @{ Name = 'a newer SchemaVersion'; Change = { param($p) $p.SchemaVersion = 3 }; Message = 'newer than this' }
        @{ Name = 'a SchemaVersion that is not a number'; Change = { param($p) $p.SchemaVersion = '2' }; Message = 'must be the number 2' }
        @{ Name = 'a scan'; Change = { param($p) $p | Add-Member -NotePropertyName kind -NotePropertyValue 'scan' }; Message = 'sensor scan' }
        @{ Name = 'no computer name'; Change = { param($p) $p.ComputerName = ' ' }; Message = 'ComputerName' }
        @{ Name = 'a system drive that is not a drive'; Change = { param($p) $p.SystemDrive = 'C:\' }; Message = 'SystemDrive' }
        @{ Name = 'no logical processors'; Change = { param($p) $p.LogicalProcessors = 0 }; Message = 'LogicalProcessors' }
        @{ Name = 'another source'; Change = { param($p) $p.Source = 'LHM' }; Message = 'Source must be' }
        @{ Name = 'a reading of another source'; Change = { param($p) @($p.Readings)[0].source = 'hwinfo' }; Message = 'one source' }
        @{ Name = 'no readings'; Change = { param($p) $p.Readings = @() }; Message = 'Readings is missing or empty' }
        @{ Name = 'a reading without hasValue'; Change = { param($p) @($p.Readings)[0].hasValue = $null }; Message = 'hasValue' }
        @{ Name = 'a reading without tags'; Change = { param($p) @($p.Readings)[0].tags = $null }; Message = 'tags' }
        @{ Name = 'a per-process reading among the fixed ones'; Change = { param($p) @($p.Readings)[0].tags | Add-Member -NotePropertyName process -NotePropertyValue 'a.exe' }; Message = 'ProcessReadings' }
        @{ Name = 'a GPU reading without an index'; Change = { param($p) @($p.Readings | Where-Object component -eq 'gpu')[0].tags.gpuIndex = '0"' }; Message = 'gpuIndex' }
        @{ Name = 'no ProcessReadings list'; Change = { param($p) $p.PSObject.Properties.Remove('ProcessReadings') }; Message = 'ProcessReadings' }
        @{ Name = 'an unknown per-process unit'; Change = { param($p) $p.ProcessReadings = @([pscustomobject]@{ component = 'other'; sensor = 'other[presentmon]'; reading = 'r'; unit = 'x' }) }; Message = 'ProcessReadings\[0\].*unit' }
        @{ Name = 'a GPU list entry out of step with its index'; Change = { param($p) @($p.Gpus)[0].Sensor = 'gpu[9]' }; Message = 'Gpus\[0\]' }
        @{ Name = 'a primary GPU that is not in the list'; Change = { param($p) $p.Gpu.Sensor = 'gpu[7]' }; Message = 'Gpu\.Sensor' }
        @{ Name = 'an unknown CPU vendor'; Change = { param($p) $p.Cpu.Vendor = 'x' }; Message = 'Cpu\.Vendor' }
        @{ Name = 'a PresentMon exclusion that ends the query''s regex'; Change = { param($p) $p.PresentMon.Exclude = @('a)/ OR x =~ /(') }; Message = 'PresentMon\.Exclude' }
        @{ Name = 'a PresentMon exclusion that is no regex'; Change = { param($p) $p.PresentMon.Exclude = @('(') }; Message = 'PresentMon\.Exclude' }
    ) {
        Get-ChangedProfileProblem $Change | Should -Match $Message
    }
    It 'refuses something that is not a profile at all' {
        @(Test-SensorProfile -Profile 'text') | Should -Match 'not a profile'
        @(Test-SensorProfile -Profile $null) | Should -Match 'not a profile'
    }
}

Describe 'Write-SensorProfile and Read-SensorProfile' {
    It 'round-trips non-ASCII names without a BOM' {
        # Degree sign, e acute, O slash, C caron, two CJK characters and an emoji (a surrogate pair).
        $name = "Temp $([char]0x00B0)C $([char]0x00E9)$([char]0x00D8)$([char]0x010C) $([char]0x6E29)$([char]0x5EA6) $([char]::ConvertFromUtf32(0x1F321))"
        $p = New-FromReading @((New-Reading -SensorName $name -ReadingName $name -Tags @{ nicName = $name } -Key "cpu|$name"))
        @($p.Readings)[0].sourceSensorName | Should -BeExactly $name
        $out = Join-Path $TestDrive 'utf8.json'
        Write-SensorProfile -Profile $p -Path $out
        $bytes = [IO.File]::ReadAllBytes($out)
        $bytes[0] | Should -Be ([byte][char]'{')
        $r = @((Read-SensorProfile -Path $out).Readings)[0]
        $r.metricKey | Should -BeExactly "cpu|$name"
        $r.sourceSensorName | Should -BeExactly $name
        $r.sourceReadingName | Should -BeExactly $name
        $r.tags.nicName | Should -BeExactly $name
    }
    It 'keeps lists of one as lists' {
        $p = New-FromReading @((New-GpuReading 0 'NVIDIA GeForce RTX 5090' -Source hwinfo), (New-ProcessReading 'dwm.exe'))
        $out = Join-Path $TestDrive 'one.json'
        Write-SensorProfile -Profile $p -Path $out
        $text = [IO.File]::ReadAllText($out)
        foreach ($k in 'Gpus', 'Readings', 'ProcessReadings') { $text | Should -Match "`"$k`":\s*\[" }
        $back = Read-SensorProfile -Path $out
        foreach ($k in 'Gpus', 'Readings', 'ProcessReadings') {
            $back.$k -is [array] | Should -BeTrue -Because $k
            $back.$k.Count | Should -Be 1 -Because $k
        }
        @($back.Readings)[0].tags.gpuIndex | Should -BeExactly '0'
        # And once more: writing what was read gives the same file.
        $again = Join-Path $TestDrive 'one2.json'
        Write-SensorProfile -Profile $back -Path $again
        [IO.File]::ReadAllText($again) | Should -BeExactly $text
    }
    It 'writes the same file whatever order the readings are in, and reads them ordinally' {
        $rows = 'b', 'A', 'a', 'B' | ForEach-Object { New-Reading -Reading "r$_" -Key "k|$_" }
        $p = New-FromReading $rows
        $first = Join-Path $TestDrive 'o1.json'; Write-SensorProfile -Profile $p -Path $first
        [array]::Reverse($p.Readings)
        $second = Join-Path $TestDrive 'o2.json'; Write-SensorProfile -Profile $p -Path $second
        [IO.File]::ReadAllText($second) | Should -BeExactly ([IO.File]::ReadAllText($first))
        # A hand-edited file in another order reads in the same order.
        $doc = [IO.File]::ReadAllText($first) | ConvertFrom-Json
        [array]::Reverse($doc.Readings)
        $edited = Join-Path $TestDrive 'o3.json'
        [IO.File]::WriteAllText($edited, (ConvertTo-Json -InputObject $doc -Depth 10), $script:Utf8)
        $back = Read-SensorProfile -Path $edited
        @($back.Readings | ForEach-Object metricKey) | Should -BeExactly @('k|A', 'k|B', 'k|a', 'k|b')
        $back.GeneratedAt | Should -BeExactly '2026-12-27T12:34:56Z'
        $back.GeneratedAt | Should -BeOfType [string]
    }
    It 'takes paths relative to the PowerShell location' {
        $p = New-ValidProfile
        Push-Location $TestDrive
        try {
            Write-SensorProfile -Profile $p -Path '.\relative.json'
            (Read-SensorProfile -Path '.\relative.json').ComputerName | Should -Be 'TEST-A-PC'
            Get-ProfileSchemaVersion -Path '.\relative.json' | Should -Be 2
        } finally { Pop-Location }
        Test-Path -LiteralPath (Join-Path $TestDrive 'relative.json') | Should -BeTrue
    }
    It 'writes no invalid profile' {
        $p = New-ValidProfile
        $p.ComputerName = ''
        $out = Join-Path $TestDrive 'invalid.json'
        { Write-SensorProfile -Profile $p -Path $out } | Should -Throw '*ComputerName*'
        Test-Path -LiteralPath $out | Should -BeFalse
    }
    It 'throws readable errors' {
        { Read-SensorProfile -Path (Join-Path $TestDrive 'none.json') } | Should -Throw 'Sensor profile not found*'
        $bad = Join-Path $TestDrive 'bad-profile.json'
        [IO.File]::WriteAllText($bad, '{')
        { Read-SensorProfile -Path $bad } | Should -Throw '*is not valid JSON*'
        [IO.File]::WriteAllText($bad, '{"SchemaVersion":2}')
        { Read-SensorProfile -Path $bad } | Should -Throw '*is invalid*ComputerName*'
    }
}

Describe 'Telling 1.x and 2.0 profiles apart' {
    BeforeAll {
        $script:V2 = Join-Path $TestDrive 'v2.json'
        Write-SensorProfile -Profile (New-ValidProfile) -Path $script:V2
    }
    It 'gives the schema version of <File>' -ForEach @(
        @{ File = 'v0-rtx3080-amd.json'; Version = 0 }
        @{ File = 'v1-rtx5090-amd.json'; Version = 1 }
    ) {
        Get-ProfileSchemaVersion -Path (Join-Path $Repo "tests\fixtures\profiles\$File") | Should -Be $Version
    }
    It 'gives 2 for a 2.0 profile, without validating it' {
        Get-ProfileSchemaVersion -Path $script:V2 | Should -Be 2
        $half = Join-Path $TestDrive 'half.json'
        [IO.File]::WriteAllText($half, '{"SchemaVersion":2}')
        Get-ProfileSchemaVersion -Path $half | Should -Be 2
    }
    It 'refuses what is not a hardware profile' {
        { Get-ProfileSchemaVersion -Path (Join-Path $TestDrive 'none.json') } | Should -Throw 'Hardware profile not found*'
        { Get-ProfileSchemaVersion -Path (Write-Scan @((New-Reading))) } | Should -Throw '*sensor scan*'
        $bad = Join-Path $TestDrive 'v.json'
        [IO.File]::WriteAllText($bad, '{"SchemaVersion":"two"}')
        { Get-ProfileSchemaVersion -Path $bad } | Should -Throw '*not a whole number*'
        [IO.File]::WriteAllText($bad, 'nothing')
        { Get-ProfileSchemaVersion -Path $bad } | Should -Throw '*is not valid JSON*'
    }
    It 'the 2.0 reader refuses a 1.x profile (<File>)' -ForEach @(@{ File = 'v0-rtx3080-amd.json' }, @{ File = 'v1-rtx5090-amd.json' }) {
        { Read-SensorProfile -Path (Join-Path $Repo "tests\fixtures\profiles\$File") } | Should -Throw '*1.x hardware profile*'
    }
    It 'the 1.x reader refuses a 2.0 profile, saying what it is and nothing else' {
        { Read-HardwareProfile -Path $script:V2 } | Should -Throw '*2.0 sensor profile*'
        $doc = [IO.File]::ReadAllText($script:V2) | ConvertFrom-Json
        @(Test-HardwareProfile -Profile $doc).Count | Should -Be 1
    }
}

Describe 'Get-SensorProfileHostFact' {
    It 'takes the values it is given' {
        $h = Get-SensorProfileHostFact -ComputerName 'TEST-B-PC' -SystemDrive 'D:' -LogicalProcessors 192 -NvidiaSmiAvailable $false
        $h.ComputerName | Should -Be 'TEST-B-PC'
        $h.SystemDrive | Should -Be 'D:'
        $h.LogicalProcessors | Should -Be 192
        $h.NvidiaSmiAvailable | Should -BeFalse
    }
    It 'reads the rest from this PC, and finds no nvidia-smi where there is none' {
        $h = Get-SensorProfileHostFact -NvidiaSmiPath (Join-Path $TestDrive 'nvidia-smi.exe')
        $h.ComputerName | Should -Be $env:COMPUTERNAME
        $h.SystemDrive | Should -Be $env:SystemDrive
        $h.LogicalProcessors | Should -BeGreaterThan 0
        $h.NvidiaSmiAvailable | Should -BeFalse
    }
    It 'counts nvidia-smi as there only when it answers' {
        $ok = Join-Path $TestDrive 'smi-ok.cmd'
        [IO.File]::WriteAllText($ok, "@echo 0, Test GPU`r`n")
        (Get-SensorProfileHostFact -NvidiaSmiPath $ok).NvidiaSmiAvailable | Should -BeTrue
        $broken = Join-Path $TestDrive 'smi-broken.cmd'
        [IO.File]::WriteAllText($broken, "@echo NVIDIA-SMI has failed`r`n@exit /b 9`r`n")
        (Get-SensorProfileHostFact -NvidiaSmiPath $broken 3>$null).NvidiaSmiAvailable | Should -BeFalse
    }
}

Describe 'The published example (examples/sensor-profile-lhm.json)' {
    BeforeAll {
        $script:Example = Join-Path $Repo 'examples\sensor-profile-lhm.json'
        $facts = Get-SensorProfileHostFact -ComputerName 'MY-GAMING-PC' -SystemDrive 'C:' -LogicalProcessors 16 -NvidiaSmiAvailable $true
        $script:Made = New-SensorProfile -ScanPath (Join-Path $Repo 'tests\fixtures\scans\lhm-reference-scan.json') -HostFacts $facts
        if ($env:WTF_UPDATE_SENSOR_PROFILE -eq '1') { Write-SensorProfile -Profile $script:Made -Path $script:Example }
        # Compared as data, both sides written by this shell: 5.1 and 7 indent and escape JSON differently.
        function Get-Canonical($doc) { ConvertTo-Json -InputObject $doc -Depth 10 -Compress }
        $script:Read = Read-SensorProfile -Path $script:Example
    }
    It 'is what the module makes from the reference LHM scan' {
        # A change here is a change of the profile: set WTF_UPDATE_SENSOR_PROFILE=1, run this test and review the diff.
        $made = Join-Path $TestDrive 'made.json'
        Write-SensorProfile -Profile $script:Made -Path $made
        (Get-Canonical ([IO.File]::ReadAllText($script:Example) | ConvertFrom-Json)) | Should -BeExactly (Get-Canonical ([IO.File]::ReadAllText($made) | ConvertFrom-Json))
    }
    It 'describes the reference machine' {
        $script:Read.ComputerName | Should -Be 'MY-GAMING-PC'
        $script:Read.Source | Should -Be 'lhm'
        $script:Read.Cpu.Vendor | Should -Be 'AMD'
        $script:Read.Cpu.ShortName | Should -Be 'Ryzen 7 9850X3D'
        @($script:Read.Gpus | ForEach-Object Vendor) | Should -Be @('NVIDIA', 'AMD')
        @($script:Read.Gpus | ForEach-Object Integrated) | Should -Be @($false, $true)
        $script:Read.Gpu.ShortName | Should -Be 'RTX 5090'
        @($script:Read.Readings).Count | Should -BeGreaterThan 250
        $script:Read.PresentMon.Enabled | Should -BeTrue       # the collector gets a game's readings itself; none ran
        $script:Read.PresentMon.State | Should -Be 'inactive'
        @($script:Read.ProcessReadings).Count | Should -Be 23
    }
}
