<#
Makes benchmark-windows.json and export-windows.json: what the Windows edition (Benchmark.psm1, Diagnostics.psm1) calculates from made-up
frames and sensor values. The tests of ltfa/benchmark.py and ltfa/export.py compare with them. No value here is from a real PC.

    pwsh -NoProfile -File linux/tests/fixtures/benchmark-windows.ps1 -InfluxUrl http://127.0.0.1:18086

Needs Windows, PowerShell 7 and an empty InfluxDB 1.x without a login, made for this: it creates the database wtf_made_up there and fills
it. Touches no install: the modules are only loaded from src/scripts, and everything else is in a temporary folder.
#>
param([Parameter(Mandatory)][string]$InfluxUrl)
$ErrorActionPreference = 'Stop'
$env:WINTELEFLUXANA_BENCHMARK_ROOT = Join-Path ([IO.Path]::GetTempPath()) 'wtf-made-up-benchmarks'      # never an account's own store
$scripts = Join-Path $PSScriptRoot '..\..\..\src\scripts'
foreach ($m in 'Influx', 'HardwareProfile', 'Wtf.Common', 'ConfigSnapshot', 'Benchmark', 'Diagnostics') { Import-Module (Join-Path $scripts "$m.psm1") -Force }
$dir = Join-Path ([IO.Path]::GetTempPath()) "wtf-made-up-$PID"; $null = New-Item -ItemType Directory $dir
$exclude = @(Get-DefaultPresentMonExclude) -join '|'
$t0 = [datetime]::new(2026, 12, 8, 20, 0, 0, [DateTimeKind]::Utc)
$inv = [Globalization.CultureInfo]::InvariantCulture

# Made-up frame times, in microseconds: the same few lines are in the tests.
function New-FrameTime($P) {
    $x = [long]$P.seed; $at = [long]($P.at * 1000000)
    for ($i = 0; $i -lt $P.count; $i++) {
        $x = ($x * 1103515245 + 12345) % 2147483648
        $us = [long]$P.base + ($x -shr 8) % [long]$P.spread
        foreach ($s in $P.spikes) { if ($s[0] -eq $i) { $us = [long]$s[1] } }
        $at += $us
        [pscustomobject]@{ At = $at; Us = $us; Process = $P.process; Id = $P.pid }
    }
}
function P([string]$Process, [int]$Id, [double]$At, [int]$Count, [int]$Base, [int]$Spread = 1, [int]$Seed = 1, [object[]]$Spikes = @()) {
    [ordered]@{ process = $Process; pid = $Id; at = $At; count = $Count; base = $Base; spread = $Spread; seed = $Seed; spikes = $Spikes }
}

# ---------------------------------------------------------------- what a benchmark measures
$long = @(, @(300, 12000000)); $hitches = @(@(50, 90000), @(700, 41000), @(1200, 900000), @(1201, 26000))
$scenarios = @(
    [ordered]@{ name = 'one game with stutters'; seconds = 60; programs = @(P 'Game.exe' 20 5.3 4000 9000 3000 7 $hitches) }
    [ordered]@{ name = 'a launcher named, the test opens later'; seconds = 120; game = 'Arcade'; programs = @((P 'Arcade.exe' 10 1.2 900 33000 500 3), (P 'ArcadeTest.exe' 20 40.4 5500 10000 2500 4)) }
    [ordered]@{ name = 'nobody named, the same test'; seconds = 120; programs = @((P 'Arcade.exe' 10 1.2 900 33000 500 3), (P 'ArcadeTest.exe' 20 40.4 5500 10000 2500 4)) }
    [ordered]@{ name = 'a slow game named beside a busy program'; seconds = 80; game = 'SlowGame.exe'; programs = @((P 'SlowGame.exe' 10 3.6 800 80000 9000 5), (P 'Wallpaper.exe' 20 1.1 9000 7000 1000 6)) }
    [ordered]@{ name = 'two that are nearly alike'; seconds = 60; programs = @((P 'One.exe' 10 2.2 3000 12000 4000 8), (P 'Two.exe' 20 3.3 2000 15000 4000 9)) }
    [ordered]@{ name = 'a loading screen'; seconds = 60; programs = @(P 'Game.exe' 20 4.4 1500 15000 2000 10 $long) }
    [ordered]@{ name = 'two processes of one name'; seconds = 60; programs = @((P 'Game.exe' 20 2.5 2500 14000 2000 11), (P 'game.EXE' 21 2.7 900 14000 2000 12)) }
    [ordered]@{ name = 'a program on the list of launchers, never found by itself'; seconds = 60; programs = @((P 'steamwebhelper.exe' 10 1.4 3000 15000 1000 13), (P 'Game.exe' 20 4.1 400 60000 1000 14)) }
    [ordered]@{ name = 'one chosen afterwards'; seconds = 120; app = 'arcade.exe'; programs = @((P 'Arcade.exe' 10 1.2 900 33000 500 3), (P 'ArcadeTest.exe' 20 40.4 5500 10000 2500 4)) }
    [ordered]@{ name = 'one chosen that is not there'; seconds = 120; app = 'Other'; programs = @((P 'Arcade.exe' 10 1.2 900 33000 500 3), (P 'ArcadeTest.exe' 20 40.4 5500 10000 2500 4)) }
    [ordered]@{ name = 'named, but it drew nothing'; seconds = 60; game = 'Elsewhere'; programs = @(P 'Game.exe' 20 2.5 2500 14000 2000 11) }
    [ordered]@{ name = 'no game at all'; seconds = 60; programs = @() }
    [ordered]@{ name = 'still drawing at the limit'; seconds = 200; maxSeconds = 90; programs = @(P 'Game.exe' 20 4.5 5600 14000 2000 15) }
    [ordered]@{ name = 'over long before the limit'; seconds = 200; maxSeconds = 90; programs = @(P 'Game.exe' 20 4.5 2000 14000 2000 15) }
)
$measured = foreach ($s in $scenarios) {
    $csv = Join-Path $dir 'capture.csv'
    $lines = @('Application,ProcessID,SwapChainAddress,PresentMode,TimeInQPC,MsBetweenPresents,MsBetweenDisplayChange')
    $lines += @($s.programs | ForEach-Object { New-FrameTime $_ } | Sort-Object At | ForEach-Object {
            "$($_.Process),$($_.Id),0x$($_.Id),Composed: Flip,$(50000000000 + 10 * $_.At),$(($_.Us / 1000.0).ToString('F4', $inv)),NA" })
    [IO.File]::WriteAllLines($csv, $lines)
    $max = if ($s['maxSeconds']) { $s['maxSeconds'] } else { 7200 }
    $record = [pscustomobject]@{ startUtc = $t0.ToString('o'); maxSeconds = $max; clock = [pscustomobject]@{ utc = $t0.ToString('o'); qpc = 50000000000; frequency = 10000000 } }
    $out = [ordered]@{}; foreach ($k in $s.Keys) { $out[$k] = $s[$k] }; $out['programs'] = @($s.programs)
    try {
        $m = Measure-BenchmarkCapture -Path $csv -Record $record -Game "$($s['game'])" -App ("$($s['app'])" -replace '\.exe$') -ExcludePattern $exclude -Start $t0 -End $t0.AddSeconds($s.seconds)
        $whole = Get-BenchmarkResult -Session ([pscustomobject]@{ host = 'MADE-UP-PC' }) -Measured $m -Game "$($s['game'])" -Start $t0 -End $t0.AddSeconds($s.seconds) -ExcludePattern $exclude
        $out['app_measured'] = $m.App; $out['source'] = $m.Source; $out['idle'] = $m.IdleSeconds; $out['notes'] = @($m.Notes); $out['candidates'] = @($m.Candidates)
        $out['drawing'] = if ($m.Window) { , @(($m.Window.Start - $t0).TotalSeconds, ($m.Window.End - $t0).TotalSeconds) } else { $null }
        $out['results'] = $whole.Results; $out['measured'] = $m.Results
    } catch { $out['error'] = $_.Exception.Message }
    $out
}

# ---------------------------------------------------------------- made-up sensor values, in a real InfluxDB 1.x
$points = New-Object System.Collections.Generic.List[string]
$script:x = 42L
function V([double]$From, [double]$Span) { $script:x = ($script:x * 1103515245 + 12345) % 2147483648; $From + [math]::Round($Span * (($script:x -shr 8) % 1000) / 1000, 3) }
function Add-Reading([string]$Pc, [datetime]$At, [string]$Component, [string]$Sensor, [string]$Reading, [string]$Unit, [double]$Value, [hashtable]$More = @{}) {
    $tags = [ordered]@{ host = $Pc; component = $Component; sensor = $Sensor; reading = $Reading; unit = $Unit; source = 'kernel' }
    foreach ($k in $More.Keys) { $tags[$k] = $More[$k] }
    $points.Add((ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $tags -Fields @{ value = $Value } -Timestamp $At))
}
# The PCs: which graphics cards (index, load), a processor's temperature or not, games, and seconds without any data.
$pcs = @(
    @{ Name = 'MADE-UP-PC'; Gpus = @(@(0, 88), @(1, 3)); Cpu = $true; Games = @(@('Game.exe', 0, 300, 90), @('Launcher.exe', 0, 60, 30), @('steamwebhelper.exe', 0, 300, 20)); Hole = @(140, 190) }
    @{ Name = 'two-cards'; Gpus = @(@(0, 60), @(1, 66)); Cpu = $true; Games = @(); Hole = @() }
    @{ Name = 'idle'; Gpus = @(@(0, 1), @(1, 0)); Cpu = $true; Games = @(); Hole = @() }
    @{ Name = "O'Neill's \PC"; Gpus = @(); Cpu = $false; Games = @(, @('Some Game, Part=2.exe', 0, 300, 60)); Hole = @() }
)
foreach ($pc in $pcs) {
    for ($s = 0; $s -lt 300; $s += 10) {
        if ($pc.Hole.Count -and $s -ge $pc.Hole[0] -and $s -lt $pc.Hole[1]) { continue }
        $at = $t0.AddSeconds($s).AddMilliseconds(123); $n = $pc.Name
        if ($pc.Cpu) {
            Add-Reading $n $at cpu cpu cpu_package_temperature celsius (V 60 20) @{ cpuIndex = '0' }
            Add-Reading $n $at cpu cpu cpu_package_power watt (V 70 50) @{ cpuIndex = '0' }
        }
        foreach ($g in $pc.Gpus) {
            $i = "$($g[0])"; $tags = @{ gpuIndex = $i; gpuKind = $(if ($i -eq '0') { 'discrete' } else { 'integrated' }) }
            Add-Reading $n $at gpu "gpu[$i]" gpu_core_usage percent (V $g[1] 4) $tags
            Add-Reading $n $at gpu "gpu[$i]" gpu_temperature celsius (V 50 20) $tags
            Add-Reading $n $at gpu "gpu[$i]" gpu_hot_spot_temperature celsius (V 60 25) $tags
            Add-Reading $n $at gpu "gpu[$i]" gpu_power watt (V 200 80) $tags
            Add-Reading $n $at gpu "gpu[$i]" gpu_core_clock mhz (V 2400 300) $tags
        }
        Add-Reading $n $at system system system_memory_load percent (V 40 9)
        Add-Reading $n $at drive 'drive[example_nvme_1tb]' drive_temperature celsius (V 35 9) @{ driveId = 'example_nvme_1tb' }
        Add-Reading $n $at network 'nic[lan0]' nic_rate bytes_per_second (V 1000 900) @{ nicName = 'lan0'; op = 'download' }
        foreach ($g in $pc.Games) {
            if ($s -lt $g[1] -or $s -ge $g[2]) { continue }
            $slug = ($g[0].ToLower() -replace '[^a-z0-9]+', '_').Trim('_')
            Add-Reading $n $at other "other[presentmon_$slug]" framerate_presented_avg fps (V $g[3] 9) @{ process = $g[0] }
            Add-Reading $n $at other "other[presentmon_$slug]" framerate_presented_1_low fps (V ($g[3] / 2) 9) @{ process = $g[0] }
        }
        $points.Add((ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags ([ordered]@{ host = $n; source = 'kernel' }) -Timestamp $at `
                    -Fields ([ordered]@{ readings = 20; written = 20; errors = 0; poll_ms = 12; state = 'ok' })))
    }
}
$note = [ordered]@{ title = '=1+1, said "Somebody"'; text = "a note of two`nlines" }
$points.Add((ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ host = 'MADE-UP-PC'; category = 'note'; kind = 'note' }) -Fields $note -Timestamp $t0.AddSeconds(33)))

# ---------------------------------------------------------------- results as they go to InfluxDB, and the sessions beside each other
$sessions = @(
    [pscustomobject]@{ id = '20261208-200000-a-run-with-notes'; name = 'A run, "with" notes'; notes = 'new driver'; host = 'MADE-UP-PC'; status = 'completed'; start = $t0.ToString('o'); end = $t0.AddSeconds(300).ToString('o') }
    [pscustomobject]@{ id = '20261208-210000-another'; name = 'Another'; notes = ''; host = 'MADE-UP-PC'; status = 'interrupted'; start = $t0.ToString('o'); end = $t0.AddSeconds(8535).ToString('o') }
    [pscustomobject]@{ id = '20261208-220000-short'; name = 'Short'; notes = ''; host = 'MADE-UP-PC'; status = 'aborted'; start = $t0.ToString('o'); end = $t0.AddMilliseconds(42500).ToString('o') }
    [pscustomobject]@{ id = '20261208-230000-minutes'; name = 'Minutes'; notes = ''; host = 'MADE-UP-PC'; status = 'completed'; start = $t0.ToString('o'); end = $t0.AddSeconds(135).ToString('o') }
)
$made = @($measured | Where-Object { -not $_['error'] })
$from = 0, 1, 3, 7
$lineOf = for ($i = 0; $i -lt $sessions.Count; $i++) {
    $s = $sessions[$i]; $s | Add-Member results $made[$from[$i]].results
    $line = ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $s.host; benchmark = $s.name; session = $s.id; status = $s.status }) -Fields (Get-BenchmarkField -Session $s) -Timestamp (ConvertTo-LocalTime $s.end)
    [ordered]@{ session = $s; start = (ConvertTo-BenchmarkStartLine -Session $s); result = $line; span = (ConvertTo-BenchmarkSpanLine -Session $s) }
}
foreach ($l in $lineOf) { $points.Add($l.start); $points.Add($l.result); $points.Add($l.span) }
$compare = foreach ($pair in @(0, 1), @(1, 0), @(0, 3), @(2, 2)) {
    $b = $sessions[$pair[0]]; $c = $sessions[$pair[1]]
    [ordered]@{ baseline = $pair[0]; candidate = $pair[1]; rows = @(Compare-BenchmarkResult -Baseline $b.results -Candidate $c.results); warnings = @(Get-BenchmarkComparisonWarning -Baseline $b -Candidate $c) }
}

$null = Invoke-RestMethod -Method Post -Uri "$InfluxUrl/query" -Body @{ q = 'DROP DATABASE wtf_made_up' }
$null = Invoke-RestMethod -Method Post -Uri "$InfluxUrl/query" -Body @{ q = 'CREATE DATABASE wtf_made_up' }
$conn = [pscustomobject]@{ Url = $InfluxUrl; Major = 1; Database = 'wtf_made_up'; Organization = ''; Headers = @{} }
Write-WtfPoint -Connection $conn -Lines $points.ToArray()

# Every query of the telemetry with InfluxDB's answer, so that the tests can give the same answers.
$asked = [ordered]@{}
& (Get-Module Benchmark) { param($Asked)
    $script:Asked = $Asked; $script:Ask = (Get-Command Invoke-WtfQuery).ScriptBlock
    function script:Invoke-WtfQuery { param($Connection, [string]$Query, [switch]$Post) $r = & $script:Ask -Connection $Connection -Query $Query; if ($Query -notmatch 'FROM "hwinfo"') { $script:Asked[$Query] = $r }; $r }
} $asked
$windows = @(
    @{ pc = 'MADE-UP-PC'; from = 0; to = 300 }, @{ pc = 'MADE-UP-PC'; from = 22.25; to = 117.9; game = 'Game' }, @{ pc = 'MADE-UP-PC'; from = 0; to = 300; game = 'Elsewhere'; gpu = 1 }
    @{ pc = 'two-cards'; from = 0; to = 300 }, @{ pc = 'idle'; from = 0; to = 300 }, @{ pc = "O'Neill's \PC"; from = 0; to = 300 }, @{ pc = 'nobody'; from = 0; to = 300 }
)
$telemetry = foreach ($w in $windows) {
    $gpu = if ($null -ne $w.gpu) { $w.gpu } else { -1 }
    $r = Get-BenchmarkTelemetry -Connection $conn -HostName $w.pc -Start $t0.AddSeconds($w.from) -End $t0.AddSeconds($w.to) -Game "$($w.game)" -Gpu $gpu -ExcludePattern $exclude
    [ordered]@{ pc = $w.pc; from = $w.from; to = $w.to; game = "$($w.game)"; gpu = $gpu; results = $r }
}
# Whole results: the frames and the sensor values of the time in which the program was drawing.
$whole = foreach ($n in 0, 5, 11) {
    $s = $measured[$n]
    $m = [pscustomobject]@{ App = $s.app_measured; Source = $s.source; Exact = $s.results.exact; Results = $s.measured; Notes = $s.notes; IdleSeconds = $s.idle
        Window = $(if ($s.drawing) { [pscustomobject]@{ Start = $t0.AddTicks([long][math]::Round($s.drawing[0] * 1e7)); End = $t0.AddTicks([long][math]::Round($s.drawing[1] * 1e7)) } }) }
    $r = Get-BenchmarkResult -Session ([pscustomobject]@{ host = 'MADE-UP-PC'; gpu = -1 }) -Measured $m -Connection $conn -Game '' -Start $t0 -End $t0.AddSeconds($s.seconds) -ExcludePattern $exclude
    [ordered]@{ scenario = $n; results = $r.Results }
}
$cards = foreach ($l in @{}, @{ 0 = 50 }, @{ 0 = 90; 1 = 4 }, @{ 0 = 70; 1 = 60 }, @{ 0 = 1; 1 = 2 }, @{ 0 = 30; 1 = 15 }) {
    foreach ($r in -1, 1) { [ordered]@{ loads = @($l.Keys | ForEach-Object { , @($_, $l[$_]) }); requested = $r; chosen = (Select-BenchmarkGpu -Loads $l -Requested $r) } }
}
$names = foreach ($n in 'Cyberpunk built-in, RT Overdrive', '  ', '***', ('long ' * 30), 'Ünïcode 42') { [ordered]@{ name = $n; id = (New-BenchmarkSessionId -Name $n -Start ([datetime]::new(2026, 12, 8, 21, 14, 5))) } }

$save = { param($File, $Value) [IO.File]::WriteAllText((Join-Path $PSScriptRoot $File), (($Value | ConvertTo-Json -Depth 12 -Compress) -replace '(?<=[\]}]),(?="[a-z_]+":)|(?<=[}"]),(?=[{"]wtf_)|(?<=\}),(?=\{"(name|pc|session)")', ",`n") + "`n") }
& $save 'benchmark-windows.json' ([ordered]@{ about = 'Made by benchmark-windows.ps1 with the code of the Windows edition. Every value is made up.'; exclude = $exclude; scenarios = @($measured); cards = @($cards)
        ids = @($names); sessions = @($lineOf); compare = @($compare); telemetry = @($telemetry); whole = @($whole); answers = $asked; points = $points.ToArray() })

# ---------------------------------------------------------------- exports
# What InfluxDB is asked and answers, here too.
$csv = [ordered]@{}; $keys = [ordered]@{}
& (Get-Module Diagnostics) { param($Csv, $Keys)
    $script:Csv = $Csv; $script:Keys = $Keys; $script:Save = (Get-Command Save-InfluxCsv).ScriptBlock; $script:Ask = (Get-Command Invoke-WtfQuery).ScriptBlock
    function script:Save-InfluxCsv { param($Connection, $Query, $Path, $MaxBytes) $r = & $script:Save -Connection $Connection -Query $Query -Path $Path -MaxBytes $MaxBytes; $script:Csv[$Query] = [IO.File]::ReadAllText($Path); $r }
    function script:Invoke-WtfQuery { param($Connection, [string]$Query) $r = & $script:Ask -Connection $Connection -Query $Query; $script:Keys[$Query] = $r; $r }
} $csv $keys
$exports = foreach ($minutes in 5, 120) {
    $plan = Get-DiagnosticsPlan -Start $t0 -End $t0.AddMinutes($minutes)
    foreach ($mode in 'Shareable', 'Full') {
        if ($mode -eq 'Full' -and $minutes -ne 5) { continue }
        $files = [ordered]@{}
        foreach ($m in 'wtf_sensor', 'wtf_collector_health', 'wtf_annotation', 'wtf_benchmark', 'wtf_benchmark_span') {
            $out = Join-Path $dir "$m.csv"; Remove-Item -LiteralPath $out -ErrorAction Ignore
            $r = Export-DiagnosticsMeasurement -Connection $conn -Measurement $m -HostName 'MADE-UP-PC' -Plan $plan -RawDir (New-Item -ItemType Directory -Force (Join-Path $dir 'raw')).FullName -OutDir $dir -Mode $mode -KnownValues 'MADE-UP-PC'
            if ($r.status -eq 'failed') { throw "$m failed: $($r.detail)" }
            $files[$m] = [ordered]@{ status = $r.status; resolution = $r.resolution; rows = $r.rows; series = $r.series; firstTime = $r.firstTime; lastTime = $r.lastTime
                csv = $(if (Test-Path -LiteralPath $out) { [IO.File]::ReadAllText($out) }) }
        }
        [ordered]@{ minutes = $minutes; mode = $mode; seconds = $plan.IntervalSeconds; files = $files }
    }
}
$cells = foreach ($v in '=1+1', '-5.5', '-x', '@a', '+1e3', 'a "b", c', ' lead', "two`nlines", '') { [ordered]@{ text = $v; csv = [Wtf.DiagCsv]::Quote([Wtf.DiagCsv]::NoFormula($v)) } }
& $save 'export-windows.json' ([ordered]@{ about = 'Made by benchmark-windows.ps1 with the code of the Windows edition, from the points in benchmark-windows.json.'; cells = @($cells); keys = $keys; csv = $csv; exports = @($exports) })
Remove-Item -LiteralPath $dir -Recurse
