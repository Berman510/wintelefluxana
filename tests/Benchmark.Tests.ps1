# Unit tests for what a benchmark measures: which recorded program, over which time, and how a result is replaced
# (no admin, no network, no PresentMon: made-up captures).
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    foreach ($m in 'Influx', 'HardwareProfile', 'Wtf.Common', 'FrameCapture', 'Benchmark') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $script:Dir = New-TestDirectory 'bench'
    $script:Ex = @(Get-DefaultPresentMonExclude) -join '|'
    $script:T0 = [datetime]::new(2026, 12, 8, 20, 0, 0, [DateTimeKind]::Utc)
    # A performance counter of 10 MHz that stood at 5000 s when the capture began.
    $script:Qpc0 = 50000000000
    $script:Record = [pscustomobject]@{ id = '20261208-200000-run'; pid = 4242; startUtc = $T0.ToString('o'); game = ''; maxSeconds = 7200
        clock = [pscustomobject]@{ utc = $T0.ToString('o'); qpc = $Qpc0; frequency = 10000000 } }
    # Each program: name, process id, second it starts and stops drawing, frames per second. The columns PresentMon 2.6.1 writes, in time order.
    $script:Capture = {
        param([string]$Name, [object[]]$Programs, [ValidateSet('qpc', 'ms', 'none')][string]$Clock = 'qpc')
        $rows = foreach ($p in $Programs) {
            $n = [int](($p[3] - $p[2]) * $p[4]); $gap = 1000.0 / $p[4]
            for ($i = 0; $i -lt $n; $i++) { [pscustomobject]@{ At = $p[2] + $i / [double]$p[4]; Row = @("$($p[0]).exe", $p[1], "0x$($p[1])", $(if ($i) { $gap } else { 0 })) } }
        }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        $lines = New-Object System.Collections.Generic.List[string]
        $time = @{ qpc = ',TimeInQPC'; ms = ',TimeInMs'; none = '' }[$Clock]
        $lines.Add("Application,ProcessID,SwapChainAddress,PresentRuntime,SyncInterval,PresentFlags,AllowsTearing,PresentMode$time,MsBetweenSimulationStart,MsBetweenPresents,MsBetweenDisplayChange")
        foreach ($r in ($rows | Sort-Object At)) {
            $t = switch ($Clock) { 'qpc' { ',' + [long]($script:Qpc0 + $r.At * 10000000) } 'ms' { ',' + ($r.At * 1000).ToString('F4', $inv) } default { '' } }
            $lines.Add(($r.Row[0..2] -join ',') + ",DXGI,0,0,1,Hardware: Independent Flip$t,NA," + ([double]$r.Row[3]).ToString('F4', $inv) + ',NA')
        }
        $f = Join-Path $script:Dir "$Name.csv"; [IO.File]::WriteAllLines($f, $lines); $f
    }
    $script:Measure = {
        param([string]$Path, [string]$Game, [string]$App, [int]$Seconds = 300, $Record = $script:Record, [string]$StopReason, [string]$EndedBy)
        Measure-BenchmarkCapture -Path $Path -Record $Record -Game $Game -App $App -ExcludePattern $script:Ex -Start $script:T0 -End $script:T0.AddSeconds($Seconds) -StopReason $StopReason -EndedBy $EndedBy
    }
    # 3DMark: the launcher draws its menu before and after, the test opens by itself at 60 s.
    $script:ThreeDMark = & $Capture '3dmark' @(, @('3DMark', 10, 0, 58, 30) + , @('3DMarkTimeSpy', 20, 60, 160, 90) + , @('3DMark', 10, 165, 200, 30))
}
AfterAll { Remove-Item -LiteralPath $script:Dir -Recurse -Force -ErrorAction SilentlyContinue }

Describe 'Which recorded program a benchmark measures' {
    It 'finds a test that opened later without being told, as with 3DMark' {
        $m = & $Measure $ThreeDMark
        $m.App | Should -Be '3DMarkTimeSpy'; $m.Source | Should -Be 'capture'; $m.Exact | Should -BeTrue
        $m.Results['frames'] | Should -Be 8999 -Because 'the first frame has no time since another'
        $m.Results['fps_avg'] | Should -Be 90
        $m.Results['capture_complete'] | Should -BeTrue -Because 'the time in menus is not missing from the capture'
    }
    It 'measures the test when its launcher was named, and says so' {
        $m = & $Measure $ThreeDMark '3DMark'
        $m.App | Should -Be '3DMarkTimeSpy'; $m.Source | Should -Be 'capture'
        $m.Notes -join '; ' | Should -Match '^3DMark\.exe was named, but drew only 2790 frames, .*: measured 3DMarkTimeSpy\.exe instead \(9000 frames\)'
    }
    It 'measures the test when the launcher kept a blinking cursor or a clock on screen behind it' {
        $f = & $Capture 'cursor' @(, @('3DMark', 10, 0, 58, 30) + , @('3DMark', 10, 58, 160, 2) + , @('3DMarkTimeSpy', 20, 60, 160, 90))
        (& $Measure $f '3DMark').App | Should -Be '3DMarkTimeSpy'
    }
    It 'measures what drew when the named program drew nothing at all' {
        $f = & $Capture 'none-named' @(, @('Game', 20, 5, 100, 60))
        $m = & $Measure $f 'Launcher'
        $m.App | Should -Be 'Game'; $m.Notes -join '; ' | Should -Match '^Launcher\.exe was named, but drew no frames: measured Game\.exe instead'
    }
    It 'keeps a slow game that was named next to a busy background program' {
        $f = & $Capture 'slow' @(, @('SlowGame', 10, 10, 250, 12) + , @('Wallpaper', 20, 0, 300, 144))
        $m = & $Measure $f 'SlowGame'
        $m.App | Should -Be 'SlowGame'; $m.Source | Should -Be 'named'; $m.Results['fps_avg'] | Should -Be 12
        $m.Notes -join '; ' | Should -Match 'measured SlowGame\.exe as named; Wallpaper\.exe drew more frames \(43200 vs 2880\)'
    }
    It 'keeps it when the background program started during the game' {
        $f = & $Capture 'slow-later' @(, @('SlowGame', 10, 0, 250, 12) + , @('Overlay', 20, 30, 250, 144))
        (& $Measure $f 'SlowGame').App | Should -Be 'SlowGame'
    }
    It 'keeps it after a busy launcher that is on no list' {
        $f = & $Capture 'busy-launcher' @(, @('FancyLauncher', 10, 0, 60, 144) + , @('SlowGame', 20, 62, 150, 15))
        (& $Measure $f 'SlowGame').App | Should -Be 'SlowGame'
    }
    It 'keeps it when something busy was open for a moment after it' {
        $f = & $Capture 'after' @(, @('SlowGame', 10, 0, 240, 12) + , @('Viewer', 20, 245, 295, 144))
        (& $Measure $f 'SlowGame').App | Should -Be 'SlowGame'
    }
    It 'keeps a named game that drew more than what came after it' {
        $f = & $Capture 'enough' @(, @('Game', 10, 0, 100, 60) + , @('Next', 20, 102, 200, 90))
        (& $Measure $f 'Game').App | Should -Be 'Game' -Because 'less than twice the frames is not far more'
    }
    It 'measures a named program that is on the exclude list, and never finds one by itself' {
        $f = & $Capture 'excluded' @(, @('steam', 10, 0, 100, 60) + , @('Tool', 20, 0, 100, 10))
        $script:Ex | Should -Match 'steam'
        (& $Measure $f 'steam').App | Should -Be 'steam'
        (& $Measure $f).App | Should -Be 'Tool'
        @((& $Measure $f).Candidates.app) | Should -Not -Contain 'steam'
    }
    It 'does not second-guess the name without times in the capture' {
        $f = & $Capture 'no-times' @(, @('3DMark', 10, 0, 58, 30) + , @('3DMarkTimeSpy', 20, 60, 160, 90)) none
        $m = & $Measure $f '3DMark'
        $m.App | Should -Be '3DMark'; $m.Window | Should -BeNullOrEmpty
        @($m.Candidates.app) | Should -Contain '3DMarkTimeSpy' -Because 'it can still be chosen'
    }
    It 'lists the programs to choose from: the used and the named one first, and what drew for a while' {
        $f = & $Capture 'list' (@(, @('3DMark', 10, 0, 58, 30) + , @('3DMarkTimeSpy', 20, 60, 160, 90) + , @('Splash', 30, 0, 3, 60)) + @(1..12 | ForEach-Object { , @("Tool$_", (100 + $_), 0, 30, (10 + $_)) }))
        $c = @((& $Measure $f '3DMark').Candidates)
        $c.Count | Should -Be 8
        @($c.app)[0..2] | Should -Be @('3DMarkTimeSpy', '3DMark', 'Tool12')
        $c.app | Should -Not -Contain 'Splash'
        $c[0].frames | Should -Be 8999; $c[0].fps | Should -Be 90; $c[0].seconds | Should -Be 99.99
        @((& $Measure (& $Capture 'one' @(, @('Game', 20, 5, 100, 60)))).Candidates).Count | Should -Be 1
    }
    It 'measures exactly the program chosen afterwards, and refuses one that is not in the capture' {
        $m = & $Measure $ThreeDMark '' '3dmark.exe'
        $m.App | Should -BeExactly '3DMark' -Because 'the name comes from the capture'; $m.Source | Should -Be 'chosen'; $m.Results['fps_avg'] | Should -Be 30
        { & $Measure $ThreeDMark '' "x' OR 1=1" } | Should -Throw '*has no frames of*It has: 3DMarkTimeSpy, 3DMark.'
    }
}

Describe 'When the measured program was drawing' {
    It 'is from its first to its last frame, in UTC, from the performance counter' {
        $w = (& $Measure $ThreeDMark).Window
        [math]::Abs(($w.Start - $T0.AddSeconds(60)).TotalMilliseconds) | Should -BeLessThan 2
        [math]::Abs(($w.End - $T0.AddSeconds(160 - 1 / 90)).TotalMilliseconds) | Should -BeLessThan 2
        $w.Start.Kind | Should -Be 'Utc'
    }
    It 'reads the milliseconds of a capture made before the counter was recorded' {
        $old = [pscustomobject]@{ id = $Record.id; pid = 1; startUtc = $T0.ToString('o'); game = 'Game'; maxSeconds = 7200 }
        $m = & $Measure (& $Capture 'ms' @(, @('Game', 20, 40, 100, 60)) ms) 'Game' -Record $old
        [math]::Abs(($m.Window.Start - $T0.AddSeconds(40)).TotalMilliseconds) | Should -BeLessThan 2
        (& $Measure $ThreeDMark -Record $old).Window | Should -BeNullOrEmpty -Because 'without its clock a counter says nothing'
    }
    It 'stays within the session' {
        $w = (& $Measure $ThreeDMark -Seconds 100).Window
        $w.End | Should -Be $T0.AddSeconds(100)
    }
    It 'includes loading and pauses of the program, and says how long they were' {
        $f = & $Capture 'gaps' @(, @('Game', 20, 10, 60, 60) + , @('Game', 20, 95, 150, 60) + , @('Game', 20, 155, 200, 60))
        $m = & $Measure $f
        ($m.Window.End - $m.Window.Start).TotalSeconds | Should -BeGreaterThan 189
        $m.IdleSeconds | Should -Be 35 -Because 'the 5 seconds are shorter than a gap'
        $m.Results['fps_avg'] | Should -BeGreaterThan 59 -Because 'PresentMon forgets the time a swap chain draws nothing'
    }
    It 'calls the capture incomplete only when it ended early' {
        (& $Measure $ThreeDMark -StopReason 'the capture reached its size budget').Results['capture_complete'] | Should -BeFalse
        $m = & $Measure $ThreeDMark -EndedBy 'PresentMon stopped by itself'
        $m.Results['capture_complete'] | Should -BeFalse; $m.Notes -join '; ' | Should -Match 'ended before the session: PresentMon stopped by itself'
        $plain = & $Capture 'no-times3' @(, @('Game', 20, 0, 95, 60)) none
        (& $Measure $plain -EndedBy 'PresentMon stopped by itself' -Seconds 100).Results['capture_complete'] | Should -BeTrue -Because 'its frames cover the session'
        (& $Measure $plain -Seconds 200).Results['capture_complete'] | Should -BeFalse
        $short = $Record.PSObject.Copy(); $short.maxSeconds = 160
        (& $Measure $ThreeDMark -Record $short -Seconds 600).Results['capture_complete'] | Should -BeFalse -Because 'it was still drawing at the limit'
        $short.maxSeconds = 300
        (& $Measure $ThreeDMark -Record $short -Seconds 600).Results['capture_complete'] | Should -BeTrue -Because 'the test was over long before the limit'
    }
}

Describe 'What a benchmark''s result covers' {
    BeforeEach {
        $script:asked = @{}
        Mock -ModuleName Benchmark Get-BenchmarkTelemetry { $script:asked = @{ Game = $Game; Start = $Start; End = $End }; [ordered]@{ gpu_temp_avg_c = 61.5; coverage_pct = 100.0 } }
        $script:Session = [pscustomobject]@{ id = $Record.id; name = 'Time Spy'; host = 'PC1'; status = 'completed'; start = $T0.ToString('o'); end = $T0.AddSeconds(300).ToString('o') }
        $script:Result = { param($m, $conn = @{ Url = 'http://fake' }, [string]$Game) Get-BenchmarkResult -Session $Session -Measured $m -Connection $conn -Game $Game -Start $T0 -End $T0.AddSeconds(300) -ExcludePattern $script:Ex }
    }
    It 'asks for the telemetry of the time the program was drawing, and keeps the whole session''s length' {
        $r = & $Result (& $Measure $ThreeDMark)
        Should -Invoke Get-BenchmarkTelemetry -ModuleName Benchmark -Times 1 -Exactly
        $asked.Game | Should -Be '3DMarkTimeSpy'
        [math]::Abs(($asked.Start - $T0.AddSeconds(60)).TotalSeconds) | Should -BeLessThan 0.01
        [math]::Abs(($asked.End - $T0.AddSeconds(160)).TotalSeconds) | Should -BeLessThan 0.1
        $r.Results['telemetry_window'] | Should -Be 'drawing'; $r.Results['telemetry_window_s'] | Should -Be 100; $r.Results['session_duration_s'] | Should -Be 300
        $r.Results['app'] | Should -Be '3DMarkTimeSpy'; $r.Results['app_source'] | Should -Be 'capture'
        $r.Results['notes'] | Should -Match 'cover the 100 s 3DMarkTimeSpy\.exe was drawing, not the whole 300 s session'
        $r.Window.kind | Should -Be 'drawing'
    }
    It 'covers the whole session without a capture, or without times in it' {
        foreach ($m in $null, (& $Measure (& $Capture 'no-times2' @(, @('Game', 20, 60, 160, 90)) none))) {
            $r = & $Result $m @{ Url = 'http://fake' } 'Game'
            $r.Results['telemetry_window'] | Should -Be 'session'; $r.Results['telemetry_window_s'] | Should -Be 300; $r.Results['app'] | Should -Be 'Game'
            $asked.Start | Should -Be $T0; $asked.End | Should -Be $T0.AddSeconds(300)
        }
    }
    It 'is comparable with a session from before only with a warning' {
        $new = [pscustomobject]@{ id = 'new'; name = 'Run'; results = [pscustomobject]@{ exact = $true; app = 'G'; capture_complete = $true; coverage_pct = 100; telemetry_window = 'drawing' } }
        $old = [pscustomobject]@{ id = 'old'; name = 'Run'; results = [pscustomobject]@{ exact = $true; app = 'G'; capture_complete = $true; coverage_pct = 100 } }
        $w = @(Get-BenchmarkComparisonWarning -Baseline $old -Candidate $new)
        $w.Count | Should -Be 1
        $w[0] | Should -Match '^Different windows: .* only the time the program was drawing in new, and the whole session, menus and loading included, in old\.'
        @(Get-BenchmarkComparisonWarning -Baseline $new -Candidate $new).Count | Should -Be 0
        @(Get-BenchmarkComparisonWarning -Baseline $old -Candidate $old).Count | Should -Be 0
    }
}

Describe 'A result in InfluxDB' {
    BeforeAll {
        $script:Conn = [pscustomobject]@{ Url = 'http://fake'; Major = 2; Database = 'db'; Organization = ''; Headers = @{} }
        $script:New = { [pscustomobject]@{ id = '20261208-200000-run'; name = "Tom's run"; host = 'PC1'; status = 'completed'; start = '2026-12-08T20:00:00Z'; end = '2026-12-08T20:05:00Z'
                results = [pscustomobject]@{ frames = 9000; fps_avg = 90; exact = $true; app = 'B'; capture_complete = $false; notes = 'n' } } }
        # The stored point has two fields the new result lacks: another program's sampled FPS, and its ambiguity.
        $script:Row = { param([object[]]$Extra) [pscustomobject]@{ series = @([pscustomobject]@{ name = 'wtf_benchmark'
                        columns = @('time', 'host', 'benchmark', 'session', 'status', 'fps_avg', 'sampled_fps_avg', 'sampled_fps_app', 'app_ambiguous', 'sampled_fps_apps', 'gpu_note')
                        values = @(, (@('2026-12-08T20:05:00Z', 'PC1', "Tom's run", '20261208-200000-run', 'completed', 30) + $Extra)) }) } }
    }
    BeforeEach { $script:sent = $null; Mock -ModuleName Benchmark Write-WtfPoint { $script:sent = $Lines } }
    It 'has the types it always had, also when the session was read back from its file' {
        $mem = [pscustomobject]@{ id = 'x'; name = 'R'; host = 'PC1'; status = 'completed'; start = '2026-12-08T20:00:00Z'; end = '2026-12-08T20:05:00Z'
            results = [ordered]@{ frames = 1000; fps_avg = 60.0; capture_duration_s = 100.0; gpu_index = 0; exact = $true; app = 'G' } }
        $back = $mem | ConvertTo-Json -Depth 8 | ConvertFrom-Json
        InModuleScope Benchmark -Parameters @{ s = $mem; b = $back } {
            param($s, $b)
            $line = { param($x) ConvertTo-LineProtocol -Measurement m -Fields (Get-BenchmarkField -Session $x) }
            & $line $s | Should -BeExactly 'm app="G",capture_duration_s=100,exact=true,fps_avg=60,frames=1000i,gpu_index=0i,start_ms=1796760000000i,text="Benchmark completed: R"'
            & $line $b | Should -BeExactly (& $line $s) -Because 'InfluxDB refuses a field that changes its type'
        }
    }
    It 'is one point and its span, on the same tags and time every time' {
        Mock -ModuleName Benchmark Invoke-WtfQuery { throw 'a first result asks for nothing' }
        Send-BenchmarkResult -Session (& $New) -Connection $Conn
        $sent.Count | Should -Be 2
        $sent[0] | Should -BeLike "wtf_benchmark,benchmark=Tom's\ run,host=PC1,session=20261208-200000-run,status=completed *app=`"B`"* 1796760300000000000"
        $sent[1] | Should -BeLike 'wtf_benchmark_span,*'
    }
    It 'replaces the earlier result: that is deleted first when it has fields the new one lacks' {
        $script:stored = & $Row @(58.5, 'A', $true, 2, $null); $script:deleted = @()
        Mock -ModuleName Benchmark Invoke-WtfQuery { if ($Post) { $script:deleted += $Query; $script:stored = [pscustomobject]@{ statement_id = 0 } }; $script:stored }
        Send-BenchmarkResult -Session (& $New) -Connection $Conn -Replace
        $deleted | Should -BeExactly @('DELETE FROM "wtf_benchmark" WHERE "host" = ''PC1'' AND "session" = ''20261208-200000-run'' AND "status" = ''completed''')
        $sent[0] | Should -Not -Match 'sampled_fps|ambiguous'
    }
    It 'cannot be made to delete anything else by what a session is called' {
        $script:stored = & $Row @(58.5, 'A', $true, 2, $null); $script:deleted = @()
        Mock -ModuleName Benchmark Invoke-WtfQuery { if ($Post) { $script:deleted += $Query }; $script:stored }
        $s = & $New; $s.host = "PC1' OR 'a' = 'a"
        Send-BenchmarkResult -Session $s -Connection $Conn -Replace
        $deleted[0] | Should -BeLike "*`"host`" = 'PC1\' OR \'a\' = \'a' AND *"
    }
    It 'deletes nothing when the new result has every field' {
        $script:stored = & $Row @($null, $null, $null, $null, $null)
        Mock -ModuleName Benchmark Invoke-WtfQuery { $script:stored }
        Send-BenchmarkResult -Session (& $New) -Connection $Conn -Replace
        Should -Invoke Invoke-WtfQuery -ModuleName Benchmark -Times 0 -Exactly -ParameterFilter { $Post }
    }
    It 'empties the fields that would stay where rows cannot be deleted (<Case>)' -ForEach @(@{ Case = 'InfluxDB 3'; Major = 3; Asked = 0 }, @{ Case = 'refused'; Major = 1; Asked = 1 }) {
        $script:stored = & $Row @(58.5, 'A', $true, 2, $null)
        Mock -ModuleName Benchmark Invoke-WtfQuery { if ($Post) { throw 'not allowed' }; $script:stored }
        $c = $Conn.PSObject.Copy(); $c.Major = $Major
        Send-BenchmarkResult -Session (& $New) -Connection $c -Replace
        Should -Invoke Invoke-WtfQuery -ModuleName Benchmark -Times $Asked -Exactly -ParameterFilter { $Post }
        $sent[0] | Should -Match 'app_ambiguous=false'; $sent[0] | Should -Match 'sampled_fps_app="",sampled_fps_apps=0i,sampled_fps_avg=0,'; $sent[0] | Should -Not -Match 'gpu_note'
    }
}

Describe 'Stop-Benchmark.ps1' {
    BeforeAll {
        $script:Stop = Join-Path $script:Repo 'src\scripts\Stop-Benchmark.ps1'
        $script:Id = '20261208-200000-run'
        $script:Read = { Get-Content -LiteralPath (Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$($script:Id)\session.json") -Raw -Encoding UTF8 | ConvertFrom-Json }
    }
    BeforeEach {
        # Its own session folder and capture folder; the protection of the real one is tested with FrameCapture.psm1.
        $script:Work = Join-Path $script:Dir ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Work 'benchmarks'
        $capDir = Join-Path $Work 'capture'; $null = New-Item -ItemType Directory -Path $capDir, (Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT $Id)
        $script:Begin = [datetime]::UtcNow.AddSeconds(-300)
        $script:Cap = [pscustomobject]@{ Directory = $capDir; Exe = (Join-Path $capDir 'PresentMon.exe'); Csv = (Join-Path $capDir 'presentmon.csv'); Record = (Join-Path $capDir 'capture.json'); SessionName = 'x' }
        Copy-Item -LiteralPath $ThreeDMark -Destination $Cap.Csv
        $r = $Record.PSObject.Copy(); $r.game = '3DMark'; $r.startUtc = $Begin.ToString('o'); $r.clock = [pscustomobject]@{ utc = $Begin.ToString('o'); qpc = $Qpc0; frequency = 10000000 }
        [IO.File]::WriteAllText($Cap.Record, ($r | ConvertTo-Json -Depth 4))
        $s = [ordered]@{ schemaVersion = 3; id = $Id; name = 'Time Spy'; notes = ''; host = 'PC1'; game = '3DMark'; status = 'running'; start = $Begin.ToString('o'); end = $null; capture = @{ id = $Id }; config = $null; results = $null; influx = $false; synced = $false }
        [IO.File]::WriteAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"), ($s | ConvertTo-Json -Depth 4))
        $theCap = $Cap
        Mock Get-BenchmarkCapture { $theCap }
        Mock Get-ProtectedFolderProblem { }
        Mock Read-BenchmarkCaptureRecord { Get-Content -LiteralPath $theCap.Record -Raw | ConvertFrom-Json }
        Mock Stop-BenchmarkCaptureProcess { $true }
        Mock Test-WtfElevated { $true }
        Mock Out-Host { }
        Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = (Get-Date).AddDays(-3) } }
    }
    AfterEach { Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue }
    AfterAll { Import-Module (Join-Path $script:Repo 'src\scripts\Benchmark.psm1') -Force }

    It 'stores the likely program, the time it was drawing and what else was recorded' {
        & $Stop -Id $Id 6>$null 3>$null
        $s = & $Read
        $s.status | Should -Be 'completed'; $s.results.app | Should -Be '3DMarkTimeSpy'; $s.results.telemetry_window | Should -Be 'drawing'
        @($s.candidates).Count | Should -Be 2; $s.candidates[0].app | Should -Be '3DMarkTimeSpy'; $s.candidates[1].app | Should -Be '3DMark'
        [math]::Abs(((ConvertTo-LocalTime $s.window.start).ToUniversalTime() - $Begin.AddSeconds(60)).TotalSeconds) | Should -BeLessThan 0.1
        ((ConvertTo-LocalTime $s.end) - (ConvertTo-LocalTime $s.start)).TotalSeconds | Should -BeGreaterThan 299 -Because 'the whole session stays recorded'
    }
    It 'measures another program afterwards, on the tags and times of the stored result, whatever the session file says by then' {
        & $Stop -Id $Id 6>$null 3>$null
        $was = & $Read
        $forged = & $Read; $forged.host = 'PC2'; $forged.name = 'x'; $forged.status = 'aborted'; $forged.end = '2026-01-01T00:00:00Z'; $forged.candidates = @()
        [IO.File]::WriteAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"), ($forged | ConvertTo-Json -Depth 8))
        & $Stop -Id $Id -App 3DMark 6>$null 3>$null
        $s = & $Read
        $s.results.app | Should -Be '3DMark'; $s.results.app_source | Should -Be 'chosen'; $s.results.fps_avg | Should -Be 30
        foreach ($k in 'host', 'name', 'status') { $s.$k | Should -Be $was.$k }
        (ConvertTo-LocalTime $s.end) | Should -Be (ConvertTo-LocalTime $was.end)
        @($s.candidates).Count | Should -Be 2
        & $Stop -Id $Id -App 3DMarkTimeSpy 6>$null 3>$null
        (& $Read).results.fps_avg | Should -Be 90 -Because 'it can be changed back'
        Should -Invoke Stop-BenchmarkCaptureProcess -Times 1 -Exactly -Because 'only a running session has one to stop'
    }
    It 'replaces the result in InfluxDB, and leaves everything as it was when that cannot be complete' {
        & $Stop -Id $Id 6>$null 3>$null
        $s = & $Read; $s.influx = $true; [IO.File]::WriteAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"), ($s | ConvertTo-Json -Depth 8))
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }
        Mock Send-BenchmarkResult { }
        $res = @{ Results = [ordered]@{ app = '3DMark'; exact = $true; telemetry_window = 'drawing' }; Window = @{ kind = 'drawing' } }
        Mock Get-BenchmarkResult { [pscustomobject]$res }
        & $Stop -Id $Id -App 3DMark 6>$null 3>$null
        Should -Invoke Send-BenchmarkResult -Times 1 -Exactly -ParameterFilter { $Replace }
        (& $Read).synced | Should -BeTrue
        $before = [IO.File]::ReadAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"))
        $res.Results['telemetry_failed'] = 'coverage'
        { & $Stop -Id $Id -App 3DMarkTimeSpy 6>$null 3>$null } | Should -Throw '*did not answer every query*was not changed*'
        { & $Stop -Id $Id -App 3DMarkTimeSpy -NoInflux 6>$null 3>$null } | Should -Throw
        [IO.File]::ReadAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json")) | Should -BeExactly $before
        Should -Invoke Send-BenchmarkResult -Times 1 -Exactly
    }
    It 'sends the stored result again with -Resync, in place of an earlier one' {
        & $Stop -Id $Id 6>$null 3>$null
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }
        Mock Send-BenchmarkResult { }
        & $Stop -Id $Id -Resync 6>$null
        Should -Invoke Send-BenchmarkResult -Times 1 -Exactly -ParameterFilter { $Replace }
        (& $Read).synced | Should -BeTrue
    }
    It 'refuses a finished session without another program, one that was not recorded, and a capture that is gone' {
        & $Stop -Id $Id 6>$null 3>$null
        $before = [IO.File]::ReadAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"))
        { & $Stop -Id $Id } | Should -Throw '*already completed*'
        { & $Stop -Id $Id -App nothere 6>$null } | Should -Throw '*no frames of ''nothere''*'
        { & $Stop -Id $Id -App 3DMark -Status aborted 6>$null } | Should -Throw '*does not change*'
        Remove-Item -LiteralPath $Cap.Csv
        { & $Stop -Id $Id -App 3DMark 6>$null } | Should -Throw '*cannot be measured*newest 10*'
        [IO.File]::ReadAllText((Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json")) | Should -BeExactly $before
    }
    It 'keeps the result of a session that ends with a name that was not recorded' {
        & $Stop -Id $Id -App nothere 6>$null 3>$null
        (& $Read).results.app | Should -Be '3DMarkTimeSpy'
    }
}
