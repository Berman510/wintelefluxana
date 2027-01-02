# The example readings of a canvas scene as line protocol, the way the collector and Telegraf write them, for a test database
# (tests/Invoke-CanvasCheck.ps1). ASCII on purpose (5.1).
$script:Repo = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $script:Repo 'src\scripts\Influx.psm1')
Import-Module (Join-Path $script:Repo 'src\scripts\CanvasPreview.psm1')

function Get-FixtureMoment([Parameter(Mandatory)]$Scene, [Parameter(Mandatory)][long]$NowMs) {
    <#
    When a scene has data, and the moment to look at. Data runs six minutes ahead of now, so that a check that takes a while
    still finds current values. @{ From; To; Look; Pause }: milliseconds; Pause: start and end of a pause.
    #>
    $m = { param($Minutes) $NowMs + [long](60000 * $Minutes) }
    switch ("$($Scene.Telemetry)") {
        'stale' { @{ Spans = @(, @((& $m -20), (& $m -10))); Look = $NowMs } }
        'past' { @{ Spans = @(, @((& $m -12), (& $m 6))); Look = (& $m -6) } }
        'paused' { @{ Spans = @(@((& $m -20), (& $m -15)), @((& $m -4), (& $m 6))); Look = (& $m -8); Pause = @((& $m -15), (& $m -4)) } }
        'off' { @{ Spans = @(@((& $m -20), (& $m -15)), @((& $m -4), (& $m 6))); Look = (& $m -8) } }
        'ahead' { @{ Spans = @(, @((& $m -3), (& $m 6))); Look = (& $m 30) } }
        default { @{ Spans = @(, @((& $m -3), (& $m 6))); Look = $NowMs } }
    }
}
function Get-FixtureLine {
    <# Every line for one PC in one scene. The profile's readings each have the value the preview would show. #>
    param([Parameter(Mandatory)]$SensorProfile, [Parameter(Mandatory)]$Scene, [Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][long]$NowMs, [int]$StepSeconds = 10)
    $when = Get-FixtureMoment -Scene $Scene -NowMs $NowMs
    $gpu = [int]"$($SensorProfile.Gpu.GpuIndex)"
    $items = @(foreach ($r in $SensorProfile.Readings | Where-Object hasValue) {
        $tags = [Collections.Generic.SortedDictionary[string,string]]::new([StringComparer]::Ordinal)
        if ($r.tags) { foreach ($t in $r.tags.PSObject.Properties) { $tags[$t.Name] = $t.Value } }
        [pscustomobject]@{ Id = $r.metricKey; Component = $r.component; Sensor = $r.sensor; Reading = $r.reading; Unit = $r.unit; Tags = $tags }
    })
    $sample = Get-CanvasSample -Item $items -Scene $Scene -PrimaryGpu $gpu
    $at = [DateTimeOffset]::FromUnixTimeMilliseconds(0)
    $series = New-Object 'Collections.Generic.List[string]'      # without the time
    $add = { param($Measurement, $Tags, $Fields) $line = ConvertTo-LineProtocol -Measurement $Measurement -Tags $Tags -Fields $Fields -Timestamp $at; $series.Add($line.Substring(0, $line.LastIndexOf(' '))) }
    $written = 0; $linux = $SensorProfile.Source -ceq 'kernel'
    # The collector writes the source with every reading. Only the queries for Linux PCs ask for it.
    $of = { param($Tags) if ($linux) { $Tags.source = 'kernel' }; $Tags }
    foreach ($i in $items) {
        if ($null -eq $sample[$i.Id]) { continue }
        $tags = [ordered]@{ host = $HostName; component = $i.Component; sensor = $i.Sensor; reading = $i.Reading; unit = $i.Unit }; foreach ($k in $i.Tags.Keys) { $tags[$k] = $i.Tags[$k] }
        & $add 'wtf_sensor' (& $of $tags) ([ordered]@{ value = [double]$sample[$i.Id] }); $written++
    }
    $name = if ($Scene.GameName) { $Scene.GameName } else { 'example-game.exe' }
    $game = { param($Process, $Values) foreach ($v in $Values) { & $add 'wtf_sensor' (& $of ([ordered]@{ host = $HostName; component = 'other'; sensor = "other[$Process]"; reading = $v[0]; unit = $v[1]; process = $Process })) ([ordered]@{ value = [double]$v[2] }) } }
    $hasGame = @($SensorProfile.ProcessReadings).Count -gt 0
    if ($hasGame -and $Scene.Game -ne $false) { & $game $name @(@('framerate_presented_avg', 'fps', 144), @('framerate_presented_1_low', 'fps', 101), @('frame_time_presented_avg', 'ms', 6.9)) }
    $us = [ordered]@{ host = $HostName }
    if ($linux) { & $add 'system' $us ([ordered]@{ uptime = [long]273600 }) } else { & $add 'win_system' $us ([ordered]@{ System_Up_Time = 273600.0 }) }
    & $add 'wtf_collector_health' ([ordered]@{ host = $HostName; source = $SensorProfile.Source }) ([ordered]@{ readings = [long]$items.Count; written = [long]$written; errors = [long]$(if ($Scene.Errors) { 1 } else { 0 }); poll_ms = 3.0; state = 'ok' })
    $load = @($items | Where-Object { $_.Reading -ceq 'system_memory_load' })[0]; $percent = if ($load) { $sample[$load.Id] } else { 52 }
    $mem = [ordered]@{ total = [long]33285996544 }; if ($null -ne $percent) { $mem.used = [long][math]::Round(33285996544 * $percent / 100) }
    & $add 'mem' $us $mem
    if (-not $linux) { & $add 'internal_gather' ([ordered]@{ host = $HostName; input = 'win_eventlog' }) ([ordered]@{ metrics_gathered = [long]0; errors = [long]0 }) }
    if (-not $linux) { foreach ($d in 'C:', 'D:', 'E:') { & $add 'win_disk' ([ordered]@{ host = $HostName; instance = $d }) ([ordered]@{ Percent_Free_Space = 52.0 }) } }
    if ($SensorProfile.Gpu.NvidiaSmi) { & $add 'nvidia_smi' ([ordered]@{ host = $HostName; index = '0'; name = "$($SensorProfile.Gpu.Name)" }) ([ordered]@{ pcie_link_gen_current = [long]5; pcie_link_width_current = [long]16 })
        # nvidia-smi has its own order: the canvas must not take another card's link for this one's.
        $i = 1; foreach ($g in $SensorProfile.Gpus | Where-Object { $_.Vendor -eq 'NVIDIA' -and $_.GpuIndex -ne $gpu }) { & $add 'nvidia_smi' ([ordered]@{ host = $HostName; index = "$i"; name = "$($g.Name)" }) ([ordered]@{ pcie_link_gen_current = [long]2; pcie_link_width_current = [long]4 }); $i++ }
    }
    foreach ($span in $when.Spans) { for ($t = $span[0]; $t -le $span[1]; $t += 1000 * $StepSeconds) { foreach ($l in $series) { "$l ${t}000000" } } }

    # What happens once, early in the range.
    $first = $when.Spans[0][0]; $once = { param($Measurement, $Tags, $Fields, $Ms) ConvertTo-LineProtocol -Measurement $Measurement -Tags $Tags -Fields $Fields -Timestamp ([DateTimeOffset]::FromUnixTimeMilliseconds($Ms)) }
    if ($hasGame) { foreach ($v in @('framerate_presented_avg', 'fps', 90), @('framerate_presented_1_low', 'fps', 70)) { & $once 'wtf_sensor' (& $of ([ordered]@{ host = $HostName; component = 'other'; sensor = 'other[other-example.exe]'; reading = $v[0]; unit = $v[1]; process = 'other-example.exe' })) ([ordered]@{ value = [double]$v[2] }) ($first + 5000) }
        if ($Scene.Game -eq $false) { foreach ($n in 1..3) { foreach ($v in @('framerate_presented_avg', 'fps', 138), @('framerate_presented_1_low', 'fps', 97)) { & $once 'wtf_sensor' (& $of ([ordered]@{ host = $HostName; component = 'other'; sensor = "other[$name]"; reading = $v[0]; unit = $v[1]; process = $name })) ([ordered]@{ value = [double]$v[2] }) ($first + 6000 * $n) } } } }
    $events = if ($Scene.Events) { $Scene.Events } else { 0, 0, 0 }; $source = 'nvlddmkm', 'Microsoft-Windows-WHEA-Logger', 'Application Error'
    if ($linux) {      # counters since the PC started: lower by the events before they happened
        $link = @($items | Where-Object { $_.Reading -ceq 'pcie_aer_correctable_errors' -and $null -ne $sample[$_.Id] })[0]
        if ($link -and $events[1]) { $tags = [ordered]@{ host = $HostName; component = $link.Component; sensor = $link.Sensor; reading = $link.Reading; unit = $link.Unit }; foreach ($k in $link.Tags.Keys) { $tags[$k] = $link.Tags[$k] }
            & $once 'wtf_sensor' (& $of $tags) ([ordered]@{ value = [double]($sample[$link.Id] - $events[1]) }) ($first - 60000) }
        return
    }
    for ($e = 0; $e -lt 3; $e++) { for ($n = 0; $n -lt $events[$e]; $n++) { & $once 'win_eventlog' ([ordered]@{ host = $HostName; Source = $source[$e]; EventID = '1000' }) ([ordered]@{ Message = 'Example event' }) ($first + 1000 * $n) } }
    foreach ($n in 1, 2) {
        foreach ($status in 'started', 'completed') { & $once 'wtf_benchmark' ([ordered]@{ host = $HostName; benchmark = 'example'; session = "example$n"; status = $status }) ([ordered]@{ text = "Benchmark $status" }) ($first + 10000 * $n + $(if ($status -eq 'completed') { 5000 } else { 0 })) }
    }
    if ($Scene.Benchmark) { & $once 'wtf_benchmark' ([ordered]@{ host = $HostName; benchmark = 'example'; session = 'example3'; status = 'started' }) ([ordered]@{ text = 'Benchmark started' }) ($first + 60000) }
    if ($when.Pause) { & $once 'wtf_collection_pause' ([ordered]@{ host = $HostName; scope = 'all' }) ([ordered]@{ title = 'Collection paused'; text = 'Example pause'; time_end = [long]$when.Pause[1] }) $when.Pause[0] }
}
Export-ModuleMember -Function Get-FixtureLine, Get-FixtureMoment
