# InfluxDB tags are case-sensitive: what writes or queries the host tag must spell this PC's name as Telegraf does.
# Get-WtfHostName is replaced by a made-up name here, and InfluxDB by mocks: nothing is read from or written to a real one.
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    $script:Scripts = Join-Path $script:Repo 'src\scripts'
    foreach ($m in 'Influx', 'HardwareProfile', 'Wtf.Common', 'ConfigSnapshot', 'FrameCapture', 'Benchmark', 'Tray', 'Diagnostics', 'Incident') { Import-Module (Join-Path $script:Scripts "$m.psm1") -Force }
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Dir = New-TestDirectory 'hostname'
    # The Windows machine name: what releases up to 2.1.1 stored (capitals, at most 15 characters).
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
