<#
.SYNOPSIS
Integration tests against real, temporary InfluxDB 1.x / 2.x / 3.x servers and Grafana.

.DESCRIPTION
For each InfluxDB version:
1. downloads the pinned server (dependencies.json, SHA-256 verified; $env:WTF_DOWNLOAD_CACHE is used
   when set) and starts it on a free loopback port with a throw-away data folder;
2. writes synthetic telemetry generated from a fixture hardware profile (tests/Fixtures.psm1):
   every HWiNFO reading, nvidia_smi, Windows counters, collector self-monitoring, two Windows events,
   PCIe recoveries, an annotation and a benchmark result;
3. runs every query of the generated dashboard (0 errors required; key panels must return data);
4. runs the scripts that read InfluxDB: Get-IncidentReport.ps1 (expected findings), the benchmark
   telemetry summary, Add-Annotation.ps1 (write + read back);
5. writes three PCs with the 2.0 collector (wtf_sensor) to a second database that never holds the 1.x
   measurement hwinfo, and checks that every query of their 2.0 dashboards and case displays returns
   the values of the readings it names, and no others;
6. writes 1.x PCs, 2.0 PCs, and both with one upgraded PC (a database per mix), and checks that the All PCs
   overview lists each PC once and that each alert rule is active for the PCs it should be and no other.
With Grafana (1.x only), the dashboard is imported through the API and its queries are run
through Grafana's own query endpoint, so Grafana's macro expansion ($timeFilter, $__interval) is
exercised as well.

Nothing outside the work folder is changed; every server is stopped at the end (-Keep leaves them). On a PC
with WTFA installed, its data folder is never read: the steps have an empty ProgramData folder of their own.
Exit code: 0 = all passed, 1 = failures.

.EXAMPLE
.\tests\Invoke-Integration.ps1
.\tests\Invoke-Integration.ps1 -Versions 1 -Grafana:$false
#>
[CmdletBinding()]
param(
    [ValidateSet('1', '2', '3')][string[]]$Versions = @('1', '2', '3'),
    [bool]$Grafana = $true,
    [string]$WorkDir,
    [string]$ResultPath,              # JSON summary (CI artifact)
    [switch]$Keep,
    [string]$StandIn                  # only for the script itself: the ProgramData folder of the steps
)
$ErrorActionPreference = 'Stop'
if (-not $StandIn) {
    # The steps run the product's scripts, which take what they are not given from a WTFA installed on this PC: elevated, its
    # sign-in too. So everything below runs in a second call of this script, where ProgramData is an empty folder.
    Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
    $self = $PSCommandPath; $given = $PSBoundParameters
    Invoke-WithStandInProgramData { param($Folder) & $self @given -StandIn $Folder }
    exit $LASTEXITCODE
}
if ($env:ProgramData -cne $StandIn -or (Test-Path -LiteralPath (Join-Path $StandIn 'wintelefluxana'))) { throw 'Leave out -StandIn: the script calls itself with it.' }
$repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $repo 'src\scripts\Wtf.Common.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Influx.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Benchmark.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Fixtures.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\HardwareProfile.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\Diagnostics.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\DashboardKit.psm1') -Force      # Get-PcDashboardUid, Get-PcCaseDisplayUid
Import-Module (Join-Path $repo 'src\scripts\Dashboards.psm1') -Force        # New-WtfDashboardSet
Import-Module (Join-Path $repo 'src\scripts\SensorChoices.psm1') -Force
Import-Module (Join-Path $repo 'src\scripts\CollectorInstall.psm1') -Force  # ConvertFrom-CollectorHealth
if (-not $WorkDir) { $WorkDir = Join-Path ([IO.Path]::GetTempPath()) ("wtf-it-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path
Write-Host "Work folder: $WorkDir"

$script:Results = New-Object Collections.Generic.List[object]
$script:Procs = New-Object Collections.Generic.List[object]
function Test-Step([string]$Name, [scriptblock]$Body, [bool]$If = $true) {
    # Returns $true when the step passed. -If $false records it as skipped (a prerequisite failed).
    if (-not $If) {
        $script:Results.Add([pscustomobject]@{ Name = $Name; Passed = $false; Detail = 'skipped: an earlier step failed'; Seconds = 0 })
        Write-Host "  [-] $Name - skipped (an earlier step failed)" -ForegroundColor Red
        return $false
    }
    $gs = $script:grafanaServer
    if ($gs -and -not $gs.Process -and -not $gs.StartError -and $gs.Unpacking.IsCompleted -and $conns.ContainsKey('1')) {
        try { Start-GrafanaServer } catch { $gs.StartError = "$_" }      # reported by the step 'Grafana starts'
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { $detail = & $Body; $ok = $true } catch { $ok = $false; $detail = "$_ (at $(Split-Path -Leaf $_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber))" }
    $script:Results.Add([pscustomobject]@{ Name = $Name; Passed = $ok; Detail = "$detail"; Seconds = [math]::Round($sw.Elapsed.TotalSeconds, 1) })
    Write-Host ("  [{0}] {1}{2}" -f $(if ($ok) { '+' } else { '-' }), $Name, $(if ($detail) { " - $detail" })) -ForegroundColor $(if ($ok) { 'Green' } else { 'Red' })
    $ok
}
function Assert([bool]$Condition, [string]$Message) { if (-not $Condition) { throw $Message } }
function Wait-Url([string]$Url, [int]$Seconds = 60, [hashtable]$Headers = @{}) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        try { $null = Invoke-WebRequest -UseBasicParsing -Uri $Url -Headers $Headers -TimeoutSec 5; return $true }
        catch { if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 401) { return $true }; Start-Sleep -Milliseconds 100 }
    }
    $false
}
function Start-Server([string]$Name, [string]$Exe, [string[]]$Arguments, [hashtable]$Environment = @{}) {
    $saved = @{}
    foreach ($k in $Environment.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, $Environment[$k]) }
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $Arguments -PassThru -WindowStyle Hidden -WorkingDirectory (Split-Path -Parent $Exe) `
            -RedirectStandardOutput (Join-Path $WorkDir "$Name.out") -RedirectStandardError (Join-Path $WorkDir "$Name.err")
    } finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) } }
    $script:Procs.Add($p); $p
}
function Get-Server([string]$Dependency) {
    $dir = Join-Path $WorkDir "dl-$Dependency"
    (Save-WtfDependency -Name $Dependency -Directory $dir).Executable
}
function Quote([string]$a) { if ($a -match '[\s"]') { '"' + $a.Replace('"', '\"') + '"' } else { $a } }

# Grafana's archive holds 15,000 files, and its first start makes its database: both are done while the InfluxDB steps
# run. It is downloaded, checked and unpacked in the background; Test-Step starts it once that is done.
$script:grafanaServer = $null
if ($Grafana -and $Versions -contains '1') {
    $script:grafanaServer = [pscustomobject]@{ Shell = [powershell]::Create(); Unpacking = $null; Process = $null; StartError = $null
        Port = 0; Url = ''; Password = 'It-' + [guid]::NewGuid().ToString('N').Substring(0, 16) }
    $null = $script:grafanaServer.Shell.AddScript({ param($Common, $Directory)
            $ErrorActionPreference = 'Stop'; Import-Module $Common
            (Save-WtfDependency -Name 'grafana' -Directory $Directory).Executable }).AddArgument((Join-Path $repo 'src\scripts\Wtf.Common.psm1')).AddArgument((Join-Path $WorkDir 'dl-grafana'))
    $script:grafanaServer.Unpacking = $script:grafanaServer.Shell.BeginInvoke()
}
# ------------------------------------------------------------------ fixture data and dashboard
$profilePath = Join-Path $PSScriptRoot 'fixtures\profiles\v1-rtx5090-amd.json'
$hwProfile = Read-HardwareProfile -Path $profilePath
$hostName = 'IT-TEST-PC'
$otherHost = 'IT-OTHER-PC'
# Fixture data ends "now" for each server: panels like "Pipeline status (last 3 min)" need fresh points,
# and a slow runner can take minutes between servers.
function New-ItFixture {
    $script:end = (Get-Date).AddSeconds(-30)
    $script:lines = @(New-FixtureTelemetry -HardwareProfile $hwProfile -HostName $hostName -Minutes 20 -StepSeconds 10 -End $script:end)
    $script:lines += ConvertTo-LineProtocol -Measurement 'gpu_pcie_health' -Tags ([ordered]@{ host = $hostName; gpu = '0' }) -Fields ([ordered]@{ recoveries = [long]2; recoveries_under_load = [long]1; recoveries_link_transition = [long]1; recoveries_low_load = [long]0; recoveries_unclassified = [long]0; recoveries_other = [long]1 }) -Timestamp $script:end.AddMinutes(-8)
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ host = $hostName; category = 'gpu-driver'; kind = 'detected' }) -Fields ([ordered]@{ title = 'GPU 0 driver changed'; text = '591.44 -> 596.02' }) -Timestamp $script:end.AddMinutes(-15)
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $hostName; benchmark = 'IT bench'; session = 'it-1'; status = 'completed' }) -Fields ([ordered]@{ text = 'Benchmark completed: IT bench'; fps_avg = 120.5; fps_1pct_low = 88.1; gpu_temp_max_c = 70.0; exact = $true }) -Timestamp $script:end.AddMinutes(-5)
    # One of each marker for another PC on the same server: a dashboard shows only the selected PC's.
    $o = [ordered]@{ host = $otherHost }; $t = $script:end.AddMinutes(-8); $tEnd = [DateTimeOffset]::new($script:end.AddMinutes(-6).ToUniversalTime()).ToUnixTimeMilliseconds()
    $script:lines += ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $otherHost; Source = 'nvlddmkm'; EventID = '153'; Level = '2' }) -Fields ([ordered]@{ Message = 'other PC'; Data_1 = ''; Data_2 = '' }) -Timestamp $t
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_annotation' -Tags ([ordered]@{ host = $otherHost; category = 'fix'; kind = 'manual' }) -Fields ([ordered]@{ title = 'other PC'; text = 'other PC' }) -Timestamp $t
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_benchmark' -Tags ([ordered]@{ host = $otherHost; benchmark = 'other'; session = 'o-1'; status = 'completed' }) -Fields ([ordered]@{ text = 'other PC' }) -Timestamp $t
    $script:lines += ConvertTo-BenchmarkSpanLine -Session ([pscustomobject]@{ host = $otherHost; name = 'other'; id = 'o-1'; status = 'completed'; start = $t.ToUniversalTime().ToString('o'); end = $script:end.AddMinutes(-6).ToUniversalTime().ToString('o') })
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_collection_pause' -Tags ([ordered]@{ host = $otherHost; scope = 'remote' }) -Fields ([ordered]@{ title = 'Collection paused'; text = 'other PC'; time_end = [long]$tEnd }) -Timestamp $t
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_downtime' -Tags ([ordered]@{ host = $otherHost; kind = 'sleep' }) -Fields ([ordered]@{ title = 'Asleep'; text = 'other PC'; time_end = [long]$tEnd }) -Timestamp $t
    # This PC's spans: a benchmark (as Stop-Benchmark.ps1 sends it) and a downtime.
    $script:lines += ConvertTo-BenchmarkSpanLine -Session ([pscustomobject]@{ host = $hostName; name = 'IT bench'; id = 'it-1'; status = 'completed'; start = $script:end.AddMinutes(-7).ToUniversalTime().ToString('o'); end = $script:end.AddMinutes(-5).ToUniversalTime().ToString('o') })
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_collection_pause' -Tags ([ordered]@{ host = $hostName; scope = 'remote' }) -Fields ([ordered]@{ title = 'Collection paused'; text = 'Paused from the tray for 2 min (Telegraf stopped).'; time_end = [long]$tEnd }) -Timestamp $t
    $script:lines += ConvertTo-LineProtocol -Measurement 'wtf_downtime' -Tags ([ordered]@{ host = $hostName; kind = 'shutdown' }) -Fields ([ordered]@{ title = 'Off'; text = 'Shut down for 2 min until Windows started again.'; time_end = [long]$tEnd }) -Timestamp $t
}
$dashPath = Join-Path $WorkDir 'dashboard.json'
# Every fixture's hardware in one dashboard (as for several PCs): Intel and AMD GPU queries run too (no data for this host).
$allProfiles = @($profilePath) + @(Get-ChildItem (Join-Path $PSScriptRoot 'fixtures\profiles') -Filter *.json | Where-Object FullName -ne $profilePath | ForEach-Object FullName)
& (Join-Path $repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $allProfiles -OutFile $dashPath -WireView | Out-Null
$dash = Get-Content -LiteralPath $dashPath -Raw -Encoding UTF8 | ConvertFrom-Json
$alertPath = Join-Path $WorkDir 'alerts.yaml'
& (Join-Path $repo 'src\scripts\New-GrafanaAlerts.ps1') -DatasourceUid 'wtf-it-influx' -OutFile $alertPath -WireView -ExpectOnline 6>$null | Out-Null
$alertRules = @(((Get-Content -LiteralPath $alertPath -Encoding UTF8 | Where-Object { $_ -notmatch '^#' }) -join "`n" | ConvertFrom-Json).groups[0].rules)
Write-Host "Alert rules: $($alertRules.Count)"
$targets = foreach ($p in @($dash.panels) + @($dash.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } })) {
    if ($p.PSObject.Properties['targets']) { foreach ($t in $p.targets) { if ($t.PSObject.Properties['query']) { [pscustomobject]@{ Panel = $p.id; Title = $p.title; RefId = $t.refId; Query = $t.query; Format = $t.resultFormat } } } }
}
# The case display dashboard's tiles too (panel ids + 5000, so they do not mix with the full dashboard's).
$casePath = Join-Path $WorkDir 'case-display.json'
& (Join-Path $repo 'src\scripts\New-CaseDisplayDashboard.ps1') -ProfilePath $profilePath -OutFile $casePath -PresentMon | Out-Null
$targets = @($targets) + @(foreach ($p in @((Get-Content -LiteralPath $casePath -Raw -Encoding UTF8 | ConvertFrom-Json).panels)) {
    foreach ($t in $p.targets) { [pscustomobject]@{ Panel = 5000 + $p.id; Title = "case display: $($p.title)"; RefId = $t.refId; Query = $t.query; Format = $t.resultFormat } } })
# The All PCs overview (panel ids + 6000): one line per PC, so it must show this PC's data too.
$overviewPath = Join-Path $WorkDir 'overview.json'
& (Join-Path $repo 'src\scripts\New-OverviewDashboard.ps1') -OutFile $overviewPath | Out-Null
$targets = @($targets) + @(foreach ($p in @((Get-Content -LiteralPath $overviewPath -Raw -Encoding UTF8 | ConvertFrom-Json).panels)) {
    if ($p.PSObject.Properties['targets']) { foreach ($t in $p.targets) { [pscustomobject]@{ Panel = 6000 + $p.id; Title = "All PCs: $($p.title)"; RefId = $t.refId; Query = $t.query; Format = $t.resultFormat } } } })
Write-Host "Dashboard: $($targets.Count) queries (with the case display and the All PCs overview)"
$gpuRegex = [regex]::Escape('dGPU [#0]')
function Expand-Query([string]$q, [string]$timeFilter, [long]$fromMs, [long]$toMs) {
    # As Grafana: the browser fills in ${__from}/${__to} (the dashboard time range, epoch ms) and the variables; the backend $timeFilter.
    $q.Replace('${gpu:regex}', $gpuRegex).Replace('$timeFilter', $timeFilter).Replace('$__interval', '30s').Replace('${__from}', "$fromMs").Replace('${__to}', "$toMs") `
        -replace '/\^\$host\$/', "/^$hostName$/"
}
# Panels that must return data with the fixture (a broken pattern there would otherwise pass silently).
$mustHaveData = @(1001, 301, 401, 801, 802, 803, 5001, 5002, 5004, 5005, 5006, 5007, 6002, 6003, 6010, 6011, 6012, 6013, 6014, 6015)   # 500x: case display tiles, 60xx: All PCs

# ------------------------------------------------------------------ transition dashboard (1.x history and 2.0 data together)
# The reference machine's own dashboard with its transition map, for a PC of its own. Each 1.x reading of the map
# gets 10 minutes of 1.x points, then 10 minutes of 2.0 points: the same constant in the 1.x unit (entry i: 10 + i),
# written in the 2.0 unit. And a second 2.0 series under the same name (tag hwinfoReading), 1000 higher, which no
# query may read. Every transition query must then read both halves, and only its readings' constants.
# PresentMon is selected by process, not through the map: a game of its own gets 1.x and 2.0 points (and dwm.exe, the
# map's own, stays out of the game panels). Error counters and pin spreads are differences: 0 for constant values.
$transHost = 'IT-TRANSITION-PC'
$transMapPath = Join-Path $repo 'examples\transition-map.json'
$transDashPath = Join-Path $WorkDir 'transition-dashboard.json'
& (Join-Path $repo 'src\scripts\New-Dashboard.ps1') -ProfilePath (Join-Path $repo 'examples\hardware-profile.json') -OutFile $transDashPath -HostName $transHost -TransitionMapPath $transMapPath | Out-Null
$transDash = Get-Content -LiteralPath $transDashPath -Raw -Encoding UTF8 | ConvertFrom-Json
$transPanels = @(@($transDash.panels) + @($transDash.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }) | Where-Object { $_.PSObject.Properties['transformations'] })
$transEntries = @(((Get-Content -LiteralPath $transMapPath -Raw -Encoding UTF8) | ConvertFrom-Json).entries | Where-Object { [double]$_.factor -ne 0 })
$transConst = @{}; for ($i = 0; $i -lt $transEntries.Count; $i++) { $transConst["$($transEntries[$i].field)|$($transEntries[$i].sensorName)|$($transEntries[$i].readingName)"] = 10.0 + $i }
$transGame = 'itgame'
# The game's readings (1.x name, 2.0 name, unit): the ones the dashboard's game panels read, each with a constant.
$transGameReadings = @(@(Get-Content -LiteralPath $transMapPath -Raw -Encoding UTF8 | ConvertFrom-Json).entries | Where-Object { $_.sensorName -eq 'PresentMon [dwm.exe]' })
$transGameConst = @{}; for ($i = 0; $i -lt $transGameReadings.Count; $i++) { $transGameConst[$transGameReadings[$i].reading] = 2000.0 + $i }
Write-Host "Transition dashboard: $(@($transPanels | ForEach-Object { $_.targets }).Count) queries in $($transPanels.Count) panels, $($transEntries.Count) 1.x readings"
function New-TransitionFixture([datetime]$End) {
    $stamps = @(for ($s = 0; $s -lt 60; $s++) { Get-LineStamp $End.AddSeconds(-1200 + 20 * $s) })
    for ($i = 0; $i -lt $transEntries.Count; $i++) {
        $e = $transEntries[$i]; $c = 10.0 + $i
        $new = [ordered]@{ host = $transHost; component = $e.component; sensor = $e.sensor; reading = $e.reading; unit = $e.unit; source = 'hwinfo' }
        foreach ($p in $e.tags.PSObject.Properties) { $new[$p.Name] = [string]$p.Value }
        $decoy = [ordered]@{}; foreach ($k in $new.Keys) { $decoy[$k] = $new[$k] }; $decoy.hwinfoReading = '0000beef'
        # Constant values: a series' line is made once, and each point is that line with its time.
        $v1 = ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $transHost; sensorName = $e.sensorName; readingName = $e.readingName }) -Fields @{ $e.field = $c }
        $v2 = ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $new -Fields @{ value = $c * [double]$e.factor + [double]$e.offset }
        $v2Decoy = ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $decoy -Fields @{ value = ($c + 1000) * [double]$e.factor + [double]$e.offset }
        for ($s = 0; $s -lt 60; $s++) { if ($s -lt 30) { $v1 + $stamps[$s] } else { $v2 + $stamps[$s]; $v2Decoy + $stamps[$s] } }
    }
    for ($i = 0; $i -lt $transGameReadings.Count; $i++) {
        $e = $transGameReadings[$i]; $c = 2000.0 + $i
        $new = [ordered]@{ host = $transHost; component = 'other'; sensor = "other[presentmon_${transGame}_exe]"; reading = $e.reading; unit = $e.unit; source = 'hwinfo'; process = "$transGame.exe" }
        $v1 = ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $transHost; sensorName = "PresentMon [$transGame.exe]"; readingName = $e.readingName }) -Fields @{ other = $c }
        $v2 = ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $new -Fields @{ value = $c }
        for ($s = 0; $s -lt 60; $s++) { $(if ($s -lt 30) { $v1 } else { $v2 }) + $stamps[$s] }
    }
}
function Expand-TransitionQuery([string]$q) {
    # The dashboard variables, as the browser fills them in: the GPU dropdown's value is the index (the reference machine's "dGPU [#0]").
    $q.Replace('${gpu}', '0') -replace '/\^\$host\$/', "/^$transHost$/"
}
function Get-TransitionConstant([string]$query) {
    # The constants of the 1.x readings a transition query reads (from its hwinfo subqueries: field, sensor, reading).
    foreach ($m in [regex]::Matches($query, 'SELECT "(\w+)" AS "v" FROM "hwinfo" WHERE [^'']*"sensorName" = ''((?:[^''\\]|\\.)*)'' AND "readingName" = ''((?:[^''\\]|\\.)*)''')) {
        $k = $m.Groups[1].Value + '|' + ($m.Groups[2].Value -replace '\\(.)', '$1') + '|' + ($m.Groups[3].Value -replace '\\(.)', '$1')
        if (-not $transConst.ContainsKey($k)) { throw "query reads a 1.x reading not in the map: $k" }
        $transConst[$k]
    }
}
function Test-GameQuery([string]$query) { $query -match '"process"' }
function Get-TransitionWanted([string]$query) {
    # The values a transition query may answer: its readings' constants, or 0 for a difference of constants.
    if ($query -match 'non_negative_difference|AS "spread"') { return 0.0 }
    Get-TransitionConstant $query
}
function Test-LhmOnlyDatabase($Connection, [hashtable]$ConnArgs, [datetime]$End, [string]$OutDir) {
    <#
    A database only LibreHardwareMonitor PCs write to: no reading ever had the tag hwinfoReading, and in InfluxDB 3 a
    condition on a tag its table never held matches nothing. Returns what is wrong with the scripts' and the transition
    dashboard's answers, and in the last place how many transition queries were checked.
    #>
    $pc = @($sensorPcs | Where-Object Host -eq 'IT-LHM-PC')[0]
    & (Join-Path $repo 'src\scripts\Get-IncidentReport.ps1') -Start $End.AddMinutes(-8) -End $End -HostName $pc.Host -OutDir $OutDir -IntervalSeconds 10 @ConnArgs 6>$null | Out-Null
    $j = Get-ChildItem $OutDir -Filter *.json | Select-Object -First 1 | Get-Content -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($k in 'cpu_temp_max_c', 'gpu_temp_max_c', 'gpu_power_max_w', 'commit_max_pct') { if (-not $j.metrics.PSObject.Properties[$k]) { "incident report: no $k" } }
    $t = Get-BenchmarkTelemetry -Connection $Connection -HostName $pc.Host -Start $End.AddMinutes(-8) -End $End -SensorIntervalSec 10 -Gpu 0
    foreach ($k in 'cpu_temp_max_c', 'gpu_temp_max_c', 'gpu_power_avg_w', 'ram_used_max_pct', 'coverage_pct', 'sampled_fps_avg') { if (-not $t.Contains($k)) { "benchmark: no $k" } }
    $tf = "time >= '$($End.AddMinutes(-9).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))' AND time <= '$($End.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))'"
    $n = 0; $only = ' AND ' + (Get-FirstReadingFilter)
    foreach ($q in @($transPanels | ForEach-Object { $_.targets } | ForEach-Object { $_.query } | Where-Object { $_ -match '"wtf_sensor"' } | Select-Object -Unique)) {
        $q = $q.Replace('/^$host$/', "/^$($pc.Host)$/").Replace('${gpu:regex}', '0').Replace('${gpu}', '0')
        $parts = @(Read-SensorQuery $q.Replace($only, ''))
        if (-not @($parts | ForEach-Object { Get-MatchingReading $pc $_ '0' }).Count) { continue }
        $n++
        $r = Invoke-WtfQuery -Connection $Connection -Query $q.Replace('$timeFilter', $tf).Replace('$__interval', '30s')
        if (-not ($r.PSObject.Properties['series'] -and $r.series)) { "no data: $q" }
    }
    if ($n -lt 10) { "only $n transition queries match a LibreHardwareMonitor reading" }
    $n
}
function Test-Near([double]$a, [double]$b) { [math]::Abs($a - $b) -le 1e-6 * [math]::Max(1, [math]::Abs($b)) }
function Get-OffValue([double[]]$Values, [double[]]$Want) {
    <# The values that are near none of the wanted ones (Test-Near, without a call for every point). #>
    foreach ($v in $Values) {
        $near = $false
        foreach ($w in $Want) { if ([math]::Abs($v - $w) -le 1e-6 * [math]::Max(1, [math]::Abs($w))) { $near = $true; break } }
        if (-not $near) { $v }
    }
}

# ------------------------------------------------------------------ 2.0 dashboards (a database that never held 1.x data)
# Three PCs with the 2.0 collector and a database of their own: the reference machine with LibreHardwareMonitor, one with
# HWiNFO as its source (games, WireView, limits), and one whose device names hold quotes, slashes, regex characters and
# Grafana variables. Every reading has its own constant value, so an answer says which readings a query really read. Each
# also has the dashboard it gets with every third sensor hidden, whose queries leave those out (docs/sensor-choices.md).
$sensorDb = 'pcmetrics20'
$sensorPcs = @(
    [pscustomobject]@{ Host = 'IT-LHM-PC'; Base = 1000.0; Path = Join-Path $repo 'examples\sensor-profile-lhm.json'; Readings = @(); Game = 'synthetic-game.exe' }
    [pscustomobject]@{ Host = 'IT-HWINFO-PC'; Base = 5000.0; Path = Join-Path $WorkDir 'profile-hwinfo.json'; Readings = @(Get-HwinfoSensorReading) }
    [pscustomobject]@{ Host = 'IT-NAMES-PC'; Base = 9000.0; Path = Join-Path $WorkDir 'profile-names.json'; Readings = @(Get-HostileSensorReading) }
)
function Invoke-ScriptTogether([Collections.IDictionary]$Runs) {
    <# Runs scripts at the same time, one per processor: name -> @{ Path; Arguments }. Throws the first error, with the run's name. #>
    $pool = [runspacefactory]::CreateRunspacePool(1, [math]::Min([Environment]::ProcessorCount, 4)); $pool.Open()
    try {
        $started = @(foreach ($name in $Runs.Keys) {
                $shell = [powershell]::Create(); $shell.RunspacePool = $pool
                $null = $shell.AddScript({ param($Path, $Arguments) $ErrorActionPreference = 'Stop'; & $Path @Arguments }).AddArgument($Runs[$name].Path).AddArgument($Runs[$name].Arguments)
                [pscustomobject]@{ Name = $name; Shell = $shell; Running = $shell.BeginInvoke() } })
        foreach ($run in $started) {
            try { $null = $run.Shell.EndInvoke($run.Running) } catch { throw "$($run.Name): $($_.Exception.Message)" }
            if ($run.Shell.Streams.Error.Count) { throw "$($run.Name): $($run.Shell.Streams.Error[0])" }
        }
    } finally { foreach ($run in $started) { $run.Shell.Dispose() }; $pool.Dispose() }
}
$idFrom = [ordered]@{ Sensor = 0; CaseDisplay = 5000; Choices = 10000 }      # a PC's three dashboards, their panel ids kept apart
$runs = [ordered]@{}
foreach ($pc in $sensorPcs) {
    if ($pc.Readings.Count) { New-SensorFixtureProfile -Path $pc.Path -Readings $pc.Readings -NvidiaSmi $true | Out-Null }
    else {
        # The PC's own readings, and those of a game: its collector runs PresentMon.
        $p20 = Get-Content -LiteralPath $pc.Path -Raw -Encoding UTF8 | ConvertFrom-Json
        $pc.Readings = @($p20.Readings) + @($p20.ProcessReadings | ForEach-Object { New-SensorReading $_.component 'other[presentmon_synthetic_game_exe]' $_.reading $_.unit @{ process = $pc.Game } "PresentMon [$($pc.Game)]" })
    }
    $choices = Join-Path $WorkDir "$($pc.Host)-choices.json"
    $hide = @(for ($i = 0; $i -lt $pc.Readings.Count; $i += 3) { Get-SensorChoiceId -Reading $pc.Readings[$i] })
    Write-SensorChoice -Path $choices -Choice (New-SensorChoice -HiddenSensors $hide)
    foreach ($kind in $idFrom.Keys) {
        $made = @{ ProfilePath = $pc.Path; OutFile = Join-Path $WorkDir "$($pc.Host)-$kind.json" }
        if ($kind -eq 'Choices') { $made.ChoicesPath = $choices }
        $runs["$($pc.Host) $kind dashboard"] = @{ Path = Join-Path $repo "src\scripts\New-$(if ($kind -eq 'CaseDisplay') { $kind } else { 'Sensor' })Dashboard.ps1"; Arguments = $made }
    }
}
Invoke-ScriptTogether $runs
foreach ($pc in $sensorPcs) {
    $targets20 = @()
    foreach ($kind in $idFrom.Keys) {
        $file = Join-Path $WorkDir "$($pc.Host)-$kind.json"
        $made = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($kind -eq 'Sensor') { $pc | Add-Member -NotePropertyName Dashboard -NotePropertyValue $made }
        foreach ($p in @($made.panels) + @($made.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } })) {
            if (-not $p.PSObject.Properties['targets']) { continue }
            foreach ($t in $p.targets) { $targets20 += [pscustomobject]@{ Panel = "$kind $($p.id) '$($p.title)' $($t.refId)"; Id = $idFrom[$kind] + $p.id; Query = $t.query; Format = $t.resultFormat; Alias = $t.alias; Overrides = $p.fieldConfig.overrides } }
        }
    }
    $pc | Add-Member -NotePropertyName Targets -NotePropertyValue $targets20
    # Each reading's tags as Read-SensorSelection's Matches takes them ($null for a reading without a value, which is never written).
    $pc | Add-Member -NotePropertyName TagSets -NotePropertyValue @(foreach ($r in $pc.Readings) {
            if (-not $r.hasValue) { , $null; continue }
            $tags = New-Object 'Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
            foreach ($k in 'component', 'sensor', 'reading', 'unit', 'source') { $tags[$k] = "$($r.$k)" }
            foreach ($p in $r.tags.PSObject.Properties) { $tags[$p.Name] = "$($p.Value)" }
            , $tags })
    $pc | Add-Member -NotePropertyName Gpus -NotePropertyValue @(@($pc.Readings | ForEach-Object { Get-SensorTag $_ 'gpuIndex' } | Where-Object { $_ } | Select-Object -Unique) + '0' | Select-Object -Unique)
}
Write-Host "2.0 dashboards: $(@($sensorPcs | ForEach-Object { $_.Targets }).Count) queries for $($sensorPcs.Count) PCs"
function New-SensorItFixture([datetime]$End) { foreach ($pc in $sensorPcs) { New-SensorFixtureTelemetry -Readings $pc.Readings -HostName $pc.Host -Base $pc.Base -Minutes 10 -StepSeconds 10 -End $End } }
function Expand-SensorQuery($Pc, [string]$Query, [string]$Gpu, [long]$FromMs, [long]$ToMs) {
    # The dashboard variables, as the browser fills them in.
    $Query.Replace('/^$host$/', "/^$($Pc.Host)$/").Replace('${gpu}', $Gpu).Replace('${__from}', "$FromMs").Replace('${__to}', "$ToMs")
}
$script:selections = @{}; $script:expectations = @{}
function Get-MatchingReading($Pc, $Part, [string]$Gpu) {
    <# The positions of the PC's readings that a part of a query (Read-SensorQuery) selects. Each WHERE clause is read once. #>
    $selection = $script:selections[$Part.Where]
    if (-not $selection) { $selection = $script:selections[$Part.Where] = @(Read-SensorSelection "FROM ""wtf_sensor"" WHERE $($Part.Where)")[0] }
    for ($i = 0; $i -lt $Pc.TagSets.Count; $i++) {
        $tags = $Pc.TagSets[$i]
        if ($null -eq $tags) { continue }
        $tags['$gpu'] = $Gpu
        if ($selection.Matches($tags)) { $i }
    }
}
function Get-SensorExpectation($Pc, [string]$Query, [string]$Gpu) {
    <#
    What a query on wtf_sensor must answer: one value per series, from the readings its filters select (null when it is not
    a query on wtf_sensor). Exact: whether each value can be compared, which arithmetic such as a unit factor prevents.
    Worked out once per query: the same queries run against InfluxDB and through Grafana.
    #>
    $id = "$($Pc.Host)|$Gpu|$Query"
    if ($script:expectations.ContainsKey($id)) { return $script:expectations[$id] }
    $parts = @(Read-SensorQuery $Query)
    if (-not $parts.Count) { $script:expectations[$id] = $null; return }
    $s = $parts[0]
    $m = [regex]::Match($Query, '^SELECT (max|min|mean)\("value"\) FROM "wtf_sensor"')
    $kind = $m.Groups[1].Value
    $series = New-Object 'Collections.Generic.Dictionary[string,double]' ([StringComparer]::Ordinal)
    foreach ($i in @(Get-MatchingReading $Pc $s $Gpu)) {
        $name = @(foreach ($k in $s.GroupBy) { "$($Pc.TagSets[$i][$k])" }) -join "`n"
        $value = [double]($Pc.Base + $i)
        if (-not $series.ContainsKey($name)) { $series[$name] = $value; continue }
        if ($kind -eq 'mean') { throw "a mean of several readings: $Query" }
        $series[$name] = if ($kind -eq 'min') { [math]::Min($series[$name], $value) } else { [math]::Max($series[$name], $value) }
    }
    $script:expectations[$id] = [pscustomobject]@{ Exact = $m.Success; Keys = $s.GroupBy; Series = [double[]]@($series.Values) }
    $script:expectations[$id]
}
function Compare-SensorAnswer($Want, [object[]]$Got) {
    <# -Got: per returned series, its values. Returns what is wrong. #>
    $have = New-Object Collections.Generic.List[double[]]
    foreach ($series in $Got) { $values = [double[]]@(foreach ($x in $series) { if ($null -ne $x) { $x } }); if ($values.Count) { $have.Add($values) } }
    if (-not $Want.Series.Count) { if ($have.Count) { return "$($have.Count) series where none was expected" } else { return } }
    if (-not $have.Count) { return 'no data' }
    if (-not $Want.Exact) { return }
    foreach ($values in $have) { if (@(Get-OffValue $values $values[0]).Count) { return "one series holds several readings: $(@($values | Select-Object -Unique -First 3) -join ' ')" } }
    $a = @($Want.Series | Sort-Object | ForEach-Object { [math]::Round($_, 3) }) -join ' '; $b = @($have | ForEach-Object { [math]::Round($_[0], 3) } | Sort-Object) -join ' '
    if ($a -ne $b) { "values $b, expected $a" }
}
# Panels fed by Telegraf's own inputs and the collector's health line, which must have data as well.
$mustHaveData20 = @(103, 104, 107, 702, 801, 802, 803, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1101, 1102, 1103, 1104, 5004)

# ------------------------------------------------------------------ All PCs and the alert rules: 1.x PCs, 2.0 PCs, both
# A database per mix: only 1.x PCs (hwinfo), only 2.0 PCs (hwinfo never existed there), and both, with one PC upgraded
# from 1.x to 2.0. A PC's name says what it does: at its limits (HOT), just below them (WARM), stopped sending in one of
# three ways, off since two hours, or upgraded four minutes ago (UP).
# Each reading: 1.x sensor, reading and field; 2.0 component, sensor, reading, unit and tags; its value on a PC that is
# fine, at its limit, and just below it. The last four are what no overview panel may read: a second GPU and dwm.exe.
$mixReadings = @(
    , @('CPU [#0]: Test CPU', 'CPU (Tctl/Tdie)', 'temp', 'cpu', 'cpu', 'cpu_package_temperature', 'celsius', @{ cpuIndex = '0' }, 60.0, 99.0, 94.5)
    , @('CPU [#0]: Test CPU', 'CPU PPT', 'power', 'cpu', 'cpu', 'cpu_ppt_power', 'watt', @{ cpuIndex = '0' }, 80.0, 80.0, 80.0)
    , @('dGPU [#0]: Test GPU', 'GPU Temperature', 'temp', 'gpu', 'gpu[0]', 'gpu_temperature', 'celsius', @{ gpuIndex = '0'; gpuKind = 'discrete' }, 55.0, 75.0, 74.0)
    , @('dGPU [#0]: Test GPU', 'GPU Hot Spot Temperature', 'temp', 'gpu', 'gpu[0]', 'gpu_hot_spot_temperature', 'celsius', @{ gpuIndex = '0'; gpuKind = 'discrete' }, 70.0, 105.0, 99.5)
    , @('dGPU [#0]: Test GPU', 'GPU Core Load', 'usage', 'gpu', 'gpu[0]', 'gpu_core_usage', 'percent', @{ gpuIndex = '0'; gpuKind = 'discrete' }, 40.0, 99.0, 99.0)
    , @('dGPU [#0]: Test GPU', 'GPU Power', 'power', 'gpu', 'gpu[0]', 'gpu_power', 'watt', @{ gpuIndex = '0'; gpuKind = 'discrete' }, 200.0, 500.0, 480.0)
    , @('Test Board', '+12V', 'volt', 'board', 'board', 'board_voltage', 'volt', @{ rail = '12v' }, 12.05, 11.0, 11.45)
    , @('Thermal Grizzly WireView Pro II', 'Pin 1 Current', 'current', 'other', 'other[thermal_grizzly_wireview_pro_ii]', 'pin_1_current', 'ampere', @{}, 6.0, 10.0, 9.1)
    , @('PresentMon [synthetic-game.exe]', 'Framerate Presented (avg)', 'other', 'other', 'other[presentmon_synthetic_game_exe]', 'framerate_presented_avg', 'fps', @{ process = 'synthetic-game.exe' }, 120.0, 90.0, 100.0)
    , @('dGPU [#1]: Second GPU', 'GPU Temperature', 'temp', 'gpu', 'gpu[1]', 'gpu_temperature', 'celsius', @{ gpuIndex = '1'; gpuKind = 'discrete' }, 137.0, 137.0, 137.0)
    , @('dGPU [#1]: Second GPU', 'GPU Core Load', 'usage', 'gpu', 'gpu[1]', 'gpu_core_usage', 'percent', @{ gpuIndex = '1'; gpuKind = 'discrete' }, 137.0, 137.0, 137.0)
    , @('dGPU [#1]: Second GPU', 'GPU Power', 'power', 'gpu', 'gpu[1]', 'gpu_power', 'watt', @{ gpuIndex = '1'; gpuKind = 'discrete' }, 1370.0, 1370.0, 1370.0)
    , @('PresentMon [dwm.exe]', 'Framerate Presented (avg)', 'other', 'other', 'other[presentmon_dwm_exe]', 'framerate_presented_avg', 'fps', @{ process = 'dwm.exe' }, 937.0, 937.0, 937.0)
)
# Panel id of the overview -> what the upgraded PC's line must hold: its 1.x value and, after the upgrade, 1 more.
$mixPanelValue = @{ 10 = 60.0; 11 = 55.0; 13 = 40.0; 14 = 200.0; 15 = 80.0; 16 = 120.0 }
$mixPcs = [ordered]@{
    '1x'   = @('IT-V1-OK', 'IT-V1-HOT', 'IT-V1-STOP', 'IT-V1-OFF')
    '20'   = @('IT-V2-OK', 'IT-V2-HOT', 'IT-V2-WARM', 'IT-V2-NOWRITE', 'IT-V2-SILENT', 'IT-V2-OFF')
}
$mixPcs['both'] = @($mixPcs['1x']) + @($mixPcs['20']) + 'IT-UP'
function Get-MixKind([string]$Pc) { if ($Pc -eq 'IT-UP') { 'UP' } else { $Pc.Split('-')[-1] } }
function New-MixFixture([string[]]$Pcs, [datetime]$Now = (Get-Date)) {
    <# Line protocol up to 5 minutes ahead of -Now: what a rule or panel reads stays current while a slow runner gets to it. #>
    # The points of one time, every 20 s from 120 minutes before -Now; a running collector's counters are that time in s.
    $times = @(for ($s = 120 * 60; $s -ge -300; $s -= 20) { $at = $Now.AddSeconds(-$s); [pscustomobject]@{ Min = $s / 60.0; Stamp = Get-LineStamp $at; Counter = "$(([DateTimeOffset]$at).ToUnixTimeSeconds())" } })
    $counter = [long]987654321      # stands for the counter in a series' line
    foreach ($pc in $Pcs) {
        $kind = Get-MixKind $pc
        $level = switch ($kind) { 'HOT' { 9 } 'WARM' { 10 } default { 8 } }
        # Minutes before -Now (negative: ahead of it) in which each thing was sent.
        $old = @(40, 30); $on = @(30, -5)
        $v1 = $null; $v2 = $null; $written0 = $null; $gather = $on; $agent = $on; $stuck = $false
        switch -regex ($pc) {
            '^IT-V1-' { $v1 = $on }
            '^IT-V2-' { $v2 = $on }
            '^IT-UP$' { $v1 = @(30, 4); $v2 = @(3.9, -5) }
        }
        if ($kind -in 'STOP', 'NOWRITE', 'SILENT') { if ($v1) { $v1 = $old }; if ($v2) { $v2 = $old } }
        if ($kind -eq 'STOP' -or $kind -eq 'SILENT') { $gather = @(20, -5); $stuck = $true }
        if ($kind -eq 'NOWRITE') { $written0 = @(29, -5) }
        if ($kind -eq 'OFF') { $gather = $agent = @(120, 110); if ($v1) { $v1 = $gather }; if ($v2) { $v2 = $gather } }
        # The lines of each series, made once: every point is one of them with its time (and counter).
        $agentLine = ConvertTo-LineProtocol -Measurement 'internal_agent' -Tags @{ host = $pc } -Fields @{ metrics_gathered = $counter }
        $gatherLine = @{}
        foreach ($alias in 'hwinfo', 'wtf') {
            $gatherLine[$alias] = ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $pc; input = 'execd'; alias = $alias }) -Fields @{ metrics_gathered = $(if ($stuck) { [long]5000 } else { $counter }); errors = [long]0 }
        }
        $v1Lines = @(if ($v1) { foreach ($r in $mixReadings) { ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $pc; sensorName = $r[0]; readingName = $r[1] }) -Fields @{ $r[2] = [double]$r[$level] } } })
        $v2Lines = @(if ($v2) {
                foreach ($r in $mixReadings) {
                    $tags = [ordered]@{ host = $pc; component = $r[3]; sensor = $r[4]; reading = $r[5]; unit = $r[6]; source = 'hwinfo' }
                    foreach ($k in $r[7].Keys) { $tags[$k] = $r[7][$k] }
                    # The upgraded PC's 2.0 values are 1 higher, so its one line shows where each half is from.
                    ConvertTo-LineProtocol -Measurement 'wtf_sensor' -Tags $tags -Fields @{ value = [double]$r[$level] + $(if ($pc -eq 'IT-UP') { 1 } else { 0 }) }
                }
                ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags @{ host = $pc; source = 'hwinfo' } -Fields @{ readings = [long]$mixReadings.Count; written = [long]$mixReadings.Count; errors = [long]0; state = 'ok' } })
        $written0Line = ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags @{ host = $pc; source = 'hwinfo' } -Fields @{ readings = [long]0; written = [long]0; errors = [long]1; state = 'failed' }
        foreach ($t in $times) {
            $min = $t.Min
            if ($min -le $agent[0] -and $min -ge $agent[1]) { $agentLine.Replace("$counter", $t.Counter) + $t.Stamp }
            if ($min -le $gather[0] -and $min -ge $gather[1]) {
                $alias = if ($pc -like 'IT-V1-*' -or ($pc -eq 'IT-UP' -and $min -ge 4)) { 'hwinfo' } else { 'wtf' }
                $gatherLine[$alias].Replace("$counter", $t.Counter) + $t.Stamp
            }
            if ($v1 -and $min -le $v1[0] -and $min -ge $v1[1]) { foreach ($line in $v1Lines) { $line + $t.Stamp } }
            if ($v2 -and $min -le $v2[0] -and $min -ge $v2[1]) { foreach ($line in $v2Lines) { $line + $t.Stamp } }
            if ($written0 -and $min -le $written0[0] -and $min -ge $written0[1]) { $written0Line + $t.Stamp }
        }
    }
}
function Get-MixActive([string[]]$Pcs) {
    <# Rule title -> the PCs of a mix it must be active for. A rule not named: none. #>
    $want = @{}
    $add = { param($title, $pc) if (-not $want.ContainsKey($title)) { $want[$title] = @() }; $want[$title] += $pc }
    foreach ($pc in $Pcs) {
        $two = if ($pc -like 'IT-V2-*') { ' (2.0)' } else { '' }
        switch (Get-MixKind $pc) {
            'HOT' { foreach ($t in 'GPU hot spot or memory at its limit', 'CPU at its temperature limit', '12 V rail below the ATX limit', 'GPU power connector pin above its rating') { & $add "$t$two" $pc } }
            'STOP' { & $add 'HWiNFO data stopped' $pc }
            'NOWRITE' { & $add 'Sensor readings stopped (2.0)' $pc }
            'SILENT' { & $add 'Sensor collector stopped (2.0)' $pc }
            'OFF' { & $add 'Collector offline' $pc }
        }
    }
    $want
}
function Get-MixMissingRule([hashtable]$Want, [string[]]$Titles) {
    <# Rules that must be active for a PC and are not there at all: comparing rule by rule would not notice them. #>
    foreach ($t in @($Want.Keys | Sort-Object)) { if ($Titles -cnotcontains $t) { "no rule '$t' for [$($Want[$t] -join ', ')]" } }
}
function Compare-MixActive([hashtable]$Want, [string]$Title, [string[]]$Got) {
    $w = @(if ($Want.ContainsKey($Title)) { $Want[$Title] }) | Sort-Object
    $g = @($Got | Where-Object { $_ } | Sort-Object -Unique)
    # 'Collector offline' counts in 5-minute steps of the clock: just after a step a running PC has no point yet.
    $bad = if ($Title -eq 'Collector offline') { @($w | Where-Object { $g -cnotcontains $_ }).Count } else { ($w -join ',') -cne ($g -join ',') }
    if ($bad) { "'$Title' active for [$($g -join ', ')], expected [$($w -join ', ')]" }
}
function Get-MixRuleHost($Connection, $Rule) {
    <# The PCs a rule is over its threshold for: its query, reducer and threshold, evaluated as Grafana does. #>
    $a = $Rule.data[0]; $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $r = Invoke-WtfQuery -Connection $Connection -Query $a.model.query.Replace('$timeFilter', "time >= $($now - 1000 * [long]$a.relativeTimeRange.from)ms and time <= $($now)ms")
    $reducer = $Rule.data[1].model.reducer; $evaluator = $Rule.data[2].model.conditions[0].evaluator; $limit = [double]$evaluator.params[0]
    foreach ($series in @(if ($r.PSObject.Properties['series']) { $r.series })) {
        $values = @($series.values | ForEach-Object { $_[1] } | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
        if (-not $values.Count) { continue }
        $x = switch ($reducer) { 'sum' { ($values | Measure-Object -Sum).Sum } 'min' { ($values | Measure-Object -Minimum).Minimum } 'last' { $values[-1] } default { throw "reducer $reducer" } }
        if (($evaluator.type -eq 'gt' -and $x -gt $limit) -or ($evaluator.type -eq 'lt' -and $x -lt $limit)) { "$($series.tags.host)" }
    }
}
function New-ItDatabase([string]$Version, [string]$Url, [string]$Token, [string]$Name) {
    # 2.x: a bucket and the mapping InfluxQL needs; 3.x creates a database on the first write.
    if ($Version -eq '1') { $null = Invoke-InfluxQL -Url $Url -Query "CREATE DATABASE $Name" -Post }
    elseif ($Version -eq '2') {
        $h = @{ Authorization = "Token $Token" }
        $b = Invoke-RestMethod -Method Post -Uri "$Url/api/v2/buckets" -Headers $h -ContentType 'application/json' -Body (@{ name = $Name; orgID = $script:org2.id; retentionRules = @() } | ConvertTo-Json)
        $null = Invoke-RestMethod -Method Post -Uri "$Url/api/v2/dbrps" -Headers $h -ContentType 'application/json' -Body (@{ bucketID = $b.id; orgID = $script:org2.id; database = $Name; retention_policy = 'autogen'; default = $true } | ConvertTo-Json)
    }
}
# The All PCs overview's panels that read sensors, by id: Last data, Collecting now and the graphs.
$mixOverviewIds = 2, 3, 10, 11, 13, 14, 15, 16
$mixOverview = Get-Content -LiteralPath $overviewPath -Raw -Encoding UTF8 | ConvertFrom-Json
# Who the overview's "Collecting now" shows, and whether with data; who its graphs draw.
function Get-MixCollecting([string[]]$Pcs) { @($Pcs | Where-Object { (Get-MixKind $_) -in 'OK', 'HOT', 'WARM', 'UP', 'NOWRITE' } | Sort-Object) }
function Get-MixDrawn([string[]]$Pcs) { @($Pcs | Where-Object { (Get-MixKind $_) -in 'OK', 'HOT', 'WARM', 'UP' } | Sort-Object) }

# ------------------------------------------------------------------ per-version servers
$conns = @{}
function Write-FixtureLine {
    <#
    Loads test data. A busy CI runner can take longer than the 15 s a write gets, so: small batches, and one more try
    after a timeout only (the same lines again are the same points). Any other error fails at once.
    #>
    param([Parameter(Mandatory)]$Connection, [Parameter(Mandatory)][string[]]$Lines)
    for ($i = 0; $i -lt $Lines.Count; $i += 2000) {
        $batch = $Lines[$i..([math]::Min($i + 1999, $Lines.Count - 1))]
        try { Write-WtfPoint -Connection $Connection -Lines $batch }
        catch {
            # InfluxDB 2 says it in its answer ("unexpected error writing points to database: timeout"), not in the status.
            if ("$($_.Exception.Message) $((Get-HttpErrorText $_).Message)" -notmatch 'timed out|timeout') { throw }
            Write-Host "  A write of $($batch.Count) test lines timed out; trying once more."
            Start-Sleep -Seconds 5
            Write-WtfPoint -Connection $Connection -Lines $batch
        }
    }
    Wait-WtfPoint $Connection $Lines[-1]
}
function Wait-WtfPoint($Connection, [string]$Line) {
    <#
    Returns once a written line can be read. InfluxDB 3 makes writes queryable a moment after it has accepted them, in
    the order they were written; 1.x and 2.x do at once.
    #>
    if ($Line -notmatch '^([^, ]+)[, ].* (\d+)$') { throw "Not a line with a time: $Line" }
    $q = "SELECT * FROM ""$($Matches[1])"" WHERE time >= $($Matches[2])ns AND time <= $($Matches[2])ns LIMIT 1"
    $deadline = (Get-Date).AddSeconds(30)
    while ($true) {
        $r = Invoke-WtfQuery -Connection $Connection -Query $q
        if ($r.PSObject.Properties['series'] -and $r.series) { return }
        if ((Get-Date) -gt $deadline) { throw "a written point is not readable after 30 s: $Line" }
        Start-Sleep -Milliseconds 100
    }
}

function Get-FreshStatusLine {
    <#
    The last sample a host has in -Lines of what the "Pipeline status (last 3 min)" panels read, with the time -At: what a
    running collector would have sent by now. Loading the fixture and the queries before can take a slow runner longer
    than those 3 minutes, and then "no recent data" is the right answer.
    #>
    param([Parameter(Mandatory)][string[]]$Lines, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][string[]]$Measurement, [DateTime]$At = (Get-Date).AddSeconds(-2))
    $ns = "$(([DateTimeOffset]$At).ToUnixTimeMilliseconds())000000"
    foreach ($m in $Measurement) {
        # The panel counts the hwinfo field "temp", which only temperatures have.
        $rx = "^$([regex]::Escape($m)),(\S*,)?host=$([regex]::Escape($HostName))[, ]$(if ($m -eq 'hwinfo') { '(.*[ ,])?temp=' })"
        $last = @($Lines | Where-Object { $_ -match $rx }) | Select-Object -Last 1
        Assert ([bool]$last) "the fixture has no $m for $HostName"
        $last -replace ' \d+$', " $ns"
    }
}

function Start-GrafanaServer {
    # Waits for the unpacking, writes the configuration and starts the server, without waiting for its answer.
    $g = $script:grafanaServer
    $exe = "$($g.Shell.EndInvoke($g.Unpacking))"      # throws what Save-WtfDependency threw
    Assert ([bool]$exe) 'the Grafana archive was not unpacked'
    # Below the ports Windows gives to outgoing connections (49152 and up): the steps open many before Grafana listens on it.
    for ($try = 0; -not $g.Port; $try++) {
        $l = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, (Get-Random -Minimum 20000 -Maximum 45000))
        try { $l.Start(); $g.Port = $l.LocalEndpoint.Port } catch { if ($try -ge 50) { throw } } finally { $l.Stop() }
    }
    $g.Url = "http://127.0.0.1:$($g.Port)"
    $home_ = Split-Path -Parent (Split-Path -Parent $exe)
    $gd = Join-Path $WorkDir 'grafana'; foreach ($sub in 'data', 'logs', 'plugins') { New-Item -ItemType Directory -Force -Path (Join-Path $gd $sub) | Out-Null }
    $f = { param($p) $p.Replace('\', '/') }
    # Provisioning, as a user would set it up: the datasource and the generated alert file. The
    # alert file is the generator's output with its folder, group and uids renamed, so it does
    # not clash with the same rules pushed through the API below.
    $prov = Join-Path $gd 'provisioning'
    foreach ($sub in 'datasources', 'alerting', 'dashboards', 'plugins', 'notifiers') { New-Item -ItemType Directory -Force -Path (Join-Path $prov $sub) | Out-Null }
    $dsYaml = [ordered]@{ apiVersion = 1; datasources = @([ordered]@{ name = 'PC Metrics'; uid = 'wtf-it-influx'; type = 'influxdb'; access = 'proxy'; url = $conns['1'].Url; isDefault = $true
                jsonData = [ordered]@{ dbName = 'pcmetrics'; httpMode = 'GET'; version = 'InfluxQL' } }) }
    [IO.File]::WriteAllText((Join-Path $prov 'datasources\wtf.yaml'), ($dsYaml | ConvertTo-Json -Depth 6))
    $fileDoc = ((Get-Content -LiteralPath $alertPath -Encoding UTF8 | Where-Object { $_ -notmatch '^#' }) -join "`n") | ConvertFrom-Json
    $fileDoc.groups[0].name = 'PC health (file)'; $fileDoc.groups[0].folder = 'wintelefluxana (file)'
    Assert ($fileDoc.groups[0].interval -eq '1m') "the alert file's interval is $($fileDoc.groups[0].interval)"
    $fileDoc.groups[0].interval = '10s'      # as $ruleInterval below
    foreach ($r in $fileDoc.groups[0].rules) { $r.uid = 'f-' + $r.uid }
    [IO.File]::WriteAllText((Join-Path $prov 'alerting\wintelefluxana-alerts.yaml'), ($fileDoc | ConvertTo-Json -Depth 20), (New-Object Text.UTF8Encoding $false))
    $ini = Join-Path $gd 'grafana.ini'
    [IO.File]::WriteAllText($ini, "[paths]`ndata = $(& $f "$gd\data")`nlogs = $(& $f "$gd\logs")`nplugins = $(& $f "$gd\plugins")`nprovisioning = $(& $f $prov)`n[server]`nhttp_addr = 127.0.0.1`nhttp_port = $($g.Port)`n[analytics]`nreporting_enabled = false`ncheck_for_updates = false`ncheck_for_plugin_updates = false`n[plugins]`npreinstall_disabled = true`n[log]`nmode = file`nlevel = warn`n")
    $g.Process = Start-Server 'grafana' $exe @('server', '--homepath', (Quote $home_), '--config', (Quote $ini)) @{ GF_SECURITY_ADMIN_PASSWORD = $g.Password }
}

foreach ($v in $Versions) {
    Write-Host ''; Write-Host "InfluxDB $v.x" -ForegroundColor Cyan
    $port = Get-FreeTcpPort; $url = "http://127.0.0.1:$port"; $data = Join-Path $WorkDir "influx$v"
    New-Item -ItemType Directory -Force -Path $data | Out-Null
    $token = $null; $db = 'pcmetrics'; $org = $null
    $up = Test-Step "InfluxDB $v.x starts" {
        switch ($v) {
            '1' {
                $exe = Get-Server 'influxdb'
                $conf = Join-Path $data 'influxdb.conf'; $f = { param($p) $p.Replace('\', '/') }
                [IO.File]::WriteAllText($conf, "reporting-disabled = true`nbind-address = ""127.0.0.1:$(Get-FreeTcpPort)""`n[meta]`n  dir = ""$(& $f "$data\meta")""`n[data]`n  dir = ""$(& $f "$data\data")""`n  wal-dir = ""$(& $f "$data\wal")""`n  query-log-enabled = false`n[http]`n  bind-address = ""127.0.0.1:$port""`n  log-enabled = false`n[logging]`n  level = ""warn""`n")
                $null = Start-Server 'influxd1' $exe @('-config', (Quote $conf))
                Assert (Wait-Url "$url/ping") 'no answer on /ping'
                $null = Invoke-InfluxQL -Url $url -Query "CREATE DATABASE $db" -Post
            }
            '2' {
                $exe = Get-Server 'influxdb2-test'
                $null = Start-Server 'influxd2' $exe @('--http-bind-address', "127.0.0.1:$port", '--bolt-path', (Quote "$data\influxd.bolt"), '--engine-path', (Quote "$data\engine"), '--reporting-disabled', '--log-level', 'error')
                Assert (Wait-Url "$url/health") 'no answer on /health'
                # /health answers while the server is still starting; setup is refused (503) until /ready says so.
                $deadline = (Get-Date).AddSeconds(60)
                while ($true) {
                    try { if ((Invoke-RestMethod "$url/ready" -TimeoutSec 5).status -eq 'ready') { break } } catch { Write-Verbose "not ready yet: $_" }
                    if ((Get-Date) -gt $deadline) { throw 'not ready after 60 s' }
                    Start-Sleep -Milliseconds 100
                }
                # Even after /ready, setup can still answer 503 {"status":"starting"} for a moment (seen on CI): retry that only.
                $deadline = (Get-Date).AddSeconds(60)
                while ($true) {
                    try { $s = Invoke-RestMethod -Method Post -Uri "$url/api/v2/setup" -ContentType 'application/json' -Body (@{ username = 'admin'; password = 'IntegrationAdmin1'; org = 'home'; bucket = $db } | ConvertTo-Json); break }
                    catch { if ("$_" -notmatch 'starting' -or (Get-Date) -gt $deadline) { throw }; Start-Sleep -Seconds 1 }
                }
                $script:tk2 = $s.auth.token; $script:org2 = $s.org
                $h = @{ Authorization = "Token $($s.auth.token)" }
                # InfluxQL (/query) on 2.x needs a database/retention-policy mapping to the bucket.
                $null = Invoke-RestMethod -Method Post -Uri "$url/api/v2/dbrps" -Headers $h -ContentType 'application/json' -Body (@{ bucketID = $s.bucket.id; orgID = $s.org.id; database = $db; retention_policy = 'autogen'; default = $true } | ConvertTo-Json)
            }
            '3' {
                $exe = Get-Server 'influxdb3-test'
                # A write is answered once its log is on the disk, by default once a second: with many small writes that is most of the wait.
                $null = Start-Server 'influxdb3' $exe @('serve', '--node-id', 'it', '--object-store', 'file', '--data-dir', (Quote "$data\store"), '--http-bind', "127.0.0.1:$port", '--disable-telemetry-upload', '--wal-flush-interval', '100ms')
                Assert (Wait-Url "$url/health" 90) 'no answer on /health'
                $script:tk3 = (Invoke-RestMethod -Method Post -Uri "$url/api/v3/configure/token/admin" -ContentType 'application/json' -Body '{}').token
                Assert ([bool]$script:tk3) 'no admin token'
            }
        }
        "$url"
    }
    if (-not $up) { continue }
    if ($v -eq '2') { $token = $script:tk2; $org = $script:org2.name }
    if ($v -eq '3') { $token = $script:tk3 }
    $sec = if ($token) { ConvertTo-SecureString $token -AsPlainText -Force } else { $null }
    $conn = $null; $script:conn = $null
    $null = Test-Step "InfluxDB $v.x: connect and detect the version" {
        $detected = (Get-InfluxVersion -Url $url).Major
        Assert ($detected -eq [int]$v) "detected $detected"
        $script:conn = Connect-WtfInflux -InfluxUrl $url -InfluxVersion $v -Database $db -Organization $org -Token $sec -DataRoot (Join-Path $WorkDir 'no-install')
        "major $detected"
    }
    $conn = $script:conn
    if (-not $conn) { continue }
    $conns[$v] = [pscustomobject]@{ Url = $url; Token = $sec; Org = $org; Conn = $conn }
    $null = Test-Step "InfluxDB $v.x: write fixture telemetry" {
        New-ItFixture
        Write-FixtureLine -Connection $conn -Lines $lines
        $n = (Invoke-WtfQuery -Connection $conn -Query "SELECT count(""System_Up_Time"") FROM ""win_system"" WHERE ""host"" = '$hostName'").series[0].values[0][1]
        Assert ($n -ge 100) "only $n uptime points readable"
        "$($lines.Count) points"
    }
    $null = Test-Step "InfluxDB $v.x: every dashboard query runs" {
        Write-FixtureLine -Connection $conn -Lines @(Get-FreshStatusLine -Lines $lines -HostName $hostName -Measurement 'hwinfo', 'internal_agent', 'win_cpu')
        $toMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); $fromMs = $toMs - 30 * 60000
        $tf = "time >= $($fromMs)ms and time <= $($toMs)ms"
        $errors = @(); $withData = @{}
        foreach ($t in $targets) {
            if (-not $withData.ContainsKey($t.Panel)) { $withData[$t.Panel] = $false }
            try {
                $r = Invoke-WtfQuery -Connection $conn -Query (Expand-Query $t.Query $tf $fromMs $toMs)
                if ($r.PSObject.Properties['series'] -and $r.series) { $withData[$t.Panel] = $true }
            } catch { $errors += "panel $($t.Panel) '$($t.Title)' $($t.RefId): $((Get-HttpErrorText $_).Message)" }
        }
        $noData = @($mustHaveData | Where-Object { $withData.ContainsKey($_) -and -not $withData[$_] })
        Assert (-not $errors.Count) ("$($errors.Count) query errors: " + (($errors | Select-Object -First 5) -join ' | '))
        Assert (-not $noData.Count) "no data in panels $($noData -join ', ')"
        $n = @($withData.Values | Where-Object { $_ }).Count
        "$($targets.Count) queries, 0 errors, $n of $($withData.Count) panels with data"
    }
    $null = Test-Step "InfluxDB $v.x: transition queries read 1.x history and 2.0 data, in the 1.x unit" -If ($transPanels.Count -gt 0) -Body {
        $tEnd = (Get-Date).AddSeconds(-30)
        if ($v -eq '1') { $script:transitionEnd = $tEnd }      # the Grafana step reads this data
        $tl = @(New-TransitionFixture -End $tEnd)
        Write-FixtureLine -Connection $conn -Lines $tl
        $toMs = ([DateTimeOffset]$tEnd.AddMinutes(1)).ToUnixTimeMilliseconds(); $fromMs = $toMs - 25 * 60000
        $tf = "time >= $($fromMs)ms and time <= $($toMs)ms"
        $bad = @(); $n = 0
        # Every other query of the transition dashboard runs too (its GPU dropdown's value is an index there).
        $allTrans = @(@($transDash.panels) + @($transDash.panels | ForEach-Object { if ($_.PSObject.Properties['panels']) { $_.panels } }) | ForEach-Object { if ($_.PSObject.Properties['targets']) { $_.targets } } | Where-Object { $_.PSObject.Properties['query'] -and $_.query -notmatch '"wtf_sensor"' })
        foreach ($t in $allTrans) {
            try { $null = Invoke-WtfQuery -Connection $conn -Query (Expand-Query (Expand-TransitionQuery $t.query) $tf $fromMs $toMs) } catch { $bad += "query $($t.refId) '$($t.alias)': $((Get-HttpErrorText $_).Message)" }
        }
        foreach ($p in $transPanels) {
            foreach ($t in $p.targets) {
                if ($t.query -notmatch '"wtf_sensor"') { continue }
                $n++
                if (Test-GameQuery $t.query) {
                    # 2.0 PresentMon: the game only (not dwm.exe), each mean the constant of its reading.
                    $r = Invoke-WtfQuery -Connection $conn -Query ((Expand-TransitionQuery $t.query).Replace('$timeFilter', $tf).Replace('$__interval', '30s'))
                    $series = @(if ($r.PSObject.Properties['series']) { $r.series })
                    # The game is in the 1.x column of a table query, and in the process tag of a graph's.
                    $games = @($series | ForEach-Object { $s = $_; $at = [array]::IndexOf(@($s.columns), 'sensorName')
                            if ($at -ge 0) { $s.values | ForEach-Object { $_[$at] } } else { $s.tags.process } } | Select-Object -Unique)
                    if (($games -join ',') -ne "$transGame.exe") { $bad += "panel $($p.id) $($t.refId): games $($games -join ',')"; continue }
                    $reading = [regex]::Match($t.query, '"reading" = ''([a-z0-9_]+)''').Groups[1].Value
                    foreach ($s in $series) {
                        $col = @($s.columns | Where-Object { $_ -in 'mean', 'max', 'fps', 'FPS avg', '1% low FPS' })[0]
                        if (-not $col) { continue }      # the samples-only query
                        $at = [array]::IndexOf(@($s.columns), $col)
                        $off = @(Get-OffValue @(foreach ($row in $s.values) { if ($null -ne $row[$at]) { $row[$at] } }) $transGameConst[$reading])
                        if ($off.Count) { $bad += "panel $($p.id) $($t.refId) ${reading}: $($off[0]), expected $($transGameConst[$reading])" }
                    }
                    continue
                }
                $want = @(Get-TransitionWanted $t.query)
                $r = Invoke-WtfQuery -Connection $conn -Query ((Expand-TransitionQuery $t.query).Replace('$timeFilter', $tf).Replace('$__interval', '30s'))
                $series = @(if ($r.PSObject.Properties['series']) { $r.series })
                $names = @($series | ForEach-Object { $_.name } | Sort-Object)
                if (($names -join ',') -ne 'hwinfo,wtf_sensor') { $bad += "panel $($p.id) $($t.refId) '$($t.alias)': series $($names -join ',')"; continue }
                foreach ($s in $series) {
                    $vals = @(foreach ($row in $s.values) { if ($null -ne $row[1]) { [double]$row[1] } })
                    $off = @(Get-OffValue $vals $want)
                    if (-not $vals.Count -or $off.Count) { $bad += "panel $($p.id) $($t.refId) '$($t.alias)' $($s.name): $($vals.Count) values, $(@($off | Select-Object -First 3) -join ' ') not among $(@($want | Select-Object -First 5) -join ' ')" }
                }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) of ${n}: " + (($bad | Select-Object -First 5) -join ' | '))
        "$n queries, both measurements, only their readings' values; $($allTrans.Count) other queries of the dashboard run"
    }
    $sensorDbUp = Test-Step "InfluxDB $v.x: a second database for the 2.0 collector" {
        New-ItDatabase $v $url $token $sensorDb
        $script:conn20 = $conn.PSObject.Copy(); $script:conn20.Database = $sensorDb       # 3.x creates it on the first write
        $script:end20 = (Get-Date).AddSeconds(-20)
        $script:sl20 = $sl = @(New-SensorItFixture -End $script:end20)
        Write-FixtureLine -Connection $script:conn20 -Lines $sl
        $names = @((Invoke-WtfQuery -Connection $script:conn20 -Query 'SHOW MEASUREMENTS').series | ForEach-Object { $_.values } | ForEach-Object { $_ } | ForEach-Object { "$_" })
        Assert ($names -ccontains 'wtf_sensor') "measurements: $($names -join ', ')"
        Assert ($names -cnotcontains 'hwinfo') 'the 2.0 database has the 1.x measurement hwinfo'
        "$($sl.Count) points for $($sensorPcs.Count) PCs, no hwinfo measurement"
    }
    $null = Test-Step "InfluxDB $v.x: every 2.0 dashboard query returns its own readings" -If $sensorDbUp -Body {
        $toMs = ([DateTimeOffset]$script:end20.AddMinutes(1)).ToUnixTimeMilliseconds(); $fromMs = $toMs - 30 * 60000
        $tf = "time >= $($fromMs)ms and time <= $($toMs)ms"
        $bad = @(); $n = 0; $checked = 0
        foreach ($pc in $sensorPcs) {
            $withData = @{}; $shown = @{}
            Write-FixtureLine -Connection $script:conn20 -Lines @(Get-FreshStatusLine -Lines $script:sl20 -HostName $pc.Host -Measurement 'wtf_collector_health', 'internal_agent', 'win_cpu')
            foreach ($t in $pc.Targets) {
                $withData[$t.Id] = [bool]$withData[$t.Id]
                foreach ($gpu in @(if ($t.Query.Contains('${gpu}')) { $pc.Gpus } else { '0' })) {
                    $n++
                    $q = (Expand-SensorQuery $pc $t.Query $gpu $fromMs $toMs).Replace('$timeFilter', $tf).Replace('$__interval', '30s')
                    try { $r = Invoke-WtfQuery -Connection $script:conn20 -Query $q } catch { $bad += "$($pc.Host) $($t.Panel): $((Get-HttpErrorText $_).Message)"; continue }
                    $series = @(if ($r.PSObject.Properties['series']) { $r.series })
                    if ($series.Count) { $withData[$t.Id] = $true }
                    $want = Get-SensorExpectation $pc $t.Query $gpu
                    if (-not $want) { continue }
                    $checked++; if ($want.Series.Count) { $shown[$t.Id] = $true }
                    $problem = Compare-SensorAnswer $want @($series | ForEach-Object { , @($_.values | ForEach-Object { $_[1] }) })
                    if ($problem) { $bad += "$($pc.Host) $($t.Panel) GPU ${gpu}: $problem" }
                    # Legends are made from the tags, so a tag a reading does not have must still be in the answer.
                    foreach ($s in $series) { foreach ($k in $want.Keys) { if (-not $s.PSObject.Properties['tags'] -or $null -eq $s.tags.PSObject.Properties[$k]) { $bad += "$($pc.Host) $($t.Panel): no tag $k in the answer" } } }
                }
            }
            foreach ($id in $withData.Keys) {
                if (-not $withData[$id] -and ($mustHaveData20 -contains $id -or $shown[$id])) { $bad += "$($pc.Host): no data in panel $id" }
                if (-not $withData[$id] -and -not $shown[$id] -and @($pc.Targets | Where-Object { $_.Id -eq $id -and $_.Query -match 'FROM "wtf_sensor"' }).Count) { $bad += "$($pc.Host): panel $id has no reading" }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 5) -join ' | '))
        "$n queries, $checked of them on wtf_sensor, every value from the readings its panel names"
    }
    $null = Test-Step "InfluxDB $v.x: incident report and benchmark telemetry read 2.0 data (HWiNFO and LibreHardwareMonitor)" -If $sensorDbUp -Body {
        $c20 = @{ InfluxUrl = $url; InfluxVersion = $v; Database = $sensorDb }
        if ($org) { $c20.Organization = $org }
        if ($sec) { $c20.Token = $sec }
        $said = @()
        foreach ($pc in $sensorPcs | Where-Object { $_.Host -in 'IT-HWINFO-PC', 'IT-LHM-PC' }) {
            $out = Join-Path $WorkDir "incident20-$v-$($pc.Host)"
            & (Join-Path $repo 'src\scripts\Get-IncidentReport.ps1') -Start $script:end20.AddMinutes(-8) -End $script:end20 -HostName $pc.Host -OutDir $out `
                -IntervalSeconds 10 @c20 6>$null | Out-Null
            $j = Get-ChildItem $out -Filter *.json | Select-Object -First 1 | Get-Content -Raw -Encoding UTF8 | ConvertFrom-Json
            Assert (-not @($j.queriesFailed).Count) "$($pc.Host): queries failed: $($j.queriesFailed -join ', ')"
            Assert ($j.coveragePct -ge 90) "$($pc.Host): coverage $($j.coveragePct)%"
            Assert ($null -ne $j.metrics.gpu_temp_max_c -and $null -ne $j.metrics.cpu_temp_max_c) "$($pc.Host): no GPU or CPU temperature"
            Assert (-not @($j.notes).Count -and $null -ne $j.metrics.sampled_fps_avg) "$($pc.Host): sampled FPS $($j.metrics.sampled_fps_avg), notes: $($j.notes -join ' ')"
            $t = Get-BenchmarkTelemetry -Connection $script:conn20 -HostName $pc.Host -Start $script:end20.AddMinutes(-8) -End $script:end20 -SensorIntervalSec 10 -Gpu 0 `
                -ExcludePattern ((Get-DefaultPresentMonExclude) -join '|')
            Assert (-not $t.Contains('telemetry_failed')) "$($pc.Host): queries failed: $($t['telemetry_failed'])"
            foreach ($k in 'gpu_temp_max_c', 'cpu_temp_max_c', 'samples', 'coverage_pct') { Assert ($t.Contains($k)) "$($pc.Host): missing $k (got: $($t.Keys -join ', '))" }
            Assert ($t['coverage_pct'] -ge 95) "$($pc.Host): coverage $($t['coverage_pct'])%"
            Assert (-not $t.Contains('sampled_fps_note') -and $t.Contains('sampled_fps_avg')) "$($pc.Host): $($t['sampled_fps_note']) $($t['sampled_fps_avg'])"
            $said += "$($pc.Host): $($j.coveragePct)% coverage, $($t.Count) benchmark values"
        }
        $said -join '; '
    }
    $null = Test-Step "InfluxDB $v.x: a database with LibreHardwareMonitor PCs only" -If $sensorDbUp -Body {
        $lhmDb = 'pcmetricslhm'
        New-ItDatabase $v $url $token $lhmDb
        $c = $conn.PSObject.Copy(); $c.Database = $lhmDb
        Write-FixtureLine -Connection $c -Lines @($script:sl20 | Where-Object { $_ -match '[ ,]host=IT-LHM-PC[, ]' })
        $cArgs = @{ InfluxUrl = $url; InfluxVersion = $v; Database = $lhmDb }
        if ($org) { $cArgs.Organization = $org }
        if ($sec) { $cArgs.Token = $sec }
        $bad = @(Test-LhmOnlyDatabase $c $cArgs $script:end20 (Join-Path $WorkDir "incidentlhm-$v"))
        $n = $bad[-1]; $bad = @($bad | Select-Object -SkipLast 1)
        # InfluxDB 3 Core holds five databases, and the mixes below need theirs.
        if ($v -eq '3') { $null = Invoke-RestMethod -Method Delete -Uri "$url/api/v3/configure/database?db=$lhmDb" -Headers @{ Authorization = "Bearer $token" } }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 5) -join ' | '))
        "incident report, benchmark and $n transition queries have the readings"
    }
    $null = Test-Step "InfluxDB $v.x: the export's CSVs of 2.0 data, with a tag called name" -If $sensorDbUp -Body {
        # The export itself needs administrator rights (the step below); each measurement's CSV does not.
        $plan = Get-DiagnosticsPlan -Start $script:end20.AddMinutes(-9) -End $script:end20
        $raw = Join-Path $WorkDir "csv20-$v-raw"; $met = Join-Path $WorkDir "csv20-$v"; foreach ($d in $raw, $met) { [void][IO.Directory]::CreateDirectory($d) }
        $said = foreach ($name in 'wtf_sensor', 'wtf_collector_health', 'diskio') {
            $m = Export-DiagnosticsMeasurement -Connection $script:conn20 -Measurement $name -HostName 'IT-HWINFO-PC' -Plan $plan -RawDir $raw -OutDir $met
            Assert ($m.status -eq 'ok' -and $m.rows -gt 0) "${name}: $($m.status), $($m.rows) rows ($($m.detail))"
            "$name $($m.rows) rows"
        }
        $csv = [IO.File]::ReadAllText((Join-Path $met 'wtf_sensor.csv'))
        Assert ($csv -match 'gpu_temperature' -and $csv -match 'synthetic-game\.exe' -and $csv -notmatch 'IT-HWINFO-PC') 'wtf_sensor.csv: no readings, no game, or the host name'
        # The CSV's first column is the measurement name, also headed "name": the tag of that name is the drive.
        $drives = @(Import-Csv -LiteralPath (Join-Path $met 'diskio.csv') | ForEach-Object { $_.name } | Select-Object -Unique)
        Assert (($drives -join ',') -ceq 'C:') "diskio.csv: names [$($drives -join ', ')]"
        $said -join ', '
    }
    $null = Test-Step "InfluxDB $v.x: telemetry coverage panel is exact (partial minutes, gaps, interval)" {
        # A host with one sample every 10 s (the dashboard's collection interval) over 20 min, except a 5-minute gap.
        # Ranges that start and end mid-minute must read the real share of time with data: the old per-minute bucket
        # average read 80% for a fully covered 5-minute range.
        $cov = @($targets | Where-Object Panel -eq 1003)[0].Query; Assert ([bool]$cov) 'no coverage panel'
        $t0 = [DateTimeOffset]::UtcNow.AddMinutes(-40); $t0 = $t0.AddTicks(-($t0.UtcTicks % [TimeSpan]::TicksPerMinute)).AddSeconds(5)
        $pts = foreach ($i in 0..119) { if ($i -lt 60 -or $i -ge 90) { "win_system,host=IT-COVERAGE System_Up_Time=$i $(($t0.AddSeconds(10 * $i)).ToUnixTimeMilliseconds() * 1000000)" } }
        Write-FixtureLine -Connection $conn -Lines @($pts)
        $read = { param([DateTimeOffset]$a, [DateTimeOffset]$b)
            $f = $a.ToUnixTimeMilliseconds(); $e = $b.ToUnixTimeMilliseconds()
            $q = (Expand-Query $cov "time >= $($f)ms and time <= $($e)ms" $f $e) -replace [regex]::Escape("/^$hostName$/"), '/^IT-COVERAGE$/'
            $r = Invoke-WtfQuery -Connection $conn -Query $q
            if ($r.PSObject.Properties['series'] -and $r.series) { [double]$r.series[0].values[0][1] } else { $null } }
        $cases = @(
            @{ N = 'full 5 min, mid-minute edges'; A = 37; S = 300; Lo = 96.6; Hi = 103.4 }
            @{ N = 'full 90 s, mid-minute edges'; A = 23; S = 90; Lo = 88.8; Hi = 111.2 }
            @{ N = 'half gap: 10 min from minute 5'; A = 300; S = 600; Lo = 49; Hi = 52 }
            @{ N = 'only the gap'; A = 610; S = 280; Lo = $null; Hi = $null }
            @{ N = 'whole 20 min'; A = 0; S = 1200; Lo = 74; Hi = 76 })
        $bad = foreach ($c in $cases) {
            $got = & $read $t0.AddSeconds($c.A) $t0.AddSeconds($c.A + $c.S)
            $ok = if ($null -eq $c.Lo) { $null -eq $got -or $got -eq 0 } else { $null -ne $got -and $got -ge $c.Lo -and $got -le $c.Hi }
            if (-not $ok) { "$($c.N): got $got, expected $(if ($null -eq $c.Lo) { 'no data or 0' } else { "$($c.Lo)..$($c.Hi)" })" }
        }
        Assert (-not @($bad).Count) ($bad -join ' | ')
        "$($cases.Count) ranges"
    }
    $null = Test-Step "InfluxDB $v.x: every alert rule query runs" {
        $errors = @()
        foreach ($r in $alertRules) {
            $q = $r.data[0].model.query.Replace('$timeFilter', 'time > now() - 30m')
            try { $null = Invoke-WtfQuery -Connection $conn -Query $q } catch { $errors += "$($r.uid): $((Get-HttpErrorText $_).Message)" }
        }
        Assert (-not $errors.Count) ("$($errors.Count) errors: " + ($errors -join ' | '))
        "$($alertRules.Count) rules"
    }
    $mixUp = Test-Step "InfluxDB $v.x: a database per mix of 1.x and 2.0 PCs" {
        $script:mixConn = @{}; $now = Get-Date; $n = 0
        foreach ($mix in $mixPcs.Keys) {
            New-ItDatabase $v $url $token "mix$mix"
            $c = $conn.PSObject.Copy(); $c.Database = "mix$mix"; $script:mixConn[$mix] = $c
            $ml = @(New-MixFixture $mixPcs[$mix] -Now $now); $n += $ml.Count
            Write-FixtureLine -Connection $c -Lines $ml
        }
        foreach ($check in @(@('20', 'hwinfo'), @('1x', 'wtf_sensor'), @('1x', 'wtf_collector_health'))) {
            $names = @((Invoke-WtfQuery -Connection $script:mixConn[$check[0]] -Query 'SHOW MEASUREMENTS').series | ForEach-Object { $_.values } | ForEach-Object { $_ } | ForEach-Object { "$_" })
            Assert ($names -cnotcontains $check[1]) "mix$($check[0]) has the measurement $($check[1])"
        }
        "$n points: $(@($mixPcs.Keys | ForEach-Object { "$_ $($mixPcs[$_].Count) PCs" }) -join ', ')"
    }
    $null = Test-Step "InfluxDB $v.x: All PCs reads every PC of each mix, 1.x and 2.0" -If $mixUp -Body {
        $bad = @(); $n = 0
        foreach ($mix in $mixPcs.Keys) {
            $pcs = @($mixPcs[$mix] | Sort-Object); $c = $script:mixConn[$mix]
            $hostQuery = @($mixOverview.templating.list | Where-Object name -eq 'host')[0].query
            $listed = @((Invoke-WtfQuery -Connection $c -Query $hostQuery).series | ForEach-Object { $_.values } | ForEach-Object { "$($_[1])" } | Sort-Object -Unique)
            if (($listed -join ',') -cne ($pcs -join ',')) { $bad += "${mix}: the PC list is [$($listed -join ', ')]" }
            $toMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); $tf = "time >= $($toMs - 20 * 60000)ms and time <= $($toMs)ms"
            foreach ($id in $mixOverviewIds) {
                $panel = @($mixOverview.panels | Where-Object id -eq $id)[0]; $seen = @{}
                foreach ($t in $panel.targets) {
                    $n++
                    $q = $t.query.Replace('/^$host$/', "/^($($listed -join '|'))$/").Replace('$timeFilter', $tf).Replace('$__interval', '30s')
                    $r = Invoke-WtfQuery -Connection $c -Query $q
                    foreach ($series in @(if ($r.PSObject.Properties['series']) { $r.series })) {
                        $values = @($series.values | ForEach-Object { $_[1] } | Where-Object { $null -ne $_ })
                        if ($values.Count) { $pcName = "$($series.tags.host)"; $seen[$pcName] = @($seen[$pcName] | Where-Object { $null -ne $_ }) + $values }
                    }
                }
                $want = if ($id -eq 2) { $pcs } elseif ($id -eq 3) { Get-MixCollecting $pcs } else { Get-MixDrawn $pcs }
                $got = @($seen.Keys | Sort-Object)
                if (($got -join ',') -cne (@($want) -join ',')) { $bad += "$mix panel ${id}: [$($got -join ', ')], expected [$(@($want) -join ', ')]"; continue }
                if ($id -eq 3) { foreach ($pc in $got) { $on = @($seen[$pc] | Where-Object { [double]$_ -gt 0 }).Count -gt 0; if ($on -eq ((Get-MixKind $pc) -eq 'NOWRITE')) { $bad += "$mix panel 3: $pc $($seen[$pc] -join ' ')" } } }
                if ($id -ge 10) {
                    foreach ($pc in $got) { if (@($seen[$pc] | Where-Object { [double]$_ -in 137.0, 1370.0, 937.0 }).Count) { $bad += "$mix panel ${id}: $pc reads a second GPU or dwm.exe" } }
                    if ($got -ccontains 'IT-UP') { foreach ($x in $mixPanelValue[$id], ($mixPanelValue[$id] + 1)) { if (-not @($seen['IT-UP'] | Where-Object { Test-Near ([double]$_) $x }).Count) { $bad += "$mix panel ${id}: IT-UP lacks $x" } } }
                }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 6) -join ' | '))
        "$n queries in 3 mixes"
    }
    $null = Test-Step "InfluxDB $v.x: each alert rule is over its threshold for the right PCs, and no other" -If $mixUp -Body {
        $bad = @(); $n = 0
        foreach ($mix in $mixPcs.Keys) {
            $want = Get-MixActive $mixPcs[$mix]
            foreach ($problem in @(Get-MixMissingRule $want @($alertRules | ForEach-Object { $_.title }))) { $bad += "${mix}: $problem" }
            foreach ($rule in $alertRules) {
                $n++
                $problem = Compare-MixActive $want $rule.title @(Get-MixRuleHost $script:mixConn[$mix] $rule)
                if ($problem) { $bad += "${mix}: $problem" }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 6) -join ' | '))
        "$n rule queries"
    }
    $common = @{ InfluxUrl = $url; InfluxVersion = $v; Database = $db }
    if ($org) { $common.Organization = $org }
    if ($sec) { $common.Token = $sec }
    $null = Test-Step "InfluxDB $v.x: incident report finds the planted events" {
        $out = Join-Path $WorkDir "incident$v"
        & (Join-Path $repo 'src\scripts\Get-IncidentReport.ps1') -Start $end.AddMinutes(-20) -End $end -HostName $hostName -OutDir $out -Redact -Bundle `
            -IntervalSeconds 10 -HwinfoIntervalSeconds 10 @common 6>$null | Out-Null
        $j = Get-ChildItem $out -Filter *.json | Select-Object -First 1 | Get-Content -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert (-not @($j.queriesFailed).Count) "queries failed: $($j.queriesFailed -join ', ')"
        Assert (@($j.coverage).Count -eq 2) "coverage per source: $($j.coverage -join '; ')"
        Assert ("$($j.attribution.gpu_temp_max_c)" -match '^d?GPU \[#0\]: ') "GPU attribution: '$($j.attribution.gpu_temp_max_c)'"
        Assert (@($j.events | Where-Object Source -eq 'SampleUpdater').Count -eq 1) 'the ordinary application error is missing'
        # Every file in the bundle is redacted, and the bundle lists them with matching hashes.
        $zip = Get-ChildItem $out -Filter *.zip | Select-Object -First 1
        $x = Join-Path $out 'unzipped'; Expand-Archive -LiteralPath $zip.FullName -DestinationPath $x
        $bm = Get-ChildItem $x -Filter *-manifest.json | Get-Content -Raw | ConvertFrom-Json
        Assert (@($bm.files).Count -eq 3 -and $bm.redacted) "bundle manifest: $(@($bm.files).name -join ', ')"
        foreach ($e in $bm.files) { Assert ((Get-FileHash (Join-Path $x $e.name) -Algorithm SHA256).Hash -ieq $e.sha256) "hash mismatch for $($e.name)" }
        foreach ($file in Get-ChildItem $x) {
            $body = Get-Content -LiteralPath $file.FullName -Raw
            Assert ($body -notmatch [regex]::Escape($hostName) -and $body -notmatch 'fixtureuser|192\.0\.2\.10') "$($file.Name) is not fully redacted"
        }
        $titles = @($j.findings | ForEach-Object Title)
        foreach ($want in 'GPU driver fault or timeout', 'Hardware errors reported (WHEA)', 'Suspected PCIe link recoveries under load', 'Configuration changed before the incident') {
            Assert ($titles -contains $want) "missing finding '$want' (got: $($titles -join '; '))"
        }
        Assert ($j.coveragePct -ge 90) "coverage $($j.coveragePct)%"
        Assert (@(Get-ChildItem $out -Filter *.zip).Count -eq 1) 'no bundle'
        $md = Get-ChildItem $out -Filter *.md | Get-Content -Raw
        Assert ($md -notmatch [regex]::Escape($hostName)) 'host name not redacted'
        "$($titles.Count) findings, coverage $($j.coveragePct)%"
    }
    $null = Test-Step "InfluxDB $v.x: diagnostics export: shareable raw and aggregated, full, this PC only, every file hashed" {
        # In an admin-only store of its own (the export runs elevated), in the stand-in of ProgramData.
        $diagRoot = Join-Path $env:ProgramData ('wtf-it-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            foreach ($c in @(@{ Min = 10; Res = 'raw'; Mode = 'Shareable' }, @{ Min = 20; Res = 'Sensor readings: 10s mean and max'; Mode = 'Shareable' }, @{ Min = 10; Res = 'raw'; Mode = 'Full' })) {
                $tag = "$($c.Mode) $($c.Min) min"
                $out = Join-Path $WorkDir "export$v-$($c.Mode)-$($c.Min)"
                $r = & (Join-Path $repo 'src\scripts\Export-Diagnostics.ps1') -Start $end.AddMinutes(-$c.Min) -End $end -HostName $hostName -OutDir $out -Privacy $c.Mode `
                    -DataRoot $diagRoot @common 6>$null 3>$null
                $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Path'] })[-1]
                Assert ($r.Resolution -eq $c.Res) "${tag}: resolution $($r.Resolution)"
                Assert (-not @($r.Failed).Count -and -not $r.ReportFailed -and -not @($r.Truncated).Count) "${tag}: failed $(@($r.Failed) -join ', ') (first: $(@($r.Measurements | Where-Object status -eq 'failed' | ForEach-Object detail)[0])); truncated $(@($r.Truncated) -join ', '); report: $($r.ReportFailed)"
                Assert ((Split-Path -Parent $r.Path) -eq (Join-Path $diagRoot 'diagnostics\exports')) "${tag}: published to $($r.Path)"
                Assert ((Get-FileHash $r.Copy -Algorithm SHA256).Hash -ieq $r.Sha256) "${tag}: the copy differs"
                Assert (-not @(Get-ChildItem (Join-Path $diagRoot 'diagnostics\work') -Force).Count) "${tag}: the work folder was left"
                $x = Join-Path $out 'unzipped'; Expand-Archive -LiteralPath $r.Copy -DestinationPath $x
                $mf = Get-Content (Join-Path $x 'manifest.json') -Raw | ConvertFrom-Json
                Assert ($mf.schemaVersion -eq 1 -and $mf.privacy -eq $c.Mode.ToLowerInvariant()) "${tag}: manifest schema $($mf.schemaVersion), privacy $($mf.privacy)"
                foreach ($f in $mf.files) { Assert ((Get-FileHash (Join-Path $x $f.name) -Algorithm SHA256).Hash -ieq $f.sha256) "hash mismatch for $($f.name)" }
                $hw = @($mf.measurements | Where-Object name -eq 'hwinfo')[0]
                Assert ($hw.status -eq 'ok' -and $hw.rows -gt 0 -and $hw.firstTime -and $hw.lastTime) "${tag}: hwinfo $($hw.status), $($hw.rows) rows"
                Assert (($hw.resolution -ne 'as recorded') -eq ($c.Res -ne 'raw')) "${tag}: hwinfo resolution $($hw.resolution)"
                $csv = [IO.File]::ReadAllText((Join-Path $x 'metrics\hwinfo.csv'))
                if ($c.Res -ne 'raw') { Assert ($csv -match 'max_temp') "${tag}: no max_temp column" }
                Assert ($csv -match 'GPU \[#0\]') "${tag}: no GPU readings"
                Assert (@($mf.measurements | Where-Object { $_.name -eq 'win_eventlog' -and $_.rows -gt 0 }).Count) "${tag}: no Windows events"
                $all = (Get-ChildItem $x -Recurse -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
                Assert ($all -notmatch [regex]::Escape($otherHost) -and $all -notmatch 'other PC') "${tag}: holds another PC's data"
                if ($c.Mode -eq 'Shareable') {
                    Assert ($all -notmatch [regex]::Escape($hostName) -and $all -notmatch 'fixtureuser|192\.0\.2\.10') "${tag}: not shareable"
                    Assert ($all -notmatch "IT note|integration") "${tag}: holds note text"
                } else {
                    Assert ([IO.File]::ReadAllText((Join-Path $x 'metrics\win_eventlog.csv')) -match 'Message') "${tag}: no event messages in a full export"
                    Assert ($all -match [regex]::Escape($hostName)) "${tag}: no host column in a full export"
                }
            }
            # A 2.0 PC (its own database): the sensor values and the collector's health, shareable.
            if ($sensorDbUp) {
                $c20 = @{ InfluxUrl = $url; InfluxVersion = $v; Database = $sensorDb }
                if ($org) { $c20.Organization = $org }
                if ($sec) { $c20.Token = $sec }
                $out = Join-Path $WorkDir "export$v-20"
                $r = & (Join-Path $repo 'src\scripts\Export-Diagnostics.ps1') -Start $script:end20.AddMinutes(-9) -End $script:end20 -HostName 'IT-HWINFO-PC' -OutDir $out `
                    -Privacy Shareable -DataRoot $diagRoot @c20 6>$null 3>$null
                $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Path'] })[-1]
                Assert (-not @($r.Failed).Count -and -not $r.ReportFailed) "2.0: failed $(@($r.Failed) -join ', '); report: $($r.ReportFailed)"
                $x = Join-Path $out 'unzipped'; Expand-Archive -LiteralPath $r.Copy -DestinationPath $x
                $mf = Get-Content (Join-Path $x 'manifest.json') -Raw | ConvertFrom-Json
                foreach ($name in 'wtf_sensor', 'wtf_collector_health') {
                    $mm = @($mf.measurements | Where-Object name -eq $name)[0]
                    Assert ($mm.status -eq 'ok' -and $mm.rows -gt 0) "2.0: $name $($mm.status), $($mm.rows) rows"
                }
                $csv = [IO.File]::ReadAllText((Join-Path $x 'metrics\wtf_sensor.csv'))
                Assert ($csv -match 'gpu_temperature' -and $csv -match 'synthetic-game\.exe') '2.0: no GPU temperature or no game in wtf_sensor.csv'
                $all = (Get-ChildItem $x -Recurse -File | ForEach-Object { [IO.File]::ReadAllText($_.FullName) }) -join "`n"
                Assert ($all -notmatch 'IT-HWINFO-PC') '2.0: not shareable (host name)'
            }
            # Limits: cut short, said so, and the time it reaches.
            $r = & (Join-Path $repo 'src\scripts\Export-Diagnostics.ps1') -Start $end.AddMinutes(-10) -End $end -HostName $hostName -RowLimit 100 -DataRoot $diagRoot @common 6>$null 3>$null
            $r = @($r | Where-Object { $_ -and $_.PSObject.Properties['Path'] })[-1]
            $hw = @($r.Measurements | Where-Object name -eq 'hwinfo')[0]
            Assert ($hw.status -eq 'truncated' -and $hw.rows -eq 100 -and $hw.rowLimitReached -and $hw.lastTime) "row limit: hwinfo $($hw.status), $($hw.rows) rows"
            Assert (@($r.Truncated) -contains 'hwinfo') 'row limit: not reported'
            # An error InfluxDB answers (with HTTP 200 or not) is a failed measurement, never an empty one.
            $bad = $conn.PSObject.Copy(); $bad.Database = 'no_such_database'
            $raw = Join-Path $WorkDir "bad$v-raw"; $met = Join-Path $WorkDir "bad$v-out"; [void][IO.Directory]::CreateDirectory($raw); [void][IO.Directory]::CreateDirectory($met)
            $m = Export-DiagnosticsMeasurement -Connection $bad -Measurement win_cpu -HostName $hostName -Plan (Get-DiagnosticsPlan -Start $end.AddMinutes(-10) -End $end) -RawDir $raw -OutDir $met
            Assert ($m.status -eq 'failed' -and $m.failure) "a missing database: $($m.status) ($($m.detail))"
            $err = $m.failure
        } finally {
            if (Test-Path -LiteralPath $diagRoot) { Remove-SafePath -Path $diagRoot }
        }
        "shareable 10 min raw and 20 min at 10 s, full 10 min, other PC absent; row limit reported; error answer refused ($err)"
    }
    $null = Test-Step "InfluxDB $v.x: benchmark telemetry summary" {
        # The fixture polls every 10 s: coverage must be computed against that, and be (near) complete.
        $t = Get-BenchmarkTelemetry -Connection $conn -HostName $hostName -Start $end.AddMinutes(-10) -End $end -IntervalSec 10 -ExcludePattern ((Get-DefaultPresentMonExclude) -join '|')
        foreach ($k in 'gpu_temp_max_c', 'gpu_power_avg_w', 'cpu_temp_max_c', 'samples', 'coverage_pct', 'gpu_index') { Assert ($t.Contains($k)) "missing $k (got: $($t.Keys -join ', '))" }
        Assert (-not $t.Contains('telemetry_failed')) "queries failed: $($t['telemetry_failed'])"
        Assert ($t['coverage_pct'] -ge 95) "coverage $($t['coverage_pct'])% for a complete fixture"
        Assert ($t['gpu_index'] -eq 0 -and $t['gpu_selection'] -in 'only', 'busiest') "GPU $($t['gpu_index']) ($($t['gpu_selection']))"
        Assert ($t['gpu_temp_max_c'] -gt 20 -and $t['gpu_temp_max_c'] -lt 120) "implausible GPU max temperature $($t['gpu_temp_max_c'])"
        "$($t.Count) values, $($t['samples']) samples, coverage $($t['coverage_pct'])% at 10 s, GPU $($t['gpu_index']) ($($t['gpu_selection']))"
    }
    $null = Test-Step "InfluxDB $v.x: Add-Annotation writes a readable marker" {
        & (Join-Path $repo 'src\scripts\Add-Annotation.ps1') "IT note $v" -Text 'integration' -Category fix -HostName $hostName @common 6>$null | Out-Null
        for ($i = 0; $i -lt 50; $i++) {      # 3.x makes writes queryable asynchronously
            $r = Invoke-WtfQuery -Connection $conn -Query "SELECT ""title"" FROM ""wtf_annotation"" WHERE ""host"" = '$hostName' AND ""kind"" = 'manual'"
            $found = [bool]($r.series -and ($r.series[0].values | Where-Object { $_[1] -eq "IT note $v" }))
            if ($found -or $v -ne '3') { break }
            Start-Sleep -Milliseconds 200
        }
        Assert $found 'annotation not found'
    }
    $null = Test-Step "InfluxDB $v.x: every marker query runs and shows only the selected PC's markers" {
        $toMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 60000; $fromMs = $toMs - 60 * 60000
        $tf = "time >= $($fromMs)ms and time <= $($toMs)ms"
        $res = foreach ($a in @($dash.annotations.list | Where-Object { $_.datasource.type -eq 'influxdb' })) {
            $mine = Invoke-WtfQuery -Connection $conn -Query (Expand-Query $a.target.query $tf $fromMs $toMs)
            $theirs = Invoke-WtfQuery -Connection $conn -Query ((Expand-Query $a.target.query $tf $fromMs $toMs) -replace [regex]::Escape("/^$hostName$/"), "/^$otherHost$/")
            $n = if ($mine.PSObject.Properties['series'] -and $mine.series) { @($mine.series[0].values).Count } else { 0 }
            $m = if ($theirs.PSObject.Properties['series'] -and $theirs.series) { @($theirs.series[0].values).Count } else { 0 }
            Assert ($m -eq 1) "'$($a.name)' for $otherHost returned $m rows (1 planted)"
            Assert ($a.name -notin 'Configuration changes', 'Benchmark sessions', 'Benchmark start and stop', 'PC off or asleep', 'Collection paused' -or $n -ge 1) "'$($a.name)' found no marker for $hostName (one was planted)"
            if ($a.target.timeEndColumn -and $n) {
                $cols = @($mine.series[0].columns)
                $endCol = ($a.target.timeEndColumn -split '\.')[-1]     # InfluxDB returns the bare field name; Grafana prefixes the measurement
                Assert ($cols -contains $endCol) "'$($a.name)' does not return its end column $endCol"
            }
            "$($a.name) $n"
        }
        ($res -join ', ') + "; 1 each for $otherHost"
    }
    $null = Test-Step "InfluxDB $v.x: install verification counts only this collector's data" {
        # The fixture PC has HWiNFO data and Telegraf statistics, but not from a wintelefluxana
        # collector (no wtf_collector tag): like another Telegraf on the same PC. It must not count.
        $q = Get-DeliveryCheckQuery -HostName $hostName -Seconds 3600
        $m = Invoke-WtfQuery -Connection $conn -Query $q.Marker
        Assert (-not ($m.series -and $null -ne $m.series[0].values[0][1])) "another collector's statistics satisfied the check: $($m | ConvertTo-Json -Compress -Depth 5)"
        $d = Invoke-WtfQuery -Connection $conn -Query $q.Data
        Assert ([bool]$d.series) 'the fixture HWiNFO data should be visible to the data query'
        # Our collector: statistics tagged as the generated config tags them.
        $ours = "IT-VERIFY-$v"
        Write-FixtureLine -Connection $conn -Lines @(
            (ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $ours; input = 'execd'; alias = 'hwinfo'; wtf_collector = 'wintelefluxana' }) -Fields @{ metrics_gathered = [long]420 } -Timestamp (Get-Date))
            (ConvertTo-LineProtocol -Measurement 'hwinfo' -Tags ([ordered]@{ host = $ours; sensorName = 'CPU [#0]: Test CPU: Enhanced'; readingName = 'CPU Package'; unit = 'C' }) -Fields @{ temp = 55.0 } -Timestamp (Get-Date)))
        $q2 = Get-DeliveryCheckQuery -HostName $ours -Seconds 600
        $m2 = Invoke-WtfQuery -Connection $conn -Query $q2.Marker
        Assert ([bool]$m2.series -and [double]$m2.series[0].values[0][1] -eq 420) "this collector's marker not found: $($m2 | ConvertTo-Json -Compress -Depth 5)"
        # The 2.0 collector must also say that it wrote readings: its health line is there without any.
        $qh = (Get-DeliveryCheckQuery -HostName $ours -Seconds 600 -Source wtf).Health
        $health = { param([long]$Readings, [long]$Written, [string]$State, [int]$Ago) ConvertTo-LineProtocol -Measurement 'wtf_collector_health' -Tags ([ordered]@{ host = $ours; source = 'lhm' }) `
                -Fields ([ordered]@{ readings = $Readings; written = $Written; errors = [long]0; poll_ms = [long]5; state = $State }) -Timestamp (Get-Date).AddSeconds(-$Ago) }
        Assert ($null -eq (ConvertFrom-CollectorHealth (Invoke-WtfQuery -Connection $conn -Query $qh))) 'a health answer before any health line'
        Write-FixtureLine -Connection $conn -Lines @(& $health 0 0 'failed' 20)
        $h1 = ConvertFrom-CollectorHealth (Invoke-WtfQuery -Connection $conn -Query $qh)
        Assert ($h1 -and $h1.Written -eq 0 -and $h1.State -eq 'failed') "a collector that wrote nothing: $($h1 | ConvertTo-Json -Compress)"
        Write-FixtureLine -Connection $conn -Lines @(& $health 9 7 'ok' 5)
        $h2 = ConvertFrom-CollectorHealth (Invoke-WtfQuery -Connection $conn -Query $qh)
        Assert ($h2 -and $h2.Written -eq 7 -and $h2.Readings -eq 9 -and $h2.State -eq 'ok') "a collector that wrote 7 readings: $($h2 | ConvertTo-Json -Compress)"
        'foreign collector ignored; own marker found; the 2.0 collector''s written count read (0, then 7)'
    }
}

# ------------------------------------------------------------------ Grafana (against InfluxDB 1.x)
if ($Grafana -and $conns.ContainsKey('1')) {
    Write-Host ''; Write-Host 'Grafana' -ForegroundColor Cyan
    $gpw = $script:grafanaServer.Password
    $gh = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("admin:$gpw")) }
    $gUp = Test-Step 'Grafana starts' {
        if (-not $script:grafanaServer.Process -and -not $script:grafanaServer.StartError) { Start-GrafanaServer }      # still unpacking until now: waits for it
        if ($script:grafanaServer.StartError) { throw $script:grafanaServer.StartError }
        $gurl = $script:grafanaServer.Url
        Assert (Wait-Url "$gurl/api/health" 180) 'no answer on /api/health'
        (Invoke-RestMethod "$gurl/api/health").version
    }
    $gport = $script:grafanaServer.Port; $gurl = $script:grafanaServer.Url
    $dsUid = 'wtf-it-influx'
    # The rules are made for one evaluation a minute. How often Grafana evaluates them changes nothing about a rule's query,
    # reducer, threshold or pending time, only how long the steps wait for the first one: here every 10 s, Grafana's minimum.
    $ruleInterval = 10
    $gImported = Test-Step 'Grafana: datasource and dashboard import' -If $gUp -Body {
        $ds = @{ name = 'PC Metrics'; uid = $dsUid; type = 'influxdb'; access = 'proxy'; url = $conns['1'].Url; isDefault = $true; jsonData = @{ dbName = 'pcmetrics'; httpMode = 'GET'; version = 'InfluxQL' } }
        # Provisioned at startup (above); created here only if provisioning did not happen.
        try { $null = Invoke-RestMethod -Uri "$gurl/api/datasources/uid/$dsUid" -Headers $gh } catch { $null = Invoke-RestMethod -Method Post -Uri "$gurl/api/datasources" -Headers $gh -ContentType 'application/json' -Body ($ds | ConvertTo-Json -Depth 4) }
        $body = [Text.Encoding]::UTF8.GetBytes((@{ dashboard = $dash; overwrite = $true } | ConvertTo-Json -Depth 64 -Compress))
        $r = Invoke-RestMethod -Method Post -Uri "$gurl/api/dashboards/db" -Headers $gh -ContentType 'application/json; charset=utf-8' -Body $body
        Assert ($r.status -eq 'success') "import: $($r | ConvertTo-Json -Compress)"
        $back = Invoke-RestMethod -Uri "$gurl/api/dashboards/uid/$($r.uid)" -Headers $gh
        $n = @($back.dashboard.panels).Count
        Assert ($n -ge 10) "only $n panels after import"
        "uid $($r.uid), $n top-level panels"
    }
    $null = Test-Step 'Grafana: every dashboard query runs through Grafana' -If $gImported -Body {
        $from = [string][long](([DateTimeOffset]$end.AddMinutes(-25)).ToUnixTimeMilliseconds()); $to = [string][long](([DateTimeOffset]$end.AddMinutes(1)).ToUnixTimeMilliseconds())
        $errors = @()
        foreach ($t in $targets) {
            # Grafana's backend expands $timeFilter and $__interval; the browser fills in the dashboard variables and ${__from}/${__to}. Nothing else is
            # substituted here: a macro Grafana does not expand (as $__range_s in Grafana 13) must fail this test.
            $q = $t.Query.Replace('${gpu:regex}', $gpuRegex).Replace('${__from}', $from).Replace('${__to}', $to) -replace '/\^\$host\$/', "/^$hostName$/"
            $req = @{ from = $from; to = $to; queries = @(@{ refId = 'A'; datasource = @{ uid = $dsUid; type = 'influxdb' }; query = $q; rawQuery = $true; resultFormat = $t.Format; intervalMs = 30000; maxDataPoints = 500 }) }
            try {
                $r = Invoke-RestMethod -Method Post -Uri "$gurl/api/ds/query" -Headers $gh -TimeoutSec 30 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($req | ConvertTo-Json -Depth 8 -Compress)))
                $res = $r.results.A
                if ($res.PSObject.Properties['error'] -and $res.error) { $errors += "panel $($t.Panel) $($t.RefId): $(if ($res.error -is [string]) { $res.error } else { $res.error | ConvertTo-Json -Compress -Depth 4 })" }
            } catch { $errors += "panel $($t.Panel) $($t.RefId): $((Get-HttpErrorText $_).Message)" }
        }
        Assert (-not $errors.Count) ("$($errors.Count) errors: " + (($errors | Select-Object -First 5) -join ' | '))
        "$($targets.Count) queries, 0 errors"
    }
}

function Invoke-PanelTransform([Collections.IDictionary]$Panels) {
    <#
    Applies panels' transformations to Grafana's answers with Grafana's own code (tests/grafana-data), as the browser does:
    name -> @{ response; transformations } in, name -> frames out. All in one Node process, which takes longer to start
    than to transform a panel. A panel whose transformations fail is named.
    #>
    $gdata = Join-Path $PSScriptRoot 'grafana-data'
    Assert (Test-Path (Join-Path $gdata 'node_modules\@grafana\data\package.json')) "@grafana/data is not installed: npm ci --ignore-scripts in $gdata"
    $node = (Get-Command node -ErrorAction Stop).Source
    $utf8 = New-Object Text.UTF8Encoding $false
    $jobs = @(foreach ($name in $Panels.Keys) {
            $in = Join-Path $WorkDir "$name.json"; [IO.File]::WriteAllText($in, ($Panels[$name] | ConvertTo-Json -Depth 64 -Compress), $utf8)
            [pscustomobject]@{ name = $name; in = $in; out = (Join-Path $WorkDir "$name-out.json"); error = (Join-Path $WorkDir "$name-error.txt") } })
    $list = Join-Path $WorkDir "transform-$([guid]::NewGuid().ToString('N')).json"
    [IO.File]::WriteAllText($list, (ConvertTo-Json -InputObject $jobs -Depth 3), $utf8)
    & $node (Join-Path $gdata 'transform.cjs') $list
    $code = $LASTEXITCODE; $frames = @{}
    foreach ($job in $jobs) {
        if (-not (Test-Path -LiteralPath $job.out)) { throw "$($job.name): transform.cjs exited $code$(if (Test-Path -LiteralPath $job.error) { ": $([IO.File]::ReadAllText($job.error))" })" }
        # Windows PowerShell returns a JSON array as one object: unrolled before counting.
        $frames[$job.name] = @([IO.File]::ReadAllText($job.out) | ConvertFrom-Json | ForEach-Object { $_ })
    }
    Assert ($code -eq 0) "transform.cjs exited $code"
    $frames
}

if ($Grafana -and $conns.ContainsKey('1')) {
    $null = Test-Step 'Grafana: a PC''s 1.x and 2.0 dashboards and case displays exist side by side, and the 2.0 one finds the 1.x one by tag' -If ([bool]$gImported) -Body {
        # What an upgrade from 1.x on a shared Grafana leaves: the 1.x set was sent before, the 2.0 set is sent next to it.
        $pc = 'IT-SIDE'; $sets = @()
        foreach ($gen in @{ Name = '1.x'; Profile = 'tests\fixtures\profiles\v1-rtx5090-amd.json'; Uid = (Get-PcDashboardUid $pc); Title = 'IT side'; More = @{} },
            @{ Name = '2.0'; Profile = 'examples\sensor-profile-lhm.json'; Uid = (Get-PcDashboardUid $pc -Sensor); Title = 'IT side 2.0'; More = @{ CaseUid = (Get-PcCaseDisplayUid $pc); CaseHostName = $pc; LinkHistory = $true } }) {
            $dir = Join-Path $WorkDir "side-$($gen.Name)"; [void][IO.Directory]::CreateDirectory($dir); $more = $gen.More
            $f = New-WtfDashboardSet -ProfilePath (Join-Path $repo $gen.Profile) -OutputDir $dir -Title $gen.Title -Uid $gen.Uid -HostName $pc @more
            foreach ($file in $f.Dashboard, $f.Case) {
                $d = Get-Content -LiteralPath $file -Raw -Encoding UTF8 | ConvertFrom-Json
                $body = [Text.Encoding]::UTF8.GetBytes((@{ dashboard = $d; overwrite = $true } | ConvertTo-Json -Depth 100 -Compress))
                $r = Invoke-RestMethod -Method Post -Uri "$gurl/api/dashboards/db" -Headers $gh -ContentType 'application/json; charset=utf-8' -Body $body
                Assert ($r.status -eq 'success') "import of $($d.uid): $($r | ConvertTo-Json -Compress)"
                $sets += [pscustomobject]@{ Generation = $gen.Name; Uid = "$($d.uid)" }
            }
        }
        Assert (@($sets | Group-Object Uid).Count -eq 4) "the four dashboards share a uid: $(($sets | ForEach-Object Uid) -join ', ')"
        foreach ($s in $sets) {
            $text = (Invoke-RestMethod -Uri "$gurl/api/dashboards/uid/$($s.Uid)" -Headers $gh).dashboard | ConvertTo-Json -Depth 100
            Assert (($text -match 'wtf_sensor') -eq ($s.Generation -eq '2.0')) "$($s.Uid) is not the $($s.Generation) one"
        }
        $found = @(Invoke-RestMethod -Uri "$gurl/api/search?type=dash-db&tag=wintelefluxana&tag=hwinfo" -Headers $gh | ForEach-Object { $_ } | ForEach-Object uid)
        Assert ($found -contains (Get-PcDashboardUid $pc) -and $found -notcontains (Get-PcDashboardUid $pc -Sensor)) "the 1.x history menu's tags find: $($found -join ', ')"
        $null = $sets | ForEach-Object { Invoke-RestMethod -Method Delete -Uri "$gurl/api/dashboards/uid/$($_.Uid)" -Headers $gh }
        "$(($sets | ForEach-Object Uid) -join ', ')"
    }
    $null = Test-Step 'Grafana: each transition query draws one line across the upgrade (@grafana/data, as the browser)' -If ($gImported -and $transPanels.Count -gt 0) -Body {
        # The panel's own transformations, applied by Grafana's own code at the version shipped (tests/grafana-data) to
        # Grafana's answer for the panel's queries: each query must become one line, named as in 1.x, with the 1.x
        # half and the 2.0 half, and only its reading's value.
        # The window follows this fixture's own end, not the clock and not the end of the main fixture ($script:end),
        # which is written earlier: on a slow runner either would cut off a part of the 20 minutes.
        $tEnd = $script:transitionEnd.AddMinutes(1)
        $from = [string](([DateTimeOffset]$tEnd.AddMinutes(-26)).ToUnixTimeMilliseconds()); $to = [string](([DateTimeOffset]$tEnd).ToUnixTimeMilliseconds())
        $bad = @(); $n = 0; $answers = [ordered]@{}
        foreach ($p in $transPanels) {
            $qs = @(foreach ($t in $p.targets) { @{ refId = $t.refId; datasource = @{ uid = $dsUid; type = 'influxdb' }; query = (Expand-TransitionQuery $t.query); rawQuery = $true; resultFormat = $t.resultFormat; alias = "$($t.alias)"; intervalMs = 30000; maxDataPoints = 500 } })
            $req = @{ from = $from; to = $to; queries = $qs }
            $resp = Invoke-RestMethod -Method Post -Uri "$gurl/api/ds/query" -Headers $gh -TimeoutSec 60 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($req | ConvertTo-Json -Depth 10 -Compress)))
            $answers["transition panel $($p.id)"] = @{ response = $resp; transformations = @($p.transformations) }
        }
        $drawn = Invoke-PanelTransform $answers
        foreach ($p in $transPanels) {
            $frames = $drawn["transition panel $($p.id)"]
            foreach ($t in @($p.targets | Where-Object { $_.query -match '"wtf_sensor"' -and -not (Test-GameQuery $_.query) })) {
                $n++; $want = @(Get-TransitionWanted $t.query)
                $lines = @($frames | ForEach-Object { $f = $_; @($f.fields | Where-Object { $_.type -eq 'number' -and $_.name -ceq "$($t.alias)" }) | ForEach-Object { [pscustomobject]@{ Frame = $f; Field = $_ } } })
                if ($lines.Count -ne 1) { $bad += "panel $($p.id) $($t.refId) '$($t.alias)': $($lines.Count) lines"; continue }
                $time = @($lines[0].Frame.fields | Where-Object type -eq 'time')[0].values
                $vals = $lines[0].Field.values
                $at = @(for ($i = 0; $i -lt $vals.Count; $i++) { if ($null -ne $vals[$i]) { [pscustomobject]@{ T = [double]$time[$i]; V = [double]$vals[$i] } } })
                $off = @($at | Where-Object { $x = $_.V; -not @($want | Where-Object { Test-Near $x $_ }).Count })
                if ($off.Count) { $bad += "panel $($p.id) '$($t.alias)': $($off[0].V) not among $(@($want | Select-Object -First 5) -join ' ')"; continue }
                if ($t.query -match 'GROUP BY time') {
                    # Both halves: points in the first and in the last five minutes of the 20, none missing in between.
                    $span = ($at[-1].T - $at[0].T) / 60000
                    if ($at.Count -lt 35 -or $span -lt 18) { $bad += "panel $($p.id) '$($t.alias)': $($at.Count) points over $([math]::Round($span, 1)) min" }
                } elseif ($at.Count -lt 1) { $bad += "panel $($p.id) '$($t.alias)': no value" }
            }
        }
        # The game panels: one game across the upgrade, named the same from both (a stat's one value, a graph's two lines).
        foreach ($p in $transPanels | Where-Object { @($_.targets | Where-Object { Test-GameQuery $_.query }).Count }) {
            $frames = $drawn["transition panel $($p.id)"]
            $names = @($frames | ForEach-Object { $_.fields } | Where-Object type -eq 'number' | ForEach-Object name)
            $rows = @($frames | ForEach-Object { $_.fields } | Where-Object name -eq 'sensorName' | ForEach-Object { $_.values } | Sort-Object)
            if ($p.id -in 101, 102) {
                # The game played longest, one row (Grafana's app then names the value by it, rowsToFields): the 2.0
                # half here, played ten times as long as the 1.x one.
                if (($rows -join ',') -cne "$transGame.exe") { $bad += "panel $($p.id): games [$($rows -join ', ')]" }
            } elseif ($p.id -eq 204) {
                # The table: one row for the game's 1.x data and one for its 2.0 data, in one Game column.
                if (($rows -join ',') -cne "$transGame.exe,PresentMon [$transGame.exe]") { $bad += "panel 204: games [$($rows -join ', ')]" }
            } else {
                $line = "PresentMon [$transGame.exe] $(if ($p.id -eq 201) { 'Framerate Presented (avg)' } elseif ($p.id -eq 202) { 'Frame Time Presented (avg)' } else { 'CPU Busy (avg)' })"
                $count = @($names | Where-Object { $_ -ceq $line }).Count
                if ($count -ne 2) { $bad += "panel $($p.id): $count lines named '$line' (1.x and 2.0), got [$(@($names | Select-Object -First 4) -join ', ')]" }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) of ${n}: " + (($bad | Select-Object -First 5) -join ' | '))
        "$n queries in $($transPanels.Count) panels: one line each, 1.x and 2.0 halves joined; the game panels name one game"
    }
    $null = Test-Step 'Grafana: the 2.0 dashboards import, and every query returns its own readings through Grafana' -If ([bool]$gImported) -Body {
        $ds20 = 'wtf-it-influx20'
        $ds = @{ name = 'PC Metrics 2.0'; uid = $ds20; type = 'influxdb'; access = 'proxy'; url = $conns['1'].Url; jsonData = @{ dbName = $sensorDb; httpMode = 'GET'; version = 'InfluxQL' } }
        $null = Invoke-RestMethod -Method Post -Uri "$gurl/api/datasources" -Headers $gh -ContentType 'application/json' -Body ($ds | ConvertTo-Json -Depth 4)
        # Written again: the window of the points from the InfluxDB steps may be minutes old by now.
        $c20 = $conns['1'].Conn.PSObject.Copy(); $c20.Database = $sensorDb
        $gEnd = (Get-Date).AddSeconds(-20); $sl = @(New-SensorItFixture -End $gEnd)
        Write-FixtureLine -Connection $c20 -Lines $sl
        $fromMs = ([DateTimeOffset]$gEnd.AddMinutes(-25)).ToUnixTimeMilliseconds(); $toMs = ([DateTimeOffset]$gEnd.AddMinutes(1)).ToUnixTimeMilliseconds()
        $bad = @(); $n = 0; $renamed = 0
        foreach ($pc in $sensorPcs) {
            $d = $pc.Dashboard | ConvertTo-Json -Depth 100 | ConvertFrom-Json; $d.uid = "it20-$($pc.Host.ToLowerInvariant())"; $d.title = "IT 2.0 $($pc.Host)"
            $r = Invoke-RestMethod -Method Post -Uri "$gurl/api/dashboards/db" -Headers $gh -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes((@{ dashboard = $d; overwrite = $true } | ConvertTo-Json -Depth 100 -Compress)))
            Assert ($r.status -eq 'success') "import: $($r | ConvertTo-Json -Compress)"
            $names = @{}
            foreach ($t in $pc.Targets) {
                foreach ($gpu in @(if ($t.Query.Contains('${gpu}')) { $pc.Gpus } else { '0' })) {
                    $n++
                    $req = @{ from = "$fromMs"; to = "$toMs"; queries = @(@{ refId = 'A'; datasource = @{ uid = $ds20; type = 'influxdb' }; query = (Expand-SensorQuery $pc $t.Query $gpu $fromMs $toMs); rawQuery = $true
                                resultFormat = $t.Format; alias = "$($t.Alias)"; intervalMs = 30000; maxDataPoints = 500 }) }
                    try { $r = (Invoke-RestMethod -Method Post -Uri "$gurl/api/ds/query" -Headers $gh -TimeoutSec 30 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($req | ConvertTo-Json -Depth 8 -Compress)))).results.A }
                    catch { $bad += "$($pc.Host) $($t.Panel): $((Get-HttpErrorText $_).Message)"; continue }
                    if ($r.PSObject.Properties['error'] -and $r.error) { $bad += "$($pc.Host) $($t.Panel): $($r.error | ConvertTo-Json -Compress -Depth 4)"; continue }
                    $want = Get-SensorExpectation $pc $t.Query $gpu
                    if (-not $want) { continue }
                    $frames = @($r.frames | Where-Object { @($_.schema.fields).Count -gt 1 })
                    if ($t.Format -eq 'table') { if (-not $frames.Count -and $want.Series.Count) { $bad += "$($pc.Host) $($t.Panel): no data" }; continue }
                    $problem = Compare-SensorAnswer $want @($frames | ForEach-Object { , @($_.data.values[1]) })
                    if ($problem) { $bad += "$($pc.Host) $($t.Panel) GPU ${gpu}: $problem" }
                    foreach ($f in $frames) { $names["$($t.Id)|$($f.schema.name)"] = $true }
                }
            }
            # The friendlier names are given by the name Grafana builds from the tags: a series no override meets keeps its raw name.
            foreach ($p in @($pc.Targets | Where-Object { $_.Id -in 701, 2001 } | Group-Object Id | ForEach-Object { $_.Group[0] })) {
                foreach ($o in @($p.Overrides | Where-Object { $_.matcher.id -eq 'byName' -and @($_.properties | Where-Object id -eq 'displayName').Count })) {
                    $renamed++
                    if (-not $names.ContainsKey("$($p.Id)|$($o.matcher.options)")) { $bad += "$($pc.Host) panel $($p.Id): no series is called '$($o.matcher.options)'" }
                }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 5) -join ' | '))
        "$n queries, every value from the readings its panel names; $renamed renamed series found"
    }
    $null = Test-Step 'Grafana: every marker becomes an annotation, spans as regions (as the InfluxDB plugin maps them)' -If $gImported -Body {
        # What the plugin does (grafana-influxdb-datasource, src/response_parser.ts, transformAnnotationResponse): it sends the
        # query with refId metricFindQuery, names a column after each returned frame ("<measurement>.<field>"), matches the
        # time column by name, titleColumn and timeEndColumn exactly, tagsColumn and textColumn by "contains", and keeps a row
        # only when no column is null. A mapping that does not match leaves the end at the start: a line, not a region.
        $from = [string][long](([DateTimeOffset]$end.AddMinutes(-25)).ToUnixTimeMilliseconds()); $to = [string][long](([DateTimeOffset]$end.AddMinutes(1)).ToUnixTimeMilliseconds())
        $res = foreach ($a in @($dash.annotations.list | Where-Object { $_.datasource.type -eq 'influxdb' })) {
            $q = $a.target.query -replace '/\^\$host\$/', "/^$hostName$/"
            $req = @{ from = $from; to = $to; queries = @(@{ refId = 'metricFindQuery'; datasource = @{ uid = $dsUid; type = 'influxdb' }; query = $q; rawQuery = $true }) }
            $r = Invoke-RestMethod -Method Post -Uri "$gurl/api/ds/query" -Headers $gh -TimeoutSec 30 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($req | ConvertTo-Json -Depth 6)))
            $frames = @($r.results.metricFindQuery.frames)
            if (-not $frames.Count -or -not $frames[0].data.values[0].Count) {
                Assert (-not $a.target.timeEndColumn) "'$($a.name)': no rows, so its region is not checked (the fixture plants one for $hostName)"
                "$($a.name) 0"; continue
            }
            $names = @($frames | ForEach-Object { $_.schema.name })
            $cols = @('Time') + $names
            $timeEnd = 0; $title = 0; $text = 0
            for ($c = 1; $c -lt $cols.Count; $c++) {
                $n = $cols[$c]
                if ($a.target.titleColumn -and $n -ceq $a.target.titleColumn) { $title = $c; continue }
                if (@("$($a.target.tagsColumn)".Replace(' ', '').Split(',') | Where-Object { $_ -and $n.Contains($_) }).Count) { continue }
                if ($a.target.textColumn -and $n.Contains($a.target.textColumn)) { $text = $c; continue }
                if ($a.target.timeEndColumn -and $n -ceq $a.target.timeEndColumn) { $timeEnd = $c; continue }
            }
            if ($a.target.titleColumn) { Assert ($title -gt 0) "'$($a.name)': title column '$($a.target.titleColumn)' matches none of $($names -join ', ')" }
            if ($a.target.textColumn) { Assert ($text -gt 0) "'$($a.name)': text column '$($a.target.textColumn)' is taken by an earlier rule (a tag?) or matches none of $($names -join ', ')" }
            if ($a.target.timeEndColumn) {
                Assert ($timeEnd -gt 0) "'$($a.name)': end column '$($a.target.timeEndColumn)' matches none of $($names -join ', '): drawn as a line, not a region"
                $t0 = [double]$frames[0].data.values[0][0]; $t1 = [double]$frames[$timeEnd - 1].data.values[1][0]
                Assert ($t1 -gt $t0) "'$($a.name)': the region ends at $t1, not after its start $t0"
                "$($a.name) region of $([math]::Round(($t1 - $t0) / 1000)) s"
            } else { "$($a.name) $($frames[0].data.values[0].Count)" }
        }
        $res -join ', '
    }
    $null = Test-Step 'Grafana: import-dashboard.ps1 checks first, then keeps, copies or replaces a dashboard edited in Grafana' -If ([bool]$gImported) -Body {
        Import-Module (Join-Path $repo 'src\scripts\Grafana.psm1') -Force
        $imp = Join-Path $repo 'src\import-dashboard.ps1'
        # Read and save as a browser would, in UTF-8: Windows PowerShell's Invoke-RestMethod decodes Grafana's replies
        # (no charset) as Latin-1, and saving that back garbles the legend's emoji, which is a real edit.
        $post = { param($d, $m) $r = Invoke-GrafanaApi $c 'api/dashboards/db' -Method POST -Body @{ dashboard = $d; overwrite = $true; message = $m }; Assert ($r.Status -eq 200) "save: $($r.Text)" }
        $live = { (Invoke-GrafanaApi $c 'api/dashboards/uid/it-edits').Data.dashboard }
        $file = Join-Path $env:TEMP "wtf-it-edits-$gport.json"
        $d = $dash | ConvertTo-Json -Depth 100 | ConvertFrom-Json; $d.uid = 'it-edits'; $d.title = 'IT edits'
        [IO.File]::WriteAllText($file, ($d | ConvertTo-Json -Depth 100), (New-Object Text.UTF8Encoding $false))
        # Checked before anything is sent: a wrong token, and a Viewer (named as the reason).
        $bad = (Test-GrafanaConnection (New-GrafanaConnection -Url $gurl -Token (ConvertTo-SecureString 'glsa_wrong' -AsPlainText -Force))).Problems -join ' '
        Assert ($bad -match 'did not accept the token') "wrong token: $bad"
        $vpw = 'It-' + [guid]::NewGuid().ToString('N').Substring(0, 16)
        $null = Invoke-RestMethod -Method Post "$gurl/api/admin/users" -Headers $gh -ContentType 'application/json' -Body (@{ name = 'IT viewer'; login = 'it-viewer'; password = $vpw } | ConvertTo-Json)
        $viewer = New-Object pscredential 'it-viewer', (ConvertTo-SecureString $vpw -AsPlainText -Force)
        $msg = try { $null = & $imp -GrafanaUrl $gurl -Credential $viewer -DashboardPath $file 6>$null; 'sent' } catch { $_.Exception.Message }
        Assert ($msg -like 'Nothing was sent*create and change dashboards*') "Viewer: $msg"
        $c = New-GrafanaConnection -Url $gurl -Credential (New-Object pscredential 'admin', (ConvertTo-SecureString $gpw -AsPlainText -Force))
        Assert (Test-GrafanaConnection $c).Ok 'admin refused'
        $run = { param($how) @(& $imp -Connection $c -DashboardPath $file -DashboardUpdate $how 6>$null)[0] }
        Assert ((& $run 'Copy').Action -eq 'Created') 'first send'
        Assert ((& $run 'Copy').Action -eq 'Replaced') 'an unedited dashboard is replaced'
        # Saving only another time range in Grafana is not an edit.
        $x = & $live; $x.time = @{ from = 'now-24h'; to = 'now' }; & $post $x 'time range'
        $st = Get-GrafanaDashboardState $c -Uid 'it-edits'
        Assert (-not $st.Edited) "a saved time range counted as an edit: $($st.Difference)"
        # A panel renamed in Grafana is.
        $x = & $live; $x.panels[0].title = 'Mine'; & $post $x 'my panel'
        Assert (Get-GrafanaDashboardState $c -Uid 'it-edits').Edited 'a renamed panel was not seen as an edit'
        Assert ((& $run 'Keep').Action -eq 'Kept' -and (& $live).panels[0].title -eq 'Mine') 'Keep changed the edited dashboard'
        $cp = & $run 'Copy'
        Assert ($cp.Action -eq 'Copied' -and $cp.Uid -eq 'it-edits-new' -and (& $live).panels[0].title -eq 'Mine') "Copy: $($cp.Action) $($cp.Uid)"
        Assert ((Invoke-RestMethod "$gurl/api/dashboards/uid/it-edits-new" -Headers $gh).dashboard.title -like 'IT edits (wintelefluxana *)') 'the copy''s title'
        Assert ((& $run 'Replace').Action -eq 'Replaced' -and (& $live).panels[0].title -ne 'Mine') 'Replace'
        $msgs = @((Invoke-RestMethod "$gurl/api/dashboards/uid/it-edits/versions?limit=50" -Headers $gh) | ForEach-Object { if ($_.PSObject.Properties['versions']) { $_.versions } else { $_ } } | ForEach-Object { $_.message })
        Assert ($msgs -contains 'my panel') 'the edit is not in the version history'
        Remove-Item -LiteralPath $file -Force
        "wrong token and Viewer refused before sending; time range alone not an edit; Keep, Copy (it-edits-new) and Replace (edit kept in history)"
    }
    $null = Test-Step 'Grafana: per-PC dashboards: each PC''s own and the All PCs overview go to their folders, link each other, and the old shared one is marked replaced' -If ([bool]$gImported) -Body {
        Import-Module (Join-Path $repo 'src\scripts\Grafana.psm1') -Force
        Import-Module (Join-Path $repo 'src\scripts\DashboardKit.psm1') -Force
        $c = New-GrafanaConnection -Url $gurl -Credential (New-Object pscredential 'admin', (ConvertTo-SecureString $gpw -AsPlainText -Force))
        # The shared dashboard of earlier versions, as an earlier install sent it.
        $old = $dash | ConvertTo-Json -Depth 100 | ConvertFrom-Json; $old.uid = 'wintelefluxana-gaming'; $old.title = 'Gaming PC Health & Performance'
        $null = Publish-GrafanaDashboard $c -Dashboard $old -Version '1.8.1' -Overwrite
        # The 1.x overview, as a 1.x installer on the same Grafana sends it: this version's must stand next to it.
        $ov1 = Get-Content -LiteralPath $overviewPath -Raw -Encoding UTF8 | ConvertFrom-Json; $ov1.uid = 'wintelefluxana-overview'; $ov1.title = 'wintelefluxana: All PCs'
        $null = Publish-GrafanaDashboard $c -Dashboard $ov1 -Version '1.13.1' -FolderUid (Initialize-GrafanaFolder $c) -Overwrite
        $files = foreach ($h in $hostName, $otherHost) {
            $f = Join-Path $WorkDir "pc-$h.json"
            & (Join-Path $repo 'src\scripts\New-Dashboard.ps1') -ProfilePath $profilePath -OutFile $f -HostName $h | Out-Null; $f
        }
        $sent = @(& (Join-Path $repo 'src\import-dashboard.ps1') -Connection $c -DashboardPath (@($files) + $overviewPath) -DashboardUpdate Copy 6>$null)
        Assert ($sent.Count -eq 3 -and -not @($sent | Where-Object Action -ne 'Created').Count) "sent: $(($sent | ForEach-Object { "$($_.Uid) $($_.Action)" }) -join ', ')"
        # Each one's own record says where it is (the search index may lag behind a save).
        $want = @('wintelefluxana-overview', 'wintelefluxana-overview2', (Get-PcDashboardUid $hostName), (Get-PcDashboardUid $otherHost))
        $where = @(foreach ($u in $want) { "$u=$((Invoke-RestMethod "$gurl/api/dashboards/uid/$u" -Headers $gh).meta.folderUid)" })
        # A PC's own go to the PC's folder in it (Grafana 11), the overviews to the folder itself.
        $nested = [int]("$((Invoke-RestMethod "$gurl/api/health").version)" -replace '\..*') -ge 11
        $wantIn = @('wintelefluxana', 'wintelefluxana') + @(foreach ($h in $hostName, $otherHost) { if ($nested) { Get-PcFolderUid $h } else { 'wintelefluxana' } })
        Assert (($where -join ' ') -ceq (@(for ($i = 0; $i -lt 4; $i++) { "$($want[$i])=$($wantIn[$i])" }) -join ' ')) "folders: $($where -join ', ')"
        Assert ((Invoke-RestMethod "$gurl/api/folders/wintelefluxana" -Headers $gh).title -ceq 'WTFA') 'the folder is not called WTFA'
        if ($nested) { $f = Invoke-RestMethod "$gurl/api/folders/$(Get-PcFolderUid $otherHost)" -Headers $gh; Assert ($f.parentUid -eq 'wintelefluxana' -and $f.title -ceq $otherHost) "the PC's folder: $($f.title) in $($f.parentUid)" }
        # The menu and the overview's list find the dashboards by tag: the overviews and both PCs.
        # Windows PowerShell returns a JSON array as one object: unrolled before counting.
        $tagged = 0
        for ($i = 0; $i -lt 20 -and $tagged -lt 4; $i++) { $tagged = @((Invoke-RestMethod "$gurl/api/search?tag=wintelefluxana-pcs" -Headers $gh) | ForEach-Object { $_ } | Where-Object { $_.uid }).Count; if ($tagged -lt 4) { Start-Sleep -Milliseconds 500 } }
        if ($tagged -ne 4) {
            $found = @((Invoke-RestMethod "$gurl/api/search?tag=wintelefluxana-pcs" -Headers $gh) | ForEach-Object { $_ } | ForEach-Object uid)
            $saved = @(foreach ($u in $want) { "$u [$(((Invoke-RestMethod "$gurl/api/dashboards/uid/$u" -Headers $gh).dashboard.tags) -join ',')]" })
            $all = @((Invoke-RestMethod "$gurl/api/search?type=dash-db&limit=500" -Headers $gh) | ForEach-Object { $_ } | ForEach-Object { "$($_.uid) [$($_.tags -join ',')]" })
            throw "$tagged dashboards with the tag after 10 s: found $($found -join ', '); saved tags: $($saved -join '; '); search sees: $($all -join '; ')"
        }
        # Each PC's dashboard shows only that PC: the host is fixed, as saved in Grafana.
        $mine = (Invoke-RestMethod "$gurl/api/dashboards/uid/$(Get-PcDashboardUid $otherHost)" -Headers $gh).dashboard
        $hv = $mine.templating.list | Where-Object name -eq 'host'
        Assert ($hv.type -eq 'constant' -and $hv.query -eq $otherHost) "host variable: $($hv | ConvertTo-Json -Compress)"
        Assert (Set-GrafanaDashboardReplaced $c) 'the shared dashboard was not marked'
        Assert (-not (Set-GrafanaDashboardReplaced $c)) 'marked twice'
        $o = (Invoke-RestMethod "$gurl/api/dashboards/uid/wintelefluxana-gaming" -Headers $gh).dashboard
        Assert ($o.title -like '*(replaced by one dashboard per PC*' -and @($o.panels).Count -eq @($dash.panels).Count) "shared: '$($o.title)'"
        # The organization's home dashboard set to the shared one (as before 1.9) moves to All PCs; then nothing to do.
        # The same from the 1.x overview.
        foreach ($oldHome in 'wintelefluxana-gaming', 'wintelefluxana-overview') {
            $null = Invoke-RestMethod "$gurl/api/org/preferences" -Method Put -Headers $gh -ContentType 'application/json' -Body (@{ homeDashboardUID = $oldHome } | ConvertTo-Json)
            Assert ((Move-GrafanaHomeDashboard $c) -eq 'Moved') "the home dashboard was not moved from $oldHome"
            $homeUid = (Invoke-RestMethod "$gurl/api/org/preferences" -Headers $gh).homeDashboardUID
            Assert ($homeUid -eq 'wintelefluxana-overview2') "home dashboard: '$homeUid'"
        }
        Assert ($null -eq (Move-GrafanaHomeDashboard $c)) 'moved again'
        "folder holds the overview, the 1.x one next to it and 2 PCs (host fixed in each), 4 found by tag; the shared one kept and marked replaced once; the home moved to All PCs"
    }
    $null = Test-Step 'Grafana: kiosk link: the case display fixed to one PC opens and shows its data without a session' -If ([bool]$gImported) -Body {
        Import-Module (Join-Path $repo 'src\scripts\Grafana.psm1') -Force
        $c = New-GrafanaConnection -Url $gurl -Credential (New-Object pscredential 'admin', (ConvertTo-SecureString $gpw -AsPlainText -Force))
        $check = Test-GrafanaConnection $c
        Assert ($check.Ok -and $check.CanShare) "admin: ok $($check.Ok), may share $($check.CanShare)"
        # A public dashboard shows its own time range (the case display: the last 5 minutes), so fresh points first.
        Write-WtfPoint -Connection $conns['1'].Conn -Lines @(New-FixtureTelemetry -HardwareProfile $hwProfile -HostName $hostName -Minutes 6 -StepSeconds 10 -End (Get-Date))
        $k = Publish-KioskDashboard $c -CaseDisplay $casePath -HostName $hostName -Gpu "$($hwProfile.Gpu.Sensor)" -DatasourceUid $check.DatasourceUid -Version '0.0.0'
        $tok = ($k.Url -split '/')[-1]
        $page = Invoke-WebRequest -UseBasicParsing -Uri $k.Url -TimeoutSec 15
        Assert ($page.StatusCode -eq 200) "page: $($page.StatusCode)"
        $model = Invoke-RestMethod "$gurl/api/public/dashboards/$tok" -TimeoutSec 15
        $panels = @($model.dashboard.panels | Where-Object { $_.PSObject.Properties['targets'] -and $_.targets })
        $withData = 0; $failed = @()
        $range = @{ from = [string][long](([DateTimeOffset]$end.AddMinutes(-25)).ToUnixTimeMilliseconds()); to = [string][long](([DateTimeOffset]$end.AddMinutes(1)).ToUnixTimeMilliseconds()) }
        foreach ($p in $panels) {
            $body = @{ intervalMs = 10000; maxDataPoints = 200; timeRange = @{ from = $range.from; to = $range.to; timezone = 'browser' } } | ConvertTo-Json
            $q = Invoke-WebRequest -UseBasicParsing -Method Post -Uri "$gurl/api/public/dashboards/$tok/panels/$($p.id)/query" -ContentType 'application/json' -Headers @{ Origin = $gurl } -Body $body -TimeoutSec 30
            if ($q.Content -match '"error"') { $failed += "$($p.title): $($q.Content.Substring(0, [Math]::Min(160, $q.Content.Length)))" }
            elseif ($q.Content -match '"values":\[\[') { $withData++ }
        }
        Assert (-not $failed.Count) "kiosk panels failed: $($failed -join ' | ')"
        Assert ($withData -ge [Math]::Max(1, $panels.Count - 2)) "only $withData of $($panels.Count) kiosk panels show data"
        "uid $($k.Uid); $withData of $($panels.Count) panels show this PC's data without signing in"
    }
    $null = Test-Step 'Grafana: alert rules (API and provisioning file) evaluate, and fire only where they should' -If ([bool]$gImported) -Body {
        $cred = New-Object pscredential 'admin', (ConvertTo-SecureString $gpw -AsPlainText -Force)
        # A fresh GPU driver fault: the "GPU driver fault" rule must fire for this host.
        Write-WtfPoint -Connection $conns['1'].Conn -Lines (ConvertTo-LineProtocol -Measurement 'win_eventlog' -Tags ([ordered]@{ host = $hostName; Source = 'nvlddmkm'; EventID = '153'; Level = '2'; LevelText = 'Error'; Channel = 'System' }) -Fields @{ Message = 'synthetic fresh event' } -Timestamp (Get-Date))
        # A second, synthetic PC with problems: its HWiNFO plugin delivers nothing while Telegraf runs,
        # one input keeps failing, and its agent stopped reporting 40 minutes ago.
        $bad = 'IT-ALERT-PC'; $now = Get-Date
        $planted = @(foreach ($k in 0..20) {
                $ts = $now.AddSeconds(-30 * $k)
                ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $bad; input = 'execd'; alias = 'hwinfo' }) -Fields @{ metrics_gathered = [long]5000; errors = [long]0 } -Timestamp $ts
                ConvertTo-LineProtocol -Measurement 'internal_gather' -Tags ([ordered]@{ host = $bad; input = 'win_perf_counters' }) -Fields @{ metrics_gathered = [long]100; errors = [long](100 - $k) } -Timestamp $ts
            }) + @(foreach ($k in 40..60) { ConvertTo-LineProtocol -Measurement 'internal_agent' -Tags @{ host = $bad } -Fields @{ metrics_gathered = [long](1000 * (60 - $k)) } -Timestamp $now.AddMinutes(-$k) })
        Write-WtfPoint -Connection $conns['1'].Conn -Lines $planted
        & (Join-Path $repo 'src\scripts\New-GrafanaAlerts.ps1') -GrafanaUrl $gurl -GrafanaCredential $cred -Datasource 'PC Metrics' -WireView -ExpectOnline 6>$null | Out-Null
        # The group as Grafana stored it, with only its interval changed.
        $groupUrl = "$gurl/api/v1/provisioning/folder/wintelefluxana/rule-groups/PC%20health"
        $group = Invoke-RestMethod -Uri $groupUrl -Headers $gh -TimeoutSec 30
        Assert ($group.interval -eq 60 -and @($group.rules).Count -eq $alertRules.Count) "the pushed group: interval $($group.interval), $(@($group.rules).Count) rules"
        $group.interval = $ruleInterval
        $h = $gh.Clone(); $h['X-Disable-Provenance'] = 'true'
        $null = Invoke-RestMethod -Method Put -Uri $groupUrl -Headers $h -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($group | ConvertTo-Json -Depth 20))) -TimeoutSec 60
        $want = [ordered]@{ 'GPU driver fault or timeout' = $hostName; 'HWiNFO data stopped' = $bad; 'Telegraf input failing' = $bad; 'Collector offline' = $bad }
        $active = { param($rule) @($rule.alerts | Where-Object { $_.state -match '^(Alerting|Pending|firing|pending)' } | ForEach-Object { $_.labels.host }) }
        $deadline = (Get-Date).AddSeconds(180); $rules = @(); $fileRules = @()
        while ((Get-Date) -lt $deadline) {
            $groups = (Invoke-RestMethod -Uri "$gurl/api/prometheus/grafana/api/v1/rules" -Headers $gh -TimeoutSec 30).data.groups
            $rules = @($groups | Where-Object { $_.name -eq 'PC health' } | ForEach-Object { $_.rules })
            $fileRules = @($groups | Where-Object { $_.name -eq 'PC health (file)' } | ForEach-Object { $_.rules })
            $evaluated = $rules.Count -and $fileRules.Count -and -not @(@($rules) + @($fileRules) | Where-Object { -not $_.lastEvaluation -or $_.lastEvaluation -like '0001-*' }).Count
            $met = -not @($want.Keys | Where-Object { $n = $_; (& $active ($rules | Where-Object name -eq $n)) -notcontains $want[$n] }).Count
            if ($evaluated -and $met) { break }
            Start-Sleep -Seconds 1
        }
        Assert ($rules.Count -eq $alertRules.Count) "API: $($rules.Count) of $($alertRules.Count) rules loaded"
        Assert ($fileRules.Count -eq $alertRules.Count) "provisioning file: $($fileRules.Count) of $($alertRules.Count) rules loaded"
        $errs = @(@($rules) + @($fileRules) | Where-Object { $_.health -eq 'error' } | ForEach-Object { "$($_.name): $($_.lastError)" })
        Assert (-not $errs.Count) ($errs -join ' | ')
        foreach ($n in $want.Keys) {
            $hosts = & $active ($rules | Where-Object name -eq $n)
            Assert ($hosts -contains $want[$n]) "'$n' is not active for $($want[$n]) (active for: $($hosts -join ', '))"
        }
        # The healthy fixture PC must not trigger the new health rules.
        foreach ($n in 'HWiNFO data stopped', 'Telegraf input failing', 'Telemetry being dropped') {
            Assert ((& $active ($rules | Where-Object name -eq $n)) -notcontains $hostName) "'$n' fired for the healthy PC"
        }
        $firing = @($rules | Where-Object { $_.state -eq 'firing' -or $_.state -eq 'pending' } | ForEach-Object name)
        "$($rules.Count) rules via API and $($fileRules.Count) via provisioning file evaluated; active: $($firing -join ', ')"
    }
    $gMix = Test-Step 'Grafana: a datasource per mix of 1.x and 2.0 PCs' -If ([bool]$gImported) -Body {
        $now = Get-Date
        foreach ($mix in $mixPcs.Keys) {
            New-ItDatabase '1' $conns['1'].Url '' "gmix$mix"
            $c = $conns['1'].Conn.PSObject.Copy(); $c.Database = "gmix$mix"
            Write-FixtureLine -Connection $c -Lines @(New-MixFixture $mixPcs[$mix] -Now $now)
            $ds = @{ name = "IT mix $mix"; uid = "wtf-it-mix$mix"; type = 'influxdb'; access = 'proxy'; url = $conns['1'].Url; jsonData = @{ dbName = "gmix$mix"; httpMode = 'GET'; version = 'InfluxQL' } }
            $null = Invoke-RestMethod -Method Post -Uri "$gurl/api/datasources" -Headers $gh -ContentType 'application/json' -Body ($ds | ConvertTo-Json -Depth 4)
        }
        "$($mixPcs.Count) datasources"
    }
    $null = Test-Step 'Grafana: All PCs has one row, tile and line per PC, also for an upgraded PC (@grafana/data, as the browser)' -If $gMix -Body {
        $bad = @(); $n = 0; $answers = [ordered]@{}; $asked = @{}
        foreach ($mix in $mixPcs.Keys) {
            $pcs = @($mixPcs[$mix] | Sort-Object)
            $toMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds(); $from = [string]($toMs - 20 * 60000); $to = [string]$toMs; $asked[$mix] = $toMs
            foreach ($id in $mixOverviewIds) {
                $panel = @($mixOverview.panels | Where-Object id -eq $id)[0]
                $qs = @(foreach ($t in $panel.targets) { @{ refId = $t.refId; datasource = @{ uid = "wtf-it-mix$mix"; type = 'influxdb' }; query = $t.query.Replace('/^$host$/', "/^($($pcs -join '|'))$/")
                            rawQuery = $true; resultFormat = $t.resultFormat; alias = "$($t.alias)"; intervalMs = 30000; maxDataPoints = 500 } })
                $resp = Invoke-RestMethod -Method Post -Uri "$gurl/api/ds/query" -Headers $gh -TimeoutSec 60 -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes((@{ from = $from; to = $to; queries = $qs } | ConvertTo-Json -Depth 10 -Compress)))
                $answers["mix $mix panel $id"] = @{ response = $resp; transformations = @($panel.transformations) }
            }
        }
        $drawn = Invoke-PanelTransform $answers
        foreach ($mix in $mixPcs.Keys) {
            $pcs = @($mixPcs[$mix] | Sort-Object); $toMs = $asked[$mix]
            foreach ($id in $mixOverviewIds) {
                $n++
                $frames = $drawn["mix $mix panel $id"]
                if ($frames.Count -ne 1) { $bad += "$mix panel ${id}: $($frames.Count) tables"; continue }
                $fields = @($frames[0].fields)
                if ($id -eq 2) {
                    if (($fields.name -join ',') -cne 'PC,Last data') { $bad += "$mix panel 2: columns $($fields.name -join ', ')"; continue }
                    if (($fields[0].values -join ',') -cne ($pcs -join ',')) { $bad += "$mix panel 2: rows [$($fields[0].values -join ', ')], expected [$($pcs -join ', ')]" }
                    $age = @{}; for ($i = 0; $i -lt $fields[0].values.Count; $i++) { $age[$fields[0].values[$i]] = ($toMs - [double]$fields[1].values[$i]) / 60000 }
                    # Each PC's newest data: a running or upgraded PC's is current, not from before its upgrade.
                    foreach ($pc in @(Get-MixDrawn $pcs)) { if ($age[$pc] -gt 2) { $bad += "$mix panel 2: $pc last seen $([math]::Round($age[$pc], 1)) min ago" } }
                    continue
                }
                $perPc = @($fields | Where-Object type -eq 'number')
                $want = if ($id -eq 3) { Get-MixCollecting $pcs } else { Get-MixDrawn $pcs }
                $got = @($perPc.name | Sort-Object)
                if (($got -join ',') -cne (@($want) -join ',')) { $bad += "$mix panel ${id}: [$($got -join ', ')], expected [$(@($want) -join ', ')]"; continue }
                foreach ($f in $perPc) {
                    $values = @($f.values | Where-Object { $null -ne $_ } | ForEach-Object { [double]$_ })
                    if ($id -eq 3) {
                        $max = ($values | Measure-Object -Maximum).Maximum
                        if (($max -gt 0) -eq ((Get-MixKind $f.name) -eq 'NOWRITE')) { $bad += "$mix panel 3: $($f.name) is $max" }
                    } else {
                        if (@($values | Where-Object { $_ -in 137.0, 1370.0, 937.0 }).Count) { $bad += "$mix panel ${id}: $($f.name) reads a second GPU or dwm.exe" }
                        if ($f.name -eq 'IT-UP') {
                            foreach ($x in $mixPanelValue[$id], ($mixPanelValue[$id] + 1)) { if (-not @($values | Where-Object { Test-Near $_ $x }).Count) { $bad += "$mix panel ${id}: IT-UP lacks $x" } }
                            # One unbroken line across the upgrade.
                            $at = @(for ($i = 0; $i -lt $f.values.Count; $i++) { if ($null -ne $f.values[$i]) { $i } })
                            if ($at.Count -ne ($at[-1] - $at[0] + 1)) { $bad += "$mix panel ${id}: the upgraded PC's line has gaps" }
                        }
                    }
                }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 6) -join ' | '))
        "$n panels in 3 mixes"
    }
    $null = Test-Step 'Grafana: with 1.x, 2.0 and upgraded PCs, each alert rule is active for the right PCs, and no other' -If $gMix -Body {
        $h = $gh.Clone(); $h['X-Disable-Provenance'] = 'true'
        $pushed = (Get-Date).ToUniversalTime()
        foreach ($mix in $mixPcs.Keys) {
            $file = Join-Path $WorkDir "alerts-mix$mix.yaml"
            & (Join-Path $repo 'src\scripts\New-GrafanaAlerts.ps1') -DatasourceUid "wtf-it-mix$mix" -OutFile $file -WireView -ExpectOnline 6>$null | Out-Null
            $rules = @((((Get-Content -LiteralPath $file -Encoding UTF8 | Where-Object { $_ -notmatch '^#' }) -join "`n") | ConvertFrom-Json).groups[0].rules)
            $folder = "wtf-it-mix$mix"
            $null = Invoke-RestMethod -Method Post -Uri "$gurl/api/folders" -Headers $gh -ContentType 'application/json' -Body (@{ uid = $folder; title = "IT mix $mix" } | ConvertTo-Json)
            foreach ($r in $rules) { $r.uid = "$mix-$($r.uid)"; $r | Add-Member -NotePropertyName folderUID -NotePropertyValue $folder; $r | Add-Member -NotePropertyName ruleGroup -NotePropertyValue "mix $mix"; $r | Add-Member -NotePropertyName orgID -NotePropertyValue 1 }
            $body = [ordered]@{ title = "mix $mix"; folderUid = $folder; interval = $ruleInterval; rules = $rules } | ConvertTo-Json -Depth 20
            $null = Invoke-RestMethod -Method Put -Uri "$gurl/api/v1/provisioning/folder/$folder/rule-groups/$([uri]::EscapeDataString("mix $mix"))" -Headers $h -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 60
        }
        $deadline = (Get-Date).AddSeconds(240); $bad = @('not evaluated'); $n = 0
        while ((Get-Date) -lt $deadline -and $bad.Count) {
            Start-Sleep -Seconds 1
            $groups = (Invoke-RestMethod -Uri "$gurl/api/prometheus/grafana/api/v1/rules" -Headers $gh -TimeoutSec 30).data.groups
            $bad = @(); $n = 0
            foreach ($mix in $mixPcs.Keys) {
                $rules = @($groups | Where-Object { $_.name -eq "mix $mix" } | ForEach-Object { $_.rules })
                if ($rules.Count -ne $alertRules.Count) { $bad += "${mix}: $($rules.Count) of $($alertRules.Count) rules"; continue }
                if (@($rules | Where-Object { -not $_.lastEvaluation -or $_.lastEvaluation -like '0001-*' -or ([datetime]$_.lastEvaluation).ToUniversalTime() -lt $pushed }).Count) { $bad += "${mix}: not all evaluated"; continue }
                $want = Get-MixActive $mixPcs[$mix]
                foreach ($problem in @(Get-MixMissingRule $want @($rules | ForEach-Object { $_.name }))) { $bad += "${mix}: $problem" }
                foreach ($rule in $rules) {
                    $n++
                    if ($rule.health -eq 'error') { $bad += "${mix}: '$($rule.name)': $($rule.lastError)"; continue }
                    $active = @(@(if ($rule.PSObject.Properties['alerts']) { $rule.alerts }) | Where-Object { $_.state -match '^(Alerting|Pending|firing|pending)' } | ForEach-Object { $_.labels.host })
                    $problem = Compare-MixActive $want $rule.name $active
                    if ($problem) { $bad += "${mix}: $problem" }
                }
            }
        }
        Assert (-not $bad.Count) ("$($bad.Count) problems: " + (($bad | Select-Object -First 6) -join ' | '))
        "$n rules over 3 mixes: active for the PCs at their limits or stopped, not for healthy, nearly-there or upgraded ones"
    }
}# ------------------------------------------------------------------ teardown and summary
if ($script:grafanaServer) { $script:grafanaServer.Shell.Dispose() }      # stops the unpacking too, when no step waited for it
if (-not $Keep) {
    foreach ($p in $script:Procs) {
        try {
            # Grafana starts plugin helper processes; stop the whole tree.
            Get-CimInstance Win32_Process -Filter "ParentProcessId = $($p.Id)" -ErrorAction SilentlyContinue | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
            if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue; $null = $p.WaitForExit(10000) }
        } catch { Write-Verbose "Stopping $($p.Id): $_" }
    }
    Start-Sleep -Seconds 1
    try { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction Stop } catch { Write-Warning "Could not remove $WorkDir : $_" }
} else { Write-Host "Servers left running (-Keep): PIDs $(@($script:Procs | ForEach-Object Id) -join ', '); work folder $WorkDir" }
$failed = @($script:Results | Where-Object { -not $_.Passed })
Write-Host ''
Write-Host ("Integration: {0} passed, {1} failed" -f ($script:Results.Count - $failed.Count), $failed.Count) -ForegroundColor $(if ($failed.Count) { 'Red' } else { 'Green' })
if ($ResultPath) { [IO.File]::WriteAllText([IO.Path]::GetFullPath($ResultPath), (ConvertTo-Json -InputObject ([object[]]($script:Results | Select-Object Name, Passed, Detail, Seconds)) -Depth 3), (New-Object Text.UTF8Encoding $false)) }
exit $(if ($failed.Count) { 1 } else { 0 })
