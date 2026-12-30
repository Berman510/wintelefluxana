# Unit tests for what a benchmark measures: which recorded program, over which time, and how a result is replaced
# (no admin, no network, no PresentMon: made-up captures).
BeforeDiscovery { $script:isAdminDiscovery = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
BeforeAll {
    $script:Repo = Split-Path -Parent $PSScriptRoot
    foreach ($m in 'Influx', 'HardwareProfile', 'Wtf.Common', 'ConfigSnapshot', 'FrameCapture', 'Benchmark', 'Tray') { Import-Module (Join-Path $script:Repo "src\scripts\$m.psm1") -Force }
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
        Mock Initialize-BenchmarkStore { $env:WINTELEFLUXANA_BENCHMARK_ROOT }       # its checks are tested on their own
        Mock Out-Host { }
        # On a PC with an install these would reach its real InfluxDB. A test that needs one says so.
        Mock Connect-WtfInflux { throw 'a test without its own InfluxDB' }
        Mock Send-BenchmarkResult { throw 'a test without its own InfluxDB' }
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
        $forged = & $Read; $forged.host = 'PC2'; $forged.name = 'x'; $forged.status = 'aborted'; $forged.end = [DateTime]::UtcNow.AddHours(1).ToString('o'); $forged.candidates = @()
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
        Mock Get-BenchmarkDataRoot { 'D:\WTFA' }
        & $Stop -Id $Id -App 3DMark 6>$null 3>$null
        Should -Invoke Connect-WtfInflux -Times 1 -Exactly -ParameterFilter { $DataRoot -eq 'D:\WTFA' } -Because 'Start-Benchmark.ps1 goes by the install''s data folder too'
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
    It 'refuses a session file that does not say what a session does, before it stops or writes anything' {
        $file = Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"
        $s = & $Read; $s.start = [DateTime]::UtcNow.AddYears(3).ToString('o'); $text = $s | ConvertTo-Json -Depth 4; [IO.File]::WriteAllText($file, $text)
        { & $Stop -Id $Id } | Should -Throw '*cannot be used: its start*cannot be*'
        [IO.File]::ReadAllText($file) | Should -BeExactly $text
        Should -Invoke Stop-BenchmarkCaptureProcess -Times 0 -Exactly
    }
    It 'keeps the end of the first try when a stop did not get to the end: <Why>' -TestCases @(
        @{ Why = 'PresentMon could not be ended'; Fail = { Mock Stop-BenchmarkCaptureProcess { throw 'PresentMon (process 1) could not be ended.' } }; Heal = { Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }; Mock Send-BenchmarkResult { }; Mock Stop-BenchmarkCaptureProcess { $true } } }
        @{ Why = 'InfluxDB could not be reached'; Fail = { Mock Connect-WtfInflux { throw 'no answer' } }
            Heal = { Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }; Mock Send-BenchmarkResult { }; Mock Stop-BenchmarkCaptureProcess { $false }; Mock Stop-CaptureTrace { $true } } }
    ) {
        $file = Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"
        $s = & $Read; $s.influx = $true; [IO.File]::WriteAllText($file, ($s | ConvertTo-Json -Depth 4))
        $res = @{ Results = [ordered]@{ app = '3DMark'; exact = $true; telemetry_window = 'drawing' }; Window = @{ kind = 'drawing' } }
        Mock Get-BenchmarkResult { [pscustomobject]$res }
        . $Fail
        { & $Stop -Id $Id 6>$null 3>$null } | Should -Throw
        $first = & $Read; $first.status | Should -Be 'running'; $first.stopRequestedAt | Should -Not -BeNullOrEmpty
        Start-Sleep -Milliseconds 1200
        . $Heal
        & $Stop -Id $Id 6>$null 3>$null
        $s = & $Read; $s.status | Should -Be 'completed'
        (ConvertTo-LocalTime $s.end) | Should -Be (ConvertTo-LocalTime $first.stopRequestedAt)
        $s.capture.state | Should -Be 'ended'
        # PresentMon was ended by the first try, not by itself.
        (Read-BenchmarkCaptureEnd -Capture $Cap).endedBy | Should -BeNullOrEmpty
    }
    It 'a restart after the end that was asked for does not make the session an interrupted one; one before it does' {
        $file = Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"
        Mock Stop-BenchmarkCaptureProcess { $false }; Mock Stop-CaptureTrace { $true }
        Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = (Get-Date).AddSeconds(-100) } }
        $s = & $Read; $s | Add-Member stopRequestedAt ([DateTime]::UtcNow.AddSeconds(-150).ToString('o')); $before = $s | ConvertTo-Json -Depth 4; [IO.File]::WriteAllText($file, $before)
        & $Stop -Id $Id 6>$null 3>$null
        (& $Read).status | Should -Be 'completed'
        $s.stopRequestedAt = [DateTime]::UtcNow.AddSeconds(-50).ToString('o'); [IO.File]::WriteAllText($file, ($s | ConvertTo-Json -Depth 4))
        Remove-Item -LiteralPath (Join-Path $Cap.Directory 'ended.json')
        & $Stop -Id $Id 6>$null 3>$null
        (& $Read).status | Should -Be 'interrupted'; (& $Read).restartedAt | Should -Not -BeNullOrEmpty
    }
    It 'ends a session whose capture cannot be read, without exact values' {
        Mock Measure-BenchmarkCapture { throw 'not a PresentMon CSV' }
        & $Stop -Id $Id 6>$null 3>$null
        $s = & $Read; $s.status | Should -Be 'completed'; $s.results.notes | Should -Match 'no frame capture: the capture could not be read \(not a PresentMon CSV\)'
        $s.results.PSObject.Properties.Name | Should -Not -Contain 'fps_avg'
    }
    It 'cancels a session while InfluxDB cannot be reached' {
        $file = Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$Id\session.json"
        $s = & $Read; $s.influx = $true; [IO.File]::WriteAllText($file, ($s | ConvertTo-Json -Depth 4))
        Mock Connect-WtfInflux { throw 'no answer' }
        & $Stop -Id $Id -Status aborted 6>$null 3>$null
        (& $Read).status | Should -Be 'aborted'; (& $Read).synced | Should -BeFalse
    }
    It 'keeps the result of a session that ends with a name that was not recorded' {
        & $Stop -Id $Id -App nothere 6>$null 3>$null
        (& $Read).results.app | Should -Be '3DMarkTimeSpy'
    }
}

Describe 'What a session file must say to be acted on (Get-BenchmarkSessionProblem)' {
    BeforeAll {
        $script:Good = { param([string]$Status = 'completed')
            $s = [ordered]@{ schemaVersion = 3; id = '20261208-200000-run'; name = 'Time Spy'; notes = ''; host = 'PC1'; game = '3DMark'; status = $Status; start = '2026-12-08T20:00:00.0000000Z'; end = '2026-12-08T20:05:00.0000000Z'
                influx = $true; synced = $false; gpu = -1; hwinfoIntervalSec = 1; sensorIntervalSec = 10; results = [ordered]@{ fps_avg = 90.5; exact = $true; app = '3DMark' } }
            if ($Status -eq 'running') { $s.end = $null; $s.results = $null }
            $s | ConvertTo-Json -Depth 5 | ConvertFrom-Json }
    }
    It 'accepts what the benchmark scripts write, of every version' {
        foreach ($st in 'running', 'completed', 'aborted', 'interrupted') { Get-BenchmarkSessionProblem -Session (& $Good $st) -HostName 'pc1' | Should -BeNullOrEmpty -Because $st }
        $old = '{"schemaVersion":1,"id":"20261208-200000-run","name":"2026-12-08T20:00:00Z","host":"PC1","status":"completed","start":"2026-12-08T20:00:00Z","end":"2026-12-08T20:01:00Z","results":null}' | ConvertFrom-Json
        Get-BenchmarkSessionProblem -Session $old | Should -BeNullOrEmpty -Because 'PowerShell 7 reads that name as a time'
    }
    It 'refuses <Why>' -TestCases @(
        @{ Why = 'another id'; Change = { $s.id = '..\x' }; Says = 'id' }
        @{ Why = 'an unknown schema'; Change = { $s.schemaVersion = 4 }; Says = 'schema' }
        @{ Why = 'a name of two lines'; Change = { $s.name = "a`nb" }; Says = 'name' }
        @{ Why = 'a name that is no text'; Change = { $s.name = @{ a = 1 } }; Says = 'name' }
        @{ Why = 'a host that is no name'; Change = { $s.host = '' }; Says = 'host' }
        @{ Why = 'another PC'; Change = { $s.host = 'PC2' }; Says = 'another PC' }
        @{ Why = 'a state that is none'; Change = { $s.status = 'done' }; Says = 'state' }
        @{ Why = 'a start that is no time'; Change = { $s.start = 'yesterday' }; Says = 'start' }
        @{ Why = 'an end before the start'; Change = { $s.end = '2026-12-08T19:00:00Z' }; Says = 'end' }
        @{ Why = 'an end in the future'; Change = { $s.end = [DateTime]::UtcNow.AddYears(2).ToString('o') }; Says = 'end' }
        @{ Why = 'a finished one without an end'; Change = { $s.end = $null }; Says = 'no end' }
        @{ Why = 'a running one with results'; Change = { $s.status = 'running'; $s.end = $null }; Says = 'running, but' }
        @{ Why = 'a flag that is text'; Change = { $s.influx = 'http://elsewhere' }; Says = 'influx' }
        @{ Why = 'a GPU that is none'; Change = { $s.gpu = 99 }; Says = 'GPU' }
        @{ Why = 'a result name that is none'; Change = { $s.results = [pscustomobject]@{ 'a b' = 1 } }; Says = 'result' }
        @{ Why = 'a result that is no value'; Change = { $s.results.fps_avg = @{ a = 1 } }; Says = 'fps_avg' }
    ) {
        $s = & $Good; . $Change
        Get-BenchmarkSessionProblem -Session $s -HostName 'PC1' | Should -Match $Says
    }
    It 'refuses what is no session at all' {
        foreach ($x in @(1, 2), 'text', @{ id = '20261208-200000-run' }) { Get-BenchmarkSessionProblem -Session $x | Should -Match 'not a session' }
    }
}

Describe 'Where sessions are kept with administrator rights (needs admin)' -Skip:(-not $isAdminDiscovery) {
    BeforeAll {
        $script:Me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $script:Mod = Join-Path $script:Repo 'src\scripts\Benchmark.psm1'
        $script:WasLocal = $env:LOCALAPPDATA
    }
    BeforeEach {
        $script:Root = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) ('wtf-bench-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        New-DirectoryWithSecurity $Root (New-AdminOnlySecurity -Directory)
        $script:Prof = New-TestDirectory 'wtf-bench-profile'; $env:LOCALAPPDATA = $Prof
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Root "users\$Me\benchmarks"
        Import-Module $Mod -Force
        $script:Old = [ordered]@{ schemaVersion = 3; id = '20261208-200000-old'; name = 'Old run'; notes = ''; host = [Environment]::MachineName; status = 'completed'; start = '2026-12-08T20:00:00Z'; end = '2026-12-08T20:05:00Z'
            results = @{ fps_avg = 90 }; influx = $true; synced = $false; evil = 'C:\x.exe' }
        $script:Plant = { $null = New-Item -ItemType Directory -Force -Path (Join-Path $Prof "wintelefluxana\benchmarks\$($Old.id)"); [IO.File]::WriteAllText((Join-Path $Prof "wintelefluxana\benchmarks\$($Old.id)\session.json"), ($Old | ConvertTo-Json -Depth 5)) }
    }
    AfterEach {
        $env:LOCALAPPDATA = $WasLocal; Remove-Item Env:\WINTELEFLUXANA_BENCHMARK_ROOT -ErrorAction SilentlyContinue
        foreach ($d in $Root, $Prof) { Remove-Item -LiteralPath $d -Recurse -Force }
    }
    AfterAll { $env:LOCALAPPDATA = $WasLocal; Import-Module $Mod -Force }
    It 'is a store only administrators can change; every file in it too' {
        Initialize-BenchmarkStore | Should -Be $env:WINTELEFLUXANA_BENCHMARK_ROOT
        $dir = Save-BenchmarkSession -Session $Old -Root (Initialize-BenchmarkStore)
        @(Find-ServiceTrustProblem -Path $Root -Ancestors).Count | Should -Be 0
        $acl = Get-Acl -LiteralPath (Join-Path $dir 'session.json')
        $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -Be 'S-1-5-32-544'
        @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq $Me -and $_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::ReadData }).Count | Should -BeGreaterThan 0
        Initialize-BenchmarkStore | Should -Be $env:WINTELEFLUXANA_BENCHMARK_ROOT -Because 'what it wrote passes its own check'
    }
    It 'refuses a place that is no store, and a store somebody else can change' {
        foreach ($bad in (Join-Path $Prof 'wintelefluxana\benchmarks'), (Join-Path $Root 'users\S-1-5-18\benchmarks'), (Join-Path $Root "users\$Me\benchmarks\..\x")) {
            $env:WINTELEFLUXANA_BENCHMARK_ROOT = $bad; Import-Module $Mod -Force
            { Initialize-BenchmarkStore } | Should -Throw '*not a benchmark store*' -Because $bad
        }
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Prof "users\$Me\benchmarks"; Import-Module $Mod -Force
        { Initialize-BenchmarkStore } | Should -Throw '*cannot be used*' -Because 'the folders above it are the account''s'
        $env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path $Root "users\$Me\benchmarks"; Import-Module $Mod -Force
        $null = Save-BenchmarkSession -Session $Old -Root (Initialize-BenchmarkStore)
        $null = & icacls.exe (Join-Path $env:WINTELEFLUXANA_BENCHMARK_ROOT "$($Old.id)\session.json") /grant "*$($Me):(M)" /Q
        { Initialize-BenchmarkStore } | Should -Throw '*can be changed by non-administrators*'
    }
    It 'lists the history of the profile, but does not stop or change it there' {
        & $Plant; $was = [IO.File]::ReadAllText((Join-Path $Prof "wintelefluxana\benchmarks\$($Old.id)\session.json"))
        @(Get-BenchmarkSession -Root @(Get-BenchmarkReadRoot)).id | Should -Contain $Old.id
        { & (Join-Path $Repo 'src\scripts\Stop-Benchmark.ps1') -Id $Old.id -Resync } | Should -Throw '*in your profile*-ImportFromProfile*'
        [IO.File]::ReadAllText((Join-Path $Prof "wintelefluxana\benchmarks\$($Old.id)\session.json")) | Should -BeExactly $was
        Test-Path -LiteralPath $env:WINTELEFLUXANA_BENCHMARK_ROOT | Should -BeFalse
    }
    It 'takes a session over from the profile when asked: checked, only what a session has, once' {
        & $Plant; $file = Join-Path $Prof "wintelefluxana\benchmarks\$($Old.id)\session.json"; $was = [IO.File]::ReadAllText($file)
        $store = Initialize-BenchmarkStore
        Import-BenchmarkSession -Id '20261208' -Root $store | Should -Be $Old.id
        $s = Get-BenchmarkSession -Id $Old.id -Root $store
        $s.importedFrom | Should -Be 'profile'; $s.results.fps_avg | Should -Be 90; $s.PSObject.Properties.Name | Should -Not -Contain 'evil'
        { Import-BenchmarkSession -Id $Old.id -Root $store } | Should -Throw '*already has the session*'
        [IO.File]::ReadAllText($file) | Should -BeExactly $was
    }
    It 'does not take over a session of another PC, or one that is not one' {
        $store = Initialize-BenchmarkStore
        $Old.host = 'OTHER-PC'; & $Plant
        { Import-BenchmarkSession -Id $Old.id -Root $store } | Should -Throw '*another PC*'
        $Old.host = [Environment]::MachineName; $Old.end = '2020-01-01T00:00:00Z'; & $Plant
        { Import-BenchmarkSession -Id $Old.id -Root $store } | Should -Throw '*Not importing*its end*'
        { Import-BenchmarkSession -Id '20200101' -Root $store } | Should -Throw '*no such session*'
        Test-Path -LiteralPath (Join-Path $store $Old.id) | Should -BeFalse
    }
}

Describe 'Start-Benchmark.ps1' {
    BeforeAll {
        $script:Start = Join-Path $script:Repo 'src\scripts\Start-Benchmark.ps1'
        $script:Session = { Get-Content -LiteralPath (Get-ChildItem -LiteralPath $script:Sessions -Recurse -Filter session.json)[0].FullName -Raw -Encoding UTF8 | ConvertFrom-Json }
    }
    BeforeEach {
        $script:Sessions = Join-Path $script:Dir ([guid]::NewGuid().ToString('N').Substring(0, 8)); $null = New-Item -ItemType Directory -Path $Sessions
        $script:Pm = Join-Path $Sessions 'PresentMon.exe'; [IO.File]::WriteAllText($Pm, 'x')
        $theSessions = $Sessions
        Mock Initialize-BenchmarkStore { $theSessions }
        Mock Get-BenchmarkReadRoot { $theSessions }
        Mock Test-WtfElevated { $true }
        Mock Test-PresentMonConsole { $true }
        Mock Get-CaptureFreeSpaceProblem { }
        Mock Get-ConfigSnapshot { @{} }
        Mock Read-WtfManifest { }
        Mock Resolve-TrayBenchmarkGame { $Game }
        Mock Start-BenchmarkCapture { [ordered]@{ id = $Id; state = 'running'; pid = 1; startUtc = [DateTime]::UtcNow.ToString('o'); game = $Game } }
        Mock Stop-BenchmarkCaptureProcess { $true }
    }
    It 'says in the session that its frames are captured' {
        & $Start -Name 'Run' -PresentMonPath $Pm -NoInflux 6>$null
        $s = & $Session; $s.status | Should -Be 'running'; $s.capture.state | Should -Be 'running'; $s.captureProblem | Should -BeNullOrEmpty
        Get-BenchmarkSessionProblem -Session $s | Should -BeNullOrEmpty
    }
    It 'goes on without exact FPS when the capture does not start, and says so in the session and to the user' {
        Mock Start-BenchmarkCapture { throw 'the capture watcher ended at once' }
        $w = & $Start -Name 'Run' -PresentMonPath $Pm -NoInflux 3>&1 6>$null
        "$w" | Should -Match 'the capture watcher ended at once.*without exact FPS'
        $s = & $Session; $s.status | Should -Be 'running'; $s.capture | Should -BeNullOrEmpty; $s.captureProblem | Should -Match 'the capture watcher ended at once'
        Should -Invoke Stop-BenchmarkCaptureProcess -Times 0 -Exactly
    }
    It 'saves the session before the capture starts, and ends the capture when the session cannot say that it runs' {
        $script:Saves = 0
        Mock Save-BenchmarkSession { $script:Saves++; if ($script:Saves -eq 2) { throw 'disk full' }; $d = Join-Path $Root $Session.id; $null = New-Item -ItemType Directory -Force -Path $d; [IO.File]::WriteAllText((Join-Path $d 'session.json'), ($Session | ConvertTo-Json -Depth 5)) }
        Mock Start-BenchmarkCapture { if ($script:Saves -ne 1) { throw 'no session yet' }; [ordered]@{ id = $Id; pid = 1; startUtc = [DateTime]::UtcNow.ToString('o') } }
        & $Start -Name 'Run' -PresentMonPath $Pm -NoInflux 3>$null 6>$null
        Should -Invoke Stop-BenchmarkCaptureProcess -Times 1 -Exactly
        $s = & $Session; $s.capture | Should -BeNullOrEmpty; $s.captureProblem | Should -Match 'disk full'
    }
    It 'goes on when InfluxDB does not take the start; the result brings it' {
        Mock Connect-WtfInflux { [pscustomobject]@{ Url = 'http://fake'; Major = 2 } }
        Mock Write-WtfPoint { throw 'InfluxDB is away' }
        $w = & $Start -Name 'Run' -PresentMonPath $Pm 3>&1 6>$null
        "$w" | Should -Match 'InfluxDB is away.*sent with the result'
        $s = & $Session; $s.status | Should -Be 'running'; $s.startSent | Should -BeFalse; $s.capture.state | Should -Be 'running'
        Should -Invoke Stop-BenchmarkCaptureProcess -Times 0 -Exactly
        $s.status = 'completed'; $s.end = [DateTime]::UtcNow.ToString('o'); $s.results = [pscustomobject]@{ fps_avg = 90 }
        $script:Sent = $null
        Mock -ModuleName Benchmark Write-WtfPoint { $script:Sent = $Lines }
        Send-BenchmarkResult -Session $s -Connection ([pscustomobject]@{ Major = 2 })
        $script:Sent.Count | Should -Be 3; $script:Sent[0] | Should -Match 'status=started'
        $s.startSent = $true; Send-BenchmarkResult -Session $s -Connection ([pscustomobject]@{ Major = 2 })
        $script:Sent.Count | Should -Be 2
    }
    It 'starts nothing next to a session that is running, or with a name of two lines' {
        { & $Start -Name "a`nb" -NoInflux } | Should -Throw '*line break*'
        & $Start -Name 'Run' -NoCapture -NoInflux 6>$null
        { & $Start -Name 'Next' -NoCapture -NoInflux 6>$null } | Should -Throw '*still running*'
    }
}

Describe 'The start of a capture: completely or not at all' {
    BeforeAll {
        # Stand-ins: a copy of ping.exe for PresentMon, and a watcher that runs the real one's functions on the test's folder.
        $script:Ping = Join-Path $env:WINDIR 'System32\PING.EXE'
        $script:Procs = { param([string]$Under) @(Get-Process -Name PresentMon -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Under\*" }) }
        $script:Watch = Join-Path $script:Dir 'watch.ps1'
        [IO.File]::WriteAllText($Watch, @"
param([string]`$Dir)
`$ErrorActionPreference = 'Stop'
Import-Module '$(Join-Path $script:Repo 'src\scripts\FrameCapture.psm1')'
`$cap = [pscustomobject]@{ Directory = `$Dir; Exe = (Join-Path `$Dir 'PresentMon.exe'); Csv = (Join-Path `$Dir 'presentmon.csv'); Record = (Join-Path `$Dir 'capture.json'); SessionName = 'x' }
`$rec = Get-Content -LiteralPath `$cap.Record -Raw | ConvertFrom-Json
`$job = Enter-BenchmarkCaptureWatch -Capture `$cap -Record `$rec
try { `$null = Invoke-BenchmarkCaptureWatch -Capture `$cap -Record `$rec -MaxBytes 1MB -IntervalSeconds 1 -FreeBytes 50GB } finally { `$job.Dispose() }
"@)
    }
    BeforeEach {
        $script:Base = New-TestDirectory 'wtf-capture'; $script:CapDir = Join-Path $Base '20261208-200000-run'; $null = New-Item -ItemType Directory -Path $CapDir
        $script:Cap = [pscustomobject]@{ Id = '20261208-200000-run'; Directory = $CapDir; Exe = (Join-Path $CapDir 'PresentMon.exe'); Csv = (Join-Path $CapDir 'presentmon.csv'); Record = (Join-Path $CapDir 'capture.json'); SessionName = 'wtf_test' }
        Copy-Item $Ping $Cap.Exe
        # Somebody else's program of the same name: never touched.
        $script:Other = Join-Path $Base 'other'; $null = New-Item -ItemType Directory -Path $Other; Copy-Item $Ping (Join-Path $Other 'PresentMon.exe')
        $script:Bystander = Start-Process (Join-Path $Other 'PresentMon.exe') -ArgumentList '-n', '120', '127.0.0.1' -PassThru -WindowStyle Hidden
        $script:Shared = @{ Cap = $Cap; Watch = $Watch; Fail = ''; Trace = 0; Watcher = $null; Seconds = 120 }       # for the mocks
        Mock -ModuleName FrameCapture New-BenchmarkCapture { $script:Shared.Cap }
        Mock -ModuleName FrameCapture Get-PresentMonInfo { [pscustomobject]@{ Supported = $true; Version = '2.6.1'; Problem = $null } }
        Mock -ModuleName FrameCapture Get-PresentMonCaptureArgument { @('-n', "$($script:Shared.Seconds)", '127.0.0.1') }
        Mock -ModuleName FrameCapture Stop-CaptureTrace { $script:Shared.Trace++; $false }
        Mock -ModuleName FrameCapture Start-CaptureWatcher {
            if ($script:Shared.Fail -eq 'watcher') { throw 'the watcher cannot start' }
            $what = if ($script:Shared.Fail -eq 'watcher ends') { '-Command "exit 3"' } elseif ($script:Shared.Fail -eq 'watcher hangs') { '-Command "Start-Sleep 60"' } else { '-File "{0}" -Dir "{1}"' -f $script:Shared.Watch, $script:Shared.Cap.Directory }
            $w = Start-Process -FilePath "$env:WINDIR\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList "-NoProfile -NonInteractive -ExecutionPolicy Bypass $what" -PassThru -WindowStyle Hidden
            $null = $w.Handle
            $script:Shared.Watcher = Get-Process -Id $w.Id; $null = $script:Shared.Watcher.Handle       # its own object: the code closes the other one
            $w
        }
        $script:Go = { param([int]$Timeout = 60) Start-BenchmarkCapture -Id $Cap.Id -SourcePath 'x' -Seconds 60 -WatchTimeoutSeconds $Timeout }
    }
    AfterEach {
        foreach ($p in @(& $Procs $Base) + @($Shared.Watcher)) { if ($p -and -not $p.HasExited) { $p.Kill(); $null = $p.WaitForExit(5000) } }
        Start-Sleep -Milliseconds 200; Remove-Item -LiteralPath $Base -Recurse -Force -ErrorAction SilentlyContinue
    }
    It 'returns the record once the watcher has the capture, and the capture ends with the watcher' {
        $r = & $Go
        $r.state | Should -Be 'running'
        $p = @(& $Procs $CapDir); $p.Count | Should -Be 1; $p[0].Id | Should -Be $r.pid
        $saved = Get-Content -LiteralPath $Cap.Record -Raw | ConvertFrom-Json; $saved.pid | Should -Be $r.pid; $saved.state | Should -Be 'running'; $saved.maxMB | Should -Be 4096
        # However the watcher ends: nobody would enforce the limits then.
        $Shared.Watcher.Kill()
        $p[0].WaitForExit(10000) | Should -BeTrue
        $Bystander.HasExited | Should -BeFalse
    }
    It 'the watcher it starts keeps the size limit' {
        $null = & $Go; $p = @(& $Procs $CapDir)[0]
        [IO.File]::WriteAllBytes($Cap.Csv, (New-Object byte[] (2MB)))
        $p.WaitForExit(15000) | Should -BeTrue
        (Read-BenchmarkCaptureStop -Capture $Cap).reason | Should -Match 'size budget'
    }
    It 'leaves nothing running and no folder when it fails: <Stage>' -TestCases @(
        @{ Stage = 'the first record is not saved'; Fail = ''; Break = { Mock -ModuleName FrameCapture Save-BenchmarkCaptureRecord { throw 'disk full' } }; Says = 'disk full'; Ran = $false }
        @{ Stage = 'the program is not usable'; Fail = ''; Break = { Mock -ModuleName FrameCapture Get-PresentMonInfo { [pscustomobject]@{ Supported = $false; Problem = 'too old' } } }; Says = 'too old'; Ran = $false }
        @{ Stage = 'the CSV is not made'; Fail = ''; Break = { Mock -ModuleName FrameCapture Write-CaptureFile { if ($Path -like '*.csv') { throw 'no csv' } } }; Says = 'no csv'; Ran = $false }
        @{ Stage = 'the job is not made'; Fail = ''; Break = { Mock -ModuleName FrameCapture Initialize-CaptureJob { throw 'no job' } }; Says = 'no job'; Ran = $false }
        @{ Stage = 'PresentMon does not start'; Fail = ''; Break = { Mock -ModuleName FrameCapture Start-CaptureProgram { throw 'blocked' } -ParameterFilter { $Path -like '*PresentMon.exe' } }; Says = 'blocked'; Ran = $false }
        @{ Stage = 'PresentMon ends at once'; Fail = 'watcher hangs'; Break = { $Shared.Seconds = 1 }; Says = 'PresentMon ended at once|Access is denied'; Ran = $true }
        @{ Stage = 'the second record is not saved'; Fail = ''; Break = { Mock -ModuleName FrameCapture Save-BenchmarkCaptureRecord { if ($Record.pid) { throw 'disk full now' } } }; Says = 'disk full now'; Ran = $true }
        @{ Stage = 'the watcher does not start'; Fail = 'watcher'; Break = { }; Says = 'watcher cannot start'; Ran = $true }
        @{ Stage = 'the watcher ends at once'; Fail = 'watcher ends'; Break = { }; Says = 'watcher ended at once \(exit code 3\)'; Ran = $true }
        @{ Stage = 'the watcher does not say that it watches'; Fail = 'watcher hangs'; Break = { }; Says = 'did not start within 3 s'; Ran = $true }
    ) {
        $Shared.Fail = $Fail; . $Break
        $e = $null; try { $null = & $Go 3 } catch { $e = "$_" }
        $e | Should -Match $Says
        @(& $Procs $CapDir).Count | Should -Be 0
        if ($Shared.Watcher) { $Shared.Watcher.WaitForExit(5000) | Should -BeTrue }
        Test-Path -LiteralPath $CapDir | Should -BeFalse
        [bool]$Shared.Trace | Should -Be $Ran -Because 'a killed PresentMon leaves its trace session in Windows'
        $Bystander.HasExited | Should -BeFalse
    }
    It 'saves what it is about to start before it starts it, and that is enough to stop it' {
        Mock -ModuleName FrameCapture Start-CaptureProgram { $script:Shared.Intent = [IO.File]::ReadAllText($script:Shared.Cap.Record); throw 'stop here' } -ParameterFilter { $Path -like '*PresentMon.exe' }
        { & $Go } | Should -Throw '*stop here*'
        $rec = $Shared.Intent | ConvertFrom-Json; $rec.state | Should -Be 'starting'; $rec.pid | Should -BeNullOrEmpty; $rec.maxSeconds | Should -Be 60
        # As after a crash right then: PresentMon runs, and its process id was not noted.
        $null = New-Item -ItemType Directory -Path $CapDir; Copy-Item $Ping $Cap.Exe
        $p = Start-Process $Cap.Exe -ArgumentList '-n', '60', '127.0.0.1' -PassThru -WindowStyle Hidden
        Stop-BenchmarkCaptureProcess -Capture $Cap -Record $rec | Should -BeTrue
        $p.WaitForExit(5000) | Should -BeTrue
        $Bystander.HasExited | Should -BeFalse
        Stop-BenchmarkCaptureProcess -Capture $Cap -Record $rec | Should -BeFalse
    }
    It 'does not end a process that got the id of the recorded one, and says when its own cannot be ended' {
        $reused = [pscustomobject]@{ id = $Cap.Id; pid = $Bystander.Id; startUtc = $Bystander.StartTime.ToUniversalTime().ToString('o'); maxSeconds = 60 }
        Stop-BenchmarkCaptureProcess -Capture $Cap -Record $reused | Should -BeFalse
        $Bystander.HasExited | Should -BeFalse
        InModuleScope FrameCapture {
            $stuck = [pscustomobject]@{ Id = 7; HasExited = $false } | Add-Member -PassThru ScriptMethod Kill { throw 'no' } | Add-Member -PassThru ScriptMethod WaitForExit { $false }
            { Stop-CaptureProgram -Process $stuck } | Should -Throw '*process 7*could not be ended*'
        }
    }
    It 'the watcher ends a capture that goes on past its time limit' {
        $p = Start-Process $Cap.Exe -ArgumentList '-n', '60', '127.0.0.1' -PassThru -WindowStyle Hidden
        $rec = [pscustomobject]@{ id = $Cap.Id; pid = $p.Id; startUtc = $p.StartTime.ToUniversalTime().ToString('o'); maxSeconds = 1 }
        Invoke-BenchmarkCaptureWatch -Capture $Cap -Record $rec -MaxBytes 1MB -IntervalSeconds 1 -FreeBytes 50GB -GraceSeconds 0 | Should -Match 'past its time limit'
        $p.WaitForExit(5000) | Should -BeTrue
    }
    It 'trusts only a record that names a process, its start and a limit' {
        InModuleScope FrameCapture {
            $r = { param($h) Get-CaptureRecordProblem -Record ([pscustomobject]$h) }
            & $r @{ id = '20261208-200000-run'; pid = 5; startUtc = '2026-12-08T20:00:00Z'; maxSeconds = 60 } | Should -BeNullOrEmpty
            & $r @{ id = '20261208-200000-run'; pid = $null; state = 'starting'; maxSeconds = 60 } | Should -BeNullOrEmpty
            & $r @{ id = '..\x'; pid = 5; startUtc = '2026-12-08T20:00:00Z'; maxSeconds = 60 } | Should -Match 'session id'
            & $r @{ id = '20261208-200000-run'; pid = 5; startUtc = 'x'; maxSeconds = 60 } | Should -Match 'start time'
            & $r @{ id = '20261208-200000-run'; pid = $null; state = 'running'; maxSeconds = 60 } | Should -Match 'no process'
            & $r @{ id = '20261208-200000-run'; pid = 5; startUtc = '2026-12-08T20:00:00Z' } | Should -Match 'time limit'
        }
    }
}
