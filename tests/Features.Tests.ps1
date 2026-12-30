# Unit tests for change tracking, benchmarks and incident reports (no admin, no network).
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'src\scripts\Influx.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\ConfigSnapshot.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Benchmark.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\HardwareProfile.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Incident.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    Import-Module (Join-Path $script:Repo 'src\scripts\Wtf.Common.psm1') -Force      # ConvertTo-TomlString etc. used directly
    $script:Telegraf = Get-TestTelegraf
}

Describe 'Line protocol' {
    It 'escapes measurement, tags and string fields' {
        $l = ConvertTo-LineProtocol -Measurement 'my m,x' -Tags ([ordered]@{ b = 'v 1'; a = 'k=v,w' }) -Fields @{ t = 'say "hi" \ ok' }
        $l | Should -BeExactly 'my\ m\,x,a=k\=v\,w,b=v\ 1 t="say \"hi\" \\ ok"'
    }
    It 'types fields: int suffix, float invariant, bool' {
        $l = ConvertTo-LineProtocol -Measurement m -Fields ([ordered]@{ i = 5; d = 1.5; b = $true; l = [long]7 })
        $l | Should -BeExactly 'm b=true,d=1.5,i=5i,l=7i'
    }
    It 'drops empty tags, null and NaN fields' {
        ConvertTo-LineProtocol -Measurement m -Tags @{ e = ''; k = 'v' } -Fields @{ a = 1.0; n = $null; x = [double]::NaN } | Should -BeExactly 'm,k=v a=1'
    }
    It 'refuses a name that line protocol cannot carry, and says why: <What>' -TestCases @(
        # Before, a line break in a name made a second point (InfluxDB 1 stored it), and one in a tag was stored as a space.
        @{ What = 'measurement, line break'; Do = { ConvertTo-LineProtocol -Measurement "m`nx" -Fields @{ a = 1 } }; Why = '*the measurement name: it has a line break*' }
        @{ What = 'measurement, backslash at the end'; Do = { ConvertTo-LineProtocol -Measurement 'm\' -Tags @{ k = 'v' } -Fields @{ a = 1 } }; Why = '*the measurement name: it ends in a backslash*' }
        @{ What = 'measurement, a comment'; Do = { ConvertTo-LineProtocol -Measurement '#m' -Fields @{ a = 1 } }; Why = '*starts with #*' }
        @{ What = 'tag, line break'; Do = { ConvertTo-LineProtocol -Measurement m -Tags @{ k = "a`nb" } -Fields @{ a = 1 } }; Why = '*the tag k: it has a line break*' }
        @{ What = 'tag key, line break'; Do = { ConvertTo-LineProtocol -Measurement m -Tags @{ "k`r`nx" = 'v' } -Fields @{ a = 1 } }; Why = '*a tag key: it has a line break*' }
        @{ What = 'tag key, empty'; Do = { ConvertTo-LineProtocol -Measurement m -Tags @{ '' = 'v' } -Fields @{ a = 1 } }; Why = '*a tag key: it is empty*' }
        @{ What = 'field key, line break'; Do = { ConvertTo-LineProtocol -Measurement m -Fields @{ "a`nb" = 1 } }; Why = '*a field key: it has a line break*' }
        @{ What = 'field key, backslash at the end'; Do = { ConvertTo-LineProtocol -Measurement m -Fields @{ 'a\' = 1 } }; Why = '*a field key: it ends in a backslash*' }
        @{ What = 'tag, half a character'; Do = { ConvertTo-LineProtocol -Measurement m -Tags @{ k = "a$([char]0xD83D)" } -Fields @{ a = 1 } }; Why = '*the tag k: it is not valid Unicode*' }
        @{ What = 'integer beyond 64 bits'; Do = { ConvertTo-LineProtocol -Measurement m -Fields @{ a = [uint64]::MaxValue } }; Why = '*the field a: 18446744073709551615 is beyond*' }
    ) {
        param($Do, $Why)
        $Do | Should -Throw -ExpectedMessage $Why
    }
    It 'a benchmark is not started under a name that cannot be stored' -TestCases @(@{ N = "a`nb" }, @{ N = 'Drive C:\' }) {
        param($N)
        { & (Join-Path $script:Repo 'src\scripts\Start-Benchmark.ps1') -Name $N -NoInflux -NoCapture } | Should -Throw -ExpectedMessage "The benchmark's name cannot be used:*"
    }
    It 'keeps every text field as it is, on one point: <V>' -TestCases @(
        @{ V = "line 1`nline 2" }, @{ V = "line 1`r`nline 2`r`n" }, @{ V = "x`nm,k=v f=1i 1" }, @{ V = "a`tb" }, @{ V = 'C:\' }, @{ V = '\"' }, @{ V = '' }, @{ V = "$([char]0x6E38) $([char]0xD83D)$([char]0xDE00)" }
    ) {
        param($V)
        $l = ConvertTo-LineProtocol -Measurement m -Fields @{ t = $V }
        $l | Should -BeExactly ('m t="' + $V.Replace('\', '\\').Replace('"', '\"') + '"')
        if (-not $script:Telegraf) { return }
        $dir = New-TestDirectory
        $lp = Join-Path $dir 'in.lp'; [IO.File]::WriteAllText($lp, "$l`n")
        $m = @(Invoke-TelegrafOnce -Telegraf $script:Telegraf -ConfigBody "[agent]`n  omit_hostname = true`n[[inputs.file]]`n  files = [$(ConvertTo-TomlString $lp)]`n  data_format = ""influx""`n")
        $m.Count | Should -Be 1
        $m[0].name | Should -BeExactly 'm'
        $m[0].fields.t | Should -BeExactly $V
    }
    It 'writes every kind of integer as one' {
        # Before, those the scripts rarely have (unsigned, bigint) were stored as text.
        ConvertTo-LineProtocol -Measurement m -Fields ([ordered]@{ a = [uint32]4000000000; b = [uint64]5; c = [bigint]6; d = [sbyte]-3; e = [uint16]9; f = [long]::MaxValue; g = [long]::MinValue }) |
            Should -BeExactly 'm a=4000000000i,b=5i,c=6i,d=-3i,e=9i,f=9223372036854775807i,g=-9223372036854775808i'
    }
    It 'writes the shared cases as the collector does (<Culture>)' -TestCases @(@{ Culture = 'en-US' }, @{ Culture = 'de-DE' }, @{ Culture = 'sv-SE' }) {
        # sv-SE: .NET has a minus sign of its own there. The same table is run through Wtf.Core.LineProtocol (LineProtocolTests.cs).
        param($Culture)
        $cases = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'fixtures\line-protocol-cases.json')) | ConvertFrom-Json
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $before = [Threading.Thread]::CurrentThread.CurrentCulture
        $written = New-Object System.Collections.Generic.List[string]; $values = New-Object System.Collections.Generic.List[string]
        [Threading.Thread]::CurrentThread.CurrentCulture = $Culture
        try {
            foreach ($c in $cases.names) {
                if ($c.PSObject.Properties['refused']) {
                    { ConvertTo-LineProtocol -Measurement m -Tags @{ k = $c.name } -Fields @{ a = 1.5 } } | Should -Throw -ExpectedMessage "*$($c.refused)*"
                    { ConvertTo-LineProtocol -Measurement m -Tags @{ $c.name = 'v' } -Fields @{ a = 1.5 } } | Should -Throw -ExpectedMessage "*$($c.refused)*"
                    { ConvertTo-LineProtocol -Measurement m -Fields @{ $c.name = 1.5 } } | Should -Throw -ExpectedMessage "*$($c.refused)*"
                } else {
                    $l = ConvertTo-LineProtocol -Measurement m -Tags @{ k = $c.name } -Fields @{ a = 1.5 }
                    $l | Should -BeExactly "m,k=$($c.written) a=1.5"
                    $written.Add($l); $values.Add($c.name)
                    ConvertTo-LineProtocol -Measurement m -Tags @{ $c.name = 'v' } -Fields @{ a = 1.5 } | Should -BeExactly "m,$($c.written)=v a=1.5"
                    ConvertTo-LineProtocol -Measurement m -Fields @{ $c.name = 1.5 } | Should -BeExactly "m $($c.written)=1.5"
                }
            }
            foreach ($c in $cases.numbers) {
                $n = [double]::Parse($c.value.Replace('1.7976931348623157E+308', '1.7976931348623157E308'), $inv)
                if ($null -eq $c.written) { { ConvertTo-LineProtocol -Measurement m -Fields @{ a = $n } } | Should -Throw -ExpectedMessage '*needs at least one field*' }
                else { ConvertTo-LineProtocol -Measurement m -Fields @{ a = $n } | Should -BeExactly "m a=$($c.written)" }
            }
            foreach ($c in $cases.times) {
                $t = [DateTimeOffset]::new([long]$c.ticks + 621355968000000000, [TimeSpan]::Zero)
                if ($null -eq $c.written) { { ConvertTo-LineProtocol -Measurement m -Fields @{ a = 1.5 } -Timestamp $t } | Should -Throw -ExpectedMessage '*cannot carry the time*' }
                else {
                    ConvertTo-LineProtocol -Measurement m -Fields @{ a = 1.5 } -Timestamp $t | Should -BeExactly "m a=1.5 $($c.written)"
                    ConvertTo-LineProtocol -Measurement m -Fields @{ a = 1.5 } -Timestamp $t.UtcDateTime | Should -BeExactly "m a=1.5 $($c.written)"
                }
            }
        } finally { [Threading.Thread]::CurrentThread.CurrentCulture = $before }
        if (-not $script:Telegraf -or $Culture -ne 'de-DE') { return }
        $dir = New-TestDirectory
        $lp = Join-Path $dir 'in.lp'; [IO.File]::WriteAllText($lp, (($written -join "`n") + "`n"))
        $m = @(Invoke-TelegrafOnce -Telegraf $script:Telegraf -ConfigBody "[agent]`n  omit_hostname = true`n[[inputs.file]]`n  files = [$(ConvertTo-TomlString $lp)]`n  data_format = ""influx""`n")
        ($m | ForEach-Object { $_.tags.k }) -join '|' | Should -BeExactly ($values -join '|')
    }
    It 'throws without fields' {
        { ConvertTo-LineProtocol -Measurement m -Fields @{ n = $null } } | Should -Throw
    }
    It 'writes nanosecond UTC timestamps' {
        $t = [datetime]::new(2026, 1, 2, 3, 4, 5, [DateTimeKind]::Utc)
        (ConvertTo-LineProtocol -Measurement m -Fields @{ a = 1 } -Timestamp $t).Split(' ')[-1] | Should -BeExactly '1767323045000000000'
    }
    It 'is accepted by Telegraf''s parser' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        $l = ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ category = 'driver'; kind = 'detected' }) -Fields ([ordered]@{ title = 'GPU "driver" changed'; text = '591.44 -> 596.02 C:\x' })
        $dir = New-TestDirectory
        $lp = Join-Path $dir 'in.lp'; [IO.File]::WriteAllText($lp, "$l`n")
        $body = "[agent]`n  omit_hostname = true`n[[inputs.file]]`n  files = [$(ConvertTo-TomlString $lp)]`n  data_format = ""influx""`n"
        $m = @(Invoke-TelegrafOnce -Telegraf $script:Telegraf -ConfigBody $body)
        $m[0].fields.title | Should -BeExactly 'GPU "driver" changed'
        $m[0].fields.text | Should -BeExactly '591.44 -> 596.02 C:\x'
        $m[0].tags.category | Should -BeExactly 'driver'
    }
}

Describe 'InfluxQL string quoting' {
    It 'quotes and escapes <V>' -TestCases @(@{ V = "it's"; E = "'it\'s'" }, @{ V = 'a\b'; E = "'a\\b'" }, @{ V = 'plain'; E = "'plain'" }) {
        param($V, $E)
        ConvertTo-InfluxQLString $V | Should -BeExactly $E
    }
}

Describe 'InfluxQL result columns' {
    It 'reads SHOW DATABASES on a fresh server with no databases (regression: -Local failed with "Cannot index into a null array")' {
        # What InfluxDB 1.x answers when there are no databases (internal monitoring off): results[0] has no series.
        $fresh = ('{"results":[{"statement_id":0}]}' | ConvertFrom-Json).results[0]
        @(Get-InfluxQLColumn $fresh).Count | Should -Be 0
        @(Get-InfluxQLColumn $null).Count | Should -Be 0
    }
    It 'returns the first column of every row' {
        $r = ('{"results":[{"statement_id":0,"series":[{"name":"databases","columns":["name"],"values":[["_internal"],["pcmetrics"]]}]}]}' | ConvertFrom-Json).results[0]
        @(Get-InfluxQLColumn $r) | Should -Be @('_internal', 'pcmetrics')
    }
    It 'the local stack uses it for SHOW DATABASES' {
        Get-Content (Join-Path $Repo 'src\scripts\Install-LocalStack.ps1') -Raw | Should -Not -Match '\)\.series\[0\]'
    }
}

Describe 'Config watcher state across runs (as run by the service every 10 minutes)' {
    It 'replaces its state file on the second run (regression: File.Replace with a $null backup path)' {
        $st = Join-Path (New-TestDirectory) 'config-state.json'
        $w = Join-Path $Repo 'src\scripts\Watch-ConfigChanges.ps1'
        @(& $w -LineProtocol -StatePath $st) | Should -BeNullOrEmpty          # first run: baseline only
        $first = (Get-Item $st).LastWriteTimeUtc
        Start-Sleep -Milliseconds 50
        { & $w -LineProtocol -StatePath $st | Out-Null } | Should -Not -Throw
        (Get-Item $st).LastWriteTimeUtc | Should -BeGreaterThan $first
        Test-Path "$st.tmp" | Should -BeFalse
    }
}

Describe 'Updates and programs in the configuration changes' {
    BeforeAll {
        function New-Entry([string]$Name, [string]$Version, [hashtable]$More = @{}) { $h = @{ DisplayName = $Name; DisplayVersion = $Version } + $More; [pscustomobject]$h }
        $script:Watch = Join-Path $Repo 'src\scripts\Watch-ConfigChanges.ps1'
    }
    It 'lists programs as Windows'' installed apps does, with the version taken out of the name' {
        $l = ConvertTo-ProgramList @((New-Entry 'Mozilla Firefox (x64 en-US)' '162.0.2'), (New-Entry 'Python 3.13.17 (64-bit)' '3.13.17150.0'),
            (New-Entry 'Desktop Runtime - 10.0.16 (x64)' '80.64.63230'), (New-Entry 'Desktop Runtime - 10.0.15 (x64)' '80.60.61788'), (New-Entry 'Sea of Thieves' ''),
            (New-Entry 'Hidden part' '1.0' @{ SystemComponent = 1 }), (New-Entry 'A patch' '1.0' @{ ParentKeyName = 'x' }), (New-Entry '' '1.0'), (New-Entry 'HWiNFO 64' '8.70'), (New-Entry 'NVIDIA Graphics Driver 621.47' '621.47'), $null)
        @($l.Keys) | Should -Be @('Desktop Runtime (x64)', 'Mozilla Firefox (x64 en-US)', 'Python (64-bit)', 'Sea of Thieves')
        $l['Desktop Runtime (x64)'] | Should -Be '10.0.15, 10.0.16'; $l['Python (64-bit)'] | Should -Be '3.13.17'; $l['Mozilla Firefox (x64 en-US)'] | Should -Be '162.0.2'
    }
    It 'reports installed, updated and removed programs, also against a state read from JSON' {
        $old = [ordered]@{ machine = [ordered]@{ Firefox = '161.0'; Git = '2.5'; VLC = '3.0' } } | ConvertTo-Json | ConvertFrom-Json
        $d = @(Compare-ProgramSnapshot -Old $old -New ([ordered]@{ machine = [ordered]@{ Firefox = '162.0'; Git = '2.5'; Game = '' } }))
        @($d | ForEach-Object { "$($_.Title)|$($_.Text)" }) | Should -Be @('Firefox updated|161.0 -> 162.0', 'Game installed|Now: no version given', 'VLC removed|Was: 3.0')
    }
    It 'a user''s list seen for the first time is a baseline; many changes at once are one marker' {
        @(Compare-ProgramSnapshot -Old @{ machine = @{ A = '1' } } -New @{ machine = @{ A = '1' }; 'user-1' = @{ B = '1'; C = '1' } }) | Should -HaveCount 0
        @(Compare-ProgramSnapshot -Old $null -New @{ machine = @{ A = '1' } }) | Should -HaveCount 0
        $new = [ordered]@{}; 1..11 | ForEach-Object { $new["P$_"] = '1' }
        $d = @(Compare-ProgramSnapshot -Old @{ machine = @{} } -New @{ machine = $new })
        $d | Should -HaveCount 1; $d[0].Title | Should -Be '11 programs changed'; $d[0].Text | Should -Match 'P1 installed.*P11 installed'
    }
    It 'names an update by what it is: <title>' -ForEach @(
        @{ title = '2026-12 Cumulative Update for Windows 11 (KB5143899)'; category = 'windows'; is = 'Windows update installed' }
        @{ title = 'Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.469.15.0) - Current Channel (Broad)'; category = 'defender'; is = 'Microsoft Defender definitions updated' }
        @{ title = '9N0DX20HK701-Microsoft.WindowsTerminal'; category = 'software'; is = 'Microsoft Store app updated: Microsoft.WindowsTerminal' }
    ) { $c = ConvertTo-WindowsUpdateChange -Title $title; $c.Category | Should -Be $category; $c.Title | Should -Be $is; $c.Text | Should -Be $title }
    It 'reads only updates after the last check, oldest first; no events is not an error' {
        InModuleScope ConfigSnapshot {
            $script:T0 = [DateTime]::SpecifyKind('2026-12-28T10:00:00', 'Utc')
            $script:Ev = { param($min, $t) [pscustomobject]@{ TimeCreated = $script:T0.AddMinutes($min).ToLocalTime(); Properties = @([pscustomobject]@{ Value = $t }) } }
            Mock Get-WinEvent { (& $script:Ev 9 'second'), (& $script:Ev 5 'first'), (& $script:Ev 0 'at the last check') }
            $u = @(Get-WindowsUpdateChange -After $script:T0)
            @($u | ForEach-Object Text) | Should -Be @('first', 'second'); $u[0].Time | Should -Be $script:T0.AddMinutes(5)
            Mock Get-WinEvent { throw 'No events were found that match the specified selection criteria.' }
            @(Get-WindowsUpdateChange -After $script:T0) | Should -HaveCount 0
        }
    }
    It 'the watcher reports a changed program once, and HWiNFO being closed not at all' {
        $st = Join-Path (New-TestDirectory) 'config-state.json'
        @(& $Watch -LineProtocol -StatePath $st) | Should -BeNullOrEmpty
        $s = Get-Content -LiteralPath $st -Raw -Encoding UTF8 | ConvertFrom-Json
        $name = @($s.programs.machine.PSObject.Properties | Where-Object Value)[0].Name
        $s.programs.machine.$name = '0.0.0-old'
        $s.snapshot | Add-Member -Force -NotePropertyName 'tools.hwinfo' -NotePropertyValue ([pscustomobject]@{ Category = 'software'; Label = 'HWiNFO version'; Value = $(if (Get-Process HWiNFO64 -ErrorAction SilentlyContinue) { $s.snapshot.'tools.hwinfo'.Value } else { '8.70' }) })
        $s.programs | Add-Member -NotePropertyName 'user-signedout' -NotePropertyValue ([pscustomobject]@{ App = '1.0' })
        [IO.File]::WriteAllText($st, ($s | ConvertTo-Json -Depth 5))
        $s.programs.machine | Add-Member -NotePropertyName "Zero Company$([char]0x2122)" -NotePropertyValue '1.0'
        [IO.File]::WriteAllText($st, ($s | ConvertTo-Json -Depth 5))
        $raw = Join-Path (Split-Path -Parent $st) 'out.txt'      # the bytes Telegraf gets
        Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Watch`"", '-LineProtocol', '-StatePath', "`"$st`"") -RedirectStandardOutput $raw -WindowStyle Hidden -Wait
        $lines = @([IO.File]::ReadAllLines($raw, (New-Object Text.UTF8Encoding $false)))
        $lines | Should -HaveCount 2
        $lines[1] | Should -Be "wtf_annotation,category=software,kind=detected text=`"Was: 1.0`",title=`"Zero Company$([char]0x2122) removed`""
        $out = $lines[0]
        $out | Should -Match '^wtf_annotation,category=software,kind=detected text="0\.0\.0-old -> .+",title=".+ updated"$'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Watch -LineProtocol -StatePath $st | Should -BeNullOrEmpty
        $after = Get-Content -LiteralPath $st -Raw -Encoding UTF8 | ConvertFrom-Json
        $after.snapshot.'tools.hwinfo'.Value | Should -Not -BeNullOrEmpty; $after.programs.'user-signedout'.App | Should -Be '1.0'
    }
    It 'Defender''s definitions stay out of the markers and the incident report, and in the table' {
        $q = @([regex]::Matches((Get-Content (Join-Path $Repo 'src\scripts\SharedPanels.psm1') -Raw), 'FROM ""wtf_annotation"" WHERE \$TimeFilter([^\r\n]*)') | ForEach-Object { $_.Groups[1].Value })
        @($q -match "!= 'defender'") | Should -HaveCount 1; $q | Should -HaveCount 2
        Get-Content (Join-Path $Repo 'src\scripts\Get-IncidentReport.ps1') -Raw | Should -Match "wtf_annotation.*!= 'defender'"
    }
}

Describe 'Configuration snapshots' {
    BeforeAll {
        $script:Old = [ordered]@{
            'gpu.0.driver' = [ordered]@{ Category = 'driver'; Label = 'GPU 0 driver'; Value = '591.44' }
            'bios.version' = [ordered]@{ Category = 'bios'; Label = 'BIOS version'; Value = '1.0' }
            'tools.hwinfo' = [ordered]@{ Category = 'tools'; Label = 'HWiNFO'; Value = '8.30' }
        }
        $script:New = [ordered]@{
            'gpu.0.driver' = [ordered]@{ Category = 'driver'; Label = 'GPU 0 driver'; Value = '596.02' }
            'bios.version' = [ordered]@{ Category = 'bios'; Label = 'BIOS version'; Value = '1.0' }
            'windows.hags' = [ordered]@{ Category = 'windows'; Label = 'HAGS'; Value = 'on' }
        }
    }
    It 'reports changed, added and removed items' {
        $d = @(Compare-ConfigSnapshot -Old $script:Old -New $script:New)
        $d.Count | Should -Be 3
        ($d | Where-Object Key -EQ 'gpu.0.driver').Kind | Should -Be 'changed'
        ($d | Where-Object Key -EQ 'gpu.0.driver').Old | Should -Be '591.44'
        ($d | Where-Object Key -EQ 'windows.hags').Kind | Should -Be 'added'
        ($d | Where-Object Key -EQ 'tools.hwinfo').Kind | Should -Be 'removed'
    }
    It 'works on snapshots read back from JSON' {
        $o = $script:Old | ConvertTo-Json | ConvertFrom-Json; $n = $script:New | ConvertTo-Json | ConvertFrom-Json
        @(Compare-ConfigSnapshot -Old $o -New $n).Count | Should -Be 3
    }
    It 'reports nothing for identical snapshots and treats a missing old snapshot as all added' {
        @(Compare-ConfigSnapshot -Old $script:Old -New $script:Old).Count | Should -Be 0
        @(Compare-ConfigSnapshot -Old $null -New $script:New | Where-Object Kind -EQ 'added').Count | Should -Be 3
    }
    It 'takes a live snapshot without serials or user names' {
        $s = Get-ConfigSnapshot -NvidiaSmi 'no-such-nvidia-smi.exe'
        $s.Count | Should -BeGreaterThan 0
        $json = $s | ConvertTo-Json -Depth 4
        if ($env:USERNAME) { $json | Should -Not -Match ([regex]::Escape($env:USERNAME)) }
        $json | Should -Not -Match ([regex]::Escape($env:COMPUTERNAME))
    }
}

Describe 'Frame-time statistics' {
    It 'computes exact values for a constant 10 ms series' {
        $s = Get-FrameTimeStats -FrameTimesMs (@(10.0) * 1000)
        $s.fps_avg | Should -Be 100
        $s.fps_1pct_low | Should -Be 100
        $s.stutters | Should -Be 0
        $s.frames | Should -Be 1000
    }
    It 'reflects a 1% tail in the 1% low and stutters' {
        $ft = [double[]](@(10.0) * 980 + @(50.0) * 20)
        $s = Get-FrameTimeStats -FrameTimesMs $ft
        $s.stutters | Should -Be 20
        $s.fps_1pct_low | Should -Be 20
        $s.fps_avg | Should -BeLessThan 100
        $s.frametime_max_ms | Should -Be 50
    }
    It 'returns nothing for fewer than 2 valid frames' {
        Get-FrameTimeStats -FrameTimesMs @(0.0, -1, 10) | Should -BeNullOrEmpty
    }
    It 'excludes frames over the limit visibly (counted, longest kept) and keeps all with -MaxFrameTimeMs 0' {
        $ft = [double[]](@(10.0) * 100 + @(15000.0) + @(0.0))
        $s = Get-FrameTimeStats -FrameTimesMs $ft
        $s.frames | Should -Be 100
        $s.frames_excluded | Should -Be 1
        $s.excluded_max_ms | Should -Be 15000
        $s.frames_invalid | Should -Be 1
        $s.capture_duration_s | Should -Be 1
        $s.Contains('duration_s') | Should -BeFalse          # never an ambiguous "duration"
        $all = Get-FrameTimeStats -FrameTimesMs $ft -MaxFrameTimeMs 0
        $all.frames | Should -Be 101
        $all.frametime_max_ms | Should -Be 15000
    }
}

Describe 'Benchmark telemetry coverage (interval-aware)' {
    BeforeAll {
        $script:t0 = [datetime]::new(2026, 12, 8, 12, 0, 0, [DateTimeKind]::Utc)
        function New-Times([double]$Step, [int]$Seconds, [double[]]$Skip = @()) {
            @(for ($x = 0.2; $x -lt $Seconds; $x += $Step) { if (-not @($Skip | Where-Object { $x -ge $_ -and $x -lt $_ + 30 }).Count) { $t0.AddSeconds($x) } })
        }
    }
    It 'is 100% for a full session polled every <S> s' -ForEach @(@{ S = 1 }, @{ S = 2 }, @{ S = 10 }) {
        $c = Get-TelemetryCoverage -SampleTimes (New-Times $S 600) -Start $t0 -End $t0.AddSeconds(600) -IntervalSec $S
        $c.coverage_pct | Should -Be 100
        $c.largest_gap_s | Should -BeLessOrEqual ($S + 0.5)
    }
    It 'shows a 30 s hole in the middle (collector restart) as missing intervals and as the largest gap' {
        $c = Get-TelemetryCoverage -SampleTimes (New-Times 1 300 -Skip 100) -Start $t0 -End $t0.AddSeconds(300) -IntervalSec 1
        $c.coverage_pct | Should -Be 90
        $c.largest_gap_s | Should -BeGreaterOrEqual 30
    }
    It 'is not fooled by duplicates: extra samples elsewhere cannot fill a gap' {
        $times = @(New-Times 1 300 -Skip 100) + @(New-Times 1 99) + @(New-Times 1 99)      # the first 99 s three times
        (Get-TelemetryCoverage -SampleTimes $times -Start $t0 -End $t0.AddSeconds(300) -IntervalSec 1).coverage_pct | Should -Be 90
    }
    It 'treats a 10 s poller as fully covered, where counting against 1 s would claim 10%' {
        (Get-TelemetryCoverage -SampleTimes (New-Times 10 600) -Start $t0 -End $t0.AddSeconds(600) -IntervalSec 10).coverage_pct | Should -Be 100
        (Get-TelemetryCoverage -SampleTimes (New-Times 10 600) -Start $t0 -End $t0.AddSeconds(600) -IntervalSec 1).coverage_pct | Should -Be 10
    }
    It 'returns nothing for a window shorter than one interval, and 0% for no samples' {
        Get-TelemetryCoverage -SampleTimes @() -Start $t0 -End $t0.AddSeconds(5) -IntervalSec 10 | Should -BeNullOrEmpty
        (Get-TelemetryCoverage -SampleTimes @() -Start $t0 -End $t0.AddSeconds(60) -IntervalSec 1).coverage_pct | Should -Be 0
    }
    It 'reads the installer interval format' { ConvertTo-IntervalSeconds '500ms' | Should -Be 0.5; ConvertTo-IntervalSeconds '2s' | Should -Be 2; ConvertTo-IntervalSeconds '1m' | Should -Be 60 }
}

Describe 'Benchmark telemetry when the PC lacks readings' {
    It 'leaves out every value InfluxDB has nothing for, instead of failing (strict mode, empty results)' {
        # An InfluxQL query that matches nothing returns { statement_id } without "series".
        Mock -ModuleName Benchmark Invoke-WtfQuery { [pscustomobject]@{ statement_id = 0 } }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start (Get-Date).AddMinutes(-2) -End (Get-Date) -IntervalSec 1
        $t.Contains('gpu_temp_max_c') | Should -BeFalse
        $t.Contains('sampled_fps_avg') | Should -BeFalse
        $t.Contains('telemetry_failed') | Should -BeFalse     # nothing failed: there was just no data
    }
    It 'reads a value when there is one' {
        Mock -ModuleName Benchmark Invoke-WtfQuery {
            if ($Query -like '*max("temp")*GPU Temperature*') { [pscustomobject]@{ statement_id = 0; series = @([pscustomobject]@{ name = 'hwinfo'; columns = @('time', 'max'); values = @(, @('2026-12-09T00:00:00Z', 71.234)) }) } }
            else { [pscustomobject]@{ statement_id = 0 } }
        }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start (Get-Date).AddMinutes(-2) -End (Get-Date) -IntervalSec 1
        $t['gpu_temp_max_c'] | Should -Be 71.23
    }
}

Describe 'Benchmark telemetry on 2.0 data (wtf_sensor)' {
    BeforeAll {
        # A fake InfluxDB: each rule is a query pattern (regex) and the series it returns. Anything else is empty.
        function New-FakeSeries([object[]]$Columns, [object[]]$Rows, [hashtable]$Tags) {
            $s = [ordered]@{ name = 'm'; columns = $Columns; values = $Rows }
            if ($Tags) { $s.tags = [pscustomobject]$Tags }
            [pscustomobject]$s
        }
        function Get-FakeResult([object[]]$Rules, [string]$Text) {
            foreach ($rule in $Rules) { if ($Text -match $rule[0]) { return [pscustomobject]@{ statement_id = 0; series = @($rule[1]) } } }
            [pscustomobject]@{ statement_id = 0 }
        }
        $script:t1 = [datetime]::new(2026, 12, 8, 12, 0, 0, [DateTimeKind]::Utc)
        $script:t2 = $t1.AddSeconds(100)
        $script:At = { param([int]$s) $t1.AddSeconds($s).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        # One value for one 2.0 reading (and the series of one gpuIndex when -Gpu is given).
        $script:Value = { param([string]$agg, [string]$reading, $v) @(('^SELECT ' + $agg + '\("value"\) FROM "wtf_sensor".*"reading" =~ /\^\(' + [regex]::Escape($reading) + '\)\$/'), (New-FakeSeries @('time', $agg) @(, @((& $At 0), $v)))) }
    }
    It 'reads a 2.0 session: the busy GPU by its index, temperatures, power, memory, the game''s FPS and coverage' {
        $times = @(0..9 | ForEach-Object { , @((& $At ($_ * 10)), 60) })
        $script:rules = @(
            , @('^SELECT mean\("value"\) FROM "wtf_sensor".*gpu_core_usage\|gpu_d3d_usage.*GROUP BY "gpuIndex"', @((New-FakeSeries @('time', 'mean') @(, @((& $At 0), 3)) @{ gpuIndex = '0' }), (New-FakeSeries @('time', 'mean') @(, @((& $At 0), 97)) @{ gpuIndex = '1' })))
            , (& $Value 'max' 'gpu_temperature' 71.234)
            , (& $Value 'mean' 'gpu_power|total_board_power_tbp_power|gpu_asic_power' 301)
            , (& $Value 'max' 'system_memory_load' 41)
            , @('^SELECT mean\("value"\), count\("value"\) FROM "wtf_sensor".*framerate_presented_avg', @((New-FakeSeries @('time', 'mean', 'count') @(, @((& $At 0), 120, 50)) @{ process = 'Game.exe' }), (New-FakeSeries @('time', 'mean', 'count') @(, @((& $At 0), 60, 5)) @{ process = 'chrome.exe' })))
            , (& $Value 'mean' 'framerate_presented_1_low' 80)
            , @('^SELECT "value" FROM "wtf_sensor".*cpu_package_temperature.*GROUP BY "source"', (New-FakeSeries @('time', 'value') $times @{ source = 'hwinfo' }))
        )
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2 -IntervalSec 1 -SensorIntervalSec 10 -ExcludePattern 'chrome'
        $t['gpu_index'] | Should -Be 1; $t['gpu_selection'] | Should -Be 'busiest'
        $t['gpu_temp_max_c'] | Should -Be 71.23
        $t['gpu_power_avg_w'] | Should -Be 301
        $t['ram_used_max_pct'] | Should -Be 41
        $t['sampled_fps_app'] | Should -Be 'Game'
        $t['sampled_fps_avg'] | Should -Be 120
        $t['sampled_fps_1pct_low'] | Should -Be 80
        $t['coverage_pct'] | Should -Be 100; $t['interval_s'] | Should -Be 10; $t['samples'] | Should -Be 10
        $t.Contains('sampled_fps_note') | Should -BeFalse
        # Each 2.0 query names its component and unit, and the second reading HWiNFO lists under a name is not counted again.
        Should -Invoke -ModuleName Benchmark Invoke-WtfQuery -ParameterFilter { $Query -like '*"wtf_sensor"*' -and ($Query -notlike '*"component" = *' -or $Query -notlike '*"unit" = *' -or $Query -notlike '*GROUP BY *"hwinfoReading"') } -Times 0 -Exactly
        # InfluxDB 3 answers nothing to a condition on a tag the table never held.
        Should -Invoke -ModuleName Benchmark Invoke-WtfQuery -ParameterFilter { $Query -match '"hwinfoReading" (=|!)' } -Times 0 -Exactly
        Should -Invoke -ModuleName Benchmark Invoke-WtfQuery -ParameterFilter { $Query -like '*"component" = ''gpu''*gpu_temperature*"gpuIndex" = ''1''*' } -Times 2 -Exactly
    }
    It 'leaves out a second reading HWiNFO lists under the same name, whichever comes first' {
        $two = { param([string]$agg, $first, $second) @((New-FakeSeries @('time', $agg) @(, @((& $At 0), $second)) @{ hwinfoReading = '0000beef' }), (New-FakeSeries @('time', $agg) @(, @((& $At 0), $first)) @{ hwinfoReading = '' })) }
        $game = { param($id, $fps) New-FakeSeries @('time', 'mean', 'count') @(, @((& $At 0), $fps, 50)) @{ process = 'Game.exe'; hwinfoReading = $id } }
        $script:rules = @(
            , @('^SELECT max\("value"\) FROM "wtf_sensor".*gpu_temperature', (& $two 'max' 71 999))
            , @('^SELECT mean\("value"\), count\("value"\) FROM "wtf_sensor".*framerate_presented_avg', @((& $game '0000beef' 999), (& $game '' 120)))
        )
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2
        $t['gpu_temp_max_c'] | Should -Be 71
        $t['sampled_fps_avg'] | Should -Be 120
    }
    It 'counts a collection that found the same HWiNFO table as covered, not as a gap' {
        $script:rules = @(
            , @('^SELECT "value" FROM "wtf_sensor".*GROUP BY "source"', (New-FakeSeries @('time', 'value') @(0..49 | ForEach-Object { , @((& $At ($_ * 2)), 50) }) @{ source = 'hwinfo' }))
            , @('^SELECT "readings" FROM "wtf_collector_health".*"state" = ''repeated''', (New-FakeSeries @('time', 'readings') @(0..49 | ForEach-Object { , @((& $At ($_ * 2 + 1)), 400) })))
        )
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2 -SensorIntervalSec 1
        $t['coverage_pct'] | Should -Be 100
        $t['samples'] | Should -Be 50
    }
    It 'says plainly when a 2.0 PC''s sensors (<_>) gave no game FPS' -ForEach 'lhm', 'hwinfo' {
        $script:rules = @(, @('^SELECT "value" FROM "wtf_sensor".*GROUP BY "source"', (New-FakeSeries @('time', 'value') @(, @((& $At 5), 50)) @{ source = $_ })))
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2 -SensorIntervalSec 10
        $t['sampled_fps_note'] | Should -Match 'sensors gave no game readings in this time'
        $t.Contains('sampled_fps_avg') | Should -BeFalse
    }
    It 'does not say so when the query for them failed: that is unknown, not none' {
        $script:rules = @(, @('^SELECT "value" FROM "wtf_sensor".*GROUP BY "source"', (New-FakeSeries @('time', 'value') @(, @((& $At 5), 50)) @{ source = 'lhm' })))
        Mock -ModuleName Benchmark Invoke-WtfQuery { if ($Query -match 'framerate_presented_avg') { throw 'no answer' }; Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2 -SensorIntervalSec 10
        $t.Contains('sampled_fps_note') | Should -BeFalse; $t['telemetry_failed'] | Should -Match 'sampled_fps'
    }
    It 'has no such note for 1.x data' {
        $script:rules = @(, @('^SELECT "temp" FROM "hwinfo"', (New-FakeSeries @('time', 'temp') @(, @((& $At 5), 50)))))
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        (Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2).Contains('sampled_fps_note') | Should -BeFalse
    }
    It 'counts a window that spans the upgrade once: highest of the two, mean weighted by samples' {
        $script:rules = @(
            , @('^SELECT max\("temp"\) FROM "hwinfo".*''GPU Temperature''', (New-FakeSeries @('time', 'max') @(, @((& $At 0), 80))))
            , (& $Value 'max' 'gpu_temperature' 70)
            , @('^SELECT mean\("temp"\) FROM "hwinfo".*''GPU Temperature''', (New-FakeSeries @('time', 'mean') @(, @((& $At 0), 10))))
            , (& $Value 'mean' 'gpu_temperature' 20)
            , @('^SELECT count\("temp"\) FROM "hwinfo".*''GPU Temperature''', (New-FakeSeries @('time', 'count') @(, @((& $At 0), 1))))
            , (& $Value 'count' 'gpu_temperature' 3)
            , @('^SELECT "temp" FROM "hwinfo"', (New-FakeSeries @('time', 'temp') @(0..49 | ForEach-Object { , @((& $At $_), 50) })))
            , @('^SELECT "value" FROM "wtf_sensor"', (New-FakeSeries @('time', 'value') @(5..9 | ForEach-Object { , @((& $At ($_ * 10)), 50) }) @{ source = 'lhm' }))
        )
        Mock -ModuleName Benchmark Invoke-WtfQuery { Get-FakeResult $script:rules $Query }
        $t = Get-BenchmarkTelemetry -Connection @{} -HostName 'pc' -Start $t1 -End $t2 -IntervalSec 1 -SensorIntervalSec 10
        $t['gpu_temp_max_c'] | Should -Be 80
        $t['gpu_temp_avg_c'] | Should -Be 17.5
        $t['interval_s'] | Should -Be 10; $t['coverage_pct'] | Should -Be 100
        $t.Contains('sampled_fps_note') | Should -BeFalse
    }
}

Describe 'Benchmark GPU and application selection' {
    It 'picks <Want> (<Sel>) for loads <Name>' -ForEach @(
        @{ Name = 'one GPU'; L = @{ 0 = 97.0 }; R = -1; Want = 0; Sel = 'only' }
        @{ Name = 'iGPU idle, dGPU busy'; L = @{ 0 = 3.0; 1 = 98.0 }; R = -1; Want = 1; Sel = 'busiest' }
        @{ Name = 'two busy GPUs'; L = @{ 0 = 90.0; 1 = 85.0 }; R = -1; Want = 0; Sel = 'ambiguous' }
        @{ Name = 'nothing busy'; L = @{ 0 = 1.0; 1 = 2.0 }; R = -1; Want = 1; Sel = 'ambiguous' }
        @{ Name = 'explicit request'; L = @{ 0 = 90.0; 1 = 85.0 }; R = 1; Want = 1; Sel = 'explicit' }
        @{ Name = 'no readings'; L = @{}; R = -1; Want = 0; Sel = 'unknown' }
    ) {
        $r = Select-BenchmarkGpu -Loads $L -Requested $R
        $r.Index | Should -Be $Want
        $r.Selection | Should -Be $Sel
    }
    It 'never blends apps: picks the game, not the desktop or a browser with more samples' {
        $apps = @([pscustomobject]@{ App = 'dwm'; Samples = 900; Fps = 144 }, [pscustomobject]@{ App = 'chrome'; Samples = 800; Fps = 60 },
                  [pscustomobject]@{ App = 'Cyberpunk2077'; Samples = 600; Fps = 87 }, [pscustomobject]@{ App = 'Discord'; Samples = 500; Fps = 30 })
        $ex = (Get-DefaultPresentMonExclude) -join '|'
        (Select-BenchmarkApp -Apps $apps -ExcludePattern $ex).App | Should -Be 'Cyberpunk2077'
        (Select-BenchmarkApp -Apps $apps -Game 'chrome.exe' -ExcludePattern $ex).App | Should -Be 'chrome'
        Select-BenchmarkApp -Apps @($apps[0]) -ExcludePattern $ex | Should -BeNullOrEmpty
    }
}

Describe 'PresentMon process identity (no killing a reused PID)' {
    BeforeAll {
        $script:Exe = 'C:\ProgramData\wintelefluxana\captures\20261208-200000-run\PresentMon.exe'
        $script:StartUtc = '2026-12-08T20:00:00.0000000Z'
        function New-Proc([string]$Path, [datetime]$Start) { [pscustomobject]@{ Id = 4242; Path = $Path; StartTime = $Start } }
    }
    It 'accepts the session''s own copy started at the recorded time' {
        (Test-BenchmarkCaptureProcess -Process (New-Proc $script:Exe ([datetime]'2026-12-08T20:00:01Z')) -ExpectedPath $script:Exe -StartUtc $script:StartUtc).Ours | Should -BeTrue
    }
    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a different program with the same id'; P = 'C:\Games\game.exe'; S = '2026-12-08T20:00:00Z' }
        @{ Case = 'another copy of PresentMon (a path from the session file is never trusted)'; P = 'C:\Users\x\Downloads\PresentMon.exe'; S = '2026-12-08T20:00:00Z' }
        @{ Case = 'PresentMon started later (id reused after a reboot)'; P = 'C:\ProgramData\wintelefluxana\captures\20261208-200000-run\PresentMon.exe'; S = '2026-12-09T08:00:00Z' }
    ) { (Test-BenchmarkCaptureProcess -Process (New-Proc $P ([datetime]$S)) -ExpectedPath $script:Exe -StartUtc $script:StartUtc).Ours | Should -BeFalse }
    It 'refuses without a start time, and reports a missing process' {
        (Test-BenchmarkCaptureProcess -Process (New-Proc $script:Exe (Get-Date)) -ExpectedPath $script:Exe -StartUtc $null).Ours | Should -BeFalse
        (Test-BenchmarkCaptureProcess -Process $null -ExpectedPath $script:Exe -StartUtc $script:StartUtc).Reason | Should -Be 'not running'
    }
}

Describe 'PresentMon CSV' {
    BeforeAll {
        $script:Dir = New-TestDirectory
        $script:Ex = @(Get-DefaultPresentMonExclude) -join '|'
        function Write-Csv([string]$Name, [string[]]$Lines) { $p = Join-Path $script:Dir $Name; [IO.File]::WriteAllLines($p, $Lines); $p }
    }
    It 'reads PresentMon 2.x FrameTime and keeps the busiest application' {
        $p = Write-Csv 'pm2.csv' (@('Application,ProcessID,FrameTime') + (1..50 | ForEach-Object { 'game.exe,1,16.5' }) + (1..5 | ForEach-Object { 'other.exe,2,5' }))
        $ft = (Read-PresentMonCapture -Path $p).FrameTimesMs
        $ft.Count | Should -Be 50
        $ft[0] | Should -Be 16.5
    }
    It 'reads PresentMon 1.x MsBetweenPresents for a named process' {
        $p = Write-Csv 'pm1.csv' @('Application,MsBetweenPresents', 'a.exe,10', 'b.exe,20', 'b.exe,30')
        (Read-PresentMonCapture -Path $p -ProcessName 'b').FrameTimesMs.Count | Should -Be 2
    }
    It 'rejects a CSV without a frame-time column' {
        $p = Write-Csv 'bad.csv' @('Application,Foo', 'a.exe,1')
        { Read-PresentMonCapture -Path $p } | Should -Throw '*frame-time column*'
    }
    It 'finds the game in a capture of every process, leaving out desktop apps and launchers' {
        # As captured on a real PC without a game name: a launcher helper and dwm had more frames than the game.
        $p = Write-Csv 'all.csv' (@('Application,ProcessID,SwapChainAddress,MsBetweenPresents') + (1..40 | ForEach-Object { 'SocialClubHelper.exe,1,0x1,8' }) +
            (1..30 | ForEach-Object { 'dwm.exe,2,0x2,8' }) + (1..20 | ForEach-Object { 'RDR2.exe,3,0x3,11.6' }) + (1..5 | ForEach-Object { 'Discord.exe,4,0x4,16' }))
        $c = Read-PresentMonCapture -Path $p -ExcludePattern $script:Ex
        $c.App | Should -Be 'RDR2'; $c.FrameTimesMs.Count | Should -Be 20; $c.Rows | Should -Be 95
        $c.RunnerUp | Should -BeNullOrEmpty
        (Read-PresentMonCapture -Path $p).App | Should -Be 'SocialClubHelper'
        (Read-PresentMonCapture -Path (Write-Csv 'dwm.csv' @('Application,FrameTime', 'dwm.exe,8')) -ExcludePattern $script:Ex).App | Should -BeNullOrEmpty
    }
    It 'never mixes frames of two windows or processes of one game: the busiest stream counts' {
        $p = Write-Csv 'streams.csv' (@('Application,ProcessID,SwapChainAddress,MsBetweenPresents') + (1..30 | ForEach-Object { 'game.exe,10,0xA,10' }) +
            (1..12 | ForEach-Object { 'game.exe,10,0xB,40' }) + (1..8 | ForEach-Object { 'game.exe,11,0xA,5' }))
        $c = Read-PresentMonCapture -Path $p -ProcessName 'game.exe'
        $c.Streams | Should -Be 3; $c.AppFrames | Should -Be 50; $c.StreamFrames | Should -Be 30
        @($c.FrameTimesMs | Select-Object -Unique) | Should -Be @(10)
    }
    It 'reports the runner-up when two applications presented frames, for an ambiguity note' {
        $p = Write-Csv 'two.csv' (@('Application,ProcessID,MsBetweenPresents') + (1..60 | ForEach-Object { 'gameA.exe,1,10' }) + (1..40 | ForEach-Object { 'gameB.exe,2,10' }))
        $c = Read-PresentMonCapture -Path $p -ExcludePattern $script:Ex
        $c.App | Should -Be 'gameA'; $c.RunnerUp | Should -Be 'gameB'; $c.RunnerUpFrames | Should -Be 40
    }
    It 'skips an incomplete last line (a capture cut short) and reads quoted names' {
        $p = Write-Csv 'cut.csv' @('Application,ProcessID,MsBetweenPresents', '"My, Game.exe",1,10', '"My, Game.exe",1,12', '"My, Game.exe",1')
        $c = Read-PresentMonCapture -Path $p
        $c.App | Should -Be 'My, Game'; $c.FrameTimesMs | Should -Be @(10, 12); $c.RowsSkipped | Should -Be 1
    }
    It 'computes the same statistics for a long capture without the pipeline' {
        $ft = [double[]](1..200000 | ForEach-Object { if ($_ % 100 -eq 0) { 40.0 } else { 10.0 } })
        $s = Get-FrameTimeStats -FrameTimesMs $ft
        $s.frames | Should -Be 200000; $s.stutters | Should -Be 2000; $s.frametime_p50_ms | Should -Be 10
        $s.fps_avg | Should -Be ([math]::Round(200000 / ((198000 * 10 + 2000 * 40) / 1000), 2))
    }
}

Describe 'Frame capture (PresentMon console app)' {
    BeforeAll {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\FrameCapture.psm1') -Force
        $script:Dir = New-TestDirectory
        $script:Fake = Join-Path $script:Dir 'PresentMon-2.6.1-x64.exe'
        [IO.File]::WriteAllBytes($script:Fake, [byte[]](0x4D, 0x5A, 0, 0))
        $script:Help = "PresentMon 2.6.1`r`n`r`nCapture Target Options:`r`n" + ((@('--exclude name', '--qpc_time', '--output_file path', '--session_name name', '--stop_existing_session',
            '--terminate_existing_session', '--no_console_stats', '--timed seconds', '--terminate_after_timed', '--output_stdout', '--no_track_input') | ForEach-Object { "  $_    text" }) -join "`r`n")
    }
    It 'accepts only a file named like the console app and signed by Intel' {
        Test-PresentMonConsole -Path $script:Fake | Should -BeFalse     # right name, not signed
        Test-PresentMonConsole -Path (Join-Path $script:Dir 'missing.exe') | Should -BeFalse
        $other = Join-Path $script:Dir 'PresentMonApp.exe'; Copy-Item $script:Fake $other
        Test-PresentMonConsole -Path $other | Should -BeFalse
    }
    It 'never runs a copy a non-administrator can change, or an unsigned one' {
        Get-TrustedPresentMonProblem -Path $script:Fake | Should -Not -BeNullOrEmpty         # a user's temp folder
        Get-TrustedPresentMonProblem -Path (Join-Path $script:Dir 'missing.exe') | Should -BeLike '*missing'
    }
    It 'finds nothing when no copy passes, and never copies an unsigned one for a benchmark' {
        Find-PresentMonConsole -InstallRoot (Join-Path $script:Dir 'root') -Candidate @($script:Fake) | Should -BeNullOrEmpty
        { New-BenchmarkCapture -Id '20261208-200000-run' -SourcePath $script:Fake -DataRoot (Join-Path $script:Dir 'data') } | Should -Throw '*not Intel*'
        Test-Path (Join-Path $script:Dir 'data\captures') | Should -BeFalse
    }
    It 'an installed copy this account may not look at is not found, and no error' {
        # The installed folder is for administrators; setup looks before it has asked for their rights.
        $root = Join-Path $TestDrive 'pm-denied'; $own = Join-Path $root 'presentmon'; $null = New-Item -ItemType Directory -Path $own -Force
        Set-Content -LiteralPath (Join-Path $own 'PresentMon.exe') -Value 'x'
        $null = & icacls.exe $root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' /deny "$([Security.Principal.WindowsIdentity]::GetCurrent().Name):(OI)(CI)(RX)"
        try { & { $ErrorActionPreference = 'Stop'; Find-PresentMonConsole -InstallRoot $root -Candidate @() } | Should -BeNullOrEmpty }
        finally { $null = & icacls.exe $root /reset }
    }
    It 'reads the version and checks every option the benchmarks pass' {
        $i = ConvertFrom-PresentMonHelp -Text $script:Help
        $i.Version | Should -Be '2.6.1'; $i.Supported | Should -BeTrue
        (ConvertFrom-PresentMonHelp -Text ($script:Help -replace '2\.6\.1', '1.10.0')).Problem | Should -BeLike '*1.10.0 is not supported*'
        (ConvertFrom-PresentMonHelp -Text ($script:Help -replace '  --exclude name', '')).Problem | Should -BeLike '*lacks --exclude*'
        (ConvertFrom-PresentMonHelp -Text ($script:Help -replace '  --output_stdout', '')).Problem | Should -BeLike '*lacks --output_stdout*' -Because 'the collector reads it from there'
        (ConvertFrom-PresentMonHelp -Text 'error: something').Supported | Should -BeFalse
        # As Windows PowerShell shows stderr lines: wrapped in error records, options no longer at line starts.
        $wrapped = ($script:Help -split "`r`n" | ForEach-Object { "PresentMon.exe : $_" }) -join "`r`n"
        (ConvertFrom-PresentMonHelp -Text $wrapped).Version | Should -Be '2.6.1'
        (ConvertFrom-PresentMonHelp -Text $wrapped).Supported | Should -BeTrue
    }
    It 'turned off stays off: <Case>' -ForEach @(
        @{ Case = 'asked for wins'; Req = $false; Choice = 'on'; Found = $true; Want = $false }
        @{ Case = 'recorded off, PresentMon on this PC'; Req = $null; Choice = 'off'; Found = $true; Want = $false }
        @{ Case = 'recorded on'; Req = $null; Choice = 'on'; Found = $false; Want = $true }
        @{ Case = 'nothing recorded, PresentMon on this PC'; Req = $null; Choice = $null; Found = $true; Want = $true }
        @{ Case = 'nothing recorded, no PresentMon'; Req = $null; Choice = $null; Found = $false; Want = $false }
    ) {
        $s = if ($Choice) { [pscustomobject]@{ frameCaptureChoice = $Choice } } else { [pscustomobject]@{} }
        Get-FrameCaptureChoice -Requested $Req -Settings $s -Found $Found | Should -Be $Want
    }
    It 'game readings are on until they are turned off: <Case>' -ForEach @(
        @{ Case = 'nothing recorded'; Req = $null; Choice = $null; Want = $true }
        @{ Case = 'recorded off'; Req = $null; Choice = 'off'; Want = $false }
        @{ Case = 'recorded on'; Req = $null; Choice = 'on'; Want = $true }
        @{ Case = 'asked for wins'; Req = $true; Choice = 'off'; Want = $true }
        @{ Case = 'turned off wins'; Req = $false; Choice = 'on'; Want = $false }
    ) {
        # presentMon is what HWiNFO's panels were: false there says nothing about LibreHardwareMonitor.
        Get-GameReadingChoice -Requested $Req -Settings ([pscustomobject]@{ gameReadings = $Choice; presentMon = $false }) | Should -Be $Want
    }
    It 'the PresentMon copy in place is known from either record, and from none' {
        (Get-PresentMonCopyRecord -Settings ([pscustomobject]@{ presentMonCopy = [pscustomobject]@{ version = '2' }; frameCapture = $null })).version | Should -Be '2'
        (Get-PresentMonCopyRecord -Settings ([pscustomobject]@{ frameCapture = [pscustomobject]@{ version = '1' } })).version | Should -Be '1' -Because 'an install from before the game readings'
        Get-PresentMonCopyRecord -Settings ([pscustomobject]@{ presentMonCopy = $null; frameCapture = $null }) | Should -BeNullOrEmpty
        Get-PresentMonCopyRecord -Settings $null | Should -BeNullOrEmpty
    }
    It 'finds a session''s capture from its id alone, and refuses anything else' {
        $c = Get-BenchmarkCapture -Id '20261208-200000-run' -DataRoot 'C:\ProgramData\wintelefluxana'
        $c.Exe | Should -Be 'C:\ProgramData\wintelefluxana\captures\20261208-200000-run\PresentMon.exe'
        $c.Csv | Should -Be 'C:\ProgramData\wintelefluxana\captures\20261208-200000-run\presentmon.csv'
        $c.SessionName | Should -Be 'wtf_20261208_200000_run'
        foreach ($bad in '..\..\Windows', '20261208-200000-run\..\x', 'C:\x', '20261208-200000-Run') { { Get-BenchmarkCapture -Id $bad } | Should -Throw '*not a benchmark session id*' }
    }
    It 'excludes desktop apps by name when capturing every process' {
        $a = Get-PresentMonExcludeArgument -Name @('dwm', 'Battle\.net', 'NVIDIA App')
        $a | Should -Be @('--exclude', 'dwm.exe', '--exclude', 'Battle.net.exe', '--exclude', 'NVIDIA App.exe')
    }
    It 'captures every program, the named one too when it is on the list, and never only the named one' {
        $c = Get-BenchmarkCapture -Id '20261208-200000-run' -DataRoot 'C:\ProgramData\wintelefluxana'
        $steam = Get-PresentMonCaptureArgument -Capture $c -Exclude 'dwm', 'steam', 'Battle\.net' -Game 'Steam' -Seconds 70
        $steam | Should -Not -Contain '--process_name' -Because 'the program that draws the test may open later'
        ($steam -join ' ') | Should -BeLike '--exclude dwm.exe --exclude Battle.net.exe --output_file *'
        ($steam -join ' ') | Should -BeLike '* --qpc_time --timed 70 --terminate_after_timed'
        (Get-PresentMonCaptureArgument -Capture $c -Exclude 'dwm', 'steam' -Game 'battle.net.exe' -Seconds 70) | Should -Contain 'steam.exe'
        (Get-PresentMonCaptureArgument -Capture $c -Exclude 'dwm', 'Battle\.net' -Game 'battle.net.exe' -Seconds 70) | Should -Not -Contain 'Battle.net.exe'
    }
    It 'needs 1 GB plus 25 MB a minute free' {
        Get-CaptureFreeSpaceProblem -Path 'C:\ProgramData' -Seconds 7200 -FreeBytes 5GB | Should -BeNullOrEmpty
        Get-CaptureFreeSpaceProblem -Path 'C:\ProgramData' -Seconds 7200 -FreeBytes 2GB | Should -BeLike '*3.9 GB needed for 120 minute(s)*'
    }
    It 'keeps its copy in a presentmon folder of the install root' {
        Get-FrameCaptureDirectory -InstallRoot 'C:\Program Files\wintelefluxana' | Should -Be 'C:\Program Files\wintelefluxana\presentmon'
    }
    It 'is pinned: HTTPS, SHA-256, Intel signature required, optional in the SBOM' {
        $d = (Get-Content (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\dependencies.json') -Raw | ConvertFrom-Json).dependencies.presentmon
        $d.signature.required | Should -BeTrue
        $d.signature.publisher | Should -Be 'Intel Corporation'
        @($d.usedBy) | Should -Not -Contain 'install.ps1'
    }
}
Describe 'Game FPS with several games in the range' {
    It 'shows one game per stat (played longest, named), and every game in a table' {
        $repo = Split-Path -Parent $PSScriptRoot
        $out = Join-Path ([IO.Path]::GetTempPath()) ("wtf-dash-games-" + [guid]::NewGuid().ToString('N') + '.json')
        try {
            & (Join-Path $repo 'src\scripts\New-Dashboard.ps1') -ProfilePath (Join-Path $repo 'tests\fixtures\profiles\v1-rtx5090-amd.json') -OutFile $out -PresentMon -HwinfoInterval '2s' 6>$null | Out-Null
            $d = Get-Content -LiteralPath $out -Raw -Encoding UTF8 | ConvertFrom-Json
            $all = @(@($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }))
            foreach ($id in 101, 102) {
                $p = @($all | Where-Object id -eq $id)[0]
                $p.targets[0].resultFormat | Should -Be 'table'
                # Both choose by the samples of the average reading: they cannot name different games.
                $p.targets[0].query | Should -Match 'count\("other"\) AS "samples" FROM "hwinfo" WHERE .*"readingName" = ''Framerate Presented \(avg\)'''
                @($p.transformations.id) | Should -Be @('merge', 'sortBy', 'limit', 'rowsToFields', 'renameByRegex')
                $p.transformations[1].options.sort[0].field | Should -Be 'samples'
                $p.transformations[2].options.limitField | Should -Be 1
            }
            @($all | Where-Object id -eq 102)[0].targets[1].query | Should -Match '1% low\)'' GROUP BY'
            $t = @($all | Where-Object id -eq 204)[0]
            $t.title | Should -Be 'Games in this range'
            $t.targets[0].query | Should -Match 'count\("other"\) \* 2 / 60 AS "Played \(est\. min\)"'
            @($t.transformations.id) | Should -Be @('merge', 'organize', 'sortBy')
        } finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
    }
}

Describe 'Benchmark table columns follow frame capture' {
    It 'has the exact columns only with -FrameCapture' {
        $repo = Split-Path -Parent $PSScriptRoot
        $prof = Join-Path $repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'
        foreach ($fc in $false, $true) {
            $out = Join-Path ([IO.Path]::GetTempPath()) ("wtf-dash-fc-" + [guid]::NewGuid().ToString('N') + '.json')
            try {
                & (Join-Path $repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $prof -OutFile $out -FrameCapture:$fc 6>$null | Out-Null
                $d = Get-Content -LiteralPath $out -Raw -Encoding UTF8 | ConvertFrom-Json
                $p = @(@($d.panels) + @($d.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }) | Where-Object id -eq 803)[0]
                $q = $p.targets[0].query
                $q | Should -Match '"sampled_fps_avg"'
                if ($fc) { $q | Should -Match '"fps_avg" AS "FPS avg \(exact\)"'; $q | Should -Match '"stutters"' }
                else { $q | Should -Not -Match '"fps_avg"|"stutters"|"frametime_p99_ms"' }
                $names = @($p.transformations[0].options.indexByName.PSObject.Properties.Name)
                $over = @($p.fieldConfig.overrides | Where-Object { $_.matcher.id -eq 'byName' } | ForEach-Object { $_.matcher.options })
                @($names | Where-Object { $_ -ne 'Time' }) + 'End' | Sort-Object | Should -Be ($over | Sort-Object)
            } finally { Remove-Item -LiteralPath $out -ErrorAction SilentlyContinue }
        }
    }
}

Describe 'Benchmark sessions' {
    BeforeAll { $script:Root = New-TestDirectory }
    It 'builds a sortable, file-safe id' {
        New-BenchmarkSessionId -Name 'Cyberpunk: RT Overdrive!' -Start ([datetime]'2026-12-08 21:14:05') | Should -BeExactly '20261208-211405-cyberpunk-rt-overdrive'
    }
    It 'saves and finds sessions by id prefix, name, status and latest' {
        $a = [ordered]@{ id = '20261201-100000-a'; name = 'A run'; status = 'completed'; start = '2026-12-01T10:00:00.0000000Z'; results = @{ fps_avg = 100 } }
        $b = [ordered]@{ id = '20261202-100000-b'; name = 'B run'; status = 'running'; start = '2026-12-02T10:00:00.0000000Z'; results = $null }
        $null = Save-BenchmarkSession -Session $a -Root $script:Root; $null = Save-BenchmarkSession -Session $b -Root $script:Root
        @(Get-BenchmarkSession -Root $script:Root).Count | Should -Be 2
        (Get-BenchmarkSession -Root $script:Root -Id latest).id | Should -Be '20261202-100000-b'
        (Get-BenchmarkSession -Root $script:Root -Id '20261201').name | Should -Be 'A run'
        (Get-BenchmarkSession -Root $script:Root -Active).id | Should -Be '20261202-100000-b'
        (Get-BenchmarkSession -Root $script:Root -Name 'A*').id | Should -Be '20261201-100000-a'
        (ConvertTo-LocalTime (Get-BenchmarkSession -Root $script:Root -Id latest).start).ToUniversalTime().Day | Should -Be 2
    }
    It 'makes ids that are never paths, even from a long name' {
        Test-BenchmarkSessionId (New-BenchmarkSessionId -Name ('a' * 39 + ' b') -Start (Get-Date)) | Should -BeTrue
        Test-BenchmarkSessionId (New-BenchmarkSessionId -Name '!!!' -Start (Get-Date)) | Should -BeTrue
        foreach ($bad in '..', '..\x', '20261201-100000-a\..\b', '20261201-100000-', 'x', '20261201-100000-A') { Test-BenchmarkSessionId $bad | Should -BeFalse }
    }
    It 'ignores session files whose folder is not a valid id, not their id, or a link; never saves through a link' {
        $root = Join-Path (New-TestDirectory) 'benchmarks'; New-Item -ItemType Directory -Path $root | Out-Null
        $null = Save-BenchmarkSession -Session ([ordered]@{ id = '20261201-100000-good'; name = 'ok'; status = 'running' }) -Root $root
        foreach ($d in 'not-an-id', '20261201-100000-other') { New-Item -ItemType Directory -Path (Join-Path $root $d) | Out-Null }
        [IO.File]::WriteAllText((Join-Path $root 'not-an-id\session.json'), '{"id":"not-an-id","status":"running"}')
        [IO.File]::WriteAllText((Join-Path $root '20261201-100000-other\session.json'), '{"id":"..\\..\\x","status":"running"}')
        $target = New-TestDirectory
        [IO.File]::WriteAllText((Join-Path $target 'session.json'), '{"id":"20261201-100000-link","status":"running"}')
        New-Item -ItemType Junction -Path (Join-Path $root '20261201-100000-link') -Target $target | Out-Null
        @(Get-BenchmarkSession -Root $root -Active).id | Should -Be @('20261201-100000-good')
        Find-BenchmarkSessionPathProblem -Id '20261201-100000-link' -Root $root | Should -BeLike '*is a link or junction'
        { Save-BenchmarkSession -Session ([ordered]@{ id = '20261201-100000-link'; status = 'done' }) -Root $root } | Should -Throw '*link or junction*'
        { Save-BenchmarkSession -Session ([ordered]@{ id = '..\escape'; status = 'done' }) -Root $root } | Should -Throw '*not a benchmark session id*'
        (Get-Content (Join-Path $target 'session.json') -Raw) | Should -Match 'running'
        [IO.Directory]::Delete((Join-Path $root '20261201-100000-link'))
    }
    It 'compares results with direction and noise threshold' {
        $r = @(Compare-BenchmarkResult -Baseline @{ fps_avg = 100.0; frametime_p99_ms = 20.0; gpu_temp_max_c = 80.0; samples = 60; exact = $true } `
                                       -Candidate @{ fps_avg = 110.0; frametime_p99_ms = 25.0; gpu_temp_max_c = 80.5; samples = 62; exact = $true })
        ($r | Where-Object Metric -EQ fps_avg).Verdict | Should -Be 'better'
        ($r | Where-Object Metric -EQ fps_avg).DeltaPct | Should -Be 10
        ($r | Where-Object Metric -EQ frametime_p99_ms).Verdict | Should -Be 'worse'
        ($r | Where-Object Metric -EQ gpu_temp_max_c).Verdict | Should -Be 'same (within noise)'
        ($r | Where-Object Metric -EQ samples).Verdict | Should -Be ''
        @($r | Where-Object Metric -EQ exact).Count | Should -Be 0
    }
}

Describe 'Incident analysis' {
    It 'categorises <S> <I> as <C>' -TestCases @(
        @{ S = 'nvlddmkm'; I = '153'; C = 'gpu-driver' }, @{ S = 'Display'; I = '4101'; C = 'gpu-timeout' }
        @{ S = 'Microsoft-Windows-WHEA-Logger'; I = '19'; C = 'hardware-error' }, @{ S = 'Microsoft-Windows-Kernel-Power'; I = '41'; C = 'unexpected-restart' }
        @{ S = 'EventLog'; I = '6008'; C = 'unexpected-restart' }, @{ S = 'User32'; I = '1074'; C = 'planned-shutdown' }
        @{ S = 'Application Error'; I = '1000'; C = 'app-crash' }, @{ S = 'Something'; I = '1'; C = 'other' }) {
        param($S, $I, $C)
        Get-IncidentEventCategory -Source $S -EventId $I | Should -Be $C
    }
    It 'reports no anomaly for clean data' {
        $f = @(Get-IncidentFindings -Metrics @{ gpu_temp_max_c = 70.0; board_12v_min_v = 12.0 } -CoveragePct 100)
        $f.Count | Should -Be 1
        $f[0].Severity | Should -Be 'info'
    }
    It 'separates evidence and inference and never claims a cause' {
        $ev = @([pscustomobject]@{ Time = Get-Date; Source = 'nvlddmkm'; EventID = '153'; Category = 'gpu-driver'; Message = 'reset' })
        $f = @(Get-IncidentFindings -Events $ev -Metrics @{ board_12v_min_v = 11.2; commit_max_pct = 98.0 } -CoveragePct 50 -Restarted $true)
        $f[0].Severity | Should -Be 'high'
        $f.Title | Should -Contain 'GPU driver fault or timeout'
        $f.Title | Should -Contain '12 V rail below the ATX limit'
        $f.Title | Should -Contain 'Unexpected restart'
        $f.Title | Should -Contain 'Memory (commit charge) nearly exhausted'
        $f.Title | Should -Contain 'Telemetry is incomplete for this window'
        foreach ($x in $f) { @($x.Evidence).Count | Should -BeGreaterThan 0; $x.Inference | Should -Not -Match '\b(caused by|the cause is|definitely)\b' }
    }
    It 'treats a requested restart as planned' {
        $ev = @([pscustomobject]@{ Time = Get-Date; Source = 'User32'; EventID = '1074'; Category = 'planned-shutdown'; Message = 'restart for update' })
        $f = @(Get-IncidentFindings -Events $ev -Restarted $true)
        $f.Title | Should -Contain 'Planned restart or shutdown'
        $f.Title | Should -Not -Contain 'Unexpected restart'
    }
    It 'ignores 12 V readings that are clearly not a rail (0 V)' {
        @(Get-IncidentFindings -Metrics @{ board_12v_min_v = 0.0 }).Title | Should -Not -Contain '12 V rail below the ATX limit'
    }
    It 'redacts host, user paths, e-mail, IP and GPU UUID' {
        $t = 'PC MYHOST user C:\Users\alice\x.dmp mail a.b@example.com ip 192.168.1.5 GPU-12345678-1234-1234-1234-123456789abc'
        $r = Protect-IncidentText $t -Words 'MYHOST'
        $r | Should -Not -Match 'MYHOST|alice|example\.com|192\.168|12345678'
        $r | Should -Match '<redacted>.*<user>.*<email>.*<ip>.*GPU-<uuid>'
    }
    It 'leak check finds nothing in redacted text, in its JSON form, or in fixed wording' {
        $t = 'PC MYHOST user C:\Users\alice\x.dmp mail a.b@example.com ip 192.168.1.5 GPU-12345678-1234-1234-1234-123456789abc SN S1ABC234'
        $r = Protect-IncidentText $t -Words 'MYHOST', 'S1ABC234'
        @(Find-UnredactedText $r -Words 'MYHOST', 'S1ABC234') | Should -BeNullOrEmpty
        @(Find-UnredactedText (@{ m = $r } | ConvertTo-Json) -Words 'MYHOST', 'S1ABC234') | Should -BeNullOrEmpty
        @(Find-UnredactedText 'Driver 32.0.15.6094, version 2026.12.08.5, 11.35 V' -Words 'MYHOST') | Should -BeNullOrEmpty
    }
    It 'leak check catches each kind of leftover, also JSON-escaped paths' {
        (Find-UnredactedText 'seen on myhost' -Words 'MYHOST') | Should -Be "word 'MYHOST'"
        (Find-UnredactedText (@{ p = 'C:\Users\alice\x' } | ConvertTo-Json)) | Should -Be 'user path'
        (Find-UnredactedText 'from 10.1.2.3') | Should -Be 'IP address'
        (Find-UnredactedText 'to a@b.example') | Should -Be 'e-mail address'
        (Find-UnredactedText 'GPU-12345678-1234-1234-1234-123456789abc') | Should -Be 'GPU UUID'
    }
    It 'reports failed queries as unknown data, never as "no anomaly"' {
        $f = @(Get-IncidentFindings -QueryFailed 'gpu_temp_max_c', 'events (crash-related)')
        $f.Title | Should -Contain 'Some data could not be read'
        $f.Title | Should -Not -Contain 'No anomaly found in the collected data'
        ($f | Where-Object Title -eq 'Some data could not be read').Evidence | Should -Match 'gpu_temp_max_c, events \(crash-related\)'
    }
    It 'reports a row limit that was reached' {
        $f = @(Get-IncidentFindings -Truncated @{ 'events (other)' = 300 })
        $f.Title | Should -Contain 'Not all events (other) were read'
        $f.Title | Should -Not -Contain 'No anomaly found in the collected data'
    }
    It 'names the GPU a value came from, and lists coverage per source' {
        $f = @(Get-IncidentFindings -Metrics @{ gpu_hotspot_max_c = 104.0 } -Attribution @{ gpu_hotspot_max_c = 'GPU [#1]: AMD Radeon RX 7900 XTX' } `
            -CoveragePct 60 -Coverage 'Windows (Telegraf): 100% of 10 s intervals', 'HWiNFO: 60% of 1 s intervals, largest gap 240 s')
        ($f | Where-Object Title -like 'GPU hot spot*').Evidence | Should -Match '104 C \(GPU \[#1\]: AMD Radeon RX 7900 XTX\)'
        ($f | Where-Object Title -eq 'Telemetry is incomplete for this window').Evidence | Should -Contain 'HWiNFO: 60% of 1 s intervals, largest gap 240 s'
    }
}

Describe 'Incident report on 2.0 data' {
    BeforeAll {
        function New-FakeSeries([object[]]$Columns, [object[]]$Rows, [hashtable]$Tags) {
            $s = [ordered]@{ name = 'm'; columns = $Columns; values = $Rows }
            if ($Tags) { $s.tags = [pscustomobject]$Tags }
            [pscustomobject]$s
        }
        function Get-FakeResult([object[]]$Rules, [string]$Text) {
            foreach ($rule in $Rules) { if ($Text -match $rule[0]) { return [pscustomobject]@{ statement_id = 0; series = @($rule[1]) } } }
            [pscustomobject]@{ statement_id = 0 }
        }
        $script:End = [datetime]::new(2026, 12, 8, 12, 10, 0, [DateTimeKind]::Utc)
        $script:Start = $End.AddMinutes(-10)
        $script:T = { param([int]$s) $script:Start.AddSeconds($s).ToString('yyyy-MM-ddTHH:mm:ssZ') }
        # An extreme value of one 2.0 reading; per GPU when the query groups by GPU.
        $script:One = { param($v, [hashtable]$tags) New-FakeSeries @('time', 'v') @(, @((& $T 0), $v)) $tags }
        $script:Run = {
            param([object[]]$Rules, [string]$Dir)
            $fakeRules = $Rules      # not $script:, which inside the report script is its own scope
            Mock Connect-WtfInflux { @{ Url = 'http://fake' } }
            Mock Invoke-WtfQuery { Get-FakeResult $fakeRules $Query }
            Mock Read-WtfManifest { $null }
            & (Join-Path $script:Repo 'src\scripts\Get-IncidentReport.ps1') -Start $script:Start -End $script:End -HostName 'pc' -OutDir $Dir -IntervalSeconds 10 6>$null | Out-Null
            Get-Content -LiteralPath (Get-ChildItem -LiteralPath $Dir -Filter '*.json' | Select-Object -First 1).FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        }
        $script:Health = { param($source) New-FakeSeries @('time', 'count') @(0..59 | ForEach-Object { , @((& $T ($_ * 10)), 1) }) @{ source = $source } }
        $script:Win = @('^SELECT count\("System_Up_Time"\)', (New-FakeSeries @('time', 'count') @(0..59 | ForEach-Object { , @((& $T ($_ * 10)), 1) })))
    }
    It 'fills the measurements from wtf_sensor, per GPU, with coverage from the collector' {
        $w = 'FROM "wtf_sensor".*"reading" =~ /\^\('
        $rules = @(
            , $script:Win
            # A gather that found the same HWiNFO table counts as covered; a second reading under one name (hwinfoReading) is left out.
            , @('^SELECT count\("written"\) FROM "wtf_collector_health".*\("written" > 0 OR "state" = ''repeated''\)', (& $Health 'hwinfo'))
            , @(('^SELECT max\("value"\) ' + $w + 'gpu_temperature\)\$/.*GROUP BY "gpuIndex", "gpuKind", "hwinfoReading"'), @((& $One 999 @{ gpuIndex = '0'; gpuKind = 'discrete'; hwinfoReading = '0000beef' }), (& $One 71 @{ gpuIndex = '0'; gpuKind = 'discrete' }), (& $One 45 @{ gpuIndex = '1'; gpuKind = 'integrated' })))
            , @(('^SELECT max\("value"\) ' + $w + 'gpu_power\|total_board_power_tbp_power\|gpu_asic_power\)\$/.*GROUP BY'), (& $One 450 @{ gpuIndex = '0'; gpuKind = 'discrete' }))
            , @(('^SELECT max\("value"\) ' + $w + 'cpu_package_temperature\)'), (& $One 66.4 $null))
            , @(('^SELECT min\("value"\) ' + $w + 'board_voltage\).*"rail" = ''12v'''), (& $One 11.2 $null))
            , @(('^SELECT max\("value"\) ' + $w + 'system_virtual_memory_load\)'), (& $One 61 $null))
            , @(('^SELECT mean\("value"\) ' + $w + 'thermal_throttling_htc'), (& $One 0.5 $null))
            , @('^SELECT max\("value"\) FROM "wtf_sensor".*"component" =~ /\^\(other\|addon\)\$/ AND "sensor" =~ /\(\?i\)wireview/', (& $One 7.5 $null))
            , @('^SELECT mean\("value"\), count\("value"\) FROM "wtf_sensor".*framerate_presented_avg', (New-FakeSeries @('time', 'mean', 'count') @(, @((& $T 0), 99, 40)) @{ process = 'Game.exe' }))
            , @('^SELECT last\("power_limit"\)', (New-FakeSeries @('time', 'last', 'last_1') @(, @((& $T 0), 400, 93)) @{ name = 'NVIDIA GeForce RTX 5090' }))
        )
        $j = & $Run $rules (New-TestDirectory)
        $j.metrics.gpu_temp_max_c | Should -Be 71
        $j.attribution.gpu_temp_max_c | Should -Be 'GPU 0 (discrete)'
        $j.metrics.gpu_power_max_w | Should -Be 450
        $j.metrics.gpu_power_limit_w | Should -Be 400 -Because 'one NVIDIA GPU and one discrete GPU: they are the same'
        $j.metrics.cpu_temp_max_c | Should -Be 66.4
        $j.metrics.board_12v_min_v | Should -Be 11.2
        $j.metrics.commit_max_pct | Should -Be 61
        $j.metrics.cpu_throttle_pct | Should -Be 50
        $j.metrics.wireview_pin_max_a | Should -Be 7.5
        $j.metrics.sampled_fps_avg | Should -Be 99
        $j.attribution.sampled_fps_avg | Should -Be 'Game.exe'
        @($j.findings | Where-Object title -eq '12 V rail below the ATX limit').Count | Should -Be 1
        @($j.coverage)[1] | Should -Match '^Sensors \(2\.0\): 100% of 10 s intervals'
        @($j.coverage).Count | Should -Be 2
        $j.coveragePct | Should -Be 100
        @($j.notes).Count | Should -Be 0
    }
    It 'says when the PC''s sensors (<_>) gave no game FPS' -ForEach 'lhm', 'hwinfo' {
        $j = & $Run @($script:Win, @('^SELECT count\("written"\) FROM "wtf_collector_health"', (& $Health $_))) (New-TestDirectory)
        @($j.notes) | Should -Match 'sensors gave no game readings in this window'
        $j.metrics.PSObject.Properties['sampled_fps_avg'] | Should -BeNullOrEmpty
    }
    It 'names the coverage after the 2.0 collector when a 2.0 PC sent nothing in the window' {
        $j = & $Run @($script:Win, @('^SELECT last\("written"\) FROM "wtf_collector_health"', (& $One 400 $null))) (New-TestDirectory)
        @($j.coverage)[1] | Should -Match '^Sensors \(2\.0\): 0% of 10 s intervals'
    }
    It 'reads 1.x data as before' {
        $rules = @(
            , $script:Win
            , @('^SELECT count\("temp"\) FROM "hwinfo"', (New-FakeSeries @('time', 'count') @(0..599 | ForEach-Object { , @((& $T $_), 1) })))
            , @('^SELECT max\("temp"\) FROM "hwinfo".*''GPU Temperature''', (New-FakeSeries @('time', 'max') @(, @((& $T 0), 70)) @{ sensorName = 'dGPU [#0]: NVIDIA GeForce RTX 5090: ' }))
        )
        $j = & $Run $rules (New-TestDirectory)
        @($j.coverage)[1] | Should -Match '^HWiNFO: 100% of 1 s intervals'
        $j.metrics.gpu_temp_max_c | Should -Be 70
        $j.attribution.gpu_temp_max_c | Should -Be 'dGPU [#0]: NVIDIA GeForce RTX 5090'
        @($j.notes).Count | Should -Be 0
    }
}

Describe 'Profiles from InfluxDB are 1.x only' {
    BeforeAll {
        $script:FromInflux = Join-Path $script:Repo 'src\scripts\Get-ProfileFromInflux.ps1'
        function New-HostList([string[]]$n) { [pscustomobject]@{ series = @([pscustomobject]@{ values = @($n | ForEach-Object { , @('host', $_) }) }) } }
    }
    It 'says a 2.0 PC makes its own profile, instead of "no data"' {
        Mock Invoke-InfluxQL { if ($Query -like '*FROM "wtf_sensor"*') { [pscustomobject]@{ series = @([pscustomobject]@{ values = @(, @('t', 1)) }) } } else { [pscustomobject]@{ statement_id = 0 } } }
        { & $script:FromInflux -InfluxUrl 'https://influx.invalid' -HostName 'pc2' -OutFile (Join-Path $TestDrive 'p.json') } |
            Should -Throw "*'pc2' sends 2.0 sensor data*hardware-profile.json*"
    }
    It 'still says "no HWiNFO data" for a PC that sends neither' {
        Mock Invoke-InfluxQL { [pscustomobject]@{ statement_id = 0 } }
        { & $script:FromInflux -InfluxUrl 'https://influx.invalid' -HostName 'pc3' -OutFile (Join-Path $TestDrive 'p.json') } | Should -Throw "*No HWiNFO data for host 'pc3'*"
    }
    It 'names every 2.0 PC it skips with -AllHosts' {
        Mock Invoke-InfluxQL { if ($Query -like 'SHOW TAG VALUES FROM "wtf_sensor"*') { New-HostList 'pc2', 'pc4' } else { [pscustomobject]@{ statement_id = 0 } } }
        $w = & { try { & $script:FromInflux -InfluxUrl 'https://influx.invalid' -AllHosts -OutDir (Join-Path $TestDrive 'all') } catch { "$_" } } 3>&1
        @($w | Where-Object { "$_" -like '*No host sent HWiNFO data*' }).Count | Should -Be 1
        @($w | Where-Object { "$_" -like 'Skipped pc*sends 2.0 sensor data*' }).Count | Should -Be 2
    }
}

Describe 'Incident coverage from InfluxDB time buckets' {
    BeforeAll {
        $script:s = [datetime]::new(2026, 12, 8, 12, 0, 3, [DateTimeKind]::Utc)      # not on a bucket boundary
        function Get-Buckets([datetime]$From, [int]$Count, [int]$Iv) { $b = [datetime]::new($From.Ticks - $From.Ticks % ([timespan]::FromSeconds($Iv).Ticks), [DateTimeKind]::Utc); @(0..($Count - 1) | ForEach-Object { $b.AddSeconds($_ * $Iv) }) }
    }
    It 'is 100% when every epoch-aligned bucket of the window has data' {
        $c = Get-BucketCoverage -BucketTimes (Get-Buckets $s 61 10) -Start $s -End $s.AddMinutes(10) -IntervalSec 10
        $c.coverage_pct | Should -Be 100
        $c.intervals_expected | Should -Be 61
        $c.largest_gap_s | Should -Be 0
    }
    It 'finds a hole and its length' {
        $b = @(Get-Buckets $s 61 10 | Where-Object { $_ -lt $s.AddSeconds(200) -or $_ -ge $s.AddSeconds(320) })
        $c = Get-BucketCoverage -BucketTimes $b -Start $s -End $s.AddMinutes(10) -IntervalSec 10
        $c.largest_gap_s | Should -Be 120
        $c.coverage_pct | Should -BeLessThan 85
    }
    It 'ignores buckets outside the window and handles sub-second intervals' {
        $c = Get-BucketCoverage -BucketTimes @(Get-Buckets $s.AddHours(-1) 5 1) -Start $s -End $s.AddSeconds(4) -IntervalSec 1
        $c.intervals_with_data | Should -Be 0
        (Get-BucketCoverage -BucketTimes @(0..9 | ForEach-Object { $s.AddMilliseconds(500 * $_) }) -Start $s -End $s.AddSeconds(5) -IntervalSec 0.5).coverage_pct | Should -Be 100
    }
}

Describe 'Outage buffer sizing (metric_buffer_limit)' {
    BeforeAll {
        $script:bufDir = New-TestDirectory
        function Get-Limit([hashtable]$Extra = @{}) {
            $out = Join-Path $script:bufDir ("t-" + [guid]::NewGuid().ToString('N') + '.conf')
            $a = @{ ProfilePath = (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'); OutFile = $out; InfluxUrl = 'http://127.0.0.1:9'
                InstallDir = $script:bufDir; DataDir = $script:bufDir; SkipEventLog = $true; NoConfigWatch = $true } + $Extra
            & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') @a 6>$null | Out-Null
            [int]([regex]::Match([IO.File]::ReadAllText($out), 'metric_buffer_limit = (\d+)').Groups[1].Value)
        }
    }
    It 'covers the default 5-minute outage at the rate measured on a real PC with this hardware' {
        # Real PC (Ryzen + RTX 5090, ~420 HWiNFO readings at 1 s, Telegraf every 10 s), staged InfluxDB outage of
        # 185 s on 2026-12-08: the buffer peaked at 85,842 metrics = 464 per second (no game running).
        Get-Limit | Should -BeGreaterOrEqual (464 * 60 * 5)
    }
    It 'grows with -OutageMinutes, stays within 20,000 and 1,000,000, and an explicit -BufferLimit wins' {
        $five = Get-Limit; $ten = Get-Limit @{ OutageMinutes = 10 }
        $ten | Should -BeGreaterOrEqual ($five * 2 - 10000)
        Get-Limit @{ OutageMinutes = 1440 } | Should -Be 1000000
        Get-Limit @{ HwinfoInterval = '60s'; Interval = '60s'; OutageMinutes = 1 } | Should -Be 20000
        Get-Limit @{ BufferLimit = 12345 } | Should -Be 12345
    }
}

Describe 'Generated Telegraf config: optional inputs never stop the agent' {
    BeforeAll {
        $script:cfgDir = New-TestDirectory
        $script:cfg = Join-Path $cfgDir 'telegraf.conf'
        & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') -ProfilePath (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json') -OutFile $cfg `
            -InfluxUrl 'http://127.0.0.1:9' -InstallDir $cfgDir -DataDir $cfgDir -SkipEventLog -NoConfigWatch 6>$null | Out-Null
        $script:body = [IO.File]::ReadAllText($cfg)
    }
    It 'marks nvidia_smi startup_error_behavior = "ignore" (a stale NVIDIA profile on a PC without nvidia-smi)' {
        $block = [regex]::Match($body, '(?s)\[\[inputs\.nvidia_smi\]\].*?(?=\r?\n\[\[|\z)').Value
        $block | Should -Not -BeNullOrEmpty
        $block | Should -Match 'startup_error_behavior = "ignore"'
    }
    It 'the real agent keeps running when nvidia-smi cannot be found' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        # The nvidia_smi input, pointed at a missing binary, with nvidia-smi off PATH (as on an AMD/Intel PC).
        $block = [regex]::Match($body, '(?s)\[\[inputs\.nvidia_smi\]\].*?(?=\r?\n\[\[|\z)').Value -replace '(?m)^\s*bin_path = .*$', '  bin_path = ''C:\\no-such-dir\\nvidia-smi.exe'''
        $conf = Join-Path $cfgDir 'only-nvidia.conf'
        [IO.File]::WriteAllText($conf, "[agent]`n  interval = `"1s`"`n$block`n[[inputs.mem]]`n[[outputs.discard]]`n")      # mem: a real config always has other inputs
        $psi = New-Object Diagnostics.ProcessStartInfo $script:Telegraf, "--config `"$conf`""
        $psi.UseShellExecute = $false; $psi.RedirectStandardError = $true; $psi.RedirectStandardOutput = $true
        $psi.EnvironmentVariables['PATH'] = Split-Path $script:Telegraf
        $p = [Diagnostics.Process]::Start($psi); $err = $p.StandardError.ReadToEndAsync(); $null = $p.StandardOutput.ReadToEndAsync()
        $exited = $p.WaitForExit(6000)
        if (-not $exited) { $p.Kill(); $p.WaitForExit() }
        $exited | Should -BeFalse -Because "Telegraf exited: $($err.Result)"
    }
}

Describe 'Generated Telegraf config: 2.0 collector mode (-SensorSource)' {
    BeforeAll {
        $script:c20Dir = New-TestDirectory
        function Get-C20Config([hashtable]$Extra = @{}) {
            $out = Join-Path $script:c20Dir ("t-" + [guid]::NewGuid().ToString('N') + '.conf')
            $a = @{ ProfilePath = (Join-Path $Repo 'tests\fixtures\profiles\v1-rtx5090-amd.json'); OutFile = $out; InfluxUrl = 'http://127.0.0.1:9'
                InstallDir = $script:c20Dir; DataDir = $script:c20Dir; SkipEventLog = $true; NoConfigWatch = $true } + $Extra
            & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') @a 6>$null | Out-Null
            [IO.File]::ReadAllText($out)
        }
    }
    It 'runs the 2.0 collector as an execd input: alias "wtf", signal = "STDIN", source and profile-out on the command line' {
        $body = Get-C20Config @{ SensorSource = 'lhm' }
        $block = [regex]::Match($body, '(?s)\[\[inputs\.execd\]\].*?(?=\r?\n\[\[|\z)').Value
        $block | Should -Not -BeNullOrEmpty
        $block | Should -Match 'alias = "wtf"'
        $block | Should -Match 'signal = "STDIN"'
        $block | Should -Match 'Wtf\.Collector\.exe", "run", "--source", "lhm", "--profile-out"'
        $body | Should -Not -Match 'hwinfo-telegraf-plugin'      # the 1.x plugin is replaced, not added
        $body | Should -Not -Match 'alias = "hwinfo"'
        $body | Should -Not -Match 'poll_interval'
    }
    It '-SensorSource hwinfo selects the HWiNFO shared-memory source' {
        (Get-C20Config @{ SensorSource = 'hwinfo' }) | Should -Match '"--source", "hwinfo"'
    }
    It 'always gives the 2.0 collector the choices file of the data folder, there or not; the 1.x plugin has none' {
        Join-Path $script:c20Dir 'sensor-choices.json' | Should -Not -Exist
        $file = (Join-Path $script:c20Dir 'sensor-choices.json') -replace '\\', '\\'
        foreach ($source in 'lhm', 'hwinfo') { (Get-C20Config @{ SensorSource = $source }) | Should -Match ([regex]::Escape("`"--choices`", `"$file`"]")) }
        (Get-C20Config) | Should -Not -Match 'choices'
    }
    It 'gathers at the agent interval: buffer sized for one gather per interval, far below the 1 s plugin rate' {
        $limit1x = [int][regex]::Match((Get-C20Config), 'metric_buffer_limit = (\d+)').Groups[1].Value
        $limit20 = [int][regex]::Match((Get-C20Config @{ SensorSource = 'lhm' }), 'metric_buffer_limit = (\d+)').Groups[1].Value
        $limit20 | Should -BeLessThan $limit1x
    }
    It 'skips the 1.x PCIe link-recovery classifier and says why (it reads the hwinfo measurement)' {
        $body = Get-C20Config @{ SensorSource = 'lhm' }
        $body | Should -Not -Match 'processors\.starlark'
        $body | Should -Match 'pcie_health\.star reads'
        # ...while the same profile in 1.x mode does get it (the fixture GPU has a Recovery Count).
        (Get-C20Config) | Should -Match 'processors\.starlark'
    }
    It 'defaults the collector under InstallDir\collector and the profile under DataDir' {
        $body = Get-C20Config @{ SensorSource = 'lhm' }
        # TOML strings escape backslashes, so the config shows \\ where the path has \.
        # (-replace replacement strings are literal except $: '\\' here means two backslashes.)
        $exe = (Join-Path $script:c20Dir 'collector\Wtf.Collector.exe') -replace '\\', '\\'
        $profilePath = (Join-Path $script:c20Dir 'collector-profile.json') -replace '\\', '\\'
        $body | Should -Match ([regex]::Escape($exe))
        $body | Should -Match ([regex]::Escape($profilePath))
    }
}

Describe 'Generated Telegraf config: a 2.0 hardware profile' {
    BeforeAll {
        $script:v2Dir = New-TestDirectory
        function Get-V2Config([hashtable]$Extra = @{}) {
            $out = Join-Path $script:v2Dir ("t-" + [guid]::NewGuid().ToString('N') + '.conf')
            $a = @{ ProfilePath = (Join-Path $Repo 'examples\sensor-profile-lhm.json'); OutFile = $out; InfluxUrl = 'http://127.0.0.1:9'
                InstallDir = $script:v2Dir; DataDir = $script:v2Dir; SkipEventLog = $true; NoConfigWatch = $true }
            foreach ($k in $Extra.Keys) { $a[$k] = $Extra[$k] }
            & (Join-Path $Repo 'src\scripts\New-TelegrafConfig.ps1') @a 6>$null | Out-Null
            [IO.File]::ReadAllText($out)
        }
    }
    It 'runs the 2.0 collector with the source the profile was made from, without the HWiNFO plugin' {
        $body = Get-V2Config
        $body | Should -Match '"run", "--source", "lhm", "--profile-out"'
        $body | Should -Not -Match 'hwinfo-telegraf-plugin'
        $body | Should -Not -Match 'processors\.starlark'
    }
    It 'gives the same config with and without -SensorSource, and refuses another source' {
        $plain = { param($t) $t -replace '(?m)^#.*$', '' }
        (& $plain (Get-V2Config @{ SensorSource = 'lhm' })) | Should -BeExactly (& $plain (Get-V2Config))
        { Get-V2Config @{ SensorSource = 'hwinfo' } } | Should -Throw "*lists the sensors of 'lhm', not of 'hwinfo'*"
    }
    It 'sizes the buffer from the profile: its readings and its processor threads' {
        $limit = { param($body) [int][regex]::Match($body, 'metric_buffer_limit = (\d+)').Groups[1].Value }
        $many = [IO.File]::ReadAllText((Join-Path $Repo 'examples\sensor-profile-lhm.json')) | ConvertFrom-Json
        $many.LogicalProcessors = 1000
        $path = Join-Path $script:v2Dir 'many.json'
        [IO.File]::WriteAllText($path, ($many | ConvertTo-Json -Depth 10), (New-Object Text.UTF8Encoding $false))
        (& $limit (Get-V2Config @{ ProfilePath = $path; OutageMinutes = 120 })) | Should -BeGreaterThan (& $limit (Get-V2Config @{ OutageMinutes = 120 }))
    }
}

Describe 'Event log backfill (events logged while Telegraf was not running)' {
    BeforeAll {
        Import-Module (Join-Path $Repo 'src\scripts\EventLog.psm1') -Force
        $script:sync = Join-Path $Repo 'src\scripts\Sync-EventLog.ps1'
        $script:evDir = New-TestDirectory
    }
    It 'builds the live query, and a per-channel query that only adds the record-id filter to Selects' {
        $live = [xml](Get-EventLogQueryXml)
        @($live.QueryList.Query).Count | Should -Be 2
        ($live.OuterXml) | Should -Not -Match 'EventRecordID'
        $q = Get-EventLogQueryXml -AfterRecordId @{ System = 123 } -Channel System
        $x = [xml]$q
        @($x.QueryList.Query).Count | Should -Be 1
        @($x.QueryList.Query.Select).Count | Should -Be 5
        foreach ($s in $x.QueryList.Query.Select) { $s.'#text' | Should -Match 'and \(EventRecordID > 123\)\]\]$' }
        $x.QueryList.Query.Suppress.'#text' | Should -Not -Match 'EventRecordID'
        # Windows accepts it (no events is fine).
        { try { Get-WinEvent -FilterXml $q -MaxEvents 1 -ErrorAction Stop | Out-Null } catch { if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw } } } | Should -Not -Throw
    }
    It 'starts with a baseline, continues after the last record, and restarts after the log was cleared' {
        (Get-BackfillRange -Last $null -Newest 500).Mode | Should -Be 'baseline'
        $n = Get-BackfillRange -Last 400 -Newest 500; $n.Mode | Should -Be 'normal'; $n.After | Should -Be 400
        $c = Get-BackfillRange -Last 900 -Newest 20; $c.Mode | Should -Be 'cleared'; $c.After | Should -Be 0
    }
    It 'writes the same series and time as the live input (escaping, first line, English level names)' {
        $l = ConvertTo-EventLogLine -Source 'Application Error' -EventId 1000 -Level 2 -Channel Application -TimeCreated ([datetime]::new(2026, 12, 8, 21, 14, 5, [DateTimeKind]::Utc).AddTicks(1234567)) `
            -Message "Faulting application name: game.exe, ""x""`r`nsecond line"
        $l | Should -BeExactly 'win_eventlog,Channel=Application,EventID=1000,Level=2,LevelText=Error,Source=Application\ Error Message="Faulting application name: game.exe, \"x\"",backfill=true 1796764445123456700'
        (ConvertTo-EventLogLine -Source EventLog -EventId 6008 -Level 4 -Channel System -TimeCreated (Get-Date) -Message $null) | Should -Match 'LevelText=Information,.*Message="",backfill=true \d+$'
    }
    It 'sends nothing on the first run, then only older-than-agent events after the last record' {
        $st = Join-Path $evDir 'state.json'
        @(& $sync -StatePath $st -AgentStart (Get-Date)) | Should -BeNullOrEmpty
        $s = Get-Content $st -Raw | ConvertFrom-Json
        $sys = [int64]$s.lastRecordId.System
        $sys | Should -BeGreaterThan 0
        # Pretend the last 3000 System records were never seen, with an agent that started now.
        $s.lastRecordId.System = [math]::Max(0, $sys - 3000); [IO.File]::WriteAllText($st, ($s | ConvertTo-Json))
        $lines = @(& $sync -StatePath $st -AgentStart (Get-Date))
        foreach ($l in $lines) { $l | Should -Match '^win_eventlog,Channel=(System|Application),EventID=\d+,Level=\d,LevelText=\w+,Source=(?:\\ |[^ ])+ Message=".*",backfill=true \d+$' }
        [int64](Get-Content $st -Raw | ConvertFrom-Json).lastRecordId.System | Should -BeGreaterOrEqual $sys
        # An agent that has been running since 2000 saw everything live: nothing to send.
        $s.lastRecordId.System = [math]::Max(0, $sys - 3000); [IO.File]::WriteAllText($st, ($s | ConvertTo-Json))
        @(& $sync -StatePath $st -AgentStart ([datetime]'2000-01-01')) | Should -BeNullOrEmpty
    }
    It 'matches the points Telegraf''s own win_eventlog input writes for the same events' {
        if (-not $script:Telegraf) { Set-ItResult -Skipped -Because 'no telegraf.exe (set WTF_TELEGRAF)'; return }
        $q = "<QueryList><Query Id=""0"" Path=""System""><Select Path=""System"">*[System[Provider[@Name='EventLog'] and (EventID=6005)]]</Select></Query></QueryList>"
        $out = Join-Path $evDir 'tg.txt'; $conf = Join-Path $evDir 'ev.conf'
        [IO.File]::WriteAllText($conf, "[agent]`n  omit_hostname = true`n  interval = `"1s`"`n  flush_interval = `"1s`"`n  precision = `"0s`"`n[[inputs.win_eventlog]]`n  locale = 1033`n  xpath_query = '''$q'''`n  from_beginning = true`n  only_first_line_of_message = true`n  timestamp_from_event = true`n  event_tags = [`"Source`", `"EventID`", `"Level`", `"LevelText`", `"Channel`"]`n  event_fields = [`"Message`"]`n[[outputs.file]]`n  files = ['$($out.Replace('\', '\\'))']`n  data_format = `"influx`"`n")
        $p = Start-Process $script:Telegraf -ArgumentList '--config', "`"$conf`"" -NoNewWindow -PassThru -RedirectStandardError (Join-Path $evDir 'e.txt') -RedirectStandardOutput (Join-Path $evDir 'o.txt')
        Start-Sleep -Seconds 6; if (-not $p.HasExited) { $p.Kill() }; $p.WaitForExit()
        $theirs = @(Get-Content $out | Where-Object { $_ -like 'win_eventlog*' } | Sort-Object)
        # Telegraf rounds every gathered metric (this input and inputs.exec alike) to the agent precision: 1 s here.
        $round = { param($l) if ($l -match '^(.*),backfill=true (\d+)$') { "$($Matches[1]) $([decimal]::Round([decimal]$Matches[2] / 1e9, [MidpointRounding]::AwayFromZero) * 1e9)" } }
        $ours = @(Get-WinEvent -FilterXml $q | ForEach-Object { & $round (ConvertTo-EventLogLine -Source $_.ProviderName -EventId $_.Id -Level $_.Level -Channel $_.LogName -TimeCreated $_.TimeCreated -Message $_.Message) } | Sort-Object)
        $theirs.Count | Should -BeGreaterThan 0
        (Compare-Object $theirs $ours | Select-Object -First 3 | Out-String) | Should -BeNullOrEmpty
    }
}
Describe 'Benchmark comparisons flag what makes them not comparable' {
    BeforeAll { Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Benchmark.psm1') -Force }
    It 'puts a different application first, then ambiguous and incomplete captures' {
        $b = [pscustomobject]@{ id = 'b'; name = 'Run'; results = [pscustomobject]@{ exact = $true; app = 'GameA'; capture_complete = $true } }
        $c = [pscustomobject]@{ id = 'c'; name = 'Run'; results = [pscustomobject]@{ exact = $true; app = 'GameB'; app_ambiguous = $true; capture_complete = $false; notes = 'x' } }
        $w = @(Get-BenchmarkComparisonWarning -Baseline $b -Candidate $c)
        $w[0] | Should -Match '^DIFFERENT APPLICATIONS: b measured GameA\.exe, c measured GameB\.exe'
        ($w -match 'Session c: the application was ambiguous').Count | Should -Be 1
        ($w -match 'Session c: the frame capture is incomplete').Count | Should -Be 1
        ($w -match 'Session b').Count | Should -Be 0
    }
    It 'says when one session has no FPS at all, and why' {
        $b = [pscustomobject]@{ id = 'old'; name = 'Run'; results = [pscustomobject]@{ exact = $false; app = 'G'; sampled_fps_avg = 90 } }
        $c = [pscustomobject]@{ id = 'new'; name = 'Run'; results = [pscustomobject]@{ exact = $false; sampled_fps_note = 'No sampled FPS: the PC''s sensors gave no game readings in this time.' } }
        $w = @(Get-BenchmarkComparisonWarning -Baseline $b -Candidate $c)
        ($w -match '^Session new has no FPS values \(No sampled FPS: the PC').Count | Should -Be 1
        ($w -match 'exact \(PresentMon\) FPS and the other only sampled').Count | Should -Be 0
    }
    It 'says nothing for two comparable sessions, and notes a session that records no application' {
        $r = { param($a) [pscustomobject]@{ id = 'x'; name = 'Run'; results = [pscustomobject]@{ exact = $true; app = $a; capture_complete = $true } } }
        @(Get-BenchmarkComparisonWarning -Baseline (& $r 'G') -Candidate (& $r 'G')).Count | Should -Be 0
        $old = [pscustomobject]@{ id = 'o'; name = 'Run'; results = [pscustomobject]@{ exact = $true } }
        @(Get-BenchmarkComparisonWarning -Baseline $old -Candidate (& $r 'G')) | Should -Match 'Only one session records which application'
    }
}

Describe 'Frame coverage counts every excluded frame' {
    BeforeAll { Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Benchmark.psm1') -Force }
    It 'reports the total time of excluded frames, not only the longest' {
        $s = Get-FrameTimeStats -FrameTimesMs (@(10.0) * 100 + @(1500.0, 1500.0, 2000.0)) -MaxFrameTimeMs 1000
        $s['excluded_max_ms'] | Should -Be 2000
        $s['excluded_total_ms'] | Should -Be 5000
    }
}

Describe 'Frame capture folder after a killed install' {
    BeforeAll {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Wtf.Common.psm1') -Force
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\FrameCapture.psm1') -Force
        function New-Copy([string]$Dir, [string]$Text) { $null = New-Item -ItemType Directory -Force -Path $Dir; [IO.File]::WriteAllText((Join-Path $Dir 'PresentMon.exe'), $Text) }
        function Get-Sha([string]$Text) { $h = [Security.Cryptography.SHA256]::Create(); -join ($h.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) | ForEach-Object { $_.ToString('X2') }) }
    }
    BeforeEach {
        $root = Join-Path ([IO.Path]::GetTempPath()) ("wtf-fcr-" + [guid]::NewGuid().ToString('N') + '\wintelefluxana')
        $null = New-Item -ItemType Directory -Force -Path $root
        $dir = Get-FrameCaptureDirectory -InstallRoot $root
        $old = [pscustomobject]@{ sha256 = (Get-Sha 'old copy') }
    }
    AfterEach { Remove-Item -LiteralPath (Split-Path -Parent $root) -Recurse -Force -ErrorAction SilentlyContinue }
    It 'killed after moving the committed copy aside and placing a new one: the committed copy is put back' {
        New-Copy "$dir.previous" 'old copy'; New-Copy $dir 'new copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed $old | Should -Match 'put back'
        [IO.File]::ReadAllText((Join-Path $dir 'PresentMon.exe')) | Should -Be 'old copy'
        Test-Path "$dir.previous" | Should -BeFalse
    }
    It 'killed after moving the committed copy aside, before placing a new one: put back' {
        New-Copy "$dir.previous" 'old copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed $old | Should -Match 'put back'
        [IO.File]::ReadAllText((Join-Path $dir 'PresentMon.exe')) | Should -Be 'old copy'
    }
    It 'killed after the manifest committed the new copy (before the rollback folder was deleted): the new copy stays' {
        New-Copy "$dir.previous" 'old copy'; New-Copy $dir 'new copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed ([pscustomobject]@{ sha256 = (Get-Sha 'new copy') }) | Should -Match 'recorded copy is in place'
        [IO.File]::ReadAllText((Join-Path $dir 'PresentMon.exe')) | Should -Be 'new copy'
        Test-Path "$dir.previous" | Should -BeFalse
    }
    It 'killed while setting it up for the first time (the manifest records none): both are removed' {
        New-Copy $dir 'new copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed $null | Should -Match 'records none'
        Test-Path $dir | Should -BeFalse
    }
    It 'killed after a committed removal (the manifest records none): the rollback folder is deleted' {
        New-Copy "$dir.previous" 'old copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed $null | Should -Match 'records none'
        Test-Path "$dir.previous" | Should -BeFalse; Test-Path $dir | Should -BeFalse
    }
    It 'nothing left over: nothing done' {
        New-Copy $dir 'old copy'
        Repair-FrameCaptureFolder -InstallRoot $root -Committed $old | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((Join-Path $dir 'PresentMon.exe')) | Should -Be 'old copy'
    }
}
Describe 'Frame capture storage budget' {
    BeforeAll {
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\Wtf.Common.psm1') -Force
        Import-Module (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\scripts\FrameCapture.psm1') -Force
    }
    It 'stops a capture past its size budget or below the free-space floor, and not otherwise' {
        Get-CaptureStopReason -CsvBytes 5MB -MaxBytes 4MB -FreeBytes 50GB | Should -Match 'size budget \(4 MB\)'
        Get-CaptureStopReason -CsvBytes 1MB -MaxBytes 4MB -FreeBytes 500MB | Should -Match 'free space dropped below 1 GB \(500 MB left\)'
        Get-CaptureStopReason -CsvBytes 1MB -MaxBytes 4MB -FreeBytes 50GB | Should -BeNullOrEmpty
    }
    It 'keeps the newest captures within the count and the total size (the newest always)' {
        $root = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ("wtf-caps-" + [guid]::NewGuid().ToString('N'))) | ForEach-Object FullName
        try {
            foreach ($i in 1..5) {
                $d = New-Item -ItemType Directory -Path (Join-Path $root ("2026120$i-100000-run")) | ForEach-Object FullName
                [IO.File]::WriteAllBytes((Join-Path $d 'presentmon.csv'), (New-Object byte[] (3MB)))
            }
            $null = New-Item -ItemType Directory -Path (Join-Path $root 'not-a-session')
            Remove-OldBenchmarkCapture -Root $root -Keep 4 -MaxTotalBytes 7MB
            @(Get-ChildItem $root -Directory | ForEach-Object Name | Sort-Object) | Should -Be @('20261204-100000-run', '20261205-100000-run', 'not-a-session')
            Remove-OldBenchmarkCapture -Root $root -Keep 4 -MaxTotalBytes 1MB          # the newest stays, whatever its size
            @(Get-ChildItem $root -Directory | ForEach-Object Name | Sort-Object) | Should -Be @('20261205-100000-run', 'not-a-session')
        } finally { Remove-Item -LiteralPath $root -Recurse -Force }
    }
    It 'the watcher ends only the recorded process, saves why, and says nothing when it ends by itself' {
        $dir = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ("wtf-watch-" + [guid]::NewGuid().ToString('N'))) | ForEach-Object FullName
        try {
            # A stand-in for the capture's PresentMon: a copy of ping.exe at the capture's program path.
            $cap = [pscustomobject]@{ Directory = $dir; Exe = (Join-Path $dir 'PresentMon.exe'); Csv = (Join-Path $dir 'presentmon.csv'); SessionName = 'wtf_test' }
            Copy-Item (Join-Path $env:WINDIR 'System32\PING.EXE') $cap.Exe
            $p = Start-Process $cap.Exe -ArgumentList '-n', '60', '127.0.0.1' -PassThru -WindowStyle Hidden
            $rec = [pscustomobject]@{ pid = $p.Id; startUtc = $p.StartTime.ToUniversalTime().ToString('o'); maxSeconds = 60 }
            [IO.File]::WriteAllBytes($cap.Csv, (New-Object byte[] (2MB)))
            $r = Invoke-BenchmarkCaptureWatch -Capture $cap -Record $rec -MaxBytes 1MB -IntervalSeconds 1 -FreeBytes 50GB 3>$null
            $r | Should -Match 'size budget'
            $p.WaitForExit(5000) | Should -BeTrue
            (Read-BenchmarkCaptureStop -Capture $cap).reason | Should -Be $r
            # A process that is not the recorded one (another start time) is left alone; nothing to watch then.
            $q = Start-Process $cap.Exe -ArgumentList '-n', '30', '127.0.0.1' -PassThru -WindowStyle Hidden
            Remove-Item (Join-Path $dir 'stopped.json')
            $other = [pscustomobject]@{ pid = $q.Id; startUtc = $q.StartTime.AddMinutes(-5).ToUniversalTime().ToString('o'); maxSeconds = 60 }
            Invoke-BenchmarkCaptureWatch -Capture $cap -Record $other -MaxBytes 1MB -IntervalSeconds 1 -FreeBytes 50GB | Should -BeNullOrEmpty
            $q.HasExited | Should -BeFalse
            Read-BenchmarkCaptureStop -Capture $cap | Should -BeNullOrEmpty
            Stop-Process -Id $q.Id -Force
        } finally { Get-Process -Name PresentMon -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$dir*" } | Stop-Process -Force; Start-Sleep -Milliseconds 300; Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
