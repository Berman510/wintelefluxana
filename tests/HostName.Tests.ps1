# InfluxDB tags are case-sensitive: what writes or queries the host tag must spell this PC's name as Telegraf does.
# Get-WtfHostName is replaced by a made-up name here, and InfluxDB by mocks: nothing is read from or written to a real one.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $script:Repo 'src\scripts'
    foreach ($m in 'Influx', 'HardwareProfile', 'Wtf.Common', 'ConfigSnapshot', 'FrameCapture', 'Benchmark', 'Tray', 'Diagnostics', 'Incident') { Import-Module (Join-Path $script:Scripts "$m.psm1") -Force }
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Dir = New-TestDirectory 'hostname'
    # The Windows machine name: what releases up to 2.1.1 stored (at most 15 characters, usually in capitals, though
    # not on every PC: the CI runners have it in lowercase).
    $script:Machine = [Environment]::MachineName
    # Stands in for Get-WtfHostName everywhere, also inside a module that a script under test loads again with -Force
    # (a Mock would be lost with the old module): an alias goes before a function of the same name.
    $script:Pretend = {
        param([string]$Name)
        Set-Item -Path function:global:Get-PretendedHostName -Value ([scriptblock]::Create("'$Name'"))
        Set-Alias -Name Get-WtfHostName -Value Get-PretendedHostName -Scope Global
    }
    $script:StopPretending = { Remove-Item -LiteralPath alias:Get-WtfHostName, function:Get-PretendedHostName -ErrorAction SilentlyContinue }
}
AfterAll { & $script:StopPretending; Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'The name of this PC (Get-WtfHostName)' {
    It 'asks the next source when one fails or says nothing' {
        Get-WtfHostName -Source { throw 'no' }, { '' }, { 'Gaming-Pc' }, { 'other' } | Should -BeExactly 'Gaming-Pc'
    }
    It 'is exactly what Telegraf writes in the host tag' -Skip:(-not $(Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force; Get-TestTelegraf)) {
        $m = @(Invoke-TelegrafOnce -Telegraf (Get-TestTelegraf) -ConfigBody "[agent]`n  hostname = `"`"`n  omit_hostname = false`n[[inputs.internal]]`n" -Dir (New-TestDirectory 'hostname-tg'))
        @($m | ForEach-Object { $_.tags.host } | Select-Object -Unique) | Should -BeExactly (Get-WtfHostName)
    }
    It 'is the name chosen in setup when there is one, from a record that everybody can read and only administrators change' {
        $src = [IO.File]::ReadAllText((Join-Path $Repo 'src\scripts\Wtf.Common.psm1'))
        $src | Should -Match "(?m)^\`$script:PcRegistryHive = 'LocalMachine'"
        $src | Should -Match "(?m)^\`$script:PcRegistryKey = 'SOFTWARE\\wintelefluxana\\Pc'"
        $test = "Software\wintelefluxana-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $m = Get-Module Wtf.Common
        $system = Get-WtfSystemName
        try {
            & $m { param($k) $script:PcRegistryHive = 'CurrentUser'; $script:PcRegistryKey = $k } $test
            Get-WtfChosenName | Should -BeExactly ''
            Get-WtfHostName | Should -BeExactly $system
            Get-WtfOwnName | Should -Not -Contain 'deck-7f3a'
            Set-WtfChosenName 'deck-7f3a'
            Get-WtfHostName | Should -BeExactly 'deck-7f3a'
            Get-WtfSystemName | Should -BeExactly $system
            Get-WtfOwnName | Should -Contain 'deck-7f3a'; Get-WtfOwnName | Should -Contain $system
            # What was recorded before the name was chosen keeps its name: nothing is moved.
            Resolve-WtfHostName 'DECK-7F3A' | Should -BeExactly 'deck-7f3a'
            Resolve-WtfHostName $Machine | Should -BeExactly $system
            Resolve-WtfHostName 'Other-PC' | Should -BeExactly 'Other-PC'
            { Set-WtfChosenName 'a,b' } | Should -Throw '*letters, digits*'
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($test); $k.SetValue('Name', "a`nb"); $k.Dispose()
            Get-WtfHostName | Should -BeExactly $system
            Set-WtfChosenName ''; Set-WtfChosenName ''
            [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($test) | Should -BeNullOrEmpty
            # Next to it: the ID of an install that failed after it registered this PC. Each goes without the other.
            $id = '1f0e6c1a-5a51-4c7e-9a10-3b1f5b0c2d4e'
            Get-WtfPendingPc | Should -BeNullOrEmpty
            Set-WtfPendingPc -Id $id -Name 'PC_'; Set-WtfChosenName 'deck-7f3a'; Set-WtfChosenName ''
            (Get-WtfPendingPc).Id | Should -BeExactly $id; (Get-WtfPendingPc).Name | Should -BeExactly 'PC_'; Get-WtfHostName | Should -BeExactly $system
            Set-WtfChosenName 'deck-7f3a'; Set-WtfPendingPc; Get-WtfPendingPc | Should -BeNullOrEmpty; Get-WtfChosenName | Should -BeExactly 'deck-7f3a'
            Set-WtfChosenName ''; Set-WtfPendingPc
            [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($test) | Should -BeNullOrEmpty
            { Set-WtfPendingPc -Id 'x' -Name 'PC' } | Should -Throw '*ID*'
            $k = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($test); $k.SetValue('PendingId', "$id`n"); $k.SetValue('PendingName', 'PC'); $k.Dispose()
            Get-WtfPendingPc | Should -BeNullOrEmpty -Because 'that is no ID'
        } finally {
            [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($test, $false)
            & $m { $script:PcRegistryHive = 'LocalMachine'; $script:PcRegistryKey = 'SOFTWARE\wintelefluxana\Pc' }
        }
    }
    It 'takes a stored name of this PC, in any spelling, for this PC; another PC keeps its own' {
        & $Pretend 'Gaming-Pc'
        foreach ($n in 'GAMING-PC', 'gaming-pc', 'Gaming-Pc', $Machine) { Resolve-WtfHostName $n | Should -BeExactly 'Gaming-Pc' -Because $n }
        Resolve-WtfHostName 'Other-PC' | Should -BeExactly 'Other-PC'
        & $StopPretending
    }
}

Describe 'Benchmarks under the host tag' {
    BeforeAll {
        $script:Id = '20261208-200000-run'
        $script:Read = { Get-Content -LiteralPath (Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$($script:Id)\session.json") -Raw -Encoding UTF8 | ConvertFrom-Json }
        $script:Plant = {
            param([string]$HostName, [string]$Status = 'running')
            $begin = [datetime]::UtcNow.AddSeconds(-300)
            $s = [ordered]@{ schemaVersion = 3; id = $script:Id; name = 'Run'; notes = ''; host = $HostName; game = $null; status = $Status; start = $begin.ToString('o'); end = $null
                capture = $null; config = $null; results = $null; influx = $true; synced = $false; startSent = $true }
            if ($Status -ne 'running') { $s.end = $begin.AddSeconds(100).ToString('o'); $s.results = @{ fps_avg = 90 } }
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT $script:Id)
            [IO.File]::WriteAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$($script:Id)\session.json"), ($s | ConvertTo-Json -Depth 5))
        }
    }
    BeforeEach {
        $script:Work = Join-Path $script:Dir ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Work 'benchmarks'
        $null = New-Item -ItemType Directory -Path $env:WINTELEFLUXANA_BENCHMARK_ROOT
        $theCap = [pscustomobject]@{ Directory = (Join-Path $Work 'capture'); Exe = ''; Csv = (Join-Path $Work 'capture\presentmon.csv'); Record = ''; SessionName = 'x' }
        $theRoot = $env:WINTELEFLUXANA_BENCHMARK_ROOT
        # What the mocks saw. A table, not $script: variables: inside a script under test those are the script's own.
        $script:Seen = @{ Queried = $null; Sent = $null; Lines = @() }; $wtfSeen = $script:Seen
        & $Pretend 'Gaming-Pc'
        Mock Initialize-BenchmarkStore { $theRoot }
        Mock Get-BenchmarkReadRoot { $theRoot }
        Mock Get-BenchmarkCapture { $theCap }
        Mock Test-WtfElevated { $true }
        Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = (Get-Date).AddDays(-3) } }
        Mock Get-ConfigSnapshot { @{} }
        Mock Read-WtfManifest { }
        Mock Out-Host { }
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }
        Mock Write-WtfPoint { $wtfSeen.Lines += @($Lines) }
        Mock Get-BenchmarkResult { $wtfSeen.Queried = "$($Session.host)"; [pscustomobject]@{ Results = [ordered]@{ exact = $false }; Window = @{ kind = 'session' } } }
        Mock Send-BenchmarkResult { $wtfSeen.Sent = "$($Session.host)" }
    }
    AfterEach { & $StopPretending; Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue }

    It 'starts a session, and marks its start, under that name' {
        & (Join-Path $Scripts 'Start-Benchmark.ps1') -Name 'Run' -NoCapture 6>$null 3>$null
        $file = @(Get-ChildItem -LiteralPath $env:WINTELEFLUXANA_BENCHMARK_ROOT -Recurse -Filter session.json)[0]
        (Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json).host | Should -BeExactly 'Gaming-Pc'
        $Seen.Lines[0] | Should -MatchExactly '^wtf_benchmark,.*host=Gaming-Pc,'
    }
    It 'stops a session stored under the machine name, asking and sending under the host tag' {
        & $Plant $Machine
        & (Join-Path $Scripts 'Stop-Benchmark.ps1') -Id $Id 6>$null 3>$null
        $Seen.Queried | Should -BeExactly 'Gaming-Pc'; $Seen.Sent | Should -BeExactly 'Gaming-Pc'
        (& $Read).host | Should -BeExactly 'Gaming-Pc'; (& $Read).status | Should -Be 'completed'
    }
    It 'sends a stored result again under the host tag' {
        & $Plant 'GAMING-PC' 'completed'
        & (Join-Path $Scripts 'Stop-Benchmark.ps1') -Id $Id -Resync 6>$null
        $Seen.Sent | Should -BeExactly 'Gaming-Pc'; (& $Read).host | Should -BeExactly 'Gaming-Pc'
    }
    It 'measures an old session again under the host tag, although its capture folder notes the old name' {
        & $Plant $Machine 'completed'
        $null = New-Item -ItemType Directory -Path (Join-Path $Work 'capture')
        [IO.File]::WriteAllText((Join-Path $Work 'capture\presentmon.csv'), 'x')
        $old = (& $Read)
        $was = [pscustomobject]@{ name = 'Run'; host = $Machine; status = 'completed'; start = $old.start; end = $old.end; restartedAt = $null; endedBy = '' }
        Mock Read-BenchmarkCaptureRecord { [pscustomobject]@{ id = '20261208-200000-run'; game = 'Game'; maxSeconds = 7200 } }
        Mock Read-BenchmarkCaptureEnd { $was }
        Mock Read-BenchmarkCaptureStop { }
        Mock Get-ProtectedFolderProblem { }
        Mock Measure-BenchmarkCapture { [pscustomobject]@{ Exact = $true; Candidates = @() } }
        & (Join-Path $Scripts 'Stop-Benchmark.ps1') -Id $Id -App 'Game' 6>$null 3>$null
        $Seen.Queried | Should -BeExactly 'Gaming-Pc'; $Seen.Sent | Should -BeExactly 'Gaming-Pc'
    }
    It 'leaves a session of another PC under its own name' {
        & $Plant 'Other-PC' 'completed'
        & (Join-Path $Scripts 'Stop-Benchmark.ps1') -Id $Id -Resync 6>$null
        $Seen.Sent | Should -BeExactly 'Other-PC'
    }
    It 'takes a session under either name of this PC as this PC''s' {
        $s = [pscustomobject]@{ schemaVersion = 3; id = '20261208-200000-run'; name = 'Run'; host = 'GAMING-PC-IN-TH'; status = 'running'; start = '2026-12-08T20:00:00Z'; end = $null; results = $null }
        $names = 'Gaming-Pc-In-The-Study', 'GAMING-PC-IN-TH'      # Windows cuts the machine name at 15 characters
        Get-BenchmarkSessionProblem -Session $s -HostName $names | Should -BeNullOrEmpty
        $s.host = 'gaming-pc-in-the-study'; Get-BenchmarkSessionProblem -Session $s -HostName $names | Should -BeNullOrEmpty
        $s.host = 'Other-PC'; Get-BenchmarkSessionProblem -Session $s -HostName $names | Should -Match 'another PC'
    }
}

Describe 'Notes, reports, exports and checks under the host tag' {
    BeforeEach {
        $script:Seen = @{ Lines = @(); Queries = @(); AskedFor = $null }; $wtfSeen = $script:Seen
        & $Pretend 'Gaming-Pc'
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 1; Headers = @{} } }
        Mock Write-WtfPoint { $wtfSeen.Lines += @($Lines) }
        Mock Invoke-WtfQuery { $wtfSeen.Queries += $Query; [pscustomobject]@{ statement_id = 0 } }
        Mock Read-WtfManifest { }
    }
    AfterEach { & $StopPretending }

    It 'Add-Annotation.ps1 marks this PC, or the one it is told' {
        & (Join-Path $Scripts 'Add-Annotation.ps1') 'note' 6>$null
        $Seen.Lines[0] | Should -MatchExactly ',host=Gaming-Pc,'
        & (Join-Path $Scripts 'Add-Annotation.ps1') 'note' -HostName 'Other-PC' 6>$null
        $Seen.Lines[1] | Should -MatchExactly ',host=Other-PC,'
    }
    It 'Watch-ConfigChanges.ps1, run by hand, marks this PC' {
        Mock Get-ConfigSnapshot { [ordered]@{} }
        Mock Get-ProgramSnapshot { [ordered]@{} }
        Mock Get-WindowsUpdateChange { }
        Mock Compare-ConfigSnapshot { [pscustomobject]@{ Kind = 'changed'; Category = 'software'; Label = 'Thing'; Old = '1'; New = '2' } }
        $state = Join-Path $Dir 'config-state.json'
        [IO.File]::WriteAllText($state, '{ "schemaVersion": 1, "snapshot": { "a": 1 } }')
        & (Join-Path $Scripts 'Watch-ConfigChanges.ps1') -StatePath $state 6>$null
        $Seen.Lines[0] | Should -MatchExactly '^wtf_annotation,host=Gaming-Pc,'
    }
    It 'Get-IncidentReport.ps1 asks for this PC, and for the notes it stored under the machine name' {
        & (Join-Path $Scripts 'Get-IncidentReport.ps1') -Start '2026-12-08T12:00:00Z' -End '2026-12-08T12:10:00Z' -OutDir (Join-Path $Dir 'report') -IntervalSeconds 10 6>$null | Out-Null
        $telemetry = @($Seen.Queries | Where-Object { $_ -match '"host" = ' -and $_ -notmatch 'wtf_annotation' })
        $telemetry.Count | Should -BeGreaterThan 3
        @($telemetry | Where-Object { $_ -cnotmatch '"host" = ''Gaming-Pc''' }) | Should -BeNullOrEmpty
        $changes = @($Seen.Queries | Where-Object { $_ -match 'wtf_annotation' })[0]
        $changes | Should -MatchExactly ([regex]::Escape("(""host"" = 'Gaming-Pc' OR ""host"" = '$Machine') AND time >="))
    }
    It 'Export-Diagnostics.ps1 exports this PC' {
        $theWork = Join-Path $Dir 'export'; $null = New-Item -ItemType Directory -Force -Path $theWork
        Mock Enter-DiagnosticsLock { [pscustomobject]@{} | Add-Member ScriptMethod ReleaseMutex { } -PassThru | Add-Member ScriptMethod Dispose { } -PassThru }
        Mock Initialize-DiagnosticsStore { [pscustomobject]@{ Root = $theWork; Work = $theWork; Exports = $theWork } }
        Mock Get-FreeByte { [long]1TB }
        Mock New-DiagnosticsWorkFolder { Join-Path $theWork 'none' }
        Mock Get-DiagnosticsIdentity { $wtfSeen.AskedFor = $HostName; throw 'far enough' }
        { & (Join-Path $Scripts 'Export-Diagnostics.ps1') -Start (Get-Date).AddMinutes(-10) -End (Get-Date) -DataRoot $theWork 6>$null } | Should -Throw '*far enough*'
        $Seen.AskedFor | Should -BeExactly 'Gaming-Pc'
    }
}

Describe 'Modules under the host tag' {
    AfterEach { & $StopPretending }
    It 'a connection says which host it is' {
        Import-Module (Join-Path $Scripts 'Influx.psm1') -Force
        & $Pretend 'Gaming-Pc'
        (Connect-WtfInflux -InfluxUrl 'http://127.0.0.1:1' -InfluxVersion 1 -Password (New-Object Security.SecureString) -DataRoot (Join-Path $Dir 'no-install')).Host | Should -BeExactly 'Gaming-Pc'
    }
    It 'a diagnostics export knows the host tag among the names it must not keep' {
        Import-Module (Join-Path $Scripts 'Diagnostics.psm1') -Force
        & $Pretend 'Gaming-Pc-In-The-Study'
        @((Get-DiagnosticsIdentity -HostName 'Other-PC' -DataRoot (Join-Path $Dir 'no-install')).Known | ForEach-Object { $_.Value }) | Should -Contain 'Gaming-Pc-In-The-Study'
    }
    It 'no script takes the host tag from the Windows machine name, or reads it in a way of its own' {
        $files = @(Get-ChildItem -LiteralPath (Join-Path $Repo 'src') -Recurse -Include *.ps1, *.psm1)
        $found = @($files | Select-String -Pattern '(hostname\s*=|-HostName\s|\bhost\s*=|\$pc(Host)?\s*=|\$hostTag\s*=)[^#]*(COMPUTERNAME|MachineName|GetHostName)' |
                Where-Object { $_.Line -notmatch 'Get-WtfHostName' } | ForEach-Object { "$($_.Filename):$($_.LineNumber): $($_.Line.Trim())" })
        $found | Should -BeNullOrEmpty
    }
}

Describe 'After an upgrade from 2.1.1, on a PC with a lowercase letter in its name' {
    BeforeAll {
        $script:Ids = '20261201-200000-old', '20261202-200000-older'
        $script:File = { param([string]$Id) Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json" }
    }
    BeforeEach {
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Dir ([guid]::NewGuid().ToString('N').Substring(0, 8))
        # Two finished sessions as 2.1.1 stored them: in InfluxDB already, under the machine name in capitals.
        foreach ($id in $Ids) {
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent (& $File $id))
            [IO.File]::WriteAllText((& $File $id), ([ordered]@{ schemaVersion = 3; id = $id; name = 'Run'; notes = ''; host = 'GAMING-PC'; game = $null; status = 'completed'
                        start = '2026-12-01T20:00:00Z'; end = '2026-12-01T20:05:00Z'; capture = $null; config = $null; results = @{ fps_avg = 90 }; influx = $true; synced = $true; startSent = $true } | ConvertTo-Json -Depth 5))
        }
        $script:Before = @($Ids | ForEach-Object { [IO.File]::ReadAllText((& $File $_)) })
        $theRoot = $env:WINTELEFLUXANA_BENCHMARK_ROOT
        & $Pretend 'Gaming-Pc'
        # Benchmark.psm1 writes and asks from inside the module: stand-ins that reach there, so that the real points are seen.
        $script:Seen = @{ Lines = @(); Queries = @() }; $wtfSeen = $script:Seen
        Set-Item -Path function:global:Write-PretendedPoint -Value ({ param($Connection, $Lines) $wtfSeen.Lines += @($Lines) }.GetNewClosure())
        Set-Item -Path function:global:Invoke-PretendedQuery -Value ({ param($Connection, $Query, [switch]$Post) $wtfSeen.Queries += $Query; [pscustomobject]@{ statement_id = 0 } }.GetNewClosure())
        Set-Alias -Name Write-WtfPoint -Value Write-PretendedPoint -Scope Global
        Set-Alias -Name Invoke-WtfQuery -Value Invoke-PretendedQuery -Scope Global
        Mock Initialize-BenchmarkStore { $theRoot }
        Mock Get-BenchmarkReadRoot { $theRoot }
        Mock Test-WtfElevated { $true }
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }
    }
    AfterEach {
        & $StopPretending
        Remove-Item -LiteralPath alias:Write-WtfPoint, alias:Invoke-WtfQuery, function:Write-PretendedPoint, function:Invoke-PretendedQuery -ErrorAction SilentlyContinue
        Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue
    }

    It 'lists the old sessions, and sends and rewrites nothing by itself' {
        $shown = & (Join-Path $Scripts 'Get-Benchmark.ps1') | Out-String -Width 300
        foreach ($id in $Ids) { $shown | Should -Match $id }
        $Seen.Lines | Should -BeNullOrEmpty
        $Seen.Queries | Should -BeNullOrEmpty
        @($Ids | ForEach-Object { [IO.File]::ReadAllText((& $File $_)) }) | Should -BeExactly $Before
    }
    It 'adds the row and the range under the host tag for the session that -Resync names, and nothing else' {
        & (Join-Path $Scripts 'Stop-Benchmark.ps1') -Id $Ids[0] -Resync 6>$null
        $Seen.Lines.Count | Should -Be 2
        $Seen.Lines[0] | Should -MatchExactly '^wtf_benchmark,.*host=Gaming-Pc,session=20261201-200000-old,status=completed '
        $Seen.Lines[1] | Should -MatchExactly '^wtf_benchmark_span,.*host=Gaming-Pc,session=20261201-200000-old,'
        # What is stored under the old name is neither deleted nor changed, and the other session stays as it is.
        @($Seen.Queries | Where-Object { $_ -cmatch 'GAMING-PC|^DELETE' }) | Should -BeNullOrEmpty
        [IO.File]::ReadAllText((& $File $Ids[1])) | Should -BeExactly $Before[1]
    }
}

# A name in capitals is spelled the same by Windows and by Telegraf. Where the two spellings are the same, everything
# is as before: these pass with 2.1.1's scripts too. (This PC's machine name stands for both, in whatever case it is.)
Describe 'On a PC whose name is all capitals' {
    BeforeEach {
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Dir ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Path $env:WINTELEFLUXANA_BENCHMARK_ROOT
        $theRoot = $env:WINTELEFLUXANA_BENCHMARK_ROOT
        $script:Seen = @{ Lines = @(); Queries = @() }; $wtfSeen = $script:Seen
        & $Pretend $Machine                  # Telegraf's spelling is the machine name's
        Mock Initialize-BenchmarkStore { $theRoot }
        Mock Get-ConfigSnapshot { @{} }
        Mock Read-WtfManifest { }
        Mock Out-Host { }
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 1; Headers = @{} } }
        Mock Write-WtfPoint { $wtfSeen.Lines += @($Lines) }
        Mock Invoke-WtfQuery { $wtfSeen.Queries += $Query; [pscustomobject]@{ statement_id = 0 } }
    }
    AfterEach { & $StopPretending; Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue }

    It 'keeps the capitals, for this PC and for its stored sessions' {
        & $StopPretending                   # the real one first
        Get-WtfHostName -Source { 'GAMING-PC' } | Should -BeExactly 'GAMING-PC'
        & $Pretend 'GAMING-PC'
        Resolve-WtfHostName 'GAMING-PC' | Should -BeExactly 'GAMING-PC'
        Resolve-WtfHostName 'Other-PC' | Should -BeExactly 'Other-PC'
    }
    It 'starts a benchmark and writes a note under that name' {
        & (Join-Path $Scripts 'Start-Benchmark.ps1') -Name 'Run' -NoCapture 6>$null 3>$null
        & (Join-Path $Scripts 'Add-Annotation.ps1') 'note' 6>$null
        $Seen.Lines.Count | Should -Be 2
        foreach ($line in $Seen.Lines) { $line | Should -MatchExactly ",host=$Machine," }
    }
    It 'reports on that name only' {
        & (Join-Path $Scripts 'Get-IncidentReport.ps1') -Start '2026-12-08T12:00:00Z' -End '2026-12-08T12:10:00Z' -OutDir (Join-Path $Dir 'report-capitals') -IntervalSeconds 10 6>$null | Out-Null
        $asked = @($Seen.Queries | Where-Object { $_ -match '"host" = ' })
        $asked.Count | Should -BeGreaterThan 3
        @($asked | Where-Object { $_ -cnotmatch [regex]::Escape("""host"" = '$Machine'") -or $_ -match ' OR "host"' }) | Should -BeNullOrEmpty
    }
}
